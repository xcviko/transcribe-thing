import AppKit
import ApplicationServices
import CoreAudio
import Foundation

/// What one look (`CallMonitor.tick`) asks coreaudiod. What each of its processes does now costs it tens of
/// milliseconds of CPU, twice a second for as long as the app runs; whether any mic is in use, under one. A call is
/// only noticed in an app with the mic and sound on at once (`CallDetector`), so while no mic is in use there's none to
/// notice.
struct CallLook: Equatable, Sendable {
    /// A call is followed or recorded: what its app does says when it mutes, goes silent and ends, and a muted call may
    /// have no mic in use.
    var isFollowing: Bool
    /// Since the last look that asked about every process; nil when none has.
    var sinceFullRead: TimeInterval?

    /// Every process is asked about at least this often: some Bluetooth headsets are said not to report that they're in
    /// use, and a call on one is still noticed, this much later at most.
    static let fullReadEvery: TimeInterval = 5

    /// Whether to ask about every process. `isMicInUse` is only asked when it decides.
    func readsEveryProcess(isMicInUse: () -> Bool) -> Bool {
        guard !isFollowing, let sinceFullRead, sinceFullRead < Self.fullReadEvery else { return true }
        return isMicInUse()
    }
}

/// Follows calls the way both the `--audio-watch` probe and `CallMonitor` do: each look at the HAL's processes becomes
/// one step of `CallDetector` (per app, `CallApp`), and while a call is suspected or on, the followed app's own window
/// is read through Accessibility (`CallMuteReader`): its Mute button, its Leave button, a browser's call tab. Those
/// reads arrive between looks and go to the detector with the next one.
///
/// A browser whose profile has the extension says the same from inside its pages (`Sensors.pages`, `BrowserPages`),
/// at every look and for free: what it says goes to the detector instead of the window's read, and the window isn't
/// read at all while the page says the mute too. When the page can't tell the mute, the Mute button still can: the
/// window is read as before, and its mute taken when its tab is the same service's.
///
/// Everything it asks of the system is in `Sensors`, so tests drive it with a made-up HAL and window reads.
@MainActor
final class CallWatch {
    struct Sensors {
        /// Every process connected to coreaudiod, with what it does now.
        var processRecords: () -> [CoreAudioHAL.ProcessRecord]
        /// The same, for a queue off the main thread (`CallMonitor.tick`): asking takes tens of milliseconds, and on the
        /// main thread that froze the pill at every look. nil in tests, whose looks take `processRecords` at once.
        var processRecordsInBackground: (@Sendable () -> [CoreAudioHAL.ProcessRecord])?
        /// Whether any mic is in use at all, a much cheaper question than the processes (`CallLook`): on that queue too.
        /// Always yes in tests that don't say.
        var isMicInUse: @Sendable () -> Bool = { true }
        /// The app a process is for (`CallApp.of`); asked once per process.
        var app: (CoreAudioHAL.ProcessRecord) -> CallApp?
        /// The app's processes that have windows.
        var pids: (CallApp) -> [pid_t]
        /// Whether windows can be read at all (the Accessibility permission).
        var canReadWindows: () -> Bool
        /// Reads `app`'s window off the main thread and hands the report back on the main actor. `following` is the
        /// browser tab the call was in.
        var readWindow: (_ app: CallApp, _ pids: [pid_t], _ following: BrowserTabs.Following?,
                         _ done: @escaping @MainActor (CallMuteReader.Report) -> Void) -> Void
        /// The call is over: whatever the reader asked of the app (AXManualAccessibility) is turned back off.
        var releaseWindows: () -> Void
        /// What the browser extension says about a browser's tabs now; nil when no profile of it has the extension.
        var pages: (CallApp) -> BrowserPages? = { _ in nil }

        /// The real HAL and the real Accessibility tree, one read at a time on a queue of their own; the browser
        /// extension's word from `bridge`.
        static func live(bridge: BrowserBridge? = nil) -> Sensors {
            let reader = CallMuteReader()
            let queue = DispatchQueue(label: "dev.transcribe-thing.calls.windows", qos: .utility)
            return Sensors(
                processRecords: { CoreAudioHAL.processRecords() },
                processRecordsInBackground: { CoreAudioHAL.processRecords() },
                isMicInUse: { CoreAudioHAL.isAnyInputRunning() },
                app: { CallApp.of($0) },
                pids: { app in
                    NSRunningApplication.runningApplications(withBundleIdentifier: app.id).map(\.processIdentifier)
                },
                canReadWindows: { AXIsProcessTrusted() },
                readWindow: { app, pids, following, done in
                    queue.async {
                        let report = reader.read(app, pids: pids, following: following)
                        DispatchQueue.main.async { MainActor.assumeIsolated { done(report) } }
                    }
                },
                releaseWindows: { queue.async { reader.release() } },
                pages: { [weak bridge] app in MainActor.assumeIsolated { bridge?.pages(of: app.id) } })
        }
    }

    private(set) var detector: CallDetector
    /// Each app's processes known to the HAL, playing or not, by HAL object: what a process tap of the app takes in.
    private(set) var processes: [CallApp: [AudioObjectID]] = [:]
    /// The last window read of the followed app, while it's still the one followed; for a browser whose page tells
    /// (the extension), what the page told at the last look.
    private(set) var lastRead: CallMuteReader.Report?
    /// Whether the followed app's mute has been readable at least once since it was first followed.
    private(set) var muteEverKnown = false
    /// Hears every window read as it arrives, with the app it's of.
    var onRead: ((CallMuteReader.Report, CallApp) -> Void)?
    /// The apps whose mic and sound the detector hears; nil: every app. The others are never followed, so they
    /// neither take the place of a call nor have their windows read.
    var includes: ((CallApp) -> Bool)?
    /// The followed apps whose windows are read; nil: every one. An app whose controls nobody knows only gets its
    /// controls dumped (`CallMuteReader`), which the probe wants and a recording doesn't.
    var readsWindow: ((CallApp) -> Bool)?

    let sensors: Sensors
    /// Processes of no app with the mic and sound on, already in the log (`noteUnknown`).
    private var unknownWithCall: Set<pid_t> = []
    /// The app each process belongs to, looked up once per process.
    private var apps: [pid_t: CallApp?] = [:]
    /// Reads of the followed app's window that arrived since the last look, for the detector.
    private var windows: [CallApp: CallDetector.Window] = [:]
    private var reading = Reading()
    /// What the followed browser's page told at the last look, if it told anything.
    private var told: BrowserPages.Read?
    /// The last read of the followed browser's window while its page tells: its Mute button, for when the page
    /// can't say.
    private var windowRead: CallMuteReader.Report?

    /// The app whose window is read, and when.
    private struct Reading {
        var app: CallApp?
        var inFlight = false
        var lastRead: TimeInterval?
        var lastKnown = false
    }

    init(settings: CallDetector.Settings = CallDetector.Settings(), sensors: Sensors) {
        detector = CallDetector(settings: settings)
        self.sensors = sensors
    }

    /// One look at `records` (the HAL's, unless given) at `time`, monotonic seconds: what the detector made of it.
    /// Then the followed app's window is read, if one is due.
    func poll(at time: TimeInterval, records given: [CoreAudioHAL.ProcessRecord]? = nil) -> [CallDetector.Event] {
        let records = given ?? sensors.processRecords()
        var seen: Set<pid_t> = []
        var activity: [(CallApp?, CallDetector.Activity)] = []
        var objects: [CallApp: [AudioObjectID]] = [:]
        // Asked once per app in a look: a browser has dozens of processes.
        var included: [CallApp: Bool] = [:]
        func isIncluded(_ app: CallApp) -> Bool {
            if let known = included[app] { return known }
            let answer = includes?(app) ?? true
            included[app] = answer
            return answer
        }
        for record in records where record.pid != getpid() {
            seen.insert(record.pid)
            let app = apps[record.pid] ?? sensors.app(record)
            apps[record.pid] = app
            if let app { objects[app, default: []].append(record.objectID) }
            noteUnknown(record, app: app)
            guard record.isRunningInput || record.isRunningOutput, app.map(isIncluded) ?? true else { continue }
            activity.append((app, CallDetector.Activity(mic: record.isRunningInput, sound: record.isRunningOutput)))
        }
        for pid in apps.keys where !seen.contains(pid) { apps[pid] = nil }
        processes = objects.mapValues { $0.sorted() }
        listenToPage()
        let events = detector.feed(CallApp.activity(activity), windows: windows, at: time)
        windows = [:]
        readWindow(at: time)
        return events
    }

    /// A process no app owns with the mic and sound on at once, logged once each time: a call in a system service
    /// nobody mapped yet (`CallApp.callServices`) shows which. Never the ones known to be no call (Speech, sounds).
    private func noteUnknown(_ record: CoreAudioHAL.ProcessRecord, app: CallApp?) {
        guard app == nil, record.isRunningInput, record.isRunningOutput else {
            unknownWithCall.remove(record.pid)
            return
        }
        guard !unknownWithCall.contains(record.pid), record.bundleID.map({ !CallDenylist.isSystemProcess($0) }) ?? true
        else { return }
        unknownWithCall.insert(record.pid)
        DiagnosticLog.shared.event(.calls, "call.unknownProcess", ["bundle": record.bundleID ?? "none"])
    }

    /// The followed browser's pages, through the extension: what they tell goes to the detector in this look, in
    /// place of any window read since the last one, and is what the monitor reads (`lastRead`). A mute the page
    /// can't tell comes from the last window read, when its tab is the same service's.
    private func listenToPage() {
        let previous = told
        told = nil
        guard let call = detector.followed, call.isBrowser, readsWindow?(call.app) ?? true,
              var read = sensors.pages(call.app)?.read(following: call.tab, toldByPage: call.toldByPage) else {
            if previous != nil { lastRead = nil }
            windowRead = nil
            return
        }
        if read.window.muted == nil, read.window.tab != nil, let window = windowRead,
           let service = read.window.tab?.service, window.tab?.service == service, window.read.state.isKnown {
            read.window.muted = window.read.state == .muted
            read.report.read = window.read
            read.report.fromPage = false
        }
        told = read
        windows[call.app] = read.window
        if read.window.muted != nil { muteEverKnown = true }
        lastRead = read.report
        if previous != read { onRead?(read.report, call.app) }
    }

    /// Stops following now (`CallDetector.stop`) and lets go of the app's window.
    func stop(at time: TimeInterval) -> [CallDetector.Event] {
        let events = detector.stop(at: time)
        if reading.app != nil { sensors.releaseWindows() }
        reading = Reading()
        lastRead = nil
        told = nil
        windowRead = nil
        return events
    }

    // MARK: Windows

    /// Reads the followed app's window: once a second while its mute is known, every 3 s while it isn't (the walk
    /// that looks for it costs the app more), never two reads at once.
    private func readWindow(at time: TimeInterval) {
        guard sensors.canReadWindows() else { return }
        let app = detector.followed.flatMap { readsWindow?($0.app) ?? true ? $0.app : nil }
        let following = detector.following
        if app != reading.app {
            if reading.app != nil { sensors.releaseWindows() }
            reading = Reading(app: app)
            lastRead = nil
            muteEverKnown = false
            told = nil
            windowRead = nil
        }
        // The page says it all: its window has nothing to add.
        if let told, told.window.muted != nil, told.report.fromPage { return }
        guard let app, !reading.inFlight,
              time - (reading.lastRead ?? -.infinity) >= (reading.lastKnown ? 1 : 3) else { return }
        reading.inFlight = true
        reading.lastRead = time
        sensors.readWindow(app, sensors.pids(app), following) { [weak self] report in
            self?.received(report, for: app)
        }
    }

    private func received(_ report: CallMuteReader.Report, for app: CallApp) {
        guard app == reading.app else { return }
        reading.inFlight = false
        reading.lastKnown = report.read.state.isKnown
        onRead?(report, app)
        // While the page tells, the window only lends its Mute button (`listenToPage`).
        if told != nil {
            windowRead = report
            return
        }
        if report.read.state.isKnown { muteEverKnown = true }
        lastRead = report
        if let window = report.window { windows[app] = window }
    }
}
