import SwiftUI

/// The pill's tray and the stacked pills, in the real panel canvas (`--snapshots <dir> --only pill-tray`, `pill-stack`,
/// `pill-field`): each row on a document (light) and on a dark editor, the canvas cut to its bottom.
enum PillTraySnapshots {
    @MainActor static var entries: [SnapshotEntry] {
        [
            SnapshotEntry("pill-tray-recording", width: PillTraySheet.width, height: PillTraySheet.height(recordingRows)) { _ in
                PillTraySheet(title: "Tray while recording", rows: recordingRows)
            },
            SnapshotEntry("pill-tray-processing", width: PillTraySheet.width, height: PillTraySheet.height(processingRows)) { _ in
                PillTraySheet(title: "Tray while processing", rows: processingRows)
            },
            SnapshotEntry("pill-stack", width: PillTraySheet.width, height: PillTraySheet.height(stackRows)) { _ in
                PillTraySheet(title: "Dictations on their way", rows: stackRows)
            },
            SnapshotEntry("pill-field", width: PillTraySheet.width, height: PillTraySheet.height(fieldRows)) { _ in
                PillTraySheet(title: "Instruct’s field", rows: fieldRows)
            },
            SnapshotEntry("pill-reader", width: PillTraySheet.width, height: PillTraySheet.height(readerRows)) { _ in
                PillTraySheet(title: "Read Aloud", rows: readerRows)
            },
        ]
    }

    // MARK: Rows

    /// Read Aloud's player in the pill's place (fn S): loading, reading with its buttons out, dragged along its bars, a
    /// summary paused.
    @MainActor static var readerRows: [PillTraySheet.Row] {
        let bars: [Float] = (0..<ReaderPillState.barCount).map { Float(0.3 + 0.6 * abs(sin(Double($0) * 1.3))) }
        return [
            .init(id: "reader-holding", caption: "fn S held: the pill waits, a line round it; round, a summary") {
                readerWaiting(hold: true)
            },
            .init(id: "reader-text", caption: "fn S: the voice is on its way, the lines are read through") {
                let model = readerWaiting()
                model.reader = ReaderPillState()
                model.readerEdge = nil
                return model
            },
            .init(id: "reader-folding", caption: "A summary on its way: the lines fold into one") { readerWaiting() },
            .init(id: "reader-summarizing", caption: "Gemini writing the summary: its count, as a dictation’s") {
                readerWaiting(count: PillTokenCount(phase: .thinking, tokens: 640))
            },
            .init(id: "reader-playing", caption: "Reading · 1.25× · pointer on it: its buttons") {
                reader(ReaderPillState(isLoading: false, isPlaying: true, progress: 0.32, bars: bars, speed: 1.25),
                       pointer: .back)
            },
            .init(id: "reader-scrubbing", caption: "Dragged along its bars: it holds still till let go") {
                reader(ReaderPillState(isLoading: false, isPlaying: true, isScrubbing: true, progress: 0.58, bars: bars),
                       pointer: nil)
            },
            .init(id: "reader-ended", caption: "Read to the end: it stays a while, to play again") {
                reader(ReaderPillState(isLoading: false, isPlaying: false, progress: 1, bars: bars,
                                       ended: ToastCountdown(total: 10, remaining: 7, resumedAt: nil)))
            },
            .init(id: "reader-summary", caption: "A summary (fn S held), paused") {
                reader(ReaderPillState(isSummary: true, isLoading: false, isPlaying: false, progress: 0.6, bars: bars),
                       pointer: .summary)
            },
            .init(id: "reader-stop-tooltip", caption: "Pointer on Stop a moment: its tooltip, “Summary” out of its way") {
                reader(ReaderPillState(isSummary: true, isLoading: false, isPlaying: true, progress: 0.6, bars: bars),
                       pointer: .stop, tooltip: true)
            },
            .init(id: "reader-pause-tooltip", caption: "Pointer on Pause a moment") {
                reader(ReaderPillState(isLoading: false, isPlaying: true, progress: 0.6, bars: bars),
                       pointer: .playPause, tooltip: true)
            },
            .init(id: "reader-summary-tooltip", caption: "Pointer on Summary a moment · 2×, the tray as wide as at 1.25×") {
                reader(ReaderPillState(isSummary: true, isLoading: false, isPlaying: true, progress: 0.6, bars: bars,
                                       speed: 2), pointer: .summary, tooltip: true)
            },
        ]
    }

    /// The dictation pill while the player waits for its voice: fn S held (the line round it), or the summary written.
    @MainActor private static func readerWaiting(hold: Bool = false, count: PillTokenCount? = nil) -> PillModel {
        let model = PillModel.preview(phase: .processing, level: 0)
        model.reader = ReaderPillState(isSummary: !hold, holdStartedAt: hold ? Date() : nil)
        model.readerIsOnPill = true
        model.readerEdge = hold ? .filling(since: Date(timeIntervalSinceNow: -(ReadAloud.clickLimit + ReadAloud.summaryHold) / 2)) : .full
        if let count { _ = model.previewCounter(count) }
        return model
    }

    /// `tooltip`: the pointer has been on the button long enough for its tooltip.
    @MainActor private static func reader(_ state: ReaderPillState, pointer: ReaderCommand? = nil,
                                          tooltip: Bool = false) -> PillModel {
        let model = PillModel.preview(phase: .rest, level: 0)
        model.reader = state
        if let pointer { model.setPointerOverReader(true, button: pointer) }
        if let pointer, tooltip { model.readerTooltips.show(pointer) }
        return model
    }

    @MainActor static var recordingRows: [PillTraySheet.Row] {
        [
            .init(id: "rec-off", caption: "Push-to-talk · Gemini · all off") { recording(.listening) },
            .init(id: "rec-polish", caption: "Polish on") { recording(.listening, polishes: true) },
            .init(id: "rec-send-card", caption: "Pointer on Send a moment: its card") {
                recording(.listening, hovering: .send)
            },
            .init(id: "rec-send-info", caption: "On its i: what it does, and its shortcut", height: 150) {
                recording(.listening, hovering: .send, info: true)
            },
            .init(id: "rec-wand-menu", caption: "Pointer on Polish a moment: its card, with its row") {
                recording(.listening, hovering: .polish)
            },
            .init(id: "rec-wand-info", caption: "On its i: the row’s too", height: 230) {
                recording(.listening, hovering: .polish, info: true)
            },
            .init(id: "rec-write-card", caption: "Pointer on Instruct a moment") {
                recording(.listening, hovering: .write)
            },
            .init(id: "rec-write-info", caption: "On its i", height: 240) {
                recording(.listening, hovering: .write, info: true)
            },
            .init(id: "rec-write-send", caption: "Instruct on · pointer on Send, which has nothing to send") {
                recording(.listening, writes: true, hovering: .send)
            },
            .init(id: "rec-write-send-info", caption: "On its i: why not, in full", height: 180) {
                recording(.listening, writes: true, hovering: .send, info: true)
            },
            .init(id: "rec-instructed", caption: "Polish with instruction on · pointer on its row") {
                recording(.listening, polishes: true, instructed: true, hovering: .polishInstructed)
            },
            .init(id: "rec-write", caption: "Write on · pointer on it") {
                recording(.listening, writes: true, hovering: .write)
            },
            .init(id: "rec-write-counted", caption: "Write on, 25 words selected: the count steps aside for its card") {
                let model = recording(.listening, writes: true, hovering: .write)
                model.selectionChip = PillSelectionChip(toggle: .write, words: 25)
                return model
            },
            .init(id: "rec-send", caption: "Send on · pointer on it") {
                recording(.listening, sends: true, hovering: .send)
            },
            .init(id: "rec-all", caption: "Hands-free · Polish and Send on") {
                recording(.locked, polishes: true, sends: true)
            },
            .init(id: "rec-gigaam", caption: "Push-to-talk · GigaAM · Polish moves it to Gemini") {
                recording(.listening, choice: .gigaam)
            },
            .init(id: "rec-closed", caption: "Pointer elsewhere: no tray") { recording(.listening, open: false) },
        ]
    }

    @MainActor static var processingRows: [PillTraySheet.Row] {
        [
            .init(id: "proc-gemini", caption: "Gemini · thinking · all off") {
                processing(choice: .gemini, count: PillTokenCount(phase: .thinking, tokens: 480))
            },
            .init(id: "proc-polish", caption: "Polish clicked · sent again") {
                processing(choice: .gemini, polishes: true, hovering: .polish)
            },
            .init(id: "proc-send", caption: "Send on · writing") {
                processing(choice: .gemini, sends: true, count: PillTokenCount(phase: .writing, tokens: 36))
            },
            .init(id: "proc-gigaam", caption: "GigaAM · Polish and Instruct dimmed") {
                processing(choice: .gigaam, rewrites: false, hovering: .send)
            },
            .init(id: "proc-ready", caption: "GigaAM · ready, waits its turn · pointer on Paste now") {
                processing(choice: .gigaam, rewrites: false, ready: true, hovering: .pasteNow)
            },
            .init(id: "proc-held", caption: "Clicked away · pointer on Polish: full size") {
                processing(choice: .gemini, held: true, hovering: .polish)
            },
            .init(id: "proc-held-send", caption: "Send was on, clicked away · dim with its tray") {
                processing(choice: .gemini, sends: true, held: true, open: false)
            },
            .init(id: "proc-aimed", caption: "fn held over it: the tray comes out, the pill says what records") {
                processing(choice: .gemini, count: PillTokenCount(phase: .writing, tokens: 140), open: false, aimed: true,
                           secondPress: true)
            },
            .init(id: "proc-aimed-sent", caption: "fn ↩ · Send on") {
                processing(choice: .gemini, sends: true, open: false, aimed: true)
            },
        ]
    }

    @MainActor static var stackRows: [PillTraySheet.Row] {
        [
            .init(id: "stack-two", caption: "Two: recording under one on its way", height: 150) {
                stacked(bottom: .listening, items: [item(.gemini, count: PillTokenCount(phase: .thinking, tokens: 820))])
            },
            .init(id: "stack-four", caption: "Four: one dashed (clicked away)", height: 220) {
                stacked(bottom: .processing, items: [
                    item(.gemini, polishes: true),
                    item(.gigaam, held: true),
                    item(.gemini, sends: true, count: PillTokenCount(phase: .writing, tokens: 140)),
                ])
            },
            .init(id: "stack-ready", caption: "Ready under one still thinking", height: 150) {
                stacked(bottom: .processing, bottomChoice: .gigaam, bottomReady: true,
                        items: [item(.gemini, count: PillTokenCount(phase: .thinking, tokens: 820))])
            },
            .init(id: "stack-ready-above", caption: "Recording · a ready one waits above", height: 180) {
                stacked(bottom: .listening, items: [
                    item(.gigaam, ready: true),
                    item(.gemini, sends: true, count: PillTokenCount(phase: .writing, tokens: 140)),
                ])
            },
            .init(id: "stack-tray", caption: "A stacked pill’s tray", height: 180) {
                let items = [item(.gemini, polishes: true), item(.gemini)]
                let model = stacked(bottom: .locked, items: items)
                model.showTray(.stacked(items[1].key),
                               hovering: PillTrayButton(owner: .stacked(items[1].key), toggle: .polish))
                return model
            },
            .init(id: "stack-more", caption: "Six: the oldest fold into +2", height: 230) {
                stacked(bottom: .listening, items: [
                    item(.gemini), item(.gemini, polishes: true), item(.gigaam),
                    item(.gemini), item(.gemini),
                ])
            },
        ]
    }

    /// Instruct's field for additional instructions: how it's opened, while the dictation records, while it waits for the
    /// check, and with the talk key down again.
    @MainActor static var fieldRows: [PillTraySheet.Row] {
        let typed = "Keep it short, and add the link: example.com/guide"
        let long = """
        Keep it short and friendly.
        Start with the result, then what changed.
        Add the link: example.com/guide
        No emoji, no headings, and no more than five sentences in all.
        Thank them for the quick answer at the end.
        Ask when they can look at it: today or tomorrow.
        """
        return [
            .init(id: "field-card", caption: "Instruct on: dashed at once · its card, the pointer on its row") {
                recording(.listening, writes: true, hovering: .addInstructions)
            },
            .init(id: "field-recording", caption: "The field is open, the dictation goes on", height: 120) {
                field(.recording)
            },
            .init(id: "field-typing", caption: "Typed while talking") { field(.recording, text: typed) },
            .init(id: "field-waiting", caption: "Done talking: nothing is sent") { field(.waiting) },
            .init(id: "field-typed", caption: "Waiting, with something typed") { field(.waiting, text: typed) },
            .init(id: "field-long", caption: "Six lines, then it scrolls", height: 190) { field(.waiting, text: long) },
            .init(id: "field-listening", caption: "The talk key down: what’s said goes into the field", height: 150) {
                field(.listening, text: typed)
            },
            .init(id: "field-listening-empty", caption: "The same, nothing typed yet", height: 150) { field(.listening) },
            .init(id: "field-transcribing", caption: "On its way into the field: the check waits", height: 150) {
                field(.transcribing, text: typed)
            },
            .init(id: "field-sent", caption: "Sent: Gemini writes, the pill stays dashed") {
                let model = processing(choice: .gemini, count: PillTokenCount(phase: .thinking, tokens: 480), open: false)
                model.tray?.writes = true
                model.tray?.canSend = false
                model.isNeverPasted = true
                return model
            },
            .init(id: "field-again", caption: "Sent too early: the row stops it, and the field is back") {
                let model = processing(choice: .gemini, hovering: .addInstructions)
                model.tray?.writes = true
                model.tray?.canSend = false
                model.tray?.canReopenField = true
                model.isNeverPasted = true
                return model
            },
        ]
    }

    /// The pill with Instruct's field over it in `stage`, an addition's pill under the instruction's while there is one.
    @MainActor private static func field(_ stage: InstructionField.Stage, text: String = "") -> PillModel {
        let model: PillModel
        switch stage {
        case .recording:
            model = recording(.locked, writes: true, open: false)
        case .waiting:
            model = processing(choice: .gemini, open: false)
            model.tray?.writes = true
            model.tray?.waitsForCheck = true
            model.isNeverPasted = true
            model.waitingLength = "0:14"
        case .listening, .transcribing:
            let key = UUID()
            let waiting = PillStackItem(key: key, choice: .gemini,
                                        tray: PillTrayState(dictation: .processing(key), writes: true, waitsForCheck: true),
                                        holdsPaste: false, isReady: false, waitingLength: "0:14", count: nil)
            model = stacked(bottom: stage == .listening ? .listening : .processing, items: [waiting])
            model.tray = nil
        }
        model.field = InstructionField(draft: InstructionDraft(text: text), stage: stage)
        return model
    }

    // MARK: Models

    @MainActor private static func recording(_ phase: PillPhase, choice: ModelChoice = .gemini, polishes: Bool = false,
                                             instructed: Bool = false, writes: Bool = false,
                                             sends: Bool = false, open: Bool = true,
                                             hovering tooltip: PillToggle? = nil, info: Bool = false) -> PillModel {
        let model = PillModel.preview(phase: phase, level: 0.6)
        model.sessionModel = choice
        model.polishes = polishes && choice.isGemini
        model.sends = sends
        model.tray = PillTrayState(dictation: .recording, polishes: model.polishes,
                                   polishInstructed: model.polishes && instructed, writes: writes && choice.isGemini,
                                   sends: sends, canSend: !writes, keys: Self.keys)
        model.isNeverPasted = writes && choice.isGemini
        if open { model.showTray(.bottom, hovering: tooltip.map { PillTrayButton(owner: .bottom, toggle: $0) }, info: info) }
        return model
    }

    /// The defaults' shortcuts, over a hovered button of the bottom tray.
    static let keys: [PillToggle: String] = [.send: "fn ↩", .polish: "fn P", .write: "fn I"]

    @MainActor private static func processing(choice: ModelChoice, polishes: Bool = false, sends: Bool = false,
                                              rewrites: Bool = true, held: Bool = false, ready: Bool = false,
                                              count: PillTokenCount? = nil, hovering tooltip: PillToggle? = nil,
                                              open: Bool = true, aimed: Bool = false,
                                              secondPress: Bool = false) -> PillModel {
        let model = PillModel.preview(phase: .processing)
        model.sessionModel = choice
        model.polishes = polishes
        model.sends = sends && !held
        model.holdsPaste = held
        model.isReady = ready
        model.secondPressKey = secondPress ? "fn" : nil
        let key = UUID()
        model.tray = PillTrayState(dictation: .processing(key), polishes: polishes, sends: sends && !held,
                                   rewrites: rewrites && choice.isGemini, holdsSend: sends && held,
                                   canPasteNow: ready && !held, keys: Self.keys, isAimed: aimed)
        if let count { _ = model.previewCounter(count) }
        if open { model.showTray(.bottom, hovering: tooltip.map { PillTrayButton(owner: .bottom, toggle: $0) }) }
        return model
    }

    private static func item(_ choice: ModelChoice, polishes: Bool = false,
                             sends: Bool = false, held: Bool = false, ready: Bool = false,
                             count: PillTokenCount? = nil) -> PillStackItem {
        let key = UUID()
        return PillStackItem(key: key, choice: choice,
                             tray: PillTrayState(dictation: .processing(key), polishes: polishes,
                                                 sends: sends && !held,
                                                 rewrites: choice.isGemini, holdsSend: sends && held, canPasteNow: ready && !held),
                             holdsPaste: held, isReady: ready, count: count)
    }

    /// `items`, the nearest first, above a bottom pill in `bottom`.
    /// `bottomReady`: the bottom pill's text waits for theirs, its tray out with Paste now.
    @MainActor private static func stacked(bottom: PillPhase, bottomChoice: ModelChoice = .gemini,
                                           bottomReady: Bool = false, items: [PillStackItem]) -> PillModel {
        let model = PillModel.preview(phase: bottom, level: 0.6)
        model.sessionModel = bottomChoice
        model.isReady = bottomReady
        model.tray = PillTrayState(dictation: bottom == .processing ? .processing(UUID()) : .recording,
                                   rewrites: bottomChoice.isGemini, canPasteNow: bottomReady)
        if bottomReady { model.showTray(.bottom) }
        model.setStack(items)
        for item in items {
            if let count = item.count { _ = model.stackModels[item.key]?.previewCounter(count) }
        }
        return model
    }
}

/// Rows of the panel canvas, cut to its bottom, on a document and on a dark editor.
struct PillTraySheet: View {
    struct Row: Identifiable {
        let id: String
        let caption: String
        var height: CGFloat = 110
        let make: @MainActor () -> PillModel
    }

    static let captionWidth: CGFloat = 220
    static let header: CGFloat = 44
    static let width: CGFloat = captionWidth + 2 * PillCanvasMetrics.size.width

    static func height(_ rows: [Row]) -> CGFloat {
        header + rows.reduce(0) { $0 + $1.height }
    }

    let title: String
    let rows: [Row]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(title).frame(width: Self.captionWidth, alignment: .leading)
                Text("On a document").frame(maxWidth: .infinity)
                Text("On a dark editor").frame(maxWidth: .infinity)
            }
            .font(.system(size: 11, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(.inkTertiary)
            .padding(.leading, 24)
            .frame(height: Self.header)

            ForEach(rows) { row in
                HStack(spacing: 0) {
                    Text(row.caption)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.inkSecondary)
                        .frame(width: Self.captionWidth - 24, alignment: .leading)
                        .padding(.leading, 24)
                    ForEach([false, true], id: \.self) { dark in
                        PillTraySheetCanvas(model: row.make())
                            .frame(width: PillCanvasMetrics.size.width, height: row.height)
                            .background(alignment: .top) { TraySheetPage(dark: dark) }
                        .clipped()
                    }
                }
                .frame(height: row.height)
                .overlay(alignment: .bottom) { Rectangle().fill(Color.stroke).frame(height: 1) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.bgCanvas)
        .environment(\.pillStaticRendering, true)
    }
}

/// The pill's canvas, and over it the field's, which is a window of its own in the app.
private struct PillTraySheetCanvas: View {
    @State var model: PillModel
    private let toasts = ToastCenter.preview([])

    var body: some View {
        ZStack(alignment: .bottom) {
            PillCanvasView(model: model, toasts: toasts)
            if model.field != nil { InstructionFieldCanvas(model: model, toasts: toasts) }
        }
    }
}

/// A page of text lines behind the pill: white in light, an editor's gray in dark.
private struct TraySheetPage: View {
    var dark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(0..<16, id: \.self) { i in
                Capsule()
                    .fill(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.075))
                    .frame(width: 400 * [0.82, 0.64, 0.9, 0.48, 0.76, 0.58, 0.86, 0.7][i % 8], height: 5)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(dark ? Color(nsColor: .hex(0x1E1E21)) : .white)
        .environment(\.colorScheme, dark ? .dark : .light)
    }
}
