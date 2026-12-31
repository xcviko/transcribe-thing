import AppKit
import Observation
import SwiftUI

/// Owns the Hub and onboarding windows (plain `NSWindow` + `NSHostingController`) and the activation
/// policy: `.regular` while a transcribe-thing window is visible or the Dock icon is on, `.accessory` otherwise.
@MainActor @Observable
final class WindowCoordinator: NSObject, NSWindowDelegate {
    static let hubSize = CGSize(width: 980, height: 680)
    static let hubMinimumSize = CGSize(width: 820, height: 560)
    static let onboardingSize = CGSize(width: 820, height: 600)

    /// Selected Hub page; HubView binds to it so `showHub(_:)` can switch pages of an open window.
    var hubSection: HubSection = .home {
        didSet {
            // The toolbar names the page, as System Settings' does.
            hubWindow?.title = hubSection.title
            hubDeck?.section = hubSection
        }
    }
    /// The call the Calls tab's detail page shows (`HubSection.callDetail`).
    var openCallID: UUID?
    /// The key API Keys scrolls to and focuses when it opens next (Models' "Add key"), and a count that asks again.
    var keyFocus: KeyFocus?
    var keyFocusRequest = 0

    /// API Keys, its `key` row in focus.
    func showKey(_ key: KeyFocus) {
        keyFocus = key
        keyFocusRequest += 1
        showHub(.apiKeys)
    }

    @ObservationIgnored weak var environment: AppEnvironment?
    @ObservationIgnored private let settings: AppSettings
    /// The Hub: made ahead of time (`warmUpHub`) or on its first showing, then kept while it's closed too, so it opens
    /// at once. macOS short of memory lets a closed one go.
    @ObservationIgnored private var hubWindow: NSWindow?
    @ObservationIgnored private(set) var hubDeck: HubDeck?
    @ObservationIgnored private var warmUp: Task<Void, Never>?
    @ObservationIgnored private var memoryPressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var onboardingWindow: NSWindow?
    /// The app that was frontmost before we opened a window; focus goes back to it when we step aside.
    @ObservationIgnored private var previousApp: NSRunningApplication?

    init(settings: AppSettings) {
        self.settings = settings
    }

    var hasVisibleWindow: Bool {
        [hubWindow, onboardingWindow].contains { $0?.isVisible == true }
    }

    var isOnboardingVisible: Bool { onboardingWindow?.isVisible == true }

    /// Onboarding is the window the user is typing into (transcribe-thing active, onboarding key).
    var isOnboardingFocused: Bool { NSApp.isActive && onboardingWindow?.isKeyWindow == true }

    func showOnboarding() {
        guard let env = environment else { return }
        let window = onboardingWindow ?? makeOnboardingWindow(env)
        onboardingWindow = window
        present(window)
    }

    func showHub(_ section: HubSection?) {
        if let section { hubSection = section }
        guard let env = environment else { return }
        let window = hubWindow ?? makeHubWindow(env)
        hubDeck?.isOpen = true
        present(window)
        // The keys' statuses (and the credit left) are from the last check: a stale one is asked again.
        env.account.refreshIfStale(maxAge: 300)
        env.proxy.refreshIfStale(maxAge: 300)
    }

    /// Makes the Hub and its pages ahead of the first click, a page at a time, each once `mayWork` says nobody would
    /// notice: about half a second of work in all that a click would otherwise wait for.
    func warmUpHub(every pause: Duration = .milliseconds(300), when mayWork: @escaping @MainActor () -> Bool) {
        guard warmUp == nil else { return }
        warmUp = Task { [weak self] in
            for section in [nil] + HubDeck.warmUpOrder.map(Optional.some) {
                repeat {
                    try? await Task.sleep(for: pause)
                    if Task.isCancelled { return }
                } while !mayWork()
                guard let self, let env = environment else { return }
                if let section {
                    // Let go of meanwhile (`releaseHub`): made again when it's next opened.
                    guard let hubDeck else { return }
                    hubDeck.prepare(section)
                } else if hubWindow == nil {
                    _ = makeHubWindow(env)
                }
            }
        }
    }

    /// Lets a closed Hub go, with its pages: macOS is short of memory.
    func releaseHub() {
        // Hidden with the app (⌘H) or minimized, it's still open.
        guard let hubWindow, hubDeck?.isOpen != true else { return }
        warmUp?.cancel()
        hubWindow.delegate = nil
        self.hubWindow = nil
        hubDeck = nil
    }

    /// Settings… (the menus, ⌘,): the Hub on General.
    func showSettings() {
        showHub(Self.settingsPage)
    }

    /// The page Settings… (the menu bar's, and ⌘,) opens, whichever page the Hub was on.
    static let settingsPage: HubSection = .general

    func closeOnboarding() {
        onboardingWindow?.close()
    }

    func closeHub() {
        hubWindow?.close()
    }

    /// Dock icon: shown while any transcribe-thing window is open, or always when the user asked for it.
    func updateActivationPolicy() {
        let wantsRegular = hasVisibleWindow || settings.showDockIcon
        let policy: NSApplication.ActivationPolicy = wantsRegular ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
    }

    // MARK: - Windows

    private func makeHubWindow(_ env: AppEnvironment) -> NSWindow {
        // The host pauses global hotkeys while a shortcut recorder captures keys (pressing fn to rebind
        // must not start a dictation) and gives recorders the bindings for conflict checks and Swap.
        let context = HubContext(env: env)
        let deck = HubDeck(context: context, section: hubSection)
        let root = HubView(context: context, deck: deck)
            .shortcutRecorderHost(hotkeys: env.hotkeys, settings: env.settings)
            .appTheme()
        let hosting = NSHostingController(rootView: root)
        // The window's least size is set below: working it out from the content took a tenth of every page's opening.
        hosting.sizingOptions = []
        // The page's title and its tools (search, Transcribe a File…, Back) go into the window's toolbar.
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.hubSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.title = hubSection.title
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.hubMinimumSize
        window.center()
        window.setFrameAutosaveName("TranscribeThingHubWindow")
        // Into the window once it has its size, so the content is laid out for that one only.
        let frame = window.frame
        hosting.view.frame = NSRect(origin: .zero, size: window.contentRect(forFrameRect: frame).size)
        window.contentViewController = hosting
        window.setFrame(frame, display: false)
        window.delegate = self
        // It's there on the click, not after a zoom.
        window.animationBehavior = .none
        hubWindow = window
        hubDeck = deck
        watchMemory()
        return window
    }

    private func watchMemory() {
        guard memoryPressure == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.releaseHub() }
        }
        source.activate()
        memoryPressure = source
    }

    private func makeOnboardingWindow(_ env: AppEnvironment) -> NSWindow {
        let hosting = NSHostingController(rootView: OnboardingView(env: env).appTheme())
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.title = "Welcome to transcribe-thing"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.setContentSize(Self.onboardingSize)
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.delegate = self
        window.center()
        return window
    }

    /// Order matters: become a regular app (Dock icon, main menu), show the window, then activate.
    private func present(_ window: NSWindow) {
        if let front = NSWorkspace.shared.frontmostApplication, front != .current {
            previousApp = front
        }
        NSApp.setActivationPolicy(.regular)
        window.collectionBehavior.insert(.moveToActiveSpace)
        // An agent app launched from Terminal or Finder is not activated for us, and activation is
        // cooperative since macOS 14: makeKeyAndOrderFront alone can leave the window behind the active app.
        window.orderFrontRegardless()
        window.makeKey()
        NSApp.activate()
        DispatchQueue.main.async { [weak window] in
            MainActor.assumeIsolated {
                guard let window, window.isVisible, !NSApp.isActive else { return }
                window.orderFrontRegardless()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === hubWindow {
            // Its page goes off as if thrown away: what it plays stops, and it draws nothing in the background.
            hubDeck?.isOpen = false
            // A call played on its page no longer holds the play/pause key once the window is gone.
            CallNowPlaying.shared.release()
        }
        if closing === onboardingWindow { onboardingWindow = nil }
        // The closing window still counts as visible during willClose.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.didCloseWindow() }
        }
    }

    private func didCloseWindow() {
        guard !hasVisibleWindow else { return }
        updateActivationPolicy()
        if !settings.showDockIcon, let previous = previousApp, !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate()
        }
        previousApp = nil
    }
}
