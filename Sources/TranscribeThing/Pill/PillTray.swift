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
    /// The three round buttons' tray: Send, Polish, Instruct.
    static let width: CGFloat = 2 * inset + 3 * buttonSize + 2 * spacing
    /// With Paste now first: only beside a ready pill (`PillVisual.ready`), never a recording's.
    static let widthWithPasteNow: CGFloat = width + pasteNowWidth + spacing + pasteNowGap
    /// How far left of its place the tray starts as it comes out, and how small (from its leading edge).
    static let slide: CGFloat = 10
    static let startScale: CGFloat = 0.8
    /// Between the tray and a button's card over it (the pointer on it).
    static let keyGap: CGFloat = 4
}

/// Send, Polish and Instruct (and Paste now, while it waits) for the dictation a pill shows, in a small capsule of the pill's own black beside it, with
/// no edge, out while the pointer is on the pill or the tray (`PillModel.openTray`), and while the talk key is down over
/// the dictation on its way (`PillTrayState.isAimed`). The whole tray comes out at once:
/// it fades in while it slides in from the pill's side and grows from its leading edge on a bouncy spring, and goes
/// back the same way. A button that's on is a white disc with a black glyph, as hands-free's finish is, and the pill
/// itself shows the same glyph inside (the wand, the plane). One that can't change this dictation
/// (Polish and Instruct on GigaAM while it's processed, Send with Instruct on) is dimmed and takes no click. A dictation whose text is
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
    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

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
        .overlay(alignment: .topTrailing) {
            // The card of the button under the pointer, over it after a short dwell (`PillCardOverButton`): rising in and fading out as tooltips do. One that comes straight over from the next
            // button, or goes to it, changes at once.
            let carriesOver = model.trayHintCarriesOver
            PillLingering(value: hintCard,
                          insertion: carriesOver ? .identity
                              : .opacity.combined(with: .offset(y: 3)).animation(.easeOut(duration: 0.14)),
                          fadeOut: model.trayHint == nil ? .easeOut(duration: 0.14) : nil,
                          fadeIn: carriesOver ? nil : .easeOut(duration: 0.14)) { toggle, leaving in
                let fromEnd = state.buttons.count - 1 - (state.buttons.firstIndex(of: toggle) ?? 0)
                PillCardOverButton(index: fromEnd) {
                    PillTrayHintCard(model: model, owner: owner, state: state, toggle: toggle, isShown: !leaving,
                                     regions: regions)
                }
                    // Each button's card is its own, so the one that gives way takes its regions with it: left behind,
                    // Polish's took the pointer on its way to Instruct's.
                    .id(toggle)
            }
            .alignmentGuide(.top) { $0[.bottom] }
        }
        .animation(slideAnimation) {
            $0.scaleEffect(shown ? 1 : PillTrayMetrics.startScale, anchor: .leading)
                .offset(x: shown ? 0 : -PillTrayMetrics.slide)
        }
        .animation(fadeAnimation) { $0.opacity(isOpen ? 1 : 0) }
        .allowsHitTesting(isOpen)
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setTray(owner, rect: isOpen ? rect : nil, by: holder)
        }
        .onChange(of: isOpen) { _, open in regions?.setTray(owner, rect: open ? frame : nil, by: holder) }
        .onDisappear { regions?.setTray(owner, rect: nil, by: holder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation options")
    }

    /// The button whose card is up: the one the pointer has been on a moment (`PillModel.trayHint`), or whose card's
    /// row it is on. None for Paste now, which says what it does.
    private var hintCard: PillToggle? {
        guard isOpen, let hint = model.trayHint, hint.owner == owner else { return nil }
        let toggle = hint.toggle.cardOf ?? hint.toggle
        guard toggle != .pasteNow, state.buttons.contains(toggle) else { return nil }
        return toggle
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
    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    private var toggle: PillToggle { button.toggle }
    private var isOn: Bool { state.isOn(toggle) }
    private var isEnabled: Bool { state.isEnabled(toggle) }
    /// The pointer is on it: a faint disc under it, there and gone at once.
    private var hovered: Bool { isLive && isEnabled && model.hoveredTrayButton == button }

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
                            .font(.system(size: 10, weight: .semibold))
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
        // Instruct's while it waits for the check keeps its white disc: it's on, there's only nothing to press.
        .disabled(!isEnabled && !(isOn && state.waitsForCheck))
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.26, bounce: 0.4), value: isOn)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setTrayButton(button, rect: isLive ? rect : nil, by: holder)
        }
        .onChange(of: isLive) { _, live in regions?.setTrayButton(button, rect: live ? frame : nil, by: holder) }
        .onDisappear { regions?.setTrayButton(button, rect: nil, by: holder) }
        .accessibilityLabel(toggle.title)
        .accessibilityValue(toggle == .pasteNow ? "" : isOn ? "On" : "Off")
        .accessibilityHint(toggle == .pasteNow ? "Pastes it before the dictations above it"
            : isEnabled ? (state.keys[toggle] ?? "") : state.reason(toggle))
    }
}

extension PillToggle {
    /// Its name as the row of the card it's in.
    var rowTitle: String { self == .polishInstructed ? "With instruction" : title }

    /// What it does, behind its card's "i" (`PillTrayInfo`): one line, for someone who never read the README.
    var hintText: String {
        switch self {
        case .send: "Presses Return after the text is pasted, so the message goes out at once."
        case .polish: "Gemini rewrites the dictation into the message you meant: no filler, no false starts, still "
            + "your words."
        case .polishInstructed: "Say in the dictation how to write it: politer, shorter, no slang."
        case .write: "Gemini does what you say: changes or translates the selected text, or writes a new one. It "
            + "comes up on a card."
        case .addInstructions: "Type or dictate more. Nothing is sent until you press the check."
        case .pasteNow: "Pastes it before the dictations above it."
        }
    }
}

enum PillTrayHintMetrics {
    /// What its "i" opens.
    static let infoWidth: CGFloat = 210
    static let cornerRadius: CGFloat = 10
    static let infoSize: CGFloat = 10
    /// Around the "i", where the pointer is on it too.
    static let infoReach: CGFloat = 5
    /// The card's title, and the row under it.
    static let rowHeight: CGFloat = 27
}

/// A card over the tray's button it's for: over its middle, and never past the tray's right end. `fromEnd`: from that
/// end to the button's middle.
private struct PillCardOverButton: Layout {
    var fromEnd: CGFloat

    /// The button `index` from the tray's right end.
    init(index: Int) {
        fromEnd = PillTrayMetrics.inset + PillTrayMetrics.buttonSize / 2
            + CGFloat(index) * (PillTrayMetrics.buttonSize + PillTrayMetrics.spacing)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(.unspecified) else { return .zero }
        return CGSize(width: size.width + max(0, fromEnd - size.width / 2), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .unspecified)
    }
}

/// Over the tray while the pointer has been on a button a moment (`PillModel.trayHint`): the button's name, "On" while
/// it's on (or, dimmed, why it is, in a word or two), and an "i": the pointer on that brings up what the button does and
/// its shortcut (`PillTrayInfo`). Two cards have a row under that, the one thing in them to press. Polish's: "With
/// instruction" (the user says in the dictation how to write it), checked while it's on. Instruct's, while the dictation
/// records: "Add additional instructions", which opens the field over the pill (`InstructionFieldView`). The card, down
/// to the tray, is the tray's (`PillHitRegions.trayMenus`), so the pointer climbing to it keeps it out, and its row takes
/// the click as the tray's buttons do (`PillTrayButton` with the row's `PillToggle`).
private struct PillTrayHintCard: View {
    let model: PillModel
    let owner: PillTrayOwner
    let state: PillTrayState
    let toggle: PillToggle
    let isShown: Bool
    var regions: PillHitRegions?

    @State private var frame: CGRect?
    @State private var rowFrame: CGRect?
    @State private var infoFrame: CGRect?
    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    /// The card itself, as the part of the tray the pointer may be on, and its row.
    private var card: PillTrayButton { PillTrayButton(owner: owner, toggle: toggle) }
    private var row: PillTrayButton {
        PillTrayButton(owner: owner, toggle: toggle == .write ? .addInstructions : .polishInstructed)
    }
    private var isEnabled: Bool { state.isEnabled(toggle) }
    private var hasRow: Bool { row.toggle.cardOf == toggle && state.isEnabled(row.toggle) }
    private var rowHovered: Bool { isShown && model.hoveredTrayButton == row }
    private var rowIsOn: Bool { state.isOn(row.toggle) }
    private var showsInfo: Bool { isShown && model.hoveredTrayInfo == card }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            title
                .padding(.horizontal, 8)
                .frame(height: PillTrayHintMetrics.rowHeight)
            if hasRow {
                cardRow
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(.white.opacity(0.12))
                            .frame(height: 1)
                            .padding(.horizontal, 6)
                    }
            }
        }
        .fixedSize()
        .background { PillTrayCardShape() }
        .overlay(alignment: .topTrailing) {
            PillLingering(value: showsInfo ? toggle : nil,
                          insertion: .opacity.combined(with: .offset(y: 3)).animation(.easeOut(duration: 0.12)),
                          fadeOut: .easeOut(duration: 0.12), fadeIn: .easeOut(duration: 0.12)) { toggle, _ in
                PillTrayInfo(toggle: toggle, row: hasRow ? row.toggle : nil, state: state, settings: model.settings)
                    .fixedSize()
            }
            .alignmentGuide(.top) { $0[.bottom] + PillTrayMetrics.keyGap }
            .allowsHitTesting(false)
        }
        // Down to the tray: the gap under it is the card's, so the pointer going up from the button doesn't close it.
        .padding(.bottom, PillTrayMetrics.keyGap)
        .contentShape(Rectangle())
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(isShown)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            report()
        }
        .onChange(of: isShown) { report() }
        .onChange(of: hasRow) { report() }
        .onDisappear {
            regions?.setTrayMenu(card, rect: nil, by: holder)
            regions?.setTrayButton(row, rect: nil, by: holder)
            regions?.setTrayInfo(card, rect: nil, by: holder)
        }
    }

    /// Where the pointer finds the card, its row and its "i", while it's up.
    private func report() {
        regions?.setTrayMenu(card, rect: isShown ? frame : nil, by: holder)
        regions?.setTrayButton(row, rect: isShown && hasRow ? rowFrame : nil, by: holder)
        regions?.setTrayInfo(card, rect: isShown ? infoFrame : nil, by: holder)
    }

    private var title: some View {
        HStack(spacing: 4) {
            Text(toggle.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.96))
            Image(systemName: "info.circle")
                .font(.system(size: PillTrayHintMetrics.infoSize, weight: .medium))
                .foregroundStyle(.white.opacity(showsInfo ? 1 : 0.5))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
                    infoFrame = rect.insetBy(dx: -PillTrayHintMetrics.infoReach, dy: -PillTrayHintMetrics.infoReach)
                    report()
                }
            if !isEnabled {
                Text(state.shortReason(toggle))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.62))
                    .padding(.leading, 2)
            } else if state.isOn(toggle) {
                Text("On")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .frame(height: 13)
                    .background(Capsule(style: .continuous).fill(PillPalette.finish))
                    .padding(.leading, 1)
            }
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(toggle.title)
        .accessibilityValue(state.isOn(toggle) ? "On" : "")
        .accessibilityHint(isEnabled ? toggle.hintText : state.reason(toggle))
    }

    /// The row's mark: a checkbox for what's on or off, a plus for the field it opens.
    @ViewBuilder private var rowMark: some View {
        if row.toggle == .addInstructions {
            Image(systemName: row.toggle.symbolName)
                .font(.system(size: 9, weight: .bold))
        } else if rowIsOn {
            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(PillPalette.finish)
            Image(systemName: "checkmark")
                .font(.system(size: 7, weight: .heavy))
                .foregroundStyle(.black)
        } else {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(.white.opacity(0.45), lineWidth: 1)
        }
    }

    private var cardRow: some View {
        Button {
            model.pressTray(row.toggle, on: state.dictation, byController: false)
        } label: {
            HStack(spacing: 6) {
                ZStack { rowMark }
                    .frame(width: 11, height: 11)
                Text(row.toggle.rowTitle)
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.white.opacity(rowHovered ? 1 : 0.94))
            .padding(.leading, 5)
            .padding(.trailing, 8)
            .frame(height: PillTrayHintMetrics.rowHeight - 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.white.opacity(rowHovered ? 0.14 : 0)))
            .contentShape(Rectangle())
            .transaction(value: rowHovered) { $0.animation = nil }
        }
        .buttonStyle(.plain)
        .padding(3)
        .accessibilityLabel(row.toggle.title)
        .accessibilityValue(row.toggle == .addInstructions ? "" : rowIsOn ? "On" : "Off")
        .accessibilityHint(row.toggle.hintText)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            rowFrame = rect
            report()
        }
    }
}

/// What a tray button does, over its card while the pointer is on the card's "i": its shortcut and, under it, what the
/// card's row does. Only to read: nothing in it takes a click.
private struct PillTrayInfo: View {
    let toggle: PillToggle
    /// The card's row, when it has one now.
    let row: PillToggle?
    let state: PillTrayState
    let settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    heading(toggle.title)
                    Spacer(minLength: 0)
                    if let key = state.keys[toggle] {
                        PillShortcutChips(shortcut: toggle.action.flatMap { settings.shortcuts[$0] }, fallback: key,
                                          size: .card)
                    }
                }
                text(toggle.hintText)
            }
            if !state.isEnabled(toggle) { text(state.reason(toggle)) }
            if let row {
                VStack(alignment: .leading, spacing: 3) {
                    heading(row.rowTitle)
                    text(row.hintText)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.top, 7)
        .padding(.bottom, 9)
        .frame(width: PillTrayHintMetrics.infoWidth, alignment: .leading)
        .background { PillTrayCardShape() }
        // VoiceOver has it as the card's and the row's own hints.
        .accessibilityHidden(true)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.96))
    }

    private func text(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5))
            .foregroundStyle(.white.opacity(0.66))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PillTrayCardShape: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PillTrayHintMetrics.cornerRadius, style: .continuous)
        shape.fill(PillPalette.fill).overlay { shape.strokeBorder(PillPalette.hairline, lineWidth: 1) }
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
                    // Its tray's hint card rises over the pills above it.
                    .zIndex(model.trayHint?.owner == .stacked(item.key) ? 1 : 0)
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
    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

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
                                                                  dy: -PillStackMetrics.gap / 2), by: holder)
            }
            .onDisappear { regions?.setStackPill(item.key, rect: nil, by: holder) }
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
