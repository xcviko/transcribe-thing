import Foundation
import Testing
@testable import TranscribeThing

/// Write's prompt and its notes, as they come back from Gemini.
@Suite struct WriteTextTests {
    /// Each line with a kind becomes a note: what, and why after " - "; a list marker and the kind's case don't matter.
    /// Lines without a kind are left out.
    @Test func notesAreReadFromTheirTags() {
        let answer = """
        <message>Text.</message>
        <notes>
        fixed: Не 50 млн лет, а последние 6-7 - группами жили наши предки после того, как отделились от шимпанзе
        - Added: Число Данбара, около 150 - к твоей мысли
        changed: Без сленга
        a stray line
        </notes>
        """
        #expect(Write.notes(from: answer) == [
            Write.Note(kind: .fixed, what: "Не 50 млн лет, а последние 6-7",
                       why: "группами жили наши предки после того, как отделились от шимпанзе"),
            Write.Note(kind: .added, what: "Число Данбара, около 150", why: "к твоей мысли"),
            Write.Note(kind: .changed, what: "Без сленга", why: nil),
        ])
    }

    /// Empty notes, or none at all, are no notes; the message is read from its tags as Polish's is.
    @Test func noNotesAreNone() {
        #expect(Write.notes(from: "<message>Text.</message><notes></notes>").isEmpty)
        #expect(Write.notes(from: "<message>Text.</message>").isEmpty)
        #expect(Polish.message(from: "<message>Text.</message>\n<notes>\nfixed: a - b\n</notes>") == "Text.")
    }

    /// With text selected, the prompt carries it in its tags. Another language is a matter of asking, with a selection
    /// or without.
    @Test func thePromptCarriesTheSelectionAndTranslatesWhenAsked() {
        #expect(Write.prompt(selection: nil) == Write.prompt)
        #expect(Write.prompt(selection: "") == Write.prompt)
        let selected = Write.prompt(selection: "Димас поехал за город.")
        #expect(selected.hasPrefix(Write.prompt))
        #expect(selected.contains("<selection>\nДимас поехал за город.\n</selection>"))
        #expect(Write.prompt.contains("If I ask for another language, write it in that one"))
        #expect(!Write.prompt.contains("translate the whole text"))
        #expect(selected.contains("If I ask for it in another language, translate the whole text"))
    }

    /// Polish with an instruction is Polish's prompt, told to do what the user asks in the dictation.
    @Test func polishWithAnInstructionIsPolishsPromptAndMore() {
        #expect(Polish.instructedPrompt.hasPrefix(Polish.prompt))
        #expect(Polish.instructedPrompt.contains("Do what I ask"))
    }

    /// A written version keeps its kind through History: "write", "write:translated", and another Gemini's named.
    @Test func theVersionKindRoundTrips() {
        let kinds: [(TranscriptVersionKind, String)] = [
            (.write(), "write"), (.write(translated: true), "write:translated"),
            (.write(by: .geminiNeon), "write:geminiNeon"),
            (.write(translated: true, by: .geminiCarbon), "write:translated:geminiCarbon"),
        ]
        for (kind, raw) in kinds {
            #expect(kind.rawValue == raw)
            #expect(TranscriptVersionKind(rawValue: raw) == kind)
            #expect(kind.answersInMessageTags && kind.isRewrite)
        }
        #expect(TranscriptVersionKind.write(by: .geminiNeon).displayName == "Written by Gemini 4 Neon")
        #expect(DictationController.rewriteKind(polishes: true, writes: true, by: .geminiNeon)
            == .write(by: .geminiNeon), "Instruct wins over Polish")
        #expect(DictationController.rewriteKind(polishes: true) == .polish())
        #expect(DictationController.rewriteKind(polishes: false) == nil)
    }

    /// The chip over the pill counts what Instruct took, never shows it: "1 word", "4 words".
    @Test func theChipCountsWhatWriteTook() {
        #expect(PillSelectionChip(toggle: .write, words: 1).text == "1 word")
        #expect(PillSelectionChip(toggle: .write, words: DictationController.wordCount("В субботу Димас\nпоехал")).text
            == "4 words")
        #expect(PillSelectionChip(toggle: .write, words: 4).symbolName == PillToggle.write.symbolName)
    }

    /// fn I is Instruct's by default, and a saved set of bindings from before it gets it. fn W, its default as Write
    /// until 0.8.0, saved with the other keys, becomes fn I; a key the user picked stays.
    @MainActor @Test func fnIIsInstructsKey() throws {
        #expect(ShortcutBindings.defaults[.write] == .fnI && ShortcutAction.write.title == "Instruct")
        let saved = try JSONEncoder().encode(["pushToTalk": Shortcut.fn])
        let read = try JSONDecoder().decode(ShortcutBindings.self, from: saved)
        #expect(read[.write] == .fnI)
        #expect(ShortcutAction.write.isDuringDictation && ShortcutAction.write.isLiveWhileProcessing)

        let suite = "instruct-key-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // fn O: a key of the user's own, 31 on the keyboard.
        let fnO = Shortcut(modifiers: [.init(.function)], keyCode: 31)
        for (kept, expected) in [(Shortcut.fnW, Shortcut.fnI), (fnO, fnO)] {
            let settings = AppSettings(defaults: defaults)
            var bindings = ShortcutBindings.defaults
            bindings[.write] = kept
            settings.shortcuts = bindings
            #expect(AppSettings(defaults: defaults).shortcuts[.write] == expected)
        }
    }
}

/// Instruct while dictating: on and off, with Polish and Send, the selection, the request, and the card its text comes
/// up on.
@MainActor
@Suite(.serialized) struct WriteControllerTests {
    typealias Switch = SwitchModelControllerTests

    /// Write and Polish never go together: either turns the other off, Polish with an instruction too.
    @Test func writeAndPolishTurnEachOtherOff() {
        let (rig, cues) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        c.selectionOverride = { nil }
        Switch.hold(rig)
        c.toggle(.polish, on: .recording, byKey: true)
        c.toggle(.write, on: .recording, byKey: true)
        #expect(c.isWriting && !c.isPolishing && rig.h.pill.tray?.writes == true)
        c.toggle(.polishInstructed, on: .recording, byKey: true)
        #expect(c.isPolishing && c.isPolishInstructed && !c.isWriting)
        #expect(rig.h.pill.tray?.isOn(.polishInstructed) == true && rig.h.pill.tray?.writes == false)
        c.toggle(.polish, on: .recording, byKey: true)
        #expect(!c.isPolishing && !c.isPolishInstructed, "Polish off takes its instruction with it")
        #expect(cues.played.suffix(4) == [.polishOn, .polishOn, .polishOn, .polishOff])
        c.send(.pillCancel)
        #expect(!c.isWriting && !c.isPolishing)
    }

    /// On GigaAM Write moves the dictation to Gemini, as Polish does; without Gemini in the list it says why not.
    @Test func writeMovesTheDictationToGemini() {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        c.selectionOverride = { nil }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        #expect(c.isWriting && c.effectiveChoice == .gemini)
        c.send(.pillCancel)
    }

    /// Lets the talk key go after two seconds of speech.
    static func letGo(_ rig: DictationResumeTests.Rig) {
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        rig.h.controller.handle(.pttUp)
    }

    static func card(_ rig: DictationResumeTests.Rig) -> Notice? {
        rig.h.toasts.notices.first { $0.dedupeKey.hasPrefix(DictationController.writtenCardPrefix) }
    }

    /// What's selected as Instruct comes on goes with the request, between its tags, and the pill says how much it took.
    /// The answer comes up on the card, with what Gemini added under it; the selection is left alone.
    @Test func theSelectionGoesWithTheRequestAndTheNotesComeUp() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        c.selectionOverride = { "В субботу Димас поехал за город." }
        var prompts: [String?] = []
        c.requestOverride = { _, engine, prompt, _ in
            prompts.append(prompt)
            return TranscriptResult(text: """
            <message>В субботу Димас с Серёгой поехали за город.</message>
            <notes>
            added: Серёга едет с Димасом - всё во множественном числе
            </notes>
            """, engine: engine, processingTime: 0.1)
        }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        try await waitUntil { c.writeSelection != nil }
        #expect(rig.h.pill.selectionChip == PillSelectionChip(toggle: .write, words: 6), "counted for the whole hold")
        #expect(rig.h.pill.keyHint == nil)
        Self.letGo(rig)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        let prompt = try #require(prompts.first ?? nil)
        #expect(prompt.hasPrefix(Write.prompt) && prompt.contains("<selection>\nВ субботу Димас поехал за город.\n"))
        #expect(rig.pasted.isEmpty, "not pasted")
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.versions.map(\.kind) == [.write()])
        let notes = [Write.Note(kind: .added, what: "Серёга едет с Димасом", why: "всё во множественном числе")]
        #expect(entry.versions.first?.metadata.writeNotes == notes)
        let card = try #require(Self.card(rig))
        #expect(card.transcript == "В субботу Димас с Серёгой поехали за город." && card.writeNotes == notes)
    }

    /// Nothing selected: a new text from the notes, the prompt without a selection, and just the text on the card when
    /// Gemini changed nothing worth a note.
    @Test func nothingSelectedIsANewText() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        c.selectionOverride = { nil }
        var prompts: [String?] = []
        c.requestOverride = { _, engine, prompt, _ in
            prompts.append(prompt)
            return TranscriptResult(text: "<message>Новый текст.</message><notes></notes>", engine: engine,
                                    processingTime: 0.1)
        }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.h.pill.selectionChip == nil && c.writeSelection == nil, "nothing selected, nothing over the pill")
        Self.letGo(rig)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(prompts == [Write.prompt])
        #expect(rig.pasted.isEmpty)
        let card = try #require(Self.card(rig))
        #expect(card.transcript == "Новый текст." && card.writeNotes == nil)
    }

    /// Instruct's text isn't pasted: it comes up on one card with no title over it, what Gemini changed under it, and
    /// Paste Here and Copy. Paste Here puts it in.
    @Test func writtenTextComesUpOnACardWithoutATitle() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        c.selectionOverride = { nil }
        c.requestOverride = { _, engine, _, _ in
            TranscriptResult(text: """
            <message>Новый текст.</message>
            <notes>
            fixed: Тбилиси, не Тбилис - так пишется
            </notes>
            """, engine: engine, processingTime: 0.1)
        }
        var pastedNow: [String] = []
        c.pasteNowOverride = { text in pastedNow.append(text); return .pasted }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        Self.letGo(rig)
        try await waitUntil { c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty, "not pasted")
        let card = try #require(Self.card(rig))
        #expect(!card.showsTitle && card.title == "Instruct", "VoiceOver's only")
        #expect(card.transcript == "Новый текст." && card.isPasteCard)
        #expect(card.writeNotes?.count == 1)
        #expect(rig.h.toasts.notices.count == 1, "one card")
        #expect(card.actions.map(\.title) == ["Paste Here", "Copy"])
        c.perform(card.actions[0], from: card)
        try await waitUntil { pastedNow == ["Новый текст."] }
    }

    /// A click elsewhere while it's on its way changes nothing: there's no paste to hold, so no dashes, and the same
    /// card comes up, not "you clicked away".
    @Test func aClickAwayChangesNothing() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = ClickAwayTests.make(first: first)
        let c = rig.h.controller
        c.selectionOverride = { nil }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        Self.letGo(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(!monitor.isWatching)
        monitor.mouseDown(at: ClickAwayTests.away)
        c.clickedAway()
        #expect(!rig.h.pill.holdsPaste)
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(ClickAwayTests.card(rig) == nil && rig.pasted.isEmpty)
        #expect(Self.card(rig)?.transcript == "Polished words.")
    }

    /// Nothing is pasted, so there's nothing to send: Instruct turns Send off, and Send's key or button says why it
    /// stays off, while it records and while it's on its way.
    @Test func sendIsOffWithInstruct() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = ClickAwayTests.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        c.selectionOverride = { nil }
        Switch.hold(rig)
        c.toggle(.send, on: .recording)
        #expect(rig.h.pill.tray?.sends == true)
        c.toggle(.write, on: .recording)
        #expect(c.isWriting && rig.h.pill.tray?.sends == false && rig.h.pill.tray?.canSend == false)
        c.toggle(.send, on: .recording, byKey: true)
        #expect(rig.h.pill.tray?.sends == false && c.isWriting)
        #expect(rig.h.pill.keyHint == "Nothing to send: Instruct isn’t pasted")
        Self.letGo(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(rig.h.pill.tray?.canSend == false)
        c.handle(.send)
        #expect(rig.h.pill.tray?.sends == false)
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(returns == 0 && rig.pasted.isEmpty)
    }

    /// Canceled on its way, then Undo: it's still Instruct with the text it took. (Undo made it a plain dictation, which
    /// pasted the spoken instruction.)
    @Test func undoKeepsInstructAndItsSelection() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = ClickAwayTests.make(first: first)
        let c = rig.h.controller
        c.selectionOverride = { "Short draft." }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        try await waitUntil { c.writeSelection != nil }
        Self.letGo(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.handle(.cancel)
        #expect(!c.isWriting)
        rig.now += 1
        c.selectionOverride = { nil }
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.capture.isListeningOrLocked && c.isWriting && c.writeSelection == "Short draft.")
        #expect(rig.h.pill.tray?.writes == true && rig.h.pill.selectionChip?.text == "2 words")
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.send(.pillStop)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.prompt(1) == Write.prompt(selection: "Short draft."))
        #expect(rig.pasted.isEmpty)
    }

    /// Its request failed, then Retry: Instruct again, with the text it took, onto the card.
    @Test func retryKeepsInstructAndItsSelection() async throws {
        var fails = true
        let (rig, _, requests) = ProcessingRig.make { engine, prompt, _ in
            if fails { throw AppError.timeout(engine) }
            return ProcessingRig.gemini(prompt)
        }
        let c = rig.h.controller
        c.selectionOverride = { "Short draft." }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        try await waitUntil { c.writeSelection != nil }
        Self.letGo(rig)
        try await waitUntil { rig.h.history.entries.first?.status == .failed && c.machine.activeJobs == 0 }
        let failure = try #require(rig.h.toasts.notices.first { $0.actions.contains { $0.kind == .retry } })
        fails = false
        let sent = requests.gemini.count
        rig.h.toasts.perform(try #require(failure.actions.first { $0.kind == .retry }), on: failure)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.prompt(sent) == Write.prompt(selection: "Short draft."))
        #expect(rig.pasted.isEmpty)
        #expect(rig.h.history.entries.first?.currentKind == .write())
    }

    /// An older dictation still on its way doesn't hold the card up: only pastes go in order.
    @Test func theCardDoesntWaitForAnOlderDictation() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = ClickAwayTests.make(first: first)
        let c = rig.h.controller
        c.selectionOverride = { nil }
        ProcessingRig.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        Switch.hold(rig)
        c.toggle(.write, on: .recording)
        Self.letGo(rig)
        try await waitUntil { Self.card(rig) != nil }
        #expect(c.machine.activeJobs == 1 && rig.pasted.isEmpty)
        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 }
        #expect(rig.pasted == ["plain words"])
    }

    /// Polish with an instruction goes with Polish's prompt and the instruction's paragraph, and lands as Polish.
    @Test func polishWithAnInstructionSendsItsPrompt() async throws {
        let (rig, _) = Switch.make()
        let c = rig.h.controller
        rig.h.settings.lineup.main = .gemini
        var prompts: [String?] = []
        c.requestOverride = { _, engine, prompt, _ in
            prompts.append(prompt)
            return TranscriptResult(text: "<message>Без сленга.</message>", engine: engine, processingTime: 0.1)
        }
        Switch.hold(rig)
        c.toggle(.polishInstructed, on: .recording)
        try await Switch.release(rig)
        #expect(prompts == [Polish.instructedPrompt])
        #expect(rig.pasted == ["Без сленга."])
        #expect(rig.h.history.entries.first?.versions.map(\.kind) == [.polish()])
    }
}
