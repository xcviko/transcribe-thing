import Foundation
import Testing
@testable import TranscribeThing

/// After a call: the wait in which it can go on (a rejoin is the same call), Transcribe calls set to When I Click,
/// merging two calls by hand, the Calls tab's own Auto-delete, and what each request cost.
@MainActor
@Suite(.serialized) struct CallRejoinTests {
    typealias Rig = CallMonitorTests.Rig

    /// `seconds` of speech on both tracks of the live recording.
    private static func speak(_ rig: Rig, recording index: Int, seconds: Double) {
        rig.sources[index][.mic]?.push(CallRejoinTests.voice(seconds: seconds, pitch: 220), at: nil)
        rig.sources[index][.remote]?.push(CallRejoinTests.voice(seconds: seconds, pitch: 140), at: nil)
    }

    /// Something heard as speech: a voice with harmonics in syllables, over faint noise.
    static func voice(seconds: Double, pitch: Double) -> [Float] {
        var seed: UInt32 = 12_345
        return (0..<Int(seconds * Recording.sampleRate)).map { i in
            let t = Double(i) / Recording.sampleRate
            let inPause = t.truncatingRemainder(dividingBy: 1) >= 0.75
            let syllable = inPause ? 0 : pow(sin(.pi * (t * 4).truncatingRemainder(dividingBy: 1)), 2)
            var voice = 0.0
            for harmonic in 1...12 { voice += sin(2 * .pi * pitch * Double(harmonic) * t) / Double(harmonic) }
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let noise = Double(seed >> 8) / Double(1 << 24) - 0.5
            return Float(0.08 * syllable * voice + 0.002 * noise)
        }
    }

    /// Left and joined again a minute later: the second part goes on the first, nothing is transcribed until the
    /// call has been over for the whole wait, and then it's transcribed once, whole.
    @Test func aRejoinIsTheSameCallAndItWaitsToBeTranscribed() async throws {
        let rig = Rig(mode: .automatic)
        rig.monitor.rejoinWindow = 120
        rig.app("com.hnc.Discord", mic: true, sound: true)
        rig.pollTracking([0, 21])
        guard case .recording(let first) = rig.monitor.state else { Issue.record("not kept"); return }
        Self.speak(rig, recording: 0, seconds: 3)
        rig.app("com.hnc.Discord", mic: false, sound: false)
        rig.pollTracking(stride(from: 22.0, through: 90, by: 1))
        await rig.monitor.waitForEndings()
        let waiting = try #require(rig.store.call(id: first.id))
        #expect(waiting.status == .waiting)
        let until = try #require(waiting.transcribeAt)
        #expect(until > rig.now, "not transcribed yet")

        // Back in the call a little later: kept as the same call, and the first part's wait doesn't run out under it.
        rig.app("com.hnc.Discord", pid: 101, object: 11, mic: true, sound: true)
        rig.pollTracking([100, 121])
        guard case .recording = rig.monitor.state else { Issue.record("the rejoin isn't kept"); return }
        Self.speak(rig, recording: 1, seconds: 3)
        rig.pollTracking(stride(from: 122.0, through: 240, by: 2))
        #expect(rig.store.call(id: first.id)?.status == .waiting, "waits for the call going on")
        rig.app("com.hnc.Discord", pid: 101, object: 11, mic: false, sound: false)
        rig.pollTracking(stride(from: 241.0, through: 320, by: 1))
        await rig.monitor.waitForEndings()
        #expect(rig.store.calls.map(\.id) == [first.id], "one call")
        let joined = try #require(rig.store.call(id: first.id))
        #expect(joined.status == .waiting && joined.transcribeAt.map { $0 > rig.now } == true)
        #expect(joined.duration > 100, "both parts, the break between them as silence")

        // The wait over: transcribed, once.
        rig.pollTracking([500])
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.call(id: first.id)?.status == .done)
    }

    /// When I Click: a kept call waits for Transcribe however long, and nothing is sent until then.
    @Test func whenIClickACallWaitsForTranscribe() async throws {
        let rig = Rig(mode: .ask)
        rig.monitor.rejoinWindow = 120
        rig.settings.callTranscription = .onClick
        rig.app("com.hnc.Discord", mic: true, sound: true)
        rig.pollTracking([0, 21])
        guard case .asking(let info) = rig.monitor.state else { Issue.record("not asked"); return }
        rig.monitor.keep()
        Self.speak(rig, recording: 0, seconds: 3)
        rig.app("com.hnc.Discord", mic: false, sound: false)
        rig.pollTracking(stride(from: 22.0, through: 90, by: 1))
        await rig.monitor.waitForEndings()
        rig.pollTracking([10_000])
        await rig.transcriber.waitUntilIdle()
        let waiting = try #require(rig.store.call(id: info.id))
        #expect(waiting.status == .waiting && waiting.transcribeAt == nil && waiting.transcript == nil)
        #expect(!CallsList.needsAttention(waiting), "no badge for a call kept to transcribe later")
        rig.monitor.transcribeNow(callID: info.id)
        await rig.transcriber.waitUntilIdle()
        #expect(rig.store.call(id: info.id)?.status == .done)
    }

    /// The question says what Yes does.
    @Test func theQuestionAsksToKeepWhenTranscribingWaitsForAClick() {
        let id = UUID()
        let keep = Notice.transcribeCall(id, service: "Discord", keeps: true)
        #expect(keep.title == "Keep your call in Discord?")
        #expect(keep.actions.map(\.title) == ["Keep", "Don’t Keep"])
        #expect(Notice.transcribeCall(id, service: "Discord").title == "Transcribe your call in Discord?")
        #expect(CallsCopy.transcribeTitle(estimate: 0.123) == "Transcribe · about $0.12")
        #expect(CallsCopy.transcribeTitle(estimate: nil) == "Transcribe")
        let now = Date()
        #expect(CallsCopy.waitLine(until: now.addingTimeInterval(100), now: now)
                == "Transcribing in 1:40, unless the call goes on")
    }

    /// History's period no longer takes calls: they have their own, Never until picked.
    @Test func callsHaveTheirOwnAutoDelete() {
        let settings = AppSettings.inMemory()
        let store = CallStore(paths: .temporary(), settings: settings)
        store.load()
        let old = CallRecord(id: UUID(), startedAt: Date().addingTimeInterval(-3 * 86_400), appName: "Discord",
                             status: .done)
        store.upsert(old)
        settings.autoDeleteHistoryDays = 1
        store.deleteExpired()
        #expect(store.call(id: old.id) != nil, "History's period isn't the calls'")
        #expect(settings.autoDeleteCallsDays == 0)
        #expect(store.expiredCalls(afterDays: 1) == [old.id])
        #expect(AutoDeleteChoice.confirmation(count: 2, days: 7, noun: "call") == "Delete 2 calls older than 7 days?")
        settings.autoDeleteCallsDays = 1
        store.deleteExpired()
        #expect(store.call(id: old.id) == nil)
    }

    /// The price of a call waiting for Transcribe, from what this model's calls cost a minute.
    @Test func theEstimateComesFromPastCallsOnTheModel() {
        func done(minutes: Double, cost: Double, engine: EngineID, effort: ReasoningEffort) -> CallRecord {
            var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Discord", status: .done)
            call.remoteSeconds = minutes * 60
            var run = CallRun(kind: .transcript, result: nil, elapsed: .seconds(30))
            run.costUSD = cost
            call.runs = [run.on(CallModel(engine: engine, effort: effort))]
            return call
        }
        let calls = [done(minutes: 10, cost: 0.10, engine: .geminiNeon, effort: .medium),
                     done(minutes: 20, cost: 0.20, engine: .geminiNeon, effort: .medium),
                     done(minutes: 10, cost: 1.00, engine: .geminiNeon, effort: .high)]
        let medium = CallModel(engine: .geminiNeon, effort: .medium)
        let estimate = CallCostEstimate.estimate(seconds: 30 * 60, model: medium, from: calls)
        #expect(estimate.map { abs($0 - 0.30) < 0.001 } == true, "the same level's calls, a cent a minute")
        #expect(CallCostEstimate.estimate(seconds: 600, model: CallModel(engine: .geminiFlash, effort: .low),
                                          from: calls) == nil, "never a made-up price")
    }

    /// Merge with Previous Call: the later call's audio after the earlier one's, the break between them as silence;
    /// two transcripts go together as they are, the later one's times moved, and what both cost added up.
    @Test func twoCallsMergeIntoOne() async throws {
        let paths = AppPaths.temporary()
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func stored(at offset: TimeInterval, seconds: Double, text: String, cost: Double) throws -> CallRecord {
            var call = CallRecord(id: UUID(), startedAt: start.addingTimeInterval(offset),
                                  endedAt: start.addingTimeInterval(offset + seconds), appName: "Discord",
                                  bundleID: "com.hnc.Discord", service: .discord, status: .done)
            let folder = store.folder(for: call.id)
            for (track, pitch) in [("mic", 220.0), ("remote", 140.0)] {
                _ = try CallAudio.write(Self.voice(seconds: seconds, pitch: pitch),
                                        to: folder.appendingPathComponent("\(track).m4a"))
            }
            call.micFile = "mic.m4a"
            call.remoteFile = "remote.m4a"
            call.micSeconds = seconds
            call.remoteSeconds = seconds
            call.transcript = CallTranscript(segments: [.init(start: 0.5, end: 1, side: .remote, speaker: "Timofey",
                                                              text: text)])
            call.costUSD = cost
            store.upsert(call)
            return call
        }
        let earlier = try stored(at: 0, seconds: 3, text: "Привет", cost: 0.1)
        let later = try stored(at: 10, seconds: 2, text: "Я вернулся", cost: 0.05)
        #expect(store.callBefore(later)?.id == earlier.id)
        let merged = try #require(await store.merge(later.id, into: earlier.id))
        #expect(merged.needsSummary)
        #expect(store.calls.map(\.id) == [earlier.id] && store.call(id: later.id) == nil)
        let call = try #require(store.call(id: earlier.id))
        #expect(call.status == .done)
        #expect(call.transcript?.segments.map(\.text) == ["Привет", "Я вернулся"])
        #expect(call.transcript?.segments.last?.start == 10.5, "the later call's times on the merged clock")
        #expect(call.costUSD.map { abs($0 - 0.15) < 0.0001 } == true)
        #expect(abs(call.duration - 12) < 0.1, "3 s, the 7 s break as silence, then 2 s")
        // Removed on the store's own queue, after the merge is back.
        try await waitUntil { !FileManager.default.fileExists(atPath: store.folder(for: later.id).path) }
        #expect(CallsCopy.mergeMessage(later, into: earlier).contains("the 7 s break"))
    }

    /// Each request is kept with its model, level, time, tokens and price; the panel says them, and the total.
    @Test func eachRequestIsKeptWithWhatItCost() async throws {
        let paths = AppPaths.temporary()
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Discord", service: .discord, status: .done)
        call.micFile = "mic.m4a"
        call.micSeconds = 10
        store.upsert(call)
        let speech = Self.voice(seconds: 10, pitch: 200)
        let transcriber = CallTranscriber(store: store, send: { _, _, _, _ in
            var result = CloudResult(text: #"[{"start":"00:01","end":"00:02","speaker":"Sam","text":"Hello"}]"#)
            result.costUSD = 0.05
            result.provider = CallRun.endpoint
            result.usage = TokenUsage(promptTokens: 12_400, audioTokens: 12_000, completionTokens: 3_000,
                                      reasoningTokens: 2_200)
            return result
        })
        transcriber.model = { CallModel(engine: .geminiNeon, effort: .high) }
        transcriber.read = { _, range in Array(speech[range]) }
        transcriber.transcribe(call.id)
        await transcriber.waitUntilIdle()
        let done = try #require(store.call(id: call.id))
        let run = try #require(done.runs.first)
        #expect(run.kind == .transcript && run.engine == .geminiNeon && run.effort == .high)
        #expect(run.costUSD == 0.05 && run.audioSeconds.map { $0 > 9 } == true)
        #expect(CallCostFormat.headerLabel(done) == "$0.05")
        #expect(CallCostFormat.model(run) == "Gemini 4 Neon · High")
        #expect(CallCostFormat.details(run).contains("in 12.4k (audio 12.0k) · thinking 2.2k · answer 800"))
        #expect(CallCostFormat.note(done.runs) == "Prices as your endpoint reported them.")
        #expect(CallCostFormat.labeled(done.runs).map(\.title).first == "Transcript")
    }
}
