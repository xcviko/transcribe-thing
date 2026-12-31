import SwiftUI

/// History grouped by relative day, with sticky day headers, search and empty states.
///
/// Every row is an item of the lazy stack, so scrolling builds only the rows coming into view. A day's card is
/// drawn by its rows (`cardSegment`), each painting its own band of it, rather than wrapping the day in a `Card`:
/// that made a day one item, built (and redrawn) whole, however many dictations it held.
struct HistorySection: View {
    /// There is no history at all (not just nothing matching the search).
    var isEmpty: Bool
    /// The entries matching `query`, by day (`HistoryStore.days(matching:now:)`).
    var days: [HistoryDay]
    var query: String
    var onDelete: (TranscriptEntry) -> Void
    var onClearSearch: () -> Void

    var body: some View {
        if isEmpty {
            HistoryEmptyState()
        } else if days.isEmpty {
            NoMatches(query: query, onClear: onClearSearch)
        } else {
            // Day headers scroll with their days, as a form's section headers do: pinned, they needed a band of
            // background of their own, which showed as a square strip across the page.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(days) { day in
                    Section {
                        ForEach(day.entries) { entry in
                            let isFirst = entry.id == day.entries.first?.id
                            let isLast = entry.id == day.entries.last?.id
                            VStack(spacing: 0) {
                                if !isFirst {
                                    RowDivider(inset: 92)
                                }
                                HistoryRow(entry: entry, isFirst: isFirst, isLast: isLast, onDelete: onDelete)
                                    .equatable()
                            }
                            .cardSegment(isFirst: isFirst, isLast: isLast)
                            // The gaps a stack's spacing would leave around the card: under the header, before the next day.
                            .padding(.top, isFirst ? Theme.Spacing.md : 0)
                            .padding(.bottom, isLast && day.id != days.last?.id ? Theme.Spacing.md : 0)
                            .transition(.opacity)
                        }
                    } header: {
                        // Set like the settings pages' section headers: "Today", bold, over its card.
                        HStack(alignment: .firstTextBaseline) {
                            Text(day.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.ink)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 8)
                            if day.words > 0 {
                                Text(Fmt.words(day.words))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.inkTertiary)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

// MARK: - Row

struct HistoryRow: View, Equatable {
    var entry: TranscriptEntry
    /// The row's hover fill rounds the card's top corners (first) or bottom corners (last).
    var isFirst = false
    var isLast = false
    var onDelete: (TranscriptEntry) -> Void
    @Environment(HubContext.self) private var hub
    @State private var hovering = false
    /// The row has shown its actions once (`trailing`).
    @State private var actionsBuilt = false
    @State private var expanded = false

    /// The recording is kept, and Home hasn't found it unreadable.
    private var hasAudio: Bool { entry.audioFileName != nil && failure?.isRecordingGone != true }
    private var isEmptySuccess: Bool { entry.status == .success && entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// What is being made for the recording right now: a transcription (Retry, Transcribe With) or a polish.
    private var running: TranscriptVersionKind? { hub.runningVersion(for: entry.id) }
    /// Why the last version asked for here didn't come.
    private var failure: HomeFailure? { hub.homeFailure(for: entry.id) }
    private var showsActions: Bool { hovering || hub.previewHoveredEntry == entry.id }

    var body: some View {
        #if DEBUG
        let _ = HistoryRenderCounts.rows += 1
        #endif
        HStack(alignment: .top, spacing: 12) {
            Text(Fmt.time(entry.createdAt))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.inkSecondary)
                .lineLimit(1)
                .frame(width: 64, alignment: .leading)
                .padding(.top, 1)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 11)
        .frame(minHeight: 44)
        .background {
            let radius = Theme.Radius.card
            UnevenRoundedRectangle(topLeadingRadius: isFirst ? radius : 0, bottomLeadingRadius: isLast ? radius : 0,
                                   bottomTrailingRadius: isLast ? radius : 0, topTrailingRadius: isFirst ? radius : 0,
                                   style: .continuous)
                .fill(showsActions ? Color.hover.opacity(0.7) : .clear)
        }
        .contentShape(Rectangle())
        .onSettledHover { inside in
            hovering = inside
            if inside { actionsBuilt = true }
        }
        .onTapGesture {
            guard entry.status == .success, !isEmptySuccess else { return }
            withAnimation(.easeInOut(duration: 0.25)) { expanded.toggle() }
        }
        .contextMenu { rowMenu }
        .animation(Theme.Motion.hover, value: hovering)
        .animation(Theme.Motion.expand, value: running)
        .animation(Theme.Motion.expand, value: failure)
        .accessibilityElement(children: .contain)
    }

    /// `onDelete` always deletes through the same store, so a new closure alone doesn't redraw the row.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry && lhs.isFirst == rhs.isFirst && lhs.isLast == rhs.isLast
    }

    // MARK: Content

    /// A row made from a file names it over its transcript (or its failure), so it never passes for a dictation.
    @ViewBuilder private var content: some View {
        if let file = entry.importedFrom, entry.status != .cancelled {
            VStack(alignment: .leading, spacing: 5) {
                ImportedFileLabel(fileName: file)
                statusContent
            }
        } else {
            statusContent
        }
    }

    @ViewBuilder private var statusContent: some View {
        switch entry.status {
        case .success where isEmptySuccess:
            VStack(alignment: .leading, spacing: 7) {
                Text("No speech detected (\(Fmt.duration(entry.audioDuration)))")
                    .font(.system(size: 13))
                    .foregroundStyle(.inkTertiary)
                workLine
            }
        case .success:
            VStack(alignment: .leading, spacing: 7) {
                Text(entry.text)
                    .font(.system(size: 13))
                    .lineSpacing(2.5)
                    .foregroundStyle(.ink)
                    .lineLimit(expanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                workLine
            }
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    // Centered on the cap height of the 13 pt label (≈4.5 pt above its baseline), not sitting on it.
                    // Amber for a dictation the app quit during: nothing failed, it's waiting to be finished.
                    Circle().fill(entry.interruption == nil ? Color.danger : Color.warning)
                        .frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
                    Text("\(Text(failureTitle).fontWeight(.medium).foregroundStyle(Color.ink)) · \(failureReason)")
                        .foregroundStyle(Color.inkSecondary)
                        .font(.system(size: 13))
                        .fixedSize(horizontal: false, vertical: true)
                        .help(HistoryRowText.modelAnswerTooltip(entry.modelAnswer) ?? "")
                }
                if let interruption = entry.interruption {
                    inlineContinue(interruption)
                } else {
                    inlineRetry(title: "Retry", symbol: "arrow.clockwise")
                }
            }
        case .cancelled:
            VStack(alignment: .leading, spacing: 6) {
                if let file = entry.importedFrom {
                    // A file not transcribed yet: its first transcription is running, or was canceled.
                    ImportedFileLabel(fileName: file, duration: entry.audioDuration)
                } else {
                    Text("Canceled recording (\(Fmt.duration(entry.audioDuration)))")
                        .font(.system(size: 13))
                        .italic()
                        .foregroundStyle(.inkSecondary)
                }
                inlineRetry(title: "Transcribe", symbol: "waveform")
            }
        }
    }

    private var failureTitle: String {
        entry.interruption == nil ? "Couldn’t transcribe" : "Interrupted"
    }

    private var failureReason: String {
        if let message = entry.errorMessage, !message.isEmpty {
            return message.hasSuffix(".") ? message : message + "."
        }
        return "\(entry.engine.shortName) ran into a problem."
    }

    /// What is being made for a transcript, or why the last version asked for didn't come.
    @ViewBuilder private var workLine: some View {
        if let running {
            runningLine(running)
                .transition(.opacity)
        } else if let failure {
            failureLine(failure)
                .transition(.opacity)
        }
    }

    /// A failed or canceled row's Retry, or what runs for it. A retry that fails becomes the row's own failure, and
    /// one whose recording couldn't be read leaves the row saying it's no longer kept.
    @ViewBuilder private func inlineRetry(title: String, symbol: String) -> some View {
        if let running {
            runningLine(running)
                .frame(minHeight: Theme.Metrics.smallButtonHeight)
        } else if hasAudio {
            retryMenu(title: title, symbol: symbol)
        } else {
            Text("Recording no longer kept")
                .font(.system(size: 11.5))
                .foregroundStyle(.inkTertiary)
        }
    }

    /// "Retry" or "Transcribe": the row's Retry With menu, every model to transcribe its recording with.
    private func retryMenu(title: String, symbol: String) -> some View {
        Menu {
            VersionsMenuItems(entry: entry)
        } label: {
            Label(title, systemImage: symbol)
        }
        .menuStyle(.button)
        // It opens a menu: Retry in Calls looks the same and acts at once.
        .menuIndicator(.visible)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    /// A dictation the app quit during: Continue, and for one cut off while it was recorded Transcribe beside it
    /// (`DictationController.continueDictation`). Cut off, Continue records on, then transcribes all of it and pastes
    /// it; quit while it was transcribed, Continue transcribes it into the row, as Retry would. Continue uses the row's
    /// model; Transcribe, the hover button and the row's menu offer the others. While it's recorded on or transcribed,
    /// the row says so instead. A transcription of it that didn't come is said above the buttons, which try again.
    @ViewBuilder private func inlineContinue(_ interruption: TranscriptEntry.Interruption) -> some View {
        if hub.isRecordingOn(entry.id) {
            RecordingOnLine()
                .frame(minHeight: Theme.Metrics.smallButtonHeight)
        } else if let running {
            runningLine(running)
                .frame(minHeight: Theme.Metrics.smallButtonHeight)
        } else if hasAudio {
            let entry = entry
            let recordsOn = interruption == .whileRecording
            let blocker = hub.continueBlocker(for: entry)
            if let failure {
                // Why its last transcription didn't come. Continue or Transcribe below tries again: no Retry of its own.
                FailureLine(failure: failure, retry: nil, onRetry: {},
                            onDismiss: { hub.dictation.dismissHomeFailure(for: entry.id) })
                    .transition(.opacity)
            }
            HStack(spacing: 6) {
                Button {
                    hub.dictation.continueDictation(entry)
                } label: {
                    Label("Continue", systemImage: recordsOn ? "mic" : "waveform")
                }
                .buttonStyle(SecondaryButtonStyle(size: .small))
                .disabled(blocker != nil)
                .help(blocker ?? (recordsOn ? "Record more, then transcribe all of it and paste it"
                                            : "Transcribe the recording with \(entry.engine.shortName)"))
                if recordsOn {
                    // What was recorded, without recording more, with any model: as a canceled row's Transcribe.
                    retryMenu(title: "Transcribe", symbol: "waveform")
                        .help("Transcribe what was recorded, without recording more")
                }
            }
            .fixedSize()
        } else {
            Text("Recording no longer kept")
                .font(.system(size: 11.5))
                .foregroundStyle(.inkTertiary)
        }
    }

    /// Home's own work can be canceled right here; a dictation's is Esc's.
    private func runningLine(_ kind: TranscriptVersionKind) -> some View {
        let id = entry.id
        let cancel: (() -> Void)? = hub.runsHomeWork(for: id) ? { hub.dictation.cancelHomeWork(for: id) } : nil
        return RunningLine(kind: kind, onCancel: cancel)
    }

    /// Its Retry makes the same version again, as the Versions menu's item would (disabled for the same reason);
    /// there is none when the recording couldn't be read.
    private func failureLine(_ failure: HomeFailure) -> some View {
        let entry = entry
        let retry = failure.isRecordingGone
            ? nil : hub.versionsMenu(for: entry).actions.first { $0.kind == failure.kind }
        return FailureLine(failure: failure, retry: retry,
                           onRetry: { hub.dictation.makeVersion(failure.kind, of: entry) },
                           onDismiss: { hub.dictation.dismissHomeFailure(for: entry.id) })
    }

    // MARK: Trailing

    /// The actions are built the first time the row shows them and then kept (hidden, as before): a row's buttons
    /// were most of what building it cost, and most rows scroll by without ever being hovered. Hidden, they were
    /// never in the accessibility tree either (opacity 0); the context menu has the same commands. The frame holds
    /// the room they take (26 pt buttons raised 4 pt), so nothing moves when they come.
    private var trailing: some View {
        ZStack(alignment: .topTrailing) {
            meta
                .padding(.top, 0.5)
                .opacity(showsActions ? 0 : 1)
            if actionsBuilt || showsActions {
                actions
                    .padding(.top, -4)
                    .opacity(showsActions ? 1 : 0)
                    .allowsHitTesting(showsActions)
            }
        }
        .frame(minWidth: 88, minHeight: 26 - 4, alignment: .topTrailing)
    }

    /// Gemini is pinned to one provider, so only the retired cloud Parakeet's old rows say who answered.
    private var servedBy: String? {
        guard entry.engine == .parakeetCloud, let provider = entry.provider, !provider.isEmpty else { return nil }
        return provider
    }

    private var meta: some View {
        HStack(spacing: 7) {
            if let cost = entry.costUSD, cost > 0 {
                Text(Fmt.usd(cost))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.inkTertiary)
            }
            if let servedBy {
                Text("via \(servedBy)")
                    .font(.system(size: 11))
                    .foregroundStyle(.inkTertiary)
                    .lineLimit(1)
            }
            if entry.versions.count > 1 {
                VersionCount(count: entry.versions.count)
            }
            // Observed: a color picked in Models redraws the row, `equatable()` or not.
            if let kind = entry.currentKind, let model = kind.selectionModel {
                // No recording: the wand (or Translate's glyph) in its model's color, and no duration.
                SelectionGlyph(model: model, translated: !(kind == .selection(model)),
                               details: entry.currentVersion.map(VersionDetails.tooltip),
                               colors: hub.settings.modelColors)
            } else {
                EngineGlyph(engine: entry.engine, provider: entry.provider, cleanupModel: entry.currentKind?.cleanupModel,
                            details: entry.currentVersion.map(VersionDetails.tooltip), colors: hub.settings.modelColors)
                Text(Fmt.duration(entry.audioDuration))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.inkTertiary)
                    // A file's "45:10" never gives way to the transcript beside it.
                    .fixedSize()
                    .frame(minWidth: 28, alignment: .trailing)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if entry.status == .success && !isEmptySuccess {
                CopyButton(text: entry.text) { hub.copy($0) }
            }
            if entry.status != .success && hasAudio && running == nil && !hub.isRecordingOn(entry.id) {
                Menu {
                    VersionsMenuItems(entry: entry)
                } label: {
                    RowMenuIcon(symbol: "arrow.clockwise")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .help("Retry with…")
            }
            Menu {
                rowMenu
            } label: {
                RowMenuIcon(symbol: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help("More")
            .accessibilityLabel("More actions")
            Button {
                onDelete(entry)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(IconButtonStyle(size: 26))
            .help("Delete")
            .accessibilityLabel("Delete transcript")
        }
    }

    /// The right-click menu and the hover "…" menu. Only the submenu's title is worked out here, for every row;
    /// its items (`VersionsMenuItems`) when it opens.
    @ViewBuilder private var rowMenu: some View {
        if entry.status == .success && !isEmptySuccess {
            Button("Copy") { hub.copy(entry.text) }
        }
        if !entry.isSelection || entry.versions.count > 1 {
            Menu(VersionsMenu.title(for: entry)) {
                VersionsMenuItems(entry: entry)
            }
        }
        if hasAudio && !hub.isRecordingOn(entry.id) {
            Button("Save Recording…") { hub.saveRecording(entry) }
        }
        Divider()
        Button("Delete", role: .destructive) { onDelete(entry) }
    }
}

/// The icon of a row's hover menu (Retry with…, More), as Copy and Delete beside it look (`IconButtonStyle`): a menu
/// shown as a button takes neither that style's look nor its size, so the label has both.
private struct RowMenuIcon: View {
    var symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(Color.secondary)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
    }
}

/// "Transcribing with Gemini Flash…" or "Polishing with Gemini Flash…" under a row whose recording is being worked
/// on, with a × to cancel it when Home started it.
private struct RunningLine: View {
    var kind: TranscriptVersionKind
    var onCancel: (() -> Void)?

    var body: some View {
        // In a narrow window the title wraps rather than lose the model's name, the × staying on its first line.
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ShimmerBar(height: 3)
                    .frame(width: 40)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Text(kind.progressTitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let onCancel {
                LineCloseButton(label: "Cancel", action: onCancel)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .padding(.leading, -4)
            }
        }
    }
}

/// "Recording…" under an interrupted row being recorded on (its Continue): stopped or canceled from the pill, as any
/// dictation is.
private struct RecordingOnLine: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ShimmerBar(height: 3)
                .frame(width: 40)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            Text("Recording…")
                .font(.system(size: 11.5))
                .foregroundStyle(.inkSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Couldn't transcribe with Gemini Flash · It took too long." under a row whose last version asked for from Home
/// didn't come, with Retry (the same version again) and a × to dismiss it.
private struct FailureLine: View {
    var failure: HomeFailure
    /// The Versions menu's item for the same version; nil when there is nothing to retry.
    var retry: VersionsMenu.Action?
    var onRetry: () -> Void
    var onDismiss: () -> Void

    private var reason: String {
        failure.reason.hasSuffix(".") ? failure.reason : failure.reason + "."
    }

    var body: some View {
        // Retry and × stay on the first line when the reason wraps.
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                // Centered on the cap height of the 11.5 pt label, as on a failed row.
                Circle().fill(Color.danger).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                Text("\(Text(failure.kind.failureTitle).fontWeight(.medium).foregroundStyle(Color.ink)) · \(reason)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let retry {
                Button("Retry", action: onRetry)
                    .buttonStyle(SecondaryButtonStyle(size: .small))
                    .disabled(!retry.isEnabled)
                    .help(retry.blocker?.label ?? "")
            }
            LineCloseButton(label: "Dismiss", action: onDismiss)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                .padding(.leading, retry == nil ? 0 : -6)
        }
    }
}

/// The × ending a running or failure line (Cancel, Dismiss). It takes no more height than the line's text, so the
/// line sits as close under its transcript as the text alone would; its hit area stays whole.
private struct LineCloseButton: View {
    var label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
        }
        .buttonStyle(IconButtonStyle(size: 22, tint: .inkTertiary))
        .help(label)
        .accessibilityLabel(label)
        .padding(.vertical, -4)
    }
}

/// "2" on a stack beside the engine badge: the recording has that many versions to switch between (… › Versions).
private struct VersionCount: View {
    var count: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 9, weight: .semibold))
            Text("\(count)")
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.inkTertiary)
        .help("\(count) versions. Switch between them in the … menu.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) versions")
    }
}

/// The file a row was made from ("interview.mp3"), with the glyph that says it was imported rather than dictated. With
/// `duration`, the row's main line (a file not transcribed yet); without, a caption over its transcript.
struct ImportedFileLabel: View {
    var fileName: String
    var duration: TimeInterval?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: duration == nil ? 10.5 : 12, weight: .medium))
            Text(fileName)
                .lineLimit(1)
                .truncationMode(.middle)
            if let duration {
                Text("(\(Fmt.duration(duration)))")
                    .monospacedDigit()
                    .layoutPriority(1)
            }
        }
        .font(.system(size: duration == nil ? 11.5 : 13, weight: duration == nil ? .medium : .regular))
        .foregroundStyle(duration == nil ? Color.inkTertiary : Color.inkSecondary)
        .help("Imported from \(fileName)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Imported from \(fileName)")
    }
}

/// A row's Versions menu (`VersionsMenu`): what is running for it, the versions it has (old clean-ups too) with the
/// current one checked and each one's time, cost and thinking, then "Transcribe With" the engines not used on it yet
/// and Polish. Unavailable items stay listed, disabled, with the reason. A failed or canceled dictation lists only
/// what to retry with.
struct VersionsMenuItems: View {
    var entry: TranscriptEntry
    @Environment(HubContext.self) private var hub

    var body: some View {
        #if DEBUG
        let _ = HistoryRenderCounts.versionsMenus += 1
        #endif
        let menu = hub.versionsMenu(for: entry)
        if let running = menu.runningTitle {
            Button(running) {}
                .disabled(true)
        }
        if !menu.versions.isEmpty {
            Section(VersionsMenu.versionsSectionTitle) {
                ForEach(menu.versions) { version in
                    Toggle(isOn: Binding(get: { version.isCurrent },
                                         set: { _ in hub.dictation.showVersion(version.kind, of: entry.id) })) {
                        Text(version.itemTitle)
                    }
                }
            }
        }
        if !menu.actions.isEmpty {
            Section(menu.isRetry ? menu.title : VersionsMenu.actionsSectionTitle) {
                ForEach(menu.actions) { action in
                    Button {
                        hub.dictation.makeVersion(action.kind, of: entry)
                    } label: {
                        Label(action.title, systemImage: "waveform")
                    }
                    .disabled(!action.isEnabled)
                }
            }
        }
    }
}

#if DEBUG
/// How often History bodies run, for `HomeScrollBenchmark`.
@MainActor enum HistoryRenderCounts {
    static var rows = 0
    static var versionsMenus = 0

    static func reset() { rows = 0; versionsMenus = 0 }
}
#endif

// MARK: - Empty states

private struct HistoryEmptyState: View {
    @Environment(HubContext.self) private var hub
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                StageBackground(cornerRadius: 22)
                    .frame(width: 176, height: 84)
                MiniPill(phase: .listening, level: 0.7)
                    .scaleEffect(1.1)
            }
            .padding(.bottom, 4)
            Text("Nothing here yet")
                .font(.system(size: 17, weight: .semibold, design: .serif))
                .foregroundStyle(.ink)
            HStack(spacing: 5) {
                Text("Hold")
                ShortcutChips(shortcut: settings.shortcuts[.pushToTalk], size: .small)
                Text("in any app and start talking.")
            }
            .font(.system(size: 13))
            .foregroundStyle(.inkSecondary)
            Text("Your transcripts will show up here.")
                .font(.system(size: 13))
                .foregroundStyle(.inkSecondary)
                .padding(.top, -8)
            Button("Practice in Onboarding") {
                settings.onboardingStep = OnboardingStepIndex.tryIt
                hub.windows.showOnboarding()
            }
            .buttonStyle(SecondaryButtonStyle(size: .small))
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Color.strokeStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
    }
}

/// Onboarding steps the Hub deep-links into, as stored in `settings.onboardingStep`.
enum OnboardingStepIndex {
    static let welcome = OnboardingStep.welcome.rawValue
    static let tryIt = OnboardingStep.tryIt.rawValue
}

private struct NoMatches: View {
    var query: String
    var onClear: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.inkTertiary)
            Text("No transcripts match “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”.")
                .font(.system(size: 13))
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
            Button("Clear Search", action: onClear)
                .buttonStyle(.appQuiet)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}
