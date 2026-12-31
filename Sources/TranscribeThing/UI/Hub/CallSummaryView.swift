import SwiftUI

/// The call's summary on its page, over the transcript: what the call was about, the key points, what was decided, the
/// tasks (ticked off here, saved at once), and what's still open, each part only when it has something. It stays while a
/// new one is made, and when that fails. While a call without one is transcribed, it says the summary comes with the
/// transcript, then, for a long call, that it's being written, with the tokens so far (`CallProgress`); one transcribed before summaries, or whose summary failed, has Summarize. The call's speakers it mentions
/// wear their colors, renamed as in the transcript; a click on one renames them there and everywhere in the call.
/// Copy as Images puts it on the clipboard as pictures drawn the same way (`CallSummaryImages`), for a chat.
struct CallSummaryView: View {
    var call: CallRecord
    @Environment(HubContext.self) private var hub
    @Environment(CallStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    /// How many images Copy as Images just put on the clipboard: its button says so for a moment.
    @State private var copiedImages: Int?

    private var hasTranscript: Bool { call.transcript.map { !$0.segments.isEmpty } == true }
    private var isSummarizing: Bool { store.summarizing.contains(call.id) }
    private var isTranscribing: Bool { call.status == .transcribing }
    /// Summarize, or a long call's last step: its transcript is there.
    private var isWriting: Bool { isSummarizing || isTranscribing && store.progress[call.id]?.step == .summary }
    /// Counted here only for Summarize: while the call is transcribed, the line in its card counts.
    private var counted: CallProgress? { isSummarizing ? store.progress[call.id] : nil }

    var body: some View {
        if let summary = call.summary {
            let named = call.firstPhrases
            section {
                tools(summary, named)
            } content: {
                if call.summaryError != nil, !isSummarizing, !isTranscribing {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { failure }
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 4)
                }
                card(summary, named)
            }
        } else if isWriting {
            section {
                placeholder(HStack(spacing: 10) {
                    ShimmerBar(height: 3)
                        .frame(width: 40)
                    CallWorkingText(text: "Gemini is writing the summary", progress: counted, size: 13)
                })
            }
        } else if isTranscribing {
            section { placeholder(Text("Summary comes with the transcript.")) }
        } else if hasTranscript, call.status == .done {
            section { missing }
        }
    }

    private func section(@ViewBuilder content: () -> some View) -> some View {
        section(tools: { EmptyView() }, content: content)
    }

    private func section(@ViewBuilder tools: () -> some View, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("Summary")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                tools()
            }
            .padding(.horizontal, 4)
            content()
        }
    }

    /// Beside the title: that a new summary is on its way, or that a name can be clicked; then copying this one.
    @ViewBuilder private func tools(_ summary: CallSummary, _ named: CallRecord) -> some View {
        if isWriting {
            hint(HStack(spacing: 8) {
                ShimmerBar(height: 3)
                    .frame(width: 28)
                CallWorkingText(text: "Writing a new summary", progress: counted, size: 11)
            })
        } else if isTranscribing {
            hint(Text("A new one comes with the transcript."))
        } else if CallSummaryText.mentionsSpeakers(named, summary) {
            hint(Text("Click a name to rename them."))
        }
        if !summary.isEmpty {
            copyImagesButton
            CopyTextButton(help: "Copy Summary") { CallFormat.summaryText(call) }
        }
    }

    private func hint(_ line: some View) -> some View {
        line
            .font(.system(size: 11))
            .foregroundStyle(.inkTertiary)
            .lineLimit(1)
            .layoutPriority(-1)
    }

    /// Copy as Images: the summary as pictures, one ⌘V in a chat pastes them all. Done, it says how many for a moment,
    /// as a Copy button confirms with its checkmark.
    private var copyImagesButton: some View {
        Button {
            guard let count = hub.copySummaryImages(call, colorScheme: colorScheme) else { return }
            withAnimation(Theme.Motion.snappy) { copiedImages = count }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.6))
                withAnimation(Theme.Motion.fade) { copiedImages = nil }
            }
        } label: {
            CopyImagesLabel(copied: copiedImages)
        }
        .controlSize(.small)
        .help("Copy Summary as Images, to paste in a chat: one ⌘V pastes them all")
        .accessibilityLabel(copiedImages == nil ? "Copy Summary as Images" : "Copied")
    }

    private func placeholder(_ line: some View) -> some View {
        line
            .font(.system(size: 13))
            .foregroundStyle(.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 18)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Color.strokeStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }
    }

    /// No summary: why, and Summarize.
    private var missing: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if call.summaryError != nil {
                failure
            } else {
                Text("This call was transcribed before summaries. Summarize writes one from its transcript, without "
                     + "sending the audio again.")
                    .foregroundStyle(Color.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Summarize") { hub.summarizeCall(call) }
                .controlSize(.small)
                .fixedSize()
                .disabled(!hub.canSummarize(call))
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.sectionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    /// "Summary failed · why", a dot before it.
    @ViewBuilder private var failure: some View {
        Circle().fill(Color.danger).frame(width: 6, height: 6)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
        Text("\(Text("Summary failed").fontWeight(.medium).foregroundStyle(Color.ink)) · \(reason)")
            .foregroundStyle(Color.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var reason: String {
        let text = (call.summaryError ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "Something went wrong." }
        return text.hasSuffix(".") ? text : text + "."
    }

    /// The summary itself, its speakers looked up in `named` (`CallRecord.firstPhrases`).
    private func card(_ summary: CallSummary, _ named: CallRecord) -> some View {
        let slots = CallSpeakerPalette.slots(named.transcript)
        return CallSummaryParts.card {
            if summary.isEmpty {
                Text("Nothing to sum up in this call.")
                    .font(.system(size: 13))
                    .foregroundStyle(.inkTertiary)
            }
            if !summary.summary.isEmpty {
                CallSummaryParts.paragraph(named, summary.summary, slots: slots)
            }
            if !summary.keyPoints.isEmpty { list("Key points", summary.keyPoints, named, slots: slots) }
            if !summary.decided.isEmpty { list("Decided", summary.decided, named, slots: slots) }
            if !summary.tasks.isEmpty {
                CallSummaryParts.part("Tasks", spacing: CallSummaryParts.taskSpacing) {
                    ForEach(summary.tasks) { task in
                        CallTaskRow(call: named, task: task, slots: slots)
                    }
                }
            }
            if !summary.open.isEmpty { list("Open", summary.open, named, slots: slots) }
        }
        .speakerRenaming(in: call)
    }

    private func list(_ title: String, _ items: [String], _ named: CallRecord,
                      slots: [String: CallSpeakerSlot]) -> some View {
        CallSummaryParts.part(title, spacing: CallSummaryParts.listSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                CallSummaryParts.bullet(named, item, slots: slots)
            }
        }
    }
}

extension CallRecord {
    /// The call with only the first phrase of each speaker: who speaks, in the same order and colors. A summary looks its
    /// speakers up for every name in it, and each time through all the phrases adds up on a long call.
    var firstPhrases: CallRecord {
        guard let transcript else { return self }
        var seen: Set<String> = []
        var call = self
        call.transcript = CallTranscript(segments: transcript.segments.filter { seen.insert($0.speaker).inserted })
        return call
    }
}

/// Copy as Images' label, or how many it just copied. Room for the longer one is kept, so the button doesn't change
/// width.
struct CopyImagesLabel: View {
    var copied: Int?

    var body: some View {
        ZStack {
            CopyLabel(title: "Copied 2 Images")
                .hidden()
            CopyLabel(title: "Copy as Images", symbol: "photo.on.rectangle")
                .opacity(copied == nil ? 1 : 0)
            if let copied {
                CopyLabel(title: copied == 1 ? "Copied Image" : "Copied \(copied) Images", copied: true)
                    .foregroundStyle(Color.success)
            }
        }
        .monospacedDigit()
    }
}

/// The summary's pieces as its page draws them: its card, a part's title, the summary's text, a bullet, a task's line.
/// The page and the images Copy as Images makes (`CallSummaryImages`) are put together from these, so they look the
/// same.
enum CallSummaryParts {
    /// Between the card's parts.
    static let partSpacing: CGFloat = 18
    /// Between a part's title and its first line.
    static let headingSpacing: CGFloat = 7
    /// Between a list's bullets, and between tasks.
    static let listSpacing: CGFloat = 5
    static let taskSpacing: CGFloat = 7
    /// Around the card's parts.
    static let cardPadding = EdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)

    /// The card the parts are in, on the page's background.
    static func card(@ViewBuilder _ parts: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: partSpacing) { parts() }
            .padding(cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.sectionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    /// A part: its title over its lines, `spacing` apart.
    static func part(_ title: String, spacing: CGFloat, @ViewBuilder _ lines: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: headingSpacing) {
            heading(title)
            VStack(alignment: .leading, spacing: spacing) { lines() }
        }
    }

    static func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.inkSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// The summary's text: what the call was about.
    static func paragraph(_ call: CallRecord, _ text: String, slots: [String: CallSpeakerSlot]) -> some View {
        CallSummaryText.text(call, text, slots: slots)
            .font(.system(size: 13))
            .lineSpacing(3)
            .foregroundStyle(.ink)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    /// `marker`: false for the rest of a bullet too long for one image, under its first part (`CallSummaryImages`).
    static func bullet(_ call: CallRecord, _ item: String, slots: [String: CallSpeakerSlot],
                       marker: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
                .foregroundStyle(.inkTertiary)
                .opacity(marker ? 1 : 0)
            CallSummaryText.text(call, item, slots: slots)
                .foregroundStyle(.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(.system(size: 13))
    }

    /// A task's checkbox and line, ticked as `done` says; `toggle` saves a tick, nil for a box that only shows it.
    static func task(_ call: CallRecord, _ task: CallTask, slots: [String: CallSpeakerSlot],
                     toggle: ((Bool) -> Void)? = nil) -> some View {
        Toggle(isOn: Binding(get: { task.done }, set: { toggle?($0) })) {
            taskLabel(call, task, slots: slots)
                .font(.system(size: 13))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(task.done ? 0.5 : 1)
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(String(CallFormat.taskLine(call, task).dropFirst(4)))
    }

    /// Who does it in their speaker color, what, and when it's due; struck through once it's done.
    private static func taskLabel(_ call: CallRecord, _ task: CallTask, slots: [String: CallSpeakerSlot]) -> Text {
        let speaker = CallFormat.ownerSpeaker(call, task)
        let owner = CallFormat.ownerName(call, task).map { name in
            Text("\(CallSummaryText.name(name, of: speaker, slots: slots).fontWeight(.semibold))  ")
        } ?? Text(verbatim: "")
        let due = task.due.map { Text("  ·  \(CallFormat.plain(call, $0))").foregroundStyle(Color.inkSecondary) }
            ?? Text(verbatim: "")
        let text = CallSummaryText.text(call, task.text, slots: slots).foregroundStyle(Color.ink)
        return Text("\(owner)\(text)\(due)")
            .strikethrough(task.done, color: Color.inkSecondary)
    }
}

/// A task on the page: its checkbox (saved at once), who does it in their speaker color, what, and when it's due.
/// Done, it's struck through and dimmed.
private struct CallTaskRow: View {
    var call: CallRecord
    var task: CallTask
    var slots: [String: CallSpeakerSlot]
    @Environment(HubContext.self) private var hub

    var body: some View {
        CallSummaryParts.task(call, task, slots: slots) { hub.setTask(task, done: $0, in: call) }
    }
}

/// A summary's text with the call's speakers it mentions in their colors, renamed as in the transcript
/// (`CallFormat.shown`), each marked with who it is (`SpeakerMark`) for `speakerRenaming`.
enum CallSummaryText {
    static func text(_ call: CallRecord, _ text: String, slots: [String: CallSpeakerSlot]) -> Text {
        CallFormat.shown(call, text).reduce(Text(verbatim: "")) { result, piece in
            guard let speaker = piece.speaker else { return Text("\(result)\(Text(verbatim: piece.text))") }
            return Text("\(result)\(name(piece.text, of: speaker, slots: slots).fontWeight(.medium))")
        }
    }

    /// `words` naming `speaker` in their color; nil: a name that isn't one of the call's speakers, in ink.
    static func name(_ words: String, of speaker: String?, slots: [String: CallSpeakerSlot]) -> Text {
        let text = Text(verbatim: words)
        guard let speaker else { return text.foregroundStyle(CallSpeakerColors.color(nil)) }
        return text.foregroundStyle(CallSpeakerColors.color(slots[speaker])).customAttribute(SpeakerMark(speaker: speaker))
    }

    /// There's a name to click in it.
    static func mentionsSpeakers(_ call: CallRecord, _ summary: CallSummary) -> Bool {
        summary.tasks.contains { CallFormat.ownerSpeaker(call, $0) != nil }
            || ([summary.summary] + summary.keyPoints + summary.decided + summary.open + summary.tasks.map(\.text))
            .contains { CallFormat.shown(call, $0).contains { $0.speaker != nil } }
    }
}

/// Who a stretch of a summary's text names.
struct SpeakerMark: TextAttribute {
    var speaker: String
}

extension View {
    /// Each speaker's name in the texts here (`CallSummaryText`) can be clicked to rename them, the field at the name.
    /// The names get buttons over them, not links in the text: text that can be selected keeps a link's click to
    /// itself. The rest of the text still selects, and the rest of a task still ticks it off.
    func speakerRenaming(in call: CallRecord) -> some View {
        overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                ForEach(Array(SpeakerPlace.all(layouts, in: proxy).enumerated()), id: \.offset) { _, place in
                    SpeakerRenameButton(call: call, speaker: place.speaker, showsInPreview: false) {
                        Color.clear.contentShape(Rectangle())
                    }
                    .accessibilityLabel("Rename \(call.name(of: place.speaker))")
                    .frame(width: place.rect.width, height: place.rect.height)
                    .offset(x: place.rect.minX, y: place.rect.minY)
                }
            }
        }
    }
}

/// Where a line of text names a speaker: a name that wraps has a place on each line.
private struct SpeakerPlace {
    var speaker: String
    var rect: CGRect

    static func all(_ layouts: Text.LayoutKey.Value, in proxy: GeometryProxy) -> [SpeakerPlace] {
        layouts.flatMap { text in
            let origin = proxy[text.origin]
            return text.layout.flatMap { line in
                var places: [SpeakerPlace] = []
                // One name can be several runs (two scripts, a fallback font): next to each other, they're one place.
                var goesOn = false
                for run in line {
                    guard let speaker = run[SpeakerMark.self]?.speaker else {
                        goesOn = false
                        continue
                    }
                    let rect = run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                    if goesOn, let last = places.last, last.speaker == speaker {
                        places[places.count - 1].rect = last.rect.union(rect)
                    } else {
                        places.append(SpeakerPlace(speaker: speaker, rect: rect))
                    }
                    goesOn = true
                }
                return places
            }
        }
    }
}
