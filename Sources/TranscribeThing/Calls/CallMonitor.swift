import CoreAudio
import Foundation
import Observation

/// An answer to "Transcribe your call?": Transcribe, Don't Keep.
enum CallAnswer: Equatable, Sendable {
    case keep, discard
}

/// One call being recorded: its journal (`CallJournal`) and the sources of its two tracks.
@MainActor
final class CallRecorder {
    let id: UUID
    /// `AudioClock` time of the call's sample 0.
    let origin: TimeInterval
    private let journal: CallJournal
    private let sources: [CallJournal.Track: any CallTrackSource]

    /// Starts recording from `origin`. With `carrying`, a recording of the same app still going: what it has from
    /// `origin` on starts this one's tracks (`CallJournal.begin`), so the seconds both calls had aren't lost to this one.
    init(journal: CallJournal, info: CallJournal.Info, origin: TimeInterval,
         sources: [CallJournal.Track: any CallTrackSource], carrying: CallRecorder? = nil) {
        id = info.id
        self.origin = origin
        self.journal = journal
        self.sources = sources
        journal.begin(info, origin: origin, sources: sources, carrying: carrying?.id)
    }

    func update(_ change: @escaping @Sendable (inout CallJournal.Info) -> Void) {
        journal.update(id, change)
    }

    /// The call app's processes now: the tap takes them in.
    func retarget(_ processes: [AudioObjectID]) {
        sources[.remote]?.retarget(processes)
    }

    /// The call app let go of the mic: so does the recording, its mic track silent until `retakeMic`. The other side's
    /// track records on.
    func releaseMic() {
        sources[.mic]?.release()
    }

    /// The call app took the mic again: so does the recording, at once. `report` hears how it went, on any thread.
    func retakeMic(_ report: @escaping @Sendable (MicRetake) -> Void) {
        sources[.mic]?.retake(report)
    }

    /// Stops recording; returns the journal's last word on the call, once its files are closed.
    func finish() async -> CallJournal.Info? {
        await journal.end(id)
    }

    /// Stops recording and deletes everything recorded.
    func discard() {
        journal.discard(id)
    }
}

/// Notices calls and records them (SPEC: call recording v1). While `settings.callRecording` isn't `.off` it looks at
/// the HAL twice a second (`CallWatch`, as the `--audio-watch` probe does): an app on the list (`CallSources`) with mic
/// and sound at once starts a recording at once (`.suspected`), so the call's start isn't lost; once `CallDetector`
/// confirms the call, `.ask` asks "Transcribe your call in <service>?" (`.asking`, `onAsk`) and `.automatic` keeps it
/// (`.recording`). A suspicion that drops, or No, deletes what was recorded. A kept call that ends goes to the Calls
/// store (`CallStore.adopt`) and is transcribed (`CallTranscriber`); one that ends unanswered waits there as
/// `.unconfirmed`. A browser is listened to only while the extension says a tab of a site on the list is in a call or
/// holds the mic, and counts once the call's tab is that site's; without the extension, no browser call is noticed.
///
/// The menu bar's Start Call Recording records the mic and everything the Mac plays, whatever the setting, mute not
/// followed; during a noticed call it just keeps that call. Dictation is never touched: it has its own capture.
///
/// While a noticed call's app has let go of the mic (Telegram muted), so has the recording (`holdMic`): macOS's mic
/// light isn't kept on by this app, and the mic's track is silence until the app takes the mic again.
@MainActor @Observable
final class CallMonitor {
    /// What's known about the live call.
    struct CallInfo: Equatable, Sendable {
        var id: UUID
        /// "Telegram", "Google Chrome", "FaceTime", "All sound" for a manual recording.
        var appName: String
        var bundleID: String?
        /// Known for a known call app at once, for a browser once its tab is read; nil for any other app or site.
        var service: CallService?
        /// For a browser: the call tab's page.
        var pageTitle: String?
        var startedAt: Date
        /// When the person was muted so far, in seconds from the call's start. A mute still going on is added once it
        /// ends: its growing end would publish a new state at every look, and redraw the Hub with each.
        var mutes: [CallInterval] = []
        /// Whether mute can be followed at all for this call.
        var muteKnown = false
        var manual = false

        /// "Google Meet", "Telegram", "ChatGPT" (a site no service is known for, by its page), "FaceTime", "All sound".
        var title: String { service?.name ?? pageTitle.flatMap { $0.isEmpty ? nil : $0 } ?? appName }
    }

    enum State: Equatable, Sendable {
        case idle
        /// Mic and sound together, not yet a confirmed call: recording, nothing asked.
        case suspected(CallInfo)
        /// A confirmed call, recording, the question open.
        case asking(CallInfo)
        /// Kept: recording, then transcribed when it ends.
        case recording(CallInfo)
        /// Its files are being closed and encoded.
        case ending
    }

    /// Everything the monitor asks of the system, replaceable in tests.
    struct Dependencies {
        var sensors: CallWatch.Sensors
        /// Monotonic seconds, the clock of the detector and of the tracks' stamps (`AudioClock`).
        var clock: () -> TimeInterval
        var now: () -> Date
        /// The two tracks of a new recording: the mic, and a tap of `target`.
        var makeSources: @MainActor (TapTarget) -> [CallJournal.Track: any CallTrackSource]
        /// The app's name as it shows.
        var appName: @MainActor (CallApp) -> String

        /// The real HAL, Accessibility, mic and taps; the calls' own mic, not dictation's; the browser extension's word
        /// from `bridge`.
        static func live(settings: AppSettings, bridge: BrowserBridge? = nil) -> Dependencies {
            Dependencies(
                sensors: .live(bridge: bridge), clock: { AudioClock.now() }, now: { Date() },
                makeSources: { [weak settings] target in
                    [.mic: MicTrackSource(preferredUID: settings?.callMicrophoneUID),
                     .remote: ProcessTapSource(target: target, listening: true)]
                },
                appName: { $0.name })
        }
    }

    /// How long a browser has, once recording, for a tab to say it holds the call; after that it's left alone (or,
    /// when none of its windows could be read, taken as a whole).
    static let classifyWithin: TimeInterval = 10
    static let pollInterval: TimeInterval = 0.5
    static let manualName = "All sound"

    private(set) var state: State = .idle
    /// Looking for calls (the setting isn't `.off`).
    private(set) var isWatching = false
    /// How long a kept call waits after it ends before it's transcribed: a call of the same app starting meanwhile
    /// goes on as it (`CallStore.continuedCall`), and the two are transcribed as one once that ends. 0 transcribes at
    /// once (tests).
    var rejoinWindow: TimeInterval = CallStore.continuationWindow

    /// A call to ask about: show "Transcribe your call in \(info.title)?" with Yes (`keep(callID:)`) and No
    /// (`discard(callID:)`).
    @ObservationIgnored var onAsk: ((CallInfo) -> Void)?
    /// The question about this call is answered or moot: hide it.
    @ObservationIgnored var onAnswered: ((UUID) -> Void)?
    /// Where events go (what was noticed, asked, answered, how a call ended; never a page's title): a test's own log
    /// in tests.
    @ObservationIgnored var log: DiagnosticLog = .shared
    /// The brief notices about the live call (noticed, muted, ended); none without it.
    @ObservationIgnored var notices: CallNotices?
    /// The time of the last look, on the detector's clock.
    @ObservationIgnored private var lastTime: TimeInterval = 0

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let store: CallStore
    @ObservationIgnored private let transcriber: CallTranscriber
    @ObservationIgnored private let deps: Dependencies
    @ObservationIgnored private let watch: CallWatch
    @ObservationIgnored private var timer: Timer?
    /// Where `tick` reads the processes, and whether a read is under way.
    @ObservationIgnored private let processQueue = DispatchQueue(label: "dev.transcribe-thing.calls.processes",
                                                                 qos: .userInitiated)
    @ObservationIgnored private var isReadingProcesses = false
    /// The processes of the last full read, using neither mic nor speakers: what a look with no mic in use goes by
    /// (`CallLook`). Not an empty list: `CallWatch` would forget each process's app, and look them all up again as soon
    /// as a mic is used.
    @ObservationIgnored private var quietProcesses: [CoreAudioHAL.ProcessRecord] = []
    @ObservationIgnored private var lastFullRead: TimeInterval?
    @ObservationIgnored private var live: Live?
    /// An app (or browser) whose current call isn't recorded: discarded, stopped, excluded, or a browser with no call
    /// tab. Until the detector drops or ends it.
    @ObservationIgnored private var ignored: CallApp?
    @ObservationIgnored private var endings: [UUID: Task<Void, Never>] = [:]
    /// While the detector's events are handled: recordings to throw away once they are, so a call that takes over
    /// from one in the same browser can still copy its first seconds from it.
    @ObservationIgnored private var discardsLater: [CallRecorder]?

    /// Kept after the call app's last mic or sound: the end of a word it cut off, or a hang-up a moment late.
    static let endPadding: TimeInterval = 1
    /// The most a call taking over from another in the same browser copies from that one's recording: the seconds
    /// its tab recorded beside the other's.
    static let carryLimit: TimeInterval = 600

    private struct Live {
        var recorder: CallRecorder
        var info: CallInfo
        /// nil for a manual recording.
        var app: CallApp?
        var consent: CallJournal.Consent
        /// The detector has confirmed the call (asked or kept once the browser's tab says what it is).
        var confirmed = false
        /// A browser whose call tab is found, a listed site's; true for any other app.
        var classified: Bool
        var otherAudio: [CallInterval] = []
        /// Where the call ended on the recording's clock, once the detector says it's over: what's after isn't kept.
        var endsAt: TimeInterval?
        var otherAudioSince: TimeInterval?
        /// When the mute going on now began, in seconds from the call's start: the journal silences the mic from there.
        var mutedSince: TimeInterval?
        /// The mutes going on now, up to the last look: `info` only has the ones that ended.
        var openMutes: [CallInterval] = []
        /// Every mute so far, for the journal and the store.
        var mutes: [CallInterval] { info.mutes + openMutes }
        var tapProcesses: [AudioObjectID]
        /// Start Call Recording, pressed on a call the detector noticed: the person said to record it, so only Stop
        /// Call Recording ends it. The detector ending or dropping its call, or finding one in another tab of the
        /// browser (Chrome's picture-in-picture as the person leaves the tab can look like that), doesn't.
        var pinned = false
        /// The mutes of the detector's calls this pinned recording outlived, from its start: the detector forgets
        /// them once its call is over.
        var earlierMutes: [CallInterval] = []
        /// The recording has let go of the mic, as the call app did (`holdMic`).
        var micReleased = false
        var origin: TimeInterval { recorder.origin }
    }

    init(settings: AppSettings, store: CallStore, transcriber: CallTranscriber, dependencies: Dependencies) {
        self.settings = settings
        self.store = store
        self.transcriber = transcriber
        deps = dependencies
        watch = CallWatch(sensors: dependencies.sensors)
        // Only the apps and sites on the list are followed: anything else would stand in the way of a real call.
        watch.includes = { [weak self] app in self?.listens(to: app) ?? false }
        // Only the apps whose controls are known have their windows read: the rest have nothing to tell.
        watch.readsWindow = { ![.other, .phone].contains(CallAppKind.of($0.id)) }
    }

    /// The live call, whatever its state.
    var current: CallInfo? {
        switch state {
        case .suspected(let info), .asking(let info), .recording(let info): info
        case .idle, .ending: nil
        }
    }

    /// Recording now, a call noticed or a manual one.
    var isRecording: Bool { current != nil }

    /// Recording, or finishing the recording of a call that ended (up to a minute on a long one): an update's restart
    /// waits for both.
    var isBusy: Bool { isRecording || !endings.isEmpty }

    // MARK: Watching

    /// Starts looking for calls, twice a second.
    func start() {
        guard !isWatching else { return }
        isWatching = true
        tick()
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// One look. The processes are read on a queue of their own, since asking coreaudiod about 46 of them took 125-200
    /// ms and froze the pill twice a second when done on the main thread; the detector runs here with what came back.
    /// One read at a time: a look that comes due while the last is still reading is skipped. They're only read when
    /// there may be a call to see (`CallLook`); any other look still goes through `poll`, for what waits on time alone.
    /// The timer's job; tests call it too.
    func tick() {
        guard let read = watch.sensors.processRecordsInBackground else { return poll() }
        guard !isReadingProcesses else { return }
        isReadingProcesses = true
        let look = CallLook(isFollowing: live != nil || watch.detector.followed != nil,
                            sinceFullRead: lastFullRead.map { deps.clock() - $0 })
        let isMicInUse = watch.sensors.isMicInUse
        processQueue.async { [weak self] in
            let records = look.readsEveryProcess(isMicInUse: isMicInUse) ? read() : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isReadingProcesses = false
                    if let records { self.noteFullRead(records) }
                    guard self.isWatching else { return }
                    self.poll(records: records ?? self.quietProcesses)
                }
            }
        }
    }

    private func noteFullRead(_ records: [CoreAudioHAL.ProcessRecord]) {
        lastFullRead = deps.clock()
        quietProcesses = records.map {
            CoreAudioHAL.ProcessRecord(objectID: $0.objectID, pid: $0.pid, bundleID: $0.bundleID, isRunningInput: false,
                                       isRunningOutput: false, inputDevices: [], outputDevices: [])
        }
    }

    /// Stops looking. A noticed call being recorded ends: kept if it was kept, otherwise deleted. A manual recording
    /// goes on.
    func stop() {
        guard isWatching else { return }
        isWatching = false
        timer?.invalidate()
        timer = nil
        _ = watch.stop(at: deps.clock())
        ignored = nil
        guard let live, live.app != nil else { return }
        if live.consent == .kept { end(live, status: .transcribing) } else { discardLive(ignore: false) }
    }

    /// One look: the HAL now, what the detector makes of it, the live call brought up to date. The timer's job; tests
    /// call it with their own time.
    func poll(at time: TimeInterval? = nil, records: [CoreAudioHAL.ProcessRecord]? = nil) {
        let time = time ?? deps.clock()
        lastTime = time
        handle(watch.poll(at: time, records: records), at: time)
        follow(at: time)
        holdMic()
        notices?.tick(at: time)
        transcribeDue()
    }

    // MARK: After a call

    /// A kept call that ended: with Transcribe calls set to When I Click, it waits for the person
    /// (`CallTranscriptionMode.onClick`); otherwise it's transcribed after `rejoinWindow`, unless it goes on meanwhile
    /// (`transcribeDue`). A menu bar recording, or one while calls aren't noticed, can't go on: transcribed at once.
    private func queueTranscription(_ id: UUID) {
        guard let call = store.call(id: id) else { return }
        if settings.callTranscription == .onClick {
            store.update(id) {
                $0.status = .waiting
                $0.transcribeAt = nil
            }
            log.event(.calls, "call.waiting", ["call": CallTranscriber.shortID(id), "until": "click"])
            return
        }
        guard rejoinWindow > 0, settings.callRecording != .off, !call.manual, call.bundleID != nil else {
            return transcriber.transcribe(id)
        }
        let at = deps.now().addingTimeInterval(rejoinWindow)
        store.update(id) {
            $0.status = .waiting
            $0.transcribeAt = at
        }
        log.event(.calls, "call.waiting", ["call": CallTranscriber.shortID(id), "seconds": rejoinWindow])
    }

    /// Transcribes the calls whose wait is over (`CallRecord.transcribeAt`), every look and at launch. One the live
    /// call goes on from waits for it to end: that call is joined onto it, and the two wait again as one. Nothing
    /// while a call's recording is being finished: it may be about to join onto one of them.
    func transcribeDue() {
        guard endings.isEmpty else { return }
        let now = deps.now()
        let continued = live.flatMap { live -> UUID? in
            store.continuedCall(continuedBy: live.info.bundleID, service: live.info.service,
                                pageTitle: live.info.pageTitle, manual: live.info.manual,
                                startedAt: live.info.startedAt, besides: live.info.id)?.id
        }
        for call in store.calls where call.status == .waiting {
            guard let at = call.transcribeAt, at <= now, call.id != continued,
                  !store.merging.contains(call.id) else { continue }
            log.event(.calls, "call.waited", ["call": CallTranscriber.shortID(call.id)])
            transcriber.transcribe(call.id)
        }
    }

    /// Transcribe Now on a call that waits: no more waiting for it to go on.
    func transcribeNow(callID: UUID) {
        guard store.call(id: callID)?.status == .waiting else { return }
        transcriber.transcribe(callID)
    }

    // MARK: Answers (the UI's)

    /// Yes: the live call is kept (transcribed when it ends).
    func keep() {
        keepLive(how: "keep")
    }

    /// The live call kept: answered Yes (`how` "keep"), by the Automatic setting, from the menu bar, or as the
    /// continuation of a call the app quit recording.
    private func keepLive(how: String) {
        guard var live, live.consent != .kept else { return }
        if how == "keep" {
            logEvent("call.answered", live, ["answer": "keep"])
        } else {
            logEvent("call.kept", live, ["reason": how])
        }
        live.consent = .kept
        live.confirmed = true
        self.live = live
        if !live.info.manual { notices?.confirmed(live.info.id) }
        live.recorder.update { $0.consent = .kept }
        store.upsert(record(of: live, status: .recording))
        state = .recording(live.info)
        onAnswered?(live.info.id)
    }

    /// Yes, about a call by id: the live one, or one that ended unanswered (`.unconfirmed`), which is transcribed now.
    func keep(callID: UUID) {
        if live?.info.id == callID { return keep() }
        guard let call = store.call(id: callID), call.status == .unconfirmed else { return }
        log.event(.calls, "call.answered", ["call": CallTranscriber.shortID(callID), "answer": "keep", "late": true])
        onAnswered?(callID)
        transcriber.transcribe(callID)
    }

    /// No: the live call's recording is deleted, and that call isn't recorded again.
    func discard() {
        guard let live else { return }
        logEvent("call.answered", live, ["answer": "discard"])
        discardLive()
    }

    /// No, about a call by id: the live one, or one that ended unanswered, deleted with its audio.
    func discard(callID: UUID) {
        drop(callID: callID, answer: "discard")
    }

    /// No or Never for ..., about the live call or one that ended unanswered.
    private func drop(callID: UUID, answer: String) {
        if let live, live.info.id == callID {
            logEvent("call.answered", live, ["answer": answer])
            return discardLive()
        }
        guard store.call(id: callID)?.status == .unconfirmed else { return }
        log.event(.calls, "call.answered", ["call": CallTranscriber.shortID(callID), "answer": answer, "late": true])
        onAnswered?(callID)
        store.delete(callID)
    }

    /// The question's answer, from its toast.
    func answer(_ answer: CallAnswer, callID: UUID) {
        switch answer {
        case .keep: keep(callID: callID)
        case .discard: discard(callID: callID)
        }
    }

    /// Start Call Recording, or Transcribe This Call, from the menu bar: during a noticed call (suspected or asked
    /// about), keeps it as the person's own recording, which only Stop Call Recording ends (`Live.pinned`); otherwise
    /// records the mic and everything the Mac plays.
    func startManual() {
        if var live {
            live.pinned = true
            // Asked for by name: no "is it a call?" wait for a tab that says so.
            live.classified = true
            self.live = live
            if live.consent == .kept { logEvent("call.kept", live, ["reason": "menu"]) }
            keepLive(how: "menu")
            // Recorded as asked, mic and all: a mic let go with the app is taken again now.
            return holdMic()
        }
        guard let journal = store.journal else { return }
        let id = UUID()
        let info = CallInfo(id: id, appName: Self.manualName, startedAt: deps.now(), manual: true)
        var journalInfo = CallJournal.Info(id: id, startedAt: info.startedAt, appName: info.appName, manual: true,
                                           consent: .kept)
        journalInfo.muteKnown = false
        let recorder = CallRecorder(journal: journal, info: journalInfo, origin: deps.clock(),
                                    sources: deps.makeSources(.everythingButThisApp))
        let live = Live(recorder: recorder, info: info, app: nil, consent: .kept, confirmed: true, classified: true,
                        tapProcesses: [])
        self.live = live
        // The call the detector follows now, if any, is this recording's.
        ignored = watch.detector.followed?.app
        store.upsert(record(of: live, status: .recording))
        state = .recording(info)
        logEvent("call.manual", live)
    }

    /// Stop Call Recording: ends the live recording, kept and transcribed, or deleted. That call isn't recorded again.
    func stop(keep: Bool) {
        guard let live else { return }
        logEvent("call.stopped", live, ["keep": keep])
        if let app = live.app ?? watch.detector.followed?.app { ignored = app }
        guard keep else {
            logEvent("call.answered", live, ["answer": "discard", "from": "menu"])
            return discardLive()
        }
        if live.consent != .kept { keepLive(how: "menu") }
        guard let kept = self.live else { return }
        end(kept, status: .transcribing)
    }

    /// The store deleted calls: one being recorded stops and goes.
    func removed(_ ids: [UUID]) {
        guard let live, ids.contains(live.info.id) else { return }
        if let app = live.app { ignored = app }
        live.recorder.discard()
        self.live = nil
        state = .idle
        notices?.dropped()
    }

    /// Returns once every ended call is in the store: tests.
    func waitForEndings() async {
        while let task = endings.values.first { await task.value }
    }

    // MARK: Events

    /// The detector's events, in order. When a browser's call ends because another of its tabs holds one now, that
    /// call is suspected from when its tab began recording, which can be before now: its recording starts there,
    /// copying the ended call's recording up to now (`CallRecorder.init(carrying:)`), so both keep the seconds
    /// their tabs recorded side by side. The tap takes the whole browser, so nothing else has them.
    private func handle(_ events: [CallDetector.Event], at time: TimeInterval) {
        // The recording of a call that just ended or dropped in this step, for the next one in its app.
        var handedOver: (app: CallApp, recorder: CallRecorder)?
        discardsLater = []
        defer {
            for recorder in discardsLater ?? [] { recorder.discard() }
            discardsLater = nil
        }
        for event in events {
            switch event {
            case .suspected(let app, let at):
                guard live == nil, mayRecord(app) else { continue }
                let carrying = handedOver.flatMap { $0.app == app && at < time ? $0.recorder : nil }
                begin(app, at: time, from: at, carrying: carrying)
            case .dropped(let app, _):
                if ignored == app { ignored = nil }
                guard var live, live.app == app else { continue }
                if live.pinned {
                    live.earlierMutes = live.mutes
                    self.live = live
                    logEvent("call.pinned", live, ["detector": "dropped"])
                    continue
                }
                handedOver = (app, live.recorder)
                logEvent("call.dropped", live, ["reason": "notACall"])
                if live.consent == .kept { end(live, status: .transcribing) } else { discardLive(ignore: false) }
            case .started(let call):
                if live == nil, mayRecord(call.app) { begin(call.app, at: time) }
                guard var live, live.app == call.app, !live.pinned else { continue }
                live.confirmed = true
                self.live = live
                logEvent("call.started", live, ["classified": live.classified])
                if live.classified { confirm() }
            case .ended(let call):
                if ignored == call.app { ignored = nil }
                guard var live, live.app == call.app else { continue }
                if live.pinned {
                    // Recorded on until Stop; what the detector knew of the mutes stays with it.
                    live.info.mutes = live.earlierMutes + intervals(call.mutes, origin: live.origin)
                    live.openMutes = []
                    live.earlierMutes = live.info.mutes
                    live.mutedSince = nil
                    self.live = live
                    let mutes = live.info.mutes
                    live.recorder.update { $0.mutes = mutes }
                    logEvent("call.pinned", live, ["detector": "ended"])
                    continue
                }
                handedOver = (call.app, live.recorder)
                live.info.mutes = intervals(call.mutes, origin: live.origin)
                live.openMutes = []
                // The call ended at its app's last mic or sound, a second kept after it: not after the minute of
                // silence that told it was over.
                live.endsAt = max(0, call.lastAudioAt - live.origin) + Self.endPadding
                self.live = live
                let mutes = live.info.mutes
                live.recorder.update { $0.mutes = mutes }
                switch live.consent {
                case .kept: end(live, status: .transcribing)
                case .asking:
                    logEvent("call.answered", live, ["answer": "unanswered"])
                    end(live, status: .unconfirmed)
                case .suspected:
                    logEvent("call.dropped", live, ["reason": "endedUnconfirmed"])
                    discardLive(ignore: false)
                }
            case .micReleased, .micBack:
                break
            }
        }
    }

    private func mayRecord(_ app: CallApp) -> Bool {
        settings.callRecording != .off && ignored != app && store.journal != nil && isListed(app)
    }

    /// Whether `app`'s mic and sound are heard at all: one on the list (`isListed`), and a call already followed, to
    /// its end.
    private func listens(to app: CallApp) -> Bool {
        watch.detector.followed?.app == app || isListed(app)
    }

    /// An app on the list; a browser while a tab of a site on the list is in a call or holds the mic (the extension
    /// says). Never GarageBand and the like.
    private func isListed(_ app: CallApp) -> Bool {
        guard !CallDenylist.denies(app) else { return false }
        guard Self.isBrowser(app) else { return settings.callSources.records(app) }
        return deps.sensors.pages(app)?.hasCall(recordedBy: settings.callSources) ?? false
    }

    /// Whether the browser call's tab is a site on the list: by its host when the extension told it; a tab only read
    /// off the tab strip, while a tab of a listed site is in a call or holds the mic.
    private func isListed(_ tab: CallDetector.Tab, in app: CallApp) -> Bool {
        if let host = tab.host { return settings.callSources.records(host: host) }
        return deps.sensors.pages(app)?.hasCall(recordedBy: settings.callSources) ?? false
    }

    private static func isBrowser(_ app: CallApp) -> Bool { CallAppKind.of(app.id) == .browser }

    /// Starts recording `app`'s call at `time`: its mic and a tap of all its processes. With `carrying`, the
    /// recording of the call `app` just had, the call is recorded `from` when the detector says it began (at most
    /// `carryLimit` back, not before that recording's start), its first seconds copied from that recording.
    private func begin(_ app: CallApp, at time: TimeInterval, from start: TimeInterval? = nil,
                       carrying: CallRecorder? = nil) {
        guard let journal = store.journal else { return }
        let origin = carrying.map { max(start ?? time, $0.origin, time - Self.carryLimit) }.map { min($0, time) } ?? time
        let kind = CallAppKind.of(app.id)
        let info = CallInfo(id: UUID(), appName: deps.appName(app), bundleID: app.id, service: kind.service,
                            startedAt: deps.now().addingTimeInterval(origin - time),
                            muteKnown: kind.service?.releasesMicOnMute == true)
        var journalInfo = CallJournal.Info(id: info.id, startedAt: info.startedAt, appName: info.appName,
                                           bundleID: app.id, service: info.service, consent: .suspected)
        journalInfo.muteKnown = info.muteKnown
        let processes = watch.processes[app] ?? []
        let recorder = CallRecorder(journal: journal, info: journalInfo, origin: origin,
                                    sources: deps.makeSources(.processes(processes)),
                                    carrying: origin < time ? carrying : nil)
        // A browser waits for its call tab to be a listed site's.
        let classified = !Self.isBrowser(app)
        let suspected = Live(recorder: recorder, info: info, app: app, consent: .suspected, classified: classified,
                             tapProcesses: processes)
        live = suspected
        state = .suspected(info)
        Log.audio.info("Recording a possible call in \(info.appName, privacy: .public)")
        logEvent("call.suspected", suspected, ["muteKnown": info.muteKnown,
                                               "carried": origin < time ? (time - origin).rounded() : nil])
    }

    /// The call is confirmed and known: ask about it, or keep it.
    private func confirm() {
        guard var live, live.consent == .suspected else { return }
        if settings.callRecording == .automatic {
            notices?.detected(title: live.info.title, at: lastTime)
            return keepLive(how: "automatic")
        }
        // The app was quit (or reinstalled) during this call, which the person kept: it goes on kept, and is joined
        // onto what was recorded before once it ends (`CallStore.adopt`).
        if let earlier = store.continuedCall(continuedBy: live.info.bundleID, service: live.info.service,
                                               pageTitle: live.info.pageTitle, manual: live.info.manual,
                                               startedAt: live.info.startedAt) {
            logEvent("call.continues", live, ["earlier": CallTranscriber.shortID(earlier.id)])
            notices?.detected(title: live.info.title, at: lastTime)
            return keepLive(how: "continuation")
        }
        live.consent = .asking
        self.live = live
        live.recorder.update { $0.consent = .asking }
        state = .asking(live.info)
        notices?.confirmed(live.info.id)
        logEvent("call.asked", live)
        onAsk?(live.info)
    }

    // MARK: Following

    /// The live call brought up to date from the detector and the window reads: mutes, a browser's tab, other tabs'
    /// sound, the app's processes for the tap.
    private func follow(at time: TimeInterval) {
        guard var live, let app = live.app else { return }
        let before = live
        if let followed = watch.detector.followed, followed.app == app {
            var open: [TimeInterval] = []
            if let since = followed.mutedSince { open.append(since) }
            if followed.micReleaseIsMute, let since = followed.micReleasedAt { open.append(since) }
            live.info.mutes = live.earlierMutes + intervals(followed.mutes, origin: live.origin)
            live.openMutes = intervals(open.map { $0...max($0, time) }, origin: live.origin)
            // From when the detector says the mute began, not when it was seen: the journal still holds that audio.
            live.mutedSince = open.min().map { max(0, $0 - live.origin) }
            if let tab = followed.tab, Self.isBrowser(app) {
                let listed = isListed(tab, in: app)
                if !live.pinned, !listed, tab.host != nil {
                    Log.audio.info("Not recorded: the call's site isn't on the list")
                    logEvent("call.dropped", live, ["reason": "notListed"])
                    return discardLive()
                }
                // A listed site's tab using the mic, or titled like a call service. The call keeps the page it was
                // first found on: a tab retitled mid-call (another Slack channel) is still this call (`CallDetector`),
                // named where it began. Once its service is known, its page is the one that said so.
                if listed, tab.service != nil || tab.recording?.hasMic == true {
                    if live.info.pageTitle == nil || live.info.service != tab.service { live.info.pageTitle = tab.page }
                    live.info.service = tab.service
                    live.classified = true
                }
            }
        }
        if !live.classified, time - live.origin >= Self.classifyWithin {
            Log.audio.info("Not a call: no tab of a listed site in the browser uses the microphone")
            logEvent("call.dropped", live, ["reason": "noCallTab"])
            return discardLive()
        }
        live.info.muteKnown = live.info.service?.releasesMicOnMute == true || watch.muteEverKnown
        if Self.isBrowser(app), let read = watch.lastRead {
            if read.otherTabPlaysAudio, live.otherAudioSince == nil {
                live.otherAudioSince = time
            } else if !read.otherTabPlaysAudio, let since = live.otherAudioSince {
                live.otherAudio.append(CallInterval(start: max(0, since - live.origin), end: time - live.origin))
                live.otherAudioSince = nil
            }
        }
        let processes = watch.processes[app] ?? []
        if !processes.isEmpty, processes != live.tapProcesses {
            live.tapProcesses = processes
            live.recorder.retarget(processes)
        }
        self.live = live
        if live.consent != .suspected { notices?.observe(muteObservation(of: live), title: live.info.title, at: time) }
        guard live.info != current || live.openMutes != before.openMutes || live.otherAudio != before.otherAudio
                || live.otherAudioSince != before.otherAudioSince || live.mutedSince != before.mutedSince else { return }
        let info = live.info
        let mutes = live.mutes, mutedSince = live.mutedSince
        let other = otherAudio(of: live, at: time)
        live.recorder.update {
            $0.mutes = mutes
            $0.mutedSince = mutedSince
            $0.muteKnown = info.muteKnown
            $0.service = info.service
            $0.pageTitle = info.pageTitle
            $0.otherBrowserAudio = other
        }
        // Published only when it says something new: the Hub and the menu bar follow it.
        if info != current {
            switch state {
            case .suspected: state = .suspected(info)
            case .asking: state = .asking(info)
            case .recording: state = .recording(info)
            case .idle, .ending: break
            }
        }
        if live.confirmed, live.classified, !before.classified { confirm() }
    }

    /// While the call's app has let go of the mic (`CallDetector.callLetGoOfMic`: Telegram muted, another app leaving
    /// or gone silent), the recording lets go of it too, so the mic light macOS shows isn't on because of this app; its
    /// mic track is silence meanwhile, the other side recorded on. The moment the app takes the mic again, so does the
    /// recording. A manual recording, and a call the person started recording from the menu bar (`pinned`, which
    /// records everything until Stop), keep the mic. When the call ends, the recording just stops (`end`), let go or
    /// not.
    private func holdMic() {
        guard var live, let app = live.app else { return }
        let letGo = !live.pinned && watch.detector.call?.app == app && watch.detector.callLetGoOfMic
        guard letGo != live.micReleased else { return }
        live.micReleased = letGo
        self.live = live
        if letGo {
            // A mute (Telegram's), or the app leaving or gone silent.
            let mute = watch.detector.call.map { $0.micReleaseIsMute && $0.micReleased } ?? false
            logEvent("call.micReleased", live, ["mute": mute])
            return live.recorder.releaseMic()
        }
        let info = live.info
        live.recorder.retakeMic { [weak self] outcome in
            Task { @MainActor in self?.logRetake(outcome, of: info) }
        }
    }

    /// How taking the mic again went: how long until its audio came, or a start that failed.
    private func logRetake(_ outcome: MicRetake, of info: CallInfo) {
        switch outcome {
        case .delivered(let seconds, let failures):
            logEvent("call.micRetaken", info, ["ms": Int((seconds * 1000).rounded()), "failures": failures > 0 ? failures : nil])
        case .failed(let attempt):
            logEvent("call.micRetakeFailed", info, ["attempt": attempt])
        }
    }

    // MARK: Ending

    /// The recording stops; its call goes to the store as `status` (`.transcribing` is transcribed then).
    /// A mute still going on lasts to the end: the journal silences the mic up to its last sample.
    private func end(_ live: Live, status: CallStatus) {
        var live = live
        let now = max(deps.clock(), lastTime)
        live.info.mutes = live.mutes
        live.openMutes = []
        if let since = live.mutedSince {
            live.info.mutes = CallInterval.union(live.info.mutes + [CallInterval(start: since, end: now - live.origin)])
        }
        let mutes = live.info.mutes, mutedSince = live.mutedSince
        live.recorder.update {
            $0.mutes = mutes
            $0.mutedSince = mutedSince
        }
        self.live = nil
        state = .ending
        let fallback = journalInfo(of: live)
        let other = otherAudio(of: live, at: deps.clock())
        let id = live.info.id
        let endsAt = live.endsAt
        let endedAt = endsAt.map { live.info.startedAt.addingTimeInterval($0) } ?? deps.now()
        if status != .unconfirmed { onAnswered?(id) }
        // The Calls tab says it ended, and its length stops, while its recording is finished (`CallStatusLine`).
        if store.call(id: id) != nil { store.update(id) { $0.endedAt = endedAt } }
        // Said at once: finishing the recording (echo removal, encoding) takes a while on a long call, up to a minute.
        notices?.ended(seconds: endsAt ?? max(0, now - live.origin), transcribing: status == .transcribing, at: now)
        endings[id] = Task { [weak self] in
            guard let self else { return }
            var info = await live.recorder.finish() ?? fallback
            info.otherBrowserAudio = other
            info.mutes = mutes
            info.mutedSince = mutedSince
            info.endsAt = endsAt
            let record = await self.store.adopt(info, status: status, endedAt: endedAt)
            let tapProblem: String? = record.remoteProblem.map { $0 == CallStore.silentTapMessage ? "silent" : "other" }
            self.log.event(.calls, "call.ended", [
                "call": CallTranscriber.shortID(id), "status": status.rawValue,
                "joinedOnto": record.id == id ? nil : CallTranscriber.shortID(record.id),
                "seconds": record.duration, "mic": record.micFile == nil ? nil : record.micSeconds,
                "remote": record.remoteFile == nil ? nil : record.remoteSeconds,
                "mutes": info.mutes.count, "muteKnown": info.muteKnown, "tapProblem": tapProblem,
                "micProblem": info.micProblem == nil ? nil : true,
            ])
            // A continuation joined onto the call it goes on from: that one waits, whole.
            if status == .transcribing { self.queueTranscription(record.id) }
            self.endings[id] = nil
            if self.state == .ending { self.state = .idle }
            Log.audio.info("Call recording ended (\(status.rawValue, privacy: .public))")
        }
    }

    /// The live recording and everything it recorded go; its call isn't recorded again (unless it was a suspicion
    /// that just dropped: then there's nothing to ignore).
    private func discardLive(ignore: Bool = true) {
        guard let live else { return }
        if ignore, let app = live.app { ignored = app }
        if discardsLater != nil { discardsLater?.append(live.recorder) } else { live.recorder.discard() }
        self.live = nil
        state = .idle
        notices?.dropped()
        if store.call(id: live.info.id) != nil { store.delete(live.info.id) }
        onAnswered?(live.info.id)
    }

    // MARK: Helpers

    /// What can be seen of the live call's mute now, and how: Telegram's mic, the Mute button, Zoom's menu; a
    /// browser tab in the background. Nothing for an app nobody knows the controls of.
    private func muteObservation(of live: Live) -> CallNotices.MuteObservation {
        guard let app = live.app else { return .init() }
        let kind = CallAppKind.of(app.id)
        let followed = watch.detector.followed.flatMap { $0.app == app ? $0 : nil }
        let service = live.info.service ?? followed?.service
        if let service, service.releasesMicOnMute, followed?.toldByPage != true {
            guard let followed else { return .init() }
            return .init(muted: followed.micReleasedAt != nil, source: .micRelease(service.name))
        }
        guard let read = watch.lastRead else { return .init() }
        let source: CallNotices.MuteSource = read.fromPage ? .page : kind == .zoomDesktop ? .zoomMenu : .button
        switch read.read.state {
        case .muted: return .init(muted: true, source: source)
        case .live: return .init(muted: false, source: source)
        case .unknown(let reason):
            if reason == CallMuteReader.tabNotActive { return .init(hiddenTab: CallNotices.tabName(service)) }
            return .init()
        }
    }

    /// An event about the live call: its id, app and service (never a page's title), then `fields`.
    private func logEvent(_ name: String, _ live: Live, _ fields: KeyValuePairs<String, (any DiagnosticValue)?> = [:]) {
        logEvent(name, live.info, fields)
    }

    private func logEvent(_ name: String, _ info: CallInfo, _ fields: KeyValuePairs<String, (any DiagnosticValue)?> = [:]) {
        var all = [DiagnosticField("call", CallTranscriber.shortID(info.id)),
                   DiagnosticField("app", info.manual ? "manual" : (info.bundleID ?? "unknown"))]
        if let service = info.service { all.append(DiagnosticField("service", service.rawValue)) }
        all += fields.compactMap { key, value in value.map { DiagnosticField(key, $0.diagnosticText) } }
        log.event(.calls, name, fields: all)
    }

    private func intervals(_ ranges: [ClosedRange<TimeInterval>], origin: TimeInterval) -> [CallInterval] {
        ranges.compactMap { range in
            let end = range.upperBound - origin
            guard end > 0 else { return nil }
            return CallInterval(start: max(0, range.lowerBound - origin), end: end)
        }
    }

    private func otherAudio(of live: Live, at time: TimeInterval) -> [CallInterval] {
        live.otherAudio + (live.otherAudioSince.map { [CallInterval(start: max(0, $0 - live.origin), end: time - live.origin)] } ?? [])
    }

    private func journalInfo(of live: Live) -> CallJournal.Info {
        var info = CallJournal.Info(id: live.info.id, startedAt: live.info.startedAt, appName: live.info.appName,
                                    bundleID: live.info.bundleID, service: live.info.service,
                                    pageTitle: live.info.pageTitle, manual: live.info.manual, consent: live.consent)
        info.mutes = live.mutes
        info.mutedSince = live.mutedSince
        info.muteKnown = live.info.muteKnown
        return info
    }

    private func record(of live: Live, status: CallStatus) -> CallRecord {
        var record = journalInfo(of: live).record(status: status)
        record.otherBrowserAudio = live.otherAudio
        return record
    }
}
