import SwiftUI

/// The pill's tray and the stacked pills, in the real panel canvas (`--snapshots <dir> --only pill-tray`, `pill-stack`):
/// each row on a document (light) and on a dark editor, the canvas cut to its bottom.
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
        ]
    }

    // MARK: Rows

    @MainActor static var recordingRows: [PillTraySheet.Row] {
        [
            .init(id: "rec-off", caption: "Push-to-talk · Gemini · all off · pointer on Polish") {
                recording(.listening, hovering: .polish)
            },
            .init(id: "rec-polish", caption: "Polish on") { recording(.listening, polishes: true) },
            .init(id: "rec-wand-menu", caption: "Pointer on Polish a moment: its menu") {
                recording(.listening, hovering: .polish)
            },
            .init(id: "rec-instructed", caption: "Polish with instruction on · pointer on its row") {
                recording(.listening, polishes: true, instructed: true, hovering: .polishInstructed)
            },
            .init(id: "rec-write", caption: "Write on · pointer on it") {
                recording(.listening, writes: true, hovering: .write)
            },
            .init(id: "rec-translate", caption: "Translate on") { recording(.listening, translates: true) },
            .init(id: "rec-send", caption: "Send on · pointer on it") {
                recording(.listening, sends: true, hovering: .send)
            },
            .init(id: "rec-all", caption: "Hands-free · all three on") {
                recording(.locked, polishes: true, translates: true, sends: true)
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
            .init(id: "proc-gigaam", caption: "GigaAM · Polish and Translate dimmed") {
                processing(choice: .gigaam, rewrites: false, hovering: .send)
            },
            .init(id: "proc-ready", caption: "GigaAM · ready, waits its turn · pointer on Paste now") {
                processing(choice: .gigaam, rewrites: false, ready: true, hovering: .pasteNow)
            },
            .init(id: "proc-held", caption: "Clicked away · Send dimmed") {
                processing(choice: .gemini, held: true, hovering: .polish)
            },
            .init(id: "proc-held-send", caption: "Send was on, clicked away · the tray stays, Send dimmed") {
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
                let items = [item(.gemini, translates: true), item(.gemini)]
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

    // MARK: Models

    @MainActor private static func recording(_ phase: PillPhase, choice: ModelChoice = .gemini, polishes: Bool = false,
                                             instructed: Bool = false, writes: Bool = false,
                                             translates: Bool = false, sends: Bool = false, open: Bool = true,
                                             hovering tooltip: PillToggle? = nil) -> PillModel {
        let model = PillModel.preview(phase: phase, level: 0.6)
        model.sessionModel = choice
        model.polishes = polishes && choice.isGemini
        model.translates = translates && choice.isGemini
        model.sends = sends
        model.tray = PillTrayState(dictation: .recording, polishes: model.polishes,
                                   polishInstructed: model.polishes && instructed, writes: writes && choice.isGemini,
                                   translates: model.translates, sends: sends, keys: Self.keys)
        if open { model.showTray(.bottom, hovering: tooltip.map { PillTrayButton(owner: .bottom, toggle: $0) }) }
        return model
    }

    /// The defaults' shortcuts, over a hovered button of the bottom tray.
    static let keys: [PillToggle: String] = [.send: "fn ↩", .polish: "fn P", .translate: "fn T", .write: "fn W"]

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
                                   rewrites: rewrites && choice.isGemini, canSend: !held, isHeld: held,
                                   holdsSend: sends && held, canPasteNow: ready && !held, keys: Self.keys,
                                   isAimed: aimed)
        if let count { _ = model.previewCounter(count) }
        if open { model.showTray(.bottom, hovering: tooltip.map { PillTrayButton(owner: .bottom, toggle: $0) }) }
        return model
    }

    private static func item(_ choice: ModelChoice, polishes: Bool = false, translates: Bool = false,
                             sends: Bool = false, held: Bool = false, ready: Bool = false,
                             count: PillTokenCount? = nil) -> PillStackItem {
        let key = UUID()
        return PillStackItem(key: key, choice: choice,
                             tray: PillTrayState(dictation: .processing(key), polishes: polishes,
                                                 translates: translates, sends: sends && !held,
                                                 rewrites: choice.isGemini, canSend: !held, isHeld: held,
                                                 holdsSend: sends && held, canPasteNow: ready && !held),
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
                        PillCanvasView(model: row.make(), toasts: .preview([]))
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
