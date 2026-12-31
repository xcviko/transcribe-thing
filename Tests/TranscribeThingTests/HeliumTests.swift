import Foundation
import Testing
@testable import TranscribeThing

// Gemini Helium, Hydrogen's successor, between Hydrogen and Neon: its engine and choice, its marks, its Reasoning levels
// (the only model with Minimal) and stall timeout, Add Model and the Pasting rules it joins, its requests, and the CLI.

private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let suite = "transcribe-thing-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
}

@MainActor
private func load(_ defaults: UserDefaults) -> AppSettings {
    AppSettings(defaults: defaults, microphoneProbe: { MicrophoneMigrationProbe() })
}

private func json(_ body: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
}

private func effort(_ body: [String: Any]) -> String? {
    (body["reasoning"] as? [String: Any])?["effort"] as? String
}

// MARK: - Engine and choice

@Suite struct HeliumModelTests {
    @Test func heliumIsAGeminiOfItsOwnBetweenHydrogenAndNeon() {
        #expect(EngineID.geminiHelium.rawValue == "geminiHelium" && ModelChoice.helium.rawValue == "helium")
        #expect(EngineID.offered == [.gigaam, .geminiFlash, .geminiHydrogen, .geminiHelium, .geminiNeon, .geminiCarbon])
        #expect(EngineID.geminiEngines == [.geminiFlash, .geminiHydrogen, .geminiHelium, .geminiNeon, .geminiCarbon])
        #expect(EngineID.callModels == EngineID.geminiEngines, "calls can go to it too")
        #expect(ModelChoice.allCases == [.gigaam, .gemini, .hydrogen, .helium, .neon, .carbon])
        let helium = EngineID.geminiHelium
        #expect(helium.isGemini && helium.isCloud && !helium.isLocal && !helium.isRetired)
        #expect(helium.modelName == "Gemini Helium" && helium.displayName == "Gemini Helium")
        #expect(helium.shortName == "Gemini Helium" && helium.glyph == "He")
        #expect(helium.openRouterModelID == "google/gemini-helium" && helium.provider == "Google AI Studio")
        #expect(helium.providerLine == "Google · via OpenRouter" && helium.badges == ["Cloud"])
        #expect(helium.approxDownloadBytes == nil && LocalModel(engine: helium) == nil)
        #expect(OpenRouterClient.engine(forModel: "google/gemini-helium") == .geminiHelium)
        #expect(ModelChoice.helium.modelName == "Gemini Helium" && ModelChoice.helium.title == "Gemini Helium")
        #expect(ModelChoice.helium.shortName == "Helium")
        #expect(ModelChoice.helium.chipName == "Gemini Helium" && ModelChoice.helium.compactName == "Gemini Helium")
        #expect(ModelChoice.helium.isGemini && !ModelChoice.helium.isLocal)
        #expect(ModelChoice.sentenceList([.hydrogen, .helium, .neon]) == ("Hydrogen, Helium and Neon", true))
    }

    /// A balloon and a glyph of its own: no other model's symbol, letter or default color.
    @Test func itsMarksAreItsOwn() {
        let others = ModelChoice.allCases.filter { $0 != .helium }
        #expect(ModelChoice.helium.symbolName == "balloon.fill" && EngineID.geminiHelium.symbolName == "balloon.fill")
        #expect(!others.map(\.symbolName).contains("balloon.fill"))
        #expect(!EngineID.allCases.filter { $0 != .geminiHelium }.map(\.symbolName).contains("balloon.fill"))
        #expect(!EngineID.allCases.filter { $0 != .geminiHelium }.map(\.glyph).contains("He"))
        #expect(ModelChoice.helium.defaultColor == .teal)
        #expect(!others.map(\.defaultColor).contains(.teal))
        #expect(ModelColors.default.color(of: .geminiHelium) == .teal, "History draws it in its own color")
    }

    /// Helium is Helium wherever a job, History or a stored setting names it; Hydrogen, whose successor it is, stays
    /// Hydrogen. Polish and Translate of selected text answer as Helium too.
    @Test func choicesAndEnginesMapBothWays() {
        #expect(ModelChoice(engine: .geminiHelium) == .helium && ModelChoice.helium.engine == .geminiHelium)
        #expect(EngineID.geminiHelium.replacement == .geminiHelium)
        #expect(ModelChoice(engine: .geminiHydrogen) == .hydrogen && EngineID.geminiHydrogen.replacement == .geminiHydrogen)
        #expect(ModelChoice(stored: "helium") == .helium)
        #expect(ModelChoice.read(["gemini", "helium"]) == [.gemini, .helium])
        #expect(ModelChoice.stored([.neon, .helium, .gemini]) == ["gemini", "helium", "neon"], "declaration order")
        let selection = PolishSelectionModel.geminiHelium
        #expect(PolishSelectionModel(engine: .geminiHelium) == selection)
        #expect(PolishSelectionModel(rawValue: "geminiHelium") == selection)
        #expect(selection.engine == .geminiHelium && selection.choice == .helium && selection.modelName == "Gemini Helium")
    }

    /// History keeps Helium's versions under its name, and offers it in Transcribe With like the other Geminis.
    @Test func historyKindsNameHelium() {
        for kind in [TranscriptVersionKind.transcription(.geminiHelium), .polish(by: .geminiHelium),
                     .translation(polished: true, by: .geminiHelium)] {
            #expect(TranscriptVersionKind(rawValue: kind.rawValue) == kind, "\(kind.rawValue)")
            #expect(kind.dictationModel == .helium)
        }
        #expect(TranscriptVersionKind.polish(by: .geminiHelium).rawValue == "polish:geminiHelium")
        #expect(TranscriptVersionKind.polish(by: .geminiHelium).displayName == "Polished by Gemini Helium")
        #expect(TranscriptVersionKind.transcript(by: .geminiHelium) == .transcription(.geminiHelium))
        #expect(TranscriptVersionKind.transcripts.contains(.transcription(.geminiHelium)))
        #expect(TranscriptVersionKind.rewrites.filter { $0.engine == .geminiHelium }
                == [.polish(by: .geminiHelium), .translation(polished: false, by: .geminiHelium)])
        let selection = TranscriptVersionKind.selection(.geminiHelium)
        #expect(selection.rawValue == "selection:geminiHelium" && TranscriptVersionKind(rawValue: selection.rawValue) == selection)
        #expect(selection.engine == .geminiHelium && selection.displayName == "Selection polished by Gemini Helium")
    }

    /// Helium offers Minimal, Low, Medium and High, the only model with Minimal, never None, and thinks at Medium
    /// until picked, calls too.
    @Test func heliumAloneOffersMinimalAndThinksAtMedium() {
        #expect(EngineID.geminiHelium.reasoningEfforts == [.minimal, .low, .medium, .high])
        #expect(EngineID.allCases.filter { $0.reasoningEfforts.contains(.minimal) } == [.geminiHelium])
        #expect(!EngineID.geminiHelium.reasoningEfforts.contains(.off))
        #expect(EngineID.geminiHelium.defaultReasoningEffort == .medium)
        #expect(EngineID.geminiHelium.defaultCallReasoningEffort == .medium)
        #expect(ReasoningEfforts.default[.geminiHelium] == .medium && ReasoningEfforts.calls[.geminiHelium] == .medium)
        #expect(ReasoningEfforts.default[.geminiHydrogen] == .medium && ReasoningEfforts.default[.geminiNeon] == .low)
    }

    /// Five minutes of silence before it's a stall, as Neon and Carbon (Hydrogen keeps 2); an answer without tags is
    /// still words, as Hydrogen's.
    @Test func heliumWaitsAsNeonAndNeedsNoTags() {
        #expect(EngineID.geminiHelium.cloudTimeout == 300 && EngineID.geminiNeon.cloudTimeout == 300)
        #expect(EngineID.geminiHydrogen.cloudTimeout == 120)
        #expect(!EngineID.geminiHelium.answerNeedsTags)
        #expect(EngineID.allCases.filter(\.answerNeedsTags) == [.geminiCarbon])
    }

    /// A stored level for Helium is read, Minimal too; none leaves its Medium. Minimal is still refused for every other
    /// model, stored or set, and None for Helium.
    @Test func minimalIsKeptForHeliumAndRefusedForTheOthers() throws {
        let decode = { (raw: String) throws -> ReasoningEfforts in
            try JSONDecoder().decode(ReasoningEfforts.self, from: Data(raw.utf8))
        }
        let old = try decode(#"{"geminiCarbon":"high","geminiFlash":"low","geminiHydrogen":"high","geminiNeon":"medium"}"#)
        #expect(old[.geminiHelium] == .medium, "stored before Helium")
        #expect(old[.geminiHydrogen] == .high && old[.geminiNeon] == .medium, "the others' are their own")
        let others = EngineID.geminiEngines.filter { $0 != .geminiHelium }
        let allMinimal = try decode(
            #"{"geminiCarbon":"minimal","geminiFlash":"minimal","geminiHelium":"minimal","geminiHydrogen":"minimal","geminiNeon":"minimal"}"#)
        #expect(allMinimal[.geminiHelium] == .minimal)
        for engine in others {
            #expect(allMinimal[engine] == engine.defaultReasoningEffort, "\(engine): Minimal stored is refused")
        }
        var levels = ReasoningEfforts.default
        for engine in EngineID.geminiEngines { levels[engine] = .minimal }
        #expect(levels[.geminiHelium] == .minimal)
        for engine in others {
            #expect(levels[engine] == engine.defaultReasoningEffort, "\(engine): Minimal set is refused")
        }
        levels[.geminiHelium] = .off
        #expect(levels[.geminiHelium] == .minimal, "None isn't Helium's")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = String(decoding: try encoder.encode(levels), as: UTF8.self)
        #expect(encoded
                == #"{"geminiCarbon":"low","geminiFlash":"medium","geminiHelium":"minimal","geminiHydrogen":"medium","geminiNeon":"low"}"#)
        #expect(try decode(encoded) == levels, "Minimal reads back")
        var calls = ReasoningEfforts.calls
        calls[.geminiHelium] = .minimal
        calls[.geminiNeon] = .minimal
        #expect(calls[.geminiHelium] == .minimal && calls[.geminiNeon] == .medium, "calls' levels the same way")
    }

    /// When Helium can't answer, a dictation falls back to the models on this Mac, as from any Gemini.
    @MainActor @Test func itFallsBackToTheModelsOnThisMac() {
        #expect(DictationController.fallbackCandidates(for: .geminiHelium) == [.gigaam])
    }
}

// MARK: - Settings

@MainActor
@Suite struct HeliumSettingsTests {
    /// A fresh install leaves Helium in Add Model, between Hydrogen and Carbon: GigaAM v3 is the main model and Flash
    /// its one step. Its color and levels are there for when it's added; Calls don't offer it until then.
    @Test func aFreshInstallLeavesHeliumInAddModel() throws {
        try withDefaults { defaults in
            let settings = load(defaults)
            #expect(settings.lineup.order == [.gigaam, .gemini, .neon])
            #expect(settings.lineup.available == [.hydrogen, .helium, .carbon])
            #expect(settings.lineup.main == .gigaam && settings.lineup.cycle == [.gigaam, .gemini])
            #expect(settings.modelColors[.helium] == .teal)
            #expect(settings.reasoningEffort(for: .geminiHelium) == .medium)
            #expect(settings.callReasoningEfforts[.geminiHelium] == .medium)
            #expect(!settings.callModelOptions.contains(.geminiHelium))
            #expect(!settings.usesLocalModel(.geminiHelium))
        }
    }

    /// A lineup stored before Helium, with every other model in it, keeps what it lists, and Add Model lists Helium:
    /// nobody's fn ⇥ starts costing more by itself. Added, it goes at the end, switched off, Calls offer it, and it
    /// stays added after a relaunch.
    @Test func aLineupFromBeforeHeliumListsItInAddModel() throws {
        try withDefaults { defaults in
            let stored = #"{"main":"hydrogen","order":["gigaam","gemini","hydrogen","neon","carbon"],"switchable":["gigaam","neon"]}"#
            defaults.set(Data(stored.utf8), forKey: SettingsKey.lineup.defaultsKey)
            defaults.set("neon", forKey: SettingsKey.handsFreeModel.defaultsKey)
            let settings = load(defaults)
            #expect(settings.lineup.order == [.gigaam, .gemini, .hydrogen, .neon, .carbon])
            #expect(settings.lineup.main == .hydrogen && settings.lineup.cycle == [.hydrogen, .neon, .gigaam])
            #expect(settings.lineup.available == [.helium] && settings.handsFreeChoice == .neon)
            #expect(!settings.callModelOptions.contains(.geminiHelium))
            settings.lineup.add(.helium)
            #expect(settings.lineup.order == [.gigaam, .gemini, .hydrogen, .neon, .carbon, .helium])
            #expect(settings.lineup.available.isEmpty)
            #expect(!settings.lineup.isSwitchable(.helium) && settings.lineup.cycle == [.hydrogen, .neon, .gigaam],
                    "fn ⇥ doesn't reach it yet")
            #expect(settings.callModelOptions == EngineID.callModels)
            let reloaded = load(defaults)
            #expect(reloaded.lineup.order == [.gigaam, .gemini, .hydrogen, .neon, .carbon, .helium])
            #expect(reloaded.lineup.available.isEmpty && reloaded.handsFreeChoice == .neon)
        }
    }

    /// Switched on, Helium is a step of fn ⇥ and can be hands-free's model; as the main model too.
    @Test func heliumInTheCycle() throws {
        let settings = AppSettings.inMemory()
        settings.lineup.add(.helium)
        #expect(settings.lineup.order == [.gigaam, .gemini, .neon, .helium] && settings.lineup.steps == [.gemini])
        settings.lineup.setSwitchable(.helium, true)
        settings.handsFreeModel = .helium
        #expect(settings.lineup.steps == [.gemini, .helium] && settings.handsFreeChoice == .helium)
        settings.lineup.main = .helium
        #expect(settings.mainEngine == .geminiHelium && settings.lineup.cycle.first == .helium)
        #expect(settings.removalBlock(.helium) == "Gemini Helium is the main model. Pick another one first.")
    }

    /// Pasting's rules from before Helium: Helium starts with Flash's checks, once, not Hydrogen's, whose successor it
    /// is. Changed later, it keeps its own.
    @Test func heliumStartsWithFlashsPastingRulesOnce() throws {
        let marks = [SettingsKey.carbonPastingAdded, .gigaamPastingAdded, .hydrogenPastingAdded, .neonPastingAdded]
        try withDefaults { defaults in
            defaults.set(try JSONEncoder().encode(["gemini", "hydrogen", "neon", "carbon"]),
                         forKey: SettingsKey.modelsAddingSpace.defaultsKey)
            defaults.set(try JSONEncoder().encode(["gigaam"]), forKey: SettingsKey.modelsRemovingFinalPeriod.defaultsKey)
            for key in marks { defaults.set(true, forKey: key.defaultsKey) }
            let settings = load(defaults)
            #expect(settings.modelsAddingSpace == [.gemini, .hydrogen, .helium, .neon, .carbon], "the others' stay")
            #expect(settings.modelsRemovingFinalPeriod == [.gigaam], "Flash's final period stays, so Helium's does")
            #expect(settings.addsSpace(by: .helium))
            #expect(defaults.bool(forKey: SettingsKey.heliumPastingAdded.defaultsKey))
            settings.modelsAddingSpace.remove(.helium)
            settings.modelsRemovingFinalPeriod.insert(.helium)
            let reloaded = load(defaults)
            #expect(reloaded.modelsAddingSpace == [.gemini, .hydrogen, .neon, .carbon], "a choice made since stays")
            #expect(reloaded.modelsRemovingFinalPeriod == [.helium, .gigaam])
        }
        // Flash's checks, not Hydrogen's: a rule Hydrogen has and Flash doesn't isn't Helium's.
        try withDefaults { defaults in
            defaults.set(try JSONEncoder().encode(["hydrogen"]), forKey: SettingsKey.modelsAddingSpace.defaultsKey)
            defaults.set(try JSONEncoder().encode(["gemini"]), forKey: SettingsKey.modelsRemovingFinalPeriod.defaultsKey)
            for key in marks { defaults.set(true, forKey: key.defaultsKey) }
            let settings = load(defaults)
            #expect(settings.modelsAddingSpace == [.hydrogen])
            #expect(settings.modelsRemovingFinalPeriod == [.gemini, .helium])
        }
        // A fresh install has no rules to copy, and copies none later.
        try withDefaults { defaults in
            let settings = load(defaults)
            #expect(settings.modelsAddingSpace.isEmpty && settings.modelsRemovingFinalPeriod.isEmpty)
            #expect(defaults.bool(forKey: SettingsKey.heliumPastingAdded.defaultsKey))
        }
        #expect(AppSettings.withLikeFlash([.gemini], .helium) == [.gemini, .helium])
        #expect(AppSettings.withLikeFlash([.helium, .gigaam], .helium) == [.gigaam])
    }

    /// Minimal picked for Helium sticks, for dictation and for calls; Minimal for another model is refused, and a
    /// stored one reads as its default.
    @Test func minimalPersistsForHeliumAlone() throws {
        try withDefaults { defaults in
            let settings = load(defaults)
            settings.reasoningEfforts[.geminiHelium] = .minimal
            settings.reasoningEfforts[.geminiHydrogen] = .minimal
            settings.callReasoningEfforts[.geminiHelium] = .minimal
            settings.callReasoningEfforts[.geminiNeon] = .minimal
            #expect(settings.reasoningEffort(for: .geminiHydrogen) == .medium, "refused")
            let reloaded = load(defaults)
            #expect(reloaded.reasoningEffort(for: .geminiHelium) == .minimal)
            #expect(reloaded.reasoningEffort(for: .geminiHydrogen) == .medium)
            #expect(reloaded.reasoningEffort(for: .geminiFlash) == .medium)
            #expect(reloaded.reasoningEffort(for: .geminiNeon) == .low && reloaded.reasoningEffort(for: .geminiCarbon) == .low)
            #expect(reloaded.callReasoningEfforts[.geminiHelium] == .minimal)
            #expect(reloaded.callReasoningEfforts[.geminiNeon] == .medium)
            reloaded.callEngine = .geminiHelium
            #expect(reloaded.callModel == CallModel(engine: .geminiHelium, effort: .minimal))
        }
        try withDefaults { defaults in
            defaults.set(Data(#"{"geminiHelium":"minimal","geminiNeon":"minimal","geminiFlash":"minimal"}"#.utf8),
                         forKey: SettingsKey.geminiReasoningEfforts.defaultsKey)
            let settings = load(defaults)
            #expect(settings.reasoningEffort(for: .geminiHelium) == .minimal)
            #expect(settings.reasoningEffort(for: .geminiNeon) == .low && settings.reasoningEffort(for: .geminiFlash) == .medium)
        }
    }

    /// Dictionary suggestions and Read Aloud's summary keep Minimal on Helium: the stored level is checked against the
    /// model stored with it. On another model, Minimal leaves the level's default.
    @Test func suggestionsAndSummariesKeepMinimalOnHelium() throws {
        try withDefaults { defaults in
            defaults.set("geminiHelium", forKey: SettingsKey.dictionarySuggestionModel.defaultsKey)
            defaults.set("minimal", forKey: SettingsKey.dictionarySuggestionEffort.defaultsKey)
            defaults.set("geminiHelium", forKey: SettingsKey.readAloudSummaryModel.defaultsKey)
            defaults.set("minimal", forKey: SettingsKey.readAloudSummaryEffort.defaultsKey)
            let settings = load(defaults)
            #expect(settings.dictionarySuggestionEngine == .geminiHelium && settings.dictionarySuggestionEffort == .minimal)
            #expect(settings.readAloudSummaryEngine == .geminiHelium && settings.readAloudSummaryEffort == .minimal)
        }
        try withDefaults { defaults in
            defaults.set("geminiNeon", forKey: SettingsKey.dictionarySuggestionModel.defaultsKey)
            defaults.set("minimal", forKey: SettingsKey.dictionarySuggestionEffort.defaultsKey)
            defaults.set("geminiHydrogen", forKey: SettingsKey.readAloudSummaryModel.defaultsKey)
            defaults.set("minimal", forKey: SettingsKey.readAloudSummaryEffort.defaultsKey)
            let settings = load(defaults)
            #expect(settings.dictionarySuggestionEngine == .geminiNeon && settings.dictionarySuggestionEffort == .high)
            #expect(settings.readAloudSummaryEngine == .geminiHydrogen && settings.readAloudSummaryEffort == .medium)
        }
    }
}

// MARK: - Requests

@MainActor
@Suite struct HeliumRequestTests {
    private func service(_ replies: [StubURLProtocol.Reply]) -> (TranscriptionService, String) {
        let (client, host) = StubURLProtocol.client(replies)
        let account = OpenRouterAccount(keyStore: .inMemory("sk-or-v1-test"), client: client, debounce: .zero)
        return (TranscriptionService(models: ModelStore.preview(states: [:]), account: account, client: client), host)
    }

    private let speech = Recording(samples: [Float](repeating: 0.1, count: 16_000))

    /// Helium goes with its own slug, at its own default (Medium) without the app's settings, pinned to Google AI
    /// Studio, with a 5-minute stall timeout (Hydrogen's is 2); what OpenRouter says it cost is kept.
    @Test func heliumGoesWithItsSlugLevelAndTimeout() async throws {
        let usage = #"{"prompt_tokens":400,"completion_tokens":120,"total_tokens":520,"cost":0.0011,"completion_tokens_details":{"reasoning_tokens":40}}"#
        let (service, host) = service([
            .stream(SSE.answer("<transcript>Helium.</transcript>", model: "google/gemini-helium",
                               provider: "Google AI Studio", usage: usage)),
            .stream(SSE.answer("<transcript>Hydrogen.</transcript>")),
        ])
        let helium = try await service.transcribe(speech, engine: .geminiHelium)
        let hydrogen = try await service.transcribe(speech, engine: .geminiHydrogen)
        #expect(helium.text == "Helium." && helium.engine == .geminiHelium && helium.reasoningEffort == .medium)
        #expect(helium.costUSD == 0.0011 && helium.usage?.reasoningTokens == 40)
        #expect(hydrogen.reasoningEffort == .medium)
        let bodies = try StubURLProtocol.registry.bodies(for: host).map(json)
        #expect(bodies.map { $0["model"] as? String } == ["google/gemini-helium", "google/gemini-4-hydrogen"])
        #expect(bodies.map(effort) == ["medium", "medium"])
        #expect(bodies.allSatisfy { ($0["provider"] as? [String: Any])?["only"] as? [String] == ["google-ai-studio"] })
        #expect(StubURLProtocol.registry.requests(for: host).map(\.timeoutInterval) == [300, 120])
        #expect(helium.metadata().modelID == "google/gemini-helium" && helium.metadata().reasoningEffort == .medium)
    }

    /// The level picked in Models goes with every request to Helium: Minimal goes on the wire as "minimal", and the
    /// version records it.
    @Test func thePickedLevelGoesMinimalToo() async throws {
        let (service, host) = service([
            .stream(SSE.answer("<transcript>x</transcript>", model: "google/gemini-helium")),
            .stream(SSE.answer("<transcript>y</transcript>", model: "google/gemini-helium")),
        ])
        service.reasoningEffort = { $0 == .geminiHelium ? .minimal : .high }
        let minimal = try await service.transcribe(speech, engine: .geminiHelium)
        service.reasoningEffort = { $0 == .geminiHelium ? .high : .low }
        let high = try await service.transcribe(speech, engine: .geminiHelium)
        let bodies = try StubURLProtocol.registry.bodies(for: host).map(json)
        #expect(bodies.map(effort) == ["minimal", "high"])
        #expect(minimal.reasoningEffort == .minimal && minimal.metadata().reasoningEffort == .minimal)
        #expect(high.reasoningEffort == .high)
    }

    /// Polish and Translate of selected text on Helium go with its slug, at the level picked, Minimal too.
    @Test func aSelectionGoesToHelium() throws {
        let picked = try #require(PolishSelectionModel.geminiHelium.route(effort: .minimal))
        #expect(picked.model == "google/gemini-helium" && picked.effort == "minimal")
        #expect(picked.provider == .googleAIStudio)
        let unpicked = try #require(PolishSelectionModel.geminiHelium.route(effort: nil))
        #expect(unpicked.effort == "medium", "its own default")
    }

    /// Through the user's endpoint: the same slug (the endpoint drops "google/" itself), the same stall timeout, the
    /// level as picked, Minimal too, and the cost it reports. Nothing goes to OpenRouter.
    @Test func theEndpointGetsHelium() async throws {
        let usage = #"{"prompt_tokens":120,"completion_tokens":40,"total_tokens":160,"cost":0.0008,"completion_tokens_details":{"reasoning_tokens":12}}"#
        let (proxy, proxyHost) = ProxyFixture.proxy([
            .stream(SSE.answer("<transcript>Привет.</transcript>", id: "chatcmpl-he1", model: "google/gemini-helium",
                               usage: usage)),
            .stream(SSE.answer("<transcript>Пока.</transcript>", id: "chatcmpl-he2", model: "google/gemini-helium",
                               usage: usage)),
        ])
        let (service, openRouterHost) = ProxyFixture.service(proxy: proxy)
        let result = try await service.transcribe(ProxyFixture.speech(), engine: .geminiHelium)
        service.reasoningEffort = { _ in .minimal }
        let minimal = try await service.transcribe(ProxyFixture.speech(), engine: .geminiHelium)
        #expect(result.text == "Привет." && result.costUSD == 0.0008)
        #expect(minimal.text == "Пока." && minimal.reasoningEffort == .minimal)
        let bodies = try StubURLProtocol.registry.bodies(for: proxyHost).map(json)
        #expect(bodies.map { $0["model"] as? String } == ["google/gemini-helium", "google/gemini-helium"])
        #expect(bodies.map(effort) == ["medium", "minimal"])
        #expect(StubURLProtocol.registry.requests(for: proxyHost).map(\.timeoutInterval) == [300, 300])
        #expect(StubURLProtocol.registry.requests(for: openRouterHost).isEmpty)
    }
}

// MARK: - CLI

@Suite struct HeliumCLITests {
    private func options(_ extra: String...) -> EngineCLI.Options? {
        EngineCLI.Options(["transcribe-thing", "--transcribe", "/tmp/memo.m4a"] + extra)
    }

    @Test func heliumIsAnEngineAndTakesMinimal() {
        #expect(options("--engine", "geminiHelium")?.engine == .geminiHelium)
        #expect(options("--engine", "helium")?.engine == .geminiHelium)
        #expect(options("--engine", "Helium")?.engine == .geminiHelium)
        #expect(options("--engine", "gemini-helium")?.engine == .geminiHelium)
        #expect(options("--engine", "helium")?.effort == nil, "the model's default unless given")
        #expect(options("--engine", "helium", "--effort", "minimal")?.effort == .minimal)
        #expect(options("--engine", "geminiHelium", "--effort", "high")?.effort == .high)
        #expect(options("--engine", "helium", "--effort", "xhigh") == nil)
        #expect(EngineCLI.Options.usage
                    .contains("--engine gigaam|geminiFlash|geminiHydrogen|geminiHelium|geminiNeon|geminiCarbon "))
        #expect(EngineCLI.Options.usage.contains("[--effort minimal|low|medium|high]"))
    }

    /// `--model-status` lists it between Hydrogen and Neon, its columns lined up with theirs, the only line with
    /// Minimal.
    @Test func modelStatusListsHelium() {
        let lines = EngineCLI.cloudModelLines()
        #expect(lines.count == 5)
        #expect(lines[2].hasPrefix("geminiHelium    Gemini Helium      google/gemini-helium"))
        #expect(lines[2].hasSuffix("effort minimal|low|medium|high (default medium)"))
        #expect(lines[1].hasPrefix("geminiHydrogen ") && lines[3].hasPrefix("geminiNeon "))
        #expect(lines.filter { $0.contains("minimal") } == [lines[2]])
    }
}
