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

    /// With text selected, the prompt carries it in its tags; with Translate on, the text is asked for in the other
    /// language instead of the one spoken.
    @Test func thePromptCarriesTheSelectionAndTheTranslation() {
        #expect(Write.prompt(selection: nil) == Write.prompt)
        #expect(Write.prompt(selection: "") == Write.prompt)
        let selected = Write.prompt(selection: "Димас поехал за город.")
        #expect(selected.hasPrefix(Write.prompt))
        #expect(selected.contains("<selection>\nДимас поехал за город.\n</selection>"))
        let translated = Write.prompt(selection: nil, translation: .default)
        #expect(!translated.contains(Write.keepsLanguage) && translated.contains("translated: "))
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
        #expect(DictationController.rewriteKind(polishes: true, translates: true, writes: true, by: .geminiNeon)
            == .write(translated: true, by: .geminiNeon), "Write wins over Polish")
    }

    /// What the pill says as Write comes on.
    @Test func theHintSaysWhatWriteTook() {
        #expect(DictationController.writeHint(selection: nil) == "Nothing selected: a new text")
        #expect(DictationController.writeHint(selection: "одно") == "Into the selection · 1 word")
        #expect(DictationController.writeHint(selection: "В субботу Димас\nпоехал") == "Into the selection · 4 words")
    }

    /// fn W is Write's by default, and a saved set of bindings from before Write gets it.
    @Test func fnWIsWritesKey() throws {
        #expect(ShortcutBindings.defaults[.write] == .fnW)
        let saved = try JSONEncoder().encode(["pushToTalk": Shortcut.fn])
        let read = try JSONDecoder().decode(ShortcutBindings.self, from: saved)
        #expect(read[.write] == .fnW)
        #expect(ShortcutAction.write.isDuringDictation && ShortcutAction.write.isLiveWhileProcessing)
    }
}

/// Write while dictating: on and off, with Polish, the selection, the request and the notes card.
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
        c.toggle(.polish, on: .recording)
        c.toggle(.write, on: .recording)
        #expect(c.isWriting && !c.isPolishing && rig.h.pill.tray?.writes == true)
        c.toggle(.polishInstructed, on: .recording)
        #expect(c.isPolishing && c.isPolishInstructed && !c.isWriting)
        #expect(rig.h.pill.tray?.isOn(.polishInstructed) == true && rig.h.pill.tray?.writes == false)
        c.toggle(.polish, on: .recording)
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

    /// What's selected as Write comes on goes with the request, between its tags, and the pill says how much it took.
    /// The answer's message is pasted (in place of the selection, where the paste goes), and the notes come up on a card.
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
        #expect(rig.h.pill.keyHint == "Into the selection · 6 words")
        try await Switch.release(rig)
        let prompt = try #require(prompts.first ?? nil)
        #expect(prompt.hasPrefix(Write.prompt) && prompt.contains("<selection>\nВ субботу Димас поехал за город.\n"))
        #expect(rig.pasted == ["В субботу Димас с Серёгой поехали за город."])
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.versions.map(\.kind) == [.write()])
        let notes = [Write.Note(kind: .added, what: "Серёга едет с Димасом", why: "всё во множественном числе")]
        #expect(entry.versions.first?.metadata.writeNotes == notes)
        let card = try #require(rig.h.toasts.notices.first { $0.dedupeKey.hasPrefix("write.notes.") })
        #expect(card.writeNotes == notes && card.title == "What Gemini changed")
    }

    /// Nothing selected: a new text from the notes, the prompt without a selection, and no card when Gemini changed
    /// nothing worth a note.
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
        try await waitUntil { rig.h.pill.keyHint != nil }
        #expect(rig.h.pill.keyHint == "Nothing selected: a new text" && c.writeSelection == nil)
        try await Switch.release(rig)
        #expect(prompts == [Write.prompt])
        #expect(rig.pasted == ["Новый текст."])
        #expect(!rig.h.toasts.notices.contains { $0.dedupeKey.hasPrefix("write.notes.") })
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
