import CoreAudio
import Foundation
import os
import Testing
@testable import TranscribeThing

// Recording calls: the two tracks on one clock and on disk while recorded (`TrackAligner`, `CallJournal`), the Calls
// store and what it brings back after a crash (`CallStore`), the transcription's prompts, answers and chunks
// (`CallTranscriber`), and noticing calls in the apps and sites on the list (`CallSources`, save `CallDenylist`),
// asking, keeping and discarding (`CallMonitor`). No real mic, tap or request: the sources, the HAL, the windows, the
// extension and Gemini are fakes.

private let rate = Recording.sampleRate

/// `seconds` of something SpeechAnalyzer hears as speech: a voice with harmonics in syllables, over faint noise. Another
/// `pitch` is another person: the mic's voice must not be the other side's, or the echo canceller takes it out.
private func speechLike(seconds: Double, pitch: Double = 140) -> [Float] {
    var seed: UInt32 = 12_345
    return (0..<Int(seconds * rate)).map { i in
        let t = Double(i) / rate
        let inPause = t.truncatingRemainder(dividingBy: 1) >= 0.75
        let syllable = inPause ? 0 : pow(sin(.pi * (t * 4).truncatingRemainder(dividingBy: 1)), 2)
        var voice = 0.0
        for harmonic in 1...12 { voice += sin(2 * .pi * pitch * Double(harmonic) * t) / Double(harmonic) }
        seed = seed &* 1_664_525 &+ 1_013_904_223
        let noise = Double(seed >> 8) / Double(1 << 24) - 0.5
        return Float(0.08 * syllable * voice + 0.002 * noise)
    }
}

/// A track source that hands over what a test pushes.
final class FakeSource: CallTrackSource, Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (pending: [TimedAudio](), started: false, stopped: false,
                                                             retargets: [[AudioObjectID]](), holds: [String](),
                                                             report: (@Sendable (MicRetake) -> Void)?.none))
    let fixedProblem: String?

    init(problem: String? = nil) {
        fixedProblem = problem
    }

    func push(_ samples: [Float], listening: [Float] = [], at start: TimeInterval?) {
        state.withLock { $0.pending.append(TimedAudio(samples: samples, listening: listening, start: start)) }
    }

    func start() { state.withLock { $0.started = true } }
    func stop() { state.withLock { $0.stopped = true } }
    func drain() -> [TimedAudio] {
        state.withLock { state in
            defer { state.pending = [] }
            return state.pending
        }
    }
    var problem: String? { fixedProblem }
    func retarget(_ processes: [AudioObjectID]) { state.withLock { $0.retargets.append(processes) } }
    func release() { state.withLock { $0.holds.append("release") } }
    func retake(_ report: @escaping @Sendable (MicRetake) -> Void) {
        state.withLock {
            $0.holds.append("retake")
            $0.report = report
        }
    }

    var started: Bool { state.withLock { $0.started } }
    var stopped: Bool { state.withLock { $0.stopped } }
    var retargets: [[AudioObjectID]] { state.withLock { $0.retargets } }
    /// Each `release` and `retake`, in order.
    var holds: [String] { state.withLock { $0.holds } }
    /// Tells the last retake how it went, as a real mic would.
    func retook(_ outcome: MicRetake) { state.withLock { $0.report }?(outcome) }
}

private func files(in folder: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
}

private func journalInfo(_ id: UUID = UUID(), consent: CallJournal.Consent = .kept) -> CallJournal.Info {
    CallJournal.Info(id: id, startedAt: Date(timeIntervalSince1970: 1_790_000_000), appName: "Telegram",
                     bundleID: "ru.keepcoder.Telegram", service: .telegram, consent: consent)
}

// MARK: - Tracks on disk

@Suite struct CallJournalTests {
    @Test func alignerPadsLateStretchesAndTrimsEarlyOnes() {
        var aligner = TrackAligner(origin: 100)
        // Starts 0.5 s into the call: half a second of silence first.
        #expect(aligner.place(TimedAudio(samples: [Float](repeating: 1, count: 1600), start: 100.5)).count == 8000 + 1600)
        #expect(aligner.written == 9600)
        // Straight on, unstamped.
        #expect(aligner.place(TimedAudio(samples: [1, 1], start: nil)) == [1, 1])
        // Within the tolerance of where the track is: just follows on.
        #expect(aligner.place(TimedAudio(samples: [2, 2], start: 100.6 + 0.02)).count == 2)
        // 0.1 s (1,600 samples) earlier than the track has reached (9,604): that much is already there, and goes.
        let early = aligner.place(TimedAudio(samples: [Float](repeating: 3, count: 3200), start: 100 + 8004 / rate))
        #expect(early.count == 3200 - 1600)
        // Before the call began: dropped whole.
        var fresh = TrackAligner(origin: 10)
        #expect(fresh.place(TimedAudio(samples: [Float](repeating: 1, count: 800), start: 9)) == [])
        #expect(fresh.written == 0)
    }

    @Test func twoTracksShareTheCallsClock() async throws {
        let directory = AppPaths.temporary().callJournals
        let journal = CallJournal(directory: directory)
        let mic = FakeSource(), remote = FakeSource(problem: "no permission")
        let info = journalInfo()
        journal.begin(info, origin: 100, sources: [.mic: mic, .remote: remote])
        #expect(mic.started && remote.started)
        let voice = speechLike(seconds: 1)
        mic.push(voice, at: 100)
        mic.push(voice, at: nil)
        // The other side's first sound one second in.
        remote.push([Float](repeating: 0.25, count: 8000), at: 101)
        journal.update(info.id) { $0.mutes = [CallInterval(start: 0.5, end: 1.0)] }
        let ended = try #require(await journal.end(info.id))
        #expect(mic.stopped && remote.stopped)
        #expect(ended.mutes == [CallInterval(start: 0.5, end: 1.0)])
        #expect(ended.remoteProblem == "no permission")
        let micSamples = try #require(RecordingJournal.read(journal.audioURL(for: info.id, track: .mic)))
        let remoteSamples = try #require(RecordingJournal.read(journal.audioURL(for: info.id, track: .remote)))
        #expect(micSamples.count == 32_000)
        #expect(remoteSamples.count == 16_000 + 8000)
        #expect(remoteSamples[..<16_000].allSatisfy { $0 == 0 })
        #expect(abs(remoteSamples[16_000] - 0.25) < 0.001)
        // The sidecar says what `end` said: a crash after this brings it back as such.
        let sidecar = try JSONDecoder().decode(CallJournal.Info.self, from: Data(contentsOf: journal.infoURL(for: info.id)))
        #expect(sidecar == ended)
        // Closed, not removed: the store removes it once it has the call. Each track at both rates, and the sidecar.
        #expect(files(in: directory).count == 5)
        journal.remove(info.id)
        await journal.settle()
        #expect(files(in: directory).isEmpty)
    }

    /// Each track is also kept at the listening rate, on the same clock, the mic silent in the same mutes.
    @Test func eachTrackIsAlsoKeptAtTheListeningRate() async throws {
        let directory = AppPaths.temporary().callJournals
        let journal = CallJournal(directory: directory)
        let mic = FakeSource(), remote = FakeSource()
        let info = journalInfo()
        journal.begin(info, origin: 100, sources: [.mic: mic, .remote: remote])
        let second = (low: [Float](repeating: 0.5, count: 16_000), high: [Float](repeating: 0.5, count: 48_000))
        mic.push(second.low, listening: second.high, at: 100)
        mic.push(second.low, listening: second.high, at: nil)
        remote.push([Float](repeating: 0.25, count: 8000), listening: [Float](repeating: 0.25, count: 24_000), at: 101)
        journal.update(info.id) { $0.mutes = [CallInterval(start: 0.5, end: 1.0)] }
        _ = try #require(await journal.end(info.id))
        func listening(_ track: CallJournal.Track) throws -> (rate: Int, samples: [Float]) {
            let data = try Data(contentsOf: journal.listeningURL(for: info.id, track: track))
            let (format, samples) = try #require(WAVEncoder.decodeRaw(data))
            return (format.sampleRate, samples)
        }
        let mic48 = try listening(.mic), remote48 = try listening(.remote)
        #expect(mic48.rate == 48_000 && mic48.samples.count == 96_000)
        #expect(abs(mic48.samples[0] - 0.5) < 0.001 && abs(mic48.samples[60_000] - 0.5) < 0.001)
        #expect(mic48.samples[24_000..<48_000].allSatisfy { $0 == 0 }, "muted from 0.5 s to 1 s, as at 16 kHz")
        #expect(remote48.samples.count == 72_000)
        #expect(remote48.samples[..<48_000].allSatisfy { $0 == 0 }, "the other side's first sound one second in")
        #expect(abs(remote48.samples[48_000] - 0.25) < 0.001)
        let mic16 = try #require(RecordingJournal.read(journal.audioURL(for: info.id, track: .mic)))
        #expect(mic16.count == 32_000 && mic16[8_000..<16_000].allSatisfy { $0 == 0 })
        journal.remove(info.id)
        await journal.settle()
        #expect(files(in: directory).isEmpty)
    }

    /// A listening track left without its 16 kHz one can't become a call: it goes when the leftovers are looked at.
    @Test func aListeningTrackOnItsOwnIsRemoved() async throws {
        let directory = AppPaths.temporary().callJournals
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let journal = CallJournal(directory: directory)
        let id = UUID()
        try RecordingJournal.openHeader([0.1, 0.2], rate: 48_000).write(to: journal.listeningURL(for: id, track: .mic))
        #expect(await journal.leftovers().isEmpty)
        #expect(files(in: directory).isEmpty)
    }

    @Test func discardDeletesEverything() async {
        let directory = AppPaths.temporary().callJournals
        let journal = CallJournal(directory: directory)
        let mic = FakeSource()
        let info = journalInfo(consent: .suspected)
        journal.begin(info, origin: 0, sources: [.mic: mic, .remote: FakeSource()])
        mic.push(speechLike(seconds: 0.5), at: 0)
        await journal.settle()
        #expect(!files(in: directory).isEmpty)
        journal.discard(info.id)
        await journal.settle()
        #expect(files(in: directory).isEmpty)
        #expect(mic.stopped)
    }

    /// The mic is held back two seconds before it's written, so a mute noticed a second late is still silenced from
    /// when it began; the track keeps its length; an unmute lets the mic through from when it's seen.
    @Test func aMuteNoticedLateIsSilencedFromItsStart() async throws {
        let journal = CallJournal(directory: AppPaths.temporary().callJournals)
        let mic = FakeSource(), remote = FakeSource()
        let info = journalInfo()
        journal.begin(info, origin: 0, sources: [.mic: mic, .remote: remote])
        let micURL = journal.audioURL(for: info.id, track: .mic)
        func written() async -> [Float] {
            await journal.settle()
            return RecordingJournal.read(micURL) ?? []
        }
        func sidecar() throws -> CallJournal.Info {
            try JSONDecoder().decode(CallJournal.Info.self, from: Data(contentsOf: journal.infoURL(for: info.id)))
        }
        let voice = [Float](repeating: 0.5, count: Int(2 * rate))
        mic.push(voice + voice.prefix(Int(rate)), at: 0)
        remote.push(voice + voice.prefix(Int(rate)), at: 0)
        journal.pump(info.id)
        // 3 s in: the mic's last 2 s are held back, the other side's written at once.
        #expect(await written().count == Int(rate))
        #expect(RecordingJournal.read(journal.audioURL(for: info.id, track: .remote))?.count == Int(3 * rate))

        // Seen muted a second late: muted since 2 s.
        journal.update(info.id) {
            $0.mutes = [CallInterval(start: 2, end: 3)]
            $0.mutedSince = 2
        }
        mic.push(voice, at: nil)
        journal.pump(info.id)
        let muted = await written()
        #expect(muted.count == Int(3 * rate))
        #expect(muted[..<Int(2 * rate)].allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(muted[Int(2 * rate)...].allSatisfy { $0 == 0 }, "from when the mute began, not when it was seen")
        #expect(try sidecar().mutedSince == 2 && sidecar().mutes == [CallInterval(start: 2, end: 3)])

        // Unmuted at 4 s, seen then.
        journal.update(info.id) {
            $0.mutes = [CallInterval(start: 2, end: 4)]
            $0.mutedSince = nil
        }
        mic.push(voice, at: nil)
        let ended = try #require(await journal.end(info.id))
        #expect(ended.mutes == [CallInterval(start: 2, end: 4)] && ended.mutedSince == nil)
        let all = try #require(RecordingJournal.read(micURL))
        #expect(all.count == Int(7 * rate), "silenced, not cut out")
        #expect(all[Int(2 * rate)..<Int(4 * rate)].allSatisfy { $0 == 0 })
        #expect(all[Int(4 * rate)...].allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(try sidecar() == ended)
    }

    /// A mute still going on when the call ends silences the mic to its last sample.
    @Test func aMuteGoingOnAtTheEndSilencesTheRest() async throws {
        let journal = CallJournal(directory: AppPaths.temporary().callJournals)
        let mic = FakeSource()
        let info = journalInfo()
        journal.begin(info, origin: 0, sources: [.mic: mic])
        mic.push([Float](repeating: 0.5, count: Int(3 * rate)), at: 0)
        journal.update(info.id) {
            $0.mutes = [CallInterval(start: 1, end: 1.5)]
            $0.mutedSince = 1
        }
        _ = await journal.end(info.id)
        let all = try #require(RecordingJournal.read(journal.audioURL(for: info.id, track: .mic)))
        #expect(all.count == Int(3 * rate))
        #expect(all[..<Int(rate)].allSatisfy { $0 != 0 } && all[Int(rate)...].allSatisfy { $0 == 0 })
    }

    @Test func journalFileNames() {
        let id = UUID()
        #expect(CallJournal.parse(fileName: "\(id.uuidString)-mic.wav")! == (id, .mic))
        #expect(CallJournal.parse(fileName: "\(id.uuidString)-remote.wav")! == (id, .remote))
        #expect(CallJournal.parse(fileName: "\(id.uuidString).json") == nil)
        #expect(CallJournal.parse(fileName: "\(id.uuidString)-other.wav") == nil)
    }

    @Test func tracksBecomeM4AsReadableInPieces() throws {
        let folder = AppPaths.temporary().root
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wav = folder.appendingPathComponent("track.wav")
        let samples = speechLike(seconds: 3)
        var data = RecordingJournal.openHeader()
        WAVEncoder.int16(samples).withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: wav)
        let m4a = folder.appendingPathComponent("call/mic.m4a")
        let encoded = try CallAudio.encode(journal: wav, to: m4a)
        #expect(encoded.samples == samples.count)
        #expect(encoded.peak > 0.05)
        let count = try CallAudio.sampleCount(of: m4a)
        #expect(abs(count - samples.count) < 2048)
        let piece = try CallAudio.read(m4a, range: 16_000..<24_000)
        #expect(piece.count == 8000)
        #expect(SpeechAnalyzer.stats(for: try CallAudio.read(m4a, range: 0..<count)).voicedSeconds > 1)
    }
}

// MARK: - Store

@MainActor
@Suite(.serialized) struct CallStoreTests {
    @Test func callsPersistAndReadLeniently() async throws {
        let paths = AppPaths.temporary()
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        var call = CallRecord(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000), appName: "Google Chrome",
                              bundleID: "com.google.Chrome", service: .meet, pageTitle: "Meet – abc", status: .done)
        call.muteIntervals = [CallInterval(start: 3, end: 7)]
        call.muteKnown = true
        call.transcript = CallTranscript(segments: [
            .init(start: 1, end: 2, side: .remote, speaker: "Аня", text: "Привет"),
            .init(start: 3, end: 4, side: .local, speaker: "Sam", text: "Hi", duringMute: true),
        ])
        call.costUSD = 0.02
        store.upsert(call)
        store.rename(speaker: "Аня", to: "Anna", in: call.id)
        await store.flush()

        let again = CallStore(paths: paths, settings: .inMemory())
        again.load()
        let read = try #require(again.call(id: call.id))
        #expect(read.transcript == call.transcript)
        #expect(read.name(of: "Аня") == "Anna")
        #expect(read.service == .meet && read.muteIntervals == call.muteIntervals)
        // A call another build wrote with a status and service this one doesn't know, and one that's broken.
        let json = """
            {"version":1,"calls":[{"id":"\(UUID().uuidString)","startedAt":"2026-10-01T10:00:00Z","appName":"X",
            "status":"archived","service":"teams"},{"id":"nope"}]}
            """
        let lenient = try CallStore.readRecords(from: Data(json.utf8))
        #expect(lenient.count == 1)
        #expect(lenient[0].status == .failed && lenient[0].service == nil)
    }

    @Test func autoDeleteHasItsOwnPeriodAndTakesTheAudio() async throws {
        let paths = AppPaths.temporary()
        let settings = AppSettings.inMemory()
        let store = CallStore(paths: paths, settings: settings)
        store.load()
        let old = CallRecord(id: UUID(), startedAt: Date().addingTimeInterval(-10 * 86_400), appName: "Zoom",
                             status: .done)
        let recent = CallRecord(id: UUID(), startedAt: Date().addingTimeInterval(-86_400), appName: "Zoom", status: .done)
        for call in [old, recent] {
            store.upsert(call)
            try FileManager.default.createDirectory(at: store.folder(for: call.id), withIntermediateDirectories: true)
            try Data([1]).write(to: store.folder(for: call.id).appendingPathComponent("mic.m4a"))
        }
        var removed: [UUID] = []
        store.onRemove = { removed += $0 }
        store.deleteExpired()
        #expect(store.calls.count == 2)
        settings.autoDeleteHistoryDays = 7
        store.deleteExpired()
        #expect(store.calls.count == 2, "History's period isn't the calls'")
        settings.autoDeleteCallsDays = 7
        store.deleteExpired()
        #expect(store.calls.map(\.id) == [recent.id])
        #expect(removed == [old.id])
        await store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.folder(for: old.id).path))
        #expect(FileManager.default.fileExists(atPath: store.folder(for: recent.id).path))
        store.delete(recent.id)
        await store.flush()
        #expect(store.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.folder(for: recent.id).path))
    }

    /// What an earlier run left in the journal: a kept call, one asked about, one only suspected.
    @Test func callsLeftInTheJournalComeBack() async throws {
        let paths = AppPaths.temporary()
        // A call the earlier run had as recording whose journal is gone.
        let lost = CallRecord(id: UUID(), startedAt: Date(), appName: "Zoom", status: .recording)
        let earlier = CallStore(paths: paths, settings: .inMemory())
        earlier.load()
        await earlier.waitForRecovery()
        earlier.upsert(lost)
        await earlier.flush()
        let journal = CallJournal(directory: paths.callJournals)
        var ids: [CallJournal.Consent: UUID] = [:]
        for consent in [CallJournal.Consent.kept, .asking, .suspected] {
            let info = journalInfo(consent: consent)
            ids[consent] = info.id
            let mic = FakeSource()
            journal.begin(info, origin: 0, sources: [.mic: mic, .remote: FakeSource()])
            mic.push(speechLike(seconds: 2), at: 0)
            _ = await journal.end(info.id)
        }

        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        let kept = try #require(store.call(id: ids[.kept]!))
        #expect(kept.status == .interrupted)
        #expect(kept.error == CallStore.interruptedMessage)
        #expect(kept.micFile == "mic.m4a" && abs(kept.micSeconds - 2) < 0.01)
        #expect(kept.remoteFile == nil)
        #expect(FileManager.default.fileExists(atPath: try #require(store.audioURL(of: kept, track: .mic)).path))
        #expect(store.call(id: ids[.asking]!)?.status == .unconfirmed)
        #expect(store.call(id: ids[.suspected]!) == nil)
        #expect(store.call(id: lost.id)?.status == .interrupted)
        await store.journal?.settle()
        #expect(files(in: paths.callJournals).isEmpty)
    }
    /// A call that starts while the launch brings back what an earlier run left (a long call takes a while) is this
    /// run's: it stays recording, and only the earlier one comes back interrupted.
    @Test func aCallStartedWhileTheJournalsComeBackKeepsRecording() async throws {
        let paths = AppPaths.temporary()
        let journal = CallJournal(directory: paths.callJournals)
        let info = journalInfo(consent: .kept)
        let mic = FakeSource()
        journal.begin(info, origin: 0, sources: [.mic: mic])
        mic.push(speechLike(seconds: 2), at: 0)
        _ = await journal.end(info.id)

        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        let live = CallRecord(id: UUID(), startedAt: Date(), appName: "Discord", status: .recording)
        store.upsert(live)
        await store.waitForRecovery()
        #expect(store.call(id: info.id)?.status == .interrupted)
        #expect(store.call(id: live.id)?.status == .recording && store.call(id: live.id)?.error == nil)
    }

    /// The app quit while the person was muted, in a journal whose mic still has their voice (written before the mute
    /// was seen): it comes back with the mic silent in every mute, the one going on to the end.
    @Test func aCallLeftMutedComesBackSilencedThere() async throws {
        let paths = AppPaths.temporary()
        let journal = CallJournal(directory: paths.callJournals)
        var info = journalInfo()
        info.mutes = [CallInterval(start: 1, end: 2), CallInterval(start: 3, end: 4)]
        info.mutedSince = 3
        info.muteKnown = true
        try FileManager.default.createDirectory(at: paths.callJournals, withIntermediateDirectories: true)
        var wav = RecordingJournal.openHeader()
        WAVEncoder.int16(speechLike(seconds: 5)).withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: journal.audioURL(for: info.id, track: .mic))
        try JSONEncoder().encode(info).write(to: journal.infoURL(for: info.id))

        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        let call = try #require(store.call(id: info.id))
        #expect(call.status == .interrupted && call.micSilencedWhenMuted)
        #expect(call.muteIntervals == [CallInterval(start: 1, end: 2), CallInterval(start: 3, end: 5)])
        let url = try #require(store.audioURL(of: call, track: .mic))
        func level(_ from: Double, _ to: Double) throws -> Float {
            let samples = try CallAudio.read(url, range: Int(from * rate)..<Int(to * rate))
            return (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
        }
        #expect(try level(0.1, 0.7) > 0.01 && level(2.1, 2.7) > 0.01)
        #expect(try level(1.1, 1.9) < 0.001)
        #expect(try level(3.1, 4.9) < 0.001)
    }
}

// MARK: - Transcription

@Suite struct CallTranscriberTests {
    @Test func answersAreReadForgivingly() throws {
        let fenced = """
            Here you go:
            ```json
            [{"start": "00:01", "end": "00:04", "speaker": "Аня", "text": "Привет, как дела?"},
             {"start": "0:05.5", "speaker": "Participant 2", "text": " Нормально "},
             {"start": 7, "end": "01:30", "speaker": "", "text": "Ок"},
             {"start": "00:08", "text": ""}]
            ```
            """
        let segments = try CallTranscriptParser.segments(from: fenced, side: .remote, duration: 60)
        #expect(segments.count == 3)
        #expect(segments[0] == .init(start: 1, end: 4, side: .remote, speaker: "Аня", text: "Привет, как дела?"))
        // No end: up to the next phrase.
        #expect(segments[1].start == 5.5 && segments[1].end == 7 && segments[1].text == "Нормально")
        // No speaker: the side's default; an end past the audio: clamped.
        #expect(segments[2].speaker == "Participant 1" && segments[2].end == 60)
        #expect(try CallTranscriptParser.segments(from: "[]", side: .local, duration: 10).isEmpty)
        #expect(try CallTranscriptParser.segments(from: "```json\n```", side: .local, duration: 10).isEmpty)
        #expect(throws: CallTranscriber.Failure.unreadableAnswer(chunk: 1, chunks: 1, lines: 1)) {
            try CallTranscriptParser.segments(from: "I can't hear anything.", side: .local, duration: 10)
        }
        #expect(CallTranscriptParser.seconds("1:02:03") == 3723)
        #expect(CallTranscriptParser.seconds("12:3x") == nil)
    }

    @Test func longCallsAreCutIntoEqualChunks() {
        let total = Int(100 * 60 * rate)
        let chunks = CallTranscriber.chunks(totalSamples: total, maxSeconds: 45 * 60)
        #expect(chunks.count == 3)
        #expect(chunks.first?.lowerBound == 0 && chunks.last?.upperBound == total)
        for (a, b) in zip(chunks, chunks.dropFirst()) { #expect(a.upperBound == b.lowerBound) }
        #expect(chunks.allSatisfy { Double($0.count) / rate <= 45 * 60 })
        #expect(CallTranscriber.chunks(totalSamples: 10, maxSeconds: 45 * 60) == [0..<10])
        #expect(CallTranscriber.chunks(totalSamples: 0, maxSeconds: 45 * 60).isEmpty)
    }

    @Test func mergeOrdersBySideAndMarksMutes() {
        let segments: [CallTranscript.Segment] = [
            .init(start: 10, end: 14, side: .local, speaker: "Sam", text: "muted mostly"),
            .init(start: 2, end: 3, side: .local, speaker: "Sam", text: "answer"),
            .init(start: 2, end: 2.5, side: .remote, speaker: "Аня", text: "question"),
            .init(start: 20, end: 21, side: .local, speaker: "Sam", text: "barely muted"),
            .init(start: 30, end: 30, side: .local, speaker: "Sam", text: "point in a mute"),
        ]
        let mutes = [CallInterval(start: 9, end: 13), CallInterval(start: 20.8, end: 25), CallInterval(start: 29, end: 31)]
        let merged = CallTranscriptMerge.merge(segments, mutes: mutes)
        #expect(merged.segments.map(\.text) == ["question", "answer", "muted mostly", "barely muted", "point in a mute"])
        #expect(merged.segments.map(\.duringMute) == [false, false, true, false, true])
        #expect(merged.speakers == ["Аня", "Sam"])
    }

    /// The prompts each request got, and Gemini's made-up answers: by default both sides of the call, the person,
    /// someone in their room, and what they said muted.
    private final class FakeGemini: Sendable {
        let prompts = OSAllocatedUnfairLock(initialState: [String]())
        let audio = OSAllocatedUnfairLock(initialState: [Data]())
        /// The voice sample each request carried.
        let samples = OSAllocatedUnfairLock(initialState: [Data?]())
        let answer: @Sendable (_ index: Int) -> String

        init(answer: @escaping @Sendable (_ index: Int) -> String = { index in
            """
            [00:01-00:03] Аня: Привет, ты меня слышишь? (\(index))
            [00:04-00:06] Sam: Да, слышу (\(index))
            [00:07-00:08] Nearby 1: Ужин готов!
            [00:20-00:24] Sam: Это про себя
            """
        }) {
            self.answer = answer
        }

        func send(_ audio: Data, _ prompt: String, _ seconds: TimeInterval, _ sample: Data?) async throws -> CloudResult {
            let index = prompts.withLock { $0.append(prompt); return $0.count }
            self.audio.withLock { $0.append(audio) }
            samples.withLock { $0.append(sample) }
            #expect(!audio.isEmpty)
            var result = CloudResult(text: answer(index))
            result.costUSD = 0.01
            return result
        }
    }

    @Test func bothSidesGoInOneRequestThatNamesThePersonAndTheirMutes() async throws {
        let gemini = FakeGemini()
        let samples = speechLike(seconds: 30)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: samples.count, micSamples: samples.count,
                                        mutes: [CallInterval(start: 19, end: 26)], userName: "Sam", service: "Telegram")
        let outcome = try await CallTranscriber.run(plan, send: { try await gemini.send($0, $1, $2, $3) }) { _, range in Array(samples[range]) }
        let prompts = gemini.prompts.withLock { $0 }
        #expect(prompts.count == 1, "one request for both sides")
        let prompt = prompts[0]
        #expect(prompt.contains("a call on Telegram, both sides mixed into one track"))
        #expect(prompt.contains("The person who recorded it is Sam: call them \"Sam\"."))
        #expect(prompt.contains("\"Nearby 1\"") && prompt.contains("\"Participant 1\""))
        #expect(prompt.contains("heard twice, a moment apart: write each phrase once"))
        #expect(prompt.contains("Sam was muted in the call during 00:19 to 00:26."))
        #expect(prompt.contains("never \"Sam\""))
        #expect(!prompt.contains("muted for the whole call"), "7 s of 30")
        #expect(prompt.contains("Sam may not speak at all in this call: they may be muted or only listening. Name a "
                                + "voice Sam only when the conversation makes it clear; when unsure, it's one of the "
                                + "other participants."))
        #expect(prompt.contains(CallPrompts.format(summary: true, me: "Sam")) && !prompt.contains("echo"))
        #expect(!prompt.contains("Earlier in this call"))
        // Sides come from who spoke: the person and the room are this Mac's side.
        #expect(outcome.transcript.segments.map(\.speaker) == ["Аня", "Sam", "Nearby 1", "Sam"])
        #expect(outcome.transcript.segments.map(\.side) == [.remote, .local, .local, .local])
        #expect(outcome.transcript.segments.map(\.duringMute) == [false, false, false, true])
        #expect(outcome.requests == 1 && outcome.skippedSilent == 0)
        // Both tracks speak all through: no moment of the person alone, so no sample, and the prompt as before.
        #expect(gemini.samples.withLock { $0 } == [nil] && outcome.sampleSeconds == nil)
        #expect(prompt.hasPrefix("This audio is a recording of a call") && !prompt.contains("two audios"))
        #expect(abs((outcome.costUSD ?? 0) - 0.01) < 1e-9)
    }

    @Test func aCallMutedAllThroughSaysSoInItsRequest() async throws {
        let gemini = FakeGemini(answer: { _ in "[00:01-00:03] Аня: Привет" })
        let samples = speechLike(seconds: 30)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: samples.count, micSamples: samples.count,
                                        mutes: [CallInterval(start: 0.4, end: 30)], userName: "Матвей", service: "Slack")
        _ = try await CallTranscriber.run(plan, send: { try await gemini.send($0, $1, $2, $3) }) { _, range in Array(samples[range]) }
        let prompt = try #require(gemini.prompts.withLock { $0.first })
        #expect(prompt.contains("Матвей was muted for the whole call: no voice in it is Матвей."))
        #expect(gemini.samples.withLock { $0 } == [nil], "nothing of theirs to sample")
    }

    /// The dictionary helps a call as it helps a dictation: its words follow the call's prompt as a hint.
    @Test func theDictionaryGoesWithTheCall() async throws {
        let gemini = FakeGemini(answer: { _ in "[00:01-00:03] Аня: Привет, Deskpoint" })
        let samples = speechLike(seconds: 10)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: samples.count, micSamples: samples.count, mutes: [],
                                        userName: "Матвей", service: "Slack", vocabulary: ["Deskpoint", "Зуб.про"])
        _ = try await CallTranscriber.run(plan, send: { try await gemini.send($0, $1, $2, $3) }) { _, range in Array(samples[range]) }
        let prompt = try #require(gemini.prompts.withLock { $0.first })
        #expect(prompt.hasSuffix("<dictionary>\nDeskpoint\nЗуб.про\n</dictionary>"))
        #expect(prompt.contains("This audio is a recording of a call") || prompt.contains("The second audio is a recording"))
    }

    @Test func aChunkGoesWholeAndOnlyASilentOneIsLeftOut() async throws {
        let gemini = FakeGemini(answer: { _ in "[00:04-00:06] Me: Hello" })
        // Speech in the first two seconds only, then 28 s of quiet: all 30 s go.
        let speech = speechLike(seconds: 2) + [Float](repeating: 0, count: Int(28 * rate))
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: speech.count, micSamples: speech.count, mutes: [], userName: nil,
                                        service: nil)
        let outcome = try await CallTranscriber.run(plan, send: { try await gemini.send($0, $1, $2, $3) }) { url, range in
            url.lastPathComponent == "remote.m4a" ? [Float](repeating: 0, count: range.count) : Array(speech[range])
        }
        let prompts = gemini.prompts.withLock { $0 }
        #expect(prompts.count == 1)
        // Without the person's name, they're "Me"; no service named.
        #expect(prompts[0].contains("Call the person who recorded it \"Me\".") && prompts[0].contains("a call, both sides"))
        #expect(outcome.transcript.segments.map(\.side) == [.local])
        let sent = try #require(gemini.audio.withLock { $0.first })
        #expect(sent.count > 2000, "an .m4a of the whole chunk")

        // Nothing said on either side: nothing sent.
        let quiet = FakeGemini()
        let silent = try await CallTranscriber.run(plan, send: { try await quiet.send($0, $1, $2, $3) }) { _, range in
            [Float](repeating: 0, count: range.count)
        }
        #expect(quiet.prompts.withLock { $0 }.isEmpty)
        #expect(silent.requests == 0 && silent.skippedSilent == 1 && silent.transcript.segments.isEmpty)
    }

    @Test func chunksCarryTheSpeakersAndTheirTimes() async throws {
        let gemini = FakeGemini(answer: { index in
            index == 1 ? "[00:01-00:02] Аня: Привет\n[00:03-00:04] Sam: Hi\n[00:05-00:06] Nearby 1: Пока"
                : "[00:01-00:02] Аня: Ещё (\(index))"
        })
        let samples = speechLike(seconds: 25)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: samples.count, micSamples: samples.count / 2, mutes: [],
                                        userName: "Sam", service: "Zoom")
        let outcome = try await CallTranscriber.run(plan, maxChunkSeconds: 10, send: { try await gemini.send($0, $1, $2, $3) }) { _, range in
            Array(samples[range])
        }
        let prompts = gemini.prompts.withLock { $0 }
        #expect(prompts.count == 3, "one request a chunk, the mic over after the second")
        #expect(!prompts[0].contains("Earlier in this call"))
        #expect(prompts[1].contains("Earlier in this call these speakers were heard: Аня, Sam (who recorded the call), "
                                    + "Nearby 1 (in the room with Sam). Use the same names"))
        // Each chunk's times on the call's clock: 25 s in three chunks of 25/3 s.
        let chunk = Double(Int(25 * rate + 2) / 3) / rate
        let annas = outcome.transcript.segments.filter { $0.speaker == "Аня" }
        #expect(annas.count == 3)
        for (index, segment) in annas.enumerated() { #expect(abs(segment.start - (1 + Double(index) * chunk)) < 0.01) }
        #expect(outcome.transcript.segments.filter { $0.side == .local }.map(\.speaker) == ["Sam", "Nearby 1"])
    }

    /// The two tracks add sample by sample, each at -3 dB, and the limiter keeps the sum under full scale.
    @Test func theMixIsAlignedWithHeadroomAndNeverClips() {
        var mic = [Float](repeating: 0, count: 1000), remote = [Float](repeating: 0, count: 800)
        mic[100] = 0.5
        remote[200] = 0.5
        let mixed = CallMix.mix(mic: mic, remote: remote, length: 1200)
        #expect(mixed.count == 1200)
        #expect(abs(mixed[100] - 0.5 * CallMix.gain) < 1e-6 && abs(mixed[200] - 0.5 * CallMix.gain) < 1e-6)
        #expect(mixed.enumerated().allSatisfy { $0.offset == 100 || $0.offset == 200 || $0.element == 0 })
        // Both loud at once: over the knee, bent, never 1.
        let loud = CallMix.mix(mic: [1, -1, 0.9], remote: [1, -1, 0.9], length: 3)
        #expect(loud.allSatisfy { abs($0) < 1 && abs($0) > CallMix.knee })
        #expect(loud[0] == -loud[1])
        #expect(CallMix.limit(0.5) == 0.5 && CallMix.limit(CallMix.knee) == CallMix.knee)
        #expect(CallMix.limit(1.2) > CallMix.limit(1.0) && CallMix.limit(1.0) > CallMix.limit(0.9))
        #expect(CallMix.limit(100) == CallMix.ceiling && CallMix.limit(-100) == -CallMix.ceiling)
        // One track only: the mix is that track, as it is.
        #expect(CallMix.mix(mic: [0.25, 0.5], remote: nil, length: 3) == [0.25, 0.5, 0])
        #expect(CallMix.mix(mic: nil, remote: [0.25, 0.5, 0.75, 1], length: 3) == [0.25, 0.5, 0.75])
    }

    /// What the mic heard in a mute never reaches the mix, even from a call whose track still has it; the other side
    /// does.
    @Test func theMicIsSilencedInMutesBeforeItsMixed() throws {
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: Int(4 * rate), micSamples: Int(4 * rate),
                                        mutes: [CallInterval(start: 1, end: 2)], userName: nil, service: nil)
        let read: @Sendable (URL, Range<Int>) throws -> [Float] = { _, range in [Float](repeating: 0.25, count: range.count) }
        // From half a second in: the mute is 0.5 to 1.5 s into this stretch.
        let mixed = try CallTranscriber.mixed(plan, Int(0.5 * rate)..<Int(3.5 * rate), read: read)
        #expect(mixed.count == Int(3 * rate))
        let both = 0.5 * CallMix.gain, remoteOnly = 0.25 * CallMix.gain
        #expect(abs(mixed[Int(0.25 * rate)] - both) < 1e-6)
        #expect(mixed[Int(0.5 * rate)..<Int(1.5 * rate)].allSatisfy { abs($0 - remoteOnly) < 1e-6 })
        #expect(abs(mixed[Int(1.5 * rate)] - both) < 1e-6)
        // A mic muted all through the stretch leaves the other side alone, at full level.
        var muted = plan
        muted.mutes = [CallInterval(start: 0, end: 10)]
        #expect(try CallTranscriber.mixed(muted, 0..<100, read: read) == [Float](repeating: 0.25, count: 100))
    }

    /// A phrase's side is who said it: the person by name or "Me", and "Nearby" people are this Mac's; a rename on
    /// the page doesn't move anyone.
    @Test func sidesComeFromWhoSpoke() {
        var sides = CallSides(me: "Sam")
        #expect(sides.side(of: "Sam") == .local && sides.side(of: "sam") == .local && sides.side(of: "Me") == .local)
        #expect(sides.side(of: "Nearby 2") == .local && sides.side(of: "nearby 1") == .local)
        #expect(sides.side(of: "Аня") == .remote && sides.side(of: "Participant 1") == .remote)
        #expect(sides.side(of: "Nearby Bob") == .remote)
        #expect(sides.speakers == ["Sam", "sam", "Me", "Nearby 2", "nearby 1"])
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Zoom", status: .done)
        call.transcript = CallTranscript(segments: [
            .init(start: 1, end: 2, side: .local, speaker: "Nearby 1", text: "a"),
            .init(start: 3, end: 4, side: .remote, speaker: "Participant 1", text: "b"),
        ])
        call.speakerNames = ["Nearby 1": "Оля", "Participant 1": "Sam"]
        let slots = CallSpeakerPalette.slots(call.transcript)
        #expect(slots["Nearby 1"]?.side == .local && slots["Participant 1"]?.side == .remote)
        #expect(call.name(of: "Nearby 1") == "Оля")
    }

    @MainActor
    @Test func transcribingACallUpdatesItsRecord() async throws {
        let paths = AppPaths.temporary()
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Telegram", service: .telegram, status: .done)
        call.micFile = "mic.m4a"
        call.micSeconds = 10
        store.upsert(call)
        let speech = speechLike(seconds: 10)
        let failing = OSAllocatedUnfairLock(initialState: true)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in
            if failing.withLock({ $0 }) { throw AppError.openRouterMissingKey }
            return CloudResult(text: #"[{"start":"00:01","end":"00:02","speaker":"Sam","text":"Hello"}]"#)
        }
        transcriber.read = { _, range in Array(speech[range]) }
        transcriber.transcribe(call.id)
        #expect(store.call(id: call.id)?.status == .transcribing)
        await transcriber.waitUntilIdle()
        #expect(store.call(id: call.id)?.status == .failed)
        #expect(store.call(id: call.id)?.error != nil)
        failing.withLock { $0 = false }
        transcriber.retranscribe(call.id)
        await transcriber.waitUntilIdle()
        let done = try #require(store.call(id: call.id))
        #expect(done.status == .done && done.error == nil)
        #expect(done.transcript?.segments.map(\.text) == ["Hello"])
    }

    /// The person alone on their mic for a while: every chunk's request carries the same sample of their voice before
    /// the chunk, the prompt says so, and the answer's times are the chunk's, never moved by the sample.
    @Test func everyChunkCarriesTheSameVoiceSampleAndTimesStayTheCalls() async throws {
        let gemini = FakeGemini(answer: { index in "[00:01-00:03] Sam: Привет (\(index))\n[00:04-00:05] Аня: Да" })
        let mic = voiceTrack(seconds: 40, speech: [(0, 7), (20, 7)])
        let remote = voiceTrack(seconds: 40, speech: [(9, 8), (29, 8)], noise: false)
        let answers = AppPaths.temporary().root.appendingPathComponent("answers", isDirectory: true)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: remote.count, micSamples: mic.count, mutes: [],
                                        userName: "Sam", service: "Zoom", answers: answers)
        let outcome = try await CallTranscriber.run(plan, maxChunkSeconds: 20, send: { try await gemini.send($0, $1, $2, $3) }) { url, range in
            Array((url.lastPathComponent == "mic.m4a" ? mic : remote)[range])
        }
        let samples = gemini.samples.withLock { $0 }
        #expect(samples.count == 2)
        let sample = try #require(samples[0])
        #expect(samples[1] == sample, "the same sample for every chunk")
        #expect(sample.count > 1000, "an .m4a")
        let seconds = try #require(outcome.sampleSeconds)
        #expect(seconds >= CallVoiceSample.minSpeech && seconds <= CallVoiceSample.maxSeconds)

        for prompt in gemini.prompts.withLock({ $0 }) {
            #expect(prompt.hasPrefix(CallPrompts.voiceSampleParagraph(me: "Sam")))
            #expect(prompt.contains("The first is a short sample of Sam's voice, recorded on their own microphone "
                                    + "during this call"))
            #expect(prompt.contains("don't transcribe it") && prompt.contains("Times are from the start of the second audio."))
            #expect(prompt.contains("The second audio is a recording of a call on Zoom, both sides mixed"))
            #expect(prompt.contains("The person who recorded it is Sam") && prompt.contains(CallPrompts.format))
        }
        // Times are each chunk's, on the call's clock: 1 s and 21 s.
        let sams = outcome.transcript.segments.filter { $0.speaker == "Sam" }
        #expect(sams.map(\.start) == [1, 21])
        // The answers are kept as they came.
        let kept = try String(contentsOf: answers.appendingPathComponent("1-mix.txt"), encoding: .utf8)
        #expect(kept == "[00:01-00:03] Sam: Привет (1)\n[00:04-00:05] Аня: Да")
        #expect(FileManager.default.fileExists(atPath: answers.appendingPathComponent("2-mix.txt").path))
    }
}

/// A track `seconds` long with `speech` (start, length) in it, faint noise elsewhere (none with `noise` false).
private func voiceTrack(seconds: Double, speech: [(at: Double, length: Double)], noise: Bool = true) -> [Float] {
    var out = [Float](repeating: 0, count: Int(seconds * rate))
    if noise {
        var seed: UInt32 = 777
        for index in out.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            out[index] = 0.002 * (Float(seed >> 8) / Float(1 << 24) - 0.5)
        }
    }
    for stretch in speech {
        let start = Int(stretch.at * rate)
        for (offset, sample) in speechLike(seconds: stretch.length).enumerated() where start + offset < out.count {
            out[start + offset] = sample
        }
    }
    return out
}

/// `seconds` of a voice held without pauses at `gain` of `speechLike`'s loudest, so it's voiced all through even faint.
private func heldVoice(seconds: Double, gain: Double) -> [Float] {
    (0..<Int(seconds * rate)).map { i in
        let t = Double(i) / rate
        var voice = 0.0
        for harmonic in 1...12 { voice += sin(2 * .pi * 140 * Double(harmonic) * t) / Double(harmonic) }
        return Float(gain * 0.08 * (0.75 + 0.25 * sin(2 * .pi * 3 * t)) * voice)
    }
}

/// Which stretches of the person's mic go into the sample of their voice (`CallVoiceSample`).
@Suite struct CallVoiceSampleTests {
    private let micURL = URL(fileURLWithPath: "/mic.m4a"), remoteURL = URL(fileURLWithPath: "/remote.m4a")

    private func pick(mic: [Float], remote: [Float]?, mutes: [CallInterval] = [],
                      remoteFile: Bool = true) throws -> (samples: [Float], spans: [CallInterval])? {
        let plan = CallTranscriber.Plan(remote: remoteFile ? remoteURL : nil, mic: micURL,
                                        remoteSamples: remote?.count ?? 0, micSamples: mic.count, mutes: mutes,
                                        userName: "Sam", service: nil)
        let remoteSamples = remote ?? []
        return try CallVoiceSample.make(plan) { url, range in
            Array((url == micURL ? mic : remoteSamples)[range])
        }
    }

    private func speech(_ spans: [CallInterval]) -> TimeInterval { spans.reduce(0) { $0 + $1.duration } }

    @Test func onlyStretchesWhereThePersonSpokeAloneAreTaken() throws {
        // 0-6: both speak. 20-30 and 40-50: the person alone. 60-78: the other side alone.
        let mic = voiceTrack(seconds: 80, speech: [(0, 6), (20, 10), (40, 10)])
        let remote = voiceTrack(seconds: 80, speech: [(0, 6), (60, 18)], noise: false)
        let picked = try #require(try pick(mic: mic, remote: remote))
        #expect(!picked.spans.isEmpty)
        for span in picked.spans {
            // Each within one of them, give or take `padding` of quiet around the words.
            let inFirst = span.start >= 19.8 && span.end <= 30.2, inSecond = span.start >= 39.8 && span.end <= 50.2
            #expect(inFirst || inSecond, "\(span)")
        }
        #expect(picked.spans.allSatisfy { $0.duration >= CallVoiceSample.minStretch })
        let total = speech(picked.spans) + Double(picked.spans.count - 1) * CallVoiceSample.pause
        #expect(total >= 8 && total <= CallVoiceSample.maxSeconds + 0.01)
        // The stretches as read, a pause between each two: nothing else.
        let pauses = (picked.spans.count - 1) * Int(CallVoiceSample.pause * rate)
        #expect(abs(picked.samples.count - (Int(speech(picked.spans) * rate) + pauses)) <= picked.spans.count)
        #expect(picked.spans == picked.spans.sorted { $0.start < $1.start }, "in the call's order")
    }

    @Test func mutedStretchesAreNeverTaken() throws {
        // A track from before the mic was silenced in mutes still has what was said muted: it's zeroed first.
        let mic = voiceTrack(seconds: 40, speech: [(0, 40)])
        let mutes = [CallInterval(start: 0, end: 18), CallInterval(start: 30, end: 34)]
        let picked = try #require(try pick(mic: mic, remote: nil, mutes: mutes, remoteFile: false))
        for span in picked.spans {
            #expect(mutes.allSatisfy { $0.overlap(span.start, span.end) == 0 }, "\(span)")
        }
        #expect(speech(picked.spans) >= 8)
        // Muted all through: nothing to take.
        #expect(try pick(mic: mic, remote: nil, mutes: [CallInterval(start: 0, end: 40)], remoteFile: false) == nil)
    }

    @Test func tooLittleCleanSpeechSendsNoSample() throws {
        // Three seconds alone; the rest over the other side.
        let mic = voiceTrack(seconds: 40, speech: [(0, 3), (10, 25)])
        let remote = voiceTrack(seconds: 40, speech: [(9, 30)], noise: false)
        #expect(try pick(mic: mic, remote: remote) == nil)
        #expect(try pick(mic: voiceTrack(seconds: 20, speech: [(5, 3)]), remote: nil, remoteFile: false) == nil)
        #expect(try pick(mic: [Float](repeating: 0, count: Int(20 * rate)), remote: nil, remoteFile: false) == nil)
        // Two clean stretches of 2.5 s, well clear of the other side: 5.6 s with the padding, short of `minSpeech`.
        let remote2 = voiceTrack(seconds: 40, speech: [(0, 5), (30, 8)], noise: false)
        let two = voiceTrack(seconds: 40, speech: [(0, 5), (10, 2.5), (18, 2.5)])
        #expect(try pick(mic: two, remote: remote2) == nil)
        // A third makes enough.
        let three = voiceTrack(seconds: 40, speech: [(0, 5), (10, 2.5), (18, 2.5), (24, 2.5)])
        let picked = try #require(try pick(mic: three, remote: remote2))
        #expect(picked.spans.count == 3 && speech(picked.spans) >= CallVoiceSample.minSpeech)
    }

    /// A call on speakers with the person saying nothing: their mic hears the other side a moment late and quieter,
    /// the room ringing on after each phrase, and some of them faintly in the other side's pauses. None of it is the
    /// person, so there's no sample. Their own voice in the same pauses, much nearer the mic, is.
    @Test func theOtherSideThroughTheSpeakersIsNeverThePersonsSample() throws {
        let seconds = 60.0
        // The other side speaks 8 s, then 5 s of quiet, and so on.
        let turns: [(at: Double, length: Double)] = [(0, 8), (13, 8), (26, 8), (39, 8), (52, 8)]
        let remote = voiceTrack(seconds: seconds, speech: turns, noise: false)
        // What the mic hears of them: 60 ms late, 16 dB down, and the room's reflections fading over half a second.
        var echo = voiceTrack(seconds: seconds, speech: [])
        for (delay, gain) in [(0.06, Float(0.15)), (0.15, 0.08), (0.3, 0.04), (0.5, 0.02)] {
            let shift = Int(delay * rate)
            for index in shift..<echo.count { echo[index] += gain * remote[index - shift] }
        }
        // In each pause, 2.8 s of `voice` well clear of the other side (a second after they stop, more before they
        // start again).
        func call(_ voice: [Float]) -> [Float] {
            var mic = echo
            for pause in [9.0, 22, 35, 48] {
                let start = Int(pause * rate)
                for (offset, sample) in voice.enumerated() { mic[start + offset] += sample }
            }
            return mic
        }
        #expect(try pick(mic: echo, remote: remote) == nil)
        // A voice in those pauses no louder than the other side through the speakers (one of them the track missed,
        // or the room): not the person's, though it's clear of the other side's track and as long as theirs would be.
        #expect(try pick(mic: call(heldVoice(seconds: 2.8, gain: 0.15)), remote: remote) == nil)
        // The person's own voice there, near the mic: a sample, from those pauses only.
        let picked = try #require(try pick(mic: call(speechLike(seconds: 2.8)), remote: remote))
        #expect(speech(picked.spans) >= CallVoiceSample.minSpeech)
        for span in picked.spans {
            #expect([9.0, 22, 35, 48].contains { span.start >= $0 - 0.2 && span.end <= $0 + 3 }, "\(span)")
        }
    }

    /// Speech that starts right after the other side stops, or runs up to when they start, may be their voice ringing
    /// on through the speakers: left out whole. So is a stretch too short to tell.
    @Test func stretchesNearTheOtherSideOrShortAreLeftOut() throws {
        let remote = voiceTrack(seconds: 60, speech: [(0, 6), (15, 6), (30, 6), (45, 6)], noise: false)
        // The other side's voice ends at 5.75, 20.75, 35.75 and 50.75 (the last quarter of each second is a pause).
        // 6.1: 0.35 s after them. 26.0-29.6: 0.4 s before them. 40: 1.5 s, clear of them.
        let near = voiceTrack(seconds: 60, speech: [(6.1, 4), (26, 3.6), (40, 1.5)])
        #expect(try pick(mic: near, remote: remote) == nil)
        // The same speech a second clear of them on both sides is taken.
        let clear = voiceTrack(seconds: 60, speech: [(7, 4), (25.5, 3.1), (40, 1.5)])
        let picked = try #require(try pick(mic: clear, remote: remote))
        #expect(picked.spans.count == 2, "not the 1.5 s one: \(picked.spans)")
        #expect(picked.spans.allSatisfy { $0.duration >= CallVoiceSample.minStretch })
    }

    @Test func withoutTheOtherSidesTrackAnySpeechWillDo() throws {
        let mic = voiceTrack(seconds: 60, speech: [(5, 50)])
        let alone = try #require(try pick(mic: mic, remote: nil, remoteFile: false))
        // One long stretch, cut to the most a sample takes.
        #expect(alone.spans.count == 1)
        #expect(abs(speech(alone.spans) - CallVoiceSample.maxSeconds) < 0.02)
        #expect(alone.spans[0].start >= 4.8)
        // A track for the other side that's silent all through is no track.
        let silent = try #require(try pick(mic: mic, remote: [Float](repeating: 0, count: mic.count)))
        #expect(silent.spans == alone.spans)
    }
}

// MARK: - Monitor

@MainActor
@Suite(.serialized) struct CallMonitorTests {
    /// A made-up Mac: which apps use the mic and play sound, what the browser's tabs say, and the track sources each
    /// recording got.
    @MainActor final class Rig {
        var records: [CoreAudioHAL.ProcessRecord] = []
        var tabs: [String] = []
        /// Each tab's id (`BrowserTabs.TabID`), in `tabs`' order; nil: the browser gives none.
        var tabIDs: [Int]?
        /// A window without a tab strip titled so, besides the one with `tabs`: Chrome's picture-in-picture window.
        var pip: String?
        /// Accessibility allowed.
        var canReadWindows = true
        /// The browser shows its windows to Accessibility.
        var windowsReadable = true
        /// What the followed app's Mute button says.
        var mute: MuteState = .unknown("test")
        /// The apps whose windows were read, a read at a time.
        var reads: [String] = []
        /// What the extension says about the browser; nil: what `tabs` show (`mirroredPages`).
        var pages: BrowserPages?
        /// The browser has the extension.
        var hasExtension = true
        var sources: [[CallJournal.Track: FakeSource]] = []
        var asked: [CallMonitor.CallInfo] = []
        var answered: [UUID] = []
        /// The wall clock the monitor reads (`Dependencies.now`); `pollTracking` keeps it in step with the poll's time.
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        let paths: AppPaths
        let settings = AppSettings.inMemory()
        let store: CallStore
        let transcriber: CallTranscriber
        var monitor: CallMonitor!

        init(mode: CallRecordingMode = .ask, paths: AppPaths = .temporary()) {
            self.paths = paths
            settings.callRecording = mode
            settings.callSources = CallSources(apps: Self.listedApps, sites: Self.listedSites)
            store = CallStore(paths: paths, settings: settings)
            store.load()
            transcriber = CallTranscriber(store: store) { _, _, _, _ in
                CloudResult(text: #"[{"start":"00:01","end":"00:03","speaker":"Sam","text":"Hello there"}]"#)
            }
            let sensors = CallWatch.Sensors(
                processRecords: { [unowned self] in records },
                app: { CallApp(bundleID: $0.bundleID) },
                pids: { _ in [] },
                canReadWindows: { [unowned self] in canReadWindows },
                readWindow: { [unowned self] app, _, following, done in
                    reads.append(app.id)
                    let windows = windowsReadable
                        ? [BrowserTabs.Window(title: tabs.first, tabs: tabs.enumerated().map { index, title in
                            BrowserTabs.Tab(title: title, selected: nil, id: tabIDs.map { BrowserTabs.TabID($0[index]) })
                        })] + (pip.map { [BrowserTabs.Window(title: $0, tabs: [.stripless($0)])] } ?? [])
                        : []
                    let isBrowser = CallAppKind.of(app.id) == .browser
                    done(CallMuteReader.Report(
                        read: MuteRead(state: mute, inCall: nil, detail: ""), isBrowser: isBrowser,
                        tab: isBrowser ? BrowserTabs.callTab(in: windows, following: following) : nil,
                        windowCount: windows.count, otherTabPlaysAudio: BrowserTabs.otherTabPlaysAudio(
                            in: windows, besides: BrowserTabs.callTab(in: windows, following: following))))
                },
                releaseWindows: {},
                pages: { [unowned self] app in
                    CallAppKind.of(app.id) == .browser && hasExtension ? pages ?? mirroredPages : nil
                })
            let deps = CallMonitor.Dependencies(
                sensors: sensors, clock: { 0 }, now: { [unowned self] in now },
                makeSources: { [unowned self] _ in
                    let made = [CallJournal.Track.mic: FakeSource(), .remote: FakeSource()]
                    sources.append(made)
                    return made
                },
                appName: { Self.names[$0.id] ?? $0.id })
            monitor = CallMonitor(settings: settings, store: store, transcriber: transcriber, dependencies: deps)
            monitor.onAsk = { [unowned self] in asked.append($0) }
            monitor.onAnswered = { [unowned self] in answered.append($0) }
            // Transcribed as a call ends, as before the wait for a rejoin; the tests of that wait set their own.
            monitor.rejoinWindow = 0
        }

        static let names = ["com.google.Chrome": "Google Chrome", "com.apple.FaceTime": "FaceTime",
                            "com.microsoft.teams2": "Microsoft Teams", "net.whatsapp.WhatsApp": "WhatsApp"]

        /// Every app the tests have calls in, on the list.
        static let listedApps = [
            "com.apple.FaceTime", "com.microsoft.teams2", "net.whatsapp.WhatsApp", "com.hnc.Discord",
            "ru.keepcoder.Telegram", "us.zoom.xos", "com.tinyspeck.slackmacgap", "ru.yandex.desktop.telemost",
        ].map { CallSources.App(bundleID: $0, name: names[$0] ?? $0) }
        /// Every call service's site, and `site.example` for a site no service is known for.
        static let listedSites = ["meet.google.com", "app.slack.com", "app.zoom.us", "discord.com", "web.telegram.org",
                                  "telemost.yandex.ru", "site.example"]

        /// The extension, as it sees `tabs`: each tab that records the mic or is titled like a call service, as a
        /// page of its service's site (`site.example` for any other) holding the mic, not yet saying it's in a call.
        /// So the browser is listened to, and its tab strip tells the rest, as without the extension.
        var mirroredPages: BrowserPages {
            BrowserPages(pages: tabs.enumerated().compactMap { index, title in
                let parsed = BrowserTabs.parse(title)
                let service = CallService.of(pageTitle: parsed.page)
                guard parsed.recording?.hasMic == true || service != nil else { return nil }
                let host = switch service {
                case .meet?: "meet.google.com"
                case .slack?: "app.slack.com"
                case .zoom?: "app.zoom.us"
                case .discord?: "discord.com"
                case .telegram?: "web.telegram.org"
                case .telemost?: "telemost.yandex.ru"
                case nil: "site.example"
                }
                return BrowserPages.Page(id: BrowserTabs.TabID(BrowserBridge.firstTabID + index),
                                         tab: BrowserProtocol.Tab(id: index, host: host, title: parsed.page,
                                                                  inCall: false, micLive: true))
            })
        }

        func app(_ bundleID: String, pid: pid_t = 100, object: AudioObjectID = 10, mic: Bool, sound: Bool) {
            records.removeAll { $0.pid == pid }
            records.append(CoreAudioHAL.ProcessRecord(objectID: object, pid: pid, bundleID: bundleID,
                                                      isRunningInput: mic, isRunningOutput: sound,
                                                      inputDevices: [], outputDevices: []))
        }

        func poll(_ times: some Sequence<Double>) {
            for time in times { monitor.poll(at: time) }
        }

        /// The same, the wall clock moving with the poll's time from the rig's start.
        func pollTracking(_ times: some Sequence<Double>) {
            for time in times {
                now = Date(timeIntervalSince1970: 1_790_000_000 + time)
                monitor.poll(at: time)
            }
        }

        var journalFiles: Set<String> { files(in: paths.callJournals) }
    }

    private static let meet = "Meet – abc-defg-hij - Camera and microphone recording"

    @Test func aMeetTabIsAskedAboutOnceItsACall() async throws {
        let rig = Rig()
        rig.tabs = ["YouTube - Audio playing", Self.meet]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5])
        guard case .suspected(let info) = rig.monitor.state else { Issue.record("not suspected"); return }
        #expect(info.service == .meet && info.pageTitle == "Meet – abc-defg-hij")
        #expect(rig.asked.isEmpty)
        rig.poll([21])
        guard case .asking(let asking) = rig.monitor.state else { Issue.record("not asking"); return }
        #expect(rig.asked.map(\.id) == [asking.id])
        #expect(asking.title == "Google Meet")
        // Recording since the suspicion: the journal is there.
        await rig.store.journal?.settle()
        #expect(rig.journalFiles.contains("\(asking.id.uuidString)-mic.wav"))
        // A tap of Chrome's processes; a new helper joins it.
        rig.app("com.google.Chrome", pid: 101, object: 11, mic: false, sound: true)
        rig.poll([21.5])
        #expect(rig.sources.first?[.remote]?.retargets == [[10, 11]])

        // No: the recording goes, and that call isn't recorded again.
        rig.monitor.discard()
        #expect(rig.monitor.state == .idle)
        #expect(rig.answered == [asking.id])
        await rig.store.journal?.settle()
        #expect(rig.journalFiles.isEmpty)
        rig.poll([22, 23, 50])
        #expect(rig.monitor.state == .idle)
        #expect(rig.sources.count == 1)
        #expect(rig.store.calls.isEmpty)
    }

    /// The tap takes all of Chrome's sound: another tab playing meanwhile is noted, so the transcript can be read
    /// with that in mind.
    @Test func anotherTabsSoundIsNoted() async throws {
        let rig = Rig(mode: .automatic)
        rig.tabs = [Self.meet]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5, 21])
        guard case .recording(let info) = rig.monitor.state else { Issue.record("not kept"); return }
        // Its window is read every 3 s (no Mute button known here): at 24 and at 30.
        rig.tabs = [Self.meet, "Lo-fi beats - YouTube - Audio playing"]
        rig.poll([24, 25])
        rig.tabs = [Self.meet]
        rig.poll([30, 31])
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        let call = try #require(rig.store.call(id: info.id))
        #expect(call.otherBrowserAudio == [CallInterval(start: 24, end: 30)])
        #expect(call.service == .meet && call.pageTitle == "Meet – abc-defg-hij")
        #expect(BrowserTabs.isPlayingAudio("YouTube – воспроизводится аудио"))
        #expect(!BrowserTabs.isPlayingAudio("Meet – abc"))
    }

    /// No list of call apps: Teams, WhatsApp, FaceTime are calls like any other, named by the app, mute unknown, and
    /// their windows aren't read (nobody knows their controls).
    @Test func anyAppWithMicAndSoundIsACall() {
        for bundleID in ["com.microsoft.teams2", "net.whatsapp.WhatsApp", "com.apple.FaceTime"] {
            let rig = Rig()
            rig.app(bundleID, mic: true, sound: true)
            rig.poll([0, 0.5, 21])
            guard case .asking(let info) = rig.monitor.state else { Issue.record("\(bundleID) not asked about"); continue }
            #expect(info.title == Rig.names[bundleID])
            #expect(info.service == nil && !info.muteKnown)
            #expect(rig.asked.map(\.id) == [info.id])
            #expect(rig.reads.isEmpty)
        }
        // A known service's app still reads its window for mute.
        let slack = Rig()
        slack.app("com.tinyspeck.slackmacgap", mic: true, sound: true)
        slack.poll([0])
        #expect(slack.reads == ["com.tinyspeck.slackmacgap"])
        // Telemost's desktop app is a call like any, and still Telemost.
        let telemost = Rig()
        telemost.app("ru.yandex.desktop.telemost", mic: true, sound: true)
        telemost.poll([0, 21])
        #expect(telemost.monitor.current?.title == "Telemost")
    }

    @Test func musicAndRecordingAppsAreNeverCalls() {
        for bundleID in ["com.apple.garageband10", "com.obsproject.obs-studio", "com.ableton.live.11"] {
            let rig = Rig(mode: .automatic)
            rig.app(bundleID, mic: true, sound: true)
            rig.poll([0, 0.5, 21, 22])
            #expect(rig.monitor.state == .idle, "\(bundleID)")
            #expect(rig.sources.isEmpty)
            // It doesn't stand in the way of a call that starts meanwhile.
            rig.app("ru.keepcoder.Telegram", pid: 200, object: 20, mic: true, sound: true)
            rig.poll([23])
            guard case .suspected(let telegram) = rig.monitor.state else { Issue.record("Telegram not noticed"); return }
            #expect(telegram.service == .telegram)
        }
        #expect(CallDenylist.denies(CallApp(bundleID: "com.apple.QuickTimePlayerX")!))
        #expect(CallDenylist.denies(CallApp(bundleID: "com.ableton.live")!))
        #expect(!CallDenylist.denies(CallApp(bundleID: "com.ableton.livestream")!))
        #expect(!CallDenylist.denies(CallApp(bundleID: "com.apple.FaceTime")!))
        // Off: nothing is noticed.
        let off = Rig(mode: .off)
        off.app("ru.keepcoder.Telegram", mic: true, sound: true)
        off.poll([0, 21])
        #expect(off.monitor.state == .idle && off.sources.isEmpty)
    }

    /// Any site whose tab says it records the mic is a call, titled by its page.
    @Test func aBrowserTabUsingTheMicIsACallTitledByItsPage() async throws {
        let rig = Rig()
        rig.tabs = ["(2) Inbox - Gmail", "ChatGPT - Microphone recording"]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5, 21])
        guard case .asking(let info) = rig.monitor.state else { Issue.record("not asking"); return }
        #expect(info.title == "ChatGPT" && info.service == nil && info.pageTitle == "ChatGPT")
        #expect(!info.muteKnown)
        rig.monitor.keep()
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        let call = try #require(rig.store.call(id: info.id))
        #expect(call.title == "ChatGPT" && CallFormat.title(call) == "ChatGPT")
        #expect(CallFormat.place(call) == "In Google Chrome")

        // A browser with mic and sound but no tab that says so (a camera only, nothing at all): not listened to.
        let none = Rig(mode: .automatic)
        none.tabs = ["Photo Booth Online - Camera recording", "Lo-fi beats - YouTube - Audio playing"]
        none.app("com.google.Chrome", mic: true, sound: true)
        none.poll([0, 0.5, 5, 21, 22])
        #expect(none.monitor.state == .idle && none.sources.isEmpty)

        // A listed site holds the mic, but no tab on the strip records it: dropped once it's had its time to say.
        let unplaced = Rig(mode: .automatic)
        unplaced.pages = BrowserPages(pages: [BrowserPages.Page(
            id: BrowserTabs.TabID(BrowserBridge.firstTabID),
            tab: BrowserProtocol.Tab(id: 1, host: "site.example", title: "Recorder", inCall: false, micLive: true))])
        unplaced.tabs = ["Photo Booth Online - Camera recording"]
        unplaced.app("com.google.Chrome", mic: true, sound: true)
        unplaced.poll([0, 0.5, 5])
        #expect(unplaced.monitor.isRecording)
        unplaced.poll([CallMonitor.classifyWithin + 0.5])
        #expect(unplaced.monitor.state == .idle)
        await unplaced.store.journal?.settle()
        #expect(unplaced.journalFiles.isEmpty)
        unplaced.poll([21, 22])
        #expect(unplaced.monitor.state == .idle && unplaced.sources.count == 1)
    }

    /// A browser without the extension isn't listened to at all: what its tab strip shows doesn't make a call.
    @Test func aBrowserWithoutTheExtensionIsNeverACall() {
        let rig = Rig(mode: .automatic)
        rig.hasExtension = false
        rig.tabs = [Self.meet]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5, 21, 22])
        #expect(rig.monitor.state == .idle && rig.sources.isEmpty && rig.reads.isEmpty)
        // Nor with Accessibility off, the browser whole.
        let blind = Rig(mode: .automatic)
        blind.hasExtension = false
        blind.canReadWindows = false
        blind.app("com.google.Chrome", mic: true, sound: true)
        blind.poll([0, 0.5, 21, 22])
        #expect(blind.monitor.state == .idle && blind.sources.isEmpty)
    }

    /// Only the apps on the list: one off it is never followed, so it doesn't stand in the way of one on it.
    @Test func anAppOffTheListIsNeverFollowed() {
        let rig = Rig(mode: .automatic)
        rig.settings.stopRecordingCalls(in: "com.apple.FaceTime")
        rig.app("com.apple.FaceTime", mic: true, sound: true)
        rig.poll([0, 0.5, 21, 22])
        #expect(rig.monitor.state == .idle && rig.sources.isEmpty && rig.reads.isEmpty)
        rig.app("com.hnc.Discord", pid: 200, object: 20, mic: true, sound: true)
        rig.poll([23])
        #expect(rig.monitor.current?.service == .discord)
        // Added back: its next call is one.
        let added = Rig(mode: .automatic)
        added.settings.callSources = .defaults
        added.app("com.apple.FaceTime", mic: true, sound: true)
        added.poll([0, 21])
        #expect(added.monitor.state == .idle)
        added.settings.recordCalls(in: CallSources.App(bundleID: "com.apple.FaceTime", name: "FaceTime"))
        added.poll([21.5, 22])
        #expect(added.monitor.isRecording)
    }

    /// Only the sites on the list: a tab of another site with the mic isn't a call, in any browser; Meet's site is
    /// every meeting.
    @Test func aSiteOffTheListIsNeverACall() async {
        let meet = Rig(mode: .automatic)
        meet.settings.stopRecordingCalls(onSite: "meet.google.com")
        meet.tabs = [Self.meet]
        meet.app("com.apple.Safari", mic: true, sound: true)
        meet.poll([0, 0.5, 21, 22, 40])
        #expect(meet.monitor.state == .idle && meet.sources.isEmpty)

        // The extension says the tab is in a call: a site off the list still isn't one.
        let told = Rig(mode: .automatic)
        told.pages = BrowserPages(pages: [BrowserPages.Page(
            id: BrowserTabs.TabID(BrowserBridge.firstTabID),
            tab: BrowserProtocol.Tab(id: 1, host: "chatgpt.com", title: "ChatGPT", inCall: true, micLive: true))])
        told.app("com.google.Chrome", mic: true, sound: true)
        told.poll([0, 0.5, 21, 22])
        #expect(told.monitor.state == .idle && told.sources.isEmpty)
        // Record Calls Here on it: from the next look, it's one, as a site of its own.
        told.settings.recordCalls(onSite: "chatgpt.com")
        told.poll([22.5, 23, 44])
        guard case .recording(let info) = told.monitor.state else { Issue.record("not recorded"); return }
        #expect(info.title == "ChatGPT" && info.service == nil)
    }

    /// A tab that leaves the list mid-call (Stop Recording Here) drops a call not yet kept by the menu bar.
    @Test func aSiteTakenOffMidCallDropsItsSuspicion() async {
        let rig = Rig(mode: .ask)
        rig.pages = BrowserPages(pages: [BrowserPages.Page(
            id: BrowserTabs.TabID(BrowserBridge.firstTabID),
            tab: BrowserProtocol.Tab(id: 1, host: "meet.google.com", room: "abc-defg-hij", title: "Meet",
                                     inCall: true, micLive: true, muted: false))])
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5, 1])
        #expect(rig.monitor.isRecording)
        rig.settings.stopRecordingCalls(onSite: "meet.google.com")
        rig.poll([1.5])
        #expect(rig.monitor.state == .idle)
        await rig.store.journal?.settle()
        #expect(rig.journalFiles.isEmpty)
    }

    @Test func aSuspicionThatDropsIsDeleted() async {
        let rig = Rig()
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0])
        #expect(rig.monitor.isRecording)
        // A voice note played back while recording another: not 20 s of both.
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll([5, 7])
        #expect(rig.monitor.state == .idle)
        await rig.store.journal?.settle()
        #expect(rig.journalFiles.isEmpty)
        #expect(rig.asked.isEmpty)
    }

    @Test func aKeptCallEndsInTheStoreTranscribed() async throws {
        let rig = Rig()
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .asking(let info) = rig.monitor.state else { Issue.record("not asking"); return }
        #expect(info.muteKnown)
        let mic = try #require(rig.sources.first?[.mic])
        let remote = try #require(rig.sources.first?[.remote])
        mic.push(speechLike(seconds: 12), at: 0)
        remote.push([Float](repeating: 0, count: Int(12 * rate)), at: 0)
        rig.monitor.keep()
        guard case .recording = rig.monitor.state else { Issue.record("not recording"); return }
        #expect(rig.store.call(id: info.id)?.status == .recording)
        // Telegram mutes by giving the mic back.
        rig.app("ru.keepcoder.Telegram", mic: false, sound: true)
        rig.poll([25, 27])
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([30])
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll(stride(from: 40.0, through: 101, by: 1))
        #expect(rig.monitor.state == .ending || rig.monitor.state == .idle)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.monitor.state == .idle)
        let call = try #require(rig.store.call(id: info.id))
        #expect(call.status == .done)
        #expect(call.service == .telegram && call.muteKnown)
        #expect(call.muteIntervals.count == 1)
        #expect(abs((call.muteIntervals.first?.start ?? 0) - 25) < 0.01)
        #expect(abs(call.micSeconds - 12) < 0.01)
        #expect(call.remoteProblem == CallStore.silentTapMessage)
        #expect(call.transcript?.segments.map(\.text) == ["Hello there"])
        await rig.store.journal?.settle()
        #expect(rig.journalFiles.isEmpty)
    }

    /// Telegram mutes by giving the mic back: the sidecar says so as it's seen, from when it began, and the kept
    /// call's mic is silent there.
    @Test func aMuteSilencesTheMicFromWhenItBegan() async throws {
        let rig = Rig(mode: .automatic)
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording(let info) = rig.monitor.state else { Issue.record("not kept"); return }
        let journal = try #require(rig.store.journal)
        func sidecar() async throws -> CallJournal.Info {
            await journal.settle()
            return try JSONDecoder().decode(CallJournal.Info.self, from: Data(contentsOf: journal.infoURL(for: info.id)))
        }
        // The mic's audio comes as the call goes, up to each look: the journal writes it meanwhile.
        let mic = try #require(rig.sources.first?[.mic])
        let voice = speechLike(seconds: 40)
        func upTo(_ from: Double, _ to: Double) -> [Float] { Array(voice[Int(from * rate)..<Int(to * rate)]) }
        mic.push(upTo(0, 25), at: 0)
        rig.app("ru.keepcoder.Telegram", mic: false, sound: true)
        rig.poll([25])
        mic.push(upTo(25, 26.5), at: nil)
        rig.poll([26.5])
        let muted = try await sidecar()
        #expect(abs((muted.mutedSince ?? 0) - 25) < 0.01)
        #expect(abs((muted.mutes.last?.start ?? 0) - 25) < 0.01)
        mic.push(upTo(26.5, 30), at: nil)
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([30])
        let unmuted = try await sidecar()
        #expect(unmuted.mutedSince == nil && unmuted.mutes.count == 1)
        mic.push(upTo(30, 40), at: nil)
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll(stride(from: 40.0, through: 101, by: 1))
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()

        let call = try #require(rig.store.call(id: info.id))
        #expect(call.micSilencedWhenMuted && call.muteIntervals.count == 1)
        let url = try #require(rig.store.audioURL(of: call, track: .mic))
        func level(_ from: Double, _ to: Double) throws -> Float {
            let samples = try CallAudio.read(url, range: Int(from * rate)..<Int(to * rate))
            return (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
        }
        #expect(try level(25.2, 29.8) < 0.001)
        #expect(try level(20.1, 24.7) > 0.01)
        #expect(try level(30.2, 34.7) > 0.01)
        #expect(CallFormat.notes(call).first?.hasSuffix("; your mic wasn’t recorded then.") == true)
    }

    /// Telegram mutes by letting go of the mic: the recording lets go of it too (so macOS's mic light isn't on because
    /// of this app), once the detector counts it off, and takes it again at the first look that sees Telegram take it.
    /// The other side's track never stops. Hanging up lets go of it too, until the call is over. Each step is logged.
    @Test func theMicIsLetGoWhileTheCallAppHasLetGoOfIt() async throws {
        let (log, logs) = (DiagnosticLog(), FileManager.default.temporaryDirectory
            .appendingPathComponent("calls-log-\(UUID().uuidString)", isDirectory: true))
        log.start(directory: logs)
        defer {
            log.stop()
            log.flush()
            try? FileManager.default.removeItem(at: logs)
        }
        let rig = Rig(mode: .automatic)
        rig.monitor.log = log
        // This app records the mic too, in a process the HAL lists like any other.
        func ownMic(_ on: Bool) {
            rig.app("dev.transcribe-thing.app", pid: getpid(), object: 99, mic: on, sound: false)
        }
        ownMic(true)
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording(let info) = rig.monitor.state else { Issue.record("not kept"); return }
        let mic = try #require(rig.sources.first?[.mic])
        let remote = try #require(rig.sources.first?[.remote])
        // This app's own mic going off isn't Telegram letting go of it.
        ownMic(false)
        rig.poll([22, 23, 24])
        #expect(mic.holds.isEmpty && rig.monitor.current?.mutes.isEmpty == true)
        ownMic(true)

        // Nor does it hide Telegram letting go.
        rig.app("ru.keepcoder.Telegram", mic: false, sound: true)
        rig.poll([25, 26])
        #expect(mic.holds.isEmpty, "off for under 1.5 s: a device switching, not let go")
        rig.poll([26.5])
        #expect(mic.holds == ["release"], "let go when the detector counts Telegram's mic off")
        ownMic(false)
        rig.poll([27, 28, 29])
        #expect(mic.holds == ["release"], "once")
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([30])
        #expect(mic.holds == ["release", "retake"], "taken again at the first look that sees Telegram take it")
        ownMic(true)
        mic.retook(.failed(attempt: 1))
        mic.retook(.delivered(seconds: 0.084, failures: 1))
        rig.poll([31, 32])
        #expect(mic.holds == ["release", "retake"])

        // Hung up: the mic is let go while the detector waits out its minute, then the recording just stops.
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll(stride(from: 40.0, through: 101, by: 1))
        #expect(mic.holds == ["release", "retake", "release"])
        #expect(remote.holds.isEmpty, "the other side is recorded throughout")
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(mic.stopped && remote.stopped)
        let call = try #require(rig.store.call(id: info.id))
        #expect(call.muteIntervals.count == 1 && abs(call.muteIntervals[0].start - 25) < 0.01, "hanging up isn't a mute")
        #expect(CallFormat.notes(call).first?.hasSuffix("; your mic wasn’t recorded then.") == true)

        for _ in 0..<100 where !log.retainedText().contains("call.micRetaken") { try await Task.sleep(for: .milliseconds(10)) }
        let text = log.retainedText()
        let id = CallTranscriber.shortID(info.id)
        #expect(text.contains("call.micReleased call=\(id) app=ru.keepcoder.Telegram service=telegram mute=yes"))
        #expect(text.contains("call.micReleased call=\(id) app=ru.keepcoder.Telegram service=telegram mute=no"),
                "hanging up isn't a mute")
        #expect(text.contains("call.micRetakeFailed call=\(id) app=ru.keepcoder.Telegram service=telegram attempt=1"))
        #expect(text.contains("call.micRetaken call=\(id) app=ru.keepcoder.Telegram service=telegram ms=84 failures=1"))
        #expect(text.components(separatedBy: "call.micReleased").count == 3)
    }

    /// Discord, Meet and the like keep the mic while muted by their button: so does the recording, as before, the mic
    /// silenced in the mute.
    @Test func aMicTheCallAppKeepsWhileMutedIsKept() async throws {
        let discord = Rig(mode: .automatic)
        discord.app("com.hnc.Discord", mic: true, sound: true)
        discord.poll(stride(from: 0.0, through: 21, by: 1))
        guard case .recording = discord.monitor.state else { Issue.record("not kept"); return }
        discord.mute = .muted
        discord.poll(stride(from: 22.0, through: 40, by: 1))
        discord.mute = .live
        discord.poll(stride(from: 41.0, through: 50, by: 1))
        let mic = try #require(discord.sources.first?[.mic])
        #expect(discord.monitor.current?.mutes.count == 1)
        #expect(mic.holds.isEmpty)
        discord.monitor.stop(keep: false)

        let meet = Rig(mode: .automatic)
        meet.tabs = [Self.meet]
        meet.mute = .muted
        meet.app("com.google.Chrome", mic: true, sound: true)
        meet.poll(stride(from: 0.0, through: 40, by: 1))
        guard case .recording(let muted) = meet.monitor.state else { Issue.record("not kept"); return }
        #expect(muted.mutes.first?.start == 0, "muted from the start")
        #expect(try #require(meet.sources.first?[.mic]).holds.isEmpty)
        meet.monitor.stop(keep: false)
    }

    /// A menu bar recording has no call app to follow: it keeps the mic whatever an app does. So does a noticed call
    /// the person started recording from the menu bar, which records everything until Stop: a mic let go with the
    /// call app is taken again at once.
    @Test func aRecordingFromTheMenuBarKeepsTheMic() async throws {
        let manual = Rig()
        manual.monitor.startManual()
        manual.app("ru.keepcoder.Telegram", mic: true, sound: true)
        manual.poll([0, 21])
        manual.app("ru.keepcoder.Telegram", mic: false, sound: true)
        manual.poll(stride(from: 22.0, through: 40, by: 1))
        guard case .recording(let info) = manual.monitor.state, info.manual else { Issue.record("not manual"); return }
        #expect(try #require(manual.sources.first?[.mic]).holds.isEmpty)
        manual.monitor.stop(keep: false)

        let pinned = Rig(mode: .automatic)
        pinned.app("ru.keepcoder.Telegram", mic: true, sound: true)
        pinned.poll([0, 21])
        pinned.app("ru.keepcoder.Telegram", mic: false, sound: true)
        pinned.poll([22, 23, 24])
        let mic = try #require(pinned.sources.first?[.mic])
        #expect(mic.holds == ["release"])
        pinned.monitor.startManual()
        #expect(mic.holds == ["release", "retake"], "taken again as the person starts recording it")
        pinned.poll(stride(from: 25.0, through: 40, by: 1))
        #expect(mic.holds == ["release", "retake"])
        pinned.monitor.stop(keep: false)
    }

    /// The log of 2026-10-12: a Slack huddle in Chrome, its tab retitled by an extension ("... - Slack [Main] 🏠")
    /// and again with each channel the person opens, muted from the start. One call, Slack's, named by the page it
    /// began on; the mic is silenced from its very first second, on disk as it's written and in the store.
    @Test func aSlackHuddleMutedFromTheStartIsOneCallWithItsMicSilent() async throws {
        let rig = Rig(mode: .automatic)
        rig.mute = .muted
        let general = "general (Channel) - V-Soft - Slack [Main] 🏠"
        rig.tabs = [general + " - Microphone recording", "Inbox - Gmail"]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 0.5])
        guard case .suspected(let info) = rig.monitor.state else { Issue.record("not suspected"); return }
        #expect(info.service == .slack && info.muteKnown)
        let journal = try #require(rig.store.journal)
        func sidecar() async throws -> CallJournal.Info {
            await journal.settle()
            return try JSONDecoder().decode(CallJournal.Info.self, from: Data(contentsOf: journal.infoURL(for: info.id)))
        }
        #expect(try await sidecar().mutedSince == 0, "muted at the first read: from the call's start")

        let mic = try #require(rig.sources.first?[.mic])
        let voice = speechLike(seconds: 60)
        mic.push(Array(voice[..<Int(30 * rate)]), at: 0)
        rig.poll(stride(from: 1.0, through: 21, by: 1))
        guard case .recording = rig.monitor.state else { Issue.record("not kept"); return }
        rig.tabs = ["Jira (DM) - V-Soft - Slack [Main] 🏠 - Microphone recording", "Inbox - Gmail"]
        rig.poll(stride(from: 22.0, through: 40, by: 1))
        rig.tabs = ["Matvey Litvin (DM) - V-Soft - Slack [Main] 🏠 - Microphone recording"]
        rig.poll(stride(from: 41.0, through: 60, by: 1))
        #expect(rig.monitor.current?.id == info.id && rig.sources.count == 1, "one call through the channel switches")
        journal.pump(info.id)
        await journal.settle()
        let written = try #require(RecordingJournal.read(journal.audioURL(for: info.id, track: .mic)))
        #expect(!written.isEmpty && written.allSatisfy { $0 == 0 }, "nothing the muted mic heard reached the disk")

        mic.push(Array(voice[Int(30 * rate)...]), at: nil)
        rig.app("com.google.Chrome", mic: false, sound: false)
        rig.tabs = []
        rig.poll(stride(from: 61.0, through: 130, by: 1))
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.calls.count == 1)
        let call = try #require(rig.store.call(id: info.id))
        #expect(call.service == .slack && call.pageTitle == general)
        #expect(call.muteKnown && call.muteIntervals.first?.start == 0)
        let url = try #require(rig.store.audioURL(of: call, track: .mic))
        let samples = try CallAudio.read(url, range: 0..<Int(59 * rate))
        #expect(samples.allSatisfy { abs($0) < 0.001 })
    }

    /// The case of 2026-10-13 through the monitor: a Telemost call in one Chrome tab, and a second one begun in
    /// another tab before the first ended, both tabs titled alike, the mic never off. Two calls: the first kept to
    /// where its tab was last seen; the second recorded from where its tab was first seen recording, its first
    /// seconds copied from the first's recording (the tap takes the whole browser, so nothing else has them).
    @Test func aCallInAnotherTabOfTheSameServiceIsACallOfItsOwnWithItsFirstSeconds() async throws {
        let rig = Rig(mode: .automatic)
        let telemost = "Идёт звонок · Яндекс Телемост"
        rig.tabs = [telemost + " - Camera and microphone recording"]
        rig.tabIDs = [1]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0])
        let voice = speechLike(seconds: 60)
        try #require(rig.sources.first?[.mic]).push(voice, at: 0)
        // Its window is read every 3 s (no Mute button known here), each read seen at the next look.
        rig.poll(stride(from: 1.0, through: 29, by: 1))
        guard case .recording(let first) = rig.monitor.state else { Issue.record("not kept"); return }
        // The second call's tab starts recording, in the background: first seen at 31.
        rig.tabs.append(telemost + " - Microphone recording")
        rig.tabIDs = [1, 2]
        rig.poll(stride(from: 30.0, through: 41, by: 1))
        #expect(rig.monitor.current?.id == first.id && rig.sources.count == 1, "two tabs recording: still the first call")
        // The first call is over, its tab still open: last seen recording at 40, seen gone at 43.
        rig.tabs[0] = telemost
        rig.poll(stride(from: 42.0, through: 43, by: 1))
        guard case .suspected(let second) = rig.monitor.state else { Issue.record("no second call"); return }
        #expect(second.id != first.id && rig.sources.count == 2)
        #expect(second.service == .telemost && second.pageTitle == telemost)

        // Its recording begins at 31 with what the first one's had from there.
        let journal = try #require(rig.store.journal)
        journal.pump(second.id)
        await journal.settle()
        let written = try #require(RecordingJournal.read(journal.audioURL(for: second.id, track: .mic)))
        let expected = Array(voice[Int(31 * rate)...])
        #expect(written.count == expected.count - CallJournal.micHoldBackSamples)
        #expect(zip(written, expected).allSatisfy { abs($0 - $1) < 3 / 32_767 }, "the first call's audio from 31 s on")

        rig.poll(stride(from: 44.0, through: 55, by: 1))
        guard case .recording = rig.monitor.state else { Issue.record("second not kept"); return }
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.calls.count == 2)
        let firstCall = try #require(rig.store.call(id: first.id))
        let secondCall = try #require(rig.store.call(id: second.id))
        #expect(abs(firstCall.duration - 41) < 0.1, "to 40 s, where its tab was last seen, and a second after")
        #expect(abs(secondCall.micSeconds - 29) < 0.1, "from 31 s to the end of what the mic had")
        #expect(firstCall.service == .telemost && secondCall.service == .telemost)
    }

    /// The case of 2026-10-16 through the monitor: a Telemost call asked about and kept. As the person leaves its tab,
    /// the tab strip shows it with new ids, then only its picture-in-picture window can be read, then its tab again
    /// with yet another id; then its tab closes and the person rejoins in a new one, the mic let go for a moment. One
    /// call, never ended along the way nor asked about again, kept to its end.
    @Test func aKeptCallMovingFromTabToTabIsOneCall() async throws {
        let rig = Rig()
        let telemost = "Идёт звонок · Яндекс Телемост", mark = " - Camera and microphone recording"
        rig.tabs = [telemost + mark]
        rig.tabIDs = [1]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll(stride(from: 0.0, through: 21, by: 1))
        guard case .asking(let asked) = rig.monitor.state else { Issue.record("not asked"); return }
        rig.monitor.keep()
        try #require(rig.sources.first?[.mic]).push(speechLike(seconds: 100), at: 0)
        // Its tab left: Chrome shows it with a new id, twice.
        rig.tabs = [telemost + mark, "Inbox - Gmail"]
        rig.tabIDs = [5, 6]
        rig.poll(stride(from: 22.0, through: 32, by: 1))
        rig.tabIDs = [7, 6]
        rig.poll(stride(from: 33.0, through: 42, by: 1))
        // Only its picture-in-picture window can be read; then its tab again, with another id.
        rig.tabs = []
        rig.tabIDs = []
        rig.pip = telemost
        rig.poll(stride(from: 43.0, through: 52, by: 1))
        rig.tabs = ["Inbox - Gmail", telemost + mark]
        rig.tabIDs = [6, 8]
        rig.poll(stride(from: 53.0, through: 62, by: 1))
        // Its tab closed; rejoined in a new one, the mic let go for a moment.
        rig.pip = nil
        rig.tabs = ["Inbox - Gmail"]
        rig.tabIDs = [6]
        rig.app("com.google.Chrome", mic: false, sound: true)
        rig.poll([63, 64])
        rig.tabs = ["Inbox - Gmail", telemost + mark]
        rig.tabIDs = [6, 9]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll(stride(from: 65.0, through: 100, by: 1))
        guard case .recording(let still) = rig.monitor.state, still.id == asked.id else {
            Issue.record("the call ended along the way")
            return
        }
        #expect(rig.asked.map(\.id) == [asked.id] && rig.sources.count == 1, "asked about once, recorded once")
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.calls.count == 1)
        let call = try #require(rig.store.call(id: asked.id))
        #expect(call.duration > 99 && call.service == .telemost && call.pageTitle == telemost)
    }

    /// The case of 2026-10-15: Start Call Recording on a Telemost call the app had noticed, then the detector took it
    /// for a call in another tab (since 2026-10-16, only a tab that recorded beside it is one). Asked for from the
    /// menu bar, it records on, one call, until Stop Call Recording.
    @Test func aCallStartedFromTheMenuBarEndsOnlyWithStop() async throws {
        let rig = Rig()
        let telemost = "Идёт звонок · Яндекс Телемост"
        rig.tabs = [telemost + " - Camera and microphone recording"]
        rig.tabIDs = [1]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll([0, 1, 2, 3])
        guard case .suspected(let noticed) = rig.monitor.state else { Issue.record("not noticed"); return }
        rig.monitor.startManual()
        guard case .recording(let kept) = rig.monitor.state, kept.id == noticed.id else { Issue.record("not kept"); return }
        try #require(rig.sources.first?[.mic]).push(speechLike(seconds: 80), at: 0)
        rig.poll(stride(from: 4.0, through: 29, by: 1))
        // Another tab records beside it, then the first one no longer says it does.
        rig.tabs = [telemost + " - Camera and microphone recording", telemost + " - Microphone recording"]
        rig.tabIDs = [1, 2]
        rig.poll(stride(from: 30.0, through: 35, by: 1))
        rig.tabs = [telemost, telemost + " - Microphone recording"]
        rig.poll(stride(from: 36.0, through: 50, by: 1))
        #expect(rig.monitor.current?.id == kept.id && rig.sources.count == 1, "still the one recording")
        // The detector hears nothing for its minute: still recording.
        rig.app("com.google.Chrome", mic: false, sound: false)
        rig.poll(stride(from: 51.0, through: 130, by: 1))
        guard case .recording(let still) = rig.monitor.state, still.id == kept.id else {
            Issue.record("ended without Stop")
            return
        }
        #expect(rig.asked.isEmpty)
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.calls.count == 1)
        let call = try #require(rig.store.call(id: kept.id))
        #expect(call.duration > 79, "all 80 s the mic had: to Stop, not cut where the detector thought it ended (51 s)")
        #expect(call.service == .telemost)
    }

    /// The case of 2026-10-16: Transcribe This Call from the menu bar while the app asks about a call, then the person
    /// rejoined in another tab. From the menu bar, it's theirs: it records on until Stop Call Recording.
    @Test func transcribeThisCallFromTheMenuBarEndsOnlyWithStop() async throws {
        let rig = Rig()
        let telemost = "Идёт звонок · Яндекс Телемост"
        rig.tabs = [telemost + " - Camera and microphone recording"]
        rig.tabIDs = [1]
        rig.app("com.google.Chrome", mic: true, sound: true)
        rig.poll(stride(from: 0.0, through: 22, by: 1))
        guard case .asking(let asked) = rig.monitor.state else { Issue.record("not asked"); return }
        rig.monitor.startManual()
        guard case .recording(let kept) = rig.monitor.state, kept.id == asked.id else { Issue.record("not kept"); return }
        rig.tabs = [telemost, telemost + " - Microphone recording"]
        rig.tabIDs = [1, 2]
        rig.poll(stride(from: 23.0, through: 50, by: 1))
        rig.app("com.google.Chrome", mic: false, sound: false)
        rig.poll(stride(from: 51.0, through: 130, by: 1))
        guard case .recording(let still) = rig.monitor.state, still.id == kept.id else {
            Issue.record("ended without Stop")
            return
        }
        #expect(rig.sources.count == 1)
    }

    /// Stop Call Recording says the call ended at once, before its recording is finished (echo removal on a long call
    /// takes up to a minute).
    @Test func stoppingSaysTheCallEndedAtOnce() async throws {
        let rig = Rig()
        let s = CallNoticesTests.Shown()
        rig.monitor.notices = s.notices
        rig.monitor.startManual()
        rig.poll([0, 1, 2])
        rig.monitor.stop(keep: true)
        #expect(s.shown.last?.hasPrefix("Call ended") == true, "before the recording is finished")
        await rig.monitor.waitForEndings()
    }

    /// The minute of silence that tells a hang-up from a pause isn't the call: the room after it isn't kept.
    @Test func aCallIsKeptToItsEndNotTheMinuteAfter() async throws {
        let rig = Rig(mode: .automatic)
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording(let info) = rig.monitor.state else { Issue.record("not kept"); return }
        let mic = try #require(rig.sources.first?[.mic])
        let voice = speechLike(seconds: 100)
        mic.push(Array(voice[0..<Int(40 * rate)]), at: 0)
        rig.poll([40])
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        // The room goes on being heard while the app waits out the minute.
        mic.push(Array(voice[Int(40 * rate)..<Int(100 * rate)]), at: nil)
        rig.poll(stride(from: 41.0, through: 101, by: 1))
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()

        let call = try #require(rig.store.call(id: info.id))
        #expect(call.duration > 39 && call.duration < 43, "kept \(call.duration) s")
        #expect(call.micSeconds < 43)
        let ended = try #require(call.endedAt)
        #expect(ended.timeIntervalSince(call.startedAt) < 43)
    }

    @Test func aCallEndingUnansweredWaitsForTheAnswer() async throws {
        let rig = Rig()
        rig.app("us.zoom.xos", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .asking(let info) = rig.monitor.state else { Issue.record("not asking"); return }
        rig.sources.first?[.mic]?.push(speechLike(seconds: 3), at: 0)
        rig.app("us.zoom.xos", mic: false, sound: false)
        rig.poll(stride(from: 22.0, through: 90, by: 1))
        await rig.monitor.waitForEndings()
        #expect(rig.store.call(id: info.id)?.status == .unconfirmed)
        #expect(rig.answered.isEmpty)
        rig.monitor.keep(callID: info.id)
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.call(id: info.id)?.status == .done)
        #expect(rig.answered == [info.id])
    }

    @Test func manualRecordingTakesEverythingAndConfirmsANoticedCall() async throws {
        let rig = Rig()
        rig.monitor.startManual()
        guard case .recording(let manual) = rig.monitor.state else { Issue.record("not recording"); return }
        #expect(manual.manual && manual.appName == CallMonitor.manualName)
        // A call noticed meanwhile is the manual recording's.
        rig.app("com.hnc.Discord", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording(let still) = rig.monitor.state, still.id == manual.id else {
            Issue.record("manual recording replaced")
            return
        }
        rig.sources.first?[.mic]?.push(speechLike(seconds: 2), at: 0)
        rig.monitor.stop(keep: true)
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.call(id: manual.id)?.manual == true)
        #expect(rig.store.call(id: manual.id)?.status == .done)
        // The Discord call goes on, and isn't picked up again.
        rig.poll([22, 23])
        #expect(rig.monitor.state == .idle)

        // During a noticed call, Start Call Recording keeps it.
        let other = Rig()
        other.app("com.tinyspeck.slackmacgap", mic: true, sound: true)
        other.poll([0])
        other.monitor.startManual()
        guard case .recording(let kept) = other.monitor.state else { Issue.record("not kept"); return }
        #expect(!kept.manual && kept.service == .slack)
        other.poll([21])
        guard case .recording = other.monitor.state else { Issue.record("asked anyway"); return }
        #expect(other.asked.isEmpty)
        other.monitor.stop(keep: false)
        await other.store.journal?.settle()
        #expect(other.journalFiles.isEmpty)
        #expect(other.store.calls.isEmpty)
    }
}

// MARK: - Answers, a line per phrase

@Suite struct CallAnswerFormatTests {
    @Test func linesAreReadWhateverTheModelAddsAround() throws {
        let answer = """
            Here is the transcript:

            [00:01-00:04] Аня: Привет, как дела? [смеётся]
            [0:05.5-0:07] Participant 2: «Нормально», сказал он: "да".

            - **[01:02:03 - 01:02:05] HR: Аня:** Ок
            [12] Participant 2: Plain seconds
            00:20-00:22 Participant 1: A bare time
            [00:30–00:33] [смеётся]
            [00:40] Participant [3]: (тихо) "Brackets" in the name
            ```
            That's everything I heard.
            """
        let parsed = CallTranscriptParser.parse(answer, side: .remote, duration: 4000, speakers: ["HR: Аня"])
        #expect(parsed.format == .lines)
        // The remark before and after; blank lines and the fence aren't counted.
        #expect(parsed.skipped == 2)
        let s = parsed.segments
        #expect(s.map(\.speaker) == ["Аня", "Participant 2", "HR: Аня", "Participant 2", "Participant 1",
                                     "Participant 1", "Participant [3]"])
        #expect(s.map(\.text) == ["Привет, как дела? [смеётся]", "«Нормально», сказал он: \"да\".", "Ок",
                                  "Plain seconds", "A bare time", "[смеётся]", "(тихо) \"Brackets\" in the name"])
        #expect(s[0].start == 1 && s[0].end == 4)
        #expect(s[1].start == 5.5 && s[1].end == 7)
        #expect(s[2].start == 3723 && s[2].end == 3725)
        // No end: up to the next phrase.
        #expect(s[3].start == 12 && s[3].end == 20)
        #expect(s[5].start == 30 && s[5].end == 33)
        #expect(s.allSatisfy { $0.side == .remote })
    }

    /// Gemini 3.8 Flash sometimes writes a whole call's transcript on one line: each "[start-end] Speaker:" in it is a
    /// phrase of its own, while brackets in what was said stay in the text.
    @Test func phrasesAllOnOneLineAreReadOneByOne() {
        let answer = "[00:00-00:03] Participant 1: Нормально, вроде. [00:04-00:07] Матвей: А у тебя какой "
            + "некастодиальный кошелёк? [00:08-00:10] Participant 1: Trust Wallet. [00:10-00:19] Матвей: А, вот я тоже "
            + "им пользуюсь [смеётся], удобный. **[00:20-00:24] Participant 1:** Ну да, там и стейкинг есть. - "
            + "[00:25-00:31] Матвей: Слушай, а созвон в [10:00-11:00] тебе норм? [29:50-29:58] Participant 1: Давай, "
            + "до связи!"
        let parsed = CallTranscriptParser.parse(answer, side: .remote, duration: 1800)
        #expect(parsed.format == .lines && parsed.skipped == 0)
        let s = parsed.segments
        #expect(s.map(\.speaker) == ["Participant 1", "Матвей", "Participant 1", "Матвей", "Participant 1", "Матвей",
                                     "Participant 1"])
        #expect(s.map(\.text) == ["Нормально, вроде.", "А у тебя какой некастодиальный кошелёк?", "Trust Wallet.",
                                  "А, вот я тоже им пользуюсь [смеётся], удобный.", "Ну да, там и стейкинг есть.",
                                  "Слушай, а созвон в [10:00-11:00] тебе норм?", "Давай, до связи!"])
        #expect(s.map(\.start) == [0, 4, 8, 10, 20, 25, 1790])
        #expect(s.map(\.end) == [3, 7, 10, 19, 24, 31, 1798])

        // A remark before the first phrase on the same line is skipped, the phrases after it read.
        let remark = CallTranscriptParser.parse("Here is the transcript: [00:01-00:02] Аня: Да. [00:03-00:04] Sam: Ок.",
                                                side: .remote, duration: 60, speakers: ["Sam"])
        #expect(remark.segments.map(\.text) == ["Да.", "Ок."] && remark.skipped == 1)
        // One phrase a line, as asked: as before, whatever comes before its times.
        #expect(CallTranscriptParser.phrases(in: "- **[01:02:03 - 01:02:05] HR: Аня:** Ок", known: ["HR: Аня"])
                == ["- **[01:02:03 - 01:02:05] HR: Аня:** Ок"])
        #expect(CallTranscriptParser.phrases(in: "1. [00:02-00:03] Sam: Первое", known: [])
                == ["1. [00:02-00:03] Sam: Первое"])
    }

    @Test func aLineWithoutANameIsTheSpeakerBeforeAndListNumbersArentTimes() {
        let answer = """
            1. [00:02-00:03] Sam: Первое
            [00:04-00:05] и продолжение
            2. Not a phrase
            2024 was a year: not a phrase either
            """
        let parsed = CallTranscriptParser.parse(answer, side: .local, duration: 60, defaultSpeaker: "Sam")
        #expect(parsed.segments.map(\.speaker) == ["Sam", "Sam"])
        #expect(parsed.segments.map(\.text) == ["Первое", "и продолжение"])
        #expect(parsed.skipped == 2)
        // The first line names nobody: the side's own voice.
        let alone = CallTranscriptParser.parse("[00:01] [кашляет]", side: .local, duration: 60, defaultSpeaker: "Sam")
        #expect(alone.segments.map(\.speaker) == ["Sam"])
    }

    @Test func noSpeechIsNotAFailureButWordsWithNoPhraseAre() throws {
        for answer in ["", "NO SPEECH", "\n  \n", "[]", "```\n```", "(No speech.)"] {
            let parsed = CallTranscriptParser.parse(answer, side: .remote, duration: 10)
            #expect(parsed.format == .empty, "\(answer)")
            #expect(try CallTranscriptParser.segments(from: answer, side: .remote, duration: 10).isEmpty)
        }
        let words = CallTranscriptParser.parse("I can't make out any speech.\nSorry.", side: .remote, duration: 10)
        #expect(words.format == .unreadable && words.skipped == 2)
        #expect(throws: CallTranscriber.Failure.unreadableAnswer(chunk: 1, chunks: 1, lines: 2)) {
            try CallTranscriptParser.segments(from: "I can't make out any speech.\nSorry.", side: .remote,
                                              duration: 10)
        }
    }

    @Test func aBrokenJSONArrayGivesUpOnlyItsBrokenObjects() {
        // A quote left unescaped, then an answer that stops mid-object.
        let answer = """
            [{"start": "00:01", "end": "00:02", "speaker": "Аня", "text": "Он сказал "да" и ушёл"},
             {"start": "00:03", "end": "00:04", "speaker": "Sam", "text": "Ок, {понял}"},
             {"start": 5, "end": 6.5, "speaker": "Аня", "text": "Пока"},
             {"start": "00:07", "speak
            """
        let parsed = CallTranscriptParser.parse(answer, side: .remote, duration: 60)
        #expect(parsed.format == .salvaged)
        #expect(parsed.segments.map(\.text) == ["Он сказал \"да\" и ушёл", "Пока"])
        #expect(parsed.segments.map(\.start) == [1, 5])
        #expect(parsed.skipped == 1, "the object with braces in its text")
        // A whole array is still read as JSON.
        let whole = CallTranscriptParser.parse(#"[{"start":"00:01","end":"00:02","speaker":"Аня","text":"Да"}]"#,
                                               side: .remote, duration: 60)
        #expect(whole.format == .json && whole.segments.map(\.text) == ["Да"])
    }

    @Test func thePromptAsksForLines() {
        let prompt = CallPrompts.call(me: "Me", service: "Telegram", roster: [], mutes: [])
        #expect(prompt.contains("[start-end] Speaker: what they said"))
        #expect(prompt.contains(CallPrompts.noSpeech))
        #expect(!prompt.contains("JSON"))
    }

    /// The person may say nothing at all (muted, or only listening, on speakers): the prompt never assumes a voice is
    /// theirs, and a chunk they were muted all through says no voice is.
    @Test func thePromptNeverAssumesThePersonSpoke() {
        let withSample = CallPrompts.call(me: "Матвей", service: "Slack", roster: [], mutes: [], seconds: 60,
                                          voiceSample: true)
        #expect(withSample.contains("Матвей may not speak at all in this call: they may be muted or only listening. "
                                    + "Name a voice Матвей only when it matches the sample or the conversation makes it "
                                    + "clear; when unsure, it's one of the other participants."))
        #expect(!withSample.contains("muted for the whole call") && !withSample.contains("was muted in the call"))
        let noSample = CallPrompts.call(me: "Me", service: nil, roster: [], mutes: [])
        #expect(noSample.contains("The person who recorded it may not speak at all in this call: they may be muted or "
                                  + "only listening. Name a voice \"Me\" only when the conversation makes it clear; "
                                  + "when unsure, it's one of the other participants."))

        // Muted from a moment in to a moment before the end: the whole call, and no list of times.
        let whole = CallPrompts.call(me: "Матвей", service: "Slack", roster: [],
                                     mutes: [CallInterval(start: 1.5, end: 58.5)], seconds: 60)
        #expect(whole.contains("Матвей was muted for the whole call: no voice in it is Матвей."))
        #expect(!whole.contains("was muted in the call during"))
        // Two mutes that between them cover it count too.
        let twice = CallPrompts.call(me: "Me", service: nil, roster: [],
                                     mutes: [CallInterval(start: 0, end: 30), CallInterval(start: 30.5, end: 60)],
                                     seconds: 60)
        #expect(twice.contains("The person who recorded it was muted for the whole call: no voice in it is \"Me\"."))
        // Half of it: the times, as before.
        let half = CallPrompts.call(me: "Матвей", service: nil, roster: [], mutes: [CallInterval(start: 0, end: 30)],
                                    seconds: 60)
        #expect(half.contains("Матвей was muted in the call during 00:00 to 00:30.") && !half.contains("whole call"))
        // Without the chunk's length, never the whole call.
        let unknown = CallPrompts.call(me: "Матвей", service: nil, roster: [], mutes: [CallInterval(start: 0, end: 60)])
        #expect(!unknown.contains("whole call") && unknown.contains("was muted in the call during"))
    }

}

// MARK: - Answers kept, cut off, logged

@MainActor
@Suite(.serialized) struct CallAnswerKeepingTests {
    private static func store() -> (CallStore, CallRecord) {
        let store = CallStore(paths: .temporary(), settings: .inMemory())
        store.load()
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Telegram", service: .telegram, status: .done)
        call.micFile = "mic.m4a"
        call.micSeconds = 10
        call.remoteFile = "remote.m4a"
        call.remoteSeconds = 10
        store.upsert(call)
        return (store, call)
    }

    private static func log() -> (DiagnosticLog, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("calls-log-\(UUID().uuidString)", isDirectory: true)
        let log = DiagnosticLog()
        log.start(directory: folder)
        return (log, folder)
    }

    @Test func answersAreKeptWithTheCallAndGoWithIt() async throws {
        let (store, call) = Self.store()
        let speech = speechLike(seconds: 10)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in
            CloudResult(text: "Sure!\n[00:01-00:02] Аня: Привет\n[00:03-00:04] Sam: Hi")
        }
        transcriber.read = { _, range in Array(speech[range]) }
        transcriber.transcribe(call.id)
        await transcriber.waitUntilIdle()
        let answers = store.answersFolder(for: call.id)
        #expect(files(in: answers) == ["1-mix.txt"], "one answer for both sides")
        #expect(try String(contentsOf: answers.appendingPathComponent("1-mix.txt"), encoding: .utf8)
                == "Sure!\n[00:01-00:02] Аня: Привет\n[00:03-00:04] Sam: Hi")
        #expect(store.call(id: call.id)?.transcript?.segments.map(\.text) == ["Привет", "Hi"])
        store.delete(call.id)
        await store.flush()
        #expect(!FileManager.default.fileExists(atPath: store.folder(for: call.id).path))
    }

    @Test func anUnreadableAnswerSaysHowMuchAndWhereItIs() async throws {
        let (store, call) = Self.store()
        let speech = speechLike(seconds: 10)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in
            CloudResult(text: "I'm sorry,\nI can't transcribe this.\nIt is too quiet.")
        }
        transcriber.read = { _, range in Array(speech[range]) }
        transcriber.transcribe(call.id)
        await transcriber.waitUntilIdle()
        let failed = try #require(store.call(id: call.id))
        #expect(failed.status == .failed)
        let error = try #require(failed.error)
        #expect(error.hasPrefix("Gemini’s answer wasn’t a transcript") && error.contains("any of its 3 lines")
                && error.contains("Show in Finder"))
        #expect(files(in: store.answersFolder(for: call.id)) == ["1-mix.txt"])
    }

    /// A cut-off answer is read as far as it goes and asked for the rest; when that request fails, the call says where
    /// the transcript may stop.
    @Test func aCutOffAnswerIsReadAsFarAsItGoes() async throws {
        let (store, call) = Self.store()
        let speech = speechLike(seconds: 30)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in
            let request = requests.withLock { $0 += 1; return $0 }
            guard request == 1 else { throw AppError.openRouterMissingKey }
            throw AppError.openRouterTruncated("[00:01-00:03] Аня: Первая фраза\n[00:12-00:14] Sam: Вторая\n[00:15-00")
        }
        transcriber.userName = { "Sam" }
        transcriber.read = { _, range in Array(speech[range]) }
        store.update(call.id) {
            $0.micSeconds = 30
            $0.remoteSeconds = 30
        }
        transcriber.transcribe(call.id)
        await transcriber.waitUntilIdle()
        let done = try #require(store.call(id: call.id))
        #expect(done.status == .done)
        #expect(requests.withLock { $0 } == 2, "the answer, and one for its rest")
        #expect(done.transcript?.segments.map(\.text) == ["Первая фраза", "Вторая"])
        #expect(done.transcript?.segments.map(\.side) == [.remote, .local])
        #expect(done.cutOffAt == 14 && done.missedSpeech.isEmpty)
        #expect(CallFormat.notes(done).contains { $0.contains("may be cut off at 00:14") })
        #expect(!CallFormat.notes(done).contains { $0.contains("may miss speech") }, "one note for one gap")
        // The partial answer is kept as it came.
        #expect(try String(contentsOf: store.answersFolder(for: call.id).appendingPathComponent("1-mix.txt"),
                           encoding: .utf8).hasSuffix("[00:15-00"))
    }

    @Test func eachRequestIsLoggedWithoutWhatWasSaid() async throws {
        let (log, folder) = Self.log()
        defer {
            log.stop()
            log.flush()
            try? FileManager.default.removeItem(at: folder)
        }
        let (store, call) = Self.store()
        let quiet = [Float](repeating: 0, count: Int(10 * rate))
        let speech = speechLike(seconds: 10)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in
            var result = CloudResult(text: "Note: one phrase\n[00:01-00:02] Sam: секретные слова")
            result.costUSD = 0.004
            result.finishReason = "stop"
            return result
        }
        transcriber.log = log
        transcriber.read = { url, range in url.lastPathComponent == "remote.m4a" ? Array(quiet[range]) : Array(speech[range]) }
        transcriber.transcribe(call.id)
        await transcriber.waitUntilIdle()
        log.flush()
        let text = log.retainedText()
        let id = CallTranscriber.shortID(call.id)
        #expect(text.contains("[calls] transcription.started call=\(id) chunks=1 remote=10 mic=10 mutes=0"))
        // Their side was silent: the mix is the mic alone, still one request.
        #expect(!text.contains("transcription.skipped"))
        #expect(text.contains("[calls] transcription.request call=\(id) chunk=1 chunks=1 audio=10 chars=51 "
                              + "format=lines phrases=1 skipped=1 finish=stop cost=0"))
        #expect(text.contains("[calls] transcription.finished call=\(id) phrases=1 requests=1 skippedSilent=0"))
        // The person alone on the mic: a sample of their voice went with the request, its length noted.
        #expect(text.range(of: #"transcription\.started .* mutes=0 sample=\d+(\.\d+)? sampleStretches=1"#,
                           options: .regularExpression) != nil)
        #expect(text.range(of: #"transcription\.request .* sample=\d+(\.\d+)?"#, options: .regularExpression) != nil)
        #expect(!text.contains("секрет"), "never what was said")
    }
}

// MARK: - A call split by a relaunch

@MainActor
@Suite(.serialized) struct CallContinuationTests {
    private static let now = Date(timeIntervalSince1970: 1_790_000_000)

    /// A kept Telegram call an earlier run left in the journal: `seconds` of speech on both tracks, started so it
    /// stopped `gap` seconds before `now`, muted from 1 to 1.5 s.
    private static func leaveInterruptedCall(in paths: AppPaths, seconds: Double, gap: Double) async -> UUID {
        var info = CallJournal.Info(startedAt: now.addingTimeInterval(-seconds - gap), appName: "Telegram",
                                    bundleID: "ru.keepcoder.Telegram", service: .telegram, consent: .kept)
        info.mutes = [CallInterval(start: 1, end: 1.5)]
        info.muteKnown = true
        let journal = CallJournal(directory: paths.callJournals)
        let mic = FakeSource(), remote = FakeSource()
        journal.begin(info, origin: 0, sources: [.mic: mic, .remote: remote])
        mic.push(speechLike(seconds: seconds, pitch: 220), at: 0)
        remote.push(speechLike(seconds: seconds), at: 0)
        _ = await journal.end(info.id)
        return info.id
    }

    private static func rms(_ samples: [Float]) -> Float {
        samples.isEmpty ? 0 : (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }

    @Test func aCallSplitByARelaunchIsOneCallWithItsTracksInLine() async throws {
        let paths = AppPaths.temporary()
        let earlier = await Self.leaveInterruptedCall(in: paths, seconds: 2, gap: 5)
        let (log, logs) = (DiagnosticLog(), FileManager.default.temporaryDirectory.appendingPathComponent("calls-log-\(UUID().uuidString)", isDirectory: true))
        log.start(directory: logs)
        defer {
            log.stop()
            log.flush()
            try? FileManager.default.removeItem(at: logs)
        }
        let rig = CallMonitorTests.Rig(mode: .ask, paths: paths)
        rig.monitor.log = log
        rig.store.log = log
        await rig.store.waitForRecovery()
        #expect(rig.store.call(id: earlier)?.status == .interrupted)

        // The same call, noticed again right after the relaunch: kept without asking, it was kept before.
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording(let info) = rig.monitor.state else { Issue.record("not kept"); return }
        #expect(rig.asked.isEmpty)
        rig.sources.first?[.mic]?.push(speechLike(seconds: 3, pitch: 220), at: 0)
        rig.sources.first?[.remote]?.push(speechLike(seconds: 3), at: 0)
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll(stride(from: 22.0, through: 101, by: 1))
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()

        #expect(rig.store.calls.map(\.id) == [earlier], "one call, the earlier one")
        let call = try #require(rig.store.call(id: earlier))
        #expect(call.status == .done && call.error == nil)
        #expect(call.transcript?.segments.map(\.text) == ["Hello there"])
        // 2 s, the 5 s gap as silence, then 3 s: both tracks the same length, the continuation at 7 s on both.
        #expect(abs(call.micSeconds - 10) < 0.05 && abs(call.remoteSeconds - 10) < 0.05)
        for track in CallJournal.Track.allCases {
            let url = try #require(rig.store.audioURL(of: call, track: track))
            let before = try CallAudio.read(url, range: Int(0.2 * rate)..<Int(1.8 * rate))
            let gap = try CallAudio.read(url, range: Int(2.5 * rate)..<Int(6.5 * rate))
            let after = try CallAudio.read(url, range: Int(7.5 * rate)..<Int(9.5 * rate))
            #expect(Self.rms(before) > 0.01 && Self.rms(after) > 0.01, "\(track)")
            #expect(Self.rms(gap) < 0.001, "\(track)")
        }
        #expect(call.muteIntervals.first == CallInterval(start: 1, end: 1.5))
        // The joined mic was cleaned in one pass, the one as recorded kept beside it. The other side's voice never
        // reached this mic, so there was no echo to take out.
        #expect(!call.echoCancelled)
        #expect(FileManager.default.fileExists(atPath: rig.store.folder(for: earlier)
            .appendingPathComponent(CallStore.rawMicFile).path))
        #expect(!files(in: rig.store.folder(for: earlier)).contains { $0.contains("joining") })
        #expect(!FileManager.default.fileExists(atPath: rig.store.folder(for: info.id).path))
        await rig.store.journal?.settle()
        #expect(files(in: paths.callJournals).isEmpty)
        log.flush()
        let text = log.retainedText()
        #expect(text.contains("call.continues call=\(CallTranscriber.shortID(info.id)) app=ru.keepcoder.Telegram"))
        #expect(text.contains("call.joined call=\(CallTranscriber.shortID(earlier))"))
    }

    @Test func onlyACallSoonAfterInTheSameAppContinuesIt() async throws {
        let paths = AppPaths.temporary()
        let earlier = await Self.leaveInterruptedCall(in: paths, seconds: 2, gap: 5)
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        let telegram = "ru.keepcoder.Telegram"
        #expect(store.continuedCall(continuedBy: telegram, service: .telegram, pageTitle: nil, manual: false,
                                      startedAt: Self.now)?.id == earlier)
        #expect(store.continuedCall(continuedBy: telegram, service: .telegram, pageTitle: nil, manual: false,
                                      startedAt: Self.now.addingTimeInterval(CallStore.continuationWindow)) == nil)
        #expect(store.continuedCall(continuedBy: "us.zoom.xos", service: .zoom, pageTitle: nil, manual: false,
                                      startedAt: Self.now) == nil)
        #expect(store.continuedCall(continuedBy: telegram, service: .telegram, pageTitle: nil, manual: true,
                                      startedAt: Self.now) == nil)
        // Once transcribed (Transcribe on the interrupted call), it's a call of its own.
        store.update(earlier) { $0.status = .done }
        #expect(store.continuedCall(continuedBy: telegram, service: .telegram, pageTitle: nil, manual: false,
                                      startedAt: Self.now) == nil)
    }

    @Test func aCallInterruptedTwiceComesBackAsOne() async throws {
        let paths = AppPaths.temporary()
        let first = await Self.leaveInterruptedCall(in: paths, seconds: 2, gap: 8)
        // The continuation was cut off too, before it was joined: both come back at the next launch.
        var info = CallJournal.Info(startedAt: Self.now.addingTimeInterval(-4), appName: "Telegram",
                                    bundleID: "ru.keepcoder.Telegram", service: .telegram, consent: .kept)
        info.mutes = [CallInterval(start: 0.5, end: 1)]
        info.muteKnown = true
        let journal = CallJournal(directory: paths.callJournals)
        let mic = FakeSource()
        journal.begin(info, origin: 0, sources: [.mic: mic])
        mic.push(speechLike(seconds: 3), at: 0)
        _ = await journal.end(info.id)

        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        #expect(store.calls.map(\.id) == [first])
        let call = try #require(store.call(id: first))
        #expect(call.status == .interrupted && call.error == CallStore.interruptedMessage)
        // Started 10 s before now; the second part 6 s in, 3 s long. It had no remote track: the earlier one stays.
        #expect(abs(call.micSeconds - 9) < 0.05)
        #expect(abs(call.remoteSeconds - 2) < 0.05)
        #expect(call.muteIntervals == [CallInterval(start: 1, end: 1.5), CallInterval(start: 6.5, end: 7)])
    }
}

// MARK: - Call notices

@MainActor
@Suite(.serialized) struct CallNoticesTests {
    /// A notice center that keeps every notice it showed, in order.
    @MainActor final class Shown {
        let toasts = ToastCenter(clock: { Date() }, schedulesExpiry: false)
        let settings = AppSettings.inMemory()
        var dictating = false
        private var seen: [UUID] = []
        private(set) var shown: [String] = []
        let notices: CallNotices

        init() {
            notices = CallNotices(toasts: toasts, settings: settings)
            notices.isDictating = { [unowned self] in dictating }
            toasts.onNoticesChange = { [unowned self] in
                for notice in toasts.notices where !seen.contains(notice.id) {
                    seen.append(notice.id)
                    shown.append(notice.title)
                }
            }
        }
    }

    private typealias Seen = CallNotices.MuteObservation

    @Test func eachEventSaysWhatHappened() {
        func text(_ event: CallNotices.Event) -> String {
            let notice = Notice.callStatus(event)
            return notice.title + (notice.detail.map { " / " + $0 } ?? "")
        }
        #expect(text(.detected(title: "Google Meet")) == "Call detected · Google Meet")
        #expect(text(.mute(true, title: "Google Meet", source: .button)) == "You’re muted · Google Meet / From the Mute button")
        #expect(text(.mute(false, title: "Zoom", source: .zoomMenu)) == "You’re unmuted · Zoom / From Zoom’s Meeting menu")
        #expect(text(.mute(true, title: "Telegram", source: .micRelease("Telegram")))
                == "You’re muted · Telegram / Telegram let go of the mic")
        #expect(text(.muteNotFollowed(title: "FaceTime")) == "Mute isn’t followed in FaceTime")
        #expect(text(.muteHidden(tab: CallNotices.tabName(.meet))) == "Can’t see mute while the Meet tab is in the background")
        #expect(text(.muteBack) == "Mute is followed again")
        #expect(text(.ended(seconds: 24 * 60 + 37, transcribing: true)) == "Call ended · 24:37 · transcribing")
        #expect(text(.ended(seconds: 65, transcribing: false)) == "Call ended · 01:05")
        // Brief, silent, one row.
        let notice = Notice.callStatus(.mute(true, title: "Meet", source: .button))
        #expect(notice.sound == nil && notice.lifetime == .seconds(3.6) && notice.actions.isEmpty)
        #expect(ToastCard.isCompact(notice))
    }

    @Test func aMuteShowsOnceItHoldsAndAFlickerShowsNothing() {
        let s = Shown()
        s.notices.confirmed(UUID(), at: 0)
        let live = Seen(muted: false, source: .button)
        let muted = Seen(muted: true, source: .button)
        s.notices.observe(live, title: "Meet", at: 0)
        s.notices.observe(live, title: "Meet", at: 0.5)
        // The state the call starts in shows nothing: the person sees it in the call.
        s.notices.observe(live, title: "Meet", at: 1)
        #expect(s.shown.isEmpty)
        // A click that flickers back.
        s.notices.observe(muted, title: "Meet", at: 2)
        s.notices.observe(live, title: "Meet", at: 2.5)
        s.notices.observe(live, title: "Meet", at: 4)
        #expect(s.shown.isEmpty)
        for time in [5.0, 5.5, 6] { s.notices.observe(muted, title: "Meet", at: time) }
        #expect(s.shown == ["You’re muted · Meet"])
        // Staying muted says nothing more; unmuting does.
        for time in [7.0, 8, 9] { s.notices.observe(muted, title: "Meet", at: time) }
        #expect(s.shown.count == 1)
        for time in [10.0, 10.5, 11] { s.notices.observe(live, title: "Meet", at: time) }
        #expect(s.shown == ["You’re muted · Meet", "You’re unmuted · Meet"])

        // Muted from the start: nothing either.
        let joinedMuted = Shown()
        joinedMuted.notices.confirmed(UUID(), at: 0)
        for time in [0.0, 0.5, 1, 2] { joinedMuted.notices.observe(muted, title: "Meet", at: time) }
        #expect(joinedMuted.shown.isEmpty)
    }

    @Test func muteNotFollowedAndABackgroundTabShowOncePerCallAndPerStretch() {
        let s = Shown()
        s.notices.confirmed(UUID(), at: 0)
        for time in stride(from: 0.0, through: 15, by: 0.5) { s.notices.observe(Seen(), title: "Discord", at: time) }
        #expect(s.shown == ["Mute isn’t followed in Discord"])

        let meet = Shown()
        meet.notices.confirmed(UUID(), at: 0)
        let hidden = Seen(hiddenTab: "Meet")
        let live = Seen(muted: false, source: .button)
        for time in [0.0, 0.5, 1] { meet.notices.observe(live, title: "Meet", at: time) }
        for time in stride(from: 2.0, through: 6, by: 0.5) { meet.notices.observe(hidden, title: "Meet", at: time) }
        meet.notices.observe(live, title: "Meet", at: 7)
        // A quick switch away and back says nothing.
        meet.notices.observe(hidden, title: "Meet", at: 8)
        meet.notices.observe(live, title: "Meet", at: 8.5)
        for time in stride(from: 10.0, through: 12, by: 0.5) { meet.notices.observe(hidden, title: "Meet", at: time) }
        #expect(meet.shown == ["Can’t see mute while the Meet tab is in the background",
                               "Mute is followed again", "Can’t see mute while the Meet tab is in the background"])

        // An app nobody knows the controls of: at once, and once.
        let app = Shown()
        app.notices.confirmed(UUID(), at: 0)
        for time in [0.0, 0.5, 1] { app.notices.observe(Seen(unfollowable: true), title: "FaceTime", at: time) }
        #expect(app.shown == ["Mute isn’t followed in FaceTime"])
        // A new call starts over.
        app.notices.ended(seconds: 3, transcribing: false, at: 2)
        app.notices.confirmed(UUID(), at: 3)
        app.notices.observe(Seen(unfollowable: true), title: "FaceTime", at: 3)
        #expect(app.shown == ["Mute isn’t followed in FaceTime", "Call ended · 00:03", "Mute isn’t followed in FaceTime"])
    }

    @Test func nothingCoversADictationAndOnlyTheLatestFreshShowsAfter() {
        let s = Shown()
        s.dictating = true
        s.notices.detected(title: "Zoom", at: 0)
        s.notices.confirmed(UUID(), at: 0)
        for time in [0.0, 0.5, 1, 1.5] { s.notices.observe(Seen(muted: false, source: .zoomMenu), title: "Zoom", at: time) }
        for time in [2.0, 2.5, 3, 3.5] { s.notices.observe(Seen(muted: true, source: .zoomMenu), title: "Zoom", at: time) }
        s.notices.tick(at: 3.5)
        #expect(s.shown.isEmpty)
        s.dictating = false
        s.notices.tick(at: 4)
        // The call's state, and the mute as it is now: not the unmute before it.
        #expect(s.shown == ["Call detected · Zoom", "You’re muted · Zoom"])

        // Held back longer than `staleAfter`: dropped.
        let late = Shown()
        late.dictating = true
        late.notices.detected(title: "Zoom", at: 0)
        late.dictating = false
        late.notices.tick(at: CallNotices.staleAfter + 1)
        #expect(late.shown.isEmpty)
    }

    @Test func theSettingOffShowsNothingAndOtherToastsArentPushedOut() {
        let s = Shown()
        s.settings.showsCallNotices = false
        s.notices.detected(title: "Zoom", at: 0)
        s.notices.ended(seconds: 10, transcribing: true, at: 1)
        #expect(s.shown.isEmpty)

        let busy = Shown()
        busy.toasts.post(Notice(dedupeKey: "a", style: .info, symbol: "x", title: "A"))
        busy.toasts.post(Notice(dedupeKey: "b", style: .info, symbol: "x", title: "B"))
        busy.notices.detected(title: "Zoom", at: 0)
        #expect(busy.toasts.notices.map(\.title) == ["A", "B"])
    }

    @Test func aTelegramCallIsNoticedMutedAndEnded() async throws {
        let rig = CallMonitorTests.Rig(mode: .automatic)
        let s = Shown()
        rig.monitor.notices = s.notices
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll([0, 21])
        guard case .recording = rig.monitor.state else { Issue.record("not kept"); return }
        rig.sources.first?[.mic]?.push(speechLike(seconds: 12), at: 0)
        rig.poll([21.5, 22.5])
        // Telegram mutes by giving the mic back.
        rig.app("ru.keepcoder.Telegram", mic: false, sound: true)
        rig.poll(stride(from: 25.0, through: 29, by: 0.5))
        rig.app("ru.keepcoder.Telegram", mic: true, sound: true)
        rig.poll(stride(from: 30.0, through: 34, by: 0.5))
        rig.app("ru.keepcoder.Telegram", mic: false, sound: false)
        rig.poll(stride(from: 40.0, through: 101, by: 1))
        await rig.monitor.waitForEndings()
        await rig.transcriber.waitUntilIdle()
        // Said the moment the call ends, its length by the clock (to its last sound and a second): not after the
        // recording is finished, so not the 12 s the fake mic held.
        #expect(s.shown == ["Call detected · Telegram", "You’re muted · Telegram", "You’re unmuted · Telegram",
                            "Call ended · 00:41 · transcribing"])
    }

    @Test func askingShowsTheQuestionNotCallDetected() {
        let rig = CallMonitorTests.Rig(mode: .ask)
        let s = Shown()
        rig.monitor.notices = s.notices
        rig.app("us.zoom.xos", mic: true, sound: true)
        rig.poll([0, 21])
        #expect(rig.asked.count == 1)
        #expect(!s.shown.contains { $0.hasPrefix("Call detected") })
    }
}
