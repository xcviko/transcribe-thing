import SwiftUI

enum PillCanvasMetrics {
    /// Fixed transparent canvas: room for the widest pill, the chip over it and two stacked cards with their text
    /// boxes full (about 250 pt each), with their shadows. Clicks pass through everywhere but the pill and the cards,
    /// so the height costs nothing.
    static let size = CGSize(width: 480, height: 640)
    /// Canvas bottom → pill bottom; leaves room for the pill's shadow.
    static let pillBottomInset: CGFloat = 24
    /// Toasts sit 10 pt above the pill's tallest state, so they never move while the pill changes shape.
    static let toastLift: CGFloat = pillBottomInset + PillMetrics.maxHeight + 10
    /// While the model chip floats above the pill, toasts step up by its height and gap.
    static let chipLift: CGFloat = PillMetrics.chipLift
    static let space = "tt.pill.canvas"
}

/// Interactive rectangles in canvas coordinates (top-left origin), reported by the views so the controller
/// can make everything else click-through.
@MainActor
final class PillHitRegions {
    private(set) var pill: CGRect?
    private(set) var controls: [PillControl: CGRect] = [:]
    /// The model chip above the pill, while it opens the model menu (hands-free).
    private(set) var chip: CGRect?
    private(set) var toasts: [String: CGRect] = [:]
    /// The trays beside the pills while they're out, and their buttons.
    private(set) var trays: [PillTrayOwner: CGRect] = [:]
    private(set) var trayButtons: [PillTrayButton: CGRect] = [:]
    /// The card over a tray's button while it's out (`PillTrayHintCard`), by that button: part of its tray, its row one
    /// of the buttons. One card takes the other's place while that one is
    /// still leaving, so each clears only its own.
    private(set) var trayMenus: [PillTrayButton: CGRect] = [:]
    /// The cards' "i"s, by the same buttons.
    private(set) var trayInfos: [PillTrayButton: CGRect] = [:]
    /// The pills stacked above the bottom one, by their dictations' keys, with their hover margins.
    private(set) var stackPills: [UUID: CGRect] = [:]
    /// Read Aloud's player in the pill's place (with its hover margin), and its buttons while they're out.
    private(set) var reader: CGRect?
    /// The player's buttons beside it while they're out, gaps and all: the pointer crossing them keeps them out.
    private(set) var readerTray: CGRect?
    private(set) var readerButtons: [ReaderCommand: CGRect] = [:]
    /// The player's bars: a press there, and a drag along them, moves the reading (`ReaderScrub`).
    private(set) var readerWave: CGRect?
    /// Instruct's field over the pill, in a window of its own laid out as this canvas (`InstructionFieldCanvas`).
    private(set) var field: CGRect?
    var onChange: (() -> Void)?

    /// Who reports a region. Taken off the canvas and put back (Undo right after Esc), a view is there twice for a
    /// moment, and the one that goes reports last: it takes back its own report, and the other's stays.
    final class Holder {
        /// Only a view that came onto the canvas has a place, until it goes. As a pill comes back SwiftUI may lay a view
        /// out once where it was and drop it for another, without it ever appearing or going: it said a place, and nobody
        /// would have taken that back.
        fileprivate(set) var isOnCanvas: Bool

        init(isOnCanvas: Bool = false) { self.isOnCanvas = isOnCanvas }
    }

    private enum Region: Hashable {
        case pill, chip, reader, readerTray, readerWave, field
        case control(PillControl), toast(String), tray(PillTrayOwner), stackPill(UUID), readerButton(ReaderCommand)
        case trayButton(PillTrayButton), trayMenu(PillTrayButton), trayInfo(PillTrayButton)
    }

    /// How many times the views were asked to say again where they are (`reread`).
    @Observable final class Readings {
        fileprivate(set) var count = 0
    }

    let readings = Readings()
    private var rereading: Task<Void, Never>?
    /// Longer than a frame: what moved in this one stands still by then.
    static let rereadDelay: TimeInterval = 0.05

    /// Every view says again where it is, in a moment. SwiftUI says at most one change of place a frame, and a pill that
    /// shows again while it was leaving, or from nothing (Undo, Continue, the next dictation), is laid out twice in one:
    /// where it was, then where it belongs. The second went unsaid, and the buttons took the pointer and the clicks where
    /// they weren't.
    func reread() {
        guard rereading == nil else { return }
        rereading = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.rereadDelay))
            guard let self else { return }
            rereading = nil
            readings.count &+= 1
        }
    }

    private var reports: [Region: [(holder: Holder, rect: CGRect)]] = [:]
    private let anyone = Holder()

    /// Where `region` is once `holder` has reported `rect`: where the newest view that still shows it says. With no
    /// holder, nil takes it away whoever reported it.
    private func settle(_ region: Region, _ rect: CGRect?, by holder: Holder?) -> CGRect? {
        var reported = reports[region] ?? []
        if let rect, holder?.isOnCanvas ?? true {
            let holder = holder ?? anyone
            if let index = reported.firstIndex(where: { $0.holder === holder }) {
                reported[index].rect = rect
            } else {
                reported.append((holder, rect))
            }
        } else if let holder {
            reported.removeAll { $0.holder === holder }
        } else {
            reported = []
        }
        reports[region] = reported.isEmpty ? nil : reported
        return reported.last?.rect
    }

    func setField(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.field, rect, by: holder)
        guard field != rect else { return }
        field = rect
        onChange?()
    }

    func setPill(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.pill, rect, by: holder)
        guard pill != rect else { return }
        pill = rect
        onChange?()
    }

    func setControl(_ control: PillControl, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.control(control), rect, by: holder)
        guard controls[control] != rect else { return }
        controls[control] = rect
        onChange?()
    }

    func setChip(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.chip, rect, by: holder)
        guard chip != rect else { return }
        chip = rect
        onChange?()
    }

    func setToast(_ key: String, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.toast(key), rect, by: holder)
        guard toasts[key] != rect else { return }
        toasts[key] = rect
        onChange?()
    }

    func setTray(_ owner: PillTrayOwner, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.tray(owner), rect, by: holder)
        guard trays[owner] != rect else { return }
        trays[owner] = rect
        onChange?()
    }

    func setTrayMenu(_ card: PillTrayButton, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.trayMenu(card), rect, by: holder)
        guard trayMenus[card] != rect else { return }
        trayMenus[card] = rect
        onChange?()
    }

    func setTrayInfo(_ card: PillTrayButton, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.trayInfo(card), rect, by: holder)
        guard trayInfos[card] != rect else { return }
        trayInfos[card] = rect
        onChange?()
    }

    func setTrayButton(_ button: PillTrayButton, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.trayButton(button), rect, by: holder)
        guard trayButtons[button] != rect else { return }
        trayButtons[button] = rect
        onChange?()
    }

    func setReader(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.reader, rect, by: holder)
        guard reader != rect else { return }
        reader = rect
        onChange?()
    }

    func setReaderTray(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.readerTray, rect, by: holder)
        guard readerTray != rect else { return }
        readerTray = rect
        onChange?()
    }

    func setReaderWave(_ rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.readerWave, rect, by: holder)
        guard readerWave != rect else { return }
        readerWave = rect
        onChange?()
    }

    func setReaderButton(_ command: ReaderCommand, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.readerButton(command), rect, by: holder)
        guard readerButtons[command] != rect else { return }
        readerButtons[command] = rect
        onChange?()
    }

    func setStackPill(_ key: UUID, rect: CGRect?, by holder: Holder? = nil) {
        let rect = settle(.stackPill(key), rect, by: holder)
        guard stackPills[key] != rect else { return }
        stackPills[key] = rect
        onChange?()
    }
}

extension View {
    /// Tells `report` where the view is on the canvas, as it moves and whenever `regions` has it read again. `holder`:
    /// the one the view's regions are reported by, on the canvas as long as the view is.
    func onCanvasFrame(_ regions: PillHitRegions?, of holder: PillHitRegions.Holder? = nil,
                       _ report: @escaping (CGRect) -> Void) -> some View {
        modifier(CanvasFrameReporter(regions: regions, holder: holder, report: report))
    }
}

private struct CanvasFrameReporter: ViewModifier {
    let regions: PillHitRegions?
    let holder: PillHitRegions.Holder?
    let report: (CGRect) -> Void

    private struct Reading: Equatable, Sendable {
        var rect: CGRect
        var count: Int
    }

    private final class Last {
        var rect: CGRect?
    }

    /// Where the view was last said to be: said again as it appears, since the first time came before that.
    @State private var last = Last()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Reading.self) { [count = regions?.readings.count ?? 0] in
                Reading(rect: $0.frame(in: .named(PillCanvasMetrics.space)), count: count)
            } action: {
                last.rect = $0.rect
                report($0.rect)
            }
            .onAppear {
                holder?.isOnCanvas = true
                if let rect = last.rect { report(rect) }
            }
            .onDisappear { holder?.isOnCanvas = false }
    }
}

/// Everything the floating panel draws: the pill (with its hover margin and tooltip) and the toasts, which grow out of
/// it. With nothing on the pill, the newest toast takes the pill's place and the pill waits under it; while a
/// dictation is on the pill, the toasts stand above it.
struct PillCanvasView: View {
    let model: PillModel
    let toasts: ToastCenter
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The pill's area as last laid out, handed back to the hit regions when a toast uncovers it.
    @State private var pillRect: CGRect?
    /// The last toast is closing back into the pill's slot: the pill waits under it until it's done.
    @State private var closingIntoSlot = false
    /// There were toasts as of the last update. In the update that takes the last one away it's still true, so the
    /// resting pill stays under it from that very update on (`closingIntoSlot` takes over right after): set a pass
    /// late, the pill showed whole over the closing toast, then left again.
    @State private var hadToasts = false

    private var showsRestTooltip: Bool {
        guard model.isPresented, model.visiblePhase.isIdle, toasts.notices.isEmpty else { return false }
        return model.showsTooltip || model.isHelloActive
    }

    /// The Switch model hint over a long push-to-talk hold (the controller decides when).
    private var showsSwitchHint: Bool {
        model.isPresented && model.settings.showsPillHints && model.visiblePhase == .listening && model.showsTabHint
            && model.settings.shortcuts[.switchModel] != nil
    }

    /// A word about a key that did nothing (`PillModel.keyHint`), over a dictation, while hints above the pill are on.
    private var showsKeyHint: Bool {
        model.isPresented && model.settings.showsPillHints && model.keyHint != nil && model.visiblePhase.isRecording
    }

    /// How much of the selected text the dictation works on (`PillModel.selectionChip`), in the chip's place while
    /// hints above the pill are on. The model chip, up for a moment after a switch, goes over it.
    private var showsSelectionChip: Bool {
        model.isPresented && model.settings.showsPillHints && model.selectionChip != nil && !model.showsChip
            && (model.visiblePhase.isRecording || model.visiblePhase == .processing)
    }

    /// The model chip, or a hint in its place, floats above the pill: toasts make room for it.
    private var showsChip: Bool {
        let chip = model.isPillAllowed && model.showsChip
            && (model.visiblePhase.isRecording || model.visiblePhase == .processing
                || model.visiblePhase == .error && model.errorMessage != nil)
        return model.isPresented && (chip || showsKeyHint || showsSelectionChip)
    }

    /// The pill keeps its place under the toasts while it shows a dictation (or the hello); otherwise (at rest, hidden
    /// until the next dictation, or in Never mode) the newest toast takes it.
    private var pillHoldsSlot: Bool {
        model.showsReader || model.isPresented && (!model.visiblePhase.isIdle || model.isHelloActive)
    }

    /// The resting pill is under a toast that took its place: it steps aside, and comes back (at once) as the last
    /// toast closes back into its slot (`slotHandover`).
    private var pillCovered: Bool {
        model.showsReader
            || model.isPresented && !pillHoldsSlot && (!toasts.notices.isEmpty || hadToasts || closingIntoSlot)
    }

    /// How long the last toast takes to close back into the pill's slot: the duration of `ToastStack`'s closing spring.
    static let toastClosing: TimeInterval = 0.3
    /// How long the resting pill waits under the last toast closing into its slot: until the card has closed into the
    /// pill's own shape (`ToastOrigin.pillComesBack`), so the pill takes over from it with no seam. Sooner, the card
    /// still wider than the pill showed around it as a dark halo.
    /// The spring is within a point of the pill by then; the card itself is dropped later (`ToastStack`), so the two
    /// overlap and never leave the slot empty.
    static let slotHandover: TimeInterval = toastClosing + 0.05

    /// Toasts stand above a pill that holds its place (and above the pills stacked over it: `stackHeight`), and in its
    /// slot, bottoms aligned, when it doesn't.
    static func toastBottomPadding(pillOnScreen: Bool, showsChip: Bool, stackHeight: CGFloat = 0) -> CGFloat {
        guard pillOnScreen else { return PillCanvasMetrics.pillBottomInset }
        return PillCanvasMetrics.toastLift + (showsChip ? PillCanvasMetrics.chipLift : 0) + stackHeight
    }

    /// How tall the pills stacked above the bottom one stand, their gaps included, and the field over them: what toasts
    /// make room for.
    private var stackHeight: CGFloat {
        guard model.isPresented, pillHoldsSlot else { return 0 }
        return pillsHeight + (model.field == nil ? 0 : model.fieldHeight + PillStackMetrics.gap)
    }

    private var pillsHeight: CGFloat {
        PillStackMetrics.height(for: model.stack.count)
            + (model.readerIsBehind ? ReaderPillMetrics.height + PillStackMetrics.gap : 0)
    }

    /// Canvas bottom → the bottom of Instruct's field: over the pill, its chip or hint, and the pills stacked above it.
    var fieldLift: CGFloat { stackLift + pillsHeight }

    /// How wide Instruct's field is, and how far right of the pill's middle its own is: it runs from the left end of the
    /// instruction's pill to the right end of its tray, which stays out while the field is open. The pill is as wide
    /// recording as waiting (`PillMetrics.waitingSize`), so the field stays put as one becomes the other.
    var fieldSpan: FieldSpan {
        let waiting = model.waitingLength ?? model.stack.lazy.compactMap(\.waitingLength).first
        let pill = waiting.map { PillMetrics.waitingSize(length: $0).width }
            ?? PillView(model: model, context: .panel(nil)).visual.size.width
        let beside = PillTrayMetrics.gap + PillTrayMetrics.width
        return FieldSpan(width: pill + beside, offset: beside / 2)
    }

    struct FieldSpan: Equatable {
        var width: CGFloat
        var offset: CGFloat
    }

    /// How far over the pill's place the player stands: in it, or, behind a dictation, over the pills stacked above.
    private var readerLift: CGFloat {
        guard model.readerIsBehind else { return 0 }
        return stackLift + PillStackMetrics.height(for: model.stack.count) - PillCanvasMetrics.pillBottomInset
    }

    /// Toasts make room for the chip, and for the Switch model hint too when pills are stacked: the stack stands above
    /// either (`stackLift`), and the toasts above the stack.
    private var toastsClearChip: Bool { showsChip || (stackHeight > 0 && showsSwitchHint) }

    /// The stack stands above the chip (or a hint in its place) while one floats over the pill.
    private var stackLift: CGFloat {
        PillCanvasMetrics.pillBottomInset + PillMetrics.maxHeight + PillStackMetrics.gap
            + (showsChip || showsSwitchHint ? PillCanvasMetrics.chipLift : 0)
    }

    /// Where the newest toast grows out of: the pill's slot, or the dictation's pill under the toasts.
    private var toastOrigin: ToastOrigin {
        guard pillHoldsSlot else { return ToastOrigin(pillComesBack: model.isPresented) }
        let pill = model.showsReader ? ReaderPillMetrics.size : PillView(model: model, context: .panel(nil)).visual.size
        let lift = Self.toastBottomPadding(pillOnScreen: true, showsChip: toastsClearChip, stackHeight: stackHeight)
            - PillCanvasMetrics.pillBottomInset
        return ToastOrigin(size: pill, drop: lift)
    }

    /// Toasts stand above the pill the moment it shows in their slot (it's there at once, so a toast still rising
    /// out of the slot was drawn under it), and settle into the slot only once its exit has played out, so they never
    /// slide over the fading pill.
    private var slotAnimation: Animation? {
        guard !pillHoldsSlot else { return nil }
        let move: Animation = reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.15)
        return move.delay(reduceMotion ? PillMotion.reducedExitDuration : PillMotion.exitDuration)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ToastStack(center: toasts, regions: regions, origin: toastOrigin)
                .padding(.bottom, Self.toastBottomPadding(pillOnScreen: pillHoldsSlot, showsChip: toastsClearChip,
                                                          stackHeight: stackHeight))
                .animation(slotAnimation, value: pillHoldsSlot)
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.15),
                           value: showsChip)
                .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: stackHeight)
            pillArea
                // The player has grown out of it: gone in that very frame, not leaving under it.
                .animation(nil) { $0.opacity(model.readerReplacesPill ? 0 : 1) }
                .padding(.bottom, PillCanvasMetrics.pillBottomInset - PillMetrics.hoverMargin)
                // Its tray's hint card rises over the stacked pills above it.
                .zIndex(model.trayHint?.owner == .bottom ? 1 : 0)
            // Read Aloud's player, in the pill's place while nothing is dictated; a dictation sends it up behind it, small
            // and dim until the pointer comes onto it. One view all along, so it moves from one place to the other.
            if model.showsReaderPill, let reader = model.reader {
                let compact = model.isReaderCompact
                ReaderPill(model: model, state: reader,
                           fromPill: model.readerCameFromPill && !reduceMotion, isBehind: model.readerIsBehind,
                           isCompact: compact, regions: regions)
                    // One frame whichever its size, so it shrinks and grows about the pill's own middle.
                    .frame(width: ReaderPillMetrics.width, height: ReaderPillMetrics.height, alignment: .bottom)
                    .scaleEffect(compact ? PillStackMetrics.compactScale : 1, anchor: .bottom)
                    .compositingGroup()
                    .opacity(compact ? PillStackMetrics.compactOpacity : 1)
                    .offset(y: -readerLift)
                    .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: compact)
                    .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: readerLift)
                    .padding(.bottom, PillCanvasMetrics.pillBottomInset
                        + (PillMetrics.maxHeight - ReaderPillMetrics.height) / 2)
                    .transition(readerTransition)
                    .zIndex(1)
            }
            // Older dictations still on their way, each on its own pill above this one. Over the pill's hover margin,
            // which reaches up to the nearest of them: a click there is the stacked pill's.
            PillStack(model: model, regions: regions, isShown: model.isPresented && pillHoldsSlot)
                .padding(.bottom, stackLift)
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.15),
                           value: stackLift)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .coordinateSpace(.named(PillCanvasMetrics.space))
        .onChange(of: toasts.notices.isEmpty, initial: true) { old, empty in
            if old != empty { closingIntoSlot = empty }
            hadToasts = !empty
        }
        .task(id: closingIntoSlot) {
            guard closingIntoSlot else { return }
            try? await Task.sleep(for: .seconds(Self.slotHandover))
            closingIntoSlot = false
        }
    }

    /// What floats over the pill, in the chip's place, one at a time.
    var hint: PillHint? {
        if showsRestTooltip { return .rest(hello: model.isHelloActive) }
        if showsKeyHint, let text = model.keyHint { return .key(text, symbol: model.keyHintSymbol) }
        // The tray's hint card (Paste now has none) and a hands-free button's tooltip come up over the same place: the
        // count of the selected words and the Switch model hint step aside for them.
        if let card = model.trayHint, card.owner == .bottom, card.toggle != .pasteNow { return nil }
        if model.controlTooltips.shown != nil { return nil }
        if showsSelectionChip, let chip = model.selectionChip { return .selection(chip) }
        if showsSwitchHint { return .switchModel }
        return nil
    }

    private var pillArea: some View {
        PillView(model: model, context: .panel(regions), covered: pillCovered)
            // The next dictation came down onto the bottom pill (the one there was canceled): the pill comes in under
            // its stacked pill sliding down, as if it had brought it.
            .keyframeAnimator(initialValue: PillArrival(), trigger: model.descentCount) { pill, arrival in
                pill.opacity(arrival.opacity).scaleEffect(arrival.scale, anchor: .bottom)
            } keyframes: { _ in
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(reduceMotion ? 1 : 0)
                    LinearKeyframe(reduceMotion ? 1 : 0, duration: 0.08)
                    CubicKeyframe(1, duration: 0.18)
                }
                KeyframeTrack(\.scale) {
                    MoveKeyframe(reduceMotion ? 1 : 0.9)
                    SpringKeyframe(1, duration: 0.32, spring: .init(duration: 0.32, bounce: 0.3))
                }
            }
            // Send, Polish and Instruct for the dictation on the pill, beside it while the pointer is on it.
            .overlay(alignment: .trailing) {
                // Kept while it folds away as the dictation leaves the pill (pasted, canceled).
                PillLingering(value: model.tray, fadeOut: .easeIn(duration: 0.2)) { tray, leaving in
                    PillTray(model: model, owner: .bottom, state: tray,
                             isOpen: !leaving && model.showsTray(.bottom), regions: regions)
                }
                .alignmentGuide(.trailing) { $0[.leading] - PillTrayMetrics.gap }
            }
            // Dashed (a click away holds its text), it dims with its tray, as a stacked pill does, until the pointer
            // comes onto it (`PillModel.dims`).
            .compositingGroup()
            .opacity(model.dims ? PillStackMetrics.compactOpacity : 1)
            .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: model.dims)
            .overlay(alignment: .top) {
                // Live while it fades (`PillLingering`): a hint going as the pill changes size (the Switch model hint
                // as fn Space widens the pill into hands-free) stays over the pill's middle, where the pill's corner
                // would otherwise have left it.
                PillLingering(value: hint, insertion: tooltipTransition, fadeOut: .easeOut(duration: 0.18),
                              fadeIn: .easeOut(duration: 0.18)) { hint, _ in
                    hintView(hint)
                        .allowsHitTesting(false)
                }
            }
            .padding(PillMetrics.hoverMargin)
            .contentShape(Rectangle())
            .onTapGesture {
                // Clicking the resting pill (or its hover margin) starts hands-free, like Wispr; clicking the dashed one
                // (a click away held its paste) takes that click back, while its text is still on the way.
                if model.isPresented, model.visiblePhase.isIdle || model.holdsPaste && model.phase == .processing {
                    model.onClick?()
                }
            }
            // Under a toast, the toast takes the clicks and the pointer.
            .allowsHitTesting(!pillCovered)
            .onCanvasFrame(regions) { rect in
                pillRect = rect
                regions?.setPill(pillCovered ? nil : rect)
            }
            .onChange(of: pillCovered) { _, covered in
                regions?.setPill(covered ? nil : pillRect)
            }
    }

    @ViewBuilder
    private func hintView(_ hint: PillHint) -> some View {
        switch hint {
        case .rest(let hello):
            Group {
                if hello {
                    PillHelloTooltip(model: model)
                } else {
                    PillRestTooltip(model: model)
                }
            }
                .fixedSize()
                .offset(y: -(PillMetrics.tooltipHeight + PillMetrics.controlTooltipGap))
        case .key(let text, let symbol):
            PillKeyHint(text: text, symbol: symbol)
                .offset(y: -PillMetrics.chipLift)
        case .switchModel:
            PillSwitchHint(model: model)
                .offset(y: -PillMetrics.chipLift)
        case .selection(let chip):
            PillSelectionChipView(chip: chip)
                .offset(y: -PillMetrics.chipLift)
        }
    }

    /// The player comes and goes as `ReaderPillGone` has it.
    private var readerTransition: AnyTransition {
        if reduceMotion { return .opacity.animation(.easeInOut(duration: 0.15)) }
        return .modifier(active: ReaderPillGone(model: model, isGone: true),
                         identity: ReaderPillGone(model: model, isGone: false))
            .animation(.spring(duration: 0.34, bounce: 0.2))
    }

    private var tooltipTransition: AnyTransition {
        if reduceMotion { return .opacity.animation(.easeInOut(duration: 0.15)) }
        return .opacity.combined(with: .offset(y: 4)).combined(with: .scale(scale: 0.96, anchor: .bottom))
            .animation(.easeOut(duration: 0.18))
    }
}

/// The player coming or going: it grows out of the pill's place as the pill steps aside, and shrinks back into it as it
/// stops. Still waiting for its voice, it was on the pill itself: it rises out of that as a dictation takes the pill, and
/// goes back down into it once the pill is free. Where the pill itself waited and the voice came, it's simply there: the
/// player does the growing (`ReaderPill.arrived`). Which one is read as it happens, from the model.
private struct ReaderPillGone: ViewModifier {
    let model: PillModel
    let isGone: Bool

    func body(content: Content) -> some View {
        let sinks = model.readerIsBehind || model.readerIsOnPill
        let isGone = isGone && !model.readerReplacesPill
        content
            .opacity(isGone ? 0 : 1)
            .scaleEffect(isGone && !sinks ? 0.6 : 1, anchor: .bottom)
            .offset(y: isGone && sinks ? PillStackMetrics.descent : 0)
    }
}

/// What floats over the pill in the chip's place (`PillCanvasView`), as it was when it went, so it leaves as it stood.
enum PillHint: Equatable {
    /// "Hold fn to dictate", or the one-time hello.
    case rest(hello: Bool)
    /// A key that did nothing (`PillModel.keyHint`).
    case key(String, symbol: String)
    case switchModel
    /// The selected text the dictation works on, counted (`PillModel.selectionChip`).
    case selection(PillSelectionChip)
}

/// The bottom pill coming in as a dictation comes down onto it (`PillModel.descentCount`).
private struct PillArrival {
    var opacity: Double = 1
    var scale: CGFloat = 1
}
