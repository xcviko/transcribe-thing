import AudioToolbox
import AVFAudio
import CoreAudio
import Foundation
import os

/// What `CueEngine` asks of the audio hardware. Every call arrives on the engine's queue, never the main thread.
/// `SystemSoundCueOutput` is the real one; tests substitute a fake, so nothing ever plays.
protocol CueOutput: AnyObject {
    /// The output must be rebuilt (the engine's configuration or the default output device changed). May be
    /// called on any thread; the engine hops to its queue. The output marks its graph stale before calling it, so
    /// a `start` that runs before the engine gets there already builds for the new device.
    var onChange: (() -> Void)? { get set }
    /// Started, and on the current device: false once a change made the graph stale.
    var isRunning: Bool { get }
    /// Starting it now would take long: a Bluetooth headset nothing is playing to. AirPods asleep take ~450 ms to
    /// wake, and keep Core Audio busy meanwhile. Built-in, wired and USB outputs start in a few ms, as does a
    /// headset another app keeps playing.
    var wakesSlowly: Bool { get }
    /// Reads the sound files and starts watching the default output; returns each loaded cue's length in seconds.
    func load() -> [SoundEffect: TimeInterval]
    /// Builds the graph for the current output device if there is none (or it went stale), then starts it.
    func start() throws
    /// Stops the device (AirPods leave their playback state) and keeps the graph for the next start.
    func stop()
    /// Drops the graph: the next `start` builds one for whatever device is the default then.
    func reset()
    /// Drops the graph if a change made it stale and no `start` has rebuilt it since; true when it dropped one.
    func resetIfStale() -> Bool
    /// Plays `effect`; other cues keep playing. False when it isn't loaded.
    func play(_ effect: SoundEffect) -> Bool
}

/// Plays transcribe-thing's sound cues without ever touching audio on the main thread.
///
/// The cues go to macOS's system sound server, the channel alerts take (`SystemSoundCueOutput`), so they don't pull
/// AirPods over from an iPhone. Starting an output can block: a few ms on the built-in speakers, up to ~450 ms while
/// AirPods wake their Bluetooth route, and `AVAudioPlayer` once did that on the main thread for every cue and froze
/// the pill. Here the output lives on a private serial queue: callers only enqueue ("play X", "warm up") and return
/// at once. An output that has something to start stops `idleRelease` seconds after the last cue while no dictation
/// holds it.
///
/// The start cue plays at key-down, while the mic starts. Waking AirPods then would hold the mic's start up too
/// (Core Audio is busy meanwhile), and the recording would begin late: while a mic starts (`micStarting`), a cue
/// that would have to wake the output waits for the mic's first audio. One that can play at once (the output is
/// running, or starts in a few ms) does.
///
/// Cues asked for while the output starts keep their timeline, moved by how long the start took: after AirPods
/// wake (~450 ms), fn then ⇥ still sounds as two cues, as far apart as the keys were. A key-feedback cue that would
/// sound more than `maxLateness` after it was asked for is dropped: it confirms a press or a paste the user has
/// long seen. Notice cues always play: their toast is still on screen and the sound is what draws the eye to it.
///
/// Threading: public methods are safe from any thread and never block; everything else runs on `queue`.
final class CueEngine: @unchecked Sendable {
    static let idleRelease: TimeInterval = 5
    static let maxLateness: TimeInterval = 1.5
    /// A start this long is a wake (AirPods); the built-in speakers start in a few ms and move nothing.
    static let slowStart: TimeInterval = 0.02
    /// Cues that are dropped rather than played more than `maxLateness` late.
    static let keyFeedback: Set<SoundEffect> = [.start, .startLight, .stop, .lock, .paste, .cancel, .modelSwitch,
                                                  .polishOn, .polishOff, .sendOn]

    private let queue = DispatchQueue(label: "dev.transcribe-thing.audio.cues", qos: .userInteractive)
    private let idleDelay: TimeInterval
    private let makeOutput: @Sendable () -> CueOutput
    /// Loaded cue lengths, read on the main actor for ducking.
    private let durations = OSAllocatedUnfairLock<[SoundEffect: TimeInterval]>(initialState: [:])

    // Queue state.
    private var output: CueOutput?
    /// A dictation is under way: the output stays up however long ago the last cue was.
    private var isHeld = false
    /// A cue or warm-up started the output and it hasn't idled out since. Only then does a device change start
    /// it again: a hold alone (a dictation with "Play sounds" off) never wakes AirPods.
    private var isUp = false
    private var idleTimer: DispatchWorkItem?
    /// The last start of the output (uptime ns): cues asked for before it was up move by its length.
    private var lastStart: (began: UInt64, readyAt: UInt64)?
    /// When the latest cue is due, so a cue never sounds before one asked for earlier.
    private var lastDue: UInt64 = 0
    /// A mic is starting (`micStarting`), from a Bluetooth headset or not; nil once it delivers.
    private var startingMic: MicKind?
    /// Cues (nil: a warm-up) waiting for the starting mic's first audio, with when they were asked for.
    private var heldForMic: [(effect: SoundEffect?, requestedAt: UInt64)] = []

    private enum MicKind { case bluetooth, other }

    init(idleRelease: TimeInterval = CueEngine.idleRelease,
         makeOutput: @escaping @Sendable () -> CueOutput = { SystemSoundCueOutput() }) {
        self.idleDelay = idleRelease
        self.makeOutput = makeOutput
    }

    deinit {
        // Audio objects are released on the queue too.
        let output = output
        queue.async { _ = output }
    }

    // MARK: Public API (any thread, never blocks)

    /// Reads the sound files; the output itself starts only for the first cue or warm-up.
    func load() {
        queue.async { self.loadOnQueue() }
    }

    /// `requestedAt`: `DispatchTime` uptime in ns when the cue was asked for (lateness is measured from it).
    func play(_ effect: SoundEffect, requestedAt: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        queue.async { self.playOnQueue(effect, requestedAt: requestedAt) }
    }

    /// Starts the output ahead of a cue that is about to play.
    func warmUp() {
        queue.async { self.warmUpOnQueue() }
    }

    /// While held (a dictation records or waits for its text) the output never idles out.
    func setHeld(_ held: Bool) {
        queue.async { self.setHeldOnQueue(held) }
    }

    /// A mic is starting: until `micStarted()`, cues that would have to wake the output wait for it. A Bluetooth
    /// mic holds every cue: it switches its headset to the call profile, which rebuilds the output and would cut
    /// a cue off.
    func micStarting(bluetooth: Bool) {
        queue.async { self.startingMic = bluetooth ? .bluetooth : .other }
    }

    /// The mic delivers audio (or gave up on it): what waited plays, in order, keeping when it was asked for.
    func micStarted() {
        queue.async { self.micStartedOnQueue() }
    }

    func duration(of effect: SoundEffect) -> TimeInterval? {
        durations.withLock { $0[effect] }
    }

    /// Waits for everything enqueued so far (tests).
    func flush() {
        queue.sync {}
    }

    // MARK: Queue

    private func loadOnQueue() {
        Self.checkOffMain("load")
        guard output == nil else { return }
        let output = makeOutput()
        output.onChange = { [weak self] in
            guard let self else { return }
            self.queue.async { self.outputChanged() }
        }
        self.output = output
        let loaded = output.load()
        durations.withLock { $0 = loaded }
    }

    private func playOnQueue(_ effect: SoundEffect, requestedAt: UInt64) {
        Self.checkOffMain("play")
        guard output != nil else { return }
        if waitsForMic() { return heldForMic.append((effect, requestedAt)) }
        defer { scheduleRelease() }
        guard ensureRunning() else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        var due = requestedAt
        if let lastStart, requestedAt < lastStart.readyAt,
           Double(lastStart.readyAt - lastStart.began) >= Self.slowStart * 1e9 {
            // It waited for the wake: it keeps its place after the cues before it.
            due &+= lastStart.readyAt - lastStart.began
        }
        due = max(due, now, lastDue)
        let late = Double(due - min(requestedAt, due)) / 1e6
        if late > Self.maxLateness * 1000, Self.keyFeedback.contains(effect) {
            Log.app.debug("Cue \(effect.rawValue, privacy: .public) dropped: \(Int(late)) ms late")
            return
        }
        lastDue = due
        guard due > now else { return playNow(effect, requestedAt: requestedAt) }
        queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: due)) { [weak self] in
            self?.playNow(effect, requestedAt: requestedAt)
        }
    }

    private func playNow(_ effect: SoundEffect, requestedAt: UInt64) {
        guard let output, ensureRunning() else { return }
        guard output.play(effect) else {
            Log.app.error("Cue \(effect.rawValue, privacy: .public) couldn't play")
            return
        }
        Log.app.debug("Cue \(effect.rawValue, privacy: .public) played \(Self.milliseconds(since: requestedAt)) ms after it was asked for")
    }

    private func warmUpOnQueue() {
        Self.checkOffMain("warmUp")
        guard output != nil else { return }
        let requestedAt = DispatchTime.now().uptimeNanoseconds
        if waitsForMic() { return heldForMic.append((nil, requestedAt)) }
        let wasRunning = output?.isRunning == true
        if ensureRunning(), !wasRunning {
            Log.app.debug("Cue output warmed up in \(Self.milliseconds(since: requestedAt)) ms")
        }
        scheduleRelease()
    }

    /// While a mic starts: whether a cue must wait for its first audio. Once one waits, the ones after it do too,
    /// so they keep their order.
    private func waitsForMic() -> Bool {
        guard let startingMic, let output else { return false }
        if !heldForMic.isEmpty || startingMic == .bluetooth { return true }
        return !output.isRunning && output.wakesSlowly
    }

    private func micStartedOnQueue() {
        Self.checkOffMain("micStarted")
        startingMic = nil
        let held = heldForMic
        heldForMic = []
        for item in held {
            if let effect = item.effect {
                playOnQueue(effect, requestedAt: item.requestedAt)
            } else {
                warmUpOnQueue()
            }
        }
    }

    private func setHeldOnQueue(_ held: Bool) {
        Self.checkOffMain("setHeld")
        guard held != isHeld else { return }
        isHeld = held
        scheduleRelease()
    }

    /// Starts the output if it isn't running; a start that fails drops the graph and tries once more on a fresh
    /// one (the old one may be bound to a device that is gone). Failures are logged, never thrown.
    @discardableResult
    private func ensureRunning() -> Bool {
        guard let output else { return false }
        if output.isRunning { return true }
        let began = DispatchTime.now().uptimeNanoseconds
        for attempt in 1...2 {
            do {
                try output.start()
                lastStart = (began, DispatchTime.now().uptimeNanoseconds)
                isUp = true
                return true
            } catch {
                Log.app.error("Cue output didn't start (attempt \(attempt)): \(error.localizedDescription, privacy: .public)")
                output.reset()
            }
        }
        isUp = false
        return false
    }

    /// (Re)arms the idle release; a held output has none.
    private func scheduleRelease() {
        idleTimer?.cancel()
        idleTimer = nil
        guard !isHeld else { return }
        let item = DispatchWorkItem { [weak self] in self?.releaseIfIdle() }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + idleDelay, execute: item)
    }

    private func releaseIfIdle() {
        Self.checkOffMain("releaseIfIdle")
        idleTimer = nil
        guard !isHeld else { return }
        isUp = false
        guard let output, output.isRunning else { return }
        output.stop()
        Log.app.debug("Cue output stopped after \(self.idleDelay) s idle")
    }

    /// AirPods connected or left, the route changed format: rebuild for the new default output, right away if a
    /// cue or warm-up had it up, else at the next cue. A cue that got here first already started on a fresh
    /// graph; dropping that one would cut it off.
    private func outputChanged() {
        Self.checkOffMain("outputChanged")
        guard let output, output.resetIfStale() else { return }
        Log.app.debug("Cue output rebuilt after a device change")
        if isUp { ensureRunning() }
    }

    private static func milliseconds(since start: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        return now > start ? Int((now - start) / 1_000_000) : 0
    }

    /// Audio work on the main thread is the stall this type exists to avoid.
    static func checkOffMain(_ function: String) {
        guard Thread.isMainThread else { return }
        Log.app.fault("Cue engine \(function, privacy: .public) ran on the main thread")
        assertionFailure("Cue engine \(function) ran on the main thread")
    }
}

// MARK: - System sound output

/// The real cue output: macOS's system sound server (`AudioServicesPlaySystemSound`), the channel alerts take.
/// Apple asks apps to play their chimes this way (WWDC23, "Enhance your app's audio experience with AirPods"):
/// AirPods automatic switching then takes them for alerts. Played as the app's own audio, a cue counted as listening
/// on the Mac and pulled AirPods over from an iPhone. The server plays them on the device Sound settings name under
/// "Play sound effects through", at the alert volume, from its own process (`systemsoundserverd`, which a recording
/// of everything but this app leaves out too: `ProcessTap`).
///
/// Each cue is a system sound per voice, made once from its WAV. The server converts it and starts the device
/// itself, so there is nothing here to start or stop. Confined to `CueEngine`'s queue.
final class SystemSoundCueOutput: CueOutput {
    /// Never called: the server follows the device changes itself.
    var onChange: (() -> Void)?

    private var sounds: [SoundEffect: [SystemSoundID]] = [:]
    /// The voice each cue plays on next (its voices in turn).
    private var nextVoice: [SoundEffect: Int] = [:]

    deinit {
        for id in sounds.values.joined() { AudioServicesDisposeSystemSoundID(id) }
    }

    /// Loaded, and a cue would sound at once: not while it has to wake a Bluetooth headset first, so a cue at
    /// key-down waits for the mic's first audio (`CueEngine.micStarting`).
    var isRunning: Bool { !sounds.isEmpty && !wakesSlowly }

    var wakesSlowly: Bool { CoreAudioHAL.soundEffectsOutputWakesSlowly() }

    func load() -> [SoundEffect: TimeInterval] {
        CueEngine.checkOffMain("SystemSoundCueOutput.load")
        var durations: [SoundEffect: TimeInterval] = [:]
        for effect in SoundEffect.allCases {
            guard let url = AppResources.url(effect.fileName, ext: SoundEffect.fileExtension, subdirectory: "Sounds") else {
                Log.app.error("Missing sound \(effect.rawValue, privacy: .public).wav")
                continue
            }
            let length: TimeInterval
            do {
                let file = try AVAudioFile(forReading: url)
                length = Double(file.length) / file.fileFormat.sampleRate
            } catch {
                Log.app.error("Couldn't load sound \(effect.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            var voices: [SystemSoundID] = []
            for _ in 0..<Self.voices(for: effect) {
                var id: SystemSoundID = 0
                let status = AudioServicesCreateSystemSoundID(url as CFURL, &id)
                guard status == noErr else {
                    Log.app.error("Couldn't make sound \(effect.rawValue, privacy: .public) a system sound (\(status))")
                    break
                }
                // Played with "Play user interface sound effects" off too: the app's own Sounds switch decides.
                var isUISound: UInt32 = 0
                AudioServicesSetProperty(kAudioServicesPropertyIsUISound, UInt32(MemoryLayout<SystemSoundID>.size), &id,
                                         UInt32(MemoryLayout<UInt32>.size), &isUISound)
                voices.append(id)
            }
            guard !voices.isEmpty else { continue }
            sounds[effect] = voices
            durations[effect] = length
        }
        return durations
    }

    func start() throws {}

    func stop() {}

    func reset() {}

    func resetIfStale() -> Bool { false }

    /// Sounds per cue: a cue asked for again while it sounds plays over itself. The cues of keys held down at the
    /// keyboard's autorepeat (as fast as every 30 ms) get enough to let each ring out: the Switch model tick (70 ms),
    /// and Polish's drops (90 ms, on and off taking turns).
    static func voices(for effect: SoundEffect) -> Int {
        switch effect {
        case .modelSwitch, .polishOn, .polishOff: 6
        default: 1
        }
    }

    func play(_ effect: SoundEffect) -> Bool {
        guard let voices = sounds[effect], !voices.isEmpty else { return false }
        let index = nextVoice[effect, default: 0] % voices.count
        nextVoice[effect] = index + 1
        AudioServicesPlaySystemSound(voices[index])
        return true
    }
}
