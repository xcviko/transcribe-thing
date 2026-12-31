import Foundation

/// Text selected in another app being polished (fn P) or translated (fn T) by Gemini, for a dictation on GigaAM that
/// gave way to it: which model writes it, how far its answer has streamed, and whether it still counts. Its message
/// comes up on a card (`DictationController.rewrittenCard`).
@MainActor
final class SelectionRewrite {
    let translates: Bool
    let model: PolishSelectionModel
    let estimate: TokenEstimate
    /// How many words were selected: the chip over the pill says it while Gemini rewrites them.
    var words = 0
    /// The count the pill shows while it writes.
    var count: PillTokenCount?
    var task: Task<Void, Never>?
    /// Gemini still writes it.
    private(set) var isRunning = true
    /// Esc, or a newer one: an answer that comes after is dropped.
    private(set) var isSettled = false

    init(translates: Bool, model: PolishSelectionModel, estimate: TokenEstimate) {
        self.translates = translates
        self.model = model
        self.estimate = estimate
    }

    /// The version its answer is in History: a selection polished, or translated.
    var kind: TranscriptVersionKind { translates ? .selectionTranslation(model) : .selection(model) }

    func finish() { isRunning = false }

    func settle() {
        isRunning = false
        isSettled = true
        task?.cancel()
    }
}
