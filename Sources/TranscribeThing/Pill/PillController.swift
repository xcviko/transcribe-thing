import AppKit
import Observation
import SwiftUI

/// Owns the floating panel: visibility rules, placement, click-through, hover and the toast stack's position.
/// `init` has no side effects; `start()` creates the panel and begins observing.
@MainActor
final class PillController {
    private let model: PillModel
    private let toasts: ToastCenter
    private let settings: AppSettings

    private(set) var panel: PillPanel?
    private var host: PillHostingView<PillCanvasView>?
    /// Instruct's field, in a window of its own over the pill's, laid out as the same canvas: the one that can have the
    /// keyboard. Made the first time the field opens.
    private(set) var fieldPanel: PillPanel?
    private var fieldHost: PillHostingView<InstructionFieldCanvas>?
    let regions = PillHitRegions()
    private var started = false

    private var globalMonitor: Any?
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    private var hideTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?

    /// Display the panel sits on; a dictation pins it there until the session ends.
    private var displayID: CGDirectDisplayID?
    private var sessionActive = false
    private var lastReposition = Date.distantPast
    private var announcedNotices: Set<UUID> = []
    private var lastVisiblePhase: PillPhase = .rest
    /// The left button went down on the player's bars and hasn't come up: drags move the reading.
    private var isScrubbingReader = false
    /// Where the pointer was at the last update: a card that comes up under a pointer at rest doesn't pause.
    private var lastPointerLocation: CGPoint?
    private var lastMoveAt: TimeInterval = 0
    private var trayAim = PillTrayAim()

    /// Where the pointer is, in screen coordinates. Tests put it where they like.
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    /// For tests: the panels are on screen, since SwiftUI lays out and animates only there, but can't be seen, and take
    /// neither clicks nor the keyboard from the person at the Mac.
    var isOffstage = false

    init(model: PillModel, toasts: ToastCenter, settings: AppSettings) {
        self.model = model
        self.toasts = toasts
        self.settings = settings
    }

    /// Creates the panel, observes settings/model/toasts and screen changes.
    func start() {
        guard !started else { return }
        started = true

        let panel = PillPanel(size: PillCanvasMetrics.size)
        let host = PillHostingView(rootView: PillCanvasView(model: model, toasts: toasts, regions: regions))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: PillCanvasMetrics.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.panel = panel
        self.host = host

        host.onPointerActivity = { [weak self] in self?.updatePointer() }
        // Scrolling a card's text or clicking it holds the cards as a pointer brought onto them does.
        host.onPointerInteraction = { [weak self] in
            self?.lastPointerLocation = nil
            self?.updatePointer()
        }
        host.onRightMouseDown = { [weak self] event in self?.showContextMenu(for: event) ?? false }
        host.onLeftMouseDown = { [weak self] _ in
            guard let self else { return false }
            restPointer()
            return clickTrayButton(at: pointer())
        }
        host.onLeftMouseDragged = { [weak self] _ in self.map { $0.dragReader(to: $0.pointer()) } }
        host.onLeftMouseUp = { [weak self] _ in
            self?.restPointer()
            self?.releaseReader()
        }
        model.onEngineChipClick = { [weak self] in self?.showEngineMenu() }
        regions.onChange = { [weak self] in self?.updatePointer() }
        // Key-down orders the panel front at once: waiting for the observation's next turn would put the mic
        // open (and whatever else that turn holds) before the pill's first frame.
        model.onVisiblePhaseChange = { [weak self] in self?.update() }
        model.onFieldChange = { [weak self] old in self?.fieldChanged(from: old) }
        observeEnvironment()
        track()
        update()
    }

    /// One-time post-onboarding bloom: the pill appears with its "Hold fn" tooltip for a few seconds.
    func showHello() {
        settings.hasShownWelcomeHello = true
        guard PillVisibility.isPillAllowed(mode: settings.pillMode) else {
            toasts.post(Notice(dedupeKey: "pill.hello", style: .info, symbol: "waveform",
                               title: "You’re all set",
                               body: "Hold \(settings.shortcuts[.pushToTalk]?.compactDescription ?? "fn") anywhere to dictate.",
                               lifetime: .seconds(6)))
            return
        }
        if !sessionActive { reposition(on: screenUnderMouse()) }
        model.beginHello(duration: 4.5)
    }

    // MARK: Observation

    private func track() {
        withObservationTracking {
            _ = model.visiblePhase
            _ = model.showsReader
            _ = model.isHelloActive
            _ = model.field
            _ = toasts.notices
            _ = settings.pillMode
            _ = settings.shortcuts
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.update()
                self.track()
            }
        }
    }

    private func update() {
        guard let panel else { return }

        let hint = settings.shortcuts[.pushToTalk]?.compactDescription ?? "fn"
        if model.shortcutHint != hint { model.shortcutHint = hint }

        let allowed = PillVisibility.isPillAllowed(mode: settings.pillMode)
        let showsPill = PillVisibility.showsPill(phase: model.visiblePhase, mode: settings.pillMode,
                                                 isHelloActive: model.isHelloActive)
        if model.isPillAllowed != allowed { model.isPillAllowed = allowed }

        // The hands-free latch is felt as well as heard (only when a finger rests on a Force Touch trackpad).
        if model.visiblePhase == .locked, lastVisiblePhase != .locked, showsPill, !isOffstage {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        lastVisiblePhase = model.visiblePhase

        // A dictation pins the panel to the screen where the text will go.
        if model.visiblePhase.isActive, !sessionActive {
            sessionActive = true
            reposition(on: Self.screenOfFrontmostWindow() ?? screenUnderMouse())
        } else if !model.visiblePhase.isActive, sessionActive {
            sessionActive = false
        }

        if PillVisibility.needsPanel(showsPill: showsPill || model.showsReader || model.field != nil,
                                     toastCount: toasts.notices.count) {
            show(panel)
        } else {
            scheduleHide()
        }
        // Presentation flips after the panel is on screen, so the bloom animation is visible.
        if model.isPresented != showsPill { model.isPresented = showsPill }

        regions.reread()
        announceNewNotices()
    }

    private func show(_ panel: PillPanel) {
        hideTask?.cancel()
        hideTask = nil
        if !panel.isVisible {
            if !sessionActive { reposition(on: screenUnderMouse()) }
            panel.alphaValue = isOffstage ? 0.01 : 1
            panel.orderFrontRegardless()
            setGlobalMonitor(enabled: true)
            updatePointer()
        } else if model.visiblePhase.isActive {
            // Re-assert z-order over other floating windows at every dictation.
            panel.orderFrontRegardless()
            // The field's window stays over it.
            if model.field != nil { fieldPanel?.orderFrontRegardless() }
        }
    }

    // MARK: Instruct's field

    /// The field opened, went, or changed what it waits for. It has the keyboard from the moment it opens, and gets it
    /// back as the user stops talking or starts to dictate into it, wherever they clicked meanwhile. Gone, its window is
    /// ordered out in the same turn: that is what gives the keyboard back to the app under it.
    private func fieldChanged(from old: InstructionField?) {
        guard let field = model.field else {
            fieldPanel?.orderOut(nil)
            fieldPanel?.ignoresMouseEvents = true
            regions.setField(nil)
            if model.isFieldFocused { model.isFieldFocused = false }
            updatePointer()
            return
        }
        update()
        guard let panel, field.takesKeyboard(after: old) || fieldPanel?.isVisible != true else { return }
        let fieldPanel = self.fieldPanel ?? makeFieldPanel()
        fieldPanel.setFrame(panel.frame, display: false)
        if isOffstage { fieldPanel.alphaValue = 0.01 }
        fieldPanel.orderFrontRegardless()
        guard field.takesKeyboard(after: old) else { return }
        if isOffstage { model.isFieldFocused = true } else { fieldPanel.makeKey() }
    }

    private func makeFieldPanel() -> PillPanel {
        let panel = PillPanel(size: PillCanvasMetrics.size, takesKeyboard: true)
        let host = PillHostingView(rootView: InstructionFieldCanvas(model: model, toasts: toasts, regions: regions))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = CGRect(origin: .zero, size: PillCanvasMetrics.size)
        host.autoresizingMask = [.width, .height]
        host.onPointerActivity = { [weak self] in self?.updatePointer() }
        panel.contentView = host
        panel.onKeyChange = { [weak model] isKey in
            guard let model else { return }
            let focused = isKey && model.field != nil
            if model.isFieldFocused != focused { model.isFieldFocused = focused }
        }
        fieldPanel = panel
        fieldHost = host
        return panel
    }

    /// The pointer is at rest once it hasn't moved for this long.
    private static let pointerRest: TimeInterval = 0.15

    /// How long the panel stays up once nothing needs it: the pill's exit (and a toast's removal) plays out first.
    static let orderOutDelay: TimeInterval = 0.45

    /// Lets the pill's exit finish, then removes the window and all pointer tracking. Anything shown meanwhile
    /// cancels it (`show`), and the pill comes back from wherever its exit had got to.
    private func scheduleHide() {
        guard let panel, panel.isVisible, hideTask == nil else { return }
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.orderOutDelay))
            guard !Task.isCancelled, let self, let panel = self.panel else { return }
            self.hideTask = nil
            panel.orderOut(nil)
            panel.ignoresMouseEvents = true
            self.setGlobalMonitor(enabled: false)
            self.model.resetPointer()
            self.toasts.setPaused(false)
        }
    }

    private func announceNewNotices() {
        let current = Set(toasts.notices.map(\.id))
        for notice in toasts.notices where !announcedNotices.contains(notice.id) {
            let text = [notice.title, notice.body].compactMap { $0 }.joined(separator: ". ")
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        announcedNotices = current
    }

    // MARK: Placement

    /// Bottom-center of `screen`: the pill sits 10 pt above the Dock, or about 14 pt above the bezel when the
    /// Dock hides or lives on a side.
    private func reposition(on screen: NSScreen?) {
        guard let panel, let screen else { return }
        displayID = Self.displayID(of: screen)
        lastReposition = Date()
        let visible = screen.visibleFrame
        let full = screen.frame
        let pillBottom = max(visible.minY + 10, full.minY + 14)
        let origin = CGPoint(x: (visible.midX - PillCanvasMetrics.size.width / 2).rounded(),
                             y: (pillBottom - PillCanvasMetrics.pillBottomInset).rounded())
        panel.setFrame(CGRect(origin: origin, size: PillCanvasMetrics.size), display: false)
        fieldPanel?.setFrame(panel.frame, display: false)
    }

    private func repositionIfIdle() {
        guard !sessionActive else { return }
        reposition(on: displayID.flatMap(Self.screen(withDisplayID:)) ?? screenUnderMouse())
    }

    private func screenUnderMouse() -> NSScreen? {
        let mouse = pointer()
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// While idle the pill follows the pointer to other displays, at most once a second, with a short fade. Read Aloud's
    /// player stays on the display it reads on.
    private func followPointer(to point: CGPoint) {
        guard let panel, !sessionActive, !model.visiblePhase.isActive, !model.showsReader, toasts.notices.isEmpty,
              fadeTask == nil, Date().timeIntervalSince(lastReposition) >= 1,
              let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
              Self.displayID(of: screen) != displayID
        else { return }
        lastReposition = Date()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            panel.animator().alphaValue = 0
        }
        fadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.1))
            guard let self, let panel = self.panel else { return }
            self.fadeTask = nil
            // A dictation that started during the fade put the pill where it's typed into: it stays there.
            if !self.sessionActive { self.reposition(on: screen) }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.1
                panel.animator().alphaValue = 1
            }, completionHandler: nil)
        }
    }

    private func observeEnvironment() {
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.repositionIfIdle() }
        }
        observers.append((center, center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                     object: nil, queue: .main, using: handler)))
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                           object: nil, queue: .main, using: handler)))
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification,
                                                           object: nil, queue: .main, using: handler)))
    }

    /// Screen showing the frontmost app's frontmost window: where the text will be pasted.
    /// Window bounds from CGWindowList need no Screen Recording permission (only titles do).
    static func screenOfFrontmostWindow() -> NSScreen? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]],
              let primary = NSScreen.screens.first
        else { return nil }
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  bounds.width > 50, bounds.height > 50
            else { continue }
            // Quartz: top-left origin of the primary display → Cocoa: bottom-left origin.
            let rect = CGRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY,
                              width: bounds.width, height: bounds.height)
            return NSScreen.screens.max { a, b in
                let ia = a.frame.intersection(rect), ib = b.frame.intersection(rect)
                return ia.width * ia.height < ib.width * ib.height
            }
        }
        return nil
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func screen(withDisplayID id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(of: $0) == id }
    }

    // MARK: Pointer

    /// Mouse monitors need no permission. While the panel ignores the mouse, this global monitor sees the
    /// moves; while it doesn't, the hosting view's tracking area reports them.
    private func setGlobalMonitor(enabled: Bool) {
        if enabled, globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePointer() }
            }
        } else if !enabled, let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }

    /// A click on a tray button, by the same regions the hover uses: the toggle goes straight to the model, whatever
    /// SwiftUI's gestures around the tray would have made of it. False when the click isn't on an open tray's button.
    func clickTrayButton(at point: CGPoint) -> Bool {
        let contains: (CGRect?) -> Bool = { rect in rect.flatMap(self.screenRect)?.contains(point) ?? false }
        // Read Aloud's player: a button does its thing; a press on the bars moves the reading there, and the drag
        // that follows moves it along (`dragReader`). Anywhere else on it, nothing.
        if model.showsReaderPill, contains(regions.reader) || contains(regions.readerTray) {
            if let command = regions.readerButtons.first(where: { contains($0.value) })?.key {
                model.pressReader(command, byController: true)
            } else if let fraction = readerWaveFraction(at: point) {
                isScrubbingReader = true
                model.onReaderScrub?(.begin(fraction))
            }
            return true
        }
        if let button = regions.trayButtons.first(where: { contains($0.value) })?.key,
           model.showsTray(button.owner), let state = model.trayState(button.owner) {
            if state.isEnabled(button.toggle) { model.pressTray(button.toggle, on: state.dictation, byController: true) }
            return true
        }
        // On a card, off its row: nothing, and nothing for the pills under it either.
        if regions.trayMenus.contains(where: { contains($0.value) && model.showsTray($0.key.owner) }) { return true }
        guard model.isPresented, !regions.toasts.values.contains(where: { contains($0) }) else { return false }
        // The chip and the stacked pills float above the pill's own tap area, which SwiftUI keeps their clicks inside:
        // they're answered here, over all of their drawn size.
        if model.visiblePhase == .locked, contains(regions.chip) {
            model.onEngineChipClick?()
            return true
        }
        if let stacked = regions.stackPills.first(where: { contains($0.value) })?.key {
            model.onStackClick?(stacked)
            return true
        }
        return false
    }

    /// Where `point` falls along the player's bars, 0...1, or nil off them. While dragging, anywhere left or right of
    /// them counts as their end.
    private func readerWaveFraction(at point: CGPoint, clamped: Bool = false) -> Double? {
        guard let rect = regions.readerWave.flatMap(screenRect), rect.width > 0 else { return nil }
        guard clamped || rect.insetBy(dx: 0, dy: -4).contains(point) else { return nil }
        return min(1, max(0, (point.x - rect.minX) / rect.width))
    }

    private func dragReader(to point: CGPoint) {
        guard isScrubbingReader, let fraction = readerWaveFraction(at: point, clamped: true) else { return }
        model.onReaderScrub?(.move(fraction))
    }

    private func releaseReader() {
        guard isScrubbingReader else { return }
        isScrubbingReader = false
        model.onReaderScrub?(.end)
    }

    private func screenRect(_ canvasRect: CGRect) -> CGRect? {
        guard let panel, let host else { return nil }
        var rect = canvasRect
        if !host.isFlipped { rect.origin.y = host.bounds.height - rect.maxY }
        return panel.convertToScreen(host.convert(rect, to: nil))
    }

    /// What of the panel is at `point` (screen coordinates): the pill (with its hover margin), the hands-free chip, a card,
    /// and the pill whose tray the pointer is on or near: the bottom one, or one stacked above it, over itself or over
    /// its tray; and Read Aloud's player, in the pill's place or behind a dictation.
    /// Instruct's field covers what's under it: over it, nothing of the pill's window counts.
    private func contentHit(at point: CGPoint)
        -> (pill: Bool, reader: Bool, chip: Bool, toast: Bool, tray: PillTrayOwner?) {
        if overField(point) { return (false, false, false, false, nil) }
        let contains: (CGRect?) -> Bool = { rect in rect.flatMap(self.screenRect)?.contains(point) ?? false }
        let overPill = model.isPresented && contains(regions.pill)
        let overChip = model.isPresented && model.visiblePhase == .locked && contains(regions.chip)
        let overToast = regions.toasts.values.contains { contains($0) }
        // A stacked pill or an open tray first: the bottom pill's hover margin reaches up to the nearest stacked pill.
        // The menu over a tray's wand is the tray's too.
        // Small behind a dictation, only what's drawn of the player counts: its buttons are out of sight.
        let overReader = model.showsReaderPill
            && (contains(regions.reader) || !model.isReaderCompact
                && (contains(regions.readerTray) || regions.readerButtons.values.contains { contains($0) }))
        let overTray = regions.trays.first { contains($0.value) }?.key
            ?? regions.trayMenus.first { contains($0.value) }?.key.owner
        let overStacked = model.isPresented
            ? regions.stackPills.first { contains($0.value) }.map { PillTrayOwner.stacked($0.key) } : nil
        let owner = overTray ?? overStacked ?? (overPill ? .bottom : nil)
        return (overPill && overStacked == nil && !overReader, overReader, overChip, overToast,
                overReader ? overTray : owner)
    }

    private func overField(_ point: CGPoint) -> Bool {
        model.field != nil && regions.field.flatMap(screenRect)?.contains(point) == true
    }

    /// The pill, its chip, a stacked pill, a tray, a card or the field is at `point` (screen coordinates), where the panel takes
    /// clicks: a click there is the app's own, even one that went through to the app below because the panel hadn't
    /// caught up with the pointer yet (`ClickAwayMonitor`).
    func takesClick(at point: CGPoint) -> Bool {
        guard let panel, panel.isVisible else { return false }
        let hit = contentHit(at: point)
        return hit.pill || hit.reader || hit.chip || hit.toast || hit.tray != nil || overField(point)
    }

    /// A click: what comes under the pointer because of it wasn't what it was brought to, however lately it moved.
    private func restPointer() { lastMoveAt = 0 }

    private func updatePointer() {
        guard let panel, panel.isVisible else { return }
        let point = pointer()
        // Near the pill, what the pointer is on had better be where it's drawn.
        let moved = point != lastPointerLocation
        if moved, panel.frame.contains(point) { regions.reread() }
        let now = ProcessInfo.processInfo.systemUptime
        if moved { lastMoveAt = now }

        let (overPill, overReader, overChip, overToast, overTray) = contentHit(at: point)
        let interactive = overPill || overReader || overChip || overToast || overTray != nil
        if !isOffstage, panel.ignoresMouseEvents == interactive { panel.ignoresMouseEvents = !interactive }
        let overField = overField(point)
        if !isOffstage, let fieldPanel, fieldPanel.ignoresMouseEvents == overField {
            fieldPanel.ignoresMouseEvents = !overField
        }

        let readerButton = regions.readerButtons.first { screenRect($0.value)?.contains(point) ?? false }?.key
        model.setPointerOverReader(overReader, button: model.isReaderCompact ? nil : readerButton)
        model.setPointerInside(overPill)
        // A chip up after a switch stays while the pointer is on it, so its menu can be opened.
        model.setPointerOverChip(overChip)
        let control = overPill ? regions.controls.first { screenRect($0.value)?.contains(point) ?? false }?.key : nil
        model.setHoveredControl(model.hasControls ? control : nil)
        // The tray of the pill under the pointer comes out, and goes as soon as the pointer leaves it and its pill.
        let trayOwner = overTray.flatMap { owner in model.trayState(owner) == nil ? nil : owner }
        model.setPointerOverTray(trayOwner)
        let info = regions.trayInfos.first { screenRect($0.value)?.contains(point) ?? false }?.key
        // On a button's card but off its row, the button stays the one the pointer is on, so the card stays out.
        let trayButton = regions.trayButtons.first { screenRect($0.value)?.contains(point) ?? false }?.key
            ?? regions.trayMenus.first { screenRect($0.value)?.contains(point) ?? false }?.key
        let card = model.trayHint.flatMap { regions.trayMenus[$0.card] }.flatMap(screenRect)
        let headsToCard = trayAim.headsTo(card, at: point, now: now)
        // A button that slid under a pointer at rest isn't one it was brought to: as the check is clicked the pill
        // narrows, Polish comes to where the check was, and its card came up.
        let broughtHere = now - lastMoveAt < Self.pointerRest || trayButton == model.hoveredTrayButton
        model.setHoveredTrayButton(trayButton.flatMap { broughtHere && model.showsTray($0.owner) ? $0 : nil },
                                   headsToCard: headsToCard)
        model.setHoveredTrayInfo(info)
        // Only a pointer brought onto the cards (or scrolling or clicking them) holds them: one resting where they come
        // up would keep them forever.
        lastPointerLocation = point
        toasts.setPaused(overToast && (moved || toasts.isPaused))

        followPointer(to: point)
    }

    /// The hands-free chip's model menu, just above the chip: the models Switch model steps through, the current one
    /// checked. Picking one switches this dictation's model.
    private func showEngineMenu() {
        guard let host, model.isPresented, model.visiblePhase == .locked, let chip = regions.chip else { return }
        let settings = model.settings
        let current = model.sessionModel ?? settings.lineup.main
        let menu = Self.modelMenu(choices: model.menuChoices, current: current,
                                  unavailableReason: model.unavailableReason ?? { _ in nil }) { [weak model] choice in
            model?.onSelectModel?(choice)
        }
        // Canvas coordinates have a top-left origin; the menu's top-left goes where its bottom clears the chip.
        let top = chip.minY - 6 - menu.size.height
        let point = host.isFlipped ? CGPoint(x: chip.minX, y: top) : CGPoint(x: chip.minX, y: host.bounds.height - top)
        menu.popUp(positioning: nil, at: point, in: host)
        updatePointer()
    }

    /// One item per choice, in cycle order (the main model first), titled with its symbol; `current` is checked. One
    /// that can't take the dictation now is disabled, its reason beside it. `name`: GigaAM's with its version.
    static func modelMenu(choices: [ModelChoice], current: ModelChoice,
                          name: (ModelChoice) -> String = \.title,
                          unavailableReason: (ModelChoice) -> String?,
                          select: @escaping @MainActor (ModelChoice) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for choice in choices {
            let title = name(choice)
            let item = MenuActionItem(title: title) { select(choice) }
            item.state = choice == current ? .on : .off
            if let reason = unavailableReason(choice) {
                item.isEnabled = false
                item.attributedTitle = MenuBuilder.titleWithSuffix(title, suffix: reason)
            }
            let image = NSImage(systemSymbolName: choice.symbolName, accessibilityDescription: nil)
            image?.isTemplate = true
            item.image = image
            menu.addItem(item)
        }
        return menu
    }

    private func showContextMenu(for event: NSEvent) -> Bool {
        guard let host, model.isPresented,
              let pill = regions.pill.flatMap(screenRect), pill.contains(pointer()),
              let menu = model.contextMenuProvider?()
        else { return false }
        NSMenu.popUpContextMenu(menu, with: event, for: host)
        updatePointer()
        return true
    }
}
