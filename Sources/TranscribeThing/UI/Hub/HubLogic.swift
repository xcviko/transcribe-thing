import Foundation

// Pure, UI-free decisions behind the Hub pages (greeting, grouping, stats formatting, readiness, attention cards).
// Kept separate from the views so they can be unit-tested without rendering.

// MARK: - Greeting

enum HubGreeting {
    enum DayPart: Equatable { case morning, afternoon, evening }

    static func dayPart(for date: Date, calendar: Calendar = .current) -> DayPart {
        switch calendar.component(.hour, from: date) {
        case 5..<12: .morning
        case 12..<18: .afternoon
        default: .evening
        }
    }

    static func text(for date: Date, name: String?, calendar: Calendar = .current) -> String {
        let base = switch dayPart(for: date, calendar: calendar) {
        case .morning: "Good morning"
        case .afternoon: "Good afternoon"
        case .evening: "Good evening"
        }
        guard let name, !name.isEmpty else { return base }
        return "\(base), \(name)"
    }

    /// First word of the full name ("Sam Smith" → "Sam"); falls back to the capitalized account name.
    static func firstName(fullName: String, accountName: String) -> String? {
        if let first = fullName.split(whereSeparator: \.isWhitespace).first, !first.isEmpty {
            return String(first)
        }
        let account = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let initial = account.first else { return nil }
        return initial.uppercased() + account.dropFirst()
    }
}

// MARK: - History

struct HistoryDay: Identifiable, Equatable {
    /// Start of the day.
    let id: Date
    let title: String
    var entries: [TranscriptEntry]
    /// Words in the day's dictations, for the header: as in the stats, not a polished selection's or a file's.
    var words = 0
}

enum HistoryGrouping {
    /// Newest day first, newest entry first within a day.
    static func days(_ entries: [TranscriptEntry], now: Date = Date(), calendar: Calendar = .current) -> [HistoryDay] {
        let sorted = entries.sorted { $0.createdAt > $1.createdAt }
        var days: [HistoryDay] = []
        for entry in sorted {
            let start = calendar.startOfDay(for: entry.createdAt)
            if days.last?.id != start {
                days.append(HistoryDay(id: start, title: Fmt.relativeDay(entry.createdAt, now: now, calendar: calendar),
                                       entries: []))
            }
            days[days.count - 1].entries.append(entry)
            if !entry.isSelection, entry.importedFrom == nil { days[days.count - 1].words += entry.wordCount }
        }
        return days
    }

    /// Case- and diacritic-insensitive match on the transcript and the failure reason.
    static func filter(_ entries: [TranscriptEntry], query: String) -> [TranscriptEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return entries }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return entries.filter { entry in
            entry.text.range(of: needle, options: options) != nil
                || (entry.errorMessage?.range(of: needle, options: options) != nil)
                || (entry.importedFrom?.range(of: needle, options: options) != nil)
        }
    }
}

// MARK: - Stats

struct StatPart: Equatable {
    var value: String
    var unit: String

    /// Shown until there is enough data (average speed with no dictations yet).
    static let noValue = "–"
}

enum StatFormat {
    /// Bar heights 0...1 for the 7-day sparkline, relative to the busiest day.
    static func sparkline(_ daily: [Int]) -> [Double] {
        let peak = daily.max() ?? 0
        guard peak > 0 else { return daily.map { _ in 0 } }
        return daily.map { Double($0) / Double(peak) }
    }
}

// MARK: - Engine readiness

/// What went wrong with a local model in `.failed`, read from the error ModelStore kept for it.
enum ModelFailure: Equatable {
    /// `notPublished`: its download has no source yet (`AppError.modelNotPublished`).
    case download, disk, load, notPublished

    init(_ error: AppError?) {
        switch error {
        case .modelLoadFailed?: self = .load
        case .notEnoughDisk?: self = .disk
        case .modelNotPublished?: self = .notPublished
        default: self = .download
        }
    }

    /// "Download failed", "Not enough space", "Couldn’t load", "Not published yet".
    var label: String {
        switch self {
        case .download: "Download failed"
        case .disk: "Not enough space"
        case .load: "Couldn’t load"
        case .notPublished: "Not published yet"
        }
    }
}

enum EngineReadiness: Equatable {
    /// Can transcribe now (a downloaded local model loads on first use).
    case ready
    /// Downloading or optimizing: a dictation waits for it.
    case warming
    case needsDownload
    case needsKey
    /// The custom endpoint is the provider, and it has no base URL or no key yet.
    case needsEndpoint
    case keyProblem(String)
    /// A short reason: "Download failed", "Couldn’t load".
    case failed(String)

    /// Picking it keeps dictation working.
    var isUsable: Bool {
        switch self {
        case .ready, .warming: true
        case .needsDownload, .needsKey, .needsEndpoint, .keyProblem, .failed: false
        }
    }

    /// Suffix for disabled menu items: "Not downloaded", "Needs key".
    var unavailableReason: String? {
        switch self {
        case .ready, .warming: nil
        case .needsDownload: "Not downloaded"
        case .needsKey: "Needs key"
        case .needsEndpoint: "Needs endpoint"
        case .keyProblem(let reason), .failed(let reason): reason
        }
    }

    /// `localError` is the error ModelStore kept for a failed local model. `provider`: where `engine`'s requests go
    /// (`CloudRoute.provider`); the custom endpoint with no key is one not set up.
    static func of(_ engine: EngineID, localState: LocalModelState, keyStatus: KeyStatus,
                   localError: AppError? = nil, provider: CloudProvider? = nil) -> EngineReadiness {
        if engine.isLocal {
            switch localState {
            case .ready, .installed: return .ready
            case .downloading, .preparing: return .warming
            case .notInstalled: return .needsDownload
            case .failed: return .failed(ModelFailure(localError).label)
            }
        }
        switch keyStatus {
        case .valid, .checking, .offline, .failed: return .ready
        case .missing: return provider == .vertexProxy ? .needsEndpoint : .needsKey
        case .invalid: return .keyProblem("Key rejected")
        case .noCredit where keyStatus.isProxySpendLimit: return .keyProblem("Spend limit reached")
        case .noCredit: return .keyProblem(keyStatus.isKeyLimitReached ? "Key limit reached" : "No credit")
        }
    }
}

// MARK: - Versions

/// A History row's Versions menu: the transcripts the recording already has (`versions`, the current one checked,
/// retired models' included, old clean-ups too) and what can still make another one (`actions`): each offered engine
/// not used on it yet (GigaAM as v3), and Polish. A model never runs twice on the same recording, and a retired one
/// (Parakeet, GigaAM v3 e2e and Multilingual, every clean-up model) never runs. A failed or canceled
/// dictation has no versions, and every offered engine retries it, its own included. Unavailable actions stay listed, disabled, with
/// the reason; versions can always be switched to, even without the audio.
struct VersionsMenu: Equatable {
    /// Why an action can't run right now.
    enum Blocker: Equatable {
        /// The engine or the key isn't ready: "Needs key", "Key rejected", "Not downloaded" (`EngineReadiness`).
        case engine(String)
        /// The audio is no longer kept.
        case recordingGone
        /// Something is already running for this recording.
        case running(TranscriptVersionKind)
        /// Gemini (its transcript, Polish, Translate) on audio longer than one request holds (`CloudAudio.fitsChat`).
        case tooLongForGemini
        /// Polish or Translate (`what`, as the file dialog's picker names it) on GigaAM, which only writes down what it
        /// hears: it takes no prompt. The file dialog's GigaAM row says it; the Versions menu never offers it.
        case geminiOnly(String)

        var label: String {
            switch self {
            case .engine(let reason): reason
            case .recordingGone: "Recording no longer kept"
            case .running: "Busy"
            case .tooLongForGemini: "Too long, GigaAM takes any length"
            case .geminiOnly(let what): "\(what) works on Gemini only"
            }
        }

        /// `.tooLongForGemini` for Gemini's kinds on `seconds` of audio it can't take in one request.
        static func length(_ seconds: TimeInterval, for kind: TranscriptVersionKind) -> Blocker? {
            kind.engine.isGemini && !CloudAudio.fitsChat(seconds: seconds) ? .tooLongForGemini : nil
        }
    }

    struct Version: Equatable, Identifiable {
        var kind: TranscriptVersionKind
        /// "76 s · $0.07 · 17.7k thinking"; empty when nothing is known.
        var summary: String
        var isCurrent: Bool

        var id: TranscriptVersionKind { kind }
        /// "Gemini 3.8 Flash", "Parakeet v3 + Clean-up by GPT-6 Luna", "GigaAM v3".
        var title: String { kind.displayName }
        /// The menu item: `title`, then `summary` set off by an em space: "Gemini 3.8 Flash  76 s · $0.07".
        var itemTitle: String { summary.isEmpty ? title : "\(title)\u{2003}\(summary)" }
    }

    struct Action: Equatable, Identifiable {
        var kind: TranscriptVersionKind
        var blocker: Blocker?

        var id: TranscriptVersionKind { kind }
        var isEnabled: Bool { blocker == nil }
        /// "Gemini 3.8 Flash", "GigaAM v3", "Polish with Gemini 3.8 Flash".
        var name: String {
            switch kind {
            case .transcription(let engine): engine.displayName
            case .gigaam(let variant): variant.displayName
            // Never an action: nothing makes clean-ups any more.
            case .cleanup: kind.displayName
            case .polish(let engine): "Polish with \(engine.modelName)"
            case .selection(let model): "Polish with \(model.modelName)"
            case .translation(false, let engine): "Translate with \(engine.modelName)"
            case .translation(true, let engine): "Polish and Translate with \(engine.modelName)"
            case .selectionTranslation(let model): "Translate with \(model.modelName)"
            case .write(false, let engine): "Instruct with \(engine.modelName)"
            case .write(true, let engine): "Instruct and Translate with \(engine.modelName)"
            }
        }
        /// `name`, with the reason when it can't run: "Gemini 3.8 Flash · Needs key".
        var title: String {
            blocker.map { "\(name) · \($0.label)" } ?? name
        }
    }

    /// A failed or canceled dictation: `actions` retry it.
    var isRetry: Bool
    /// "Versions" for a transcript, "Retry With" for a failed or canceled dictation.
    var title: String
    /// Oldest first.
    var versions: [Version]
    /// Engines in `EngineID.offered` order (GigaAM as v3), then Polish and Translate with each Gemini model.
    var actions: [Action]
    /// What is running for the recording right now: "Transcribing with Gemini Flash…", "Polishing with Gemini Flash…".
    var runningTitle: String?

    static let versionsSectionTitle = "Versions"
    static let actionsSectionTitle = "Transcribe With"

    /// `running`: what is being made for this recording right now. `readiness`: what can make each kind, its
    /// engine's (GigaAM not downloaded says so, and isn't offered a download from here). `models`: Your models
    /// (`ModelLineup.order`): only theirs are offered, the ones waiting in Add Model aren't.
    static func make(for entry: TranscriptEntry, running: TranscriptVersionKind?,
                     models: [ModelChoice] = ModelChoice.allCases,
                     readiness: (TranscriptVersionKind) -> EngineReadiness) -> VersionsMenu {
        let isRetry = entry.status != .success
        let hasAudio = entry.audioFileName != nil
        let versions = entry.versions.map {
            Version(kind: $0.kind, summary: $0.metadata.summary, isCurrent: $0.kind == entry.currentKind)
        }
        // A selection's polish has its models' answers to pick from, and no recording to make another one from.
        if entry.isSelection {
            return VersionsMenu(isRetry: false, title: title(for: entry), versions: versions, actions: [],
                                runningTitle: nil)
        }
        let busy = running.map(Blocker.running)
        // Gemini's kinds on a recording too long for one request point at GigaAM.
        func action(_ kind: TranscriptVersionKind) -> Action {
            let blocker = busy ?? (hasAudio ? nil : .recordingGone) ?? Blocker.length(entry.audioDuration, for: kind)
                ?? readiness(kind).unavailableReason.map(Blocker.engine)
            return Action(kind: kind, blocker: blocker)
        }
        let yours = { (kind: TranscriptVersionKind) in models.contains(ModelChoice(engine: kind.engine)) }
        // A kind already there isn't offered again.
        var actions = TranscriptVersionKind.transcripts.filter { yours($0) && (isRetry || !entry.hasVersion($0)) }
            .map(action)
        // Polish: each Gemini model on the recording again, with Polish's prompt. A failed or canceled dictation can be
        // polished too, as it can be transcribed. Translate: the same, writing it in the other language (`Translate`).
        for kind in TranscriptVersionKind.rewrites where yours(kind) && (isRetry || !entry.hasVersion(kind)) {
            actions.append(action(kind))
        }
        let runningTitle = running.map(\.progressTitle)
        return VersionsMenu(isRetry: isRetry, title: title(for: entry), versions: versions, actions: actions,
                            runningTitle: runningTitle)
    }

    /// `title` without making the rest of the menu.
    static func title(for entry: TranscriptEntry) -> String {
        entry.status == .success ? "Versions" : "Retry With"
    }
}

/// What files dropped on Home (`ImportedAudio`) can be made into, as the dialog that asks offers it: a transcript,
/// Polish or Translate (`Mode`, its picker), each with every model, one row each. The rows follow Your models
/// (`ModelLineup.order`) with the main model lifted to the top, the same models in every mode, so the list doesn't
/// move when the picker does. Each row says why it can't run right now, as the Versions menu's actions do: GigaAM
/// can't Polish or Translate (it takes no prompt), Gemini can't take more than one request holds of the longest file
/// (`seconds`), and a model not downloaded or without its key can't run at all.
struct ImportChoices: Equatable {
    /// What the dialog's picker makes of the files.
    enum Mode: CaseIterable, Hashable, Identifiable, Sendable {
        case transcribe, polish, translate

        var id: Self { self }

        var title: String {
            switch self {
            case .transcribe: "Transcribe"
            case .polish: "Polish"
            case .translate: "Translate"
            }
        }

        /// What `model` makes in this mode: its transcript (GigaAM's v3), or Gemini's Polish or Translate (`Polish`,
        /// `Translate`). nil for GigaAM's Polish and Translate: it writes down what it hears, and takes no prompt.
        func kind(by model: ModelChoice) -> TranscriptVersionKind? {
            switch self {
            case .transcribe: .transcript(by: model.engine)
            case .polish: model.isGemini ? .polish(by: model.engine) : nil
            case .translate: model.isGemini ? .translation(polished: false, by: model.engine) : nil
            }
        }
    }

    /// A model in one mode: what clicking it makes, or why it can't.
    struct Row: Equatable, Identifiable {
        var model: ModelChoice
        /// nil where the model can't make the mode's kind at all (GigaAM's Polish): `blocker` says why.
        var kind: TranscriptVersionKind?
        var blocker: VersionsMenu.Blocker?

        var id: ModelChoice { model }
        var isEnabled: Bool { kind != nil && blocker == nil }
        /// "Not downloaded", "Polish works on Gemini only"; nil when it can run.
        var reason: String? { blocker?.label }
    }

    /// The models in the dialog's order: the main one, then the others as Your models lists them.
    private(set) var models: [ModelChoice]
    private var rowsByMode: [Mode: [Row]]

    /// Nothing to offer: before the Hub sets up how `FileImport` asks.
    static let none = ImportChoices(models: [], rowsByMode: [:])

    /// `lineup`: the user's order and main model. `seconds`: the longest file's length. `readiness`: what can make each
    /// kind, its engine's (GigaAM not downloaded says so: the dialog offers no download).
    static func make(lineup: ModelLineup, seconds: TimeInterval = 0,
                     readiness: (TranscriptVersionKind) -> EngineReadiness) -> ImportChoices {
        let models = [lineup.main] + lineup.order.filter { $0 != lineup.main }
        var rowsByMode: [Mode: [Row]] = [:]
        for mode in Mode.allCases {
            rowsByMode[mode] = models.map { model in
                guard let kind = mode.kind(by: model) else {
                    return Row(model: model, kind: nil, blocker: .geminiOnly(mode.title))
                }
                let blocker = VersionsMenu.Blocker.length(seconds, for: kind)
                    ?? readiness(kind).unavailableReason.map(VersionsMenu.Blocker.engine)
                return Row(model: model, kind: kind, blocker: blocker)
            }
        }
        return ImportChoices(models: models, rowsByMode: rowsByMode)
    }

    /// One row per model, in `models` order.
    func rows(_ mode: Mode) -> [Row] { rowsByMode[mode] ?? [] }

    /// What Return starts in `mode`: the main model's row when it can run, else the first after it that can.
    func defaultRow(_ mode: Mode) -> Row? { rows(mode).first(where: \.isEnabled) }

    /// Something in some mode can run: the dialog is worth showing.
    var canRun: Bool { Mode.allCases.contains { defaultRow($0) != nil } }

    /// Why the main model can't transcribe the files: what Home says when nothing can run.
    var mainBlocker: VersionsMenu.Blocker? { rows(.transcribe).first?.blocker }

    /// Gemini's rows are off for the length of the longest file: the message says how much it takes.
    var isTooLongForGemini: Bool {
        Mode.allCases.contains { rows($0).contains { $0.blocker == .tooLongForGemini } }
    }

    /// "Transcribe “Standup.m4a”?", "Transcribe 3 files?".
    static func title(fileNames: [String]) -> String {
        fileNames.count == 1 ? "Transcribe “\(fileNames[0])”?" : "Transcribe \(fileNames.count) files?"
    }

    /// How long the files are together (`seconds`), and where the transcript goes; with Gemini's rows off for the
    /// length, how much Gemini takes.
    func message(seconds: TimeInterval) -> String {
        var message = "\(Fmt.duration(seconds)) of audio. The transcript shows up in your history, marked with the file’s name."
        if isTooLongForGemini {
            let limit = Int(CloudAudio.maxChatSeconds())
            message += " Gemini isn’t offered: it takes at most \(limit / 3600) h \(limit % 3600 / 60) min of audio."
                + " GigaAM takes any length."
        }
        return message
    }
}

/// What a failed row says on hover.
enum HistoryRowText {
    static let modelAnswerTooltipLimit = 500

    /// "Model’s answer: <message></message>": what a cloud model answered when it heard no speech in the recording
    /// (`TranscriptEntry.modelAnswer`), as it came, cut short past `modelAnswerTooltipLimit` characters. nil without one.
    static func modelAnswerTooltip(_ answer: String?) -> String? {
        guard let answer else { return nil }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = text.isEmpty ? "nothing at all"
            : text.count > modelAnswerTooltipLimit ? String(text.prefix(modelAnswerTooltipLimit - 1)) + "…" : text
        return "Model’s answer: \(shown)"
    }
}

/// A History transcript's facts, for the tooltip on its engine badge and the version items of its Versions menu:
/// which model and provider made it, how hard it thought, its tokens, cost and timing. Lines with nothing known are
/// left out, so a local transcript says little and an old one only what older builds recorded.
enum VersionDetails {
    /// "Gemini 3.8 Flash · Google AI Studio", "Reasoning: Low", "Tokens: 330 in (314 audio) · 72 out · 540 thinking",
    /// "Cost: $0.0021", "Took 2.6 s · model 2.2 s", "System prompt: none".
    static func lines(for version: TranscriptVersion) -> [String] {
        let m = version.metadata
        var lines: [String] = []
        lines.append(version.kind.displayName)
        var source: [String] = []
        if let model = m.modelID, !model.isEmpty { source.append(model) }
        if let provider = m.provider, !provider.isEmpty { source.append("via \(provider)") }
        if !source.isEmpty { lines.append(source.joined(separator: " ")) }
        if let effort = m.reasoningEffort { lines.append("Reasoning: \(effort.title)") }
        if let tokens = m.usage.flatMap(tokenLine) { lines.append("Tokens: \(tokens)") }
        if let cost = m.costUSD, cost > 0 { lines.append("Cost: \(Fmt.usd(cost))") }
        if let time = timeLine(m) { lines.append(time) }
        if let seconds = m.audioSeconds, seconds > 0 { lines.append("Audio billed: \(Fmt.seconds(seconds))") }
        if let used = m.usedSystemPrompt { lines.append(used ? "System prompt: yes" : "System prompt: none") }
        if let reason = m.finishReason, !reason.isEmpty, reason != "stop" { lines.append("Finished: \(reason)") }
        return lines
    }

    /// The tooltip: `lines` one per line.
    static func tooltip(for version: TranscriptVersion) -> String {
        lines(for: version).joined(separator: "\n")
    }

    /// "330 in (314 audio) · 72 out · 540 thinking"; nil when nothing was counted.
    static func tokenLine(_ usage: TokenUsage) -> String? {
        var parts: [String] = []
        if let prompt = usage.promptTokens {
            let audio = usage.audioTokens.flatMap { $0 > 0 ? " (\(Fmt.tokens($0)) audio)" : nil } ?? ""
            parts.append("\(Fmt.tokens(prompt)) in\(audio)")
        }
        if let output = usage.outputTokens { parts.append("\(Fmt.tokens(output)) out") }
        if let reasoning = usage.reasoningTokens, reasoning > 0 { parts.append("\(Fmt.tokens(reasoning)) thinking") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "Took 76 s · first word 3.1 s · model 70 s": the wall clock on this Mac, then what only the server or a
    /// stream can tell. OpenRouter's `latency` stays out: what it measures is unverified.
    private static func timeLine(_ m: TranscriptMetadata) -> String? {
        var parts: [String] = []
        if let time = m.processingTime { parts.append("Took \(Fmt.seconds(time))") }
        if let ttft = m.timeToFirstToken { parts.append("first word \(Fmt.seconds(ttft))") }
        if let generation = m.generationTime { parts.append("model \(Fmt.seconds(generation))") }
        guard !parts.isEmpty else { return nil }
        var line = parts.joined(separator: " · ")
        if m.processingTime == nil { line = line.prefix(1).uppercased() + line.dropFirst() }
        return line
    }
}

/// A model's name and status in a line: the sidebar footer chip for the main model ("GigaAM v3 · Ready",
/// "Gemini Flash · Needs key"), and each model's status on the Models page.
struct EngineSummary: Equatable {
    var name: String
    var status: String
    var tone: StatusTone

    /// `choice` by `ModelChoice.compactName`: its engine's status. `localState` and `localError` are GigaAM's.
    static func make(choice: ModelChoice, localState: LocalModelState, keyStatus: KeyStatus,
                     localError: AppError? = nil, provider: CloudProvider? = nil) -> EngineSummary {
        var summary = make(engine: choice.engine, localState: localState, keyStatus: keyStatus,
                           localError: localError, provider: provider)
        summary.name = choice.compactName
        return summary
    }

    /// `provider`: where `engine`'s requests go; the custom endpoint with no key is one not set up ("Needs endpoint").
    static func make(engine: EngineID, localState: LocalModelState, keyStatus: KeyStatus,
                     localError: AppError? = nil, provider: CloudProvider? = nil) -> EngineSummary {
        let name = engine.shortName
        if engine.isLocal {
            switch localState {
            case .ready, .installed: return EngineSummary(name: name, status: "Ready", tone: .positive)
            case .downloading(let p): return EngineSummary(name: name, status: "Downloading \(p.percent)%", tone: .progress)
            case .preparing: return EngineSummary(name: name, status: "Loading model…", tone: .progress)
            case .notInstalled: return EngineSummary(name: name, status: "Not downloaded", tone: .negative)
            case .failed: return EngineSummary(name: name, status: ModelFailure(localError).label, tone: .negative)
            }
        }
        switch keyStatus {
        case .valid(let info) where info.label == VertexProxy.label:
            return EngineSummary(name: name, status: "Ready · \(VertexProxy.label)", tone: .positive)
        case .valid: return EngineSummary(name: name, status: "Ready", tone: .positive)
        case .missing where provider == .vertexProxy:
            return EngineSummary(name: name, status: "Needs endpoint", tone: .warning)
        case .checking, .missing, .invalid, .noCredit, .offline, .failed:
            // The key's own status, in the key's own words and color (`ModelStatusText`), shortened for offline.
            let (text, tone) = ModelStatusText.describe(keyStatus)
            return EngineSummary(name: name, status: keyStatus == .offline ? "Offline" : text, tone: tone)
        }
    }
}

// MARK: - Switch model

/// What the Models page says above the lineup: the Switch model shortcut steps through the models switched on, from
/// the main model, for one dictation at a time.
enum SwitchModelLine {
    enum Status: Equatable {
        /// The shortcut steps through the cycle.
        case ready(Shortcut)
        /// Only the main model takes part: the shortcut isn't intercepted, even while dictating.
        case alone(Shortcut?)
        /// Switch model has no shortcut, so nothing switches.
        case unbound
    }

    static func status(binding: Shortcut?, lineup: ModelLineup) -> Status {
        guard lineup.cycle.count > 1 else { return .alone(binding) }
        guard let binding, !binding.isEmpty else { return .unbound }
        return .ready(binding)
    }

    /// The line as one sentence, with the user's own binding: the accessibility label of the one with key caps, and
    /// the whole line otherwise. `blocked`: the steps that can't run now (a missing key, a model not downloaded),
    /// which Switch model skips and the line dims.
    static func explanation(_ status: Status, lineup: ModelLineup, blocked: [ModelChoice] = []) -> String {
        switch status {
        case .ready(let binding):
            let names = lineup.cycle.map(\.shortName)
            let rest = names.dropFirst()
            let then = rest.count > 1 ? rest.dropLast().joined(separator: ", ") + ", then " + (rest.last ?? "")
                : rest.first ?? ""
            let sentence = "Press \(binding.spokenDescription) while dictating to step from \(names.first ?? "") to \(then)."
            let skipped = ModelChoice.sentenceList(lineup.steps.filter(blocked.contains))
            guard !skipped.names.isEmpty else { return sentence }
            return sentence + " \(skipped.names) \(skipped.isPlural ? "aren’t" : "isn’t") ready yet."
        case .alone(let binding?) where !binding.isEmpty:
            return "Switch on another model to reach it with \(binding.compactDescription) while dictating."
        case .alone:
            return "Switch on another model and give Switch model a shortcut to use it while dictating."
        case .unbound:
            return "Switch model has no shortcut yet. Set one to switch models while dictating."
        }
    }
}

// MARK: - Attention cards

struct AttentionItem: Identifiable, Equatable {
    enum Tone: Equatable { case error, warning, progress }

    enum Action: Equatable {
        case requestMicrophone
        case requestAccessibility
        case openPane(SettingsPane)
        case download(EngineID)
        case openModels
        /// API Keys, with the key in focus.
        case openKey(KeyFocus)
        case openURL(URL)
    }

    var id: String
    var tone: Tone
    var symbol: String
    var title: String
    var body: String
    var actionTitle: String?
    var action: Action?
    /// Shows a thin progress bar (model download).
    var progress: Double?
    /// Shows an indeterminate shimmer (first-time optimizing).
    var isIndeterminate = false
}

enum HubAttention {
    struct Input: Equatable {
        var microphone: PermissionState
        var accessibility: PermissionState
        var accessibilityLikelyStale: Bool
        var fnKeyUsage: FnKeyUsage
        var pushToTalkUsesFn: Bool
        /// The main model's engine.
        var engine: EngineID
        var localState: LocalModelState
        var keyStatus: KeyStatus
        /// The error ModelStore kept for a failed local model.
        var localError: AppError? = nil
        /// Who `keyStatus` is for: the user's endpoint while it takes the main model's (Gemini's) requests.
        var provider: CloudProvider = .openRouter
        /// The shortcut's event tap has stayed down (it can while Accessibility still reads as granted).
        var shortcutUnavailable = false
    }

    /// Most blocking first: microphone, accessibility, the selected model or key, then the fn key setting.
    static func items(_ input: Input) -> [AttentionItem] {
        var items: [AttentionItem] = []

        switch input.microphone {
        case .granted:
            break
        case .denied:
            items.append(AttentionItem(
                id: "microphone", tone: .error, symbol: "mic.slash.fill", title: "\(Brand.name) can’t hear you",
                body: "Microphone access is off. Turn it on in System Settings.",
                actionTitle: "Open Settings", action: .openPane(.microphone)))
        case .notDetermined:
            items.append(AttentionItem(
                id: "microphone", tone: .warning, symbol: "mic.fill", title: "\(Brand.name) needs your microphone",
                body: "Allow access so \(Brand.name) can hear you while you hold the key.",
                actionTitle: "Allow", action: .requestMicrophone))
        }

        // Without Accessibility there is no event tap: the shortcut does nothing, not just the paste.
        let shortcut = input.pushToTalkUsesFn ? "fn" : "your shortcut"
        if input.accessibility != .granted {
            if input.accessibilityLikelyStale {
                items.append(AttentionItem(
                    id: "accessibility", tone: .error, symbol: "accessibility", title: "macOS needs to trust \(Brand.name) again",
                    body: "\(Brand.name) was updated, so \(shortcut) does nothing yet. Remove it from Accessibility, then add it back.",
                    actionTitle: "Open Settings", action: .openPane(.accessibility)))
            } else {
                items.append(AttentionItem(
                    id: "accessibility", tone: .error, symbol: "accessibility", title: "\(Brand.name) can’t hear your shortcut",
                    body: "Turn on Accessibility so \(shortcut) works and text pastes where you type.",
                    actionTitle: "Fix", action: .requestAccessibility))
            }
        } else if input.shortcutUnavailable {
            items.append(AttentionItem(
                id: "accessibility", tone: .error, symbol: "keyboard", title: "\(Brand.name) can’t hear your shortcut",
                body: "macOS stopped sending key presses to \(Brand.name). Turn \(Brand.name) off and on again in Accessibility.",
                actionTitle: "Open Settings", action: .openPane(.accessibility)))
        }

        let name = input.engine.displayName
        if input.engine.isLocal {
            switch input.localState {
            case .ready, .installed:
                break
            case .notInstalled:
                let size = input.engine.approxDownloadBytes.map { " (\(Fmt.bytes($0)))" } ?? ""
                items.append(AttentionItem(
                    id: "model", tone: .error, symbol: "arrow.down.circle", title: "\(name) isn’t downloaded yet",
                    body: "Download it\(size) to start dictating, or pick another model.",
                    actionTitle: "Download", action: .download(input.engine)))
            case .downloading(let progress):
                let eta = progress.secondsRemaining.map { sentence(Fmt.eta($0)) }
                items.append(AttentionItem(
                    id: "model", tone: .progress, symbol: "arrow.down.circle", title: "\(name) is downloading · \(progress.percent)%",
                    body: eta ?? "You can dictate as soon as it’s ready.",
                    actionTitle: "View", action: .openModels, progress: progress.fraction))
            case .preparing:
                items.append(AttentionItem(
                    id: "model", tone: .progress, symbol: "cpu", title: "Getting \(input.engine.shortName) ready",
                    body: "Loading the model into memory. After installing it or updating macOS, this takes about half a minute.",
                    actionTitle: "View", action: .openModels, isIndeterminate: true))
            case .failed(let message):
                let title = switch ModelFailure(input.localError) {
                case .load: "Couldn’t load \(name)"
                case .notPublished: "\(name) isn’t published yet"
                case .download, .disk: "\(name) didn’t finish downloading"
                }
                items.append(AttentionItem(
                    id: "model", tone: .error, symbol: "exclamationmark.triangle.fill", title: title,
                    body: message.isEmpty ? "Something went wrong. Try again." : message,
                    actionTitle: "Retry", action: .download(input.engine)))
            }
        }
        if !input.engine.isLocal {
            // Same naming as the OpenRouter notices: "Gemini" for either Gemini model.
            let service = "Gemini"
            switch input.keyStatus {
            case .valid, .checking, .offline, .failed:
                break
            case .missing where input.provider == .vertexProxy:
                items.append(AttentionItem(
                    id: "key", tone: .error, symbol: "server.rack", title: "Set up your endpoint",
                    body: "Your endpoint is the provider, but it has no base URL or API key yet. "
                        + "\(input.engine.shortName) can’t transcribe until it does.",
                    actionTitle: "Set Up", action: .openKey(.endpoint)))
            case .missing:
                items.append(AttentionItem(
                    id: "key", tone: .error, symbol: "key.fill", title: "Add your OpenRouter key",
                    body: "\(input.engine.shortName) needs a key to transcribe.",
                    actionTitle: "Add Key", action: .openKey(.openRouter)))
            case .invalid where input.provider == .vertexProxy, .noCredit where input.provider == .vertexProxy:
                items.append(proxyItem(input.keyStatus))
            case .invalid, .noCredit:
                items.append(keyItem(input.keyStatus, service: service))
            }
        }

        if input.pushToTalkUsesFn, case .other(let feature) = input.fnKeyUsage {
            items.append(AttentionItem(
                id: "fnKey", tone: .warning, symbol: "globe", title: "The fn key opens \(feature)",
                body: "Set “Press fn key to” to “Do Nothing” so holding it only talks to \(Brand.name).",
                actionTitle: "Open Keyboard Settings", action: .openPane(.keyboard)))
        }
        return items
    }

    /// The card for a key OpenRouter rejects or that can't pay: `service` is what it keeps from working ("Gemini").
    /// Only for `.invalid` and `.noCredit`.
    private static func keyItem(_ status: KeyStatus, service: String) -> AttentionItem {
        switch status {
        case .noCredit where status.isKeyLimitReached:
            AttentionItem(
                id: "key", tone: .error, symbol: "creditcard", title: "Your OpenRouter key hit its limit",
                body: "This key has a spending limit, and it’s used up. Raise it to keep using \(service).",
                actionTitle: "Raise Limit", action: .openURL(OpenRouterLinks.keys))
        case .noCredit:
            AttentionItem(
                id: "key", tone: .error, symbol: "creditcard", title: "Out of OpenRouter credit",
                body: "Add credit to keep using \(service).",
                actionTitle: "Add Credit", action: .openURL(OpenRouterLinks.credits))
        default:
            AttentionItem(
                id: "key", tone: .error, symbol: "key.fill", title: "Your OpenRouter key stopped working",
                body: "It may be revoked or mistyped.",
                actionTitle: "Update Key", action: .openKey(.openRouter))
        }
    }

    /// The card for the user's endpoint when it rejects its key or hit its spend limit: Gemini goes through it, and
    /// the fix is in API Keys (or with the endpoint itself), never on openrouter.ai.
    private static func proxyItem(_ status: KeyStatus) -> AttentionItem {
        if case .noCredit = status {
            return AttentionItem(
                id: "key", tone: .error, symbol: "creditcard", title: "Your endpoint hit a spend limit",
                body: "Raise the limit or add credit where your endpoint is run, or switch Gemini back to "
                    + "OpenRouter in API Keys.",
                actionTitle: "Open API Keys", action: .openKey(.endpoint))
        }
        return AttentionItem(
            id: "key", tone: .error, symbol: "key.fill", title: "Your endpoint rejected the API key",
            body: "It may be revoked or mistyped. Gemini goes through your endpoint until you fix the key or "
                + "switch it off.",
            actionTitle: "Update Key", action: .openKey(.endpoint))
    }

    /// "about 30 s left" → "About 30 s left."
    static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + text.dropFirst() + "."
    }
}

// MARK: - Choices

/// General → History's "Auto-delete history": how many days a transcript and its recording stay
/// (`AppSettings.autoDeleteHistoryDays`).
enum AutoDeleteChoice {
    /// 0 = Never.
    static let days = [0, 1, 7, 30, 90]

    static func label(_ days: Int) -> String {
        switch days {
        case 0: "Never"
        case 1: "After 1 day"
        default: "After \(days) days"
        }
    }

    /// What General asks before a period that deletes `count` transcripts at once: "Delete 1,180 transcripts older
    /// than 1 day?"; for calls, "Delete 12 calls older than 7 days?". nil when it deletes none, and takes effect
    /// without asking.
    static func confirmation(count: Int, days: Int, noun: String = "transcript") -> String? {
        guard count > 0, days > 0 else { return nil }
        let things = count == 1 ? "1 \(noun)" : "\(Fmt.number(count)) \(noun)s"
        return "Delete \(things) older than \(days == 1 ? "1 day" : "\(days) days")?"
    }
}

// MARK: - Sidebar

extension HubSection {
    /// Sidebar pages, top to bottom. ⌘1…⌘N follow this order.
    static let sidebar: [HubSection] = [.home, .calls, .models, .apiKeys, .shortcuts, .dictionary, .readAloud,
                                         .microphone, .general]
    /// The pages above the sidebar's Settings section: what the app made, rather than how it's set up.
    static let sidebarTop: [HubSection] = [.home, .calls]

    /// The digit of the ⌘-shortcut that opens this page ("1" for Home), or nil when it has no sidebar item.
    var shortcutDigit: Character? {
        HubSection.sidebar.firstIndex(of: self).map { Character(String($0 + 1)) }
    }

    /// The sidebar item that reads as selected on this page: itself, General for Software Update, Calls for a call.
    var sidebarItem: HubSection {
        switch self {
        case .softwareUpdate: .general
        case .callDetail: .calls
        case .home, .calls, .models, .apiKeys, .shortcuts, .dictionary, .readAloud, .microphone, .general: self
        }
    }

    /// The page a click on the sidebar's `item` opens from this one: the item's own, even when it already reads as
    /// selected (General from Software Update goes back to General); nil when it's the page showing.
    func pageOpened(byClicking item: HubSection) -> HubSection? {
        item == self ? nil : item
    }
}

