import Foundation
import Testing
@testable import TranscribeThing

// MARK: - Prompts and versions

@Suite struct TranslatePromptTests {
    @Test func theRuleGoesBothWaysAndSendsAnythingElseToTheSecond() {
        #expect(Translate.rule(.default)
                == "if I speak Russian, translate into English; if I speak English, translate into Russian; "
                + "if I speak any other language, translate into English")
        #expect(Translate.rule(TranslationPair(first: .german, second: .japanese))
                == "if I speak German, translate into Japanese; if I speak Japanese, translate into German; "
                + "if I speak any other language, translate into Japanese")
    }

    /// Gemini's translation comes in its usual tags; Polish translated keeps Polish's tags and drops its "never
    /// translate".
    @Test func eachPromptAsksForItsTagsAndTheRule() {
        let rule = Translate.rule(.default)
        let plain = Translate.prompt(.default)
        #expect(plain.contains("<transcript>") && plain.contains("</transcript>") && plain.contains(rule))
        #expect(!plain.contains("never translate"))
        #expect(EngineID.geminiSystemPrompt.contains("never translate"))
        let polished = Translate.polishedPrompt(.default)
        #expect(Polish.prompt.contains(Translate.polishFirstParagraphEnd))
        #expect(Polish.prompt.contains(Translate.polishKeepsLanguage))
        #expect(Polish.prompt.contains("never translate"))
        #expect(polished.contains(rule) && polished.contains(Polish.open) && polished.contains(Polish.close))
        #expect(polished.contains(Translate.polishFirstParagraphEnd + " Write it translated: " + rule + "."))
        #expect(polished.contains(Translate.polishKeepsLanguageTranslated))
        #expect(!polished.contains("never translate"))
    }

    @Test func translationVersionsRoundTrip() throws {
        for kind: TranscriptVersionKind in [.translation(polished: false), .translation(polished: true),
                                            .translation(polished: false, by: .geminiArgon),
                                            .translation(polished: true, by: .geminiArgon),
                                            .polish(by: .geminiArgon), .selectionTranslation(.geminiFlash)] {
            #expect(TranscriptVersionKind(rawValue: kind.rawValue) == kind)
            let data = try JSONEncoder().encode(kind)
            #expect(try JSONDecoder().decode(TranscriptVersionKind.self, from: data) == kind)
        }
        #expect(TranscriptVersionKind.selectionTranslation(.geminiFlash).isSelection)
        #expect(!TranscriptVersionKind.translation(polished: false).isSelection)
        #expect(TranscriptVersionKind.translation(polished: true).answersInMessageTags)
        #expect(!TranscriptVersionKind.translation(polished: false).answersInMessageTags)
        #expect(TranscriptVersionKind.translation(polished: true).displayName
                == "Polished and translated by Gemini 3.8 Flash")
        // Flash's keep the raw values older builds wrote; another Gemini's carry the model, as the retired Gemini 4
        // Argon's in History do.
        #expect(TranscriptVersionKind.translation(polished: true).rawValue == "translation:polished")
        #expect(TranscriptVersionKind.translation(polished: false, by: .geminiArgon).rawValue == "translation:geminiArgon")
        #expect(TranscriptVersionKind.translation(polished: true, by: .geminiArgon).rawValue
                == "translation:polished:geminiArgon")
        #expect(TranscriptVersionKind.polish(by: .geminiArgon).rawValue == "polish:geminiArgon")
        #expect(TranscriptVersionKind(rawValue: "polish:someFutureModel") == nil)
        #expect(TranscriptVersionKind(rawValue: "translation:junk:geminiArgon") == nil)
        #expect(TranscriptVersionKind.translation(polished: false, by: .geminiArgon).displayName
                == "Translated by Gemini 4 Argon")
        #expect(TranscriptVersionKind.polish(by: .geminiArgon).progressTitle == "Polishing with Gemini 4 Argon…")
        #expect(TranscriptVersionKind.polish(by: .geminiArgon).engine == .geminiArgon)
        #expect(TranscriptVersionKind.translation(polished: true, by: .geminiArgon).answersInMessageTags)
    }

    @Test func whatGeminiWritesFollowsBothKeys() {
        #expect(DictationController.rewriteKind(polishes: false, translates: false) == nil)
        #expect(DictationController.rewriteKind(polishes: true, translates: false) == .polish())
        #expect(DictationController.rewriteKind(polishes: false, translates: true) == .translation(polished: false))
        #expect(DictationController.rewriteKind(polishes: true, translates: true) == .translation(polished: true))
    }

    @Test func fnTIsTheDefault() {
        #expect(ShortcutBindings.defaults[.translate] == .fnT)
        #expect(ShortcutAction.translate.isDuringDictation)
    }

    @Test func theMachineHandsTheKeyOnWithoutStoppingTheRecording() {
        var machine = DictationMachine()
        _ = machine.handle(.handsFreeToggle, now: 0)
        _ = machine.handle(.pttDown, now: 1)
        #expect(machine.handle(.translate, now: 1.1) == [.translate])
        _ = machine.handle(.pttUp, now: 1.2)
        #expect(machine.capture.isListeningOrLocked, "fn T's fn press doesn't finish hands-free")
    }
}

/// A Gemini model ignored short audio and made text up when the system prompt was Russian, so every dictation prompt
/// is written in English: Russian may appear only inside quoted examples ("или или" -> "или").
@Suite struct DictationPromptLanguageTests {
    /// `prompt` without its quoted spans ("...", on one line).
    static func instructions(_ prompt: String) -> String {
        prompt.replacingOccurrences(of: #""[^"\n]*""#, with: "", options: .regularExpression)
    }

    static func hasCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    static var prompts: [(String, String)] {
        var prompts = [("transcription", EngineID.geminiSystemPrompt), ("Polish", Polish.prompt)]
        for first in TranslationLanguage.allCases {
            for second in TranslationLanguage.allCases where second != first {
                let pair = TranslationPair(first: first, second: second)
                prompts += [("Translate \(pair.title)", Translate.prompt(pair)),
                            ("Polish translated \(pair.title)", Translate.polishedPrompt(pair))]
            }
        }
        return prompts.flatMap { name, prompt in
            [(name, prompt),
             (name + " with the dictionary", UserDictionary.prompt(prompt, with: ["Wispr Flow"], heard: true)),
             (name + " with the dictionary, read", UserDictionary.prompt(prompt, with: ["Wispr Flow"], heard: false))]
        }
    }

    @Test func noDictationPromptHasRussianOutsideItsQuotedExamples() {
        for (name, prompt) in Self.prompts {
            #expect(!Self.hasCyrillic(Self.instructions(prompt)), "\(name) has Russian instructions")
        }
        // The check sees Russian when it's there, and leaves quoted examples alone.
        #expect(Self.hasCyrillic(Self.instructions("Расшифруй это аудио.")))
        #expect(!Self.hasCyrillic(Self.instructions(#"Keep doubts ("наверное", "я хз") as said."#)))
        #expect(Self.hasCyrillic(EngineID.geminiSystemPrompt), "the Russian examples are still there")
    }
}

// MARK: - Dictation

@MainActor
@Suite(.serialized) struct TranslateControllerTests {
    typealias Switch = SwitchModelControllerTests

    @Test func theTranslateKeyTurnsItOnAndOffOnGemini() {
        let (rig, cues) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        Switch.hold(rig)
        c.handle(.translate)
        #expect(c.isTranslating && rig.h.pill.translates && rig.h.pill.rewrite == .translate)
        c.handle(.polish)
        #expect(rig.h.pill.rewrite == .both)
        c.handle(.translate)
        #expect(!c.isTranslating && rig.h.pill.rewrite == .polish)
        #expect(cues.played.suffix(3) == [.polishOn, .polishOn, .polishOff])
        #expect(c.machine.capture.isListeningOrLocked)
        c.send(.pillCancel)
        #expect(!c.isTranslating && !c.isPolishing)
    }

    @Test func leavingGeminiTurnsItOff() {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        Switch.hold(rig)
        c.selectModelForCurrentDictation(.gemini)
        c.handle(.translate)
        #expect(c.isTranslating)
        c.selectModelForCurrentDictation(.gigaam)
        #expect(!c.isTranslating)
        c.send(.pillCancel)
    }

    /// The translation is pasted as Gemini wrote it, and History keeps it as the translated version.
    @Test func aTranslatedDictationPastesTheTranslation() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        rig.result = { _, _ in "Let's meet at ten." }
        Switch.hold(rig)
        c.handle(.translate)
        try await Switch.release(rig)
        #expect(rig.pasted == ["Let's meet at ten."])
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.versions.map(\.kind) == [.translation(polished: false)])
    }

    /// Polish and Translate both on: the message in its tags, translated.
    @Test func polishedAndTranslatedPastesTheMessage() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        rig.result = { _, _ in "drafting <message>See you at ten.</message>" }
        Switch.hold(rig)
        c.handle(.polish)
        c.handle(.translate)
        try await Switch.release(rig)
        #expect(rig.pasted == ["See you at ten."])
        #expect(rig.h.history.entries.first?.versions.map(\.kind) == [.translation(polished: true)])
    }

    /// The prompt follows General → Translate's pair.
    @Test func thePromptUsesThePair() {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.translationPair = TranslationPair(first: .spanish, second: .english)
        let prompt = c.geminiPrompt(for: .translation(polished: false)) ?? ""
        #expect(prompt.contains("if I speak Spanish, translate into English"))
        #expect(c.geminiPrompt(for: .transcription(.geminiFlash)) == nil)
    }

    /// From History: Translate with Gemini makes a translated version of the recording.
    @Test func historyTranslatesARecording() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        rig.result = { _, _ in throw AppError.timeout(.geminiFlash) }
        Switch.hold(rig)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { rig.h.history.entries.first?.status == .failed && c.machine.activeJobs == 0 }
        let failed = try #require(rig.h.history.entries.first)
        rig.result = { _, _ in "In English." }
        c.makeVersion(.translation(polished: false), of: failed)
        try await waitUntil { rig.h.history.entries.first?.status == .success }
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.text == "In English." && entry.versions.map(\.kind) == [.translation(polished: false)])
    }
}

// MARK: - Off Gemini

/// Translate off Gemini: text selected right now is what's translated, on a card; with none the dictation moves to
/// Gemini (or the pill says it's Gemini's).
@MainActor
@Suite(.serialized) struct TranslateOffGeminiTests {
    typealias Switch = SwitchModelControllerTests
    typealias Off = PolishOffGeminiTests

    /// On GigaAM with text selected, Translate (or fn T) translates it, on a card; with nothing selected it moves this
    /// dictation to Gemini and translates it.
    @Test(arguments: [false, true])
    func offGeminiTranslateTakesTheSelection(byKey: Bool) async throws {
        let (rig, cues, _) = Off.make(selection: "привет, как дела")
        let c = rig.h.controller
        c.selectionRewriteOverride = { _, _, _ in
            TranscriptResult(text: "<message>hi, how are you</message>", engine: .geminiFlash, processingTime: 0.1)
        }
        Switch.hold(rig)
        try await waitUntil { c.machine.isRecording }
        Off.press(.translate, byKey: byKey, rig)
        try await waitUntil { rig.h.toasts.notices.contains { $0.isPasteCard } }
        let card = try #require(rig.h.toasts.notices.first { $0.isPasteCard })
        #expect(card.title == "Translated by Gemini 3.8 Flash" && card.transcript == "hi, how are you")
        #expect(rig.h.history.entries.first?.currentKind == .selectionTranslation(.geminiFlash))

        c.selectionOverride = { nil }
        Switch.hold(rig)
        try await waitUntil { c.machine.isRecording }
        Off.press(.translate, byKey: byKey, rig)
        try await waitUntil { c.isTranslating }
        #expect(c.effectiveChoice == .gemini && !c.isPolishing && rig.h.pill.translates)
        #expect(c.machine.isRecording && cues.played.contains(.polishOn) == byKey && c.activity == .recording)
        c.send(.pillCancel)
    }

    /// Gemini switched off in the lineup: Translate says it's Gemini's, and the dictation goes on, on GigaAM.
    @Test(arguments: [false, true])
    func withNoGeminiToMoveToTranslateSaysItsGeminis(byKey: Bool) async throws {
        let (rig, _, looks) = Off.make()
        Off.geminiOff(rig)
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        Off.press(.translate, byKey: byKey, rig)
        #expect(rig.h.pill.keyHint == "Translate works on Gemini only")
        #expect(rig.h.pill.keyHintSymbol == PillToggle.translate.symbolName, "Translate's glyph, not Polish's")
        #expect(!rig.h.controller.isTranslating && rig.h.controller.machine.isRecording)
        try await Off.leftTheSelectionAlone(rig, looks)
        rig.h.controller.send(.pillCancel)
    }

    /// On Gemini the key translates the dictation: the selection is left alone.
    @Test func onGeminiTheKeyTranslatesTheDictation() async throws {
        let (rig, _, looks) = Off.make()
        rig.h.settings.lineup.main = .gemini
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        rig.h.controller.handle(.translate)
        #expect(rig.h.controller.isTranslating)
        try await Off.leftTheSelectionAlone(rig, looks)
        rig.h.controller.send(.pillCancel)
    }
}
