import Foundation
import Observation

/// How far a call being transcribed or summed up has come (`CallTranscriber`), for its row and its page: which part of
/// a long one is under way, how many tokens the model is thinking or writing right now (the pill's estimate,
/// `TokenEstimate`), and the phrases of the parts already there. Never saved (`CallStore.progress`).
///
/// A class, so what reads one thing is drawn again for that alone: the count changes four times a second, the phrases
/// once a part.
@MainActor @Observable
final class CallProgress {
    enum Step: Equatable, Sendable {
        /// Its audio, a part at a time.
        case transcript
        /// The summary, from the transcript's text: a long call's, once all of its parts are there, or Summarize's.
        case summary
    }

    /// The model it went to: another one may be picked meanwhile.
    let engine: EngineID
    private(set) var step: Step
    /// The part under way, and how many there are: a call longer than `CallTranscriber.maxChunkSeconds` has several.
    private(set) var part = 1
    private(set) var parts = 1
    /// How many parts are done, from the first.
    private(set) var partsDone = 0
    /// What the request under way has streamed; nil until its first thought or word, and between requests.
    private(set) var count: PillTokenCount?
    /// The phrases of the parts done so far, on the call's clock; nil before the first of them.
    private(set) var transcript: CallTranscript?
    /// A later part failed: what came before it stays on the call's page until it's transcribed again.
    private(set) var hasFailed = false

    @ObservationIgnored private let estimates: Estimates
    /// The request under way: what an earlier one still had to say is late.
    @ObservationIgnored private var request = 0

    /// Tokens per character, for the transcript's requests (a time and a name on every line) and the summary's.
    struct Estimates: Equatable, Sendable {
        var transcript = TokenEstimate()
        var summary = TokenEstimate()
    }

    init(engine: EngineID, step: Step = .transcript, estimates: Estimates = Estimates()) {
        self.engine = engine
        self.step = step
        self.estimates = estimates
    }

    // MARK: What the transcriber says

    func startPart(_ part: Int, of parts: Int) {
        self.part = part
        self.parts = parts
        step = .transcript
        betweenRequests()
    }

    /// `part` is done; `transcript`: every phrase so far.
    func finishPart(_ part: Int, transcript: CallTranscript) {
        partsDone = part
        if !transcript.segments.isEmpty { self.transcript = transcript }
        betweenRequests()
    }

    func startSummary() {
        step = .summary
        partsDone = parts
        betweenRequests()
    }

    /// The transcription failed. False when nothing came of it: there's nothing to keep.
    func fail() -> Bool {
        hasFailed = true
        betweenRequests()
        return transcript != nil
    }

    private func betweenRequests() {
        request += 1
        if count != nil { count = nil }
    }

    private func streamed(_ progress: ChatStreamProgress, by request: Int) {
        guard request == self.request else { return }
        let count = (step == .summary ? estimates.summary : estimates.transcript).count(for: progress)
        if count != self.count { self.count = count }
    }

    /// Runs one request, its thinking and writing counted as they stream (`CallStream`).
    nonisolated static func counting<Answer: Sendable>(
        _ progress: CallProgress?, _ send: () async throws -> Answer
    ) async rethrows -> Answer {
        guard let progress else { return try await send() }
        let request = await progress.startRequest()
        return try await CallStream.$heard.withValue({ streamed in
            Task { @MainActor in progress.streamed(streamed, by: request) }
        }, operation: send)
    }

    private func startRequest() -> Int {
        betweenRequests()
        return request
    }

    // MARK: On the call's page

    /// `call` with the phrases of its parts done so far, while it has no transcript of its own: shown as they come, and
    /// left there when a later part fails. nil when there's nothing to add.
    func filling(_ call: CallRecord) -> CallRecord? {
        guard let transcript, call.status == .transcribing || call.status == .failed && hasFailed,
              call.transcript.map(\.segments.isEmpty) ?? true else { return nil }
        var filled = call
        filled.transcript = transcript
        return filled
    }

    /// For snapshots.
    static func preview(engine: EngineID = .geminiNeon, step: Step = .transcript, part: Int = 1, parts: Int = 1,
                        count: PillTokenCount? = nil, transcript: CallTranscript? = nil,
                        hasFailed: Bool = false) -> CallProgress {
        let progress = CallProgress(engine: engine, step: step)
        progress.part = part
        progress.parts = parts
        progress.partsDone = step == .summary ? parts : part - 1
        progress.count = count
        progress.transcript = transcript
        progress.hasFailed = hasFailed
        return progress
    }
}

/// Where the call request under way says how much has streamed in: the live requests (`CallTranscriber.openRouter`,
/// `openRouterText`) hand it to the client. Task-local, so `Send` and `SendText` stay what's asked and what's answered.
enum CallStream {
    @TaskLocal static var heard: (@Sendable (ChatStreamProgress) -> Void)?
}
