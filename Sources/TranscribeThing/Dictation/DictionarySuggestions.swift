import Foundation
import Observation

/// A word a model thinks belongs in the dictionary, or a question about one it couldn't place.
struct DictionarySuggestion: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case word, question }

    var id = UUID()
    var kind: Kind
    /// The spelling to add (a word), or the likeliest one (a question: its first option).
    var word: String
    /// A question's: what was heard.
    var heard: String?
    /// A question's spellings to pick from, the likeliest first.
    var options: [String] = []
    /// Why: what it is, in how many dictations it came up, and how Gemini wrote it (`DictionarySuggestions.reason`).
    var why: String
    /// How Gemini wrote it, the right spelling too if it did.
    var written: [String]?
    /// In how many dictations it came up. nil: suggested before a name had to come up again and again, when a word Gemini
    /// spelled two ways once was enough; loading drops those.
    var dictations: Int?

    /// What a skip remembers, so it isn't suggested again: the word, or what a question heard.
    var skipKey: String { (kind == .question ? heard ?? word : word).lowercased() }
}

/// A name a check found that hasn't come up often enough to suggest. History forgets dictations after a while and a client
/// may come up once a week, so the count is kept here, from check to check.
struct DictionaryCandidate: Codable, Equatable, Sendable {
    var kind: DictionarySuggestion.Kind
    var word: String
    var options: [String] = []
    /// What it is, in the model's words.
    var about: String?
    /// The dictations it came up in (their ids), each with the ways Gemini wrote it there.
    var seen: [String: [String]] = [:]
    var lastSeen: Date

    /// Every spelling to look for in a dictation.
    var spellings: [String] { (kind == .word ? [word] : []) + Set(seen.values.joined()).sorted() }

    /// The dictations where Gemini wrote it wrong. Capitals don't count: nobody minds those.
    var misspelled: Int {
        seen.values.count { $0.contains { $0.lowercased() != word.lowercased() } }
    }

    /// Said again and again, and written wrong more than once.
    var isReady: Bool {
        seen.count >= DictionarySuggestions.minDictations && misspelled >= DictionarySuggestions.minMisspelled
    }
}

/// The last check: when, how many it found, what it cost, which model read which dictations.
struct DictionaryCheck: Codable, Equatable, Sendable {
    var date: Date
    var found: Int
    var costUSD: Double?
    var engine: EngineID
    /// The oldest dictation it read.
    var since: Date?
    /// How many dictations it read, and how many GigaAM heard again.
    var dictations: Int
    var secondOpinions: Int
}

/// What the checks keep on disk (`AppPaths.dictionarySuggestionsFile`): the suggestions waiting, what was skipped, and
/// the last check.
struct DictionarySuggestionsState: Codable, Equatable, Sendable {
    var pending: [DictionarySuggestion] = []
    var skipped: [String] = []
    /// Names that haven't come up often enough yet. Optional: a file from an older build has none.
    var watched: [DictionaryCandidate]?
    var lastCheck: DictionaryCheck?
    /// When suggestions were first on: the first check comes a period after it.
    var since: Date?
}

/// Dictionary suggestions: every day or week (never longer than History keeps dictations), once there are new ones, a
/// Gemini model reads the user's Gemini dictations and looks for names no speech model knows (a client, a project, a small
/// site), or asks about ones it couldn't place. The dictionary goes along with every dictation, so it stays short: a
/// well-known name is never suggested, however Gemini spelled it, and a rare one only once it came up in
/// `minDictations` dictations and Gemini wrote it wrong in `minMisspelled` of them. Until then it's watched
/// (`DictionaryCandidate`). The model says which names are rare; how often they came up is counted here (`tally`).
/// GigaAM's own hearing of the new ones goes along as a second opinion, only to tell what was said where Gemini guessed.
/// Nothing goes in until the user adds it on the Dictionary page; the sidebar counts what waits.
@MainActor @Observable
final class DictionarySuggestions {
    private(set) var state = DictionarySuggestionsState()
    private(set) var isChecking = false
    /// Why the last check didn't finish; nil after one that did.
    private(set) var lastError: String?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let history: HistoryStore
    @ObservationIgnored private let fileURL: URL?
    /// The model's answer to a prompt over the dictations: its text and what it cost.
    @ObservationIgnored var ask: ((String, String, EngineID, ReasoningEffort) async throws -> (text: String, cost: Double?))?
    /// GigaAM's hearing of a dictation's recording, on this Mac (`ModelStore`, behind dictations).
    @ObservationIgnored var hearAgain: ((TranscriptEntry) async -> String?)?
    /// The Gemini key can be used now.
    @ObservationIgnored var canAsk: (() -> Bool)?
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Dictations a check reads at most, the newest first, and their text at most.
    nonisolated static let maxDictations = 150
    nonisolated static let maxCharacters = 60_000
    nonisolated static let maxWords = 15
    nonisolated static let maxQuestions = 5
    /// How many dictations a name has to come up in before it's suggested, and in how many of them Gemini wrote it wrong.
    nonisolated static let minDictations = 5
    nonisolated static let minMisspelled = 2
    /// A name that hasn't come up for this many days isn't watched any more; nor are more than this many at once.
    nonisolated static let watchDays = 90
    nonisolated static let maxWatched = 100

    init(settings: AppSettings, history: HistoryStore, fileURL: URL?) {
        self.settings = settings
        self.history = history
        self.fileURL = fileURL
        load()
    }

    static func preview(_ state: DictionarySuggestionsState, settings: AppSettings,
                        history: HistoryStore) -> DictionarySuggestions {
        let suggestions = DictionarySuggestions(settings: settings, history: history, fileURL: nil)
        suggestions.state = state
        return suggestions
    }

    var pending: [DictionarySuggestion] { state.pending }

    // MARK: Periods

    /// The periods a check can run at: a day and a week, none longer than History keeps dictations.
    static func periods(historyDays: Int) -> [Int] {
        [1, 7].filter { historyDays == 0 || $0 <= historyDays }
    }

    /// The period checks run at: the one picked, or the longest History allows.
    var periodDays: Int {
        let allowed = Self.periods(historyDays: settings.autoDeleteHistoryDays)
        return allowed.contains(settings.dictionaryCheckDays) ? settings.dictionaryCheckDays : allowed.last ?? 1
    }

    /// When the next check is due; nil while suggestions are off.
    var nextCheck: Date? {
        guard settings.suggestsDictionaryWords else { return nil }
        let from = state.lastCheck?.date ?? state.since ?? now()
        return from.addingTimeInterval(Double(periodDays) * 86_400)
    }

    // MARK: Checks

    /// From the hourly maintenance: a check runs once its period is over.
    func checkIfDue() {
        guard settings.suggestsDictionaryWords else { return }
        if state.since == nil {
            state.since = now()
            save()
        }
        guard !isChecking, history.isLoaded, let next = nextCheck, now() >= next, canAsk?() ?? true else { return }
        check()
    }

    /// Check Now, or a check that's due.
    func check() {
        guard !isChecking, let ask else { return }
        isChecking = true
        lastError = nil
        let engine = settings.dictionarySuggestionEngine
        let effort = settings.dictionarySuggestionEffort
        let secondOpinion = settings.dictionarySecondOpinion
        let since = state.lastCheck?.date ?? now().addingTimeInterval(-Double(periodDays) * 86_400)
        // All that History has, not only the new ones: a name is often written another way than the last time.
        var entries = Self.dictations(in: history.entries)
        let isNew: (TranscriptEntry) -> Bool = { $0.createdAt > since }
        if !entries.contains(where: isNew) { entries = [] }
        DiagnosticLog.shared.event(.dictation, "suggestions.check", [
            "dictations": entries.count, "new": entries.filter(isNew).count, "model": engine.rawValue, "effort": effort.rawValue,
            "secondOpinion": secondOpinion])
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.isChecking = false }
            guard !entries.isEmpty else {
                self.finish(found: nil, cost: nil, engine: engine, entries: entries, heard: 0)
                return
            }
            var samples: [DictionarySuggestions.Dictation] = []
            var heard = 0
            for entry in entries {
                guard !Task.isCancelled else { return }
                var again: String?
                if secondOpinion {
                    again = entry.version(.gigaam(.v3))?.text
                    if again == nil, isNew(entry), let hearAgain = self.hearAgain { again = await hearAgain(entry) }
                    if again != nil { heard += 1 }
                }
                let texts = Self.texts(of: entry)
                samples.append(DictionarySuggestions.Dictation(text: texts.first ?? "", others: Array(texts.dropFirst()),
                                                               heard: again))
            }
            let body = Self.transcript(samples)
            do {
                let answer = try await ask(body, Self.prompt(watched: self.state.watched ?? []), engine, effort)
                guard !Task.isCancelled else { return }
                let found = Self.parse(answer.text)
                self.finish(found: found, cost: answer.cost, engine: engine, entries: entries, heard: heard)
            } catch {
                guard !Task.isCancelled else { return }
                let reason = (error as? AppError).map { $0.detail ?? $0.localizedDescription } ?? error.localizedDescription
                self.lastError = reason
                DiagnosticLog.shared.event(.dictation, "suggestions.failed", ["reason": reason])
            }
        }
    }

    /// `found` nil: nothing was read, so nothing is counted.
    private func finish(found: [Found]?, cost: Double?, engine: EngineID, entries: [TranscriptEntry], heard: Int) {
        var fresh: [DictionarySuggestion] = []
        if let found {
            let dictations = entries.map { (id: $0.id.uuidString, date: $0.createdAt, texts: Self.texts(of: $0)) }
            let known = Set(state.skipped + state.pending.map(\.skipKey) + settings.dictionary.words.map { $0.lowercased() })
            let tallied = Self.tally(found, watched: state.watched ?? [], in: dictations, now: now())
                .filter { !known.contains($0.word.lowercased()) }
            fresh = Self.fresh(tallied.filter(\.isReady).map(Self.suggestion), dictionary: settings.dictionary,
                               pending: state.pending, skipped: Set(state.skipped))
            state.pending += fresh
            state.watched = tallied.filter { !$0.isReady }
        }
        state.lastCheck = DictionaryCheck(date: now(), found: fresh.count, costUSD: cost, engine: engine,
                                          since: entries.map(\.createdAt).min(), dictations: entries.count,
                                          secondOpinions: heard)
        save()
        DiagnosticLog.shared.event(.dictation, "suggestions.finished", [
            "found": fresh.count, "watched": state.watched?.count ?? 0, "cost": cost, "dictations": entries.count,
            "secondOpinions": heard])
    }

    func cancel() {
        task?.cancel()
        task = nil
        isChecking = false
    }

    // MARK: Answers

    /// Adds `suggestion` as `spelling` (its own word, a question's option, or the user's own).
    @discardableResult
    func add(_ suggestion: DictionarySuggestion, as spelling: String? = nil) -> UserDictionary.AddResult {
        let word = (spelling ?? suggestion.word).trimmingCharacters(in: .whitespacesAndNewlines)
        let result = settings.dictionary.add(word, typed: spelling != nil && spelling != suggestion.word)
        switch result {
        case .added, .alreadyThere: remove(suggestion, skipped: false)
        case .invalid: break
        }
        return result
    }

    func skip(_ suggestion: DictionarySuggestion) {
        remove(suggestion, skipped: true)
    }

    func addAll() {
        for suggestion in state.pending { _ = settings.dictionary.add(suggestion.word) }
        state.pending = []
        save()
    }

    func skipAll() {
        state.skipped += state.pending.map(\.skipKey)
        state.pending = []
        save()
    }

    private func remove(_ suggestion: DictionarySuggestion, skipped: Bool) {
        state.pending.removeAll { $0.id == suggestion.id }
        if skipped { state.skipped.append(suggestion.skipKey) }
        save()
    }

    // MARK: Pure parts

    nonisolated struct Dictation: Equatable, Sendable {
        var text: String
        /// The same recording as other Geminis wrote it down (Transcribe Again): each spells names its own way.
        var others: [String] = []
        var heard: String?
    }

    /// The Gemini dictations, the newest first, at most `maxDictations`: what was said, not files.
    nonisolated static func dictations(in entries: [TranscriptEntry]) -> [TranscriptEntry] {
        Array(entries.filter { entry in
            entry.status == .success && entry.importedFrom == nil && !texts(of: entry).isEmpty
        }.prefix(maxDictations))
    }

    /// What Gemini heard in a recording: every transcript a Gemini made of it, the dictation's own first. Without one, its
    /// Polish or Write (a translation is another language).
    nonisolated static func texts(of entry: TranscriptEntry) -> [String] {
        let engines = [entry.engine].filter(\.isGemini) + EngineID.geminiEngines.filter { $0 != entry.engine }
        func written(_ kind: (EngineID) -> TranscriptVersionKind) -> [String] {
            engines.compactMap { entry.version(kind($0))?.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let transcripts = written { .transcription($0) }
        guard transcripts.isEmpty else { return transcripts }
        return Array((written { .polish(by: $0) } + written { .write(by: $0) }).prefix(1))
    }

    /// The dictations as the prompt reads them, newest last, cut to `maxCharacters`.
    nonisolated static func transcript(_ dictations: [Dictation]) -> String {
        var blocks: [String] = []
        var total = 0
        for dictation in dictations {
            var block = "<dictation>\n\(dictation.text)\n"
            for other in dictation.others where other != dictation.text { block += "<again>\(other)</again>\n" }
            if let heard = dictation.heard, !heard.isEmpty { block += "<heard>\(heard)</heard>\n" }
            block += "</dictation>"
            guard total + block.count <= maxCharacters else { break }
            total += block.count
            blocks.append(block)
        }
        return blocks.reversed().joined(separator: "\n")
    }

    nonisolated static let prompt = """
    I dictate by voice. Between <transcript> and </transcript> are my recent dictations as Gemini wrote them down, one per <dictation> block. Where another Gemini wrote down the same recording, its text is in <again> inside the block.

    I keep a short dictionary of names Gemini can't know; it's in <dictionary> if I have one. It goes along with everything I dictate, so only names that really need it belong there: names from my own life and work that a speech model has never met. My clients and the companies I work with, my own projects and sites, people around me, small places and services hardly anyone has heard of, names we made up.

    Find such names where Gemini wrote them wrong, or one way here and another way there.

    Leave out everything else. I don't mind how these are spelled:
    - Anything widely known: products, companies, brands, apps, sites, AI models, programming tools, games, films, famous people, cities. "Claude" and "клод", "Discord" and "дискорд", "GitLab" and "гитлаб", "iPhone" and "айфон" are all fine.
    - Ordinary words, slang, jargon, job titles, abbreviations and terms of any trade, in any language or alphabet: "QA-шники", "пул-реквест", "high effort".
    - A name that changes only in its capitals or its grammatical ending.
    - Anything already in my dictionary.

    The test: would a stranger who works in tech know this name, or find it on the first page of a search? Then leave it out. Not sure? Leave it out. Most of the time there is nothing to list, and an empty list is a good answer.

    In some blocks <heard> is what GigaAM, a weaker speech model, heard in the same recording. It's only a second opinion on what I said: it writes every foreign word by its sound in Cyrillic, so how it spells a word means nothing. Look at it only where Gemini's own text makes no sense, to work out what I meant. Never list a name because of it, and never quote it.

    When such a name of mine is clearly there but Gemini garbled it and you can't tell how it's spelled, ask: give up to three spellings I might have meant, the likeliest first. Never ask about anything else that is unclear.

    Answer with JSON only, in this shape:
    {"words":[{"word":"Norvik Studio","written":["норвик студио","Норвек Studio","Norvik Studio"],"about":"A client's design studio."}],"questions":[{"written":["калс тинг"],"options":["calls-thing","Calls Thing"],"about":"My project that records calls."}]}

    - "word": the name as it should be written: one line, at most 64 characters.
    - "written": every way Gemini wrote it, copied letter for letter from its text, the right one and other grammatical endings too if they're there. Never from <heard>.
    - "about": what it is, in English, a few words.
    - At most 15 words and 5 questions.
    """

    /// The prompt with the names found before: found again, they come back under the same spelling.
    nonisolated static func prompt(watched: [DictionaryCandidate]) -> String {
        guard !watched.isEmpty else { return prompt }
        let lines = watched.map { ([$0.word] + $0.spellings.filter { [word = $0.word] in $0 != word }).joined(separator: " | ") }
        return prompt + "\n\n" + """
        Names you found before, each with the ways Gemini wrote it. If one is in these dictations, list it again with "word" exactly as it's written first here.
        <found_before>
        \(lines.joined(separator: "\n"))
        </found_before>
        """
    }

    /// A name in a model's answer.
    nonisolated struct Found: Equatable, Sendable {
        var kind: DictionarySuggestion.Kind = .word
        /// The spelling to add; a question's likeliest one.
        var word: String
        var written: [String]
        var options: [String] = []
        var about: String?
    }

    private struct Answer: Decodable {
        struct Word: Decodable { var word: String?; var written: [String]?; var about: String? }
        struct Question: Decodable { var written: [String]?; var about: String?; var options: [String]? }
        var words: [Word]?
        var questions: [Question]?
    }

    /// The names in a model's answer: its JSON object, wherever it is in the answer; nothing when there's none.
    nonisolated static func parse(_ answer: String) -> [Found] {
        guard let open = answer.firstIndex(of: "{"), let close = answer.lastIndex(of: "}"), open < close,
              let parsed = try? JSONDecoder().decode(Answer.self, from: Data(answer[open...close].utf8))
        else { return [] }
        func trimmed(_ texts: [String]?) -> [String] {
            (texts ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let words = (parsed.words ?? []).prefix(maxWords).compactMap { word -> Found? in
            guard let text = trimmed([word.word ?? ""]).first else { return nil }
            return Found(word: text, written: trimmed(word.written), about: word.about)
        }
        let questions = (parsed.questions ?? []).prefix(maxQuestions).compactMap { question -> Found? in
            let options = trimmed(question.options), written = trimmed(question.written)
            guard let first = options.first, !written.isEmpty else { return nil }
            return Found(kind: .question, word: first, written: written, options: Array(options.prefix(3)),
                         about: question.about)
        }
        return words + questions
    }

    /// What's watched once `found` and `dictations` are counted in. A name is one with the same spelling, or with a
    /// misspelling of the same; where it came up is looked up in Gemini's own texts, not taken from the answer, and a
    /// dictation read twice counts once. One Gemini never wrote wrong isn't kept, nor one that hasn't come up for long.
    nonisolated static func tally(_ found: [Found], watched: [DictionaryCandidate],
                                  in dictations: [(id: String, date: Date, texts: [String])],
                                  now: Date) -> [DictionaryCandidate] {
        var all = watched.map { (candidate: $0, spellings: $0.spellings) }
        for name in found {
            let spellings = (name.kind == .word ? [name.word] : []) + name.written
            let keys = Set(spellings.map { $0.lowercased() })
            let index = all.firstIndex { $0.candidate.word.lowercased() == name.word.lowercased() }
                ?? all.firstIndex { $0.spellings.contains { keys.contains($0.lowercased()) } }
            guard let index else {
                all.append((DictionaryCandidate(kind: name.kind, word: name.word, options: name.options,
                                                about: name.about, lastSeen: .distantPast), spellings))
                continue
            }
            all[index].spellings += spellings
            // A question it can place now.
            if all[index].candidate.kind == .question, name.kind == .word {
                all[index].candidate.kind = .word
                all[index].candidate.word = name.word
                all[index].candidate.options = []
                all[index].candidate.about = name.about
            }
        }
        let oldest = now.addingTimeInterval(-Double(watchDays) * 86_400)
        return all.map { name, spellings in
            var name = name
            for dictation in dictations {
                let written = uses(of: spellings, in: dictation.texts).map(\.spelling)
                guard !written.isEmpty else { continue }
                name.seen[dictation.id] = written
                name.lastSeen = max(name.lastSeen, dictation.date)
            }
            return name
        }
        .filter { $0.misspelled > 0 && $0.lastSeen > oldest }
        .sorted { $0.lastSeen > $1.lastSeen }
        .prefix(maxWatched).map { $0 }
    }

    /// A name that came up often enough, as the Dictionary page shows it.
    nonisolated static func suggestion(_ name: DictionaryCandidate) -> DictionarySuggestion {
        let times = Dictionary(name.seen.values.flatMap { Set($0) }.map { ($0, 1) }, uniquingKeysWith: +)
        let uses = times.map { (spelling: $0.key, times: $0.value) }
            .sorted { ($0.times, $1.spelling) > ($1.times, $0.spelling) }
        return DictionarySuggestion(kind: name.kind, word: name.word,
                                    heard: name.kind == .question ? uses.first?.spelling : nil, options: name.options,
                                    why: reason(uses, dictations: name.seen.count, about: name.about),
                                    written: uses.map(\.spelling), dictations: name.seen.count)
    }

    /// How often Gemini wrote each of `spellings` as a word of its own, letter for letter, the most used first; those it
    /// never did are left out.
    nonisolated static func uses(of spellings: [String], in texts: [String]) -> [(spelling: String, times: Int)] {
        var seen = Set<String>()
        let isWord: (Character) -> Bool = { $0.isLetter || $0.isNumber }
        return spellings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .map { spelling in
                let times = texts.reduce(0) { total, text in
                    total + text.ranges(of: spelling).count { range in
                        let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : " "
                        let after = range.upperBound < text.endIndex ? text[range.upperBound] : " "
                        return !isWord(before) && !isWord(after)
                    }
                }
                return (spelling, times)
            }
            .filter { $0.times > 0 }
            .sorted { $0.times > $1.times }
    }

    /// "A client's design studio. You said it in 6 dictations, and Gemini wrote «норвик» 4 times and «Норвек» twice.": the
    /// spellings it used most, each counted once a dictation.
    nonisolated static func reason(_ uses: [(spelling: String, times: Int)], dictations: Int, about: String?) -> String {
        let counts = uses.prefix(4).map { use in
            "«\(use.spelling)» " + (use.times == 1 ? "once" : use.times == 2 ? "twice" : "\(use.times) times")
        }
        var about = about?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let last = about.last, !".!?".contains(last) { about += "." }
        let wrote = "You said it in \(dictations) dictations, and Gemini wrote "
            + counts.formatted(.list(type: .and).locale(Locale(identifier: "en_GB"))) + "."
        return about.isEmpty ? wrote : about + " " + wrote
    }

    /// What's new in `found`: spellings the dictionary takes, not in it already, not waiting already, never skipped.
    nonisolated static func fresh(_ found: [DictionarySuggestion], dictionary: UserDictionary,
                                  pending: [DictionarySuggestion], skipped: Set<String>) -> [DictionarySuggestion] {
        var seen = Set(pending.map(\.skipKey))
        return found.filter { suggestion in
            let key = suggestion.skipKey
            guard !skipped.contains(key), !seen.contains(key) else { return false }
            guard case .success = UserDictionary.validated(suggestion.word, typed: false) else { return false }
            if suggestion.kind == .word, dictionary.contains(suggestion.word) { return false }
            seen.insert(key)
            return true
        }
    }

    // MARK: Disk

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode(DictionarySuggestionsState.self, from: data) else { return }
        loaded.pending.removeAll { $0.dictations == nil }
        state = loaded
    }

    private func save() {
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Log.app.error("Couldn't save dictionary suggestions: \(error.localizedDescription, privacy: .public)")
        }
    }
}
