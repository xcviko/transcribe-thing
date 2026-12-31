import Foundation
import os
import Testing
@testable import TranscribeThing

// How far a call being transcribed is, for its row and its page (`CallProgress`): the part, the tokens the model is
// thinking or writing, and the parts already there. No real request: Gemini is a fake that streams what it's told.

private let rate = Recording.sampleRate

/// A request that waits until it's let go, saying meanwhile how much has streamed in, as the live one does. An answer
/// given before its request comes waits for it: a busy machine makes a test fail, never hang.
private final class StreamingGemini: @unchecked Sendable {
    private struct State {
        var requests = 0
        var heard: (@Sendable (ChatStreamProgress) -> Void)?
        var waiting: CheckedContinuation<CloudResult, any Error>?
        var answers: [Result<CloudResult, any Error>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var requests: Int { state.withLock { $0.requests } }

    func send() async throws -> CloudResult {
        try await withCheckedThrowingContinuation { continuation in
            let answer = state.withLock { state -> Result<CloudResult, any Error>? in
                state.requests += 1
                state.heard = CallStream.heard
                guard state.answers.isEmpty else { return state.answers.removeFirst() }
                state.waiting = continuation
                return nil
            }
            if let answer { continuation.resume(with: answer) }
        }
    }

    func stream(thought: Int, wrote: Int = 0) {
        state.withLock { $0.heard }?(ChatStreamProgress(reasoningCharacters: thought, outputCharacters: wrote))
    }

    func answer(_ result: Result<String, AppError>) {
        let answer = result.map { CloudResult(text: $0, costUSD: 0.01) }.mapError { $0 as any Error }
        let waiting = state.withLock { state in
            defer { state.waiting = nil }
            if state.waiting == nil { state.answers.append(answer) }
            return state.waiting
        }
        waiting?.resume(with: answer)
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct CallProgressTests {
    /// A call of three parts of 10 s, being transcribed by `gemini`; the summary is another request of its.
    private static func start(_ gemini: StreamingGemini) throws -> (CallStore, CallTranscriber, UUID) {
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Zoom", status: .waiting)
        call.remoteFile = "remote.m4a"
        call.remoteSeconds = 30
        let store = CallStore.preview(calls: [call])
        let transcriber = CallTranscriber(store: store, send: { _, _, _, _ in try await gemini.send() },
                                          sendText: { _, _ in try await gemini.send() })
        let samples = ImportedAudioTests.speechLike(seconds: 31, rate: rate)
        transcriber.read = { _, range in Array(samples[range]) }
        transcriber.partSeconds = 10
        transcriber.transcribe(call.id)
        return (store, transcriber, call.id)
    }

    @Test func itSaysThePartTheTokensAndShowsWhatsThere() async throws {
        let gemini = StreamingGemini()
        let (store, transcriber, id) = try Self.start(gemini)
        let progress = try #require(store.progress[id])
        let model = progress.engine.shortName
        #expect(CallsCopy.working(progress, model: .geminiFlash) == "Transcribing with \(model)", "parts not known yet")
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 1 }
        #expect(progress.part == 1 && progress.parts == 3 && progress.count == nil && progress.transcript == nil)
        #expect(CallsCopy.working(progress, model: .geminiFlash) == "Transcribing with \(model), part 1 of 3")

        // Thinking, then writing, as in the pill.
        gemini.stream(thought: 4_000)
        try await waitUntil(timeout: .seconds(30)) { progress.count != nil }
        #expect(progress.count == PillTokenCount(phase: .thinking, tokens: 1_000))
        gemini.stream(thought: 4_000, wrote: 100)
        try await waitUntil(timeout: .seconds(30)) { progress.count?.phase == .writing }
        #expect(progress.count?.text == "~40")

        // The first part is there to read while the second is asked for; its count starts anew.
        gemini.answer(.success("[00:01-00:03] Аня: Первая часть."))
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 2 }
        #expect(progress.part == 2 && progress.partsDone == 1 && progress.count == nil)
        let call = try #require(store.call(id: id))
        #expect(call.transcript == nil && call.status == .transcribing)
        #expect(progress.filling(call)?.transcript?.segments.map(\.text) == ["Первая часть."])
        #expect(CallsCopy.partsSoFar(progress) == "Part 1 of 3. The rest is on its way.")

        gemini.answer(.success("[00:01-00:03] Аня: Вторая."))
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 3 }
        #expect(CallsCopy.partsSoFar(progress) == "The first 2 of 3 parts. The rest is on its way.")
        gemini.answer(.success("[00:01-00:03] Аня: Третья."))

        // Then its summary, counted too, the whole transcript there meanwhile.
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 4 }
        #expect(progress.step == .summary && CallsCopy.partsSoFar(progress) == nil)
        #expect(CallsCopy.working(progress, model: .geminiFlash) == "Writing the summary with \(model)")
        #expect(progress.filling(call)?.transcript?.segments.count == 3)
        gemini.stream(thought: 40)
        try await waitUntil(timeout: .seconds(30)) { progress.count?.phase == .thinking }
        gemini.answer(.success("<summary>\nThree parts.\n</summary>"))
        await transcriber.waitUntilIdle()
        #expect(store.progress[id] == nil && store.call(id: id)?.status == .done)
        #expect(store.call(id: id)?.transcript?.segments.map(\.start) == [1, 11, 21])
        #expect(store.call(id: id)?.summary?.summary == "Three parts.")
    }

    /// What an earlier request still had to say doesn't count for the next.
    @Test func aLateCountIsLeftOut() async throws {
        let progress = CallProgress(engine: .geminiNeon)
        let late = OSAllocatedUnfairLock<(@Sendable (ChatStreamProgress) -> Void)?>(initialState: nil)
        await CallProgress.counting(progress) { late.withLock { $0 = CallStream.heard } }
        progress.startPart(2, of: 3)
        late.withLock { $0 }?(ChatStreamProgress(reasoningCharacters: 900))
        await CallProgress.counting(progress) { CallStream.heard?(ChatStreamProgress(outputCharacters: 50)) }
        try await waitUntil(timeout: .seconds(30)) { progress.count != nil }
        #expect(progress.count == PillTokenCount(phase: .writing, tokens: 20))
        #expect(CallStream.heard == nil, "only while a call's request runs")
    }

    /// A later part failed: the ones before stay on the page until the call is transcribed again. With none there,
    /// nothing is kept.
    @Test func theFirstPartsStayWhenALaterOneFails() async throws {
        let gemini = StreamingGemini()
        let (store, transcriber, id) = try Self.start(gemini)
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 1 }
        gemini.answer(.success("[00:01-00:03] Аня: Первая часть."))
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 2 }
        gemini.answer(.failure(.openRouterServer("down")))
        await transcriber.waitUntilIdle()
        var call = try #require(store.call(id: id))
        let progress = try #require(store.progress[id])
        #expect(call.status == .failed && call.transcript == nil)
        #expect(progress.hasFailed && progress.count == nil)
        #expect(progress.filling(call)?.transcript?.segments.map(\.text) == ["Первая часть."])
        #expect(CallsCopy.partsSoFar(progress) == "Part 1 of 3. Retry transcribes the call from the start.")

        transcriber.retranscribe(id)
        call = try #require(store.call(id: id))
        let again = try #require(store.progress[id])
        #expect(again !== progress && again.filling(call) == nil, "from the start")
        try await waitUntil(timeout: .seconds(30)) { gemini.requests == 3 }
        gemini.answer(.failure(.openRouterServer("down")))
        await transcriber.waitUntilIdle()
        #expect(store.progress[id] == nil && store.call(id: id)?.status == .failed)
    }

    /// Transcribe Again keeps the old transcript on the page until the new one is whole.
    @Test func anOldTranscriptStaysUntilTheNewOneIsThere() {
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Zoom", status: .transcribing)
        let new = CallTranscript(segments: [.init(start: 1, end: 2, side: .remote, speaker: "Аня", text: "new")])
        let progress = CallProgress.preview(part: 2, parts: 3, transcript: new)
        #expect(progress.filling(call)?.transcript == new)
        call.transcript = CallTranscript(segments: [.init(start: 1, end: 2, side: .remote, speaker: "Аня", text: "old")])
        #expect(progress.filling(call) == nil)
        call.transcript = nil
        call.status = .waiting
        #expect(progress.filling(call) == nil, "merged meanwhile, say")
    }

    /// How many tokens a character is comes from the model's last calls, each kind of request apart, and from what the
    /// person's dictations say where they don't.
    @Test func callsTeachTheEstimate() {
        func run(_ engine: EngineID?, reasoning: Int?, characters: Int?, output: Int, answer: Int?) -> CallRun {
            var run = CallRun(kind: .transcript, result: nil, elapsed: .seconds(1))
            run.engine = engine
            run.reasoningCharacters = characters
            run.answerCharacters = answer
            run.usage = TokenUsage(completionTokens: output + (reasoning ?? 0), reasoningTokens: reasoning)
            return run
        }
        let fallback = TokenEstimate(reasoningPerCharacter: 1.4)
        #expect(TokenEstimate.learned(from: [], engine: .geminiNeon, fallback: fallback) == fallback)
        let runs = [run(.geminiNeon, reasoning: 3_000, characters: 1_000, output: 330, answer: 1_000),
                    run(.geminiFlash, reasoning: 9_000, characters: 1_000, output: 900, answer: 1_000),
                    run(.geminiNeon, reasoning: 100, characters: nil, output: 500, answer: nil)]
        let learned = TokenEstimate.learned(from: runs, engine: .geminiNeon, fallback: fallback)
        #expect(learned.reasoningPerCharacter == 3 && learned.outputPerCharacter == 0.33)
        #expect(TokenEstimate.learned(from: [runs[2]], engine: .geminiNeon, fallback: fallback) == fallback,
                "made before the characters were kept")
    }
}
