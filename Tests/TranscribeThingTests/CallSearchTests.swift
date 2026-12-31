import Foundation
import SwiftUI
import Testing
@testable import TranscribeThing

// The Calls tab's search as the page runs it (`CallSearch`), held to its rule (`CallsList.filter`), and what a row of
// the list builds and when it's drawn again.

private func record(_ minutesAgo: Double, _ phrases: [String] = [], app: String = "Telegram",
                    page: String? = nil) -> CallRecord {
    var call = CallRecord(id: UUID(), startedAt: Date().addingTimeInterval(-minutesAgo * 60), appName: app,
                          pageTitle: page, status: .done)
    if !phrases.isEmpty {
        call.transcript = CallTranscript(segments: phrases.enumerated().map { i, text in
            CallTranscript.Segment(start: Double(i) * 5, end: Double(i) * 5 + 3, side: .remote,
                                   speaker: "Participant \(i % 2 + 1)", text: text)
        })
    }
    return call
}

@MainActor @Suite struct CallSearchTests {
    /// The same calls as reading every text finds: whatever the case and accents, however a letter with a mark is
    /// written, and never across two phrases.
    @Test func findsWhatTheRuleFinds() async {
        let plan = record(1, ["Here’s the release plan.", "Привет! Всё работает."])
        let cafe = record(2, ["At the cafe\u{301} on Hauptstraße."], page: "한국어 회의".decomposedStringWithCanonicalMapping)
        let calls = [plan, cafe, record(3)] + PreviewFixtures.calls() + PreviewFixtures.importedCalls()
        let ready = CallSearch(), cold = CallSearch()
        await ready.prepare(calls)
        for query in ["", "  ", "RELEASE plan", "все", "ВСЁ", "Café", "cafe", "hauptstrasse", "한국어", "аня", "matvey",
                      "participant 1", " telegram ", "google meet", "abc-defg", "lecture", "friday", "{{", "a", "zzzz",
                      "plan.Привет", "plan.\nПривет"] {
            let expected = CallsList.filter(calls, query: query).map(\.id)
            #expect(ready.filter(calls, query: query).map(\.id) == expected, "\(query)")
            #expect(cold.filter(calls, query: query).map(\.id) == expected, "\(query), not prepared")
        }
        #expect(ready.filter(calls, query: "한국어").map(\.id) == [cafe.id])
        #expect(ready.filter(calls, query: "plan.Привет").isEmpty, "two phrases")
    }

    /// A call is searched as it is now: a speaker renamed, a new transcript, the call gone.
    @Test func followsTheCallsChanges() async {
        let call = record(1, ["The release is on Friday."]), other = record(2)
        let store = CallStore.preview(calls: [call, other])
        let search = CallSearch()
        await search.prepare(store.calls)
        #expect(search.filter(store.calls, query: "matvey").isEmpty)
        store.rename(speaker: "Participant 1", to: "Matvey", in: call.id)
        #expect(search.filter(store.calls, query: "matvey").map(\.id) == [call.id])
        store.update(call.id) { $0.transcript = record(1, ["The budget is ready."]).transcript }
        #expect(search.filter(store.calls, query: "release").isEmpty)
        #expect(search.filter(store.calls, query: "budget").map(\.id) == [call.id])
        #expect(search.filter([other], query: "budget").isEmpty)
    }
}

@MainActor @Suite struct CallRowTests {
    /// The page being drawn again leaves a row alone unless something the row shows changed.
    @Test func isDrawnAgainOnlyForItsOwnChanges() {
        let call = record(1, ["Hello."])
        let row = CallRow(call: call, isFirst: true) { _ in }
        #expect(row == CallRow(call: call, isFirst: true) { _ in })
        #expect(row != CallRow(call: call, isFirst: true, isLast: true) { _ in })
        #expect(row != CallRow(call: call, isAsking: true, isFirst: true) { _ in })
        var renamed = call
        renamed.speakerNames = ["Participant 1": "Matvey"]
        #expect(row != CallRow(call: renamed, isFirst: true) { _ in })
    }

    /// Copy's text is written out on the click, not each time a row is built.
    @Test func copyWritesItsTextWhenAsked() {
        var written = 0
        func transcript() -> String {
            written += 1
            return "[00:00] Matvey: Hello."
        }
        let button = CopyButton(text: transcript()) { _ in }
        #expect(written == 0)
        #expect(button.text() == "[00:00] Matvey: Hello.")
        #expect(written == 1)
    }

    #if DEBUG
    /// A row's hover actions are built when it first shows them: none at rest, both once shown.
    @Test func actionsReachAccessibilityWhenShown() {
        func labels(hovering id: UUID?) -> [String] {
            let env = AppEnvironment.preview()
            let context = HubContext(env: env)
            context.calls = .preview(calls: PreviewFixtures.calls(), settings: context.settings)
            context.previewHoveredCall = id
            env.windows.hubSection = .calls
            return HomeHistoryLazinessTests.accessibleButtons(HubView(context: context).appTheme())
        }
        #expect(!labels(hovering: nil).contains("Delete call"))
        let hovered = labels(hovering: PreviewFixtures.callID(2))
        #expect(hovered.filter { $0 == "Copy transcript" }.count == 1)
        #expect(hovered.filter { $0 == "Delete call" }.count == 1)
    }
    #endif
}
