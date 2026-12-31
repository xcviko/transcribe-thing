import Foundation

/// One request a call took: a part of its audio for the transcript, more of a part for speech an answer left out, the
/// summary, or the names step. What it went to, how long it took, the tokens it used and what it cost, as the answer
/// said (`CloudResult`): the call's page lists them (`CallCostPanel`). A request that failed isn't one.
struct CallRun: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// A part of the call's audio, for its transcript (and its summary in the same answer, for a short call).
        case transcript
        /// More of a part: speech an answer left out, or the rest of a cut-off answer.
        case more
        /// The summary, from the transcript's text.
        case summary
        /// Who's who, from the call's video.
        case names
    }

    var kind: Kind
    /// The model and its level, as picked when the request went (`AppSettings.callModel`).
    var engine: EngineID?
    var effort: ReasoningEffort?
    /// Who served it: "Your endpoint", or OpenRouter's provider ("Google AI Studio") when it says.
    var provider: String?
    /// Seconds of audio sent; nil for a text request.
    var audioSeconds: TimeInterval?
    /// From sending the request to its whole answer.
    var seconds: TimeInterval
    var usage: TokenUsage?
    /// What it cost, as the answer said: OpenRouter's price, or the endpoint's (an estimate at the API's list price
    /// for a subscription's models).
    var costUSD: Double?
    /// Characters its thinking and its answer streamed: beside `usage`, how many tokens one is (`TokenEstimate`). nil
    /// for a request made before they were kept, or cut off.
    var reasoningCharacters: Int?
    var answerCharacters: Int?
    var at: Date

    /// `provider` for a request through the person's own endpoint.
    static let endpoint = "Your endpoint"

    init(kind: Kind, result: CloudResult?, audioSeconds: TimeInterval? = nil, elapsed: Duration, at: Date = Date()) {
        self.kind = kind
        provider = result?.provider
        self.audioSeconds = audioSeconds
        seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        usage = result?.usage
        costUSD = result?.costUSD
        reasoningCharacters = result?.reasoningCharacters
        answerCharacters = result?.text.count
        self.at = at
    }

    /// The same, with the model it went to.
    func on(_ model: CallModel) -> CallRun {
        var run = self
        run.engine = run.engine ?? model.engine
        run.effort = run.effort ?? model.effort
        return run
    }
}

extension [CallRun] {
    /// What they cost together; nil when none said.
    var costUSD: Double? {
        let costs = compactMap(\.costUSD)
        return costs.isEmpty ? nil : costs.reduce(0, +)
    }

    /// Tokens of each kind, summed over the requests that said; nil for a kind none said.
    var inputTokens: Int? { sum(\.promptTokens) }
    var audioTokens: Int? { sum(\.audioTokens) }
    var reasoningTokens: Int? { sum(\.reasoningTokens) }
    var answerTokens: Int? { sum(\.outputTokens) }

    /// Seconds of the requests, end to end, one after another.
    var seconds: TimeInterval { map(\.seconds).reduce(0, +) }

    private func sum(_ key: KeyPath<TokenUsage, Int?>) -> Int? {
        let values = compactMap { $0.usage?[keyPath: key] }
        return values.isEmpty ? nil : values.reduce(0, +)
    }
}
