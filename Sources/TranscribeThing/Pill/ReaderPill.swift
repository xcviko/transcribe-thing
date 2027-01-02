import SwiftUI

/// Hands-free's capsule, with the bars of what has come where its bars and timer are: as tall, its X and Pause as
/// Stop and Pause, the same insets and gaps; a little wider, for the bars.
enum ReaderPillMetrics {
    static let height: CGFloat = PillMetrics.maxHeight
    static let barWidth: CGFloat = 2
    static let barGap: CGFloat = 2
    static let barMaxHeight: CGFloat = 14
    static let barMinHeight: CGFloat = 2
    static let barsWidth = CGFloat(ReaderPillState.barCount) * barWidth + CGFloat(ReaderPillState.barCount - 1) * barGap
    /// Between Stop, the bars and Pause: about hands-free's (`PillMetrics.lockedGap`).
    static let gap: CGFloat = 10
    static let summaryTitle = "Summary"
    /// From the capsule's end to the middle of Stop, and of Pause.
    static let buttonCenter = PillMetrics.buttonInset + PillMetrics.buttonSize / 2
    static let speedFontSize: CGFloat = 10
    /// The speed button's label is this wide whatever it says (its digits are all one width), so a click on it never
    /// moves Summary under the pointer.
    static let speedWidth = PillMetrics.textWidth("1.25×", size: speedFontSize, weight: .semibold, rounded: true,
                                                  monospacedDigits: true)

    /// One width whatever it reads: "Summary" floats above it, as a dictation's model chip does, so the buttons beside
    /// it always fit the panel.
    static let width = 2 * (PillMetrics.buttonInset + PillMetrics.buttonSize) + 2 * gap + barsWidth

    static var size: CGSize { CGSize(width: width, height: height) }

    /// Behind a dictation, and as it grows out of the pill that waited for its voice: the push-to-talk pill's size. Behind,
    /// with as many bars, and no buttons.
    static let compactSize = PillMetrics.listeningSize
}

/// Read Aloud's player in the pill's place: Stop, the bars of what has come so far (the whole width, white as far as
/// it's read), and Pause, as hands-free's X, bars and Pause. "Summary" floats above it for a moment as it
/// starts reading a summary. A press on the bars moves the reading there, and a drag along them moves it along, holding still until
/// it's let go (`PillController`). The rest of its buttons come out beside it while the pointer is on it (back 10 s,
/// speed, summary), as a dictation's tray does. Behind a dictation it's small, only its bars (or the wait), until the
/// pointer comes onto it.
struct ReaderPill: View {
    let model: PillModel
    let state: ReaderPillState
    /// A dictation is on the pill under it.
    var isBehind = false
    /// And the pointer isn't on it: no buttons, the push-to-talk pill's size.
    var isCompact = false
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillStaticRendering) private var staticRendering
    /// Each bar has grown out of the pill it came from: one after another as the player comes out with the first
    /// sound; low until then.
    @State private var grown = Array(repeating: false, count: ReaderPillState.barCount)
    /// It's its own size. Out of the pill that waited for the voice (`fromPill`), it starts as that pill and grows.
    @State private var arrived: Bool
    /// The lines as they stood when the voice came, and whether they've become the bars (`ReaderHandover`).
    @State private var lines: [ReaderLines.Stroke]
    @State private var linesAreBars: Bool

    init(model: PillModel, state: ReaderPillState, fromPill: Bool = false, isBehind: Bool = false,
         isCompact: Bool = false, regions: PillHitRegions? = nil) {
        self.model = model
        self.state = state
        self.isBehind = isBehind
        self.isCompact = isCompact
        self.regions = regions
        _arrived = State(initialValue: !fromPill)
        _lines = State(initialValue: fromPill ? Self.linesNow(model, state) : [])
        _linesAreBars = State(initialValue: !fromPill)
    }

    private static func linesNow(_ model: PillModel, _ state: ReaderPillState) -> [ReaderLines.Stroke] {
        ReaderLines.strokes(ReaderWait(state), at: max(0, Date().timeIntervalSince(model.readerWaitSince)))
    }

    private var trayOpen: Bool { model.isPointerOverReader && !isCompact }

    /// "Summary" is up, but steps aside for a button's tooltip, which comes up over the same place.
    private var titleIsUp: Bool { state.isSummary && state.titleIsUp && model.readerTooltips.shown == nil }

    private var size: CGSize {
        isCompact || !arrived ? ReaderPillMetrics.compactSize : ReaderPillMetrics.size
    }

    /// White all round while a summary is on its way, as on the pill that waited for it; it fades as the voice comes.
    private var hasWhiteEdge: Bool { state.isSummary && (state.isLoading || !arrived) && state.holdStartedAt == nil }

    /// One capsule all along: it widens as its lines fold, stretch and break up into its bars.
    private static let growth = Animation.spring(duration: 0.42, bounce: 0.12)

    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    var body: some View {
        capsule
            // Stop's and Pause's tooltips, out here: the capsule clips what's on it.
            .overlay(alignment: .topLeading) {
                tooltip(.stop)
                    .alignmentGuide(.leading) { $0[HorizontalAlignment.center] - ReaderPillMetrics.buttonCenter }
            }
            .overlay(alignment: .topTrailing) {
                tooltip(.playPause)
                    .alignmentGuide(.trailing) { $0[HorizontalAlignment.center] + ReaderPillMetrics.buttonCenter }
            }
            .overlay(alignment: .trailing) {
                ReaderTray(model: model, state: state, isOpen: trayOpen, regions: regions)
                    .alignmentGuide(.trailing) { $0[.leading] - PillTrayMetrics.gap }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
                // Behind a dictation, half the gap below: the pill under it keeps its own margin.
                regions?.setReader(rect.insetBy(dx: -PillMetrics.hoverMargin,
                                                dy: isBehind ? -PillStackMetrics.gap / 2 : -PillMetrics.hoverMargin),
                                   by: holder)
            }
            .onDisappear {
                regions?.setReader(nil, by: holder)
            }
            .onAppear {
                guard !arrived else { return }
                withAnimation(Self.growth) {
                    arrived = true
                    linesAreBars = true
                }
            }
            .onChange(of: state.isLoading) { _, loading in
                // Waiting again in the player's own place (switched to a summary): the same turn, at its full size.
                guard !loading, !isCompact, !reduceMotion else { return }
                lines = Self.linesNow(model, state)
                linesAreBars = false
                Task { @MainActor in withAnimation(Self.growth) { linesAreBars = true } }
            }
    }

    private func tooltip(_ command: ReaderCommand) -> some View {
        ReaderTooltip(model: model, command: command, state: state, isLive: !isCompact)
            .offset(y: -(PillMetrics.tooltipHeight + PillMetrics.controlTooltipGap))
    }

    private var capsule: some View {
        ZStack {
            // Laid out at its full size whatever the capsule's, which closes over it.
            HStack(spacing: ReaderPillMetrics.gap) {
                ReaderControlButton(model: model, command: .stop, state: state, regions: regions)
                wave
                ReaderControlButton(model: model, command: .playPause, state: state, regions: regions)
            }
            .padding(.horizontal, PillMetrics.buttonInset)
            .frame(width: ReaderPillMetrics.width, height: ReaderPillMetrics.height)
            .opacity(isCompact ? 0 : 1)
            // Growing out of the pill, its dots come as the line they were is stretched over them.
            .animation(.easeOut(duration: 0.18).delay(0.12)) { $0.opacity(arrived ? 1 : 0) }
            .allowsHitTesting(!isCompact)
            .accessibilityHidden(isCompact)
            compactWave.opacity(isCompact && !state.isLoading ? 1 : 0)
            if !lines.isEmpty {
                ReaderHandover(strokes: lines, progress: linesAreBars ? 1 : 0)
                    .frame(width: ReaderPillMetrics.width, height: ReaderPillMetrics.height)
                    .opacity(isCompact ? 0 : 1)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottom) {
            // Read to the end: how long it stays, as on a notice.
            if let ended = state.ended, !isCompact {
                ReaderEndedBar(countdown: ended)
                    .transition(.opacity.animation(.easeOut(duration: 0.2)))
            }
        }
        .clipShape(Capsule(style: .continuous))
        .background {
            ZStack {
                // No ring: the player keeps the plain pill's edge whether it plays or not.
                PillCapsule(accent: nil)
                // Waiting for the voice (or for Gemini's summary): the lines the pill showed before a dictation took it.
                if state.isLoading {
                    ReaderLines(wait: ReaderWait(state), since: model.readerWaitSince)
                        // Whole, they turn into the bars as the voice comes (`ReaderHandover`); small, they fade.
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.16)),
                                                removal: isCompact || reduceMotion
                                                    ? .opacity.animation(.easeOut(duration: 0.16)) : .identity))
                }
            }
        }
        .overlay {
            // fn S held: a white line runs round the edge for `ReadAloud.summaryHold`; round, it's a summary.
            if let start = state.holdStartedAt { ReaderEdgeLine(edge: .filling(since: start)) }
        }
        .overlay {
            // Always there, so it follows the capsule while it fades.
            ReaderHoldEdge().stroke(.white, lineWidth: 1.5)
                .padding(0.75)
                .animation(.easeOut(duration: 0.2)) { $0.opacity(hasWhiteEdge ? 1 : 0) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .top) {
            if titleIsUp, !isCompact, arrived {
                PillChipCapsule { Text(ReaderPillMetrics.summaryTitle).foregroundStyle(.white.opacity(0.92)) }
                    .fixedSize()
                    .offset(y: -PillMetrics.chipLift)
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: titleIsUp)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.isSummary ? "Reading a summary aloud" : "Reading aloud")
    }

    /// The bars of what has come, the whole width. While it waits they're down and hidden, the capsule showing the
    /// processing pill's dots instead (`ProcessingWaveView`); the first sound grows them out one after another.
    private var wave: some View {
        HStack(spacing: ReaderPillMetrics.barGap) {
            ForEach(0..<ReaderPillState.barCount, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barColor(index))
                    .frame(width: ReaderPillMetrics.barWidth, height: barHeight(index))
            }
        }
        .frame(width: ReaderPillMetrics.barsWidth, height: ReaderPillMetrics.barMaxHeight)
        .opacity(state.isLoading ? 0 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16).delay(state.isLoading ? 0 : 0.12), value: state.isLoading)
        // As more comes, the bars ease into their new heights.
        .transaction(value: state.bars) { $0.animation = $0.animation ?? (reduceMotion ? nil : .easeOut(duration: 0.25)) }
        .frame(height: PillMetrics.buttonSize)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            regions?.setReaderWave(rect, by: holder)
        }
        .onDisappear { regions?.setReaderWave(nil, by: holder) }
        .onAppear { if !state.isLoading { grow() } }
        .onChange(of: state.isLoading) { _, loading in
            if loading { grown = grown.map { _ in false } } else { grow() }
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(state.isLoading ? "Loading" : "\(Int((state.progress * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .decrement: model.pressReader(.back, byController: false)
            case .increment:
                model.onReaderScrub?(.begin(min(1, state.progress + 0.1)))
                model.onReaderScrub?(.end)
            @unknown default: break
            }
        }
    }

    /// The small player's bars: the same reading over the push-to-talk pill's eleven.
    private var compactWave: some View {
        let count = PillMetrics.barCount
        let bars = ReadAloud.bars(levels: state.bars, count: count)
        return HStack(spacing: PillMetrics.barGap) {
            ForEach(0..<count, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(Double(index) + 0.5 <= state.progress * Double(count) ? PillPalette.bar : .white.opacity(0.34))
                    .frame(width: PillMetrics.barWidth,
                           height: max(PillMetrics.barMinHeight, CGFloat(bars[index]) * PillMetrics.barMaxHeight))
            }
        }
        .accessibilityHidden(true)
    }

    /// The bars grow out one after another, from the left, once the line under them has been stretched.
    private func grow() {
        for index in grown.indices {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.25).delay(0.16 + Double(index) * 0.022)) {
                grown[index] = true
            }
        }
    }

    private func barHeight(_ index: Int) -> CGFloat {
        guard !state.isLoading, grown[index] || staticRendering else { return ReaderPillMetrics.barMinHeight }
        return max(ReaderPillMetrics.barMinHeight, CGFloat(state.bars[index]) * ReaderPillMetrics.barMaxHeight)
    }

    /// White as hands-free's bars: as far as it's read in full, the rest dim. The same while dragged: dimmer, they looked
    /// as if they waited for more to come.
    private func barColor(_ index: Int) -> Color {
        let played = Double(index) + 0.5 <= state.progress * Double(ReaderPillState.barCount)
        return played ? PillPalette.bar : .white.opacity(0.34)
    }

}

/// What Read Aloud does to a capsule's edge.
enum ReaderEdge: Equatable, Sendable {
    /// fn S is held, since then: the line is on its way round.
    case filling(since: Date)
    /// It went round: a summary is being written or voiced.
    case full
}

/// fn S held: a white line running round a capsule's edge from the top middle, clockwise, once it's past a click
/// (`ReadAloud.clickLimit`) and round at `ReadAloud.summaryHold`; once round, it stays. Only the line, with no fainter
/// ring under it: that came up whole in one frame, and a hold let go early flashed it like a summary's edge. On the dictation pill
/// while the player waits for it, on the player while it reads.
struct ReaderEdgeLine: View {
    let edge: ReaderEdge

    private static let style = StrokeStyle(lineWidth: 1.5, lineCap: .round)

    var body: some View {
        Group {
            switch edge {
            case .filling(let start):
                TimelineView(.animation) { context in
                    if let progress = ReadAloud.holdProgress(context.date.timeIntervalSince(start)) {
                        ReaderHoldEdge().trim(from: 0, to: progress).stroke(.white, style: Self.style)
                    }
                }
            case .full:
                // No fade: it's the line just gone round.
                ReaderHoldEdge().stroke(.white, style: Self.style).transition(.identity)
            }
        }
        .padding(0.75)
        .allowsHitTesting(false)
        .transition(.opacity.animation(.easeOut(duration: 0.15)))
        .accessibilityHidden(true)
    }
}

/// The player's edge as one line from the top middle, clockwise: what the hold's white line runs along.
struct ReaderHoldEdge: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = rect.height / 2
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - radius, y: rect.midY), radius: radius,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + radius, y: rect.midY), radius: radius,
                    startAngle: .degrees(90), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

extension ReaderCommand {
    /// What its button does right now: the tooltip over it, and VoiceOver's label.
    func label(for state: ReaderPillState) -> String {
        switch self {
        case .stop: state.ended != nil ? "Close" : "Stop"
        case .playPause: state.ended != nil ? "Play Again" : state.isPlaying ? "Pause" : "Play"
        case .back: "Back 10 Seconds"
        case .speed: "Speed: \(ReadAloudSpeed.label(state.speed))"
        case .summary: state.isSummary ? "Read the Whole Text" : "Read a Summary"
        }
    }
}

/// What one of the player's buttons does, over it once the pointer has been on it a moment, as over hands-free's: a
/// system tooltip never shows here, since another app is in front while it reads.
private struct ReaderTooltip: View {
    let model: PillModel
    let command: ReaderCommand
    let state: ReaderPillState
    /// False while its button is out of sight.
    var isLive = true

    var body: some View {
        PillButtonTooltip(tooltips: model.readerTooltips, target: command, isLive: isLive) {
            PillTooltipBubble {
                Text(command.label(for: state))
                if command == .stop { PillShortcutChips(shortcut: .escape, fallback: "esc") }
            }
        }
    }
}

/// Stop and Pause on the player: gray discs both, as hands-free's X and Pause. White is the check's, which sends.
private struct ReaderControlButton: View {
    let model: PillModel
    let command: ReaderCommand
    let state: ReaderPillState
    var regions: PillHitRegions?

    private var hovered: Bool { model.hoveredReaderButton == command }

    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    var body: some View {
        Button {
            model.pressReader(command, byController: false)
        } label: {
            ZStack {
                Circle().fill(.white.opacity(hovered ? 0.34 : 0.24))
                if command == .stop {
                    Image(systemName: "xmark")
                        .font(.system(size: 7.5, weight: .bold))
                } else {
                    Image(systemName: state.ended != nil ? "arrow.counterclockwise"
                          : state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: state.ended != nil ? 8.5 : 8, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                        .animation(.easeOut(duration: 0.15), value: state.ended != nil)
                }
            }
            .foregroundStyle(.white)
            .frame(width: PillMetrics.buttonSize, height: PillMetrics.buttonSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityLabel(command.label(for: state))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            regions?.setReaderButton(command, rect: rect, by: holder)
        }
        .onDisappear { regions?.setReaderButton(command, rect: nil, by: holder) }
    }
}

/// The time a player read to the end still stays, along its bottom edge; the capsule's curve clips its ends.
private struct ReaderEndedBar: View {
    let countdown: ToastCountdown

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !countdown.isRunning)) { context in
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(ToastPalette.countdownTrack)
                    Rectangle().fill(ToastPalette.countdown)
                        .frame(width: geometry.size.width * countdown.fraction(at: context.date))
                }
            }
        }
        .frame(height: ToastMetrics.countdownHeight)
        .padding(.bottom, 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The player's buttons, beside it in a capsule of the pill's black, as a dictation's tray.
private struct ReaderTray: View {
    /// The tray's area for hover: its own, reaching back over the gap to the player and a margin around.
    static func hoverRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX - PillTrayMetrics.gap - PillMetrics.hoverMargin, y: rect.minY - PillMetrics.hoverMargin,
               width: rect.width + PillTrayMetrics.gap + 2 * PillMetrics.hoverMargin,
               height: rect.height + 2 * PillMetrics.hoverMargin)
    }

    let model: PillModel
    let state: ReaderPillState
    let isOpen: Bool
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGRect?

    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    var body: some View {
        let shown = isOpen || reduceMotion
        HStack(spacing: PillTrayMetrics.spacing) {
            ForEach(ReaderCommand.tray, id: \.self) { command in
                ReaderTrayButton(model: model, command: command, state: state, isLive: isOpen, regions: regions)
            }
        }
        .padding(PillTrayMetrics.inset)
        .background { PillCapsule(drawsEdge: false) }
        .fixedSize()
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.22, bounce: 0.38)) {
            $0.scaleEffect(shown ? 1 : PillTrayMetrics.startScale, anchor: .leading)
                .offset(x: shown ? 0 : -PillTrayMetrics.slide)
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: 0.14)) {
            $0.opacity(isOpen ? 1 : 0)
        }
        .allowsHitTesting(isOpen)
        .environment(\.colorScheme, .dark)
        // The whole tray, with a margin, and the gap back to the player: crossing it never closes the tray.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setReaderTray(isOpen ? Self.hoverRect(rect) : nil, by: holder)
        }
        .onChange(of: isOpen) { _, open in regions?.setReaderTray(open ? frame.map(Self.hoverRect) : nil, by: holder) }
        .onDisappear { regions?.setReaderTray(nil, by: holder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Read Aloud controls")
    }
}

private struct ReaderTrayButton: View {
    let model: PillModel
    let command: ReaderCommand
    let state: ReaderPillState
    var isLive: Bool
    var regions: PillHitRegions?

    @State private var frame: CGRect?

    private var isOn: Bool { command == .summary && state.isSummary }
    private var hovered: Bool { isLive && model.hoveredReaderButton == command }

    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    var body: some View {
        Button {
            model.pressReader(command, byController: false)
        } label: {
            label
                .foregroundStyle(isOn ? Color.black : Color.white.opacity(hovered ? 1 : 0.9))
                .frame(minWidth: PillTrayMetrics.buttonSize, minHeight: PillTrayMetrics.buttonSize)
                .padding(.horizontal, command == .speed ? 3 : 0)
                .background {
                    Capsule(style: .continuous)
                        .fill(isOn ? PillPalette.finish : Color.white.opacity(hovered ? 0.16 : 0))
                }
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command.label(for: state))
        .overlay(alignment: .top) {
            ReaderTooltip(model: model, command: command, state: state, isLive: isLive)
                .offset(y: -(PillMetrics.tooltipHeight + PillTrayMetrics.inset + PillMetrics.controlTooltipGap))
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            frame = rect
            regions?.setReaderButton(command, rect: isLive ? rect : nil, by: holder)
        }
        .onChange(of: isLive) { _, live in regions?.setReaderButton(command, rect: live ? frame : nil, by: holder) }
        .onDisappear { regions?.setReaderButton(command, rect: nil, by: holder) }
    }

    @ViewBuilder private var label: some View {
        switch command {
        case .speed:
            Text(ReadAloudSpeed.label(state.speed))
                .font(.system(size: ReaderPillMetrics.speedFontSize, weight: .semibold, design: .rounded)
                    .monospacedDigit())
                .fixedSize()
                .frame(width: ReaderPillMetrics.speedWidth)
        default:
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
        }
    }

    private var symbol: String {
        switch command {
        case .playPause: state.isPlaying ? "pause.fill" : "play.fill"
        case .back: "gobackward.10"
        case .summary: "text.alignleft"
        case .stop: "xmark"
        case .speed: ""
        }
    }
}
