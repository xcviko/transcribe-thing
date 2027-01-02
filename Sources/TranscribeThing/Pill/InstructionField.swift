import AppKit
import Observation
import SwiftUI

/// What's in Instruct's field for additional instructions: typed there, or dictated into it with the talk key. It goes
/// to Gemini beside what was said (`Write.prompt(selection:addition:)`). One per Instruct's dictation, from its recording
/// on to its job.
@MainActor @Observable
final class InstructionDraft {
    private(set) var text: String
    /// The cursor, or the selected part of the text, in UTF-16 as AppKit counts: what's dictated goes there.
    private(set) var selection: NSRange
    /// Bumped as the app itself puts text in: the field takes `text` and `selection` from here then.
    private(set) var insertions = 0

    init(text: String = "") {
        self.text = text
        selection = NSRange(location: (text as NSString).length, length: 0)
    }

    /// What goes with the request; nil with nothing in the field.
    var addition: String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The user typed, pasted or moved the cursor.
    func typed(_ text: String, selection: NSRange) {
        if self.text != text { self.text = text }
        if self.selection != selection { self.selection = selection }
    }

    /// Puts dictated (or pasted) text at the cursor, in place of what's selected, and the cursor after it.
    func insert(_ added: String) {
        let added = added.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !added.isEmpty else { return }
        let whole = text as NSString
        let start = min(selection.location, whole.length)
        let end = min(start + selection.length, whole.length)
        let before = whole.substring(to: start), after = whole.substring(from: end)
        let head = before + Self.joint(after: before, atEnd: after.allSatisfy(\.isWhitespace)) + added
        let tail = after.first.map { $0.isWhitespace || $0.isPunctuation } ?? true ? after : " " + after
        text = head + tail
        selection = NSRange(location: (head as NSString).length, length: 0)
        insertions += 1
    }

    /// What goes between the text before the cursor and a dictated addition: nothing after a space, a space after a
    /// sentence or in the middle of one, a period and a space after words with no end. After a link or an address, a new
    /// line: a period would read as a part of it.
    static func joint(after before: String, atEnd: Bool) -> String {
        guard let last = before.last, !last.isWhitespace else { return "" }
        guard atEnd, last.isLetter || last.isNumber || last == "/" else { return " " }
        let word = before.split(whereSeparator: \.isWhitespace).last ?? ""
        return word.contains("/") || word.contains("@") ? "\n" : ". "
    }
}

/// Instruct's field as the pill model has it while it's open (`PillModel.field`).
struct InstructionField: Equatable {
    enum Stage: Equatable {
        /// The dictation still records: typing and talking go on together, and only the X is there.
        case recording
        /// Nothing was sent: it waits for the check, more words, or the talk key.
        case waiting
        /// The talk key is down (or hands-free is on) again: what's said comes into the field.
        case listening
        /// What was said is being transcribed on its way into the field.
        case transcribing
    }

    var draft: InstructionDraft
    var stage: Stage
    /// The text selected for Instruct has been read. Until then the keyboard stays with the app it's selected in: a ⌘C
    /// there may be how it's read.
    var isReady = true

    static func == (a: InstructionField, b: InstructionField) -> Bool {
        a.draft === b.draft && a.stage == b.stage && a.isReady == b.isReady
    }

    /// The check can be pressed.
    var canConfirm: Bool { stage == .waiting }
    var showsConfirm: Bool { stage != .recording }

    /// The field takes the keyboard as it comes up, and back when the user turned to it again: they stopped talking, or
    /// the talk key started to dictate into it. Not when a dictated addition lands: they may be typing elsewhere by then.
    func takesKeyboard(after old: InstructionField?) -> Bool {
        guard isReady else { return false }
        guard let old, old.isReady, old.draft === draft else { return true }
        return stage != old.stage && (stage == .listening || old.stage == .recording)
    }

    /// `talkKey`: as the pill's tooltip names it ("fn").
    func placeholder(talkKey: String) -> String {
        switch stage {
        case .recording: "Additional instructions"
        case .waiting: "Type, or press \(talkKey) to dictate"
        case .listening: "Listening…"
        case .transcribing: "Transcribing…"
        }
    }
}

enum InstructionFieldMetrics {
    /// The hands-free pill's, its tray's and the gap between them: it stands over the two as they are while it's opened
    /// and after that (`PillCanvasView.fieldSpan`).
    static let width: CGFloat = PillMetrics.lockedSize.width + PillTrayMetrics.gap + PillTrayMetrics.width
    /// With one line in it it's as tall as the pill under it, its ends as round.
    static let cornerRadius: CGFloat = PillMetrics.maxHeight / 2
    static let inset: CGFloat = PillMetrics.buttonInset
    static let leading: CGFloat = 12
    static let buttonSize: CGFloat = 18
    static let buttonSpacing: CGFloat = 4
    static let textGap: CGFloat = 8
    static let fontSize: CGFloat = 12
    static let lineHeight: CGFloat = 16
    /// Above the first line and under the last, inside the text's own area.
    static let textInset: CGFloat = 1
    /// It grows to six lines, then scrolls.
    static let maxLines = 6

    static func textHeight(lines: CGFloat) -> CGFloat {
        max(1, min(CGFloat(maxLines), lines)) * lineHeight + 2 * textInset
    }
}

// MARK: - Canvas

/// What the field's window draws: the same canvas as the pill's (`PillCanvasView`), with only the field in it, over the
/// pill and the pills stacked above it.
struct InstructionFieldCanvas: View {
    let model: PillModel
    let toasts: ToastCenter
    var regions: PillHitRegions?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let canvas = PillCanvasView(model: model, toasts: toasts)
        let lift = canvas.fieldLift, span = canvas.fieldSpan
        ZStack(alignment: .bottom) {
            if let field = model.field {
                InstructionFieldView(model: model, field: field, width: span.width, regions: regions)
                    .id(ObjectIdentifier(field.draft))
                    .offset(x: span.offset)
                    // With the pill and its tray under it, should they grow (an hour in, the timer is wider).
                    .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: span)
                    .padding(.bottom, lift)
                    // With the pills under it: one more rises as an addition is dictated, and goes as it lands.
                    .animation(PillStackMetrics.animation(reduceMotion: reduceMotion), value: lift)
                    .transition(.asymmetric(insertion: appears, removal: .identity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.default, value: model.field == nil)
        .coordinateSpace(.named(PillCanvasMetrics.space))
    }

    /// Up out of the pill, as a toast. Leaving, it's gone at once: its window goes with it, for the keyboard.
    private var appears: AnyTransition {
        if reduceMotion { return .opacity.animation(.easeInOut(duration: 0.15)) }
        return .opacity.combined(with: .offset(y: 8)).combined(with: .scale(scale: 0.94, anchor: .bottom))
            .animation(.spring(duration: 0.28, bounce: 0.2))
    }
}

// MARK: - Field

/// Instruct's field for additional instructions, over the pill: the text, and beside it the X and, once the user has
/// stopped talking, the check that sends what was said and what's here in one request. While the dictation records the X
/// takes away the field alone; after that it cancels the instruction (Undo brings both back). Return is the check, Shift
/// Return a new line, Esc a step back (`DictationController.escPressed`).
struct InstructionFieldView: View {
    let model: PillModel
    let field: InstructionField
    var width: CGFloat = InstructionFieldMetrics.width
    var regions: PillHitRegions?

    @State private var textHeight = InstructionFieldMetrics.textHeight(lines: 1)
    /// Its own reports to the hit regions.
    @State private var holder = PillHitRegions.Holder()

    var body: some View {
        HStack(alignment: .bottom, spacing: InstructionFieldMetrics.buttonSpacing) {
            InstructionTextView(draft: field.draft, height: $textHeight,
                                onConfirm: { model.onFieldConfirm?() }, onEsc: { model.onFieldEsc?() })
                .frame(height: textHeight)
                .overlay(alignment: .topLeading) {
                    if field.draft.text.isEmpty {
                        Text(field.placeholder(talkKey: model.shortcutHint))
                            .font(.system(size: InstructionFieldMetrics.fontSize))
                            .foregroundStyle(.white.opacity(0.42))
                            .lineLimit(1)
                            .frame(height: InstructionFieldMetrics.lineHeight)
                            .padding(.top, InstructionFieldMetrics.textInset)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.trailing, InstructionFieldMetrics.textGap - InstructionFieldMetrics.buttonSpacing)
            InstructionFieldButton(isConfirm: false, help: closeHelp) { model.onFieldClose?() }
            if field.showsConfirm {
                InstructionFieldButton(isConfirm: true, help: "Send to Gemini") { model.onFieldConfirm?() }
                    .disabled(!field.canConfirm)
            }
        }
        .padding(.leading, InstructionFieldMetrics.leading)
        .padding([.top, .bottom, .trailing], InstructionFieldMetrics.inset)
        .frame(width: width)
        .background {
            let shape = RoundedRectangle(cornerRadius: InstructionFieldMetrics.cornerRadius, style: .continuous)
            // No see-through, unlike the pill: the words under it would show between the ones typed here.
            shape.fill(Color(nsColor: Palette.pillFill.withAlphaComponent(1)))
                .overlay { shape.ring(1).fill(PillPalette.hairline, style: FillStyle(eoFill: true)) }
                .shadow(color: .black.opacity(0.26), radius: 10, x: 0, y: 5)
        }
        .environment(\.colorScheme, .dark)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(PillCanvasMetrics.space)) } action: { rect in
            regions?.setField(rect, by: holder)
            if model.fieldHeight != rect.height { model.fieldHeight = rect.height }
        }
        .onDisappear { regions?.setField(nil, by: holder) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Additional instructions")
    }

    private var closeHelp: String {
        switch field.stage {
        case .recording: "Close the field"
        case .waiting: "Cancel the instruction"
        case .listening, .transcribing: "Cancel this dictation"
        }
    }
}

/// The field's X and check, as hands-free's.
private struct InstructionFieldButton: View {
    let isConfirm: Bool
    let help: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(isConfirm ? PillPalette.finish : .white.opacity(hovered ? 0.34 : 0.24))
                    .brightness(isConfirm && hovered ? 0.04 : 0)
                Image(systemName: isConfirm ? "checkmark" : "xmark")
                    .font(.system(size: isConfirm ? 8 : 7.5, weight: .bold))
                    .foregroundStyle(isConfirm ? .black : .white)
            }
            .frame(width: InstructionFieldMetrics.buttonSize, height: InstructionFieldMetrics.buttonSize)
            .opacity(isEnabled ? 1 : 0.35)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 && isEnabled }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityLabel(help)
    }
}

// MARK: - Text

/// The field's text: AppKit's, for a cursor the app can write at, Return that sends, and a height that follows the lines.
private struct InstructionTextView: NSViewRepresentable {
    let draft: InstructionDraft
    @Binding var height: CGFloat
    let onConfirm: () -> Void
    let onEsc: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let text = InstructionNSTextView(usingTextLayoutManager: false)
        text.delegate = context.coordinator
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = true
        text.drawsBackground = false
        // Links, names and code go as they were typed.
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.smartInsertDeleteEnabled = false
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = InstructionFieldMetrics.lineHeight
        style.maximumLineHeight = InstructionFieldMetrics.lineHeight
        let font = NSFont.systemFont(ofSize: InstructionFieldMetrics.fontSize)
        text.font = font
        text.textColor = .white
        text.defaultParagraphStyle = style
        // The line is taller than the font's own: its words sit in the middle of it, not at its bottom.
        let natural = NSLayoutManager().defaultLineHeight(for: font)
        text.typingAttributes = [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: style,
                                 .baselineOffset: (InstructionFieldMetrics.lineHeight - natural) / 2]
        text.insertionPointColor = .white
        text.selectedTextAttributes = [.backgroundColor: NSColor.white.withAlphaComponent(0.28)]
        text.textContainerInset = NSSize(width: 0, height: InstructionFieldMetrics.textInset)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.setAccessibilityLabel("Additional instructions")

        let scroll = InstructionScrollView()
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // Only past the last line it grows to (`measure`): a line more is there a moment before the field has grown for
        // it, and the scroller flashed in that moment.
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .light
        scroll.verticalScrollElasticity = .none
        scroll.appearance = NSAppearance(named: .darkAqua)
        context.coordinator.attach(text)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        // Read here, so an insertion brings the view here again.
        _ = draft.insertions
        context.coordinator.takeInsertions()
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: InstructionTextView
        private weak var text: InstructionNSTextView?
        private var insertions = -1

        init(_ parent: InstructionTextView) { self.parent = parent }

        func attach(_ text: InstructionNSTextView) {
            self.text = text
            text.onResize = { [weak self] in self?.measure() }
            takeInsertions()
        }

        /// The app put text into the draft: the view takes it, with the cursor after it in sight.
        func takeInsertions() {
            guard let text, insertions != parent.draft.insertions else { return }
            insertions = parent.draft.insertions
            let selection = parent.draft.selection
            if text.string != parent.draft.text {
                let whole = NSRange(location: 0, length: (text.string as NSString).length)
                // As an edit of the user's own, so ⌘Z takes a dictated addition back.
                text.isTakingInsertion = true
                text.insertText(parent.draft.text, replacementRange: whole)
                text.isTakingInsertion = false
            }
            text.setSelectedRange(selection)
            measure()
            text.scrollRangeToVisible(selection)
        }

        func textDidChange(_ notification: Notification) {
            guard let text, !text.isTakingInsertion else { return }
            parent.draft.typed(text.string, selection: text.selectedRange())
            measure()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text, !text.isTakingInsertion, text.string == parent.draft.text else { return }
            parent.draft.typed(text.string, selection: text.selectedRange())
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if text?.keyModifiers.isDisjoint(with: [.shift, .option]) == false {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.onConfirm()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEsc()
                return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                // No tabs in an instruction, and nowhere else to go.
                return true
            default:
                return false
            }
        }

        /// As tall as its lines, up to `InstructionFieldMetrics.maxLines`.
        private func measure() {
            guard let text, let layout = text.layoutManager, let container = text.textContainer,
                  container.size.width > 0 else { return }
            layout.ensureLayout(for: container)
            // `usedRect` counts the empty line after a line break too.
            let lines = (layout.usedRect(for: container).height / InstructionFieldMetrics.lineHeight).rounded()
            let height = InstructionFieldMetrics.textHeight(lines: lines)
            let scrolls = lines > CGFloat(InstructionFieldMetrics.maxLines)
            if let scroll = text.enclosingScrollView, scroll.hasVerticalScroller != scrolls {
                scroll.hasVerticalScroller = scrolls
                scroll.verticalScroller?.controlSize = .mini
            }
            guard height != parent.height else { return }
            // Laying out may be what brought it here: the height changes on the next turn then.
            Task { @MainActor [weak self] in
                guard let self, self.parent.height != height else { return }
                self.parent.height = height
                // Once it has grown, the cursor's line is in sight again.
                Task { @MainActor [weak self] in
                    guard let text = self?.text else { return }
                    text.scrollRangeToVisible(text.selectedRange())
                }
            }
        }
    }
}

/// The thin scroller that fades, also with a mouse plugged in: the system would put its wide one there, which takes its
/// width from the text.
final class InstructionScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

final class InstructionNSTextView: NSTextView {
    var onResize: (() -> Void)?
    /// Text the app puts in itself is on its way in: it isn't typing.
    var isTakingInsertion = false
    /// What's held with the key being typed: Shift Return is a new line.
    private(set) var keyModifiers: NSEvent.ModifierFlags = []
    private var laidOutWidth: CGFloat = 0

    /// The keyboard is its own as soon as its window has it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width != laidOutWidth else { return }
        laidOutWidth = newSize.width
        onResize?()
    }

    override func keyDown(with event: NSEvent) {
        keyModifiers = event.modifierFlags
        defer { keyModifiers = [] }
        super.keyDown(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// ⌘V and the rest of Edit's keys: the app isn't the active one while its field is typed in, so they don't wait for
    /// its menu. By the letter, or by the key where the layout's letters aren't Latin (Russian).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection([.command, .option, .control]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let letter = typed.allSatisfy(\.isASCII) && !typed.isEmpty ? typed : Self.latinLetters[event.keyCode] ?? ""
        switch letter {
        case "v": pasteAsPlainText(nil)
        case "c": copy(nil)
        case "x": cut(nil)
        case "a": selectAll(nil)
        case "z":
            if event.modifierFlags.contains(.shift) { undoManager?.redo() } else { undoManager?.undo() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    private static let latinLetters: [UInt16: String] = [0: "a", 6: "z", 7: "x", 8: "c", 9: "v"]
}
