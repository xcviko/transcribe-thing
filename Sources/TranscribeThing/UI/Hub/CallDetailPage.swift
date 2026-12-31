import AppKit
import SwiftUI

/// One call, over the Calls tab (Back, ⌘[): what it was and where it ran, how the transcript was made, both sides
/// played together, its summary (`CallSummaryView`), and the transcript, a line per phrase. A click on a phrase moves the
/// player there; one on a speaker's name, there, in the summary or under the waveform, renames them all through the call.
struct CallDetailPage: View {
    @Environment(HubContext.self) private var hub
    @Environment(CallStore.self) private var store

    private var isUp: Bool { hub.presence.isShowing(.callDetail) && !hub.isPreview }

    var body: some View {
        let call = hub.openCall
        Group {
            if let call {
                // Another call is another page: its own player, waveform and place in the transcript.
                CallPage(call: call)
                    .id(call.id)
            } else {
                Color.clear
            }
        }
        // The call went (deleted here or elsewhere, auto-deleted): back to the list.
        .onChange(of: call == nil) { _, gone in if gone, isUp { hub.show(.calls) } }
        .onAppear { if call == nil, isUp { hub.show(.calls) } }
    }
}

private struct CallPage: View {
    var call: CallRecord
    @Environment(HubContext.self) private var hub
    @Environment(CallStore.self) private var store

    @State private var confirmingDelete: CallRecord?
    @State private var player = PagePlayer()
    @State private var scroll = ScrollPosition()
    /// The summary and transcript are scrolled: a hairline under the call's card.
    @State private var scrolled = false
    @State private var hoverGate = ScrollHoverGate()
    @State private var place = ScrollPlace()
    private static let content = "callContent"

    /// The call's card stays at the top, under the toolbar; the summary and the transcript scroll below it, a hairline
    /// between them once they've moved.
    var body: some View {
        let player = player.player(for: call, hub: hub)
        // A long call's parts are read as they come.
        let progress = store.progress[call.id]
        let filled = progress?.filling(call)
        VStack(spacing: 0) {
            CallTopCard(call: filled ?? call, player: player,
                        tracks: [CallJournal.Track.mic, .remote].compactMap { store.audioURL(of: call, track: $0) },
                        folder: store.folder(for: call.id),
                        isAsking: CallsList.askingID(hub.callState) == call.id) { confirmingDelete = $0 }
                .padding(.horizontal, HubLayout.pageHorizontal)
                .padding(.top, 14)
                .padding(.bottom, 10)
                .frame(maxWidth: HubLayout.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            Divider()
                .opacity(scrolled ? 1 : 0)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    CallSummaryView(call: call)
                    CallTranscriptView(call: filled ?? call, player: player, soFar: filled == nil ? nil : progress)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named(Self.content)).minY
                        } action: { old, new in
                            // The summary came over it while it's read: the phrases stay where they are.
                            if new != old, place.offset > old { scroll.scrollTo(y: place.offset + new - old) }
                        }
                }
                .coordinateSpace(.named(Self.content))
                .padding(.horizontal, HubLayout.pageHorizontal)
                .padding(.top, 13)
                .padding(.bottom, HubLayout.pageBottom + 20)
                .frame(maxWidth: HubLayout.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($scroll)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 0.5
            } action: { _, moved in
                scrolled = moved
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in place.offset = y }
            // Phrases passing under a resting pointer don't light up one after another while the page moves.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, _ in hoverGate.scrolled() }
            .environment(\.scrollHoverGate, hoverGate)
            .onAppear { if let y = hub.previewCallScroll { scroll.scrollTo(y: y) } }
        }
        // The card's wrapping lines (a failure, a permission) asked at no width are tall: without a floor of 0 that
        // height became the window's least, and the page was pushed up out of it.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .callDeleteAlert($confirmingDelete)
        .onDisappear { player.stop() }
    }
}

/// How far the page is scrolled, kept without drawing anything again.
@MainActor
private final class ScrollPlace {
    var offset: CGFloat = 0
}

/// The page's player: one for as long as the call's files are the same, made again when they change (a call that just
/// ended, cleaned tracks), but not from under someone listening. A merge makes the call longer: then it plays on in the
/// new player.
@MainActor
private final class PagePlayer {
    /// A track written anew under its old name (a merge) has another length.
    private struct Files: Equatable {
        var names: [String?]
        var micSeconds, remoteSeconds: TimeInterval
    }

    private var player: CallPlayer?
    private var files: Files?

    func player(for call: CallRecord, hub: HubContext) -> CallPlayer {
        let files = Files(names: [call.micFile, call.remoteFile, call.listeningMicFile, call.listeningRemoteFile],
                          micSeconds: call.micSeconds, remoteSeconds: call.remoteSeconds)
        let sameLength = files.micSeconds == self.files?.micSeconds && files.remoteSeconds == self.files?.remoteSeconds
        if let player, files == self.files || sameLength && player.isPlaying {
            // Its title may have come since, with the summary.
            player.nowPlayingItem = .of(call)
            return player
        }
        let made = CallPlayer(id: call.id, urls: hub.isPreview ? [] : hub.calls.playbackURLs(of: call),
                              duration: call.duration, item: .of(call), nowPlaying: hub.isPreview ? nil : .shared,
                              position: player?.currentTime ?? hub.previewCallPosition ?? 0,
                              hasPlayed: player.map { !$0.isIdle } ?? false)
        let wasPlaying = player?.isPlaying ?? false
        // The play/pause key stays with the call: the new player has it before the old one lets go.
        if let player, CallNowPlaying.shared.owner === player { CallNowPlaying.shared.attach(made) }
        player?.stop()
        player = made
        self.files = files
        if wasPlaying { made.play() }
        return made
    }
}

// MARK: - Toolbar

/// The call's tools in the window's toolbar: Back, copy, transcribe and summarize again, save its recording, its
/// folder, delete.
struct CallToolbar: View {
    @Environment(HubContext.self) private var hub
    @State private var confirmingDelete: CallRecord?
    /// The transcript was just copied: the button's checkmark.
    @State private var copied = false

    var body: some View {
        let call = hub.openCall
        HubToolbar.anchor
            .toolbar {
                ToolbarItem(placement: .navigation) { HubBackButton(to: .calls) }
                if let call {
                    ToolbarItemGroup(placement: .primaryAction) { tools(call) }
                }
            }
            .callDeleteAlert($confirmingDelete)
    }

    @ViewBuilder private func tools(_ call: CallRecord) -> some View {
        let isMerging = hub.calls.merging.contains(call.id)
        let hasTranscript = call.transcript.map { !$0.segments.isEmpty } ?? false
        let hasAudio = call.micFile != nil || call.remoteFile != nil
        let model = hub.settings.callModel
        let transcribeHelp = call.transcript == nil ? "Transcribe" : Self.transcribeAgainHelp(
            model.engine,
            estimate: CallCostEstimate.estimate(seconds: call.duration, model: model, from: hub.calls.calls))
        Button {
            hub.copy(CallFormat.copyText(call))
            withAnimation(Theme.Motion.snappy) { copied = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                withAnimation(Theme.Motion.fade) { copied = false }
            }
        } label: {
            Label {
                Text("Copy Transcript")
            } icon: {
                CopyIcon(copied: copied)
            }
        }
        .help("Copy Transcript")
        .accessibilityLabel(copied ? "Copied" : "Copy Transcript")
        .disabled(!hasTranscript)
        Button {
            hub.transcribeCall(call)
        } label: {
            Label(call.transcript == nil ? "Transcribe" : "Transcribe Again", systemImage: "arrow.clockwise")
        }
        .help(transcribeHelp)
        .disabled(!hasAudio || call.status == .recording || call.status == .transcribing || isMerging)
        Button {
            hub.summarizeCall(call)
        } label: {
            Label(call.summary == nil ? "Summarize" : "Summarize Again", systemImage: "list.bullet.clipboard")
        }
        .help(call.summary == nil ? "Summarize: from the transcript, without sending the audio again"
              : "Summarize Again, from the transcript")
        .disabled(!hub.canSummarize(call))
        let isSaving = hub.recordingSaves.running.contains(call.id)
        Button {
            hub.saveRecording(call)
        } label: {
            Label("Save Recording…", systemImage: "square.and.arrow.down")
        }
        .help(isSaving ? "Saving…" : call.file == nil ? "Save Recording: both sides in one file" : "Save Recording")
        .disabled(!hasAudio || isMerging || isSaving)
        Button {
            hub.revealCall(call.id)
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        .help("Show in Finder")
        .disabled(!hasAudio)
        Button {
            confirmingDelete = call
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .help("Delete")
        .disabled(isMerging)
    }

    /// Transcribe Again's tooltip: one click sends the audio again, so it says where to and, once the person's own calls
    /// tell, about how much that costs.
    static func transcribeAgainHelp(_ engine: EngineID, estimate: Double?) -> String {
        let again = "Transcribe Again, with \(engine.shortName)"
        guard let estimate, estimate > 0 else { return again }
        return "\(again) · about \(Fmt.usd(estimate))"
    }
}

// MARK: - Top card

/// The call in one card that stays at the top of its page: its app, title, when, how long, what it cost and where it
/// ran; what it's waiting for or what went wrong; notes on how the transcript was made; then the player (Play/Pause,
/// the waveform in the speakers' colors, where it is) and who's who.
private struct CallTopCard: View {
    var call: CallRecord
    var player: CallPlayer
    /// The call's tracks and folder, where its loudness is read from and kept (`CallPeaks`).
    var tracks: [URL]
    var folder: URL
    var isAsking: Bool
    var onDelete: (CallRecord) -> Void
    @Environment(HubContext.self) private var hub
    /// Where the waveform is held while it's dragged; the player moves on release.
    @State private var scrubbing: Double?
    @State private var peaks: CallPeaks?
    /// Which call's tracks `peaks` are.
    @State private var peaksKey: PeaksKey?
    /// `peaks` took reading the tracks: the bars grow to them.
    @State private var peaksWereRead = false
    /// What it cost, request by request, is open.
    @State private var showsCost = false

    /// The app's icon and the Play button: the same width, so the title and the waveform start together.
    private static let lead: CGFloat = 28
    private static let gap: CGFloat = 10
    private static var indent: CGFloat { lead + gap }

    /// What the loudness depends on: a track rewritten (joined onto, cleaned again) has another length.
    private struct PeaksKey: Equatable {
        var id: UUID
        var micFile, remoteFile: String?
        var micSeconds, remoteSeconds: TimeInterval
    }

    private var key: PeaksKey {
        PeaksKey(id: call.id, micFile: call.micFile, remoteFile: call.remoteFile, micSeconds: call.micSeconds,
                 remoteSeconds: call.remoteSeconds)
    }

    private var hasAudio: Bool { call.micFile != nil || call.remoteFile != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: Self.gap) {
                CallAppIcon(call: call, size: Self.lead)
                VStack(alignment: .leading, spacing: 2) {
                    let title = CallFormat.title(call)
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .textSelection(.enabled)
                        .help(title)
                    meta
                    if call.status != .done || !CallFormat.problems(call).isEmpty || hub.calls.merging.contains(call.id) {
                        CallStatusLine(call: call, isAsking: isAsking, onDelete: onDelete)
                            .padding(.top, 6)
                    }
                    CallNotes(call: call)
                        .padding(.top, 5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if hasAudio { playerRows }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.sectionFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        // What's saved is there before the first frame; the tracks are read only when it's missing or older than they are.
        .onAppear { showSavedPeaks() }
        .onChange(of: key) { showSavedPeaks() }
        .task(id: key) {
            guard !hub.isPreview, hasAudio, !showSavedPeaks() else { return }
            // Another call: flat bars until its own loudness is read.
            if peaksKey?.id != key.id { peaks = nil }
            let key = key, tracks = tracks, folder = folder
            let loaded = await Task.detached(priority: .utility) { CallPeaks.load(tracks: tracks, folder: folder) }.value
            guard !Task.isCancelled else { return }
            peaks = loaded
            peaksKey = key
            peaksWereRead = true
        }
    }

    /// Draws the loudness saved with the call, if that's from its tracks as they are now.
    @discardableResult private func showSavedPeaks() -> Bool {
        guard !hub.isPreview, hasAudio, let saved = CallPeaks.cached(tracks: tracks, folder: folder) else { return false }
        peaks = saved
        peaksKey = key
        peaksWereRead = false
        return true
    }

    /// "Wednesday, October 14 at 8:05 AM · 32:14 · $0.04 · In Google Chrome", on one line when it fits; where it ran
    /// goes under when it doesn't. A call with a title of its own says there what its title said before:
    /// "Google Meet in Google Chrome", the tab's whole title in the tooltip.
    private var meta: some View {
        let origin = CallFormat.origin(call)
        let place = origin ?? CallFormat.place(call)
        let tooltip = origin == nil ? place : CallFormat.source(call)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                when
                Text(" · ")
                Text(place).help(tooltip)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                when
                Text(place)
                    .truncationMode(.middle)
                    .help(tooltip)
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(.inkSecondary)
        .lineLimit(1)
    }

    private var when: some View {
        HStack(spacing: 0) {
            Text(CallFormat.date(call.startedAt))
            Text(" · ")
            CallDurationText(call: call)
            if let label = CallCostFormat.headerLabel(call) {
                Text(" · ")
                Button { showsCost.toggle() } label: {
                    Text(label)
                        .underline(pattern: .dot)
                }
                .buttonStyle(.plain)
                .help("What it cost, request by request")
                .popover(isPresented: $showsCost, arrowEdge: .bottom) {
                    CallCostPanel(call: call)
                }
            }
        }
    }

    /// Play/Pause, the waveform and where it is, both sides together; under it, who's who.
    private var playerRows: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: Self.gap) {
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: Self.lead, height: Self.lead)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.ink)
                .background(Color.ink.opacity(0.08), in: Circle())
                .keyboardShortcut(.space, modifiers: [])
                .help(player.isPlaying ? "Pause (Space)" : "Play (Space)")
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                .disabled(!player.canPlay && !player.isPlaying)
                CallWaveformView(call: call, player: player, peaks: shownPeaks, grows: peaksWereRead,
                                 scrubbing: $scrubbing)
                Text("\(Fmt.duration(scrubbing ?? player.currentTime)) / \(Fmt.duration(player.duration))")
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.inkSecondary)
                    .fixedSize()
            }
            if let problem = player.problem {
                Text(problem)
                    .font(.system(size: 11))
                    .foregroundStyle(.danger)
                    .padding(.leading, Self.indent)
            }
            CallWaveformLegend(call: call)
                .padding(.leading, Self.indent)
        }
    }

    /// The loudness drawn: the call's, or a snapshot's made-up one.
    private var shownPeaks: CallPeaks? {
        guard hub.isPreview else { return peaksKey?.id == call.id ? peaks : nil }
        return hub.previewWaveformFlat ? nil : PreviewFixtures.peaks(for: call)
    }
}

/// How the transcript was made: mutes, mute not followed, another tab's sound, cut off. A few words each, side by
/// side (wrapping when they don't fit); the whole sentence is in its tooltip and what VoiceOver reads.
private struct CallNotes: View {
    var call: CallRecord

    var body: some View {
        let notes = CallFormat.shortNotes(call)
        if !notes.isEmpty {
            FlowLayout(spacing: 14, lineSpacing: 3) {
                ForEach(notes, id: \.self) { note in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.inkTertiary)
                        Text(note.label)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.inkSecondary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .help(note.text)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(note.text)
                }
            }
        }
    }
}

// MARK: - Transcript

private struct CallTranscriptView: View {
    var call: CallRecord
    var player: CallPlayer
    /// `call`'s phrases are the parts done so far of one still being transcribed, or that failed on a later part.
    var soFar: CallProgress?
    @Environment(HubContext.self) private var hub

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("Transcript")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if call.transcript.map({ !$0.segments.isEmpty }) == true {
                    if hub.calls.namingSpeakers.contains(call.id) {
                        // The names step (`CallTranscriber.nameFromVideo`): speakers may get their names in a moment.
                        HStack(spacing: 8) {
                            ShimmerBar(height: 3)
                                .frame(width: 28)
                            Text("Finding who’s who in the video…")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.inkTertiary)
                    } else {
                        Text(hint)
                            .font(.system(size: 11))
                            .foregroundStyle(.inkTertiary)
                            .help(hub.calls.namingResult[call.id]?.detail ?? "")
                    }
                    CopyTextButton(help: "Copy Transcript") { CallFormat.copyText(call) }
                }
            }
            .padding(.horizontal, 4)
            content
        }
    }

    /// What the header says: how a names step that renamed no one ended, that names came from the video, or how the
    /// transcript works.
    private var hint: String {
        if let soFar, let parts = CallsCopy.partsSoFar(soFar) { return parts }
        if let result = hub.calls.namingResult[call.id] { return result.message }
        if call.speakerNames.keys.contains(where: call.isNamedFromVideo) {
            return "Names from the video. Click a name to change it."
        }
        return "Click a phrase to go there, a name to rename them."
    }

    @ViewBuilder private var content: some View {
        if let transcript = call.transcript, !transcript.segments.isEmpty {
            let slots = CallSpeakerPalette.slots(transcript)
            let segments = transcript.segments
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                    let isFirst = index == 0
                    let isLast = index == segments.count - 1
                    let previous = index > 0 ? segments[index - 1] : nil
                    let showsName = previous?.speaker != segment.speaker || previous?.duringMute != segment.duringMute
                    CallSegmentRow(call: call, segment: segment, slot: slots[segment.speaker],
                                   showsName: showsName, isCurrent: isCurrent(segment, next: segments[safe: index + 1]),
                                   player: player)
                        .padding(.top, isFirst ? 8 : (showsName ? 6 : 0))
                        .padding(.bottom, isLast ? 10 : 0)
                        .cardSegment(isFirst: isFirst, isLast: isLast)
                }
            }
            if let soFar, !soFar.hasFailed, soFar.partsDone < soFar.parts {
                HStack(spacing: 8) {
                    ShimmerBar(height: 3)
                        .frame(width: 28)
                    Text("Part \(soFar.partsDone + 1) of \(soFar.parts) is on its way…")
                }
                .font(.system(size: 12))
                .foregroundStyle(.inkTertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)
            }
        } else {
            placeholder
        }
    }

    /// The phrase at the player, playing or paused; none before the player has moved from the start.
    private func isCurrent(_ segment: CallTranscript.Segment, next: CallTranscript.Segment?) -> Bool {
        guard player.isPlaying || player.currentTime > 0 else { return false }
        let time = player.currentTime
        return time >= segment.start && time < (next?.start ?? segment.end)
    }

    private var placeholder: some View {
        Text(placeholderText)
            .font(.system(size: 13))
            .foregroundStyle(.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 28)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(Color.strokeStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }
    }

    private var placeholderText: String {
        switch call.status {
        case .recording: "The transcript comes once the call ends."
        case .waiting where call.transcribeAt != nil:
            "Transcribed in a moment, unless the call goes on: a call you rejoin stays this one."
        case .waiting: "Not transcribed: Transcribe sends it to \(hub.settings.callModel.engine.shortName)."
        case .transcribing:
            "\((hub.calls.progress[call.id]?.engine ?? hub.settings.callModel.engine).shortName) is writing the transcript…"
        case .unconfirmed: "Not transcribed: Transcribe sends it to \(hub.settings.callModel.engine.shortName)."
        case .interrupted: "Not transcribed: the app quit during the call. Transcribe sends what was recorded."
        case .failed: "No transcript: Retry above, or Transcribe Again in the toolbar."
        case .done: "Nobody spoke in this call."
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// One phrase: its time, its speaker when it changes (a click renames them), and what they said. Said while muted, it's
/// dimmed and tagged.
private struct CallSegmentRow: View {
    var call: CallRecord
    var segment: CallTranscript.Segment
    var slot: CallSpeakerSlot?
    var showsName: Bool
    var isCurrent: Bool
    var player: CallPlayer

    @Environment(HubContext.self) private var hub
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(CallPrompts.clock(segment.start))
                .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(isCurrent ? Color.ink : Color.inkTertiary)
                .frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if showsName {
                    HStack(spacing: 6) {
                        SpeakerName(call: call, speaker: segment.speaker, slot: slot)
                        if segment.duringMute {
                            Text("muted")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.inkSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.ink.opacity(0.08), in: Capsule(style: .continuous))
                                .help("Said while you were muted: the other side didn’t hear it.")
                        }
                    }
                }
                Text(segment.text)
                    .font(.system(size: 13))
                    .lineSpacing(2)
                    .foregroundStyle(.ink)
                    .opacity(segment.duringMute ? 0.5 : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        // A click on the phrase moves the player to its start, playing on only if it was playing: the one at the
        // player is lit, the one under the pointer shaded. Play from… in its menu starts it.
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isCurrent ? Color.accentColor.opacity(0.14) : (hovering && player.canPlay ? Color.hover : .clear))
        }
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { if player.canPlay { player.seek(to: segment.start, play: player.isPlaying) } }
        .onSettledHover { hovering = $0 }
        .help(player.canPlay ? "Go to \(CallPrompts.clock(segment.start))" : "")
        .contextMenu {
            Button("Play from \(CallPrompts.clock(segment.start))") { player.seek(to: segment.start, play: true) }
                .disabled(!player.canPlay)
            Button("Copy Phrase") { hub.copy("\(call.name(of: segment.speaker)): \(segment.text)") }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if player.canPlay { player.seek(to: segment.start, play: player.isPlaying) } }
    }
}

/// A speaker's name in their color, over what they said: a click renames them.
private struct SpeakerName: View {
    var call: CallRecord
    var speaker: String
    var slot: CallSpeakerSlot?

    var body: some View {
        SpeakerRenameButton(call: call, speaker: speaker) {
            Text(call.name(of: speaker))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CallSpeakerColors.color(slot))
        }
    }
}

/// A speaker's name wherever the call's page shows one by itself: a click opens a field to rename them all through the
/// call. The names inside a summary's text have it over them (`speakerRenaming`).
struct SpeakerRenameButton<Name: View>: View {
    var call: CallRecord
    var speaker: String
    /// Snapshots open it with `HubContext.previewRenaming`: one place at a time.
    var showsInPreview = true
    @ViewBuilder var name: Name
    @Environment(HubContext.self) private var hub: HubContext?
    @Environment(\.speakerRenameOpened) private var opened
    @State private var renaming = false

    var body: some View {
        Button { if let opened { opened(speaker) } else { renaming = true } } label: { name }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .help("Rename \(call.name(of: speaker))")
            .popover(isPresented: Binding(get: { renaming || showsInPreview && hub?.previewRenaming == speaker },
                                          set: { renaming = $0 }), arrowEdge: .bottom) {
                SpeakerRenameForm(original: speaker, current: call.name(of: speaker),
                                  fromVideo: call.isNamedFromVideo(speaker)) { name in
                    renaming = false
                    guard let name else { return }
                    hub?.calls.rename(speaker: speaker, to: name, in: call.id)
                }
            }
    }
}

extension EnvironmentValues {
    /// Tests: whose field a click opens, instead of opening it.
    @Entry var speakerRenameOpened: ((String) -> Void)?
}

/// The popover's field: Return renames, Escape leaves it. Empty, or the model's own name, undoes a rename.
struct SpeakerRenameForm: View {
    var original: String
    var current: String
    /// `current` came from the call's video (`CallRecord.videoNamedSpeakers`), not the person.
    var fromVideo = false
    /// The name typed, or nil for Cancel.
    var done: (String?) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename speaker")
                .font(.system(size: 13, weight: .semibold))
            TextField("Name", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .focused($focused)
                .onSubmit { done(text) }
            Text(original == current ? "Renames them all through this call."
                 : fromVideo ? "Named from the video. Renames them all through this call. Leave it empty for “\(original)”."
                 : "Renames them all through this call. Leave it empty for “\(original)”.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 220, alignment: .leading)
            HStack {
                Spacer()
                Button("Cancel") { done(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { done(text) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(14)
        .onAppear {
            text = current
            focused = true
        }
    }
}

/// The speakers' colors: the mic's side in blues and teal, the other side's in violet, pink, purple and green.
enum CallSpeakerColors {
    static let local: [NSColor] = [Palette.modelBlue, Palette.modelTeal]
    static let remote: [NSColor] = [Palette.modelViolet, Palette.modelPink, Palette.modelPurple, Palette.modelGreen]

    static func color(_ slot: CallSpeakerSlot?) -> Color {
        guard let slot else { return .ink }
        let colors = slot.side == .local ? local : remote
        return Color(nsColor: colors[slot.index % colors.count])
    }
}
