import AVFoundation
import Foundation

/// Plays Read Aloud's speech as it streams in: 16-bit mono PCM from Fish Audio, kept whole in memory (so the player can
/// go back), played through AVAudioEngine with a time-pitch unit for the speed. Where it stands comes from the buffers
/// played back, and between them from the clock.
///
/// The output takes about 0.3 s to start (AirPods), so it isn't started for every play: it comes up while the first sound
/// is on its way, and stays up through pauses and seeks (`idleLimit`). Off the main thread, which it would hold up.
@MainActor
final class ReadAloudPlayer {
    static let sampleRate = FishAudioClient.sampleRate
    /// Audio it waits for before it starts, or goes on after running dry: the next bytes may take a moment.
    static let preroll = Int(sampleRate * 0.6)
    /// What it needs to go on from where it's been put (played again, moved along the bars): it's there already.
    static let handRoll = Int(sampleRate * 0.25)
    /// What the node is given at a time, and how far ahead of what's been played: a seek gives it only that again, not
    /// the whole rest.
    static let chunk = Int(sampleRate * 10)
    static let lookahead = Int(sampleRate * 20)
    /// How long the output stays up with nothing playing.
    static let idleLimit: TimeInterval = 60
    /// The loudness of each tenth of a second (`levels`), what the pill's bars are drawn from.
    static let levelWindow = Int(sampleRate / 10)

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let format: AVAudioFormat

    /// Everything received, as floats.
    private(set) var samples: [Float] = []
    /// RMS of each `levelWindow` of `samples`, 0...1.
    private(set) var levels: [Float] = []
    /// No more audio will come.
    private(set) var inputFinished = false
    /// Meant to be playing (not paused); it may still be waiting for audio.
    private(set) var isPlaying = false
    /// The speed, 0.5...2.
    var rate: Double = 1 {
        didSet {
            guard rate != oldValue else { return }
            reanchor()
            pitch.rate = Float(rate)
        }
    }
    /// Played to the end of everything, with nothing more to come.
    var onEnded: (() -> Void)?

    private var scheduledUpTo = 0
    private var playedUpTo = 0
    /// Where the clock was last set: a sample index, and when it was there.
    private var anchorIndex = 0
    private var anchorTime: TimeInterval = 0
    /// The node is running with audio given to it.
    private var nodeRunning = false
    /// Ran out of audio, or was put somewhere: waits for `needed` samples before it goes on.
    private var starved = true
    private var needed = ReadAloudPlayer.preroll
    /// Bumped by every seek and stop: buffers scheduled before it report nothing.
    private var generation = 0
    private(set) var engineStarted = false
    private var engineStarting = false
    /// Starts in a row after which it wasn't running: the output kept changing under it.
    private var lostStarts = 0
    private var idle: Task<Void, Never>?
    private var isStopped = false
    private var configObserver: NSObjectProtocol?

    init() {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1,
                               interleaved: false)!
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        // AirPods connected or taken out: the engine stops, and starts again where it was.
        // No queue: the engine's own thread would wait there for the main one.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.configurationChanged() }
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    var duration: TimeInterval { Double(samples.count) / Self.sampleRate }

    /// Where it is, in samples.
    var position: Int {
        guard nodeRunning, isPlaying else { return min(anchorIndex, samples.count) }
        let elapsed = (ProcessInfo.processInfo.systemUptime - anchorTime) * Self.sampleRate * rate
        return min(scheduledUpTo, anchorIndex + max(0, Int(elapsed)))
    }

    var seconds: TimeInterval { Double(position) / Self.sampleRate }

    // MARK: Input

    /// 16-bit little-endian PCM, as Fish Audio sends it.
    func append(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        var floats = [Float](repeating: 0, count: count)
        pcm.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Int16.self)
            for i in 0..<count { floats[i] = Float(Int16(littleEndian: values[i])) / 32768 }
        }
        samples.append(contentsOf: floats)
        updateLevels()
        feed()
    }

    func finishInput() {
        inputFinished = true
        feed()
        checkEnded()
    }

    /// Drops what came from `index` on (a new voice reads it again), and goes back there.
    func truncate(at index: Int) {
        let index = max(0, min(index, samples.count))
        samples.removeSubrange(index...)
        levels.removeSubrange(min(levels.count, index / Self.levelWindow)...)
        inputFinished = false
        seek(to: index)
    }

    // MARK: Control

    func play() {
        guard !isPlaying else { return }
        isPlaying = true
        idle?.cancel()
        if position >= samples.count, inputFinished { anchorIndex = 0 }
        warmUp()
        put(at: anchorIndex)
    }

    func pause() {
        guard isPlaying else { return }
        let index = position
        isPlaying = false
        // Paused where it is: what's scheduled after it is given back, and scheduled again on play.
        put(at: index)
        restWhenIdle()
    }

    func seek(to index: Int) {
        put(at: index)
    }

    /// Brings the output up ahead of a play that's likely to come (the pointer on the player, fn S down).
    func warmUp() {
        guard !isStopped, !engineStarted || !engine.isRunning else { return }
        startEngine()
        if !isPlaying { restWhenIdle() }
    }

    func stop() {
        isPlaying = false
        isStopped = true
        idle?.cancel()
        generation += 1
        silence()
        engineStarted = false
        onEnded = nil
        let engine = EngineBox(engine)
        Self.engineQueue.async { engine.engine.stop() }
    }

    /// Goes to `index`, and on from there if it's playing.
    private func put(at index: Int) {
        let index = max(0, min(index, samples.count))
        generation += 1
        silence()
        scheduledUpTo = index
        playedUpTo = index
        anchorIndex = index
        anchorTime = ProcessInfo.processInfo.systemUptime
        starved = true
        needed = samples.count - index >= Self.handRoll ? Self.handRoll : Self.preroll
        feed()
    }

    /// Quiet at once: the speed unit would go on for another tenth of a second with what it holds.
    private func silence() {
        guard nodeRunning else { return }
        node.stop()
        pitch.reset()
        nodeRunning = false
    }

    // MARK: Scheduling

    /// Gives the node what's come since it last had some, `lookahead` ahead at most: once there's enough of it (or all
    /// of it), when it ran dry.
    private func feed() {
        guard isPlaying else { return }
        let available = samples.count - scheduledUpTo
        guard available > 0 else { return }
        if starved, available < needed, !inputFinished { return }
        // A piece of at least a tenth of a second, unless it's the last.
        guard available >= Self.levelWindow || inputFinished else { return }
        guard engineStarted, engine.isRunning else { return startEngine() }
        if starved || !nodeRunning {
            anchorIndex = scheduledUpTo
            anchorTime = ProcessInfo.processInfo.systemUptime
        }
        starved = false
        while scheduledUpTo < samples.count, scheduledUpTo < playedUpTo + Self.lookahead {
            guard schedule(from: scheduledUpTo, to: min(samples.count, scheduledUpTo + Self.chunk)) else { return }
        }
        if !nodeRunning {
            node.play()
            nodeRunning = true
        }
    }

    private func schedule(from start: Int, to end: Int) -> Bool {
        guard end > start, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(end - start))
        else { return false }
        buffer.frameLength = AVAudioFrameCount(end - start)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress! + start, count: end - start)
        }
        scheduledUpTo = end
        let generation = generation
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in self?.played(through: end, generation: generation) }
        }
        return true
    }

    private func played(through end: Int, generation: Int) {
        guard generation == self.generation, isPlaying else { return }
        playedUpTo = max(playedUpTo, end)
        anchorIndex = playedUpTo
        anchorTime = ProcessInfo.processInfo.systemUptime
        if playedUpTo >= scheduledUpTo {
            // Dry: what comes next waits for a preroll of its own.
            starved = true
            needed = Self.preroll
            checkEnded()
        }
        feed()
    }

    private func checkEnded() {
        guard inputFinished, isPlaying, playedUpTo >= samples.count, !samples.isEmpty else { return }
        isPlaying = false
        node.stop()
        nodeRunning = false
        anchorIndex = samples.count
        // It may be played again.
        restWhenIdle()
        onEnded?()
    }

    private func reanchor() {
        anchorIndex = position
        anchorTime = ProcessInfo.processInfo.systemUptime
    }

    // MARK: The output

    private struct EngineBox: @unchecked Sendable {
        let engine: AVAudioEngine
        init(_ engine: AVAudioEngine) { self.engine = engine }
    }

    /// The output's starts and stops, in the order they were asked for: each waits for the device.
    private static let engineQueue = DispatchQueue(label: "read-aloud.output", qos: .userInitiated)

    /// Brings the output up; what's waiting to be played goes on once it is (`feed`).
    private func startEngine() {
        guard !engineStarting, !isStopped else { return }
        engineStarting = true
        engineStarted = false
        pitch.rate = Float(rate)
        let engine = EngineBox(engine)
        Self.engineQueue.async {
            var failure: String?
            engine.engine.prepare()
            do { try engine.engine.start() } catch { failure = error.localizedDescription }
            Task { @MainActor [weak self, failure] in self?.engineCameUp(failure: failure) }
        }
    }

    private func engineCameUp(failure: String?) {
        engineStarting = false
        guard !isStopped else { return }
        if let failure {
            Log.app.error("Read Aloud couldn't start audio: \(failure, privacy: .public)")
            return
        }
        // The output changed as it came up: again.
        guard engine.isRunning else {
            lostStarts += 1
            if lostStarts < 5 { startEngine() }
            return
        }
        lostStarts = 0
        engineStarted = true
        feed()
    }

    /// With nothing playing for `idleLimit`, the output isn't kept open for nothing.
    private func restWhenIdle() {
        idle?.cancel()
        idle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleLimit))
            guard !Task.isCancelled, let self, !self.isPlaying, !self.isStopped else { return }
            self.engineStarted = false
            let engine = EngineBox(self.engine)
            Self.engineQueue.async { engine.engine.pause() }
        }
    }

    private func configurationChanged() {
        // Up again already.
        guard !isStopped, !engine.isRunning else { return }
        let at = position
        engineStarted = false
        guard isPlaying else { return }
        put(at: at)
    }

    private func updateLevels() {
        let window = Self.levelWindow
        var index = levels.count * window
        while index + window <= samples.count {
            var sum: Float = 0
            for i in index..<(index + window) { sum += samples[i] * samples[i] }
            // Speech's RMS is about 0.05-0.2: spread it over the bar's height.
            levels.append(min(1, (sum / Float(window)).squareRoot() * 5))
            index += window
        }
    }
}
