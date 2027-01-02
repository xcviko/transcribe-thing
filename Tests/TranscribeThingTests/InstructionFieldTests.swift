import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

/// What's in Instruct's field, and how it goes to Gemini.
@MainActor
@Suite struct InstructionDraftTests {
    /// The typed part goes after the prompt (and after the selection), in its own tags; with nothing typed the prompt is
    /// what it was.
    @Test func thePromptCarriesWhatWasTyped() {
        #expect(Write.prompt(selection: nil, addition: nil) == Write.prompt)
        #expect(Write.prompt(selection: "Draft.", addition: nil) == Write.prompt(selection: "Draft."))
        let typed = Write.prompt(selection: "Draft.", addition: "Link: example.com/a")
        #expect(typed.hasPrefix(Write.prompt(selection: "Draft.")))
        #expect(typed.contains("<typed>\nLink: example.com/a\n</typed>"))
        #expect(!Write.prompt.contains("<typed>"))
    }

    /// Spaces and line breaks alone are nothing typed.
    @Test func blanksAreNoAddition() {
        #expect(InstructionDraft().addition == nil)
        #expect(InstructionDraft(text: " \n ").addition == nil)
        #expect(InstructionDraft(text: " Short. \n").addition == "Short.")
    }

    /// Dictated text goes in at the cursor, or in place of what's selected, and the cursor lands after it.
    @Test func dictatedTextGoesInAtTheCursor() {
        let draft = InstructionDraft()
        draft.insert("  В дружеском тоне.  ")
        #expect(draft.text == "В дружеском тоне.")
        #expect(draft.selection == NSRange(location: 17, length: 0))
        draft.insert("Без эмодзи.")
        #expect(draft.text == "В дружеском тоне. Без эмодзи.")

        draft.typed("Short and friendly", selection: NSRange(location: 5, length: 0))
        draft.insert("clear")
        #expect(draft.text == "Short clear and friendly")
        #expect(draft.selection == NSRange(location: 11, length: 0))

        draft.typed("Two lines", selection: NSRange(location: 0, length: 3))
        draft.insert("Three")
        #expect(draft.text == "Three lines")
        let count = draft.insertions
        draft.insert(" \n")
        #expect(draft.text == "Three lines" && draft.insertions == count, "nothing said is nothing put in")
    }

    /// Between what's there and a dictated addition: a period after words with no end, a space after a sentence, a new
    /// line after a link or an address, which a period would become a part of.
    @Test func whatJoinsTheTwo() {
        #expect(InstructionDraft.joint(after: "", atEnd: true) == "")
        #expect(InstructionDraft.joint(after: "Short. ", atEnd: true) == "")
        #expect(InstructionDraft.joint(after: "Short.", atEnd: true) == " ")
        #expect(InstructionDraft.joint(after: "short and clear", atEnd: true) == ". ")
        #expect(InstructionDraft.joint(after: "short and clear", atEnd: false) == " ")
        #expect(InstructionDraft.joint(after: "see example.com/a", atEnd: true) == "\n")
        #expect(InstructionDraft.joint(after: "to team@example.com", atEnd: true) == "\n")
    }

    /// The keyboard goes to the field as it comes up and when the user turned to it again, not because a text landed in
    /// it, and not before the selected text has been read.
    @Test func whenItTakesTheKeyboard() {
        let draft = InstructionDraft()
        func field(_ stage: InstructionField.Stage, ready: Bool = true) -> InstructionField {
            InstructionField(draft: draft, stage: stage, isReady: ready)
        }
        #expect(field(.recording).takesKeyboard(after: nil))
        #expect(!field(.recording, ready: false).takesKeyboard(after: nil))
        #expect(field(.recording).takesKeyboard(after: field(.recording, ready: false)))
        #expect(field(.waiting).takesKeyboard(after: field(.recording)))
        #expect(field(.listening).takesKeyboard(after: field(.waiting)))
        #expect(!field(.transcribing).takesKeyboard(after: field(.listening)))
        #expect(!field(.waiting).takesKeyboard(after: field(.transcribing)))
    }

    /// The check comes with the end of the recording, and can't be pressed while something is on its way into the field.
    @Test func theCheckIsThereOnceItWaits() {
        let stages: [(InstructionField.Stage, Bool, Bool)] = [
            (.recording, false, false), (.waiting, true, true), (.listening, true, false), (.transcribing, true, false),
        ]
        for (stage, shows, can) in stages {
            let field = InstructionField(draft: InstructionDraft(), stage: stage)
            #expect(field.showsConfirm == shows && field.canConfirm == can)
        }
    }

    /// It grows with its text to six lines and no further.
    @Test func itGrowsToSixLines() async throws {
        let model = PillModel(settings: .inMemory(), levelMeter: .preview(level: 0))
        let draft = InstructionDraft()
        model.field = InstructionField(draft: draft, stage: .waiting)
        let host = NSHostingView(rootView: InstructionFieldCanvas(model: model, toasts: ToastCenter()))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let one = InstructionFieldMetrics.textHeight(lines: 1) + 2 * InstructionFieldMetrics.inset
        try await waitUntil { abs(model.fieldHeight - one) < 0.5 }
        draft.insert("first\nsecond\nthird")
        let three = InstructionFieldMetrics.textHeight(lines: 3) + 2 * InstructionFieldMetrics.inset
        try await waitUntil { host.layoutSubtreeIfNeeded(); return abs(model.fieldHeight - three) < 0.5 }
        draft.insert((1...12).map { "line \($0)" }.joined(separator: "\n"))
        let six = InstructionFieldMetrics.textHeight(lines: 6) + 2 * InstructionFieldMetrics.inset
        try await waitUntil { host.layoutSubtreeIfNeeded(); return abs(model.fieldHeight - six) < 0.5 }
    }
}

/// The cards over the tray's wand and pencil, in a window: where the pointer finds them.
@MainActor
@Suite(.serialized) struct TrayCardRegionTests {
    static func button(_ toggle: PillToggle) -> PillTrayButton { PillTrayButton(owner: .bottom, toggle: toggle) }

    /// On from the wand to the pencil with the cards up, only Instruct's card and row are there to point at: Polish's
    /// stayed behind, and the pointer going up to Instruct's card brought Polish's back.
    @Test func onlyTheCardThatIsUpCanBePointedAt() async throws {
        let model = PillModel.preview(phase: .listening, level: 0)
        model.tray = PillTrayState(dictation: .recording)
        let regions = PillHitRegions()
        let host = NSHostingView(rootView: PillCanvasView(model: model, toasts: .preview([]), regions: regions))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: PillCanvasMetrics.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        model.showTray(.bottom, hovering: Self.button(.polish))
        try await waitUntil { regions.trayMenus[Self.button(.polish)] != nil
            && regions.trayButtons[Self.button(.polishInstructed)] != nil }
        // Send's has no row, and is there to point at too, for its "i".
        model.setHoveredTrayButton(Self.button(.send))
        try await waitUntil { regions.trayMenus.keys.map(\.toggle) == [.send] && regions.trayInfos[Self.button(.send)] != nil }
        // The tray's spring.
        try await Task.sleep(for: .milliseconds(500))
        let send = try #require(regions.trayMenus[Self.button(.send)]), button = try #require(regions.trayButtons[Self.button(.send)])
        #expect(send.minX < button.minX && send.maxX > button.maxX, "right over its button")
        #expect(abs(send.maxY - (try #require(regions.trays[.bottom])).minY) < 1, "down to the tray, with no gap")
        #expect(send.contains(try #require(regions.trayInfos[Self.button(.send)]).insetBy(dx: 3, dy: 3)))
        for (toggle, row, other) in [(PillToggle.write, PillToggle.addInstructions, PillToggle.polishInstructed),
                                     (.polish, .polishInstructed, .addInstructions)] {
            model.setHoveredTrayButton(Self.button(toggle))
            try await waitUntil { regions.trayMenus[Self.button(toggle)] != nil && regions.trayButtons[Self.button(row)] != nil }
            #expect(regions.trayMenus.keys.map(\.toggle) == [toggle])
            #expect(regions.trayButtons[Self.button(other)] == nil)
        }
        model.setHoveredTrayButton(nil)
        try await waitUntil { regions.trayMenus.isEmpty && regions.trayInfos.isEmpty }
        #expect(regions.trayButtons.keys.allSatisfy { $0.toggle.cardOf == nil })
    }

    /// The pointer on a card's "i" brings up what the button does; off it, on another button or off the cards it goes.
    @Test func theInfoIsUpWhileThePointerIsOnTheI() {
        let model = PillTrayModelTests.model(.listening)
        model.tray = PillTrayState(dictation: .recording)
        model.setHoveredTrayInfo(Self.button(.polish))
        #expect(model.hoveredTrayInfo == nil, "no card out")
        model.showTray(.bottom, hovering: Self.button(.polish))
        model.setHoveredTrayInfo(Self.button(.polish))
        #expect(model.hoveredTrayInfo == Self.button(.polish))
        model.setHoveredTrayButton(Self.button(.polishInstructed))
        #expect(model.hoveredTrayInfo == Self.button(.polish), "the same card")
        model.setHoveredTrayInfo(nil)
        #expect(model.hoveredTrayInfo == nil)
        model.setHoveredTrayInfo(Self.button(.polish))
        model.setHoveredTrayButton(Self.button(.write))
        #expect(model.hoveredTrayInfo == nil)
    }

    /// The way from the pencil up to Instruct's card goes over Polish and Send. Along the tray, down or past the card is
    /// not that way.
    @Test func theWayUpToACard() {
        // Screen coordinates: the tray 70 wide under its right end, the pencil at 0, 0.
        let card = CGRect(x: -197, y: 13, width: 210, height: 90)
        func heads(_ path: [CGPoint], step: TimeInterval = 0.01) -> Bool {
            var aim = PillTrayAim()
            var last = false
            for (i, point) in path.enumerated() { last = aim.headsTo(card, at: point, now: 100 + Double(i) * step) }
            return last
        }
        func line(to end: CGPoint) -> [CGPoint] { (0...6).map { CGPoint(x: end.x * Double($0) / 6, y: end.y * Double($0) / 6) } }
        #expect(heads(line(to: CGPoint(x: -30, y: 9))), "over Polish, to the middle of the row")
        #expect(heads(line(to: CGPoint(x: 0, y: 10))), "straight up")
        #expect(heads([.zero, CGPoint(x: -8, y: 4), CGPoint(x: -12, y: 4)]), "one sideways step of a diagonal")
        #expect(!heads(line(to: CGPoint(x: -24, y: 0))), "along the tray, to Polish")
        #expect(!heads(line(to: CGPoint(x: -24, y: -5))), "down")
        #expect(!heads(line(to: CGPoint(x: 20, y: 5))), "past its right end")
        #expect(!heads([.zero, CGPoint(x: -24, y: 7), CGPoint(x: -24, y: 7)], step: 0.2), "stopped there")
        var aim = PillTrayAim()
        #expect(!aim.headsTo(nil, at: .zero, now: 1) && !aim.headsTo(nil, at: CGPoint(x: 0, y: 5), now: 1.01), "no card out")
    }

    /// On its way up, the pointer crosses Polish and Instruct's card stays; stopped on Polish, Polish's comes. Along the
    /// tray it comes at once, as before.
    @Test func crossingAButtonOnTheWayUpKeepsTheCard() async throws {
        let model = PillTrayModelTests.model(.listening)
        model.timing.trayHintAim = 0.05
        model.tray = PillTrayState(dictation: .recording)
        model.showTray(.bottom, hovering: Self.button(.write))
        model.setHoveredTrayButton(Self.button(.polish), headsToCard: true)
        #expect(model.trayHint == Self.button(.write) && model.hoveredTrayButton == Self.button(.polish))
        model.setHoveredTrayButton(nil, headsToCard: true)
        model.setHoveredTrayButton(Self.button(.write), headsToCard: true)
        #expect(model.trayHint == Self.button(.write), "it got to the card")
        model.setHoveredTrayButton(Self.button(.addInstructions))
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.trayHint?.card == Self.button(.write))

        model.setHoveredTrayButton(Self.button(.polish), headsToCard: true)
        try await waitUntil { model.trayHint == Self.button(.polish) }
        model.setHoveredTrayButton(Self.button(.write))
        #expect(model.trayHint == Self.button(.write), "along the tray: at once")
    }
}

/// Where the field stands over the pill, in windows as the app's: one canvas for the pill, one for the field.
@MainActor
@Suite(.serialized) struct InstructionFieldPlaceTests {
    /// The field runs from the pill's left end to the tray's right one. Done talking, all three stay where they were,
    /// also with an addition dictated under them.
    @Test func itsAsWideAsThePillAndItsTray() async throws {
        let model = PillModel.preview(phase: .locked, level: 0)
        model.tray = PillTrayState(dictation: .recording, writes: true, canSend: false)
        let draft = InstructionDraft()
        model.field = InstructionField(draft: draft, stage: .recording)
        let regions = PillHitRegions(), toasts = ToastCenter()
        let host = NSHostingView(rootView: ZStack {
            PillCanvasView(model: model, toasts: toasts, regions: regions)
            InstructionFieldCanvas(model: model, toasts: toasts, regions: regions)
        })
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: PillCanvasMetrics.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await waitUntil { regions.field != nil && regions.pill != nil && regions.trays[.bottom] != nil }
        // The tray's spring.
        try await Task.sleep(for: .milliseconds(500))
        let field = try #require(regions.field), pill = try #require(regions.pill)
        let tray = try #require(regions.trays[.bottom])
        let cancel = try #require(regions.controls[.cancel]), check = try #require(regions.controls[.stop])
        #expect(regions.controls[.resume] == nil && model.hasControls)
        #expect(abs(field.minX - (pill.minX + PillMetrics.hoverMargin)) < 1, "\(field) over \(pill)")
        #expect(abs(field.maxX - tray.maxX) < 1, "\(field) over \(tray)")
        #expect(abs(field.height - (pill.height - 2 * PillMetrics.hoverMargin)) < 0.5, "as tall with one line as the pill")

        let key = UUID()
        let waits = PillTrayState(dictation: .processing(key), writes: true, waitsForCheck: true)
        model.phase = .processing
        model.waitingLength = "0:16"
        model.tray = waits
        model.field = InstructionField(draft: draft, stage: .waiting)
        try await Task.sleep(for: .milliseconds(600))
        #expect(abs((regions.field?.minX ?? 0) - field.minX) < 1 && abs((regions.field?.maxX ?? 0) - field.maxX) < 1)
        #expect(abs((regions.pill?.minX ?? 0) - pill.minX) < 1 && abs((regions.trays[.bottom]?.maxX ?? 0) - tray.maxX) < 1)
        // The X stays where it was; Continue ends where the check did, and Pause and the check are gone.
        #expect(regions.pill == pill && regions.controls[.cancel] == cancel && model.hasControls)
        let resume = try #require(regions.controls[.resume])
        #expect(abs(resume.maxX - check.maxX) < 1 && resume.width > check.width && resume.minX > cancel.maxX + 30)
        #expect(regions.controls[.stop] == nil && regions.controls[.pause] == nil)

        model.phase = .listening
        model.waitingLength = nil
        model.tray = nil
        model.setStack([PillStackItem(key: key, choice: .gemini, tray: waits, waitingLength: "0:16")])
        model.field = InstructionField(draft: draft, stage: .listening)
        try await waitUntil { regions.trays[.stacked(key)] != nil }
        try await Task.sleep(for: .milliseconds(600))
        #expect(abs((regions.field?.minX ?? 0) - field.minX) < 1 && abs((regions.field?.maxX ?? 0) - field.maxX) < 1)
        #expect(abs((regions.trays[.stacked(key)]?.maxX ?? 0) - tray.maxX) < 1)
        #expect(regions.controls.isEmpty && !model.hasControls, "an addition is being dictated: no buttons above it")
        #expect(model.stackModels[key]?.hasControls == false)
    }
}

/// Clicks on the pill of an instruction that waits, in a window as the app's.
@MainActor
@Suite(.serialized) struct WaitingPillClickTests {
    @Test func itsButtonsTakeClicks() async throws {
        let model = PillModel.preview(phase: .locked, level: 0)
        model.field = InstructionField(draft: InstructionDraft(), stage: .recording)
        var clicks: [PillControl] = []
        model.onCancel = { clicks.append(.cancel) }
        model.onContinue = { clicks.append(.resume) }
        model.onStop = { clicks.append(.stop) }
        let regions = PillHitRegions()
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: PillCanvasMetrics.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PillCanvasView(model: model, toasts: ToastCenter(), regions: regions))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await waitUntil { regions.controls[.stop] != nil }
        model.phase = .processing
        model.waitingLength = "0:16"
        model.field?.stage = .waiting
        try await waitUntil { regions.controls[.resume] != nil && regions.controls[.stop] == nil }
        try await Task.sleep(for: .milliseconds(500))
        for control in [PillControl.resume, .cancel] {
            let rect = try #require(regions.controls[control])
            // Near its left end: all of Continue's capsule counts, not its middle alone.
            let point = CGPoint(x: rect.minX + 5, y: PillCanvasMetrics.size.height - rect.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0)))
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        #expect(clicks == [.resume, .cancel])
    }
}

/// Instruct finished, canceled by Esc and brought back by Undo, in a window as the app's.
@MainActor
@Suite(.serialized) struct TrayAfterUndoTests {
    @Test(arguments: [100, 1000]) func itsButtonsTakeClicks(pause: Int) async throws {
        let gate = RequestGate()
        let (rig, _, requests) = InstructionFieldTests.make(gate: gate)
        let c = rig.h.controller, model = rig.h.pill
        let regions = PillHitRegions()
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: PillCanvasMetrics.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PillCanvasView(model: model, toasts: rig.h.toasts, regions: regions))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func buttons() -> Set<PillToggle> { Set(regions.trayButtons.keys.filter { $0.owner == .bottom }.map(\.toggle)) }
        c.handle(.handsFreeToggle)
        try await Task.sleep(for: .milliseconds(300))
        c.toggle(.write, on: .recording)
        try await Task.sleep(for: .milliseconds(500))
        #expect(regions.trays[.bottom] != nil && buttons() == [.send, .polish, .write], "recording")
        InstructionFieldTests.finish(rig)
        try await waitUntil { requests.made.count == 1 }
        try await Task.sleep(for: .milliseconds(500))
        #expect(regions.trays[.bottom] != nil && buttons() == [.send, .polish, .write], "processing")
        c.handle(.cancel)
        try await Task.sleep(for: .milliseconds(pause))
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.isRecording && model.showsTray(.bottom))
        try await Task.sleep(for: .milliseconds(900))
        #expect(regions.trays[.bottom] != nil, "recording on")
        #expect(buttons() == [.send, .polish, .write], "recording on")
        #expect(Set(regions.controls.keys) == [.cancel, .pause, .stop], "recording on")
        c.handle(.cancel)
        try await waitUntil { regions.controls.isEmpty && regions.trayButtons.isEmpty && regions.trays.isEmpty }
    }
}

/// The field's keyboard, in a window as the app's.
@MainActor
@Suite(.serialized) struct InstructionFieldKeyboardTests {
    final class Presses {
        var confirms = 0
        var closes = 0
    }

    static func make(_ text: String = "") throws -> (InstructionNSTextView, InstructionDraft, Presses, PillPanel) {
        let model = PillModel(settings: .inMemory(), levelMeter: .preview(level: 0))
        let draft = InstructionDraft(text: text), presses = Presses()
        model.onFieldConfirm = { presses.confirms += 1 }
        model.onFieldEsc = { presses.closes += 1 }
        model.field = InstructionField(draft: draft, stage: .waiting)
        let panel = PillPanel(size: PillCanvasMetrics.size, takesKeyboard: true)
        let host = NSHostingView(rootView: InstructionFieldCanvas(model: model, toasts: ToastCenter()))
        host.frame = CGRect(origin: .zero, size: PillCanvasMetrics.size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        return (try #require(Self.textView(in: host)), draft, presses, panel)
    }

    static func textView(in view: NSView) -> InstructionNSTextView? {
        (view as? InstructionNSTextView) ?? view.subviews.lazy.compactMap(textView(in:)).first
    }

    static func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                      isARepeat: false, keyCode: code))
    }

    /// Only the field's window can take the keyboard; the pill's never does.
    @Test func onlyItsWindowTakesTheKeyboard() throws {
        let (view, _, _, panel) = try Self.make()
        #expect(panel.canBecomeKey && !panel.canBecomeMain && panel.styleMask.contains(.nonactivatingPanel))
        #expect(!PillPanel(size: PillCanvasMetrics.size).canBecomeKey)
        #expect(panel.firstResponder === view, "typing needs no click first")
    }

    /// What's typed is the draft's at once. Return is the check, Shift Return a new line, Esc a step back, and Tab nothing.
    @Test func itsKeys() throws {
        let (view, draft, presses, panel) = try Self.make("Short")
        view.insertText(" and clear", replacementRange: view.selectedRange())
        #expect(draft.text == "Short and clear" && draft.selection.location == 15)
        view.keyDown(with: try Self.key(36, "\r", .shift))
        #expect(draft.text == "Short and clear\n" && presses.confirms == 0)
        view.keyDown(with: try Self.key(36, "\r"))
        #expect(draft.text == "Short and clear\n" && presses.confirms == 1)
        view.keyDown(with: try Self.key(48, "\t"))
        #expect(draft.text == "Short and clear\n")
        view.keyDown(with: try Self.key(53, "\u{1b}"))
        #expect(presses.closes == 1 && presses.confirms == 1)
        withExtendedLifetime(panel) {}
    }

    /// A scroller only past six lines, where there's something to scroll: it flashed each time the text went on to the
    /// next line. Never the wide one a plugged-in mouse brings.
    @Test func itScrollsOnlyPastSixLines() async throws {
        let (view, draft, _, panel) = try Self.make()
        let scroll = try #require(view.enclosingScrollView)
        #expect(!scroll.hasVerticalScroller)
        for line in 1...8 {
            view.insertText(line == 1 ? "1" : "\n\(line)", replacementRange: view.selectedRange())
            #expect(scroll.hasVerticalScroller == (line > 6), "line \(line)")
        }
        scroll.scrollerStyle = .legacy
        #expect(scroll.scrollerStyle == .overlay && draft.text.hasSuffix("8"))
        view.selectAll(nil)
        view.insertText("one", replacementRange: view.selectedRange())
        #expect(!scroll.hasVerticalScroller)
        withExtendedLifetime(panel) {}
    }

    /// ⌘A and ⌘Z without the app's menu, on a Russian layout too. ⌘Z takes back a dictated addition as one step.
    @Test func itsShortcutsWorkOnARussianLayout() async throws {
        let (view, draft, _, panel) = try Self.make()
        draft.insert("Без эмодзи.")
        try await waitUntil { view.string == "Без эмодзи." }
        #expect(view.performKeyEquivalent(with: try Self.key(0, "ф", .command)))
        #expect(view.selectedRange() == NSRange(location: 0, length: 11) && draft.selection.length == 11)
        #expect(view.performKeyEquivalent(with: try Self.key(6, "я", .command)))
        #expect(view.string.isEmpty && draft.text.isEmpty)
        withExtendedLifetime(panel) {}
    }
}

/// Instruct's dashes, its field while it records, and the instruction that waits for the check.
@MainActor
@Suite(.serialized) struct InstructionFieldTests {
    typealias Switch = SwitchModelControllerTests
    typealias Rig = DictationResumeTests.Rig

    /// A rig on Gemini: Instruct's answers are `answer`, anything else says "addition <n>", n from 1. The requests are
    /// kept in order; `gate`, when closed, holds them all.
    static func make(gate: RequestGate? = nil, selection: String? = nil) -> (Rig, Switch.Cues, Requests) {
        var additions = 0
        let (rig, cues, requests) = ProcessingRig.make { _, prompt, _ in
            var number = 0
            if prompt == nil { additions += 1; number = additions }
            if let gate { try await gate.wait() }
            return prompt == nil ? "addition \(number)." : "<message>Written.</message>"
        }
        rig.h.controller.selectionOverride = { selection }
        rig.h.controller.keyboardReturnDelay = .milliseconds(5)
        return (rig, cues, requests)
    }

    /// Holds the talk key and clicks "With additional instructions" on Instruct's card.
    static func openField(_ rig: Rig) {
        Switch.hold(rig)
        rig.h.controller.toggle(.addInstructions, on: .recording)
    }

    /// Two seconds of speech, then the pill's check (the field made the hold hands-free).
    static func finish(_ rig: Rig) {
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        rig.h.controller.send(.pillStop)
    }

    /// An instruction of two seconds waiting in its field with `text` typed.
    static func wait(_ rig: Rig, typed text: String = "") async throws {
        openField(rig)
        let draft = try #require(rig.h.pill.field?.draft)
        if !text.isEmpty { draft.typed(text, selection: NSRange(location: (text as NSString).length, length: 0)) }
        finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
    }

    /// Two seconds into the field with the talk key.
    static func dictateAddition(_ rig: Rig) {
        rig.h.controller.handle(.pttDown)
        rig.h.controller.send(.timer(.arming))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        rig.h.controller.handle(.pttUp)
    }

    static func card(_ rig: Rig) -> Notice? { WriteControllerTests.card(rig) }

    // MARK: Never pasted

    /// Instruct's pill is dashed from the moment it comes on, without the held paste's sound, and stays so while Gemini
    /// writes, on a pill of its own too. A click on it changes nothing. Off again, the outline is solid.
    @Test func itsPillIsDashedAtOnceAndAClickChangesNothing() async throws {
        let gate = RequestGate()
        let (rig, cues, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        Switch.hold(rig)
        #expect(!rig.h.pill.isNeverPasted)
        c.toggle(.write, on: .recording)
        #expect(rig.h.pill.isNeverPasted && !rig.h.pill.holdsPaste)
        c.toggle(.write, on: .recording)
        #expect(!rig.h.pill.isNeverPasted)
        c.toggle(.write, on: .recording)
        WriteControllerTests.letGo(rig)
        try await waitUntil { requests.gemini.count == 1 }
        #expect(rig.h.pill.phase == .processing && rig.h.pill.isNeverPasted)
        rig.h.pill.onClick?()
        #expect(rig.h.pill.isNeverPasted && !rig.h.pill.holdsPaste && c.machine.activeJobs == 1)
        #expect(!cues.played.contains(.pasteHeld))

        Switch.hold(rig)
        let stacked = try #require(rig.h.pill.stack.first)
        #expect(stacked.tray.writes && !stacked.holdsPaste && !rig.h.pill.isNeverPasted)
        rig.h.pill.onStackClick?(stacked.key)
        #expect(c.machine.activeJobs == 1 && rig.h.pill.stack.first?.holdsPaste == false)
        c.handle(.cancel)
        gate.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(rig.pasted.isEmpty)
    }

    // MARK: While it records

    /// The card's row turns Instruct on and opens the field. The hold becomes hands-free without a sound, so letting the
    /// key go doesn't end it.
    @Test func theRowOpensTheFieldAndKeepsRecording() throws {
        let (rig, cues, _) = Self.make()
        let c = rig.h.controller
        Self.openField(rig)
        #expect(c.isWriting && rig.h.pill.tray?.writes == true && rig.h.pill.isNeverPasted)
        #expect(c.machine.mode == .handsFree && !cues.played.contains(.lock))
        let field = try #require(rig.h.pill.field)
        #expect(field.stage == .recording && !field.showsConfirm && field.draft.text.isEmpty)
        #expect(rig.h.pill.selectionChip == nil, "the field has that place")
        c.handle(.pttUp)
        #expect(c.machine.isRecording && rig.h.pill.field != nil)
        c.send(.pillCancel)
        #expect(rig.h.pill.field == nil)
    }

    /// The selected text is read first: the keyboard stays with its app until then.
    @Test func theSelectionIsReadBeforeItTakesTheKeyboard() async throws {
        let (rig, _, _) = Self.make(selection: "Short draft.")
        let c = rig.h.controller
        Self.openField(rig)
        #expect(rig.h.pill.field?.isReady == false)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        #expect(c.writeSelection == "Short draft.")
        c.send(.pillCancel)
    }

    /// The X while it records takes the field away alone: the recording goes on, and its end sends it at once, without
    /// what was typed. Opened again, the field still has the text.
    @Test func closingTheFieldLeavesTheRecording() async throws {
        let (rig, _, requests) = Self.make()
        let c = rig.h.controller
        Self.openField(rig)
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        rig.h.pill.onFieldClose?()
        #expect(rig.h.pill.field == nil && c.machine.isRecording && c.isWriting)
        c.toggle(.addInstructions, on: .recording)
        #expect(rig.h.pill.field?.draft.text == "Short.")
        rig.h.pill.onFieldClose?()
        Self.finish(rig)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt])
    }

    /// Instruct off takes its field with it, and so does Polish, which takes its place.
    @Test func instructOffClosesTheField() {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        Self.openField(rig)
        c.toggle(.write, on: .recording)
        #expect(rig.h.pill.field == nil && !c.isWriting && c.machine.isRecording)
        c.toggle(.addInstructions, on: .recording)
        #expect(rig.h.pill.field != nil)
        c.toggle(.polish, on: .recording)
        #expect(rig.h.pill.field == nil && c.isPolishing)
        c.send(.pillCancel)
    }

    // MARK: Waiting for the check

    /// Done talking with the field open, nothing is sent: the pill says how long it is and waits, its tray beside it as it was, and the
    /// menu bar shows nothing going on. The check sends what was said and what was typed in one request.
    @Test func nothingIsSentUntilTheCheck() async throws {
        let (rig, _, requests) = Self.make(selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        rig.h.pill.field?.draft.typed("Link: example.com/a", selection: NSRange(location: 19, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        try await Task.sleep(for: .milliseconds(40))
        #expect(requests.made.isEmpty && c.machine.activeJobs == 1)
        #expect(rig.h.pill.phase == .processing && rig.h.pill.waitingLength == "0:02" && rig.h.pill.isNeverPasted)
        #expect(rig.h.pill.showsTray(.bottom) && rig.h.pill.tray?.writes == true, "the tray stays beside it")
        #expect(PillToggle.allCases.allSatisfy { rig.h.pill.tray?.isEnabled($0) == false }, "with nothing to press")
        #expect(c.activity == .idle)
        #expect(!rig.h.hotkeys.isProcessing, "no keys of a dictation on its way")

        rig.h.pill.onFieldConfirm?()
        #expect(rig.h.pill.field == nil && rig.h.pill.waitingLength == nil && c.activity == .processing)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft.", addition: "Link: example.com/a")])
        #expect(Self.card(rig)?.transcript == "Written." && rig.pasted.isEmpty)
    }

    /// The check works with an empty field too: it's Instruct as ever.
    @Test func anEmptyFieldIsSentAsIs() async throws {
        let (rig, _, requests) = Self.make()
        try await Self.wait(rig)
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil }
        #expect(requests.gemini == [Write.prompt])
    }

    /// Return in the field while it records finishes the recording, as the pill's check does; a second Return sends it.
    @Test func returnFinishesThenSends() async throws {
        let (rig, _, requests) = Self.make()
        Self.openField(rig)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        rig.h.pill.onFieldConfirm?()
        #expect(!rig.h.controller.machine.isRecording)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        #expect(requests.made.isEmpty)
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil }
    }

    /// Silence with nothing typed is no dictation. With something typed it goes to Gemini: the words are all there.
    @Test func typedTextGoesEvenWithASilentRecording() async throws {
        for typed in ["", "Write a short hello."] {
            let (rig, _, requests) = Self.make()
            Self.openField(rig)
            rig.h.pill.field?.draft.typed(typed, selection: NSRange(location: 0, length: 0))
            rig.h.recorder.next = Recording(samples: Array(repeating: 0, count: 16_000 * 2), speech: SpeechStats(
                voicedSeconds: 0, peakDBFS: -120, isSilent: true))
            rig.now += 2
            rig.h.controller.send(.pillStop)
            try await waitUntil { rig.h.pill.field?.stage == .waiting }
            rig.h.pill.onFieldConfirm?()
            try await waitUntil { rig.h.controller.machine.activeJobs == 0 }
            #expect(requests.gemini.count == (typed.isEmpty ? 0 : 1))
            #expect((Self.card(rig) != nil) == !typed.isEmpty)
        }
    }

    // MARK: Dictating into the field

    /// The talk key while it waits records at once, no aiming press first. What's said lands in the field, is never
    /// pasted, and the check is off meanwhile.
    @Test func theTalkKeyDictatesIntoTheField() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short")
        #expect(!c.aimsAtDictationsOnTheirWay)
        c.handle(.pttDown)
        c.send(.timer(.arming))
        #expect(c.machine.isRecording && rig.h.pill.field?.stage == .listening)
        #expect(rig.h.pill.stack.map(\.waitingLength) == ["0:02"], "the instruction stands above the recording")
        #expect(rig.h.pill.tray == nil && !rig.h.pill.isNeverPasted)
        rig.h.pill.onFieldConfirm?()
        #expect(c.machine.isRecording && requests.made.isEmpty)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.made.count == 1 }
        #expect(rig.h.pill.field?.stage == .transcribing && rig.h.pill.field?.canConfirm == false)
        rig.h.pill.onFieldConfirm?()
        #expect(requests.made.count == 1)
        gate.isOpen = true
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        #expect(rig.h.pill.field?.draft.text == "Short. addition 1.")
        #expect(requests.gemini == [nil], "an ordinary dictation's request")
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.prompt(1) == Write.prompt(selection: nil, addition: "Short. addition 1."))
        #expect(rig.pasted.isEmpty)
    }

    /// Two additions, the second said while the first is transcribed, land in the order they were said.
    @Test func additionsLandInOrder() async throws {
        let first = RequestGate()
        var number = 0
        let (rig, _, _) = ProcessingRig.make { _, _, _ in
            number += 1
            let mine = number
            if mine == 1 { try await first.wait() }
            return "addition \(mine)."
        }
        rig.h.controller.selectionOverride = { nil }
        try await Self.wait(rig)
        Self.dictateAddition(rig)
        try await waitUntil { number == 1 }
        Self.dictateAddition(rig)
        try await waitUntil { number == 2 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.h.pill.field?.draft.text == "")
        first.isOpen = true
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        #expect(rig.h.pill.field?.draft.text == "addition 1. addition 2." && rig.pasted.isEmpty)
        rig.h.pill.onCancel?()
    }

    /// Polish, Instruct and Send have nothing to do in an addition: their keys say so and change nothing.
    @Test func theKeysSayItGoesIntoTheField() async throws {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        try await Self.wait(rig)
        c.handle(.pttDown)
        c.send(.timer(.arming))
        for (event, title) in [(HotkeyEvent.polish, "Polish"), (.write, "Instruct"), (.send, "Send")] {
            c.handle(event)
            #expect(rig.h.pill.keyHint == "No \(title) here: this goes into the field")
        }
        #expect(!c.isPolishing && !c.isWriting && c.machine.isRecording)
        c.handle(.cancel)
        rig.h.pill.onCancel?()
    }

    // MARK: Canceling

    /// The field's X once the instruction waits gives up what's in the field alone: the instruction is sent as if there
    /// had been no field, and nothing says it was canceled.
    @Test func theFieldsXSendsTheInstructionWithoutIt() async throws {
        let (rig, cues, requests) = Self.make(selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        cues.played.removeAll()
        rig.h.pill.onFieldClose?()
        #expect(rig.h.pill.field == nil && rig.h.pill.waitingLength == nil && c.machine.activeJobs == 1)
        #expect(!cues.played.contains(.cancel) && rig.notice("dictation.canceled") == nil)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft.")] && rig.notice("dictation.canceled") == nil)
    }

    /// The field's X isn't the way out for good: until the text is there, "With additional instructions" stops the request
    /// and brings the field back with what was in it. Its check sends both.
    @Test func theFieldOpensAgainAfterItsX() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate, selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        #expect(rig.h.pill.tray?.canAddInstructions == false, "it's open")
        rig.h.pill.onFieldClose?()
        try await waitUntil { requests.made.count == 1 }
        let tray = try #require(rig.h.pill.tray)
        #expect(rig.h.pill.field == nil && tray.canAddInstructions && tray.writes)

        c.toggle(.addInstructions, on: tray.dictation)
        #expect(rig.h.pill.field?.stage == .waiting && rig.h.pill.field?.draft.text == "Short.")
        #expect(rig.h.pill.waitingLength == "0:02" && c.machine.activeJobs == 1)
        // The stopped request's answer changes nothing.
        gate.isOpen = true
        try await Task.sleep(for: .milliseconds(60))
        #expect(rig.h.pill.field?.stage == .waiting && Self.card(rig) == nil)

        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft."), Write.prompt(selection: "Draft.", addition: "Short.")])
        #expect(rig.pasted.isEmpty && rig.notice("dictation.canceled") == nil)
    }

    /// Closed while it still records, and only missed once it's on its way: the field is back with its text too.
    @Test func theFieldClosedWhileRecordingOpensAgainOnItsWay() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        Self.openField(rig)
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        rig.h.pill.onFieldClose?()
        Self.finish(rig)
        try await waitUntil { requests.made.count == 1 }
        c.toggle(.addInstructions, on: try #require(rig.h.pill.tray).dictation)
        #expect(rig.h.pill.field?.stage == .waiting && rig.h.pill.field?.draft.text == "Short.")
        // And closed and opened once more.
        rig.h.pill.onFieldClose?()
        try await waitUntil { requests.made.count == 2 }
        c.toggle(.addInstructions, on: try #require(rig.h.pill.tray).dictation)
        #expect(rig.h.pill.field?.draft.text == "Short.")
        gate.isOpen = true
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt, Write.prompt, Write.prompt(selection: nil, addition: "Short.")])
    }

    /// A dictation on its way without Instruct: the row turns it on, as it does while recording, and nothing is pasted.
    /// Not while another one records: what's said then would have two places to go.
    @Test func theRowTurnsInstructOnForADictationOnItsWay() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        c.handle(.pttDown)
        c.send(.timer(.arming))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.pttUp)
        try await waitUntil { requests.made.count == 1 }
        let tray = try #require(rig.h.pill.tray)
        #expect(!tray.writes && tray.canAddInstructions)
        c.handle(.handsFreeToggle)
        #expect(c.machine.isRecording && rig.h.pill.stack.first?.tray.canAddInstructions == false)
        c.toggle(.addInstructions, on: tray.dictation)
        #expect(rig.h.pill.field == nil)
        c.handle(.cancel)
        c.toggle(.addInstructions, on: tray.dictation)
        #expect(rig.h.pill.field?.stage == .waiting && rig.h.pill.tray?.writes == true)
        gate.isOpen = true
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [nil, Write.prompt] && rig.pasted.isEmpty)
    }

    /// An addition being dictated goes with the field, never transcribed, and the instruction is sent without it.
    @Test func theFieldsXDropsTheAdditionBeingDictated() async throws {
        let (rig, cues, requests) = Self.make()
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short.")
        c.handle(.pttDown)
        c.send(.timer(.arming))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        cues.played.removeAll()
        rig.h.pill.onFieldClose?()
        #expect(!c.machine.isRecording && rig.h.pill.field == nil && c.machine.activeJobs == 1)
        c.handle(.pttUp)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.made.count == 1 && requests.gemini == [Write.prompt] && rig.pasted.isEmpty)
        #expect(!cues.played.contains(.cancel) && rig.notice("dictation.canceled") == nil)
    }

    /// So does one on its way into the field: what comes of it later is pasted nowhere.
    @Test func theFieldsXDropsTheAdditionOnItsWay() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        try await Self.wait(rig)
        Self.dictateAddition(rig)
        try await waitUntil { requests.made.count == 1 }
        #expect(rig.h.pill.field?.stage == .transcribing)
        rig.h.pill.onFieldClose?()
        #expect(rig.h.pill.field == nil && c.machine.activeJobs == 1)
        gate.isOpen = true
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        // The first is the addition's own.
        #expect(requests.gemini == [nil, Write.prompt] && rig.pasted.isEmpty)
        #expect(rig.notice("dictation.canceled") == nil)
    }

    /// The pill's X takes back what was said last: an addition being recorded, then one on its way, then the instruction
    /// itself. The instruction stays through the first two.
    @Test func thePillsXCancelsTheAdditionFirst() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short.")
        c.handle(.pttDown)
        c.send(.timer(.arming))
        rig.now += 2
        rig.h.pill.onCancel?()
        #expect(!c.machine.isRecording && rig.h.pill.field?.stage == .waiting)
        Self.dictateAddition(rig)
        try await waitUntil { requests.made.count == 1 }
        rig.h.pill.onCancel?()
        #expect(rig.h.pill.field?.stage == .waiting && c.machine.activeJobs == 1)
        #expect(rig.h.pill.field?.draft.text == "Short.")
        rig.h.pill.onCancel?()
        #expect(rig.h.pill.field == nil && c.machine.activeJobs == 0)
        #expect(rig.notice("dictation.canceled")?.title == "Instruction canceled")
    }

    /// The instruction canceled while it waited, then Undo: it waits again with its recording, the selected text and
    /// what was in the field.
    @Test func undoBringsTheWaitingInstructionBack() async throws {
        let (rig, _, requests) = Self.make(selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        rig.h.pill.onCancel?()
        #expect(rig.h.pill.field == nil)
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(!c.machine.isRecording && rig.h.pill.field?.stage == .waiting)
        #expect(rig.h.pill.field?.draft.text == "Short." && rig.h.pill.waitingLength == "0:02")
        #expect(requests.made.isEmpty)
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft.", addition: "Short.")])
    }

    /// Canceled while it records, then Undo: it records on, and the field is back with its text.
    @Test func undoWhileRecordingBringsTheFieldBack() async throws {
        let (rig, _, requests) = Self.make()
        let c = rig.h.controller
        Self.openField(rig)
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.cancel)
        #expect(rig.h.pill.field == nil && !c.machine.isRecording)
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.isRecording && c.isWriting)
        #expect(rig.h.pill.field?.stage == .recording && rig.h.pill.field?.draft.text == "Short.")
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil }
        #expect(requests.gemini == [Write.prompt(selection: nil, addition: "Short.")])
    }

    /// An addition canceled and brought back goes into the field again. Another dictation's Undo waits for the
    /// instruction to be sent or canceled: it would have gone into the field.
    @Test func undoWhileAnInstructionWaits() async throws {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        let other = DictationResumeTests.speech(seconds: 2)
        rig.h.recorder.next = other
        rig.holdThenEsc(2)
        let undoOther = try #require(rig.notice("dictation.canceled"))
        try await Self.wait(rig)
        rig.h.toasts.post(undoOther)
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(!c.machine.isRecording)
        #expect(rig.notice("dictation.canceled")?.body == "Send or cancel your instruction first, then Undo.")

        c.handle(.pttDown)
        c.send(.timer(.arming))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        c.handle(.cancel)
        #expect(rig.notice("dictation.canceled")?.body != "Send or cancel your instruction first, then Undo.")
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.isRecording && rig.h.pill.field?.stage == .listening)
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        #expect(rig.h.pill.field?.draft.text == "addition 1." && rig.pasted.isEmpty)
        rig.h.pill.onCancel?()
    }

    /// Its request failed: Retry sends the recording with what was typed again.
    @Test func retryKeepsWhatWasTyped() async throws {
        var fails = true
        let (rig, _, requests) = ProcessingRig.make { engine, prompt, _ in
            if fails { throw AppError.timeout(engine) }
            return ProcessingRig.gemini(prompt)
        }
        let c = rig.h.controller
        c.selectionOverride = { nil }
        try await Self.wait(rig, typed: "Short.")
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { rig.h.history.entries.first?.status == .failed && c.machine.activeJobs == 0 }
        let failure = try #require(rig.h.toasts.notices.first { $0.actions.contains { $0.kind == .retry } })
        fails = false
        let sent = requests.gemini.count
        rig.h.toasts.perform(try #require(failure.actions.first { $0.kind == .retry }), on: failure)
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.prompt(sent) == Write.prompt(selection: nil, addition: "Short."))
        #expect(rig.h.pill.field == nil, "sent already: it doesn't wait again")
    }

    // MARK: The keyboard

    /// A dictation from before the field came up is ready while the keyboard is in it: it would be pasted there, so it
    /// waits, and goes once the keyboard is back with the app.
    @Test func anOlderPasteWaitsForTheKeyboard() async throws {
        let first = RequestGate()
        let (rig, _, requests, _) = ClickAwayTests.make(first: first)
        let c = rig.h.controller
        c.selectionOverride = { nil }
        c.keyboardReturnDelay = .milliseconds(5)
        ProcessingRig.dictate(rig)
        try await waitUntil { requests.gemini.count == 1 }
        Self.openField(rig)
        rig.h.pill.isFieldFocused = true
        first.isOpen = true
        try await waitUntil { rig.h.pill.stack.first?.isReady == true }
        #expect(rig.pasted.isEmpty)
        rig.h.pill.isFieldFocused = false
        try await waitUntil { rig.pasted == ["plain words"] }
        #expect(c.machine.isRecording)
        c.send(.pillCancel)
    }

    /// Esc goes a step back, wherever the keyboard is: an addition on its way goes first, then the instruction that waits
    /// records on, with its field as it was, and then it's canceled. Undo brings it back recording.
    @Test(arguments: [false, true]) func escGoesAStepBack(focused: Bool) async throws {
        let gate = RequestGate()
        let (rig, cues, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short.")
        rig.h.pill.isFieldFocused = focused
        try await waitUntil { rig.h.hotkeys.onlyWaits == !focused }
        #expect(rig.h.hotkeys.isBusy, "Esc is the app's")
        Self.dictateAddition(rig)
        try await waitUntil { requests.made.count == 1 }
        #expect(!rig.h.hotkeys.onlyWaits)
        c.handle(.cancel)
        #expect(rig.h.pill.field?.stage == .waiting && c.machine.activeJobs == 1)
        rig.h.toasts.dismiss(dedupeKey: "dictation.canceled")
        cues.played.removeAll()
        c.handle(.cancel)
        #expect(c.machine.mode == .handsFree && c.isWriting && c.machine.activeJobs == 0 && cues.played == [.lock])
        #expect(rig.h.pill.field?.stage == .recording && rig.h.pill.field?.draft.text == "Short.")
        #expect(rig.h.recorder.lastPrefix?.duration == 2 && rig.notice("dictation.canceled") == nil)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 1)
        rig.now += 1
        c.handle(.cancel)
        #expect(!c.machine.isRecording && rig.h.pill.field == nil && !rig.h.hotkeys.isBusy && !rig.h.hotkeys.onlyWaits)
        #expect(cues.played == [.lock, .cancel] && rig.notice("dictation.canceled")?.title == "Dictation canceled")
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(rig.h.pill.field?.stage == .recording && rig.h.pill.field?.draft.text == "Short.")
        #expect(rig.h.recorder.lastPrefix?.duration == 3)
        c.handle(.cancel)
        #expect(!c.machine.isRecording && rig.h.pill.field == nil)
    }

    /// Gone back to recording by Esc, it's an instruction as before: finished, it waits, and Esc goes back again.
    @Test func backToRecordingItCanBeFinishedAgain() async throws {
        let (rig, _, requests) = Self.make()
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short.")
        c.handle(.cancel)
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting && rig.h.pill.waitingLength == "0:04" }
        c.handle(.cancel)
        #expect(c.machine.isRecording)
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting && rig.h.pill.waitingLength == "0:06" }
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: nil, addition: "Short.")])
    }

    /// With the keyboard in a field opened while recording, Esc takes away the field alone; the next one cancels.
    @Test func escInAFieldJustOpenedClosesItAlone() {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        Self.openField(rig)
        rig.h.pill.isFieldFocused = true
        c.handle(.cancel)
        #expect(rig.h.pill.field == nil && c.machine.isRecording && c.isWriting)
        rig.h.pill.isFieldFocused = false
        c.handle(.cancel)
        #expect(!c.machine.isRecording)
    }

    /// The mic doesn't start: there's no recording to go back to, and Esc still gets out, with Undo.
    @Test func escWithoutAMicCancels() async throws {
        let (rig, _, _) = Self.make()
        try await Self.wait(rig, typed: "Short.")
        rig.h.recorder.startError = .noMicrophone
        rig.h.controller.handle(.cancel)
        #expect(!rig.h.controller.machine.isRecording && rig.h.controller.machine.activeJobs == 0 && rig.h.pill.field == nil)
        #expect(rig.notice("dictation.canceled")?.title == "Instruction canceled")
    }

    // MARK: The pill's buttons

    /// The pill's X cancels the instruction that waits. While it records, it cancels the recording.
    @Test func thePillsXCancelsTheWaitingInstruction() async throws {
        let (rig, cues, requests) = Self.make()
        try await Self.wait(rig, typed: "Short.")
        cues.played.removeAll()
        rig.h.pill.onCancel?()
        #expect(rig.h.pill.field == nil && rig.h.controller.machine.activeJobs == 0 && cues.played == [.cancel])
        #expect(rig.notice("dictation.canceled")?.title == "Instruction canceled")
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(rig.h.pill.field?.stage == .waiting && rig.h.pill.field?.draft.text == "Short.")
        rig.h.pill.onCancel?()
        Self.openField(rig)
        rig.h.pill.onCancel?()
        #expect(!rig.h.controller.machine.isRecording && rig.h.pill.field == nil && requests.made.isEmpty)
    }

    /// Continue records on, its audio first and the clock where it was, with the selected text and the field as they
    /// were. Finished, it waits again, and the check sends all of it in one request.
    @Test func continueRecordsOn() async throws {
        let (rig, _, requests) = Self.make(selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        let draft = try #require(rig.h.pill.field?.draft)
        draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        let starts = rig.h.recorder.starts
        rig.h.pill.onContinue?()
        #expect(!c.machine.isRecording, "the second click of a double one on the check")
        rig.now += 1
        // What's selected by now isn't the instruction's.
        c.selectionOverride = { "Something else." }
        rig.h.pill.onContinue?()
        #expect(c.machine.mode == .handsFree && c.machine.activeJobs == 0 && rig.h.recorder.starts == starts + 1)
        #expect(rig.h.recorder.lastPrefix?.duration == 2)
        let since = try #require(rig.h.pill.recordingStartedAt).timeIntervalSinceNow
        #expect(abs(since + 2) < 0.5, "the clock goes on from 0:02")
        #expect(rig.h.pill.field?.stage == .recording && rig.h.pill.field?.draft === draft && draft.text == "Short.")
        #expect(c.isWriting && c.writeSelection == "Draft." && rig.h.pill.tray?.writes == true)
        #expect(rig.h.pill.waitingLength == nil && requests.made.isEmpty)

        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting && rig.h.pill.waitingLength == "0:04" }
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft.", addition: "Short.")])
        #expect(rig.pasted.isEmpty)
    }

    /// Canceled after Continue, Undo brings back all of it, recording.
    @Test func undoAfterContinueKeepsAllOfIt() async throws {
        let (rig, _, _) = Self.make()
        let c = rig.h.controller
        try await Self.wait(rig, typed: "Short.")
        rig.now += 1
        rig.h.pill.onContinue?()
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 3)
        rig.now += 3
        c.handle(.cancel)
        #expect(!c.machine.isRecording && rig.h.pill.field == nil)
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(c.machine.isRecording && rig.h.recorder.lastPrefix?.duration == 5)
        #expect(rig.h.pill.field?.stage == .recording && rig.h.pill.field?.draft.text == "Short.")
        c.send(.pillCancel)
    }

    /// The mic doesn't start: its error shows, and the instruction waits as it did, still to send.
    @Test func continueWithoutAMicLeavesItWaiting() async throws {
        let (rig, _, requests) = Self.make(selection: "Draft.")
        let c = rig.h.controller
        Self.openField(rig)
        try await waitUntil { rig.h.pill.field?.isReady == true }
        rig.h.pill.field?.draft.typed("Short.", selection: NSRange(location: 6, length: 0))
        Self.finish(rig)
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        rig.now += 1
        rig.h.recorder.startError = .noMicrophone
        rig.h.pill.onContinue?()
        #expect(!c.machine.isRecording && c.machine.activeJobs == 1 && !rig.h.toasts.notices.isEmpty)
        #expect(rig.notice("dictation.canceled") == nil)
        #expect(rig.h.pill.field?.stage == .waiting && rig.h.pill.field?.draft.text == "Short.")
        rig.h.pill.onFieldConfirm?()
        try await waitUntil { Self.card(rig) != nil && c.machine.activeJobs == 0 }
        #expect(requests.gemini == [Write.prompt(selection: "Draft.", addition: "Short.")])
    }

    /// An addition on its way would lose its field: Continue waits for it.
    @Test func continueWaitsForAnAddition() async throws {
        let gate = RequestGate()
        let (rig, _, requests) = Self.make(gate: gate)
        let c = rig.h.controller
        try await Self.wait(rig)
        Self.dictateAddition(rig)
        try await waitUntil { requests.made.count == 1 }
        rig.now += 1
        rig.h.pill.onContinue?()
        #expect(!c.machine.isRecording && rig.h.pill.field?.stage == .transcribing)
        gate.isOpen = true
        try await waitUntil { rig.h.pill.field?.stage == .waiting }
        rig.h.pill.onContinue?()
        #expect(c.machine.isRecording && rig.h.pill.field?.draft.text == "addition 1.")
        c.send(.pillCancel)
    }
}
