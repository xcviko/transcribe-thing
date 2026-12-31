import AVFAudio
import CoreAudio
import Foundation

/// A call's mic track: a capture of its own (`CaptureSession`, nothing ducked, no level meter) on the calls' mic
/// (`AppSettings.callMicrophoneUID`: macOS's default input unless one is picked, as call apps take it), separate from
/// dictation's, which keeps its own (two clients of one mic are fine), at 16 kHz and at the
/// listening rate (`Recording.listeningRate`). Its audio is taken
/// out of the session as it comes (`takeSamples`), so an hour never piles up in memory. A mic that fails or goes
/// away is opened again every `retryAfter` seconds until the call ends; the gap stays silent on the call's clock.
///
/// It follows the call: when macOS's default input changes meanwhile (AirPods put in halfway), or a picked mic comes
/// back, the capture moves to the mic a fresh start would pick (`follow`), a moment later, once the change has settled.
///
/// While the call app has let go of the mic (`release`: Telegram muted), the capture is closed too, so nothing of this
/// app keeps the mic open and macOS can turn its mic light off. The track goes on meanwhile as digital silence, from
/// where its audio ended up to each drain: as long as if the mic had kept recording, so it stays in line with the other
/// side's. `retake` opens a mic again at once, the one a fresh start picks now (AirPods may have come or gone
/// meanwhile); a start that fails is tried again after each of `retakeBackoff`, then every `retryAfter`, for as long as
/// the call lasts.
final class MicTrackSource: CallTrackSource, @unchecked Sendable {
    static let retryAfter: TimeInterval = 5
    /// How soon a start that failed after a retake is tried again, one after another; then every `retryAfter`.
    static let retakeBackoff: [TimeInterval] = [0.2, 0.5, 1, 2]
    /// How long after the inputs change the mic is picked again: AirPods connecting change them several times over.
    static let settleAfter: TimeInterval = 0.5

    /// What the source asks of the system, replaceable in tests (no real mic).
    struct Hardware: Sendable {
        var isAuthorized: @Sendable () -> Bool = { AudioRecorder.isMicrophoneAuthorized }
        var defaultInputUID: @Sendable () -> String? = { CoreAudioHAL.defaultInputUID() }
        /// The devices the capture picks from and the inputs it opens.
        var capture: CaptureSession.Hardware = .live
        /// The capture's timeouts; the mic it prefers is the source's.
        var options = CaptureSession.Options()
        /// `AudioClock` time: how far the silence goes while the mic is let go.
        var clock: @Sendable () -> TimeInterval = { AudioClock.now() }
        var retryAfter: TimeInterval = MicTrackSource.retryAfter
        var retakeBackoff: [TimeInterval] = MicTrackSource.retakeBackoff
        /// Calls the handler, on the queue, whenever the inputs or the default one change, until what it returns is
        /// called.
        var observeInputs: @Sendable (DispatchQueue, @escaping @Sendable () -> Void) -> @Sendable () -> Void
            = { queue, changed in
                let listeners = HALListenerSet(queue: queue)
                listeners.add(CoreAudioHAL.systemObject, kAudioHardwarePropertyDefaultInputDevice, handler: changed)
                listeners.add(CoreAudioHAL.systemObject, kAudioHardwarePropertyDevices, handler: changed)
                return { listeners.invalidate() }
            }
        var settleAfter: TimeInterval = MicTrackSource.settleAfter

        static let live = Hardware()
    }

    private let preferredUID: String?
    private let hardware: Hardware
    private let queue = DispatchQueue(label: "dev.transcribe-thing.calls.mic", qos: .userInitiated)
    private let lock = NSLock()
    // Lock state.
    private var session: CaptureSession?
    private var pending: [TimedAudio] = []
    private var stopped = false
    private var lastProblem: String?
    /// The call app has let go of the mic, and so has this source.
    private var released = false
    /// Moves on with each open, release and retake: a retry or a session's event from before one is stale.
    private var epoch = 0
    /// `AudioClock` time just past the last sample handed over: where the track has reached. nil before any.
    private var reached: TimeInterval?
    /// A retake whose audio hasn't come yet.
    private var retaking: Retaking?
    /// Stops watching the inputs (`Hardware.observeInputs`).
    private var stopObserving: (@Sendable () -> Void)?
    /// On `queue`: the inputs changed and `follow` is on its way.
    private var isSettling = false

    private struct Retaking {
        /// When it was asked for.
        var since: TimeInterval
        /// The starts that failed since.
        var failures = 0
        var report: @Sendable (MicRetake) -> Void
    }

    init(preferredUID: String?, hardware: Hardware = .live) {
        self.preferredUID = preferredUID
        self.hardware = hardware
    }

    var problem: String? { lock.withLock { lastProblem } }

    func start() {
        let epoch = lock.withLock { self.epoch }
        queue.async {
            let stopObserving = self.hardware.observeInputs(self.queue) { [weak self] in self?.inputsChanged() }
            let isOver = self.lock.withLock { () -> Bool in
                if !self.stopped { self.stopObserving = stopObserving }
                return self.stopped
            }
            guard !isOver else { return stopObserving() }
            self.open(epoch)
        }
    }

    func drain() -> [TimedAudio] {
        lock.withLock {
            if let taken = session?.takeSamples() {
                hand(TimedAudio(samples: taken.samples, listening: taken.listening, start: taken.start))
            }
            if released { fillSilence(to: hardware.clock()) }
            defer { pending = [] }
            return pending
        }
    }

    func stop() {
        let stopObserving = lock.withLock { () -> (@Sendable () -> Void)? in
            // Let go to the end: silent up to now, as a mic that recorded on would be.
            if released { fillSilence(to: hardware.clock()) }
            stopped = true
            retaking = nil
            closeSession()
            defer { self.stopObserving = nil }
            return self.stopObserving
        }
        stopObserving?()
    }

    func release() {
        let letGo = lock.withLock { () -> Bool in
            guard !stopped, !released else { return false }
            released = true
            epoch += 1
            retaking = nil
            closeSession()
            return true
        }
        if letGo { Log.audio.info("Call mic let go: the call app let go of it") }
    }

    func retake(_ report: @escaping @Sendable (MicRetake) -> Void) {
        let epoch = lock.withLock { () -> Int? in
            guard !stopped, released else { return nil }
            let now = hardware.clock()
            // Silent up to now; the new capture's audio, stamped from its first sample, goes on from there.
            fillSilence(to: now)
            released = false
            self.epoch += 1
            retaking = Retaking(since: now, report: report)
            return self.epoch
        }
        guard let epoch else { return }
        Log.audio.info("Call mic taken again: the call app took it")
        queue.async { self.open(epoch) }
    }

    // MARK: Private

    /// The inputs changed, or the default one did. On `queue`.
    private func inputsChanged() {
        guard !isSettling else { return }
        isSettling = true
        queue.asyncAfter(deadline: .now() + hardware.settleAfter) { [weak self] in
            self?.isSettling = false
            self?.follow()
        }
    }

    /// Moves the capture to the mic a fresh start would pick now, if that's another one. Nothing while the mic is let
    /// go (`retake` picks afresh) or a start is being tried again (so does that).
    private func follow() {
        let open = lock.withLock { () -> (device: String, epoch: Int)? in
            guard !stopped, !released, let session else { return nil }
            return (session.device.id, epoch)
        }
        guard let open,
              let choice = InputDevicePolicy.choose(preferredUID: preferredUID, defaultUID: hardware.defaultInputUID(),
                                                    devices: hardware.capture.inputRecords().map(\.device)),
              choice.device.id != open.device else { return }
        let moves = lock.withLock { () -> Bool in
            guard !stopped, !released, epoch == open.epoch else { return false }
            closeSession()
            return true
        }
        guard moves else { return }
        Log.audio.info("Call mic moves to \(choice.device.name, privacy: .public)")
        self.open(open.epoch)
    }

    /// Opens the mic a fresh start would pick, unless a release, a retake or the stop came since `expected`.
    private func open(_ expected: Int) {
        let mine = lock.withLock { () -> Int? in
            guard !stopped, !released, epoch == expected else { return nil }
            epoch += 1
            return epoch
        }
        guard let mine else { return }
        guard hardware.isAuthorized() else { return failed(mine, "No permission to use the microphone", retry: false) }
        let records = hardware.capture.inputRecords()
        guard let choice = InputDevicePolicy.choose(preferredUID: preferredUID, defaultUID: hardware.defaultInputUID(),
                                                    devices: records.map(\.device)),
              let record = records.first(where: { $0.device.id == choice.device.id }) else {
            return failed(mine, "No microphone")
        }
        var options = hardware.options
        options.preferredUID = preferredUID
        options.listeningRate = Recording.listeningRate
        let session = CaptureSession(device: record, options: options, meter: nil,
                                     hardware: hardware.capture) { [weak self] event in
            self?.handle(event, epoch: mine)
        }
        let opened = lock.withLock { () -> Bool in
            guard !stopped, !released, epoch == mine else { return false }
            self.session = session
            return true
        }
        guard opened else { return }
        session.start()
        Log.audio.info("Call mic capture on \(record.device.name, privacy: .public)")
        DiagnosticLog.shared.event(.calls, "call.mic", [
            "device": record.device.transport.diagnosticText, "picked": choice.reason == .selected])
    }

    private func handle(_ event: CaptureSessionEvent, epoch mine: Int) {
        let reason: String
        switch event {
        case .firstBuffer:
            let heard = lock.withLock { () -> (retaking: Retaking, at: TimeInterval)? in
                guard epoch == mine, let retaking else { return nil }
                self.retaking = nil
                return (retaking, hardware.clock())
            }
            if let heard {
                heard.retaking.report(.delivered(seconds: max(0, heard.at - heard.retaking.since),
                                                 failures: heard.retaking.failures))
            }
            return
        case .switchedDevice: return
        case .startFailed(let detail), .noAudio(let detail): reason = detail
        case .deviceLost: reason = "The microphone went away"
        }
        let current = lock.withLock { () -> Bool in
            guard epoch == mine, !stopped, !released else { return false }
            closeSession()
            return true
        }
        guard current else { return }
        Log.audio.error("Call mic capture lost: \(reason, privacy: .public)")
        failed(mine, reason)
    }

    /// Open number `mine` failed: noted, told to a retake still waiting for audio, and tried again: soon after a
    /// retake (`retakeBackoff`), every `retryAfter` otherwise.
    private func failed(_ mine: Int, _ reason: String, retry: Bool = true) {
        typealias Outcome = (delay: TimeInterval, attempt: Int, report: (@Sendable (MicRetake) -> Void)?)
        let outcome = lock.withLock { () -> Outcome? in
            guard epoch == mine, !stopped, !released else { return nil }
            lastProblem = reason
            guard var retaking else { return (hardware.retryAfter, 0, nil) }
            retaking.failures += 1
            self.retaking = retaking
            let backoff = hardware.retakeBackoff
            let delay = retaking.failures <= backoff.count ? backoff[retaking.failures - 1] : hardware.retryAfter
            return (delay, retaking.failures, retaking.report)
        }
        guard let outcome else { return }
        outcome.report?(.failed(attempt: outcome.attempt))
        guard retry else { return }
        queue.asyncAfter(deadline: .now() + outcome.delay) { [weak self] in self?.open(mine) }
    }

    /// Keeps what the session captured and lets it go. Lock held.
    private func closeSession() {
        guard let session else { return }
        if let taken = session.takeSamples() {
            hand(TimedAudio(samples: taken.samples, listening: taken.listening, start: taken.start))
        }
        let rest = session.finishNow(discard: false)
        let restListening = session.takeListening()
        if !rest.isEmpty || !restListening.isEmpty { hand(TimedAudio(samples: rest, listening: restListening, start: nil)) }
        self.session = nil
    }

    /// `audio` on its way to the journal: the track reaches past it. Lock held.
    private func hand(_ audio: TimedAudio) {
        pending.append(audio)
        let seconds = Double(audio.samples.count) / Recording.sampleRate
        if let start = audio.start {
            reached = start + seconds
        } else if let reached {
            self.reached = reached + seconds
        }
    }

    /// Digital silence from where the track has reached up to `time`, at both rates; none before its first audio, so a
    /// mic that never gave any still has no track. Lock held.
    private func fillSilence(to time: TimeInterval) {
        guard let from = reached else { return }
        let count = Int(((time - from) * Recording.sampleRate).rounded(.down))
        guard count > 0 else { return }
        let listening = Int((Double(count) / Recording.sampleRate * Recording.listeningRate).rounded())
        hand(TimedAudio(samples: [Float](repeating: 0, count: count),
                        listening: [Float](repeating: 0, count: listening), start: from))
    }
}
