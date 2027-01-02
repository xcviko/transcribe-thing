import Foundation
import Testing
@testable import TranscribeThing

// MARK: - A click away while a dictation is processed holds its paste (General → Pasting)

@MainActor
@Suite(.serialized) struct ClickAwayTests {
    typealias R = ProcessingRig

    /// A Gemini dictation whose first request waits on `first` (later ones answer at once), with the clicks away heard
    /// through a monitor that stands for the mouse (`ClickAwayMonitor.mouseDown(at:)`); `own` says whether a point is
    /// the pill or a card.
    static func make(first: RequestGate, fails: Bool = false, own: @escaping (CGPoint) -> Bool = { _ in false })
        -> (R.Rig, SwitchModelControllerTests.Cues, Requests, ClickAwayMonitor) {
        let monitor = ClickAwayMonitor(listens: false)
        monitor.isOwnContent = own
        let (rig, cues, requests) = R.make(clickAway: monitor) { engine, prompt, number in
            if number == 1 { try await first.wait() }
            if fails { throw AppError.timeout(engine) }
            return R.gemini(prompt)
        }
        return (rig, cues, requests, monitor)
    }

    static let away = CGPoint(x: 40, y: 700)

    static func card(_ rig: R.Rig) -> Notice? {
        rig.h.toasts.notices.first { $0.dedupeKey.hasPrefix(DictationController.clickedAwayCardPrefix) }
    }

    /// A click elsewhere while it's processed: the pill's outline dashed, and once the text is there it isn't pasted:
    /// it comes up on a card (with its sound) to paste or copy, which takes neither ↩ nor Esc. History has it as usual.
    /// The outline stays dashed as the pill leaves with it, until the next dictation.
    @Test func aClickAwayPutsTheTextOnACard() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(monitor.isWatching && !rig.h.pill.holdsPaste)
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste && rig.h.pill.phase == .processing)
        #expect(!monitor.isWatching, "one click is enough")

        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty, "not pasted")
        let card = try #require(Self.card(rig))
        #expect(card.title == "Not pasted: you clicked away")
        #expect(card.transcript == "plain words")
        #expect(card.actions.map(\.title) == ["Paste Here", "Copy"])
        #expect(card.isPasteCard && card.waitsForDictation)
        #expect(!rig.h.hotkeys.cardClose, "Esc stays the app's")
        #expect(cues.played.last == .polishReady)
        let entry = try #require(rig.h.history.entries.first)
        #expect(entry.status == .success && entry.text == "plain words")
        #expect(rig.h.pill.holdsPaste, "still dashed as the pill leaves")

        SwitchModelControllerTests.hold(rig)
        #expect(!rig.h.pill.holdsPaste, "the next dictation is solid")
        c.handle(.cancel)
    }

    /// Paste Here pastes the text by General → Pasting's rules for the model that wrote it, and the card goes.
    @Test func pasteHerePastesItByPastingsRules() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = Self.make(first: first)
        let c = rig.h.controller
        rig.h.settings.modelsAddingSpace = [.gemini]
        var pastedHere: [String] = []
        c.pasteNowOverride = { pastedHere.append($0); return .pasted }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.clickedAway()
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        let card = try #require(Self.card(rig))
        try rig.click(.pasteText("plain words", by: .gemini, in: .pushToTalk), in: card.dedupeKey)
        try await waitUntil { pastedHere.count == 1 }
        #expect(pastedHere == ["plain words "])
        #expect(Self.card(rig) == nil && rig.pasted.isEmpty)
    }

    /// Copy takes the text with the paste tick, and the card goes.
    @Test func copyTakesTheText() async throws {
        let first = RequestGate()
        let (rig, cues, requests, _) = Self.make(first: first)
        let c = rig.h.controller
        var copied: [String] = []
        c.copyOverride = { copied.append($0) }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.clickedAway()
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        try rig.click(.copyText("plain words"), in: try #require(Self.card(rig)).dedupeKey)
        #expect(copied == ["plain words"])
        #expect(cues.played.last == .paste)
        #expect(Self.card(rig) == nil && rig.pasted.isEmpty)
    }

    /// Send on for it: the click turns it off and the plane leaves the pill, and no Return is ever pressed. The tray
    /// stays out. Another click changes nothing more.
    @Test func aClickTurnsSendOff() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        c.toggle(.send, on: .recording)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(rig.h.pill.sends)
        let before = cues.played.count
        monitor.mouseDown(at: Self.away)
        #expect(!rig.h.pill.sends && rig.h.pill.holdsPaste)
        #expect(Array(cues.played.dropFirst(before)) == [.pasteHeld], "one sound: three ticks down, Send off with it")
        let tray = try #require(rig.h.pill.tray)
        #expect(tray.holdsSend && tray.canSend && !tray.sends, "the plane is off, and can take the click back")
        #expect(rig.h.pill.showsTray(.bottom), "the tray stays out")
        c.clickedAway()
        #expect(!rig.h.pill.sends && cues.played.count == before + 1, "nothing more")

        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(returns == 0 && rig.pasted.isEmpty)
    }

    /// A click on the dashed pill takes the click away back: the outline is solid again, Send is on again with its
    /// sound, and the text is pasted after all, Return following it. A click elsewhere would hold it again.
    @Test func aClickOnTheDashedPillTakesItBack() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        c.toggle(.send, on: .recording)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste && !rig.h.pill.sends)
        let before = cues.played.count
        rig.h.pill.onClick?()
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends && rig.h.pill.phase == .processing)
        #expect(Array(cues.played.dropFirst(before)) == [.pasteTakenBack], "one sound: three ticks up, Send on with it")
        #expect(monitor.isWatching, "a click elsewhere would hold it again")

        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted == ["plain words"] }
        #expect(Self.card(rig) == nil)
        try await waitUntil { returns == 1 }
    }

    /// The plane on the dashed pill takes the click away back too, and turns Send on even when it was never on: the
    /// outline is solid again, and the text is pasted after all with Return after it. One sound, Send's own: no three
    /// ticks up over it. Polish's button leaves the pill dashed.
    @Test func thePlaneOnTheDashedPillTakesItBackWithSendsSound() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste && !rig.h.pill.sends)
        #expect(rig.h.pill.tray?.canSend == true, "the plane can be clicked on the dashed pill")
        rig.h.pill.clickTray(.polish)
        #expect(rig.h.pill.holdsPaste, "Polish leaves the pill dashed")
        let before = cues.played.count
        rig.h.pill.clickTray(.send)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends && rig.h.pill.phase == .processing)
        #expect(cues.played.count == before, "a click on the tray makes no sound, no ticks either")
        #expect(monitor.isWatching, "a click elsewhere would hold it again")

        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 }
        #expect(Self.card(rig) == nil)
        try await waitUntil { returns == 1 }
    }

    /// fn ↩ over a dashed pill takes the click away back, as its plane does: Send on, one sound, Return after the
    /// paste.
    @Test func sendsKeyOnTheDashedPillTakesItBack() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste)
        let before = cues.played.count
        c.toggle(.send, on: try #require(rig.h.pill.tray?.dictation), byKey: true)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends)
        #expect(Array(cues.played.dropFirst(before)) == [.sendOn], "Send's sound alone")

        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 }
        #expect(Self.card(rig) == nil)
        try await waitUntil { returns == 1 }
    }

    /// fn P, fn W or fn T over a dashed pill takes the click away back too, and does what it does: Polish on, with
    /// its own sound and none of the three ticks. The text is pasted, polished.
    @Test func polishsKeyOnTheDashedPillTakesItBack() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste)
        let before = cues.played.count
        c.toggle(.polish, on: try #require(rig.h.pill.tray?.dictation), byKey: true)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.tray?.polishes == true && !rig.h.pill.sends)
        #expect(Array(cues.played.dropFirst(before)) == [.polishOn], "Polish's sound alone")
        // A key's flip is sent again once it settles (the key up, or a moment later).
        try await waitUntil { requests.gemini.count == 2 }

        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 }
        #expect(Self.card(rig) == nil)
        #expect(rig.pasted.first?.contains("Polished") == true)
    }

    /// fn goes down over a dashed pill: it's solid at once, Send back on with it, before "fn again to dictate" has come
    /// and gone. Three ticks go up with that hint, in place of its light start. The text is pasted, and no card comes.
    @Test func aTapOfFnTakesTheClickAwayBackAtOnce() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        c.pressReturnOverride = { .pressed }
        c.returnDelay = .milliseconds(5)
        c.secondPressWindow = 0.05
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        c.toggle(.send, on: .recording)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste && !rig.h.pill.sends)
        let before = cues.played.count
        c.handle(.pttDown)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends, "solid as fn goes down")
        #expect(cues.played.count == before, "no sound yet: the press may be for fn ↩ or fn P")
        c.handle(.pttUp)
        #expect(!c.machine.isRecording && !rig.h.pill.holdsPaste && rig.h.pill.secondPressKey == "fn")
        #expect(Array(cues.played.dropFirst(before)) == [.pasteTakenBack], "one sound for the tap")
        try await waitUntil { rig.h.pill.secondPressKey == nil }
        #expect(!rig.h.pill.holdsPaste && cues.played.count == before + 1)
        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 }
        #expect(Self.card(rig) == nil)
    }

    /// A text that comes while a second press may still follow the tap isn't pasted until it's known that none does.
    @Test func aTextWaitsForTheSecondPressesWindow() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        c.secondPressWindow = 0.4
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        c.handle(.pttDown)
        c.handle(.pttUp)
        first.isOpen = true
        try await Task.sleep(for: .milliseconds(120))
        #expect(rig.pasted.isEmpty && Self.card(rig) == nil && rig.h.pill.secondPressKey == "fn")
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 }
        #expect(Self.card(rig) == nil)
    }

    /// fn twice over a dashed pill records a new dictation, and the pill is dashed again, with Send off: its text goes
    /// to its card, also once the new one stops, and only the new one is pasted.
    @Test func fnTwiceRecordsAndLeavesThePillDashed() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.toggle(.send, on: try #require(rig.h.pill.tray?.dictation))
        monitor.mouseDown(at: Self.away)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        c.handle(.pttDown)
        c.handle(.pttUp)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends)
        c.handle(.pttDown)
        c.send(.timer(.arming))
        #expect(c.machine.isRecording)
        let dashed = try #require(rig.h.pill.stack.first)
        #expect(dashed.holdsPaste && dashed.tray.holdsSend && !dashed.tray.sends)
        rig.now += 2
        c.handle(.pttUp)
        #expect(rig.h.pill.stack.first?.holdsPaste == true && !rig.h.pill.holdsPaste, "the new one's stop leaves it")
        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && Self.card(rig) != nil && rig.pasted.count == 1 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.pasted.count == 1)
    }

    /// Its text came between the two presses: it goes to its card too, never into the field in front.
    @Test func aTextThatCameBetweenThePressesGoesToItsCard() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        c.secondPressWindow = 5
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        c.handle(.pttDown)
        c.handle(.pttUp)
        first.isOpen = true
        try await Task.sleep(for: .milliseconds(120))
        #expect(rig.pasted.isEmpty && Self.card(rig) == nil)
        c.handle(.pttDown)
        #expect(c.machine.isRecording)
        try await waitUntil { Self.card(rig) != nil }
        c.handle(.cancel)
        try await waitUntil { c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty)
    }

    /// fn pressed with another key (fn ←) or for hands-free (fn Space) wasn't a tap: the pill is dashed again.
    @Test(arguments: [HotkeyEvent.pttInterrupted, .handsFreeToggle])
    func anFnPressForSomethingElseLeavesThePillDashed(_ event: HotkeyEvent) async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        let before = cues.played.count
        c.handle(.pttDown)
        #expect(!rig.h.pill.holdsPaste)
        c.handle(event)
        #expect(c.machine.isRecording ? rig.h.pill.stack.first?.holdsPaste == true : rig.h.pill.holdsPaste)
        #expect(!cues.played.dropFirst(before).contains(.pasteTakenBack))
        if c.machine.isRecording { c.handle(.cancel) }
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty)
    }

    /// fn ↩ over two dashed pills is for the newest alone: it's solid with Send on (never flipped off because fn had
    /// turned it back on), with Send's sound only, and the older one is dashed again.
    @Test func aKeyOfThePressIsForTheNewestAlone() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        c.pressReturnOverride = { .pressed }
        c.returnDelay = .milliseconds(5)
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 2 }
        c.toggle(.send, on: try #require(rig.h.pill.tray?.dictation))
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.holdsPaste && rig.h.pill.stack.first?.holdsPaste == true)
        let before = cues.played.count
        c.handle(.pttDown)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.stack.first?.holdsPaste == false)
        c.handle(.send)
        #expect(!rig.h.pill.holdsPaste && rig.h.pill.sends)
        #expect(rig.h.pill.stack.first?.holdsPaste == true)
        c.handle(.pttUp)
        #expect(Array(cues.played.dropFirst(before)) == [.sendOn])
        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 && rig.pasted.count == 1 && Self.card(rig) != nil }
    }

    /// Canceled, that new dictation takes nothing back: the dashed one's text goes to its card.
    @Test func aCanceledNewDictationLeavesTheDashedOneHeld() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: Self.away)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        #expect(c.machine.isRecording)
        c.handle(.cancel)
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty)
    }

    /// While recording, a click is part of dictating (into another field, say): nothing changes, and the text is
    /// pasted as always. No click is listened for until the recording stops.
    @Test func aClickWhileRecordingChangesNothing() async throws {
        let first = RequestGate()
        first.isOpen = true
        let (rig, _, _, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        c.toggle(.send, on: .recording)
        #expect(!monitor.isWatching)
        c.clickedAway()
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.sends && !rig.h.pill.holdsPaste)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { rig.pasted.count == 1 && returns == 1 && c.machine.activeJobs == 0 }
        #expect(Self.card(rig) == nil)
        #expect(!monitor.isWatching)
    }

    /// A click away while a new dictation records holds the one on its way all the same, quietly: clicking into
    /// another field is part of dictating, and its ticks would be in the recording.
    @Test func aClickDuringANewRecordingHoldsTheOneOnItsWayQuietly() async throws {
        let first = RequestGate()
        let (rig, cues, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        SwitchModelControllerTests.hold(rig)
        #expect(c.machine.isRecording)
        let before = cues.played.count
        monitor.mouseDown(at: Self.away)
        #expect(rig.h.pill.stack.first?.holdsPaste == true, "the one on its way is held")
        #expect(!cues.played.dropFirst(before).contains(.pasteHeld), "quiet while recording")
        c.handle(.cancel)
        first.isOpen = true
        try await waitUntil { c.machine.activeJobs == 0 }
    }

    /// A click on the pill or a card is the app's own, even one the panel let through: nothing changes.
    @Test func aClickOnTheAppsOwnContentChangesNothing() async throws {
        let first = RequestGate()
        let pill = CGRect(x: 400, y: 20, width: 120, height: 40)
        let (rig, _, requests, monitor) = Self.make(first: first, own: { pill.contains($0) })
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        monitor.mouseDown(at: CGPoint(x: 450, y: 40))
        #expect(!rig.h.pill.holdsPaste && monitor.isWatching)
        first.isOpen = true
        try await waitUntil { rig.pasted.count == 1 && c.machine.activeJobs == 0 }
        #expect(Self.card(rig) == nil)
    }

    /// With the setting off, nothing is listened for and a click changes nothing: the text is pasted as before.
    @Test func withTheSettingOffItsPasted() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        rig.h.settings.holdsPasteAfterClick = false
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(!monitor.isWatching)
        c.clickedAway()
        #expect(!rig.h.pill.holdsPaste)
        first.isOpen = true
        try await waitUntil { rig.pasted.count == 1 && c.machine.activeJobs == 0 }
        #expect(Self.card(rig) == nil)
    }

    /// Switching to another app (⌘Tab, no click) while it's processed is a click away: the text waits on its card, and
    /// Send goes off.
    @Test func switchingAppsIsAClickAway() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        rig.h.pill.clickTray(.send)
        #expect(rig.h.pill.sends && monitor.isWatching)
        monitor.switchedApp()
        #expect(rig.h.pill.holdsPaste && !rig.h.pill.sends)
        first.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty && returns == 0)
    }

    /// With the setting off the text is pasted wherever the user went, but Send's Return never follows it there: a click
    /// or an app switch turns Send off, and only a dictation that sends is listened for.
    @Test func withTheSettingOffSendStillGoesOffAway() async throws {
        let first = RequestGate()
        let (rig, _, requests, monitor) = Self.make(first: first)
        let c = rig.h.controller
        rig.h.settings.holdsPasteAfterClick = false
        var returns = 0
        c.returnDelay = .milliseconds(5)
        c.pressReturnOverride = { returns += 1; return .pressed }
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(!monitor.isWatching)
        rig.h.pill.clickTray(.send)
        #expect(monitor.isWatching)
        monitor.switchedApp()
        #expect(!rig.h.pill.holdsPaste && !rig.h.pill.sends)
        first.isOpen = true
        try await waitUntil { rig.pasted.count == 1 && c.machine.activeJobs == 0 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(returns == 0 && Self.card(rig) == nil)
    }

    /// Esc after a click cancels the dictation as always: no card, then or later.
    @Test func escAfterAClickCancels() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.clickedAway()
        c.handle(.cancel)
        #expect(c.machine.activeJobs == 0 && rig.notice("dictation.canceled") != nil)
        #expect(!rig.h.pill.holdsPaste || rig.h.pill.phase != .processing)
        first.isOpen = true
        try await Task.sleep(for: .milliseconds(60))
        #expect(Self.card(rig) == nil && rig.pasted.isEmpty)
    }

    /// Polish after a click sends it again with Polish, as without one; the polished message comes up on the card.
    @Test func polishAfterAClickResendsAndTheCardHasIt() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = Self.make(first: first)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.clickedAway()
        rig.h.pill.clickTray(.polish)
        #expect(rig.h.pill.polishes && rig.h.pill.holdsPaste)
        try await waitUntil { requests.gemini.count == 2 }
        #expect(requests.prompt(1) == Polish.prompt)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(first.wasCancelled)
        #expect(Self.card(rig)?.transcript == "Polished words.")
        #expect(rig.pasted.isEmpty)
        #expect(rig.h.history.entries.first?.currentKind == .polish(by: .geminiFlash))
    }

    /// A dictation that fails after a click fails as always: its notice with Retry, no card.
    @Test func aFailureShowsAsAlways() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = Self.make(first: first, fails: true)
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        c.clickedAway()
        first.isOpen = true
        try await waitUntil { rig.h.history.entries.first?.status == .failed && c.machine.activeJobs == 0 }
        #expect(rig.h.toasts.notices.contains { $0.actions.contains { $0.kind == .retry } })
        #expect(Self.card(rig) == nil)
    }

    /// Gemini refuses a dictation: its notice offers GigaAM v3 beside Retry, and that button transcribes the saved
    /// recording with GigaAM and pastes it.
    @Test func aRefusalCanGoToGigaAMInstead() async throws {
        let (rig, _, requests) = R.make { engine, _, _ in
            if engine.isGemini { throw AppError.openRouterRefused("Gemini refused to complete this request") }
            return "gigaam words"
        }
        let c = rig.h.controller
        R.dictate(rig)
        try await waitUntil { rig.h.history.entries.first?.status == .failed && c.machine.activeJobs == 0 }
        let notice = try #require(rig.h.toasts.notices.first { $0.dedupeKey == "error.openRouterRefused" })
        #expect(notice.actions.map(\.kind) == [.retry, .retryWith(.gigaam)])
        let gigaam = try #require(notice.actions.last)
        c.perform(gigaam, from: notice)
        try await waitUntil { rig.pasted == ["gigaam words"] && c.machine.activeJobs == 0 }
        #expect(requests.gigaam == 1 && requests.gemini.count == 1)
        #expect(rig.h.history.entries.first?.status == .success)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        try body(defaults)
    }

    /// On by default (an older build stored nothing), kept once turned off, and said in the diagnostics' settings line.
    @Test func theSettingIsOnByDefaultAndKept() throws {
        try withDefaults { defaults in
            let settings = AppSettings(defaults: defaults, microphoneProbe: { MicrophoneMigrationProbe() })
            #expect(settings.holdsPasteAfterClick)
            #expect(DiagnosticSettingsSummary(settings: settings, keySaved: false).line
                .contains("holdPasteAfterClick=on"))
            settings.holdsPasteAfterClick = false
            #expect(defaults.object(forKey: "tt.holdsPasteAfterClick") as? Bool == false)
            let again = AppSettings(defaults: defaults, microphoneProbe: { MicrophoneMigrationProbe() })
            #expect(!again.holdsPasteAfterClick)
            #expect(DiagnosticSettingsSummary(settings: again, keySaved: false).line
                .contains("holdPasteAfterClick=off"))
        }
    }
}
