import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

/// Read Aloud's player in a real window: the regions its buttons report are where they're drawn, so a click on one
/// is that button's.
@MainActor
@Suite(.serialized) struct ReaderPillRegionsTests {
    @Test func theButtonsReportWhereTheyAre() async throws {
        let model = PillModel.preview(phase: .rest, level: 0)
        model.reader = ReaderPillState(isLoading: false, isPlaying: true, progress: 0.3)
        let regions = PillHitRegions()
        let host = NSHostingView(rootView: PillCanvasView(model: model, toasts: .preview([]), regions: regions))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: PillCanvasMetrics.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await waitUntil { regions.reader != nil }
        model.setPointerOverReader(true, button: nil)
        try await waitUntil { regions.readerButtons.count == ReaderCommand.allCases.count && regions.readerTray != nil }
        // Let the tray's spring settle, then read again.
        try await Task.sleep(for: .milliseconds(600))
        let reader = try #require(regions.reader)
        let tray = try #require(regions.readerTray)
        let wave = try #require(regions.readerWave)
        let stop = try #require(regions.readerButtons[.stop]), pause = try #require(regions.readerButtons[.playPause])
        // On the player, as hands-free's X and finish button: Stop, the bars, Pause.
        #expect(stop.maxX <= wave.minX && wave.maxX <= pause.minX)
        #expect([stop, wave, pause].allSatisfy { reader.contains(CGPoint(x: $0.midX, y: $0.midY)) })
        #expect(abs(stop.height - PillMetrics.buttonSize) < 0.5 && abs(pause.height - PillMetrics.buttonSize) < 0.5)
        let buttons = ReaderCommand.tray.compactMap { regions.readerButtons[$0] }
        #expect(buttons.count == ReaderCommand.tray.count)
        // Left to right, beside the player, inside the tray.
        #expect(zip(buttons, buttons.dropFirst()).allSatisfy { $0.maxX <= $1.minX + 0.5 })
        #expect(buttons.allSatisfy { tray.contains(CGPoint(x: $0.midX, y: $0.midY)) })
        #expect(buttons.first.map { $0.minX > reader.maxX - PillMetrics.hoverMargin - 1 } == true)
        // Speed says another step after each click, and Summary stays where it was, never under the pointer.
        for speed in ReadAloudSpeed.steps {
            model.reader?.speed = speed
            try await Task.sleep(for: .milliseconds(60))
            #expect(regions.readerButtons[.summary] == buttons.last)
        }
    }

    /// One click reaches the player twice (the controller on mouse down, the SwiftUI button on mouse up): it does its
    /// thing once. Two clicks do it twice.
    @Test func aClickIsAnsweredOnce() {
        let model = PillModel.preview(phase: .rest, level: 0)
        var done: [ReaderCommand] = []
        model.onReaderCommand = { done.append($0) }
        model.pressReader(.playPause, byController: true, now: 10)
        model.pressReader(.playPause, byController: false, now: 10.1)
        #expect(done == [.playPause])
        model.pressReader(.playPause, byController: true, now: 10.5)
        model.pressReader(.playPause, byController: false, now: 10.6)
        #expect(done == [.playPause, .playPause])
        model.pressReader(.speed, byController: false, now: 20)
        model.pressReader(.summary, byController: true, now: 20.1)
        #expect(done == [.playPause, .playPause, .speed, .summary])
    }
}
