import AppKit
import Observation
import SwiftUI

/// The Hub's pages, each in a hosting view of its own: made when first shown (or ahead of time, `prepare`), then kept.
/// Going to a page swaps one view for another, so it's there on the next frame. A page built anew on every click took
/// 50 to 300 ms of the main thread, nearly all of it SwiftUI's and AppKit's own work.
///
/// A page that isn't shown is out of the window: it draws nothing, takes no keys, and its `onDisappear` has run, as if it
/// were thrown away. It keeps its state: where it's scrolled, a text not saved yet.
@MainActor
final class HubDeck: NSView {
    /// The page the Hub is on.
    var section: HubSection {
        didSet { update() }
    }
    /// The Hub's window is open. While it's closed no page is up, so nothing on one plays or counts.
    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            if isOpen {
                hub.presence.opened()
                hub.search.home = ""
                hub.search.calls = ""
            }
            update()
            // A key typed there and not saved isn't kept once the window is closed.
            if !isOpen { pages[.apiKeys] = nil }
        }
    }

    private let hub: HubContext
    private var pages: [HubSection: NSHostingView<HubDeckPage>] = [:]
    private var shown: HubSection?

    init(context: HubContext, section: HubSection) {
        hub = context
        self.section = section
        super.init(frame: NSRect(origin: .zero, size: WindowCoordinator.hubSize))
        hub.presence.showing = .some(nil)
        hub.presence.toolbar = section
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The pages made ahead of time, the likeliest first. A call's page needs its call.
    static let warmUpOrder: [HubSection] = [.home, .calls, .general, .models, .readAloud, .shortcuts, .dictionary,
                                            .microphone, .apiKeys]

    /// Pages that are made already.
    var made: Set<HubSection> { Set(pages.keys) }

    /// Makes `section`'s page and lays it out ahead of its first showing. It's in the window only for that, never drawn.
    func prepare(_ section: HubSection) {
        guard pages[section] == nil else { return }
        let page = page(section)
        page.frame = bounds
        addSubview(page, positioned: .below, relativeTo: nil)
        page.layoutSubtreeIfNeeded()
        page.removeFromSuperview()
    }

    private func update() {
        let target = isOpen ? section : nil
        guard target != shown else { return }
        let old = shown.flatMap { pages[$0] }
        shown = target
        hub.presence.showing = .some(target)
        if let target {
            hub.presence.refresh()
            let page = page(target)
            page.frame = bounds
            addSubview(page)
        }
        old?.removeFromSuperview()
        endAlert()
        updateToolbar()
    }

    /// A question asked on the page that went ("Delete This Call?") goes with it, unanswered: left up over another
    /// page, it would read as being about that one. Other sheets (a file being added) stay.
    private func endAlert() {
        guard let window, let sheet = window.attachedSheet,
              String(describing: type(of: sheet)).contains("AlertPanel") else { return }
        window.endSheet(sheet)
    }

    /// The window's toolbar follows once the page is on screen: AppKit takes longer to lay a changed toolbar out than
    /// the page takes to come up, and the page is what was asked for.
    private func updateToolbar() {
        guard isOpen, hub.presence.toolbar != section else { return }
        // Core Animation draws at the end of the main loop's pass (order 2,000,000): this is right after it.
        let drawn = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) {
            [weak self] _, _ in
            // In the next pass, not in this one's last moment, when nothing would draw it until something else happens.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    guard let self, self.isOpen, self.hub.presence.toolbar != self.section else { return }
                    self.hub.presence.toolbar = self.section
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), drawn, .commonModes)
    }

    private func page(_ section: HubSection) -> NSHostingView<HubDeckPage> {
        if let page = pages[section] { return page }
        let page = NSHostingView(rootView: HubDeckPage(section: section, hub: hub))
        page.autoresizingMask = [.width, .height]
        // The window's size, title and toolbar are the Hub's own (`HubRoot`, `HubToolbar`).
        page.sizingOptions = []
        page.sceneBridgingOptions = []
        pages[section] = page
        return page
    }
}

/// A page as the deck holds it: a hosting view starts with an empty environment, so it gets the Hub's again.
struct HubDeckPage: View {
    var section: HubSection
    var hub: HubContext

    var body: some View {
        HubPageContent(section: section)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .hubServices(hub)
            .shortcutRecorderHost(hotkeys: hub.hotkeys, settings: hub.settings)
            .appTheme()
    }
}

/// The deck in the Hub's split view.
struct HubDeckView: NSViewRepresentable {
    let deck: HubDeck

    func makeNSView(context: Context) -> HubDeck { deck }
    func updateNSView(_ deck: HubDeck, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HubDeck, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 400))
    }
}

/// Which page is up, and the moment pages measure "Today" and "5 minutes ago" from: a kept page is drawn again when
/// it's shown later, not only when its data changes.
@MainActor @Observable
final class HubPresence {
    /// The page in the window; `.some(nil)` while the Hub is closed. nil: no deck (snapshots, tests), every page is up.
    @ObservationIgnored fileprivate(set) var showing: HubSection??
    /// Whose items the window's toolbar has; nil without a deck.
    fileprivate(set) var toolbar: HubSection?
    private(set) var moment = Date()
    /// Counts the times the Hub was opened: lists start at their top each time.
    private(set) var openings = 0
    /// Counts the times the app came to the front: what System Settings allows may have changed meanwhile, and nothing
    /// says so.
    private(set) var activations = 0
    @ObservationIgnored private var dayObserver: MainNotificationObserver?
    @ObservationIgnored private var activeObserver: MainNotificationObserver?

    init() {
        dayObserver = MainNotificationObserver(center: .default, name: .NSCalendarDayChanged) { [weak self] in
            self?.moment = Date()
        }
        activeObserver = MainNotificationObserver(center: .default, name: NSApplication.didBecomeActiveNotification) {
            [weak self] in self?.activations += 1
        }
    }

    /// Whether `section`'s page is in front of the person, not just being made ahead of time: what asks a server or
    /// takes the keyboard waits for that.
    func isShowing(_ section: HubSection) -> Bool {
        guard let showing else { return true }
        return showing == section
    }

    fileprivate func opened() { openings += 1 }

    fileprivate func refresh(_ now: Date = Date()) {
        if abs(now.timeIntervalSince(moment)) > 30 { moment = now }
    }
}

/// What Home and Calls are searched for, typed in the window's toolbar.
@MainActor @Observable
final class HubSearch {
    var home = ""
    var calls = ""
}
