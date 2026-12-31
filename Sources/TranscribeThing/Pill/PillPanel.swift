import AppKit
import SwiftUI

/// Borderless, non-activating overlay panel that can never become key or main, so the app the user is
/// typing in keeps focus even while the pill or a toast is clicked.
final class PillPanel: NSPanel {
    init(size: CGSize) {
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        // `isFloatingPanel` resets the level to .floating; the status bar level sits above the Dock and menu bar.
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
                              .canJoinAllApplications]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        worksWhenModal = true
        // ⌘H on a transcribe-thing window must not hide the pill.
        canHide = false
        isOpaque = false
        backgroundColor = .clear
        // SwiftUI draws the shadows; a window shadow would be computed from stale alpha while the pill morphs.
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        ignoresMouseEvents = true
        // In screenshots, recordings and screen shares, like any window.
        sharingType = .readOnly
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Accepts the first click without activating the app, reports pointer movement while the panel takes mouse
/// events, and routes right-clicks on the pill to its context menu.
final class PillHostingView: NSHostingView<PillCanvasView> {
    var onPointerActivity: (() -> Void)?
    /// A scroll or click: the pointer is in use where it is, though it may not have moved.
    var onPointerInteraction: (() -> Void)?
    /// Returns true when it handled the click (showed the menu).
    var onRightMouseDown: ((NSEvent) -> Bool)?
    /// Returns true when it handled the click itself (a tray button), so SwiftUI doesn't see it.
    var onLeftMouseDown: ((NSEvent) -> Bool)?
    /// The left button dragged, or let go, after a press here (the player's bars follow it).
    var onLeftMouseDragged: ((NSEvent) -> Void)?
    var onLeftMouseUp: ((NSEvent) -> Void)?

    required init(rootView: PillCanvasView) {
        super.init(rootView: rootView)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerActivity?()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onPointerActivity?()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onPointerActivity?()
    }

    override func scrollWheel(with event: NSEvent) {
        onPointerInteraction?()
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        onPointerInteraction?()
        if onLeftMouseDown?(event) == true { return }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        onLeftMouseDragged?(event)
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        onLeftMouseUp?(event)
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if onRightMouseDown?(event) == true { return }
        super.rightMouseDown(with: event)
    }
}
