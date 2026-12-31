import Foundation
import Testing
@testable import TranscribeThing

/// What comes up over the pill and the player: their buttons' tooltips, and what steps aside for them.
@MainActor
@Suite(.serialized) struct PillHintTests {
    private static func model(_ phase: PillPhase) -> PillModel {
        let model = PillModel(settings: .inMemory(), levelMeter: .preview(level: 0.5))
        model.timing.controlTooltipDelay = 0.02
        model.phase = phase
        return model
    }

    /// A hands-free button's tooltip comes after its delay; up, it goes to the next button at once, across the gap
    /// between them too. It goes at once as the pointer leaves the pill, or as the recording ends.
    @Test func aTooltipGoesFromButtonToButton() async throws {
        let model = Self.model(.locked)
        model.timing.trayHintCarryOver = 30
        let tooltips = model.controlTooltips
        model.setPointerInside(true)
        model.setHoveredControl(.pause)
        #expect(tooltips.shown == nil, "not at once")
        try await waitUntil { tooltips.shown == .pause }
        #expect(!tooltips.carriesOver)
        model.setHoveredControl(nil)
        #expect(tooltips.shown == .pause, "the gap between two buttons")
        model.setHoveredControl(.stop)
        #expect(tooltips.shown == .stop && tooltips.carriesOver, "straight over, no delay")
        model.setPointerInside(false)
        #expect(tooltips.shown == nil && model.hoveredControl == nil)

        model.setPointerInside(true)
        model.setHoveredControl(.stop)
        #expect(tooltips.shown == nil, "back on the pill: the delay again")
        try await waitUntil { tooltips.shown == .stop }
        model.phase = .processing
        #expect(tooltips.shown == nil && model.hoveredControl == nil)
    }

    /// The player's buttons have the same tooltips: off a button it stays a moment, off the player it goes at once.
    @Test func thePlayersButtonsHaveTooltips() async throws {
        let model = Self.model(.rest)
        model.reader = ReaderPillState(isLoading: false)
        model.timing.trayHintCarryOver = 0.02
        let tooltips = model.readerTooltips
        model.setPointerOverReader(true, button: .playPause)
        #expect(tooltips.shown == nil, "not at once")
        try await waitUntil { tooltips.shown == .playPause }
        model.setPointerOverReader(true, button: nil)
        try await waitUntil { tooltips.shown == nil }
        model.setPointerOverReader(true, button: .summary)
        try await waitUntil { tooltips.shown == .summary }
        model.setPointerOverReader(false, button: nil)
        #expect(tooltips.shown == nil)
    }

    /// A player's button says what a click on it does now.
    @Test func thePlayersButtonsSayWhatTheyDo() {
        let reading = ReaderPillState(isLoading: false, speed: 1.25)
        #expect(ReaderCommand.allCases.map { $0.label(for: reading) }
            == ["Pause", "Back 10 Seconds", "Speed: 1.25×", "Read a Summary", "Stop"])
        let ended = ReaderPillState(isSummary: true, isLoading: false, isPlaying: false,
                                    ended: ToastCountdown(total: 10, remaining: 7, resumedAt: nil))
        #expect(ReaderCommand.allCases.map { $0.label(for: ended) }
            == ["Play Again", "Back 10 Seconds", "Speed: 1×", "Read the Whole Text", "Close"])
    }

    /// The count of the selected words steps aside while the tray's card or a hands-free button's tooltip is up over the
    /// same place. Paste now has no card, so the count stays.
    @Test func theCountStepsAsideForAHint() {
        let model = PillModel.preview(phase: .locked)
        let chip = PillSelectionChip(toggle: .write, words: 25)
        model.selectionChip = chip
        model.tray = PillTrayState(dictation: .recording, writes: true)
        func hint() -> PillHint? { PillCanvasView(model: model, toasts: .preview([])).hint }
        #expect(hint() == .selection(chip))
        model.showTray(.bottom, hovering: PillTrayButton(owner: .bottom, toggle: .write))
        #expect(hint() == nil, "the tray's card")
        model.showTray(.bottom, hovering: PillTrayButton(owner: .bottom, toggle: .pasteNow))
        #expect(hint() == .selection(chip))
        model.showTray(nil)
        model.showControlTooltip(.pause)
        #expect(hint() == nil, "a hands-free button's tooltip")
        model.resetPointer()
        #expect(hint() == .selection(chip))
    }

    /// The count's wider pill would slide the tray's buttons from under the pointer: while the tray is open the wave
    /// stays, and the count comes once it closes. A count already up stays.
    @Test func theTokenCountWaitsForTheTrayToClose() async throws {
        let model = Self.model(.processing)
        model.timing.counterDelay = 0.05
        model.tray = PillTrayState(dictation: .processing(UUID()))
        model.showTray(.bottom)
        model.tokenCount = PillTokenCount(phase: .thinking, tokens: 480)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!model.showsCounter)
        model.showTray(nil)
        try await waitUntil { model.showsCounter }
        model.showTray(.bottom)
        #expect(model.showsCounter)
    }
}
