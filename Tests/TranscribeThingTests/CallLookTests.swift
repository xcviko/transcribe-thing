import Foundation
import Testing
@testable import TranscribeThing

/// What a look for calls asks coreaudiod (`CallLook`): every process only when there may be a call to see, and a call
/// noticed all the same.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct CallLookTests {
    @Test func everyProcessIsReadWhenThereMayBeACall() {
        func reads(following: Bool = false, since: TimeInterval? = 0.5, micInUse: Bool = false) -> Bool {
            CallLook(isFollowing: following, sinceFullRead: since).readsEveryProcess { micInUse }
        }
        #expect(!reads(), "no mic in use, nothing followed: nothing to find")
        #expect(reads(micInUse: true))
        #expect(reads(following: true), "a muted call may have no mic in use, and silence is what ends one")
        #expect(reads(since: nil), "the first look")
        #expect(!reads(since: 4.5) && reads(since: 5), "a mic that doesn't say it's in use")
    }

    /// A made-up coreaudiod, asked off the main thread as the real one is.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [CoreAudioHAL.ProcessRecord] = []
        private var micInUse = false
        private var reads = 0

        var fullReads: Int { lock.withLock { reads } }

        /// What Telegram does, and whether the mic says it's in use.
        func telegram(mic: Bool, sound: Bool, micInUse: Bool) {
            lock.withLock {
                records = [CoreAudioHAL.ProcessRecord(objectID: 10, pid: 100, bundleID: "ru.keepcoder.Telegram",
                                                      isRunningInput: mic, isRunningOutput: sound, inputDevices: [],
                                                      outputDevices: [])]
                self.micInUse = micInUse
            }
        }

        func processRecords() -> [CoreAudioHAL.ProcessRecord] {
            lock.withLock {
                reads += 1
                return records
            }
        }

        func isMicInUse() -> Bool { lock.withLock { micInUse } }
    }

    /// A monitor over a `Mac`, its clock the test's.
    @MainActor private final class Rig {
        let mac = Mac()
        let paths = AppPaths.temporary()
        var time: TimeInterval = 0
        /// Looks the monitor has taken in.
        private(set) var looks = 0
        /// How many times a process's app was looked up.
        private(set) var lookups = 0
        private(set) var monitor: CallMonitor!

        init() {
            let settings = AppSettings.inMemory()
            settings.callRecording = .ask
            settings.callSources = .defaults
            let store = CallStore(paths: paths, settings: settings)
            store.load()
            let transcriber = CallTranscriber(store: store) { _, _, _, _ in CloudResult(text: "[]") }
            let sensors = CallWatch.Sensors(
                processRecords: { [] },
                processRecordsInBackground: { [mac] in mac.processRecords() },
                isMicInUse: { [mac] in mac.isMicInUse() },
                app: { [unowned self] in
                    lookups += 1
                    return CallApp(bundleID: $0.bundleID)
                },
                pids: { _ in [] },
                // Asked once at every look.
                canReadWindows: { [unowned self] in
                    looks += 1
                    return false
                },
                readWindow: { _, _, _, _ in }, releaseWindows: {})
            monitor = CallMonitor(settings: settings, store: store, transcriber: transcriber, dependencies: .init(
                sensors: sensors, clock: { [unowned self] in time }, now: { Date(timeIntervalSince1970: 1_790_000_000) },
                makeSources: { _ in [.mic: FakeSource(), .remote: FakeSource()] }, appName: { $0.id }))
        }

        /// One more look, handled.
        func look() async throws {
            let before = looks
            monitor.tick()
            try await waitUntil(timeout: .seconds(10)) { looks > before }
        }
    }

    @Test func aCallIsNoticedWithoutReadingEveryProcessAllDay() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.paths.root) }
        rig.mac.telegram(mic: false, sound: false, micInUse: false)
        rig.monitor.start()
        try await waitUntil(timeout: .seconds(10)) { rig.looks > 0 }
        for _ in 0..<3 { try await rig.look() }
        #expect(rig.mac.fullReads == 1, "the first look only, while no mic is in use")
        #expect(rig.lookups == 1, "Telegram's process stays known")

        // The mic says it's in use: noticed at the next look.
        rig.mac.telegram(mic: true, sound: true, micInUse: true)
        try await rig.look()
        try await rig.look()
        guard case .suspected = rig.monitor.state else { Issue.record("not noticed"); return }
        #expect(rig.lookups == 1)

        // Followed: every look is a full one, whatever the mic says.
        rig.mac.telegram(mic: false, sound: true, micInUse: false)
        let reads = rig.mac.fullReads
        // One more than counted: the timer's own look may be under way.
        for _ in 0..<3 { try await rig.look() }
        #expect(rig.mac.fullReads >= reads + 2)
        rig.monitor.stop()
        #expect(rig.monitor.state == .idle)
    }

    /// A headset that doesn't say it's in use: the call is noticed at the next full look, 5 s after the last at most.
    @Test func aCallOnAMicThatDoesntSayIsNoticedALittleLater() async throws {
        let rig = Rig()
        defer { try? FileManager.default.removeItem(at: rig.paths.root) }
        rig.monitor.start()
        try await waitUntil(timeout: .seconds(10)) { rig.looks > 0 }
        rig.mac.telegram(mic: true, sound: true, micInUse: false)
        rig.time = 4.5
        try await rig.look()
        #expect(rig.monitor.state == .idle && rig.mac.fullReads == 1)
        rig.time = 5
        try await rig.look()
        try await rig.look()
        guard case .suspected = rig.monitor.state else { Issue.record("not noticed"); return }
        rig.monitor.stop()
    }
}
