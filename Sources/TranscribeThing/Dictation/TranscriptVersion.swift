import Foundation

/// What wrote a transcript of a recording: an engine hearing the audio, Polish, Translate, Write, or (in entries from
/// before they were removed) a clean-up model tidying the text an engine wrote, or Polish Selection. An entry has at
/// most one version of each kind, so the same model never runs twice on a recording. Kinds by retired models (Parakeet
/// v3, GigaAM v3 e2e and Multilingual, Gemini 4 Argon, Gemini 3.1 Pro, every clean-up, every selection's) are read,
/// named, shown and switched to like any other; nothing makes new ones.
enum TranscriptVersionKind: Hashable, Sendable, Codable {
    /// `engine`'s transcript. GigaAM's are `.gigaam`, a kind per version: nothing makes `.transcription(.gigaam)`.
    case transcription(EngineID)
    /// A GigaAM version's transcript (`EngineID.gigaam`): a kind per version, so one recording holds each version's
    /// side by side. Before there was one per version, GigaAM's one kind was "gigaam": an entry stored then reads it
    /// as the version its metadata names (`TranscriptMetadata.modelID`), or as v3 when it names none. Only v3 makes
    /// new ones: v3 e2e and Multilingual are retired (`GigaAMEngine.Variant.isRetired`).
    case gigaam(GigaAMEngine.Variant)
    /// `model` over the text of `.transcription(engine)`. History only: nothing makes clean-ups any more.
    case cleanup(of: EngineID, by: CleanupModel)
    /// Polish (`Polish`): the Gemini model's message from the audio (the dictation's model: Gemini 3.8 Flash or Gemini 4
    /// Neon; History keeps the retired Gemini 4 Hydrogen's, Carbon's and Argon's).
    case polish(by: EngineID = .geminiFlash)
    /// Polish Selection (since removed): the model's message from text selected in another app. No recording: the
    /// entry is this one version. History only: nothing makes new ones.
    case selection(PolishSelectionModel)
    /// Translate (`Translate`): the Gemini model's transcript in the other language; `polished`, its Polish message
    /// in the other language (Polish and Translate both on).
    case translation(polished: Bool, by: EngineID = .geminiFlash)
    /// Translate on selected text (since removed): the model's translation of it. No recording, like Polish
    /// Selection's. History only.
    case selectionTranslation(PolishSelectionModel)
    /// Write (`Write`): the Gemini model's text from what was said as notes, `translated` with Translate on too. With text
    /// selected as it was dictated, that text rewritten with what was said.
    case write(translated: Bool = false, by: EngineID = .geminiFlash)

    /// The engine that heard the audio (for a clean-up, the one whose text was tidied).
    var engine: EngineID {
        switch self {
        case .transcription(let engine), .cleanup(let engine, _), .polish(let engine), .translation(_, let engine),
             .write(_, let engine):
            engine
        case .gigaam: .gigaam
        // Nothing heard any audio: the model that wrote it stands in (Flash for Luna's old ones); the entry is never
        // transcribed again.
        case .selection(let model), .selectionTranslation(let model): model.engine ?? .geminiFlash
        }
    }

    /// The transcript `engine` writes: its own kind, and for GigaAM its version's: `variant`, else the one `modelID`
    /// names (what a result or a version's metadata records), else v3, the one that runs.
    static func transcript(by engine: EngineID, gigaam variant: GigaAMEngine.Variant? = nil,
                           modelID: String? = nil) -> TranscriptVersionKind {
        guard engine == .gigaam else { return .transcription(engine) }
        return .gigaam(variant ?? modelID.flatMap(GigaAMEngine.Variant.init(rawValue:)) ?? .default)
    }

    /// What can write a recording's transcript, in menu order: each engine this build offers, GigaAM as its one
    /// version offered (v3).
    static var transcripts: [TranscriptVersionKind] {
        EngineID.offered.flatMap { engine in
            engine == .gigaam ? GigaAMEngine.Variant.offered.map(TranscriptVersionKind.gigaam) : [.transcription(engine)]
        }
    }

    /// This build can make it: a transcript by an engine it offers (GigaAM as v3), or Polish or Translate by a Gemini it
    /// offers. What a retired model wrote (Parakeet, GigaAM v3 e2e and Multilingual, Gemini 4 Argon, every clean-up) is
    /// History's to read, and a selection's has no recording to make it from.
    var isOffered: Bool { Self.transcripts.contains(self) || Self.rewrites.contains(self) }

    /// An engine's transcript of the audio: a plain transcription, or a GigaAM version's.
    var isTranscript: Bool {
        switch self {
        case .transcription, .gigaam: true
        default: false
        }
    }

    /// The GigaAM version that wrote it; nil for anything else.
    var gigaamVariant: GigaAMEngine.Variant? {
        if case .gigaam(let variant) = self { variant } else { nil }
    }

    /// What Home can make from a recording besides its transcripts, in menu order: Polish with each Gemini model,
    /// then Translate with each.
    static var rewrites: [TranscriptVersionKind] {
        EngineID.geminiEngines.map { .polish(by: $0) }
            + EngineID.geminiEngines.map { .translation(polished: false, by: $0) }
    }

    /// Polish's or Translate's: Gemini rewrote what it heard.
    var isRewrite: Bool {
        switch self {
        case .polish, .translation, .write: true
        default: false
        }
    }

    /// A selection's polish or translation, which has no recording.
    var isSelection: Bool {
        switch self {
        case .selection, .selectionTranslation: true
        default: false
        }
    }

    /// The model that wrote a selection's polish or translation; nil for anything else.
    var selectionModel: PolishSelectionModel? {
        switch self {
        case .selection(let model), .selectionTranslation(let model): model
        default: nil
        }
    }

    /// Gemini's answer from the audio comes in Polish's `<message>` tags rather than `<transcript>` ones.
    var answersInMessageTags: Bool {
        switch self {
        case .polish, .translation(polished: true, _), .write: true
        default: false
        }
    }

    var isCleanup: Bool {
        if case .cleanup = self { true } else { false }
    }

    /// The model in Models that wrote it, whose General → Pasting rules its paste follows: GigaAM for its own
    /// transcripts and for what the retired Parakeet wrote (an old clean-up of it too), Gemini for its transcript and
    /// Polish. nil for a selection's polish, which isn't a dictation.
    var dictationModel: ModelChoice? {
        switch self {
        case .transcription(let engine): ModelChoice(engine: engine)
        case .gigaam: .gigaam
        case .cleanup(let engine, _): ModelChoice(engine: engine)
        case .polish(let engine), .translation(_, let engine), .write(_, let engine): ModelChoice(engine: engine)
        case .selection, .selectionTranslation: nil
        }
    }

    /// Builds from before the choice of clean-up model read it: a transcription, or a clean-up by Flash Lite. A
    /// clean-up by another model has the model in its raw value, which they can't read; so has a GigaAM version's.
    var isReadableByOlderBuilds: Bool {
        switch self {
        case .polish, .selection, .translation, .selectionTranslation, .gigaam, .write: return false
        default: return cleanupModel.map { $0 == .geminiFlashLite } ?? true
        }
    }

    /// The model that tidied the text; nil for a transcription.
    var cleanupModel: CleanupModel? {
        if case .cleanup(_, let model) = self { model } else { nil }
    }

    /// "Parakeet v3", "Parakeet v3 + Clean-up by GPT-6 Luna".
    var displayName: String {
        switch self {
        case .transcription(let engine): engine.displayName
        case .gigaam(let variant): variant.displayName
        case .cleanup(let engine, let model): "\(engine.displayName) + Clean-up by \(model.shortName)"
        case .polish(let engine): "Polished by \(engine.displayName)"
        case .selection(let model): "Selection polished by \(model.modelName)"
        case .translation(let polished, let engine):
            "\(polished ? "Polished and translated" : "Translated") by \(engine.displayName)"
        case .selectionTranslation(let model): "Selection translated by \(model.modelName)"
        case .write(let translated, let engine):
            "\(translated ? "Written and translated" : "Written") by \(engine.displayName)"
        }
    }


    /// "Gemini Flash", "Parakeet v3 + Clean-up".
    var shortName: String {
        switch self {
        case .transcription(let engine): engine.shortName
        case .gigaam(let variant): variant.displayName
        case .cleanup(let engine, _): "\(engine.shortName) + Clean-up"
        case .polish: "Polished"
        case .selection: "Polished selection"
        case .translation: "Translated"
        case .selectionTranslation: "Translated selection"
        case .write: "Written"
        }
    }

    /// What is under way while it's being made: "Transcribing with Gemini Flash…", "Polishing with Gemini Flash…".
    var progressTitle: String {
        switch self {
        case .transcription(let engine): "Transcribing with \(engine.shortName)…"
        case .gigaam(let variant): "Transcribing with \(variant.displayName)…"
        case .cleanup(_, let model): "Cleaning up with \(model.shortName)…"
        case .polish(let engine): "Polishing with \(engine.shortName)…"
        case .selection(let model): "Polishing with \(model.modelName)…"
        case .translation(_, let engine): "Translating with \(engine.shortName)…"
        case .selectionTranslation(let model): "Translating with \(model.modelName)…"
        case .write(_, let engine): "Writing with \(engine.shortName)…"
        }
    }

    /// What didn't happen when making it failed: "Couldn’t transcribe with Gemini Flash", "Couldn’t polish with
    /// Gemini Flash".
    var failureTitle: String {
        switch self {
        case .transcription(let engine): "Couldn’t transcribe with \(engine.shortName)"
        case .gigaam(let variant): "Couldn’t transcribe with \(variant.displayName)"
        case .cleanup(_, let model): "Couldn’t clean up with \(model.shortName)"
        case .polish(let engine): "Couldn’t polish with \(engine.shortName)"
        case .selection(let model): "Couldn’t polish with \(model.modelName)"
        case .translation(_, let engine): "Couldn’t translate with \(engine.shortName)"
        case .selectionTranslation(let model): "Couldn’t translate with \(model.modelName)"
        case .write(_, let engine): "Couldn’t write with \(engine.shortName)"
        }
    }

    /// Persisted: "parakeet", "cleanup:parakeet" (Flash Lite's: the form from before the choice of clean-up model,
    /// which older builds read), "cleanup:parakeet:gpt6Luna", "polish" (Gemini 3.8 Flash's, as before there was a
    /// choice), "selection:geminiFlash", "selection:gpt6Luna", "translation", "translation:polished",
    /// "translated-selection:geminiFlash", "write", "write:translated". Another Gemini's polish, translation or Write
    /// names it: "polish:geminiNeon", "write:geminiNeon",
    /// "translation:polished:geminiArgon", as the retired Gemini 4 Argon's in History are. Never rename. An older build
    /// can't read a kind with a model and drops that version, not the entry (`TranscriptEntry.encode(to:)` keeps the
    /// text it tidied intact for them).
    /// A GigaAM version's: "gigaam:" and the version's raw value, "gigaam:gigaam-v3-e2e-ctc", which no other kind
    /// starts with. "gigaam" alone is GigaAM's one kind from before (0.5.2 and 0.5.3), only ever read
    /// (`legacyGigaAM`). Those builds can't read a version's kind: they drop that version, not the entry, and where it
    /// was the current one they show its text (the flat fields, `TranscriptEntry.encode(to:)`) as their "GigaAM"
    /// transcript. History they save after that holds only what they read. A build older than 0.5.2 knows no GigaAM
    /// and skips the whole entry, as it skipped any GigaAM entry.
    var rawValue: String {
        switch self {
        case .transcription(let engine): engine.rawValue
        case .gigaam(let variant): "\(Self.gigaamPrefix)\(variant.rawValue)"
        case .cleanup(let engine, .geminiFlashLite): "cleanup:\(engine.rawValue)"
        case .cleanup(let engine, let model): "cleanup:\(engine.rawValue):\(model.rawValue)"
        case .polish(let engine): engine == .geminiFlash ? "polish" : "polish:\(engine.rawValue)"
        case .selection(let model): "selection:\(model.rawValue)"
        case .translation(let polished, let engine):
            (polished ? "translation:polished" : "translation") + (engine == .geminiFlash ? "" : ":\(engine.rawValue)")
        case .selectionTranslation(let model): "translated-selection:\(model.rawValue)"
        case .write(let translated, let engine):
            (translated ? "write:translated" : "write") + (engine == .geminiFlash ? "" : ":\(engine.rawValue)")
        }
    }

    /// GigaAM's one kind before each version had its own.
    static let legacyGigaAM = "gigaam"
    private static let gigaamPrefix = "gigaam:"

    /// Engines removed long ago read as their successors (`TranscriptEntry.retiredEngines`); retired models
    /// (`EngineID.isRetired`, every `CleanupModel`) read as themselves. nil for an engine, a clean-up model or a GigaAM
    /// version this build doesn't know. The old "gigaam" reads as v3: a version's metadata says better
    /// (`init(rawValue:modelID:)`).
    init?(rawValue: String) {
        func engine(_ raw: Substring) -> EngineID? {
            EngineID(rawValue: String(raw)) ?? TranscriptEntry.retiredEngines[String(raw)]
        }
        if rawValue == Self.legacyGigaAM {
            self = .gigaam(.default)
        } else if rawValue.hasPrefix(Self.gigaamPrefix) {
            guard let variant = GigaAMEngine.Variant(rawValue: String(rawValue.dropFirst(Self.gigaamPrefix.count)))
            else { return nil }
            self = .gigaam(variant)
        } else if rawValue == "polish" {
            self = .polish()
        } else if rawValue.hasPrefix("polish:") {
            guard let by = EngineID(rawValue: String(rawValue.dropFirst("polish:".count))) else { return nil }
            self = .polish(by: by)
        } else if rawValue == "translation" || rawValue.hasPrefix("translation:") {
            var rest = rawValue.dropFirst("translation".count)
            let polished = rest.hasPrefix(":polished")
            if polished { rest = rest.dropFirst(":polished".count) }
            var by = EngineID.geminiFlash
            if rest.hasPrefix(":") {
                guard let engine = EngineID(rawValue: String(rest.dropFirst())) else { return nil }
                by = engine
            } else if !rest.isEmpty {
                return nil
            }
            self = .translation(polished: polished, by: by)
        } else if rawValue == "write" || rawValue.hasPrefix("write:") {
            var rest = rawValue.dropFirst("write".count)
            let translated = rest.hasPrefix(":translated")
            if translated { rest = rest.dropFirst(":translated".count) }
            var by = EngineID.geminiFlash
            if rest.hasPrefix(":") {
                guard let engine = EngineID(rawValue: String(rest.dropFirst())) else { return nil }
                by = engine
            } else if !rest.isEmpty {
                return nil
            }
            self = .write(translated: translated, by: by)
        } else if rawValue.hasPrefix("translated-selection:") {
            let raw = String(rawValue.dropFirst("translated-selection:".count))
            guard let model = PolishSelectionModel(rawValue: raw) else { return nil }
            self = .selectionTranslation(model)
        } else if rawValue.hasPrefix("selection:") {
            guard let model = PolishSelectionModel(rawValue: String(rawValue.dropFirst("selection:".count))) else {
                return nil
            }
            self = .selection(model)
        } else if rawValue.hasPrefix("cleanup:") {
            let parts = rawValue.dropFirst("cleanup:".count).split(separator: ":", maxSplits: 1,
                                                                   omittingEmptySubsequences: false)
            guard let source = engine(parts[0]) else { return nil }
            if parts.count == 1 {
                self = .cleanup(of: source, by: .geminiFlashLite)
            } else {
                guard let model = CleanupModel(rawValue: String(parts[1])) else { return nil }
                self = .cleanup(of: source, by: model)
            }
        } else {
            guard let source = engine(Substring(rawValue)) else { return nil }
            self = .transcription(source)
        }
    }

    /// A version's kind with what its metadata says: the old "gigaam" is the GigaAM version `modelID` names (as
    /// GigaAM's transcripts recorded it), v3 when it names none.
    init?(rawValue: String, modelID: String?) {
        if rawValue == Self.legacyGigaAM {
            self = .transcript(by: .gigaam, modelID: modelID)
        } else {
            self.init(rawValue: rawValue)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let kind = Self(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown version \(raw)")
        }
        self = kind
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// How a transcript came about: which model and provider, what it cost, how long it took and how much it thought.
/// Every field but `createdAt` is optional: local transcripts have no tokens or cost, and older history files
/// recorded only cost, provider and processing time.
struct TranscriptMetadata: Codable, Equatable, Sendable {
    /// When this version was made.
    var createdAt: Date
    /// The OpenRouter model slug ("google/gemini-3.8-flash"); nil for the local model.
    var modelID: String?
    /// The OpenRouter provider that served it ("Google AI Studio", "Together").
    var provider: String?
    var generationID: String?
    /// The level the model was asked to think at; nil for models that don't reason.
    var reasoningEffort: ReasoningEffort?
    var usage: TokenUsage?
    var costUSD: Double?
    /// Wall clock on this Mac: for a transcription from the end of recording to the text (encoding and any wait
    /// for the model included), for a text request (an old selection's polish or clean-up) the request alone.
    var processingTime: TimeInterval?
    /// Until the first word of the answer, from a streamed request (Gemini, an old selection's polish or clean-up).
    var timeToFirstToken: TimeInterval?
    /// Seconds OpenRouter measured for the generation itself.
    var generationTime: TimeInterval?
    /// OpenRouter's `latency` for the generation, in seconds (its meaning is unverified; see
    /// `OpenRouterGeneration.latency`).
    var latency: TimeInterval?
    /// A system prompt went with the request (Gemini's own prompt, Polish's, an old clean-up's).
    var usedSystemPrompt: Bool?
    var finishReason: String?
    /// Seconds of audio billed by OpenRouter's speech endpoint.
    var audioSeconds: Double?
    /// Characters of reasoning the answer streamed: for Gemini a summary of its thoughts, far shorter than the
    /// reasoning it's billed for (`usage.reasoningTokens`). Their ratio calibrates the pill's live count
    /// (`TokenEstimate`).
    var reasoningCharacters: Int?
    /// The other requests sent at once with this one, cancelled when it answered (`CloudHedge.race`): their
    /// generations, until what each cost is added to `costUSD`.
    var pendingGenerationIDs: [String]?
    /// What Gemini changed in a written dictation (`Write.notes(from:)`): the facts it fixed, what it added. nil for
    /// anything else, and for a written one it changed nothing of.
    var writeNotes: [Write.Note]?

    init(createdAt: Date = Date(), modelID: String? = nil, provider: String? = nil, generationID: String? = nil,
         reasoningEffort: ReasoningEffort? = nil, usage: TokenUsage? = nil, costUSD: Double? = nil,
         processingTime: TimeInterval? = nil, timeToFirstToken: TimeInterval? = nil,
         generationTime: TimeInterval? = nil, latency: TimeInterval? = nil, usedSystemPrompt: Bool? = nil,
         finishReason: String? = nil, audioSeconds: Double? = nil, reasoningCharacters: Int? = nil,
         pendingGenerationIDs: [String]? = nil) {
        self.createdAt = createdAt
        self.modelID = modelID
        self.provider = provider
        self.generationID = generationID
        self.reasoningEffort = reasoningEffort
        self.usage = usage
        self.costUSD = costUSD
        self.processingTime = processingTime
        self.timeToFirstToken = timeToFirstToken
        self.generationTime = generationTime
        self.latency = latency
        self.usedSystemPrompt = usedSystemPrompt
        self.finishReason = finishReason
        self.audioSeconds = audioSeconds
        self.reasoningCharacters = reasoningCharacters
        self.pendingGenerationIDs = pendingGenerationIDs
    }

    /// Lenient: a field this build can't read (a reasoning level from a newer build) is dropped, not the version.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date(timeIntervalSince1970: 0)
        modelID = try? c.decodeIfPresent(String.self, forKey: .modelID)
        provider = try? c.decodeIfPresent(String.self, forKey: .provider)
        generationID = try? c.decodeIfPresent(String.self, forKey: .generationID)
        reasoningEffort = try? c.decodeIfPresent(ReasoningEffort.self, forKey: .reasoningEffort)
        usage = try? c.decodeIfPresent(TokenUsage.self, forKey: .usage)
        costUSD = try? c.decodeIfPresent(Double.self, forKey: .costUSD)
        processingTime = try? c.decodeIfPresent(TimeInterval.self, forKey: .processingTime)
        timeToFirstToken = try? c.decodeIfPresent(TimeInterval.self, forKey: .timeToFirstToken)
        generationTime = try? c.decodeIfPresent(TimeInterval.self, forKey: .generationTime)
        latency = try? c.decodeIfPresent(TimeInterval.self, forKey: .latency)
        usedSystemPrompt = try? c.decodeIfPresent(Bool.self, forKey: .usedSystemPrompt)
        finishReason = try? c.decodeIfPresent(String.self, forKey: .finishReason)
        audioSeconds = try? c.decodeIfPresent(Double.self, forKey: .audioSeconds)
        reasoningCharacters = try? c.decodeIfPresent(Int.self, forKey: .reasoningCharacters)
        pendingGenerationIDs = try? c.decodeIfPresent([String].self, forKey: .pendingGenerationIDs)
        writeNotes = try? c.decodeIfPresent([Write.Note].self, forKey: .writeNotes)
    }

    /// A compact line for a menu item: "76 s · $0.07 · 17.7k thinking", "0.4 s". Empty when nothing is known.
    var summary: String {
        var parts: [String] = []
        if let processingTime { parts.append(Fmt.seconds(processingTime)) }
        if let costUSD, costUSD > 0 { parts.append(Fmt.usd(costUSD)) }
        if let reasoning = usage?.reasoningTokens, reasoning > 0 { parts.append("\(Fmt.tokens(reasoning)) thinking") }
        return parts.joined(separator: " · ")
    }
}

/// One transcript of an entry's recording: its text, what wrote it and how (`metadata`).
struct TranscriptVersion: Codable, Equatable, Identifiable, Sendable {
    var kind: TranscriptVersionKind
    var text: String
    var metadata: TranscriptMetadata

    var id: TranscriptVersionKind { kind }
    var engine: EngineID { kind.engine }
    var provider: String? { metadata.provider }
    var costUSD: Double? { metadata.costUSD }
    var processingTime: TimeInterval? { metadata.processingTime }

    init(kind: TranscriptVersionKind, text: String, metadata: TranscriptMetadata) {
        self.kind = kind
        self.text = text
        self.metadata = metadata
    }

    /// A transcription by `engine` with just the facts older builds recorded (GigaAM's, v3's).
    init(text: String, engine: EngineID, provider: String? = nil, costUSD: Double? = nil,
         processingTime: TimeInterval? = nil, createdAt: Date = Date()) {
        self.init(kind: .transcript(by: engine), text: text,
                  metadata: TranscriptMetadata(createdAt: createdAt, provider: provider, costUSD: costUSD,
                                               processingTime: processingTime))
    }

    private enum CodingKeys: String, CodingKey {
        case kind, text, metadata
        // The shape older builds wrote as an entry's `previous`.
        case engine, provider, costUSD, processingTime
    }

    /// Reads both shapes: `{kind, text, metadata}`, and the `{text, engine, provider, costUSD, processingTime}` an
    /// older build wrote as `previous` (its date unknown: `legacyDate`, set by the entry decoding it).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        if c.contains(.kind) {
            metadata = try c.decodeIfPresent(TranscriptMetadata.self, forKey: .metadata)
                ?? TranscriptMetadata(createdAt: Date(timeIntervalSince1970: 0))
            let raw = try c.decode(String.self, forKey: .kind)
            guard let kind = TranscriptVersionKind(rawValue: raw, modelID: metadata.modelID) else {
                throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown version \(raw)")
            }
            self.kind = kind
        } else {
            kind = .transcript(by: try TranscriptEntry.decodeEngine(from: c, forKey: .engine))
            metadata = TranscriptMetadata(createdAt: Self.legacyDate,
                                          provider: try c.decodeIfPresent(String.self, forKey: .provider),
                                          costUSD: try c.decodeIfPresent(Double.self, forKey: .costUSD),
                                          processingTime: try c.decodeIfPresent(TimeInterval.self, forKey: .processingTime))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(text, forKey: .text)
        try c.encode(metadata, forKey: .metadata)
    }

    /// Stands in for the unknown date of a version read in the old shape; the entry replaces it with its own.
    static let legacyDate = Date(timeIntervalSince1970: 0)
}
