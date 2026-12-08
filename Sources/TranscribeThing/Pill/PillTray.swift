import SwiftUI

// MARK: - Tray

enum PillTrayMetrics {
    /// Between the pill's end and the tray.
    static let gap: CGFloat = 6
    static let buttonSize: CGFloat = 20
    static let spacing: CGFloat = 2
    /// Around the buttons, inside the tray's capsule.
    static let inset: CGFloat = 3
    static let height: CGFloat = buttonSize + 2 * inset
    /// Paste now's words, and the capsule around them: as tall as a round button, and a little apart from them.
    static let pasteNowFontSize: CGFloat = 10
    static let pasteNowPadding: CGFloat = 7
    static let pasteNowGap: CGFloat = 2
    static let pasteNowWidth: CGFloat = PillMetrics.textWidth(PillToggle.pasteNow.title, size: pasteNowFontSize,
                                                              weight: .semibold, rounded: false) + 2 * pasteNowPadding
    /// The four round buttons' tray: Send, Polish, Write, Translate.
    static let width: CGFloat = 2 * inset + 4 * buttonSize + 3 * spacing
    /// With Paste now first: only beside a ready pill (`PillVisual.ready`), never a recording's.
    static let widthWithPasteNow: CGFloat = width + pasteNowWidth + spacing + pasteNowGap
    /// How far left of its place the tray starts as it comes out, and how small (from its leading edge).
    static let slide: CGFloat = 10
    static let startScale: CGFloat = 0.8
    /// Between the tray and a button's shortcut over it (the pointer on it), and that label's height.
    static let keyGap: CGFloat = 4
    static let keyLabelHeight: CGFloat = 14
}

/// Send, Polish and Translate (and Paste now, while it waits) for the dictation a pill shows, in a small capsule of the pill's own black beside it, with
/// no edge, out while the pointer is on the pill or the tray (`PillModel.openTray`), and while the talk key is down over
/// the dictation on its way (`PillTrayState.isAimed`). The whole tray comes out at once:
/// it fades in while it slides in from the pill's side and grows from its leading edge on a bouncy spring, and goes
/// back the same way. A button that's on is a white disc with a black glyph, as hands-free's finish is, and the pill
/// itself shows the same glyph inside (the wand, Translate's glyph, the plane). One that can't change this dictation
/// (Polish and Translate on GigaAM while it's processed) is dimmed and takes no click. A dictation whose text is
/// there and waits for an older one's has Paste now first, in words on a faint capsule: it's done once, not on or off.
/// The pointer over a button
/// puts a faint disc under it at once, with no animation, and its shortcut over it after a short dwell
/// (`PillTrayState.keys`). The tray sits at the pill's
/// height, so it covers no more of what's above the Dock than the pill does.
///
/// It stays laid out while closed, invisible and out of the hit regions, so opening never waits for a layout pass and
/// VoiceOver reaches its buttons without a hover.
struct PillTray: View {
    /// The bottom pill's model: hover, tooltips and the click go through it.
    let model: PillModel
    let owner: PillTrayOwner
    let state: PillTrayState
    let isOpen: Bool
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGRect?

    var body: some View {
        let shown = isOpen || reduceMotion
        HStack(spacing: PillTrayMetrics.spacing) {
            ForEach(state.buttons, id: \.self) { toggle in
                PillTrayButtonView(model: model, button: PillTrayButton(owner: owner, toggle: toggle), state: state,
                                   isLive: isOpen, regions: regions)
                    .padding(.trailing, toggle == .pasteNow ? PillTrayMetrics.pasteNowGap : 0)
            }
        }
        .padding(PillTrayMetrics.inset)
        .background { PillCapsule(drawsEdge: false) }
        .fixedSize()
        .contentShape(Capsule(style: .continuous))
        // Its gaps take a click too: nothing reaches the pill or the app under it.
        .onTapGesture {}
        .animation(slideAnimation) {
            $0.scaleEffect(shown ? 1 : PillTrayMetrics.startScale, anchor: .leading)
                .offset(x: shown ? 0 : -PillTrayMetrics.slide)
        }
        .animation(fadeAnimation) { $0.opacity(isOpen ? 1 : 0) }
        .allowsHitTesting(isOpen)
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setTray(owner, rect: isOpen ? rect : nil)
        }
        .onChange(of: isOpen) { _, open in regions?.setTray(owner, rect: open ? frame : nil) }
        .onDisappear { regions?.setTray(owner, rect: nil) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation options")
    }

    /// In and back on a bouncy spring: a little past its place, then settled.
    private var slideAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.22, bounce: 0.38)
    }

    private var fadeAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: 0.14)
    }
}

/// One round button of the tray: its glyph, a white disc when it's on, a faint disc under the pointer. Hover comes from
/// the controller, which tracks the pointer for the never-key panel (`PillModel.hoveredTrayButton`).
private struct PillTrayButtonView: View {
    let model: PillModel
    let button: PillTrayButton
    let state: PillTrayState
    /// The tray is out: it reports its region and shows its tooltip.
    var isLive = true
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGRect?

    private var toggle: PillToggle { button.toggle }
    private var isOn: Bool { state.isOn(toggle) }
    private var isEnabled: Bool { state.isEnabled(toggle) }
    /// The pointer is on it: a faint disc under it, there and gone at once.
    private var hovered: Bool { isLive && isEnabled && model.hoveredTrayButton == button }
    /// The pointer has been on it a moment: its shortcut shows over it. Polish's wand shows its menu instead.
    private var showsHint: Bool {
        isLive && isEnabled && model.trayHint == button && state.keys[toggle] != nil && toggle != .polish
    }
    /// The wand's menu (`PillWandMenu`): out once the pointer has been on the wand a moment, as a shortcut would be,
    /// and while it's on the menu's own row.
    private var showsWandMenu: Bool {
        guard toggle == .polish, isLive, isEnabled, let hint = model.trayHint, hint.owner == button.owner else {
            return false
        }
        return hint.toggle == .polish || hint.toggle == .polishInstructed
    }

    var body: some View {
        Button {
            model.pressTray(toggle, on: state.dictation, byController: false)
        } label: {
            Group {
                if toggle == .pasteNow {
                    Text(toggle.title)
                        .font(.system(size: PillTrayMetrics.pasteNowFontSize, weight: .semibold))
                        .foregroundStyle(.white.opacity(hovered ? 1 : 0.92))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, PillTrayMetrics.pasteNowPadding)
                        .frame(height: PillTrayMetrics.buttonSize)
                        .background(Capsule(style: .continuous).fill(.white.opacity(hovered ? 0.22 : 0.12)))
                        .contentShape(Capsule(style: .continuous))
                } else {
                    ZStack {
                        Circle()
                            .fill(isOn ? PillPalette.finish : .white.opacity(hovered ? 0.16 : 0))
                            .brightness(isOn && hovered ? 0.04 : 0)
                        Image(systemName: toggle.symbolName)
                            .font(.system(size: toggle == .translate ? 9 : 10, weight: .semibold))
                            .foregroundStyle(isOn ? Color.black
                                : .white.opacity(isEnabled ? (hovered ? 1 : 0.9) : 0.28))
                            .symbolEffect(.bounce, options: .speed(1.4), value: reduceMotion ? false : isOn)
                    }
                    .frame(width: PillTrayMetrics.buttonSize, height: PillTrayMetrics.buttonSize)
                    .contentShape(Circle())
                }
            }
            // The hover is never animated, whatever else animates as the pointer comes or goes.
            .transaction(value: hovered) { $0.animation = nil }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.26, bounce: 0.4), value: isOn)
        .overlay(alignment: .bottom) {
            if toggle == .polish {
                PillWandMenu(model: model, owner: button.owner, state: state, isShown: showsWandMenu,
                             regions: regions)
                    .fixedSize()
                    .offset(y: -(PillTrayMetrics.buttonSize + PillTrayMetrics.inset))
            }
        }
        .overlay(alignment: .top) {
            // Its shortcut, over it, above the tray, after a short dwell, rising in and fading out as tooltips do. One
            // that comes straight over from the next button, or goes to it, is there or gone at once.
            let carriesOver = model.trayHintCarriesOver
            PillLingering(value: showsHint ? state.keys[toggle] : nil,
                          insertion: carriesOver ? .identity
                              : .opacity.combined(with: .offset(y: 3)).animation(.easeOut(duration: 0.14)),
                          fadeOut: model.trayHint == nil ? .easeOut(duration: 0.14) : nil,
                          fadeIn: carriesOver ? nil : .easeOut(duration: 0.14)) { key, _ in
                PillTrayKeyLabel(key: key)
                    .fixedSize()
                    .offset(y: -(PillTrayMetrics.keyLabelHeight + PillTrayMetrics.inset + PillTrayMetrics.keyGap))
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setTrayButton(button, rect: isLive ? rect : nil)
        }
        .onChange(of: isLive) { _, live in regions?.setTrayButton(button, rect: live ? frame : nil) }
        .onDisappear { regions?.setTrayButton(button, rect: nil) }
        .accessibilityLabel(toggle.title)
        .accessibilityValue(toggle == .pasteNow ? "" : isOn ? "On" : "Off")
        .accessibilityHint(toggle == .pasteNow ? "Pastes it before the dictations above it"
            : isEnabled ? (state.keys[toggle] ?? "") : PillTrayState.reason(toggle))
    }
}

/// The menu over Polish's wand, out after the same dwell as a shortcut, in place of the wand's: "Polish" with its
/// shortcut, and Polish with an instruction (the user says in the dictation how to write it: without slang, politely),
/// checked while it's on. The whole menu, down to the tray, is the tray's (`PillHitRegions.trayMenus`), so the pointer
/// crossing over keeps it out; its row takes the click as the tray's buttons do (`PillTrayButton` with
/// `.polishInstructed`).
private struct PillWandMenu: View {
    let model: PillModel
    let owner: PillTrayOwner
    let state: PillTrayState
    let isShown: Bool
    var regions: PillHitRegions?

    @State private var frame: CGRect?
    @State private var rowFrame: CGRect?

    private var row: PillTrayButton { PillTrayButton(owner: owner, toggle: .polishInstructed) }
    private var hovered: Bool { isShown && model.hoveredTrayButton == row }
    private var isOn: Bool { state.isOn(.polishInstructed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: PillToggle.polish.symbolName)
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 12)
                Text("Polish")
                    .font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 8)
                if let key = state.keys[.polish] { PillTrayKeyLabel(key: key) }
            }
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 7)
            .frame(height: 20)
            Button {
                model.pressTray(.polishInstructed, on: state.dictation, byController: false)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOn ? "checkmark" : "text.bubble")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 12)
                    Text("With instruction")
                        .font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 8)
                }
                .foregroundStyle(.white.opacity(hovered ? 1 : 0.92))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.white.opacity(hovered ? 0.16 : 0)))
                .contentShape(Rectangle())
                .transaction(value: hovered) { $0.animation = nil }
            }
            .buttonStyle(.plain)
            .help("Say in the dictation how to write it: without slang, more politely, shorter.")
            .accessibilityLabel(PillToggle.polishInstructed.title)
            .accessibilityValue(isOn ? "On" : "Off")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
                rowFrame = rect
                regions?.setTrayButton(row, rect: isShown ? rect : nil)
            }
        }
        .padding(4)
        .frame(minWidth: 150)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PillPalette.fill)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(PillPalette.hairline, lineWidth: 1)
                }
        }
        // Down to the tray: the gap under it is the menu's, so the pointer going up from the wand doesn't close it.
        .padding(.bottom, PillTrayMetrics.keyGap + PillTrayMetrics.inset)
        .contentShape(Rectangle())
        .environment(\.colorScheme, .dark)
        .opacity(isShown ? 1 : 0)
        .animation(.easeOut(duration: 0.14), value: isShown)
        .allowsHitTesting(isShown)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setTrayMenu(owner, rect: isShown ? rect : nil)
        }
        .onChange(of: isShown) { _, shown in
            regions?.setTrayMenu(owner, rect: shown ? frame : nil)
            regions?.setTrayButton(row, rect: shown ? rowFrame : nil)
        }
        .onDisappear {
            regions?.setTrayMenu(owner, rect: nil)
            regions?.setTrayButton(row, rect: nil)
        }
    }
}

/// A tray button's shortcut over it while the pointer is on it: "fn ↩", "fn P", "fn T", on a small keycap of the
/// pill's black with its hairline, so it reads on light and dark apps alike.
struct PillTrayKeyLabel: View {
    let key: String

    var body: some View {
        Text(key)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 4)
            .frame(minWidth: PillTrayMetrics.keyLabelHeight, minHeight: PillTrayMetrics.keyLabelHeight)
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(PillPalette.fill)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(PillPalette.hairline, lineWidth: 1)
                    }
            }
            .environment(\.colorScheme, .dark)
            .accessibilityHidden(true)
    }
}

// MARK: - Stack

enum PillStackMetrics {
    /// Between two stacked pills, and between the nearest one and the bottom pill's tallest state.
    static let gap: CGFloat = 6
    /// A stacked pill is always processing: the push-to-talk height.
    static let pillHeight: CGFloat = PillMetrics.listeningSize.height
    /// A stacked pill is drawn this much smaller and this dim, so the bottom pill (the dictation being recorded, or the
    /// newest, the one the keys go to) stands out. The one whose tray the pointer opened is full size, its tray too.
    /// The bottom pill is as dim while it's dashed, at its full size (`PillModel.dims`).
    static let compactScale: CGFloat = 0.78
    static let compactOpacity: Double = 0.6
    /// A stacked pill's height while it's small.
    static let compactHeight: CGFloat = pillHeight * compactScale
    /// How many stacked pills show; older ones fold into "+N" on top.
    static let shownLimit = 3
    static let moreHeight: CGFloat = 18
    /// From the nearest stacked pill down to the bottom pill: the bottom pill's tallest state and a gap.
    static let descent: CGFloat = PillMetrics.maxHeight + gap

    /// How tall `count` stacked pills stand, their gaps and "+N" included, with room for one of them grown to full
    /// size under the pointer.
    static func height(for count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let shown = min(count, shownLimit)
        return CGFloat(shown) * (compactHeight + gap) + (pillHeight - compactHeight)
            + (count > shownLimit ? moreHeight + gap : 0)
    }

    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.36, bounce: 0.2)
    }
}

/// Dictations still on their way while a newer one is on the bottom pill (recording, or itself on its way): each on its
/// own pill, the newest nearest, the oldest on top, so they read in the order their text will come. Each shows its own
/// state as the bottom pill would (its count, its glyphs, its model's ring, its dashed edge) and has its own tray, all
/// smaller and dimmer than the bottom pill until the pointer opens that tray (`PillStackMetrics.compactScale`). A
/// dictation the bottom pill hands up rises out of it; one that's pasted fades where it stands and the pills above
/// settle down into its place. Past `PillStackMetrics.shownLimit` the oldest fold into "+N" on top.
struct PillStack: View {
    let model: PillModel
    var regions: PillHitRegions?
    /// The bottom pill holds its place (a dictation is on it) and the pill mode shows pills at all.
    var isShown = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = isShown ? model.stack : []
        let shown = Array(items.prefix(PillStackMetrics.shownLimit))
        let more = items.count - shown.count
        VStack(spacing: PillStackMetrics.gap) {
            if more > 0 {
                PillStackMore(count: more)
                    .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .bottom)))
            }
            ForEach(shown.reversed(), id: \.key) { item in
                PillStackRow(parent: model, item: item, regions: regions)
                    .transition(rowTransition(item.key))
            }
        }
        .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: items.map(\.key))
        .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: more)
        .onChange(of: items.map(\.key), initial: true) { old, new in
            for key in Set(old).subtracting(new) { regions?.setStackPill(key, rect: nil) }
        }
    }

    /// In from the bottom pill's place, rising; out where it stands, as the pill leaves, or down onto the bottom pill
    /// when it's the one coming down to it (`PillModel.descentKey`).
    private func rowTransition(_ key: UUID) -> AnyTransition {
        if reduceMotion { return .opacity.animation(.easeInOut(duration: 0.15)) }
        return .asymmetric(
            insertion: .offset(y: PillStackMetrics.pillHeight + PillStackMetrics.gap)
                .combined(with: .opacity)
                .animation(.spring(duration: 0.38, bounce: 0.22)),
            removal: .modifier(active: PillStackRowExit(model: model, key: key, isGone: true),
                               identity: PillStackRowExit(model: model, key: key, isGone: false))
                .animation(.easeOut(duration: PillMotion.exitDuration)))
    }
}

/// A stacked pill leaving: fading where it stands as it shrinks a little, or, coming down to the bottom pill (the one
/// there was canceled), sliding down onto it as it fades, while the bottom pill comes in under it. Which one is read as
/// it leaves, from the model.
private struct PillStackRowExit: ViewModifier {
    let model: PillModel
    let key: UUID
    let isGone: Bool

    func body(content: Content) -> some View {
        let descends = model.descentKey == key
        content
            .opacity(isGone ? 0 : 1)
            .scaleEffect(isGone && !descends ? 0.86 : 1, anchor: .bottom)
            .offset(y: isGone && descends ? PillStackMetrics.descent : 0)
    }
}

/// One stacked pill: its own pill model draws it (`PillModel.stackModels`), with its tray beside it, both small and
/// dim (`PillStackMetrics.compactScale`) until the pointer opens its tray. A click on a dashed one takes its click
/// away back.
private struct PillStackRow: View {
    let parent: PillModel
    let item: PillStackItem
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let child = parent.stackModels[item.key] {
            let owner = PillTrayOwner.stacked(item.key)
            let compact = parent.isCompact(item.key)
            let scale = compact ? PillStackMetrics.compactScale : 1
            PillCompactLayout(scale: scale) {
                PillView(model: child)
                    .contentShape(Capsule(style: .continuous))
                    .onTapGesture { parent.onStackClick?(item.key) }
                    .overlay(alignment: .trailing) {
                        PillTray(model: parent, owner: owner, state: item.tray, isOpen: parent.showsTray(owner),
                                 regions: regions)
                            .alignmentGuide(.trailing) { $0[.leading] - PillTrayMetrics.gap }
                    }
                    .scaleEffect(scale)
            }
            .compositingGroup()
            .opacity(compact ? PillStackMetrics.compactOpacity : 1)
            .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: compact)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
                // With its hover margin to the sides, and half the gap above and below.
                regions?.setStackPill(item.key, rect: rect.insetBy(dx: -PillMetrics.hoverMargin,
                                                                  dy: -PillStackMetrics.gap / 2))
            }
            .onDisappear { regions?.setStackPill(item.key, rect: nil) }
        }
    }
}

/// Lays its one view out at its own size and takes `scale` of it in the stack: the view, drawn at that scale
/// (`scaleEffect`), fills it exactly. Animates with the scale, so the pills around move as it grows or shrinks.
private struct PillCompactLayout: Layout {
    var scale: CGFloat

    var animatableData: CGFloat {
        get { scale }
        set { scale = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let size = view.sizeThatFits(.unspecified)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        view.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                   proposal: ProposedViewSize(view.sizeThatFits(.unspecified)))
    }
}

/// "+2" on top of the stack: older dictations still on their way that don't get a pill of their own.
private struct PillStackMore: View {
    let count: Int

    var body: some View {
        let shape = Capsule(style: .continuous)
        Text("+\(count)")
            .font(PillMetrics.captionFont)
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.75))
            .padding(.horizontal, 8)
            .frame(height: PillStackMetrics.moreHeight)
            .background {
                shape.fill(PillPalette.fill)
                    .overlay { shape.ring(1).fill(PillPalette.hairline, style: FillStyle(eoFill: true)) }
                    .shadow(color: .black.opacity(0.18), radius: 4, x: 0, y: 2)
            }
            .fixedSize()
            .compositingGroup()
            .opacity(PillStackMetrics.compactOpacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(count) more \(count == 1 ? "dictation" : "dictations") on the way")
    }
}
