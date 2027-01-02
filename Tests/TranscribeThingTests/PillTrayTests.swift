import Foundation
import Testing
@testable import TranscribeThing

/// The tray beside the pill and the pills stacked above it, as the model keeps them.
@MainActor
@Suite(.serialized) struct PillTrayModelTests {
    static func model(_ phase: PillPhase) -> PillModel {
        let model = PillModel(settings: .inMemory(), levelMeter: .preview(level: 0.5))
        model.timing.hoverIn = 0.01
        model.timing.controlTooltipDelay = 0.01
        model.phase = phase
        return model
    }

    /// One click on a tray button presses it once: when SwiftUI's Button also sees a click the controller answered, its
    /// press is that same click, and Send would go straight back on. Two clicks answered the same way are two.
    @Test func aClickSeenTwiceIsOnePress() {
        let model = Self.model(.processing)
        var presses: [PillToggle] = []
        model.onToggle = { toggle, _ in presses.append(toggle) }
        let pill = PillDictation.processing(UUID())
        model.pressTray(.send, on: pill, byController: true, now: 10)
        model.pressTray(.send, on: pill, byController: false, now: 10.05)
        #expect(presses == [.send], "the Button's echo of the controller's click")
        model.pressTray(.send, on: pill, byController: true, now: 12)
        model.pressTray(.send, on: pill, byController: true, now: 12.3)
        #expect(presses == [.send, .send, .send], "a real double click")
        model.pressTray(.polish, on: pill, byController: false, now: 12.4)
        #expect(presses.last == .polish, "another button")
        model.pressTray(.send, on: .processing(UUID()), byController: false, now: 12.5)
        #expect(presses.count == 5, "another pill's")
    }

    /// The pointer on a pill with a dictation opens its tray after the short dwell; leaving, it goes at once.
    @Test func theTrayOpensOnHoverAndGoesAtOnce() async throws {
        let model = Self.model(.listening)
        model.tray = PillTrayState(dictation: .recording)
        #expect(!model.showsTray(.bottom))
        model.setPointerOverTray(.bottom)
        try await waitUntil { model.showsTray(.bottom) }
        model.setPointerOverTray(nil)
        #expect(!model.showsTray(.bottom), "gone the moment the pointer left")
        model.setPointerOverTray(.bottom)
        #expect(!model.showsTray(.bottom), "back: the dwell again")
        try await waitUntil { model.showsTray(.bottom) }
    }

    /// No tray at rest or without a dictation's state, and none with the pill not on screen (Never).
    @Test func noTrayWithoutADictation() {
        let rest = Self.model(.rest)
        rest.tray = PillTrayState(dictation: .recording)
        rest.showTray(.bottom)
        #expect(!rest.showsTray(.bottom))
        let none = Self.model(.processing)
        none.showTray(.bottom)
        #expect(!none.showsTray(.bottom))
        let hidden = Self.model(.listening)
        hidden.tray = PillTrayState(dictation: .recording)
        hidden.isPresented = false
        hidden.showTray(.bottom)
        #expect(!hidden.showsTray(.bottom))
    }

    /// A hovered button's shortcut shows over it after a short dwell, and goes with the pointer; Polish and Instruct
    /// dimmed say why to VoiceOver, and so does Send with Instruct on.
    @Test func aButtonsHint() async throws {
        let model = Self.model(.processing)
        let button = PillTrayButton(owner: .bottom, toggle: .write)
        model.setHoveredTrayButton(button)
        #expect(model.hoveredTrayButton == button && model.trayHint == nil, "not at once")
        try await waitUntil { model.trayHint == button }
        #expect(!model.trayHintCarriesOver)
        // Up already: the next button's comes at once, even across the gap between them.
        model.setHoveredTrayButton(nil)
        let next = PillTrayButton(owner: .bottom, toggle: .polish)
        model.setHoveredTrayButton(next)
        #expect(model.trayHint == next && model.trayHintCarriesOver, "straight over, no dwell")
        model.setHoveredTrayButton(nil)
        try await waitUntil { model.trayHint == nil }
        model.setHoveredTrayButton(button)
        #expect(model.trayHint == nil, "after a while off the buttons, the dwell again")
        let local = PillTrayState(dictation: .processing(UUID()), rewrites: false)
        #expect(local.reason(.write) == "Gemini only" && local.reason(.send) == "It’s being pasted")
        #expect(!local.isEnabled(.polish) && !local.isEnabled(.write) && local.isEnabled(.send))
        let instructs = PillTrayState(dictation: .recording, writes: true, canSend: false)
        #expect(!instructs.isEnabled(.send) && instructs.reason(.send).contains("nothing to send"))
    }

    /// Three round buttons, in this order, and Paste now before them while it can paste.
    @Test func theTraysButtons() {
        #expect(PillTrayState(dictation: .recording).buttons == [.send, .polish, .write])
        #expect(PillTrayState(dictation: .processing(UUID()), canPasteNow: true).buttons
                == [.pasteNow, .send, .polish, .write])
    }

    /// The dashed bottom pill dims like a stacked one, and lights up while the pointer is on it or its tray; a solid or
    /// resting one never dims.
    @Test func theDashedPillDimsUntilPointedAt() async throws {
        let model = Self.model(.processing)
        try await waitUntil { model.visiblePhase == .processing }
        model.tray = PillTrayState(dictation: .processing(UUID()), holdsSend: true)
        #expect(!model.dims, "solid")
        model.holdsPaste = true
        #expect(model.dims)
        model.setPointerInside(true)
        try await waitUntil { !model.dims }
        model.setPointerInside(false)
        try await waitUntil { model.dims }
        model.showTray(.bottom)
        #expect(!model.dims, "its tray open")
        model.showTray(nil)
        model.phase = .rest
        try await waitUntil { model.visiblePhase == .rest }
        #expect(!model.dims, "the dictation left the pill")
    }

    /// Each stacked dictation gets a pill model of its own, drawing it processing with its own glyphs, edge and
    /// count; one that leaves the stack drops its model, and its open tray closes.
    @Test func eachStackedPillHasItsOwnModel() {
        let model = Self.model(.listening)
        let a = UUID(), b = UUID()
        model.setStack([
            PillStackItem(key: a, choice: .gemini, tray: PillTrayState(dictation: .processing(a), polishes: true)),
            PillStackItem(key: b, choice: .gigaam, tray: PillTrayState(dictation: .processing(b), rewrites: false),
                          holdsPaste: true),
        ])
        let first = try? #require(model.stackModels[a]), second = try? #require(model.stackModels[b])
        #expect(first?.visiblePhase == .processing && first?.polishes == true && first?.sessionModel == .gemini)
        #expect(second?.holdsPaste == true && second?.sessionModel == .gigaam)
        model.showTray(.stacked(b))
        #expect(model.showsTray(.stacked(b)) && model.trayState(.stacked(b))?.rewrites == false)
        model.setStack([model.stack[0]])
        #expect(model.stackModels[b] == nil && model.openTray == nil)
        #expect(model.stackModels[a] === first, "the same model as it was")
    }

    /// A dictation whose count ("~820 thinking") was on the bottom pill keeps it as it goes up onto the stack (the
    /// next one starts recording), and as it comes back down: no wave in its place while a new pill model waits out
    /// the delay again. One whose count was never shown still waits.
    @Test func aShownCountStaysWithItsDictation() async throws {
        let model = Self.model(.processing)
        model.timing.counterDelay = 0.05
        let a = UUID(), b = UUID()
        let count = PillTokenCount(phase: .thinking, tokens: 820)
        model.tray = PillTrayState(dictation: .processing(a))
        model.tokenCount = count
        try await waitUntil { model.showsCounter }
        model.timing.counterDelay = 30
        model.phase = .listening
        model.tokenCount = nil
        model.tray = PillTrayState(dictation: .recording)
        model.setStack([
            PillStackItem(key: a, choice: .gemini, tray: PillTrayState(dictation: .processing(a)), count: count),
            PillStackItem(key: b, choice: .gemini, tray: PillTrayState(dictation: .processing(b)), count: count),
        ])
        #expect(model.stackModels[a]?.showsCounter == true, "up on the stack, at once")
        #expect(model.stackModels[b]?.showsCounter == false, "never shown: it waits")
        model.phase = .processing
        model.tray = PillTrayState(dictation: .processing(a))
        model.tokenCount = count
        model.setStack([])
        #expect(model.showsCounter, "back down on the bottom pill, at once")
    }

    /// Stacked pills are small and dim, even with a button on, so the bottom one stands out; the one whose tray the
    /// pointer opened is full size until the pointer leaves.
    @Test func stackedPillsAreSmallUntilThePointerOpensOne() async throws {
        let model = Self.model(.listening)
        let a = UUID(), b = UUID()
        model.setStack([
            PillStackItem(key: a, choice: .gemini, tray: PillTrayState(dictation: .processing(a), sends: true)),
            PillStackItem(key: b, choice: .gemini, tray: PillTrayState(dictation: .processing(b))),
        ])
        #expect(model.isCompact(a) && model.isCompact(b))
        #expect(model.showsTray(.stacked(a)), "Send on shows its tray, small with it")
        model.setPointerOverTray(.stacked(b))
        try await waitUntil { !model.isCompact(b) }
        #expect(model.isCompact(a))
        model.setPointerOverTray(nil)
        #expect(model.isCompact(b))
    }

    /// Clicks on tray buttons go to the controller with the pill's dictation.
    @Test func aClickNamesItsDictation() {
        let model = Self.model(.processing)
        let key = UUID()
        model.tray = PillTrayState(dictation: .processing(key))
        var clicked: [(PillToggle, PillDictation)] = []
        model.onToggle = { clicked.append(($0, $1)) }
        model.clickTray(.send)
        #expect(clicked.count == 1 && clicked[0].0 == .send && clicked[0].1 == .processing(key))
    }

    /// The stack's height for the toasts: three small pills, room for one grown under the pointer, then "+N".
    @Test func theStacksHeight() {
        #expect(PillStackMetrics.height(for: 0) == 0)
        #expect(abs(PillStackMetrics.height(for: 1) - (PillStackMetrics.pillHeight + PillStackMetrics.gap)) < 0.001)
        #expect(abs(PillStackMetrics.height(for: 2) - (PillStackMetrics.pillHeight + PillStackMetrics.compactHeight
                + 2 * PillStackMetrics.gap)) < 0.001)
        #expect(abs(PillStackMetrics.height(for: 3) - (PillStackMetrics.height(for: 9)
                - PillStackMetrics.moreHeight - PillStackMetrics.gap)) < 0.001)
        #expect(PillCanvasView.toastBottomPadding(pillOnScreen: true, showsChip: false, stackHeight: 32)
                == PillCanvasMetrics.toastLift + 32)
    }

    /// The tray fits the canvas beside the widest pill.
    @Test func theTrayFitsBesideTheWidestPill() {
        let widest = PillVisual.locked(hours: true, polishes: true, sends: true).size.width
        #expect(widest / 2 + PillTrayMetrics.gap + PillTrayMetrics.width + 8 < PillCanvasMetrics.size.width / 2)
        // Paste now's wider tray is a ready pill's alone.
        #expect(PillVisual.ready.size.width / 2 + PillTrayMetrics.gap + PillTrayMetrics.widthWithPasteNow + 8
                < PillCanvasMetrics.size.width / 2)
        #expect(PillTrayMetrics.height <= PillMetrics.maxHeight)
    }
}

/// Polish, Send and Instruct are on the Shortcuts page and the pill both: fn P, fn ↩ and fn I by default.
@Suite struct ShortcutsPageRowsTests {
    @Test func theTraysRowsAreThere() {
        let actions = ShortcutAction.allCases.map(\.rawValue)
        #expect(actions == ["pushToTalk", "handsFree", "pasteLast", "switchModel", "polish", "addToDictionary",
                            "send", "write", "readAloud"])
        #expect(ShortcutBindings.defaults[.polish] == .fnP)
        #expect(ShortcutBindings.defaults[.send] == .fnReturn && ShortcutBindings.defaults[.write] == .fnI)
        #expect(ShortcutBindings.defaults[.readAloud] == .fnS)
    }
}
