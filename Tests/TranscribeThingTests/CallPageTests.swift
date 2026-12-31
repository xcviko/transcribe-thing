import AppKit
import SwiftUI
import Testing
@testable import TranscribeThing

/// A call's page: copy buttons that confirm without moving, Transcribe Again's price, and a summary that stays while a new
/// one is made.
@MainActor
@Suite struct CallPageTests {
    private static func call() -> CallRecord {
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "Telegram", status: .done)
        call.transcript = CallTranscript(segments: [
            CallTranscript.Segment(start: 0, end: 2, side: .remote, speaker: "Participant 1", text: "Hello."),
            CallTranscript.Segment(start: 3, end: 5, side: .local, speaker: "Sam", text: "Hi."),
            CallTranscript.Segment(start: 6, end: 8, side: .remote, speaker: "Participant 1", text: "Shall we start?"),
            CallTranscript.Segment(start: 9, end: 11, side: .remote, speaker: "Аня", text: "Да."),
            CallTranscript.Segment(start: 12, end: 14, side: .local, speaker: "Sam", text: "Yes."),
        ])
        call.summary = CallSummary(summary: "{{Participant 1}} and {{Аня|Аней}} agreed to ship on Friday.",
                                   keyPoints: ["Long files are slow."])
        return call
    }

    private func size(_ label: some View) -> CGSize {
        NSHostingView(rootView: Button(action: {}, label: { label }).controlSize(.small)).fittingSize
    }

    @Test func aCopyButtonKeepsItsSizeWhenItConfirms() {
        let copy = size(CopyLabel(title: "Copy")), images = size(CopyImagesLabel(copied: nil))
        #expect(size(CopyLabel(title: "Copy", copied: true)) == copy)
        #expect(images.height == copy.height, "side by side, as tall as each other")
        for count in [1, 2, 9] {
            #expect(size(CopyImagesLabel(copied: count)) == images, "\(count) copied")
        }
    }

    @Test func transcribeAgainSaysWhereToAndAboutHowMuch() {
        #expect(CallToolbar.transcribeAgainHelp(.geminiNeon, estimate: 0.124)
                == "Transcribe Again, with Gemini 4 Neon · about $0.12")
        #expect(CallToolbar.transcribeAgainHelp(.geminiNeon, estimate: nil) == "Transcribe Again, with Gemini 4 Neon")
    }

    /// The summary looks its speakers up in the first phrases alone: the same people, in the same colors.
    @Test func firstPhrasesTellTheSameSpeakers() {
        let call = Self.call(), first = call.firstPhrases
        #expect(first.transcript?.segments.map(\.start) == [0, 3, 9])
        #expect(first.transcript?.speakers == call.transcript?.speakers)
        #expect(CallSpeakerPalette.slots(first.transcript) == CallSpeakerPalette.slots(call.transcript))
        let text = call.summary?.summary ?? ""
        #expect(CallFormat.shown(first, text) == CallFormat.shown(call, text))
        #expect(CallSummaryText.mentionsSpeakers(first, CallSummary(summary: text)))
    }

    /// Transcribing or summing up again, and a failure of either, leaves the summary there is where it is.
    @Test func theSummaryStaysWhileANewOneIsMade() {
        let hub = HubContext(env: .preview())
        var call = Self.call()
        func height() -> CGFloat {
            NSHostingView(rootView: CallSummaryView(call: call).hubServices(hub).frame(width: 700)).fittingSize.height
        }
        let done = height()
        #expect(done > 100)
        for status in [CallStatus.transcribing, .failed] {
            call.status = status
            #expect(height() == done, "\(status)")
        }
        call.status = .done
        hub.calls.summarizing.insert(call.id)
        #expect(height() == done, "being summed up again")
        hub.calls.summarizing.remove(call.id)
        call.summaryError = "Gemini took too long"
        #expect(height() > done, "the failure is said over it")
    }
}
