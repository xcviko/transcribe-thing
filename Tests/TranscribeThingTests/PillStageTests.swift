import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

/// The app's own panel over a real dictation, with a pointer of the test's, out of the person's sight.
@MainActor private final class PillStage {
    let rig: DictationResumeTests.Rig
    let pill: PillController
    var at = CGPoint(x: -5000, y: -5000)
    var model: PillModel { rig.h.pill }

    init() {
        rig = InstructionFieldTests.make(gate: RequestGate()).0
        pill = PillController(model: rig.h.pill, toasts: rig.h.toasts, settings: rig.h.settings)
        pill.isOffstage = true
        pill.pointer = { [unowned self] in at }
        pill.start()
    }

    func end() {
        pill.fieldPanel?.orderOut(nil)
        pill.panel?.orderOut(nil)
    }

    func esc() {
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        rig.h.controller.handle(.cancel)
    }

    func undo() throws { try rig.click(.undoCancel, in: "dictation.canceled") }

    /// The pointer comes to the middle of `rect` (on the canvas).
    @discardableResult
    func move(to rect: CGRect) throws -> CGPoint {
        let panel = try #require(pill.panel)
        let inPanel = CGPoint(x: rect.midX, y: panel.frame.height - rect.midY)
        at = CGPoint(x: panel.frame.minX + inPanel.x, y: panel.frame.minY + inPanel.y)
        (panel.contentView as? PillHostingView<PillCanvasView>)?.onPointerActivity?()
        return inPanel
    }

    /// And clicks there.
    func click(_ rect: CGRect) throws {
        let panel = try #require(pill.panel), inPanel = try move(to: rect)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: inPanel, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0)))
        }
    }

    /// Where the pill takes the pointer, against where a canvas made afresh from the same state has it all.
    func misplaced() async throws -> [String] {
        let fresh = PillHitRegions()
        let window = NSWindow(contentRect: try #require(pill.panel).frame, styleMask: [.borderless], backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: PillCanvasView(model: model, toasts: rig.h.toasts, regions: fresh))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: PillCanvasMetrics.size)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        // Both are through with their springs.
        try await Task.sleep(for: .milliseconds(700))
        fresh.reread()
        try await Task.sleep(for: .milliseconds(120))
        let here = Self.places(pill.regions), there = Self.places(fresh)
        return Set(here.keys).union(there.keys).sorted().compactMap { name in
            if let a = here[name], let b = there[name], abs(a.minX - b.minX) <= 1, abs(a.minY - b.minY) <= 1,
               abs(a.width - b.width) <= 1, abs(a.height - b.height) <= 1 { return nil }
            return "\(name): \(here[name].map { "\($0)" } ?? "none"), drawn \(there[name].map { "\($0)" } ?? "nowhere")"
        }
    }

    private static func places(_ regions: PillHitRegions) -> [String: CGRect] {
        var all: [String: CGRect] = [:]
        all["pill"] = regions.pill
        for (key, rect) in regions.controls { all["control \(key)"] = rect }
        for (key, rect) in regions.trays { all["tray \(key)"] = rect }
        for (key, rect) in regions.trayButtons { all["button \(key.owner) \(key.toggle)"] = rect }
        for (key, rect) in regions.toasts { all["toast \(key)"] = rect }
        return all
    }
}

/// The pill takes the pointer where it's drawn, however fast it goes and comes back.
@MainActor
@Suite(.serialized) struct PillStageTests {
    /// Esc, Undo, and Esc back from a waiting instruction, each before the last one's animation is over.
    @Test(arguments: [40, 120, 250]) func escAndBackLeavesTheButtonsInPlace(pause: Int) async throws {
        let stage = PillStage()
        defer { stage.end() }
        let rig = stage.rig, c = rig.h.controller
        func step(_ act: () throws -> Void) async throws {
            try act()
            try await Task.sleep(for: .milliseconds(pause))
        }
        try await step { c.handle(.handsFreeToggle) }
        try await step { stage.esc() }
        try await step { try stage.undo() }
        #expect(c.machine.isRecording)
        #expect(try await stage.misplaced() == [], "after Undo")
        c.toggle(.addInstructions, on: .recording)
        try await step { InstructionFieldTests.finish(rig) }
        try await step { stage.esc() }
        #expect(c.machine.isRecording)
        #expect(try await stage.misplaced() == [], "back from waiting")
        // The X is where it's drawn.
        try stage.click(try #require(stage.pill.regions.controls[.cancel]))
        try await waitUntil { !c.machine.isRecording }
    }

    /// After the field's X the pointer finds "With additional instructions" on Instruct's card again, while the dictation
    /// records and once it's on its way, and its click brings the field back.
    @Test func theFieldsRowIsThereAgainAfterItsX() async throws {
        let stage = PillStage()
        defer { stage.end() }
        let rig = stage.rig, model = stage.model, regions = stage.pill.regions
        func clickTheRow() async throws {
            try await waitUntil { regions.pill != nil }
            try stage.move(to: try #require(regions.pill))
            let instruct = PillTrayButton(owner: .bottom, toggle: .write)
            let row = PillTrayButton(owner: .bottom, toggle: .addInstructions)
            try await waitUntil { regions.trayButtons[instruct] != nil }
            // The tray's spring.
            try await Task.sleep(for: .milliseconds(500))
            try stage.move(to: try #require(regions.trayButtons[instruct]))
            try await waitUntil { regions.trayButtons[row] != nil }
            try await Task.sleep(for: .milliseconds(200))
            try stage.click(try #require(regions.trayButtons[row]))
        }
        InstructionFieldTests.openField(rig)
        model.onFieldClose?()
        #expect(model.field == nil)
        try await clickTheRow()
        #expect(model.field?.stage == .recording)
        InstructionFieldTests.finish(rig)
        try await waitUntil { model.field?.stage == .waiting }
        model.onFieldClose?()
        #expect(model.field == nil && rig.h.controller.machine.activeJobs == 1)
        try await clickTheRow()
        #expect(model.field?.stage == .waiting && model.waitingLength != nil)
    }

    /// The check clicked, the pill narrows and a button of its tray slides under the pointer: its card stays down until
    /// the pointer moves.
    @Test func aButtonThatSlidUnderThePointerShowsNoCard() async throws {
        let stage = PillStage()
        defer { stage.end() }
        let rig = stage.rig
        rig.h.controller.handle(.handsFreeToggle)
        try await Task.sleep(for: .milliseconds(700))
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 2)
        rig.now += 2
        try stage.click(try #require(stage.pill.regions.controls[.stop]))
        #expect(!rig.h.controller.machine.isRecording)
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(80))
            #expect(stage.model.hoveredTrayButton == nil && stage.model.trayHint == nil)
        }
    }
}
