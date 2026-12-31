import SwiftUI

/// What Read Aloud waits for while its voice hasn't come (`ReaderLines`).
enum ReaderWait: Equatable, Sendable {
    /// fn S is down and nothing is asked yet: the lines stand still.
    case held
    /// The text's first sound: the lines are read through.
    case text
    /// Gemini's summary, then its first sound: the lines fold into one.
    case summary

    init(_ state: ReaderPillState) {
        self = state.isSummary ? .summary : state.holdStartedAt != nil ? .held : .text
    }
}

extension EnvironmentValues {
    /// The processing pill waits for Read Aloud, not for a dictation's text: lines in place of its wave.
    @Entry var readerWait: ReaderWait?
    /// Since when (`PillModel.readerWaitSince`).
    @Entry var readerWaitSince = Date.distantPast
}

/// Three lines of text while Read Aloud waits for its voice, in place of a dictation's wave of dots, so the two waits
/// never look alike: a text is read through line by line, over and over; a summary's lines fold into one.
struct ReaderLines: View {
    let wait: ReaderWait
    /// Held, then read or summarized: each starts from the lines as they stood.
    let since: Date

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pillStaticRendering) private var isStatic

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: isStatic || wait == .held && !reduceMotion)) { timeline in
            let time = isStatic ? Self.staticTime : max(0, timeline.date.timeIntervalSince(since))
            Canvas(rendersAsynchronously: false) { context, size in
                Self.draw(Self.strokes(wait, at: time, reduceMotion: reduceMotion), in: &context, size: size)
            }
        }
        .accessibilityHidden(true)
    }

    fileprivate static func draw(_ strokes: [Stroke], in context: inout GraphicsContext, size: CGSize) {
        for stroke in strokes where stroke.opacity > 0.004 {
            let rect = CGRect(x: size.width / 2 + stroke.x, y: size.height / 2 + stroke.y - stroke.height / 2,
                              width: max(stroke.width, stroke.height), height: stroke.height)
            context.fill(Path(roundedRect: rect, cornerRadius: stroke.height / 2),
                         with: .color(.white.opacity(stroke.opacity)))
        }
    }

    /// One line, or the part of it read so far, from the capsule's center.
    struct Stroke: Equatable {
        var x: CGFloat
        var y: CGFloat
        var width: CGFloat
        var height: CGFloat = thickness
        var opacity: Double
        /// The middle line: what a summary folds into, and what becomes the player's bars.
        var isMain = false
    }

    static let widths: [CGFloat] = [28, 20, 25]
    static let pitch: CGFloat = 5
    static let thickness: CGFloat = 2
    private static let left: CGFloat = -14
    /// A line not read yet, and one that is.
    static let dim = 0.28
    static let lit = 0.95
    /// The text is read through, then goes dim again.
    static let readingPeriod: TimeInterval = 2.1
    /// The lines fold into one, which holds, then they open back up.
    static let foldingPeriod: TimeInterval = 2.2
    private static let staticTime: TimeInterval = 1.15

    static func strokes(_ wait: ReaderWait, at time: TimeInterval, reduceMotion: Bool = false) -> [Stroke] {
        func line(_ index: Int) -> CGFloat { CGFloat(index - 1) * pitch }
        if reduceMotion {
            let pulse = 0.45 + 0.4 * (0.5 + 0.5 * sin(2 * .pi * time))
            return widths.indices.map { Stroke(x: left, y: line($0), width: widths[$0], opacity: pulse, isMain: $0 == 1) }
        }
        switch wait {
        case .held:
            return widths.indices.map { Stroke(x: left, y: line($0), width: widths[$0], opacity: dim, isMain: $0 == 1) }
        case .text:
            let u = time.truncatingRemainder(dividingBy: readingPeriod) / readingPeriod
            // A little slower to set off and to land than in between, as eyes are.
            let pace = 0.85 * min(1, u / 0.8) + 0.15 * smooth(u / 0.8)
            var read = CGFloat(pace) * widths.reduce(0, +)
            let fade = 1 - smooth((u - 0.86) / 0.14)
            return widths.indices.flatMap { index -> [Stroke] in
                let done = min(widths[index], max(0, read))
                read -= widths[index]
                let whole = Stroke(x: left, y: line(index), width: widths[index], opacity: dim, isMain: index == 1)
                return done > 0 ? [whole, Stroke(x: left, y: line(index), width: done, opacity: lit * fade)] : [whole]
            }
        case .summary:
            let u = time.truncatingRemainder(dividingBy: foldingPeriod) / foldingPeriod
            let fold = smooth((u - 0.28) / 0.3) * (1 - smooth((u - 0.86) / 0.14))
            // From the held lines' dimness up to its own.
            let rest = dim + (0.45 - dim) * smooth(time / 0.25)
            let f = CGFloat(fold)
            return widths.indices.map { index in
                let isMiddle = index == 1
                return Stroke(x: left + f * (isMiddle ? 1 : (widths[0] - widths[index]) / 2), y: line(index) * (1 - f),
                              width: widths[index] + (isMiddle ? (folded - widths[index]) * f : 0),
                              height: thickness + (isMiddle ? 0.6 * f : 0),
                              opacity: rest + ((isMiddle ? lit : 0) - rest) * fold, isMain: isMiddle)
            }
        }
    }

    /// The voice has come: the lines as they stood fold into the middle one, which stretches along the player's bars and
    /// breaks up into them. `progress` runs with the capsule as it widens.
    static func handover(_ strokes: [Stroke], progress: Double) -> [Stroke] {
        let fold = smooth(progress / 0.5), spread = smooth((progress - 0.2) / 0.6)
        let f = CGFloat(fold)
        let width = folded + (ReaderPillMetrics.barsWidth - folded) * CGFloat(spread)
        return strokes.map { stroke in
            var stroke = stroke
            stroke.y *= 1 - f
            if stroke.isMain {
                stroke.x += (-width / 2 - stroke.x) * f
                stroke.width += (width - stroke.width) * f
                stroke.height += (thickness - stroke.height) * CGFloat(spread)
                stroke.opacity = (stroke.opacity + (lit - stroke.opacity) * fold) * (1 - smooth((progress - 0.6) / 0.35))
            } else {
                stroke.x += (-folded / 2 - stroke.x) * f
                stroke.opacity *= 1 - fold
            }
            return stroke
        }
    }

    /// The line the three fold into.
    private static let folded: CGFloat = 26

    private static func smooth(_ value: Double) -> Double {
        let u = min(1, max(0, value))
        return u * u * (3 - 2 * u)
    }
}

/// The lines on their way into the player's bars (`ReaderLines.handover`).
struct ReaderHandover: View, Animatable {
    let strokes: [ReaderLines.Stroke]
    var progress: Double

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        Canvas(rendersAsynchronously: false) { context, size in
            ReaderLines.draw(ReaderLines.handover(strokes, progress: progress), in: &context, size: size)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
