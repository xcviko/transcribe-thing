import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TranscribeThing

/// The Hub's pages are made once and kept (`HubDeck`), and its window with them (`WindowCoordinator`).
@Suite @MainActor struct HubDeckTests {
    private func deck(_ section: HubSection = .home) -> (env: AppEnvironment, hub: HubContext, deck: HubDeck, window: NSWindow) {
        let env = AppEnvironment.preview()
        env.windows.hubSection = section
        let hub = HubContext(env: env)
        let deck = HubDeck(context: hub, section: section)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = deck
        return (env, hub, deck, window)
    }

    @Test func aPageIsMadeOnceAndShownAgain() throws {
        let (_, hub, deck, window) = deck()
        defer { window.close() }
        #expect(deck.subviews.isEmpty, "nothing is up while the Hub is closed")
        deck.isOpen = true
        let home = try #require(deck.subviews.first)
        #expect(hub.presence.isShowing(.home) && !hub.presence.isShowing(.calls))
        deck.section = .calls
        #expect(deck.subviews.count == 1 && deck.subviews.first !== home)
        #expect(hub.presence.isShowing(.calls))
        deck.section = .home
        #expect(deck.subviews == [home], "the same page, not another one")
        #expect(deck.made == [.home, .calls])
    }

    @Test func aClosedHubHasNoPageUpAndStartsItsSearchAnew() throws {
        let (_, hub, deck, window) = deck(.calls)
        defer { window.close() }
        deck.isOpen = true
        let openings = hub.presence.openings
        hub.search.calls = "budget"
        deck.section = .callDetail
        deck.section = .calls
        #expect(hub.search.calls == "budget", "back from a call, the search is still there")
        deck.isOpen = false
        #expect(deck.subviews.isEmpty)
        #expect(!hub.presence.isShowing(.calls))
        deck.isOpen = true
        #expect(hub.search.calls.isEmpty)
        #expect(hub.presence.openings == openings + 1)
    }

    /// The toolbar takes longer to change than the page to come up, so it follows once the page is drawn.
    @Test func theToolbarFollowsThePage() {
        let (_, hub, deck, window) = deck()
        defer { window.close() }
        deck.isOpen = true
        deck.section = .calls
        #expect(hub.presence.isShowing(.calls) && hub.presence.toolbar == .home)
        let end = Date().addingTimeInterval(5)
        while hub.presence.toolbar != .calls, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        #expect(hub.presence.toolbar == .calls)
    }

    /// "Delete This Call?" over another page would read as being about that one.
    @Test func aQuestionGoesWithItsPage() async throws {
        struct Question: View {
            var body: some View { Color.clear.alert("Delete?", isPresented: .constant(true)) { Button("Delete") {} } }
        }
        let (_, _, deck, window) = deck()
        defer { window.close() }
        window.alphaValue = 0
        window.orderBack(nil)
        deck.isOpen = true
        let page = try #require(deck.subviews.first)
        page.addSubview(NSHostingView(rootView: Question()))
        page.subviews.last?.frame = page.bounds
        try await waitUntil(timeout: .seconds(20)) { window.attachedSheet != nil }
        deck.section = .calls
        try await waitUntil(timeout: .seconds(20)) { window.attachedSheet == nil }
    }

    /// A long call's transcript can be read before its summary is there: when that comes over it, the phrases being read
    /// stay where they are.
    @Test func aSummaryDoesntPushAwayWhatsBeingRead() async throws {
        let (env, hub, deck, window) = deck()
        defer { window.close() }
        let calls = CallStore.preview(calls: PreviewFixtures.calls(), settings: env.settings)
        hub.calls = calls
        let id = PreviewFixtures.callID(2)
        let transcript = CallTranscript(segments: (0..<80).map {
            .init(start: Double($0) * 10, end: Double($0) * 10 + 8, side: .remote, speaker: "Аня", text: "Фраза \($0)")
        })
        let summary = try #require(PreviewFixtures.calls().first { $0.id == id }?.summary)
        calls.update(id) {
            $0.status = .transcribing
            $0.transcript = nil
            $0.summary = nil
        }
        calls.progress[id] = .preview(step: .summary, part: 2, parts: 2, transcript: transcript)
        env.windows.openCallID = id
        // Not seen, and what's drawn is faint: still the phrases.
        window.alphaValue = 0
        window.orderBack(nil)
        deck.isOpen = true
        deck.section = .callDetail
        func scrollView(in view: NSView) -> NSScrollView? {
            if let found = view as? NSScrollView, (found.documentView?.frame.height ?? 0) > found.frame.height { return found }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        try await waitUntil(timeout: .seconds(20)) { scrollView(in: deck) != nil }
        let scroll = try #require(scrollView(in: deck))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 700))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(300))
        /// The top of what's scrolled, as it's drawn: 300 points, its pixels.
        func drawn() throws -> [UInt8] {
            let view = try #require(scroll.superview)
            var area = view.convert(scroll.bounds, from: scroll)
            if !view.isFlipped { area.origin.y = area.maxY - 300 }
            area.size.height = 300
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: area))
            view.cacheDisplay(in: area, to: bitmap)
            let bytes = try #require(bitmap.bitmapData)
            return Array(UnsafeBufferPointer(start: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh))
        }
        let offset = scroll.contentView.bounds.minY, before = try drawn()
        #expect(abs(offset - 700) < 1)
        #expect(Set(before).count > 10, "phrases, not an empty page")
        calls.update(id) {
            $0.status = .done
            $0.transcript = transcript
            $0.summary = summary
        }
        calls.progress[id] = nil
        try await waitUntil(timeout: .seconds(20)) { scroll.contentView.bounds.minY > offset + 50 }
        try await Task.sleep(for: .milliseconds(300))
        let after = try drawn()
        let moved = zip(before, after).count { abs(Int($0) - Int($1)) > 2 }
        #expect(before.count == after.count && moved < before.count / 1_000)
    }

    @Test func aPageMadeAheadOfTimeIsNotShowing() {
        let (_, hub, deck, window) = deck()
        defer { window.close() }
        deck.prepare(.models)
        #expect(deck.made == [.models] && deck.subviews.isEmpty)
        #expect(!hub.presence.isShowing(.models), "so it asks no server for a key's status")
        #expect(HubDeck.warmUpOrder.contains(.callDetail) == false, "a call's page needs its call")
    }

    /// A key typed and not saved goes with the window; the other pages stay.
    @Test func theKeysPageIsNotKeptOnceTheHubCloses() {
        let (_, _, deck, window) = deck(.apiKeys)
        defer { window.close() }
        deck.isOpen = true
        deck.section = .home
        #expect(deck.made == [.apiKeys, .home])
        deck.isOpen = false
        #expect(deck.made == [.home])
    }

    /// Without a deck (snapshots, tests) every page is the one up.
    @Test func withoutADeckEveryPageIsShowing() {
        #expect(HubContext(env: .preview()).presence.isShowing(.models))
    }

    @Test func theWindowIsMadeAheadOfTheFirstClickWhenNobodyIsBusy() async throws {
        let env = AppEnvironment.preview()
        var busy = true
        env.windows.warmUpHub(every: .milliseconds(5)) { !busy }
        try await Task.sleep(for: .milliseconds(80))
        #expect(env.windows.hubDeck == nil, "it waits")
        busy = false
        try await waitUntil(timeout: .seconds(20)) { env.windows.hubDeck?.made == Set(HubDeck.warmUpOrder) }
        #expect(!env.windows.hasVisibleWindow)
        env.windows.releaseHub()
        #expect(env.windows.hubDeck == nil)
    }
}
