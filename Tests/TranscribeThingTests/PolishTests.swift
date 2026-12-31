import Foundation
import Testing
@testable import TranscribeThing

@MainActor
@Suite(.serialized) struct PolishControllerTests {
    typealias Switch = SwitchModelControllerTests

    /// fn ↩ while a dictation is on Gemini turns Polish on with a rising drop, and off again with a falling one; the
    /// pill shows it, and the next dictation starts without.
    @Test func thePolishKeyTurnsItOnAndOffOnGemini() {
        let (rig, cues) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        Switch.hold(rig)
        c.toggle(.polish, on: .recording, byKey: true)
        #expect(c.isPolishing && rig.h.pill.polishes)
        c.toggle(.polish, on: .recording, byKey: true)
        #expect(!c.isPolishing && !rig.h.pill.polishes)
        c.toggle(.polish, on: .recording, byKey: true)
        #expect(cues.played.suffix(3) == [.polishOn, .polishOff, .polishOn])
        #expect(c.machine.capture.isListeningOrLocked, "it never stops the recording")
        c.send(.pillCancel)
        #expect(!c.isPolishing)
    }

    /// Pressed again and again (the router sends each autorepeat of a held fn ↩ as one), Polish goes on and off, each
    /// time with its drop's sound.
    @Test func everyPressOfThePolishKeyFlipsIt() {
        let (rig, cues) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        Switch.hold(rig)
        for _ in 0..<5 { c.toggle(.polish, on: .recording, byKey: true) }
        #expect(c.isPolishing)
        #expect(cues.played.suffix(5) == [.polishOn, .polishOff, .polishOn, .polishOff, .polishOn])
        c.send(.pillCancel)
    }

    /// On GigaAM the key moves the dictation to Gemini and polishes it there; switching away from Gemini turns Polish
    /// off.
    @Test func onlyGeminiPolishes() async throws {
        let (rig, cues) = Switch.make()
        let c = rig.h.controller
        Switch.hold(rig)
        c.toggle(.polish, on: .recording, byKey: true)
        try await waitUntil { c.isPolishing }
        #expect(c.effectiveChoice == .gemini && c.isPolishing && rig.h.pill.polishes)
        #expect(Array(cues.played.suffix(2)) == [.modelSwitch, .polishOn])
        c.selectModelForCurrentDictation(.gigaam)
        #expect(!c.isPolishing && !rig.h.pill.polishes, "off once it's not Gemini")
        c.send(.pillCancel)
    }

    /// The audio goes to Gemini with Polish's prompt; what its <message> tags hold is pasted, and History keeps it as
    /// the polished version.
    @Test func polishPastesTheMessageAndKeepsIt() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        var engines: [EngineID] = []
        rig.result = { _, engine in
            engines.append(engine)
            return "- thinking it over\n<message>Polished.</message>"
        }
        Switch.hold(rig)
        c.toggle(.polish, on: .recording)
        try await Switch.release(rig)
        #expect(engines == [.geminiFlash])
        #expect(rig.pasted == ["Polished."])
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.engine == .geminiFlash)
        #expect(entry.versions.map(\.kind) == [.polish()])
    }

    /// Esc while a polished dictation is being transcribed, then Undo: it goes on polished.
    @Test func undoAfterEscWhileTranscribingKeepsPolish() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        rig.result = { _, _ in
            try await Task.sleep(for: .seconds(30))
            return "late"
        }
        Switch.hold(rig)
        c.toggle(.polish, on: .recording)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { rig.transcribed.count == 1 }
        #expect(!PillView(model: rig.h.pill).visual.isPolishing, "the wand is on the tray, not in the pill")
        c.handle(.cancel)
        #expect(!c.isPolishing)
        rig.now += 1
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.capture.isListeningOrLocked)
        #expect(c.isPolishing && rig.h.pill.polishes)
        c.send(.pillCancel)
    }

    /// The main model changed under a polishing dictation (Models, a notice's "Use GigaAM v3"): it goes to GigaAM
    /// as a plain transcript, never as a polished one.
    @Test func aDictationThatLeftGeminiIsNotPolished() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        var engines: [EngineID] = []
        rig.result = { _, engine in
            engines.append(engine)
            return "words"
        }
        Switch.hold(rig)
        c.toggle(.polish, on: .recording)
        rig.h.settings.lineup.main = .gigaam
        try await Switch.release(rig)
        #expect(engines == [.gigaam])
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.versions.map(\.kind) == [.gigaam(.v3)])
    }

    /// Polish from a failed dictation's Retry With: the polished message becomes its text.
    @Test func polishingAFailedDictationMakesItsText() async throws {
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
        rig.result = { _, _ in "thinking it over <message>Polished.</message>" }
        c.makeVersion(.polish(), of: failed)
        try await waitUntil { rig.h.history.entries.first?.status == .success }
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.text == "Polished.")
        #expect(entry.versions.map(\.kind) == [.polish()])
    }

    /// In hands-free, fn ↩'s fn press was for polishing: its release doesn't finish the dictation.
    @Test func inHandsFreeThePolishKeyKeepsRecording() {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        c.send(.handsFreeToggle)
        c.handle(.pttDown)
        c.toggle(.polish, on: .recording)
        c.handle(.pttUp)
        #expect(c.machine.capture.isListeningOrLocked)
        #expect(c.isPolishing)
        c.send(.pillCancel)
    }
}

/// Polish and Translate are always the dictation's: off Gemini, with text selected or not, they move it to Gemini (or
/// say they're Gemini's), and never read or rewrite the selection.
@MainActor
@Suite(.serialized) struct PolishOffGeminiTests {
    typealias Switch = SwitchModelControllerTests

    /// How often the controller asked what's selected.
    final class Looks {
        var count = 0
    }

    /// A rig on GigaAM whose apps have `selection` selected, counting every look at it.
    static func make(selection: String? = "short draft, um, of a message", key: KeyStatus = .valid(KeyInfo()))
        -> (SwitchModelControllerTests.Rig, SwitchModelControllerTests.Cues, Looks) {
        let (rig, cues) = Switch.make(key: key)
        let looks = Looks()
        rig.h.controller.start()
        rig.h.controller.playCueOverride = { cues.played.append($0) }
        rig.h.controller.selectionOverride = { looks.count += 1; return selection }
        return (rig, cues, looks)
    }

    /// Gemini switched off in the lineup: Switch model can't reach it, so neither can Polish or Translate.
    static func geminiOff(_ rig: SwitchModelControllerTests.Rig) {
        var lineup = rig.h.settings.lineup
        lineup.setSwitchable(.gemini, false)
        rig.h.settings.lineup = lineup
    }

    /// `toggle` as the pill's button, or as its key (fn P, fn T).
    static func press(_ toggle: PillToggle, byKey: Bool, _ rig: SwitchModelControllerTests.Rig) {
        if byKey {
            rig.h.controller.handle(toggle == .polish ? .polish : .translate)
        } else {
            rig.h.controller.toggle(toggle, on: .recording)
        }
    }

    /// Nothing about the selection came of it: no look, no card, no History entry, Esc still the app's.
    static func leftTheSelectionAlone(_ rig: SwitchModelControllerTests.Rig, _ looks: Looks) async throws {
        try await Task.sleep(for: .milliseconds(40))
        #expect(looks.count == 0, "the selection is never read")
        #expect(!rig.h.toasts.notices.contains { $0.isPasteCard })
        #expect(!rig.h.history.entries.contains { $0.isSelection })
        #expect(!rig.h.hotkeys.cardClose)
    }

    /// On GigaAM with nothing selected, the wand (or fn P) moves this dictation to Gemini and polishes it, as Switch
    /// model then fn P would. The dictation goes on.
    @Test(arguments: [false, true])
    func withNothingSelectedOffGeminiPolishMovesTheDictationToGemini(byKey: Bool) async throws {
        let (rig, cues, looks) = Self.make(selection: nil)
        let c = rig.h.controller
        Switch.hold(rig)
        try await waitUntil { c.machine.isRecording }
        #expect(c.effectiveChoice == .gigaam)
        Self.press(.polish, byKey: byKey, rig)
        try await waitUntil { c.isPolishing }
        #expect(looks.count == 1 && c.effectiveChoice == .gemini && rig.h.pill.polishes)
        #expect(rig.h.pill.tray?.polishes == true && rig.h.pill.keyHint == nil)
        #expect(c.machine.isRecording && cues.played.contains(.polishOn) == byKey, "a click makes no sound")
        #expect(c.activity == .recording && !rig.h.toasts.notices.contains { $0.isPasteCard })
        c.send(.pillCancel)
    }

    /// On GigaAM with text selected, the wand (or fn P) polishes that text instead: the recording gives way, the first
    /// Gemini among the models gets the text, and its message comes up on a card, to paste over the selection or copy.
    /// Nothing is pasted by itself, and History keeps it.
    @Test(arguments: [false, true])
    func withTextSelectedOffGeminiPolishRewritesIt(byKey: Bool) async throws {
        let (rig, cues, looks) = Self.make()
        let c = rig.h.controller
        var asked: [(text: String, model: PolishSelectionModel)] = []
        c.selectionRewriteOverride = { text, model, _ in
            asked.append((text, model))
            return TranscriptResult(text: "<message>A short draft.</message>", engine: .geminiFlash, processingTime: 0.1)
        }
        Switch.hold(rig)
        try await waitUntil { c.machine.isRecording }
        Self.press(.polish, byKey: byKey, rig)
        try await waitUntil { rig.h.toasts.notices.contains { $0.isPasteCard } }
        #expect(looks.count == 1 && asked.map(\.text) == ["short draft, um, of a message"])
        #expect(asked.first?.model == .geminiFlash)
        #expect(!c.machine.isRecording && cues.played.contains(.polishOn) == byKey)
        let card = try #require(rig.h.toasts.notices.first { $0.isPasteCard })
        #expect(card.title == "Polished by Gemini 3.8 Flash" && card.transcript == "A short draft.")
        #expect(card.actions.map(\.title) == ["Paste Here", "Copy"])
        #expect(rig.pasted.isEmpty && rig.h.history.entries.first?.currentKind == .selection(.geminiFlash))
        #expect(c.activity == .idle && rig.h.pill.phase != .processing)
    }

    /// While Gemini polishes the selected text, the chip over the pill counts it (the wand, "6 words"), never shows it;
    /// it goes with the rewrite.
    @Test func theChipCountsTheSelectionBeingPolished() async throws {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        c.selectionRewriteOverride = { _, _, _ in
            try await Task.sleep(for: .milliseconds(400))
            return TranscriptResult(text: "<message>A short draft.</message>", engine: .geminiFlash, processingTime: 0.1)
        }
        Switch.hold(rig)
        try await waitUntil { c.machine.isRecording }
        Self.press(.polish, byKey: true, rig)
        try await waitUntil { rig.h.pill.selectionChip != nil }
        #expect(rig.h.pill.selectionChip == PillSelectionChip(toggle: .polish, words: 6))
        try await waitUntil { rig.h.toasts.notices.contains { $0.isPasteCard } }
        #expect(rig.h.pill.selectionChip == nil)
    }

    /// fn let go before the look answers: the press was fn P's, so nothing is dictated. Esc while Gemini writes stops it:
    /// no card comes.
    @Test func escStopsTheSelectionsPolish() async throws {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        let gate = RequestGate()
        c.selectionRewriteOverride = { _, _, _ in
            try await gate.wait()
            return TranscriptResult(text: "<message>Late.</message>", engine: .geminiFlash, processingTime: 0.1)
        }
        Switch.hold(rig)
        Self.press(.polish, byKey: true, rig)
        c.handle(.pttUp)
        try await waitUntil { c.activity == .processing }
        #expect(!c.machine.isRecording && rig.h.pill.phase == .processing && rig.h.pill.polishes)
        #expect(rig.h.hotkeys.cardClose, "Esc is the rewrite's")
        c.handle(.cardClose)
        #expect(c.activity == .idle)
        gate.isOpen = true
        try await Task.sleep(for: .milliseconds(60))
        #expect(!rig.h.toasts.notices.contains { $0.isPasteCard } && rig.h.history.entries.isEmpty)
    }

    /// On Gemini the wand polishes the dictation, text selected or not.
    @Test func onGeminiPolishIsTheDictations() async throws {
        let (rig, _, looks) = Self.make()
        rig.h.settings.lineup.main = .gemini
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        rig.h.controller.toggle(.polish, on: .recording)
        #expect(rig.h.controller.isPolishing)
        try await Self.leftTheSelectionAlone(rig, looks)
        rig.h.controller.send(.pillCancel)
    }

    /// Gemini switched off in the lineup: the wand says Polish is Gemini's, selected text or not, and the dictation goes
    /// on, on GigaAM.
    @Test(arguments: [false, true])
    func withNoGeminiToMoveToPolishSaysItsGeminis(byKey: Bool) async throws {
        let (rig, cues, looks) = Self.make()
        Self.geminiOff(rig)
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        Self.press(.polish, byKey: byKey, rig)
        #expect(rig.h.pill.keyHint == "Polish works on Gemini only")
        #expect(!rig.h.controller.isPolishing && rig.h.controller.effectiveChoice == .gigaam)
        #expect(rig.h.controller.machine.capture.isListeningOrLocked && !cues.played.contains(.polishOn))
        try await Self.leftTheSelectionAlone(rig, looks)
        rig.h.controller.send(.pillCancel)
    }

    /// With no pill on screen (Never), the word about the key comes as a short notice.
    @Test func withNoPillTheKeySaysSoInANotice() async throws {
        let (rig, _, _) = Self.make()
        Self.geminiOff(rig)
        rig.h.pill.isPresented = false
        Switch.hold(rig)
        rig.h.controller.toggle(.polish, on: .recording)
        try await waitUntil { rig.notice("key.hint") != nil }
        #expect(rig.notice("key.hint")?.title == "Polish works on Gemini only")
        rig.h.controller.send(.pillCancel)
    }

    /// Without an OpenRouter key the dictation can't go to Gemini: the button says Polish is Gemini's, and nothing is
    /// looked up.
    @Test func withoutAKeyPolishSaysItsGeminis() async throws {
        let (rig, _, looks) = Self.make(key: .missing)
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        rig.h.controller.toggle(.polish, on: .recording)
        #expect(rig.h.pill.keyHint == "Polish works on Gemini only")
        try await Self.leftTheSelectionAlone(rig, looks)
        rig.h.controller.send(.pillCancel)
    }

    /// In push-to-talk, the wand off Gemini is a key pressed during the hold: letting go of fn before the look at the
    /// selection answers (nothing is selected) finishes the dictation, polished on Gemini.
    @Test func lettingGoOfFnAfterTheWandFinishesThePolishedDictation() async throws {
        let (rig, _, looks) = Self.make(selection: nil)
        var engines: [EngineID] = []
        rig.result = { _, engine in
            engines.append(engine)
            return "- thinking it over\n<message>Polished.</message>"
        }
        Switch.hold(rig)
        try await waitUntil { rig.h.controller.machine.isRecording }
        rig.h.controller.toggle(.polish, on: .recording)
        try await Switch.release(rig)
        #expect(engines == [.geminiFlash] && rig.pasted == ["Polished."])
        #expect(rig.h.history.entries.first?.versions.map(\.kind) == [.polish()])
        #expect(looks.count == 1)
    }
}

/// History from builds that had Polish Selection: its entries (a selection's polish or translation, no recording)
/// still read, show and stay out of the stats, though nothing makes new ones.
@MainActor
@Suite struct SelectionHistoryTests {
    /// A history file as Polish Selection wrote it: a selection Gemini 3.8 Flash polished, and one it translated.
    private static let oldHistoryFile = #"""
    {"version":1,"entries":[
     {"id":"5E1EC710-1111-4C8D-9E0F-6A7B8C9D0E01","createdAt":"2026-11-20T09:00:00.000Z","status":"success",
      "audioDuration":0,"voicedSeconds":0,"engine":"geminiFlash","text":"Polished selection.",
      "currentVersion":"selection:geminiFlash",
      "versions":[{"kind":"selection:geminiFlash","text":"Polished selection.","metadata":{
        "createdAt":"2026-11-20T09:00:00.000Z","modelID":"google\/gemini-3.8-flash","provider":"Google AI Studio",
        "reasoningEffort":"medium","costUSD":0.0004,"processingTime":2.1}}]},
     {"id":"5E1EC710-2222-4C8D-9E0F-6A7B8C9D0E02","createdAt":"2026-11-20T08:00:00.000Z","status":"success",
      "audioDuration":0,"voicedSeconds":0,"engine":"geminiFlash","text":"Translated selection.",
      "currentVersion":"translated-selection:geminiFlash",
      "versions":[{"kind":"translated-selection:geminiFlash","text":"Translated selection.","metadata":{
        "createdAt":"2026-11-20T08:00:00.000Z","modelID":"google\/gemini-3.8-flash","processingTime":1.4}}]}
    ]}
    """#

    /// Both read back as they were, named by the model that wrote them, with no other version to make (no
    /// recording), and write back with the same raw values.
    @Test func oldSelectionEntriesReadAndShow() throws {
        let entries = try HistoryStore.readEntries(from: Data(Self.oldHistoryFile.utf8))
        #expect(entries.count == 2)
        let polished = entries[0], translated = entries[1]
        #expect(polished.isSelection && polished.currentKind == .selection(.geminiFlash))
        #expect(polished.text == "Polished selection." && polished.engine == .geminiFlash)
        #expect(translated.isSelection && translated.currentKind == .selectionTranslation(.geminiFlash))
        #expect(translated.text == "Translated selection.")
        // What the row shows: the wand (Translate's glyph) in Gemini's color, the version's details in its tooltip.
        #expect(polished.currentKind?.selectionModel == .geminiFlash && PolishSelectionModel.geminiFlash.choice == .gemini)
        let lines = VersionDetails.lines(for: try #require(polished.currentVersion))
        #expect(Array(lines.prefix(3)) == ["Selection polished by Gemini 3.8 Flash",
                                           "google/gemini-3.8-flash via Google AI Studio", "Reasoning: Medium"])
        #expect(VersionDetails.lines(for: try #require(translated.currentVersion)).first
                == "Selection translated by Gemini 3.8 Flash")
        for entry in entries {
            #expect(VersionsMenu.make(for: entry, running: nil) { _ in .ready }.actions.isEmpty)
            #expect(entry.currentKind?.dictationModel == nil, "pasted again as written")
        }
        let again = try JSONEncoder().encode(entries)
        #expect(String(decoding: again, as: UTF8.self).contains(#""currentVersion":"translated-selection:geminiFlash""#))
        #expect(try JSONDecoder().decode([TranscriptEntry].self, from: again) == entries)
    }

    /// A selection's polish reads back from History, stays out of the dictation stats and offers no other version.
    @Test func aSelectionEntryIsItsOwnKind() throws {
        #expect(TranscriptVersionKind(rawValue: "selection:geminiFlash") == .selection(.geminiFlash))
        #expect(TranscriptVersionKind(rawValue: "selection:gpt6Luna") == .selection(.gpt6Luna),
                "GPT-6 Luna's answers in History stay readable")
        #expect(TranscriptVersionKind(rawValue: "selection:nope") == nil)
        #expect(!TranscriptVersionKind.selection(.geminiFlash).isReadableByOlderBuilds)
        let version = TranscriptResult(text: "Polished.", engine: .geminiFlash, processingTime: 1)
            .version(.selection(.geminiFlash))
        let entry = TranscriptEntry(engine: .geminiFlash, audioDuration: 0, voicedSeconds: 0, versions: [version])
        let data = try JSONEncoder().encode([entry])
        let back = try JSONDecoder().decode([TranscriptEntry].self, from: data)
        #expect(back.first?.isSelection == true && back.first?.text == "Polished.")
        let stats = HistoryStats.compute([entry], now: Date(), calendar: .current)
        #expect(stats.wordsThisWeek == 0 && stats.totalDictations == 0)
        let menu = VersionsMenu.make(for: entry, running: nil) { _ in .ready }
        #expect(menu.actions.isEmpty)
    }

    /// Paste Last pastes the last dictation, never a polished selection.
    @Test func pasteLastSkipsAPolishedSelection() throws {
        let version = TranscriptResult(text: "Polished.", engine: .geminiFlash, processingTime: 1)
            .version(.selection(.gpt6Luna))
        let store = HistoryStore.preview(entries: [
            TranscriptEntry(engine: .geminiFlash, audioDuration: 0, voicedSeconds: 0, versions: [version]),
            TranscriptEntry(createdAt: Date().addingTimeInterval(-60), text: "dictated", engine: .gigaam,
                            audioDuration: 1, voicedSeconds: 1),
        ])
        #expect(store.lastSuccessful?.text == "dictated")
    }

    /// Every raw value reads as before: Flash's, and the ones History keeps from the retired GPT-6 Luna and Gemini 4
    /// Argon, translated or not.
    @Test func versionKindsRoundTrip() {
        let kinds: [(TranscriptVersionKind, String)] = [
            (.selection(.geminiFlash), "selection:geminiFlash"),
            (.selection(.gpt6Luna), "selection:gpt6Luna"),
            (.selection(.geminiArgon), "selection:geminiArgon"),
            (.selectionTranslation(.geminiFlash), "translated-selection:geminiFlash"),
            (.selectionTranslation(.gpt6Luna), "translated-selection:gpt6Luna"),
            (.selectionTranslation(.geminiArgon), "translated-selection:geminiArgon"),
        ]
        for (kind, raw) in kinds {
            #expect(kind.rawValue == raw)
            #expect(TranscriptVersionKind(rawValue: raw) == kind)
        }
        #expect(PolishSelectionModel.geminiArgon.rawValue == "geminiArgon")
        #expect(PolishSelectionModel(rawValue: "geminiFlash") == .geminiFlash)
        #expect(PolishSelectionModel(rawValue: "gpt6Luna") == .gpt6Luna)
        #expect(TranscriptVersionKind(rawValue: "selection:geminiPro") == nil)
    }

    /// Stored in History as JSON and read back: an old Argon translation and an old Flash polish.
    @Test func selectionEntriesSurviveHistory() throws {
        let old = #"["selection:geminiFlash","translated-selection:geminiFlash","selection:gpt6Luna"]"#
        let decoded = try JSONDecoder().decode([TranscriptVersionKind].self, from: Data(old.utf8))
        #expect(decoded == [.selection(.geminiFlash), .selectionTranslation(.geminiFlash), .selection(.gpt6Luna)])
        let version = TranscriptResult(text: "Translated.", engine: .geminiArgon, processingTime: 1)
            .version(.selectionTranslation(.geminiArgon))
        let entry = TranscriptEntry(engine: .geminiArgon, audioDuration: 0, voicedSeconds: 0, versions: [version])
        let back = try JSONDecoder().decode([TranscriptEntry].self, from: JSONEncoder().encode([entry]))
        #expect(back.first?.currentKind == .selectionTranslation(.geminiArgon))
        #expect(back.first?.engine == .geminiArgon)
    }

    /// Names follow the model that wrote it, Argon's old ones too; every one but Neon's wears Gemini's color.
    @Test func namesSayWhichModel() {
        #expect(TranscriptVersionKind.selection(.geminiArgon).displayName == "Selection polished by Gemini 4 Argon")
        #expect(TranscriptVersionKind.selectionTranslation(.geminiArgon).displayName
                == "Selection translated by Gemini 4 Argon")
        #expect(TranscriptVersionKind.selection(.geminiFlash).displayName == "Selection polished by Gemini 3.8 Flash")
        #expect(TranscriptVersionKind.selection(.geminiArgon).engine == .geminiArgon)
        #expect(TranscriptVersionKind.selection(.gpt6Luna).engine == .geminiFlash)
        #expect(PolishSelectionModel.geminiNeon.choice == .neon && PolishSelectionModel.geminiNeon.engine == .geminiNeon)
        #expect(PolishSelectionModel.geminiCarbon.choice == .carbon && PolishSelectionModel.gpt6Luna.choice == .gemini)
        #expect(PolishSelectionModel(engine: .geminiNeon) == .geminiNeon && PolishSelectionModel(engine: .gigaam) == nil)
    }
}

@Suite struct PolishTests {
    @Test func theMessageIsWhatTheLastTagsHold() {
        #expect(Polish.message(from: "<message>Hi.</message>") == "Hi.")
        #expect(Polish.message(from: "draft <message>a</message> better <message>b</message>") == "b")
        #expect(Polish.message(from: "No tags.") == "No tags.")
    }

    @Test func thePromptAsksForTheMessageTags() {
        #expect(Polish.prompt.contains(Polish.open) && Polish.prompt.contains(Polish.close))
    }

    @Test func thePolishedVersionRoundTrips() {
        #expect(TranscriptVersionKind(rawValue: "polish") == .polish())
        #expect(TranscriptVersionKind.polish().rawValue == "polish")
        #expect(!TranscriptVersionKind.polish().isReadableByOlderBuilds)
        #expect(TranscriptVersionKind.polish().displayName == "Polished by Gemini 3.8 Flash")
    }
}
