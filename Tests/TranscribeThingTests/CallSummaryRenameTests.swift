import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

/// Renaming a call's speaker from its summary: a click on a name in its text or tasks opens the field for that speaker,
/// and one on the rest of a task still ticks it off.
@MainActor
@Suite(.serialized) struct CallSummaryRenameTests {
    static func call() -> CallRecord {
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Telegram", status: .done)
        call.transcript = CallTranscript(segments: [
            CallTranscript.Segment(start: 0, end: 2, side: .remote, speaker: "Participant 1", text: "Hello."),
            CallTranscript.Segment(start: 3, end: 5, side: .local, speaker: "Аня", text: "Hi."),
        ])
        return call
    }

    /// There's something to click only when the summary names one of the call's speakers.
    @Test func theHintNeedsAName() {
        let call = Self.call()
        #expect(CallSummaryText.mentionsSpeakers(call, CallSummary(summary: "Договорились с {{Аня|Аней}}.")))
        #expect(CallSummaryText.mentionsSpeakers(call, CallSummary(tasks: [CallTask(owner: "Participant 1", text: "Call")])))
        #expect(!CallSummaryText.mentionsSpeakers(call, CallSummary(summary: "Nothing about {{Bob}}.", keyPoints: ["Rain"])))
    }

    /// Takes a click in a window that isn't active, as the app's window does once it is.
    private final class Host<Content: View>: NSHostingView<Content> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// Clicks along a view's first line, in a window off every screen, closing the field each time: whose it was, by x.
    private func clicks(on view: some View, call: CallRecord, width: CGFloat,
                        each: (Int) -> Void = { _ in }) async -> [Int: String] {
        var opened: [Int: String] = [:]
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: width, height: 24),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for x in stride(from: 6, to: Int(width), by: 12) {
            each(x)
            window.contentView = Host(rootView: view.speakerRenaming(in: call)
                .environment(\.speakerRenameOpened) { opened[x] = $0 }
                .frame(width: width, height: 24, alignment: .topLeading))
            window.orderFrontRegardless()
            try? await Task.sleep(for: .milliseconds(30))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: CGFloat(x), y: 15), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)!)
                try? await Task.sleep(for: .milliseconds(6))
            }
        }
        window.orderOut(nil)
        return opened
    }

    @Test func aTasksNamesRenameAndTheRestTicksIt() async {
        let call = Self.call(), slots = CallSpeakerPalette.slots(call.transcript)
        let task = CallTask(owner: "Participant 1", text: "Send the notes to {{Аня|Ане}} by Friday")
        var at = 0, ticked: Set<Int> = []
        let opened = await clicks(on: CallSummaryParts.task(call, task, slots: slots) { _ in ticked.insert(at) }, call: call,
                                  width: 330) { at = $0 }
        #expect(Set(opened.values) == ["Participant 1", "Аня"])
        #expect(ticked.count > 10 && ticked.isDisjoint(with: opened.keys), "a click does one or the other: \(opened) \(ticked)")
    }

    @Test func aNameInTheTextRenames() async {
        let call = Self.call(), slots = CallSpeakerPalette.slots(call.transcript)
        let opened = await clicks(on: CallSummaryParts.bullet(call, "We asked {{Аня|Аню}} about it", slots: slots), call: call,
                                  width: 200)
        #expect(Set(opened.values) == ["Аня"] && opened.count <= 4, "\(opened)")
    }
}
