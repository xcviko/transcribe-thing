import Foundation
import Testing
@testable import TranscribeThing

/// Dictionary suggestions: which dictations a check reads, which names come up often enough to suggest, how often it runs,
/// and what Add and Skip do.
@MainActor
@Suite(.serialized) struct DictionarySuggestionsTests {
    static let now = Date(timeIntervalSince1970: 1_797_400_000)
    static let day: TimeInterval = 86_400

    static func entry(_ text: String, engine: EngineID = .geminiFlash, hoursAgo: Double,
                      gigaam: String? = nil, imported: Bool = false) -> TranscriptEntry {
        let created = now.addingTimeInterval(-hoursAgo * 3600)
        var versions = [TranscriptVersion(text: text, engine: engine, createdAt: created)]
        if let gigaam { versions.insert(TranscriptVersion(text: gigaam, engine: .gigaam, createdAt: created), at: 0) }
        return TranscriptEntry(createdAt: created, engine: engine, audioDuration: 4, voicedSeconds: 3,
                               importedFrom: imported ? "talk.m4a" : nil, versions: versions,
                               current: .transcript(by: engine))
    }

    /// Gemini's dictations, newest first, the older ones to compare with; GigaAM's and files left out.
    @Test func aCheckReadsTheGeminiDictations() {
        let entries = [
            Self.entry("новое на гемини", hoursAgo: 1),
            Self.entry("на гигааме", engine: .gigaam, hoursAgo: 2),
            Self.entry("файл", hoursAgo: 3, imported: true),
            Self.entry("старое", hoursAgo: 30),
        ]
        #expect(DictionarySuggestions.dictations(in: entries).map(\.text) == ["новое на гемини", "старое"])
    }

    /// A recording other Geminis wrote down too is read as each did: they spell names their own way.
    @Test func everyGeminisTranscriptIsRead() {
        let entry = TranscriptEntry(createdAt: Self.now, engine: .geminiFlash, audioDuration: 4, voicedSeconds: 3, versions: [
            TranscriptVersion(text: "арендуем на васте", engine: .gigaam, createdAt: Self.now),
            TranscriptVersion(text: "Арендуем на Vast", engine: .geminiNeon, createdAt: Self.now),
            TranscriptVersion(text: "Арендуем на васте", engine: .geminiFlash, createdAt: Self.now),
        ], current: .transcript(by: .geminiFlash))
        #expect(DictionarySuggestions.texts(of: entry) == ["Арендуем на васте", "Арендуем на Vast"])
        #expect(DictionarySuggestions.transcript([.init(text: "а", others: ["б", "а"], heard: "в")])
            == "<dictation>\nа\n<again>б</again>\n<heard>в</heard>\n</dictation>")
    }

    /// The model sees each dictation with what GigaAM heard in it, oldest first, and no more than it can take.
    @Test func theTranscriptPairsGeminiWithGigaAM() {
        let text = DictionarySuggestions.transcript([
            .init(text: "второе", heard: "втарое"),
            .init(text: "первое", heard: nil),
        ])
        #expect(text == "<dictation>\nпервое\n</dictation>\n<dictation>\nвторое\n<heard>втарое</heard>\n</dictation>")
        let long = Array(repeating: DictionarySuggestions.Dictation(text: String(repeating: "а", count: 10_000)),
                         count: 20)
        #expect(DictionarySuggestions.transcript(long).count <= DictionarySuggestions.maxCharacters)
    }

    /// The answer's JSON, wherever it is in the answer: names, and questions with their spellings.
    @Test func theAnswerIsRead() {
        let found = DictionarySuggestions.parse("""
        Here you go:
        ```json
        {"words":[{"word":"Norvik Studio","written":["норвик студио"," "],"about":"A client"},{"word":"  ","about":"empty"}],
         "questions":[{"written":["калс тинг"],"about":"A project.","options":["calls-thing","Calls Thing"]},
                      {"written":["ревью"],"options":[]}]}
        ```
        """)
        #expect(found == [
            .init(word: "Norvik Studio", written: ["норвик студио"], about: "A client"),
            .init(kind: .question, word: "calls-thing", written: ["калс тинг"], options: ["calls-thing", "Calls Thing"],
                  about: "A project."),
        ])
        #expect(DictionarySuggestions.parse("No JSON here").isEmpty)
    }

    private static func said(_ texts: [String], from first: Int = 0) -> [(id: String, date: Date, texts: [String])] {
        texts.enumerated().map { (id: "d\(first + $0.offset)", date: now, texts: [$0.element]) }
    }

    private static let norvik = DictionarySuggestions.Found(
        word: "Norvik Studio", written: ["норвик студио", "Норвек Studio"], about: "A client's design studio")

    /// Once or four times isn't enough; the fifth dictation is, whichever check it comes in.
    @Test func aNameIsSuggestedOnlyAfterFiveDictations() throws {
        let first = DictionarySuggestions.tally([Self.norvik], watched: [], in: Self.said([
            "Пишу в норвик студио, норвик студио молчит.", "Norvik Studio ответили.", "Про погоду.", "Норвек Studio просит счёт.",
        ]), now: Self.now)
        #expect(first.count == 1 && first[0].seen.count == 3 && !first[0].isReady, "said twice in a dictation counts once")
        let again = DictionarySuggestions.tally([], watched: first, in: Self.said(["", "Norvik Studio ответили."]),
                                                now: Self.now)
        #expect(again == first, "a dictation read again isn't counted again")
        let second = DictionarySuggestions.tally([], watched: again,
                                                 in: Self.said(["норвик студио тут", "Norvik Studio там"], from: 10), now: Self.now)
        #expect(second[0].seen.count == 5 && second[0].isReady, "counted without the model naming it again")
        let suggestion = DictionarySuggestions.suggestion(second[0])
        #expect(suggestion.word == "Norvik Studio" && suggestion.dictations == 5)
        #expect(suggestion.why == "A client's design studio. You said it in 5 dictations, and Gemini wrote "
            + "«Norvik Studio» twice, «норвик студио» twice and «Норвек Studio» once.")
    }

    /// Capitals are fine with the user, and one slip in many isn't worth a place in the dictionary.
    @Test func aNameGeminiGetsRightIsLeftOut() {
        let capitals = DictionarySuggestions.tally([.init(word: "Norvik", written: ["norvik", "Norvik"])], watched: [],
                                                   in: Self.said(Array(repeating: "norvik и Norvik", count: 9)), now: Self.now)
        #expect(capitals.isEmpty)
        let once = DictionarySuggestions.tally([Self.norvik], watched: [],
                                               in: Self.said(["норвик студио"] + Array(repeating: "Norvik Studio", count: 8)),
                                               now: Self.now)
        #expect(once[0].seen.count == 9 && once[0].misspelled == 1 && !once[0].isReady)
        let madeUp = DictionarySuggestions.tally([.init(word: "Vast.ai", written: ["Васт"])], watched: [],
                                                 in: Self.said(["арендую на васте"]), now: Self.now)
        #expect(madeUp.isEmpty, "a spelling that isn't in the dictations counts for nothing")
    }

    /// Found again under another spelling, it's the same name; a question it can place later becomes one.
    @Test func theSameNameIsCountedTogether() {
        let question = DictionarySuggestions.Found(kind: .question, word: "Norwick", written: ["норвик студио"],
                                                   options: ["Norwick", "Norvik"])
        let asked = DictionarySuggestions.tally([question], watched: [], in: Self.said(["норвик студио"]), now: Self.now)
        #expect(asked.map(\.kind) == [.question])
        let placed = DictionarySuggestions.tally([Self.norvik], watched: asked, in: Self.said(["Норвек Studio"], from: 5),
                                                 now: Self.now)
        #expect(placed.count == 1 && placed[0].kind == .word && placed[0].word == "Norvik Studio")
        #expect(placed[0].seen.count == 2 && placed[0].options.isEmpty)
        #expect(DictionarySuggestions.prompt(watched: placed).contains("Norvik Studio | Норвек Studio | норвик студио"))
        #expect(DictionarySuggestions.prompt(watched: []) == DictionarySuggestions.prompt)
        let later = Self.now.addingTimeInterval(Double(DictionarySuggestions.watchDays + 1) * Self.day)
        #expect(DictionarySuggestions.tally([], watched: placed, in: [], now: later).isEmpty, "not said for months")
    }

    /// Nothing already in the dictionary, already waiting or skipped before comes again, nor a spelling it can't take.
    @Test func onlyWhatsNewComes() {
        var dictionary = UserDictionary()
        dictionary.add("Figma")
        let found = ["figma", "Telemost", "GigaAM", "<b>", "Neon", "neon"].map {
            DictionarySuggestion(kind: .word, word: $0, why: "", written: ["x"])
        }
        let pending = [DictionarySuggestion(kind: .word, word: "Telemost", why: "")]
        let fresh = DictionarySuggestions.fresh(found, dictionary: dictionary, pending: pending, skipped: ["gigaam"])
        #expect(fresh.map(\.word) == ["Neon"])
    }

    /// Checks run every day or every week, never longer than History keeps dictations.
    @Test func periodsFollowHistory() {
        #expect(DictionarySuggestions.periods(historyDays: 0) == [1, 7])
        #expect(DictionarySuggestions.periods(historyDays: 1) == [1])
        #expect(DictionarySuggestions.periods(historyDays: 7) == [1, 7])
        let settings = AppSettings.inMemory()
        settings.dictionaryCheckDays = 7
        settings.autoDeleteHistoryDays = 1
        let suggestions = DictionarySuggestions(settings: settings, history: .preview(entries: []), fileURL: nil)
        #expect(suggestions.periodDays == 1)
    }

    /// The first check comes a period after suggestions were first on, the next a period after it. A name waits, on disk
    /// too, until it came up in five dictations, though History has forgotten the first ones by then.
    @Test func checksComeWhenDue() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("suggestions-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let settings = AppSettings.inMemory()
        settings.autoDeleteHistoryDays = 0
        let old = (0..<3).map { Self.entry("норвик студио пишет", hoursAgo: 30 + Double($0), gigaam: "норвикстудио") }
        let suggestions = DictionarySuggestions(settings: settings, history: .preview(entries: old), fileURL: file)
        var clock = Self.now.addingTimeInterval(-2 * Self.day)
        suggestions.now = { clock }
        var asked: [(text: String, prompt: String)] = []
        let answer = #"{"words":[{"word":"Norvik Studio","written":["норвик студио"],"about":"A client."}]}"#
        suggestions.ask = { text, prompt, engine, effort in
            asked.append((text, prompt))
            #expect(engine == .geminiNeon && effort == .high)
            return (answer, 0.12)
        }
        suggestions.checkIfDue()
        #expect(asked.isEmpty, "the first check waits a period")
        clock = Self.now.addingTimeInterval(-Self.day + 60)
        suggestions.checkIfDue()
        try await waitUntil { !suggestions.isChecking && suggestions.state.lastCheck != nil }
        #expect(asked.count == 1 && asked[0].text.contains("<heard>норвикстудио</heard>"))
        #expect(!asked[0].prompt.contains("<found_before>"))
        #expect(suggestions.pending.isEmpty && suggestions.state.watched?.map(\.word) == ["Norvik Studio"])
        #expect(suggestions.state.lastCheck?.costUSD == 0.12 && suggestions.state.lastCheck?.secondOpinions == 3)
        clock = Self.now
        suggestions.checkIfDue()
        #expect(asked.count == 1, "not before a day has passed")
        clock = Self.now.addingTimeInterval(2 * Self.day)
        suggestions.checkIfDue()
        try await waitUntil { !suggestions.isChecking && suggestions.state.lastCheck?.date == clock }
        #expect(asked.count == 1, "nothing new was dictated, so nothing is asked")
        #expect(suggestions.state.watched?.map(\.word) == ["Norvik Studio"])

        let new = (0..<2).map { Self.entry("счёт для норвик студио", hoursAgo: -50 - Double($0)) }
        let next = DictionarySuggestions(settings: settings, history: .preview(entries: new), fileURL: file)
        next.now = { Self.now.addingTimeInterval(4 * Self.day) }
        next.ask = { text, prompt, _, _ in
            asked.append((text, prompt))
            return (answer, nil)
        }
        next.checkIfDue()
        try await waitUntil { !next.isChecking && next.state.lastCheck?.date == next.now() }
        #expect(asked.count == 2 && asked[1].prompt.contains("<found_before>\nNorvik Studio | норвик студио\n"))
        #expect(next.pending.map(\.word) == ["Norvik Studio"] && next.pending[0].dictations == 5)
        #expect(next.state.watched == [] && next.state.lastCheck?.found == 1)
    }

    /// Suggestions from before a name had to come up again and again are gone at once, and what was skipped stays skipped.
    @Test func suggestionsByTheOldRuleGo() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("suggestions-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(#"{"pending":[{"id":"\#(UUID())","kind":"word","word":"Discord","options":[],"why":"once","written":["Дискорд"]}],"skipped":["figma"]}"#.utf8)
            .write(to: file)
        let suggestions = DictionarySuggestions(settings: .inMemory(), history: .preview(entries: []), fileURL: file)
        #expect(suggestions.pending.isEmpty && suggestions.state.skipped == ["figma"])
    }

    /// A name added by hand or skipped meanwhile is neither suggested nor watched.
    @Test func aNameAddedByHandIsntWatched() async throws {
        let settings = AppSettings.inMemory()
        _ = settings.dictionary.add("Norvik Studio")
        let entries = (0..<6).map { Self.entry("норвик студио и Альтава", hoursAgo: Double($0) + 1) }
        let state = DictionarySuggestionsState(skipped: ["altava"])
        let suggestions = DictionarySuggestions.preview(state, settings: settings, history: .preview(entries: entries))
        suggestions.now = { Self.now }
        suggestions.ask = { _, _, _, _ in
            (#"{"words":[{"word":"Norvik Studio","written":["норвик студио"]},{"word":"Altava","written":["Альтава"]}]}"#, nil)
        }
        suggestions.check()
        try await waitUntil { !suggestions.isChecking && suggestions.state.lastCheck != nil }
        #expect(suggestions.pending.isEmpty && suggestions.state.watched == [])
    }

    /// Off, nothing runs.
    @Test func offMeansNoChecks() {
        let settings = AppSettings.inMemory()
        settings.suggestsDictionaryWords = false
        let suggestions = DictionarySuggestions(settings: settings, history: .preview(entries: []), fileURL: nil)
        var asked = false
        suggestions.ask = { _, _, _, _ in asked = true; return ("{}", nil) }
        suggestions.now = { Self.now.addingTimeInterval(100 * Self.day) }
        suggestions.checkIfDue()
        #expect(!asked && suggestions.nextCheck == nil)
    }

    /// Add puts the word (or the spelling picked) in the dictionary; Skip keeps it from coming again; both persist.
    @Test func addAndSkip() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("suggestions-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let settings = AppSettings.inMemory()
        let state = DictionarySuggestionsState(pending: [
            DictionarySuggestion(kind: .word, word: "GigaAM", why: "", dictations: 5),
            DictionarySuggestion(kind: .question, word: "PR", heard: "пиар", options: ["PR", "pull request"], why: "",
                                 dictations: 5),
            DictionarySuggestion(kind: .word, word: "Telemost", why: "", dictations: 5),
        ])
        let data = try JSONEncoder().encode(state)
        try data.write(to: file)
        let suggestions = DictionarySuggestions(settings: settings, history: .preview(entries: []), fileURL: file)
        #expect(suggestions.pending.count == 3)
        suggestions.add(suggestions.pending[0], as: "Giga AM")
        suggestions.add(suggestions.pending[0], as: "pull request")
        suggestions.skip(suggestions.pending[0])
        #expect(settings.dictionary.words.sorted() == ["Giga AM", "pull request"])
        let reloaded = DictionarySuggestions(settings: settings, history: .preview(entries: []), fileURL: file)
        #expect(reloaded.pending.isEmpty && reloaded.state.skipped == ["telemost"])
    }
}
