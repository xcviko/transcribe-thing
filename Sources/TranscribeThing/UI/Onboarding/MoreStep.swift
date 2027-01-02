import SwiftUI

/// What the app does past typing what you say, one row each on the step after the practice (`MoreStep`).
enum MoreFeature: Int, CaseIterable, Identifiable, Sendable {
    case polish, instruct, readAloud, dictionary

    var id: Int { rawValue }

    var action: ShortcutAction {
        switch self {
        case .polish: .polish
        case .instruct: .write
        case .readAloud: .readAloud
        case .dictionary: .addToDictionary
        }
    }

    var title: String {
        switch self {
        case .polish: "Polish"
        case .instruct: "Instruct"
        case .readAloud: "Read Aloud"
        case .dictionary: "Dictionary"
        }
    }

    var detail: String {
        switch self {
        case .polish: "Pastes the message you meant, not every word you said."
        case .instruct: "Select a text and say what to do with it: make it politer, put it in Spanish. Or say what to write."
        case .readAloud: "Select a text and hear it. Keep the key down to hear a summary instead."
        case .dictionary: "Select a name so Gemini spells it your way. The app also suggests the ones it got wrong."
        }
    }

    var symbol: String { self == .dictionary ? "character.book.closed.fill" : action.symbolName }

    /// How long its scene on the stage runs before it starts over, or the next one comes.
    var period: Double {
        switch self {
        case .polish: MoreCompose.period
        case .instruct: MoreCompose.cardPeriod
        case .readAloud: MoreReading.period
        case .dictionary: MoreDictionary.period
        }
    }

    var next: MoreFeature { MoreFeature(rawValue: rawValue + 1) ?? .polish }
}

/// The keys past push to talk: what each does with what you say or select, its scene on the stage. The scenes go by one
/// after another until a row is clicked, which then stays.
struct MoreStep: View {
    let model: OnboardingModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onboardingStillTime) private var stillTime

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            StepHeader(title: "More than typing",
                       subtitle: "A few keys do more with what you say, or with text you select. Click one to see it.")
                .padding(.bottom, 14)

            VStack(spacing: 2) {
                ForEach(MoreFeature.allCases) { feature in
                    MoreRow(feature: feature, shortcut: model.ctx.settings.shortcuts[feature.action],
                            isSelected: model.moreFeature == feature) { model.pickMore(feature) }
                }
            }
            .animation(Theme.Motion.expand, value: model.moreFeature)

            StepNote(symbol: "key.fill", tint: .accent,
                     text: Text("Gemini does these, with your own key. The voice that reads is Fish Audio’s, with its own. Add both in API Keys."))
                .padding(.top, 12)
        }
        .task(id: model.moreFeature) {
            guard !model.morePicked, !reduceMotion, stillTime == nil else { return }
            try? await Task.sleep(for: .seconds(model.moreFeature.period))
            guard !Task.isCancelled else { return }
            model.showNextMore()
        }
    }
}

private struct MoreRow: View {
    var feature: MoreFeature
    var shortcut: Shortcut?
    var isSelected: Bool
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: feature.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accent : Color.inkSecondary)
                    .frame(width: 24, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(feature.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? Color.ink : Color.inkSecondary)
                        Spacer(minLength: 4)
                        ShortcutChips(shortcut: shortcut)
                            .opacity(isSelected ? 1 : 0.8)
                    }
                    .frame(minHeight: 30)
                    if isSelected {
                        Text(feature.detail)
                            .font(.system(size: 12))
                            .lineSpacing(1.5)
                            // Two lines whatever it says, so what's below stays put as the scenes go by.
                            .lineLimit(2, reservesSpace: true)
                            .foregroundStyle(.inkSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 2)
                            .transition(.opacity)
                    }
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .padding(.vertical, isSelected ? 7 : 2)
            .background {
                if isSelected {
                    shape.fill(Color.bgSurface)
                        .overlay { shape.strokeBorder(Color.accentRing, lineWidth: 1) }
                        .cardShadow()
                        .transition(.opacity)
                } else if hovering {
                    shape.fill(Color.hover)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(feature.title). \(feature.detail)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Stage

/// The scene of the row picked: a dictation Gemini rewrites, a text read aloud, a name that goes in the dictionary.
struct MoreStage: View {
    let model: OnboardingModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let feature = model.moreFeature
        let shortcut = model.ctx.settings.shortcuts[feature.action]
        StageClock(fixedTime: reduceMotion ? restingTime(feature) : nil) { t in
            let time = t.truncatingRemainder(dividingBy: feature.period)
            Group {
                switch feature {
                case .polish, .instruct:
                    MoreCompose(feature: feature, keycaps: (shortcut ?? .fn).keycaps, time: time, clock: t)
                case .readAloud:
                    MoreReading(keycaps: (shortcut ?? .fn).keycaps, time: time)
                case .dictionary:
                    MoreDictionary(keycaps: (shortcut ?? .fn).keycaps, time: time)
                }
            }
        }
        // Each scene has its own clock, from its start.
        .id(feature)
        .transition(.opacity.animation(.easeInOut(duration: 0.2)))
        .animation(.easeInOut(duration: 0.2), value: feature)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Animation: \(feature.title). \(feature.detail)")
    }

    /// Reduce Motion shows each scene once it has played out.
    private func restingTime(_ feature: MoreFeature) -> Double {
        switch feature {
        case .polish: 5.4
        case .instruct: 6.6
        case .readAloud: 4.6
        case .dictionary: 4.4
        }
    }
}

/// The keys of a scene under it, pressed as they are, and what they're doing.
private struct StageKeys: View {
    var keycaps: [Keycap]
    var isPressed: Bool
    var caption: String

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Array(keycaps.enumerated()), id: \.offset) { _, cap in
                    KeyChip(cap, size: .large, isPressed: isPressed)
                }
            }
            Text(caption)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.inkTertiary)
                .contentTransition(.opacity)
        }
    }
}

/// A white card on the stage, as Welcome's message.
private struct StageCard<Content: View>: View {
    var symbol: String
    var label: String
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.accent)
                    .frame(width: 22, height: 22)
                    .background(Color.accentSoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text(label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.ink)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            Rectangle().fill(Color.stroke).frame(height: 1)
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.bgSurface, in: shape)
        .overlay { shape.strokeBorder(Color.stroke, lineWidth: 1) }
        .cardShadow(elevated: true)
    }
}

// MARK: Polish, Instruct

/// What's said goes by over the pill, its button lit on the tray, and what's pasted types itself into the message.
/// Instruct's text comes up on a card first, as it does in the app, and goes in with Paste Here.
private struct MoreCompose: View {
    static let period = 6.6
    /// Instruct's: the card stays to be read before its click.
    static let cardPeriod = 8.4
    private static let pasteAt = 5.7

    struct Script {
        var symbol: String
        var label: String
        /// Text there already, selected, that what's said is about.
        var selected: String?
        var said: String
        var pasted: String
        var toggle: PillToggle
    }

    static func script(_ feature: MoreFeature) -> Script {
        switch feature {
        case .instruct:
            Script(symbol: "envelope.fill", label: "Re: Launch plan",
                   selected: "The review is late again and nobody told us why.",
                   said: "Make it polite, and ask for a new date.",
                   pasted: "Could you share what’s holding up the review, and when we can expect it?", toggle: .write)
        default:
            Script(symbol: "bubble.left.fill", label: "Maya",
                   said: "So, um, tell her I’m ten minutes late, no wait, fifteen, and to save me a seat",
                   pasted: "I’ll be fifteen minutes late. Save me a seat?", toggle: .polish)
        }
    }

    let feature: MoreFeature
    let keycaps: [Keycap]
    /// Into the scene, and since it first came up (the bars never jump as it starts over).
    let time: Double
    let clock: Double

    var body: some View {
        let script = Self.script(feature)
        let listens = time >= 0.4 && time < 2.9
        let bloom = Ease.outBack(Ease.progress(time, 0.4, 0.72), overshoot: 1.2)
        let gone = Ease.smooth(Ease.progress(time, 3.75, 4))
        let hasCard = feature == .instruct
        // Pasted from the card, the text is there at once; otherwise it types itself in.
        let typed = hasCard ? (time >= Self.pasteAt ? 1 : 0) : Ease.progress(time, 4, 5.1)
        let fade = 1 - Ease.smooth(Ease.progress(time, feature.period - 0.4, feature.period - 0.05))
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            StageCard(symbol: script.symbol, label: script.label) {
                message(script, typed: typed)
                    .font(.system(size: 14.5))
                    .lineSpacing(4)
                    .opacity(fade)
                    .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
            }
            .padding(.horizontal, 36)
            Spacer(minLength: 0)
                .frame(maxHeight: 30)
            ZStack(alignment: .bottom) {
                VStack(spacing: 12) {
                    // What's said, as it's said: the pill never shows it, so it stands apart, in quotes.
                    Text(verbatim: "“" + String(script.said.prefix(Int(Double(script.said.count) * Ease.progress(time, 0.75, 2.75)))) + "”")
                        .font(.system(size: 13, design: .serif).italic())
                        .foregroundStyle(.inkSecondary)
                        .multilineTextAlignment(.center)
                        .frame(width: 270, height: 40, alignment: .bottom)
                        .opacity(Ease.progress(time, 0.7, 0.9) * (1 - gone))
                    HStack(spacing: 8) {
                        StagePill(phase: listens ? .listening : .processing,
                                  level: listens ? HeroTimeline.voice(time) * Ease.progress(time, 0.5, 0.8) : 0, time: clock)
                        StageTray(on: time >= 1.2 ? script.toggle : nil)
                            .opacity(Ease.progress(time, 0.95, 1.15))
                            .offset(x: Ease.lerp(-8, 0, Ease.outCubic(Ease.progress(time, 0.95, 1.2))))
                    }
                    .scaleEffect(Ease.lerp(0.55, 1, bloom) * Ease.lerp(1, 0.85, gone), anchor: .bottom)
                    .opacity(min(Ease.progress(time, 0.4, 0.54), 1 - gone))
                    .frame(height: 44)
                }
                if hasCard {
                    let shown = Ease.progress(time, 3.85, 4.2)
                    let closed = Ease.smooth(Ease.progress(time, Self.pasteAt + 0.15, Self.pasteAt + 0.4))
                    StageWrittenCard(text: script.pasted,
                                     isPressed: time >= Self.pasteAt - 0.15 && time < Self.pasteAt + 0.1)
                        .scaleEffect(Ease.lerp(0.9, 1, Ease.outBack(shown, overshoot: 1)) * Ease.lerp(1, 0.94, closed),
                                     anchor: .bottom)
                        .opacity(min(Ease.progress(time, 3.85, 4), 1 - closed))
                }
            }
            StageKeys(keycaps: keycaps, isPressed: time >= 1.1 && time < 1.5,
                      caption: listens ? "while you talk" : time < 0.4 ? " " : time < 4 ? "Gemini writes it"
                          : hasCard && time < Self.pasteAt ? "read it, then paste it" : "pasted")
                .padding(.top, 20)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func message(_ script: Script, typed: Double) -> some View {
        let shown = String(script.pasted.prefix(Int((Double(script.pasted.count) * typed).rounded())))
        if let selected = script.selected, typed <= 0 {
            Text(verbatim: selected)
                .foregroundStyle(.ink)
                .background(Color.accentSoft)
        } else {
            Text("\(Text(verbatim: shown).foregroundColor(.ink))\(Text(verbatim: "|").foregroundColor(.accent).fontWeight(.light))")
        }
    }
}

/// Instruct's card (`DictationController.writtenCard`) at the stage's size: the text, Paste Here and Copy.
private struct StageWrittenCard: View {
    var text: String
    var isPressed: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            Text(text)
                .font(.system(size: 12.5))
                .lineSpacing(2)
                .foregroundStyle(ToastPalette.title)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(ToastPalette.transcriptFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            HStack(spacing: 6) {
                button("Paste Here", isFilled: true)
                    .scaleEffect(isPressed ? 0.94 : 1)
                button("Copy", isFilled: false)
            }
        }
        .padding(11)
        .frame(width: 292)
        .background(ToastPalette.fill, in: shape)
        .overlay { shape.strokeBorder(ToastPalette.stroke, lineWidth: 1) }
        .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
    }

    private func button(_ title: String, isFilled: Bool) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(isFilled ? .black : .white.opacity(0.92))
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(isFilled ? .white : .white.opacity(0.14), in: Capsule(style: .continuous))
    }
}

/// The tray beside the pill, in the stage pill's size: Send, Polish, Instruct, the one on in white.
private struct StageTray: View {
    var on: PillToggle?

    var body: some View {
        HStack(spacing: 2) {
            ForEach([PillToggle.send, .polish, .write], id: \.self) { toggle in
                Image(systemName: toggle.symbolName)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(on == toggle ? .black : .white.opacity(0.85))
                    .frame(width: 25, height: 25)
                    .background(on == toggle ? PillPalette.finish : .clear, in: Circle())
            }
        }
        .padding(3.5)
        .background { PillSurface() }
        .animation(.easeOut(duration: 0.15), value: on)
    }
}

// MARK: Read Aloud

/// The selected text read word by word, its pill growing into the player; then the key held, and a summary instead.
private struct MoreReading: View {
    static let period = 13.2
    /// The second half: the key held.
    private static let half = 6.4

    private static let sentences = ["The review moved to Thursday.", "Anya has the new numbers, and the release waits for them.",
                                    "If they hold, we ship on Monday."]
    private static let summary = "Release on Monday if Anya’s numbers hold."

    let keycaps: [Keycap]
    let time: Double

    var body: some View {
        let summarizes = time >= Self.half
        let t = summarizes ? time - Self.half : time
        let holds = summarizes ? 0.55 : 0.12
        let press = 0.7
        let voice = press + holds + 1.75
        let reads = Ease.progress(t, voice + 0.3, voice + 3.1)
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            StageCard(symbol: "doc.text.fill", label: "Notes") {
                text(read: summarizes ? 0 : reads)
                    .font(.system(size: 14.5))
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 36)
            // The summary is only heard: in quotes, as what's said elsewhere on the stage.
            Text(verbatim: "“" + words(Self.summary, reads) + "”")
                .font(.system(size: 13, design: .serif).italic())
                .foregroundStyle(.inkSecondary)
                .frame(width: 290, height: 40, alignment: .bottom)
                .opacity(summarizes ? Ease.progress(t, voice + 0.3, voice + 0.5) : 0)
                .padding(.top, 14)
            StageReader(time: t - press, holds: holds, voice: voice - press, isSummary: summarizes, progress: reads)
                .opacity(Ease.progress(t, press - 0.02, press + 0.1) * (1 - Ease.progress(t, voice + 3.3, voice + 3.55)))
                .frame(height: 74, alignment: .bottom)
            StageKeys(keycaps: keycaps, isPressed: t >= press && t < press + holds,
                      caption: summarizes ? "held: a summary" : "pressed: the whole text")
                .padding(.top, 20)
            Spacer(minLength: 0)
        }
    }

    private func words(_ text: String, _ share: Double) -> String {
        let words = text.split(separator: " ")
        return words.prefix(Int((Double(words.count) * share).rounded(.up))).joined(separator: " ")
    }

    /// The text, selected; what's been read in ink, the rest waiting.
    private func text(read: Double) -> Text {
        let words = Self.sentences.joined(separator: " ").split(separator: " ")
        let done = Int((Double(words.count) * read).rounded(.up))
        var whole = AttributedString()
        for (index, word) in words.enumerated() {
            var piece = AttributedString(String(word) + (index == words.count - 1 ? "" : " "))
            piece.backgroundColor = .accentSoft
            piece.foregroundColor = read > 0 && index >= done ? Color.inkTertiary : Color.ink
            whole += piece
        }
        return Text(whole)
    }
}

/// Read Aloud's pill, `time` seconds into the press: the line round it while the key is held, the lines of text while the
/// voice is on its way (`ReaderLines`), and the player it grows into, at the stage pill's size.
private struct StageReader: View {
    var time: Double
    var holds: Double
    var voice: Double
    var isSummary: Bool
    var progress: Double

    private static let zoom: CGFloat = 1.24

    var body: some View {
        let grown = CGFloat(Ease.outBack(Ease.progress(time, voice, voice + 0.4), overshoot: 0.5))
        let waited = max(0, time - holds)
        let small = ReaderPillMetrics.compactSize, large = ReaderPillMetrics.size
        let width = small.width + (large.width - small.width) * grown
        let height = small.height + (large.height - small.height) * grown
        let strokes = ReaderLines.strokes(time < holds ? .held : isSummary ? .summary : .text, at: min(waited, voice - holds))
        let edge = !isSummary ? 0 : time < holds ? Ease.progress(time, 0.2, holds) : 1
        ZStack {
            PillSurface()
            ReaderHandover(strokes: strokes, progress: Ease.progress(time, voice, voice + 0.4))
                .frame(width: large.width, height: large.height)
            player.opacity(Ease.progress(time, voice + 0.12, voice + 0.3))
        }
        .frame(width: width, height: height)
        .clipShape(Capsule(style: .continuous))
        .overlay {
            ReaderHoldEdge().trim(from: 0, to: edge)
                .stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .padding(0.75)
                .opacity(1 - Ease.progress(time, voice, voice + 0.2))
        }
        .background { PillSurface() }
        .overlay(alignment: .top) {
            if isSummary {
                PillChipCapsule { Text(ReaderPillMetrics.summaryTitle).foregroundStyle(.white.opacity(0.92)) }
                    .fixedSize()
                    .offset(y: -PillMetrics.chipLift)
                    .opacity(Ease.progress(time, voice + 0.1, voice + 0.3))
            }
        }
        .scaleEffect(Self.zoom, anchor: .bottom)
    }

    private var player: some View {
        HStack(spacing: ReaderPillMetrics.gap) {
            Image(systemName: "xmark")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: PillMetrics.buttonSize, height: PillMetrics.buttonSize)
                .background(.white.opacity(0.24), in: Circle())
            HStack(spacing: ReaderPillMetrics.barGap) {
                ForEach(0..<ReaderPillState.barCount, id: \.self) { index in
                    let rise = Ease.outBack(Ease.progress(time, voice + 0.16 + Double(index) * 0.022,
                                                          voice + 0.42 + Double(index) * 0.022), overshoot: 0.8)
                    let tall = 0.22 + 0.78 * HeroTimeline.voice(Double(index) * 0.17 + 0.4)
                    Capsule(style: .continuous)
                        .fill(.white.opacity((Double(index) + 0.5) / Double(ReaderPillState.barCount) <= progress ? 0.96 : 0.34))
                        .frame(width: ReaderPillMetrics.barWidth,
                               height: max(ReaderPillMetrics.barMinHeight, ReaderPillMetrics.barMaxHeight * CGFloat(tall * rise)))
                }
            }
            .frame(width: ReaderPillMetrics.barsWidth, height: ReaderPillMetrics.barMaxHeight)
            Image(systemName: "pause.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: PillMetrics.buttonSize, height: PillMetrics.buttonSize)
                .background(.white.opacity(0.24), in: Circle())
        }
        .frame(width: ReaderPillMetrics.width, height: ReaderPillMetrics.height)
    }
}

// MARK: Dictionary

/// A name Gemini got wrong comes up as a suggestion, goes in the dictionary, and the next dictation has it right.
private struct MoreDictionary: View {
    static let period = 7.2
    private static let addAt = 1.9

    let keycaps: [Keycap]
    let time: Double

    var body: some View {
        let added = Ease.smooth(Ease.progress(time, Self.addAt, Self.addAt + 0.35))
        let fade = 1 - Ease.smooth(Ease.progress(time, Self.period - 0.4, Self.period - 0.05))
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            StageCard(symbol: "sparkles", label: "Suggested") {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        chip("Wispr Flow", tint: .ink)
                        Text("Gemini wrote «виспер флоу» twice.")
                            .font(.system(size: 12))
                            .foregroundStyle(.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    ZStack {
                        Text("Add")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.ink)
                            .padding(.horizontal, 12)
                            .frame(height: 26)
                            .background(Color.hover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.stroke, lineWidth: 1)
                            }
                            .scaleEffect(time > Self.addAt - 0.12 && time < Self.addAt + 0.05 ? 0.94 : 1)
                            .opacity(1 - added)
                        DrawOnCheck(size: 22, animated: false)
                            .scaleEffect(Ease.lerp(0.4, 1, Ease.outBack(added)))
                            .opacity(added)
                    }
                    .overlay(alignment: .bottomTrailing) { pointer }
                }
            }
            .padding(.horizontal, 36)

            StageCard(symbol: "character.book.closed.fill", label: "Dictionary") {
                HStack(spacing: 6) {
                    chip("Figma", tint: .inkSecondary)
                    chip("Anya", tint: .inkSecondary)
                    chip("Wispr Flow", tint: .accent)
                        .scaleEffect(Ease.lerp(0.6, 1, Ease.outBack(Ease.progress(time, Self.addAt + 0.25, Self.addAt + 0.6))))
                        .opacity(Ease.progress(time, Self.addAt + 0.25, Self.addAt + 0.4))
                }
                .frame(height: 26)
            }
            .padding(.horizontal, 36)

            StageCard(symbol: "bubble.left.fill", label: "Next time you say it") {
                let line = "Try Wispr Flow and tell me what you think."
                Text(verbatim: String(line.prefix(Int(Double(line.count) * Ease.progress(time, 3, 4.1)))) + (time > 2.8 ? "" : " "))
                    .font(.system(size: 14.5))
                    .foregroundStyle(.ink)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            }
            .padding(.horizontal, 36)

            StageKeys(keycaps: keycaps, isPressed: false, caption: "or select a name and press it yourself")
                .padding(.top, 6)
            Spacer(minLength: 0)
        }
        .opacity(min(Ease.progress(time, 0, 0.25), fade))
    }

    private func chip(_ word: String, tint: Color) -> some View {
        Text(word)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(tint == .accent ? Color.accentSoft : Color.hover, in: Capsule(style: .continuous))
    }

    /// The pointer coming to Add, clicking it, and going.
    private var pointer: some View {
        let near = Ease.smooth(Ease.progress(time, 0.7, 1.6))
        return Image(systemName: "cursorarrow")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.black)
            // A white edge, like the system's pointer: it shows on a dark card too.
            .shadow(color: .white, radius: 0.6)
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            .offset(x: Ease.lerp(60, 8, near), y: Ease.lerp(70, 14, near))
            .opacity(Ease.progress(time, 0.6, 0.8) * (1 - Ease.progress(time, Self.addAt + 0.4, Self.addAt + 0.7)))
    }
}
