import AppKit
import Observation

/// State the pill draws. The dictation controller writes `phase`; the pill view reads `visiblePhase`,
/// which follows `phase` but keeps the error flourish on screen for its minimum time.
@MainActor @Observable
final class PillModel {
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored let levelMeter: LevelMeter

    /// Requested phase. `.rest` and `.hidden` both mean "idle": the resting capsule in Always mode, nothing otherwise.
    /// `.error` is transient: after its flourish the model returns to `.rest` (or to a `.processing` requested
    /// meanwhile) by itself.
    var phase: PillPhase = .rest {
        didSet { if phase != oldValue { phaseDidChange() } }
    }

    /// What is on screen right now.
    private(set) var visiblePhase: PillPhase = .rest
    /// The recording phase that preceded `.processing`: after hands-free the dots start where its bars stood.
    private(set) var processingOrigin: PillPhase = .listening

    /// Pointer over the pill (plus its 12 pt hover margin). Written by the controller with enter/exit delays.
    var isHovering = false
    /// "Hold fn to dictate" tooltip: after 350 ms of hover over the resting pill.
    private(set) var showsTooltip = false
    /// Hands-free button under the pointer, for hover styling and its tooltip.
    private(set) var hoveredControl: PillControl?
    /// The tooltips over hands-free's buttons, and over the player's.
    @ObservationIgnored let controlTooltips = PillTooltips<PillControl>()
    @ObservationIgnored let readerTooltips = PillTooltips<ReaderCommand>()

    /// When the recording started: the hands-free timer counts from it.
    var recordingStartedAt: Date? {
        didSet {
            if recordingStartedAt == nil, recordingPausedAt != nil { recordingPausedAt = nil }
            if recordingStartedAt != oldValue { scheduleHours() }
        }
    }
    /// Hands-free is paused, since then (the pill's Pause): the timer and the bars stand still. Set by the controller.
    var recordingPausedAt: Date? {
        didSet { if recordingPausedAt != oldValue { scheduleHours() } }
    }
    var isRecordingPaused: Bool { recordingPausedAt != nil }
    /// The recording has run past an hour: the hands-free timer reads "1:02:03", and the capsule widens once to fit
    /// it (`PillMetrics.lockedHoursSize`).
    private(set) var showsHours = false
    /// How many tokens the model of the processing pill's dictation is thinking or writing right now, as far as its
    /// stream tells (`TokenEstimate`). Set by the controller; nil for GigaAM, and until the first streamed character.
    var tokenCount: PillTokenCount? {
        didSet { if tokenCount != oldValue { updateCounter() } }
    }
    /// The processing pill shows `tokenCount` in place of its dots. Only once a count has been there for
    /// `timing.counterDelay`, so a quick answer (Gemini on a short dictation) never flashes a number; then until
    /// the count goes or the pill stops processing.
    private(set) var showsCounter = false
    /// Dictations whose count has been shown, on this pill or a stacked one: the count stays when its dictation moves
    /// up onto the stack (the next one starts recording) or comes back down, instead of waiting out
    /// `timing.counterDelay` again with the wave in its place.
    @ObservationIgnored private var countedKeys: Set<UUID> = []

    /// The dictation's model from key-down until its text lands, set by the controller; nil at rest. The pill's
    /// tint shows it throughout (`PillPalette.accent`, in the color Models gives it, whichever model is main); the
    /// chip only now and then (`showsChip`). With the dictation over, its chip goes with it: the next dictation never
    /// starts under the last one's chip (Esc in hands-free on Gemini, then fn on GigaAM).
    var sessionModel: ModelChoice? {
        didSet { if sessionModel == nil, oldValue != nil { endChipFlash() } }
    }
    /// Selected text the dictation works on, counted in the chip's place over the pill (`PillSelectionChip`).
    /// Set by the controller.
    var selectionChip: PillSelectionChip?
    /// Read Aloud is reading (fn S): with no dictation on the pill, the pill is its player (`ReaderPill`).
    var reader: ReaderPillState? {
        didSet {
            guard let reader, oldValue.map(ReaderWait.init) != ReaderWait(reader) else { return }
            readerWaitSince = Date()
        }
    }
    /// Since when it waits for what it waits for: `ReaderLines` go on from it wherever they're drawn.
    @ObservationIgnored private(set) var readerWaitSince = Date()
    /// The player's buttons beside it: through `pressReader`.
    @ObservationIgnored var onReaderCommand: ((ReaderCommand) -> Void)?
    /// The pointer pressed on the player's bars, dragged along them, let go (`PillController`).
    @ObservationIgnored var onReaderScrub: ((ReaderScrub) -> Void)?
    /// The pointer came onto the player or left it: one read to the end stays while it's there.
    @ObservationIgnored var onReaderPointer: ((Bool) -> Void)?
    @ObservationIgnored private var lastReaderPress: (command: ReaderCommand, byController: Bool, at: TimeInterval)?

    /// A player's button clicked. The controller answers the click as the mouse goes down, and the SwiftUI button
    /// may answer the same click as it comes up: the second of the two is dropped, as for the tray (`pressTray`), or
    /// Pause, Summary and Voice would flip twice and seem to do nothing.
    func pressReader(_ command: ReaderCommand, byController: Bool,
                     now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let last = lastReaderPress, last.byController != byController, last.command == command,
           now - last.at < Self.clickEcho {
            lastReaderPress = nil
            return
        }
        lastReaderPress = (command, byController, now)
        onReaderCommand?(command)
    }
    /// The pointer is on the player or its buttons: they're out.
    private(set) var isPointerOverReader = false

    /// The player takes the pill's place once the voice has come (before that the pill waits for it as for a
    /// dictation's text) and no dictation is on the pill. In Never too: the reading was asked for, and it's the way to
    /// stop it.
    var showsReader: Bool { reader.map { !$0.waitsOnPill } == true && visiblePhase.isIdle }
    /// The white edge of the pill while it waits for Read Aloud (`ReaderEdgeLine`); nil: its own edge. Set by the
    /// controller.
    var readerEdge: ReaderEdge?

    /// The pill itself waits for Read Aloud's voice: no dictation is on it. Set by the controller.
    var readerIsOnPill = false {
        didSet {
            guard readerIsOnPill != oldValue else { return }
            readerCameFromPill = oldValue && showsReader
        }
    }
    /// The voice came while the pill waited for it: the player is that very pill, grown (`ReaderPill.arrived`), which is
    /// gone in the same frame. Until the next dictation has the pill.
    private(set) var readerCameFromPill = false
    var readerReplacesPill: Bool { showsReader && readerCameFromPill }
    /// What it waits for, while it does: the pill shows lines of text instead of a dictation's wave.
    var readerWait: ReaderWait? { readerIsOnPill ? reader.map(ReaderWait.init) : nil }
    /// A dictation took the pill while Read Aloud reads or waits for its voice: the reading steps back above it, small
    /// and dim as a stacked pill, and comes back down once the pill is free.
    var readerIsBehind: Bool { reader != nil && isPresented && !visiblePhase.isIdle && !readerIsOnPill }
    /// The player is drawn, in the pill's place or behind a dictation.
    var showsReaderPill: Bool { showsReader || readerIsBehind }
    /// Behind a dictation the player is small and dim until the pointer comes onto it; then it's the whole player.
    var isReaderCompact: Bool { readerIsBehind && !isPointerOverReader && reader?.isScrubbing != true }

    /// The player's button under the pointer: a faint disc under it.
    private(set) var hoveredReaderButton: ReaderCommand?

    func setPointerOverReader(_ over: Bool, button: ReaderCommand?) {
        if isPointerOverReader != over {
            isPointerOverReader = over
            onReaderPointer?(over)
        }
        let button = over ? button : nil
        if hoveredReaderButton != button { hoveredReaderButton = button }
        if over { readerTooltips.hover(button, timing: timing) } else { readerTooltips.clear() }
    }

    /// The dictation on screen is polished (`Polish`): the wand sits left of its bars, then of its wave.
    var polishes = false
    /// The dictation on screen is sent (`Send`): the paper plane sits right of its bars, then of its wave, as the wand
    /// sits left of them (both, with Polish on too).
    var sends = false
    /// The dictation on screen won't be pasted: the user clicked away while it was processed (General → Pasting's
    /// "Hold the paste after a click"), and its text will come up on a card. The processing pill's outline is dashed,
    /// and stays so as the pill leaves with it.
    var holdsPaste = false
    /// The dictation on screen is Instruct's, whose text comes up on a card and is never pasted by itself: the outline is
    /// dashed from the moment Instruct comes on, while it records as while it's written. Unlike `holdsPaste` there's no
    /// click to take back: the pill isn't dimmed, and a click on it does nothing.
    var isNeverPasted = false
    /// The dictation on screen has its text, and it waits for an older one's to be pasted first: the processing pill
    /// shows a check and "ready" in place of its wave or its count, so it never looks like it's still being written.
    var isReady = false
    /// Instruct's recording is over and nothing was sent: it waits for the check in its field (`field`). The processing
    /// pill says so, with how long it was recorded ("0:14").
    var waitingLength: String?
    /// This model draws a pill stacked above the bottom one (`stackModels`), which has no buttons of its own.
    private(set) var isStacked = false
    /// The talk key went down over the dictation on screen and recorded nothing (an aimed press, `.processing` only):
    /// its key ("fn"), and the pill says how to record, "fn again to dictate", in place of its wave, count or "ready",
    /// until a key of the press goes to the dictation or the second press's window has passed. nil the rest of the time.
    var secondPressKey: String?
    /// Bumped on every switch of the dictation's model, back to the main model too, so the chip names the new one
    /// for a moment.
    var engineChipPulse = 0 {
        didSet { if engineChipPulse != oldValue { flashChip() } }
    }
    /// The chip after a switch, for `timing.chipHold`; a switch meanwhile starts it over.
    private(set) var isChipFlashing = false
    /// The Switch model discovery hint next to a long push-to-talk hold (its first few times).
    var showsTabHint = false
    /// A word over the pill about a key that did nothing where it was pressed ("Polish works on Gemini only"), for
    /// `timing.keyHintHold`. It takes the chip's place.
    private(set) var keyHint: String?
    /// The glyph before it: what the key is for.
    private(set) var keyHintSymbol = ""

    /// Instruct's field for additional instructions, over the pill while it's open (`InstructionFieldView`). Set by the
    /// controller; what's in it is its draft's.
    var field: InstructionField? {
        didSet {
            guard field != oldValue else { return }
            // Nothing lights up under the field, and no card comes over it.
            if field != nil, oldValue == nil { clearTrayHint() }
            if field == nil, fieldHeight != 0 { fieldHeight = 0 }
            onFieldChange?(oldValue)
        }
    }
    /// How tall the field is drawn: what toasts over it make room for.
    var fieldHeight: CGFloat = 0
    /// The keyboard goes to the field: its window is the key one.
    var isFieldFocused = false {
        didSet { if isFieldFocused != oldValue { onFieldFocus?(isFieldFocused) } }
    }
    /// The field opened, went or changed, in the same turn: its window comes and goes with it (`PillController`).
    @ObservationIgnored var onFieldChange: ((InstructionField?) -> Void)?
    @ObservationIgnored var onFieldFocus: ((Bool) -> Void)?
    /// The field's check, or Return in it.
    @ObservationIgnored var onFieldConfirm: (() -> Void)?
    /// The field's X, or Esc in it.
    @ObservationIgnored var onFieldClose: (() -> Void)?
    /// Esc with the keyboard in the field, where the app's own Esc didn't take it first.
    @ObservationIgnored var onFieldEsc: (() -> Void)?

    /// Key-chip text for the tooltip, from `settings.shortcuts[.pushToTalk]`.
    var shortcutHint: String = "fn"
    /// Set before an error flash to say it in words inside the capsule ("No speech detected") instead of the
    /// glyph and the shake. Cleared when the flash settles.
    var errorMessage: String?
    /// The model of the dictation the error flash is about: "No speech detected" wears its ring, as the dictation
    /// did. Gone with the flash.
    var errorModel: ModelChoice?
    /// Increment to shake. Shaking an idle or processing pill turns it into a brief error flash
    /// so the feedback is visible even when the pill would otherwise be hidden.
    var shakeTrigger = 0 {
        didSet { if shakeTrigger != oldValue { shakeRequested() } }
    }
    /// Drives the keyframe shake (explicit shakes plus every entry into `.error`).
    private(set) var shakeCount = 0

    /// The tray beside the pill (`PillTray`): its dictation, and its buttons' state. nil when the pill shows no dictation
    /// (at rest, the error flash), so no tray opens. Set by the controller.
    var tray: PillTrayState?
    /// Older dictations still on their way, each on a pill of its own stacked above this one, the nearest first
    /// (`PillStack`). Set by the controller with `setStack`.
    private(set) var stack: [PillStackItem] = []
    /// The stacked pills' own models, by dictation key: each draws its pill as this one draws the bottom pill.
    @ObservationIgnored private(set) var stackModels: [UUID: PillModel] = [:]
    /// The bottom pill's dictation came down off the stack: the one on the bottom pill (the newest on its way, or the
    /// recording) was canceled, and the next one took its place. Its stacked pill slides down onto the bottom pill as
    /// it goes (`PillStack`), and the bottom pill comes in under it, once per `descentCount`.
    private(set) var descentKey: UUID?
    private(set) var descentCount = 0
    /// The dictation the bottom pill showed at the last `setStack`.
    @ObservationIgnored private var stackBottomKey: UUID?
    /// The pill whose tray is open: the pointer is over it or its tray, or left them a moment ago.
    private(set) var openTray: PillTrayOwner? {
        // A count held back while the pointer was on the pill or its tray (`updateCounter`) can come now.
        didSet { if openTray != oldValue, oldValue == .bottom { updateCounter() } }
    }
    /// The tray button under the pointer, and the one whose shortcut shows over it (`PillTrayState.keys`), after
    /// `timing.controlTooltipDelay` on it.
    private(set) var hoveredTrayButton: PillTrayButton?
    /// The button whose card's "i" the pointer is on: what the button does is up over the card (`PillTrayInfo`).
    private(set) var hoveredTrayInfo: PillTrayButton?
    private(set) var trayHint: PillTrayButton?
    /// The hint came straight over from the button next to it, which had one up: it's there at once, with no fade, and
    /// the other's goes at once too, as macOS tooltips do.
    private(set) var trayHintCarriesOver = false

    /// Resolved by `PillController` from the pill mode. Standalone previews keep `true`.
    var isPresented = true
    /// False in Never mode. Toasts follow `isPresented`: with no pill on screen they sit in its slot.
    var isPillAllowed = true
    /// Post-onboarding hello: the pill blooms with its tooltip for a few seconds, whatever the mode.
    private(set) var isHelloActive = false

    @ObservationIgnored var onClick: (() -> Void)?
    @ObservationIgnored var onStop: (() -> Void)?
    /// The pill's X: the recording's, or that of an instruction that waits for its check.
    @ObservationIgnored var onCancel: (() -> Void)?
    /// Continue on an instruction that waits for its check: it records on.
    @ObservationIgnored var onContinue: (() -> Void)?
    /// Hands-free's Pause, and the same button again to record on.
    @ObservationIgnored var onPause: (() -> Void)?
    /// A tray button was clicked: Send, Polish or Instruct for that pill's dictation. Pressed through `pressTray`.
    @ObservationIgnored var onToggle: ((PillToggle, PillDictation) -> Void)?
    /// The last tray press, and whether the controller answered it (`pressTray`).
    @ObservationIgnored private var lastTrayPress: (toggle: PillToggle, dictation: PillDictation, byController: Bool,
                                                    at: TimeInterval)?
    /// How long after one way of answering a click the other one's press of the same button is that same click.
    nonisolated static let clickEcho: TimeInterval = 1.5
    /// A stacked pill was clicked (a dashed one takes its click away back), by its dictation's key.
    @ObservationIgnored var onStackClick: ((UUID) -> Void)?
    @ObservationIgnored var contextMenuProvider: (() -> NSMenu)?
    /// The hands-free model chip was clicked: the controller opens the model menu under it.
    @ObservationIgnored var onEngineChipClick: (() -> Void)?
    /// A choice picked from that menu, for the dictation being recorded.
    @ObservationIgnored var onSelectModel: ((ModelChoice) -> Void)?
    /// Why a model of that menu can't take the dictation now ("Needs key", "Not downloaded"), shown beside it
    /// disabled; nil when it can. Set by the controller.
    @ObservationIgnored var unavailableReason: ((ModelChoice) -> String?)?
    /// Called as soon as `visiblePhase` changes, in the same turn (observation only reports it on the next one),
    /// so the panel can be on screen before whatever the caller does next, such as opening the mic.
    @ObservationIgnored var onVisiblePhaseChange: (() -> Void)?

    /// Durations of the automatic transitions; tests shorten them.
    @ObservationIgnored var timing = PillTiming()
    /// Previews render one phase forever; live models settle an error back to rest.
    @ObservationIgnored var autoSettles = true

    @ObservationIgnored private var holdUntil: Date?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var hoursTask: Task<Void, Never>?
    @ObservationIgnored private var counterTask: Task<Void, Never>?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var tooltipTask: Task<Void, Never>?
    @ObservationIgnored private var helloTask: Task<Void, Never>?
    @ObservationIgnored private var chipTask: Task<Void, Never>?
    @ObservationIgnored private var keyHintTask: Task<Void, Never>?
    @ObservationIgnored private var trayTask: Task<Void, Never>?
    @ObservationIgnored private var trayHintTask: Task<Void, Never>?
    /// The card that's out waits for the pointer on its way up to it (`holdTrayHint`).
    @ObservationIgnored private var isTrayHintHeld = false
    @ObservationIgnored private var trayPointer: PillTrayOwner?
    @ObservationIgnored private var pointerInside = false

    /// A tray button pressed: by the controller, which answers the click itself (`PillController.clickTrayButton`), or
    /// by the Button's own action (VoiceOver, or SwiftUI seeing the click too). SwiftUI sometimes does see a click the
    /// controller already answered: the same button pressed the other way within `clickEcho` is that one click, and
    /// would turn Send (or Polish) straight back. Two clicks answered the same way are two clicks.
    func pressTray(_ toggle: PillToggle, on dictation: PillDictation, byController: Bool,
                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let last = lastTrayPress, last.byController != byController, last.toggle == toggle,
           last.dictation == dictation, now - last.at < Self.clickEcho {
            lastTrayPress = nil
            return
        }
        lastTrayPress = (toggle, dictation, byController, now)
        onToggle?(toggle, dictation)
    }

    init(settings: AppSettings, levelMeter: LevelMeter) {
        self.settings = settings
        self.levelMeter = levelMeter
        self.shortcutHint = settings.shortcuts[.pushToTalk]?.compactDescription ?? "fn"
    }

    /// A model frozen in one phase, for snapshots and illustrations (onboarding).
    static func preview(phase: PillPhase, level: Float = 0.55, isHovering: Bool = false,
                        recordingFor elapsed: TimeInterval? = nil, levelMeter: LevelMeter? = nil) -> PillModel {
        let model = PillModel(settings: .inMemory(), levelMeter: levelMeter ?? .preview(level: level))
        model.autoSettles = false
        model.phase = phase
        if phase.isRecording { model.recordingStartedAt = Date().addingTimeInterval(-(elapsed ?? 14)) }
        model.isHovering = isHovering
        return model
    }

    /// Snapshots: processing whose model has been streaming long enough to show its count.
    func previewCounter(_ count: PillTokenCount) -> PillModel {
        tokenCount = count
        showsCounter = visiblePhase == .processing
        return self
    }

    // MARK: Phase

    private func phaseDidChange() {
        let target = phase
        let now = Date()
        // A new idle (or processing: the next dictation is still queued) request must not cut the error
        // flash short. A new recording does.
        if target.isIdle || target == .processing, visiblePhase == .error,
           let holdUntil, holdUntil > now, autoSettles {
            scheduleSettle(at: holdUntil)
            return
        }
        apply(target, now: now)
    }

    private func apply(_ target: PillPhase, now: Date) {
        settleTask?.cancel()
        settleTask = nil
        let previous = visiblePhase
        if target == .processing, previous.isRecording { processingOrigin = previous }
        if target == .processing, !previous.isRecording, previous != .processing { processingOrigin = .listening }
        if target.isRecording, !previous.isRecording {
            // The controller usually stamps the start itself; a missing or stale stamp means it didn't.
            if recordingStartedAt.map({ now.timeIntervalSince($0) > 3 }) ?? true { recordingStartedAt = now }
        } else if !target.isRecording, previous.isRecording {
            recordingStartedAt = nil
        }
        if target == .error, previous != .error, errorMessage == nil { shakeCount &+= 1 }
        if target != .error {
            errorMessage = nil
            errorModel = nil
        }
        // The word about a key belongs to the dictation it was pressed in.
        if !target.isRecording { clearKeyHint() }
        visiblePhase = target
        if !target.isIdle { showsTooltip = false }
        if !target.isIdle, readerCameFromPill { readerCameFromPill = false }
        if !target.isRecording { clearHoveredControl() }

        updateCounter()

        if target == .error {
            holdUntil = now.addingTimeInterval(timing.errorHold)
            if autoSettles { scheduleSettle(at: holdUntil!) }
        } else {
            holdUntil = nil
        }
        scheduleHours()
        if target != previous { onVisiblePhaseChange?() }
    }

    private func scheduleSettle(at date: Date) {
        settleTask?.cancel()
        let delay = max(0, date.timeIntervalSinceNow)
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.settle()
        }
    }

    private func settle() {
        settleTask = nil
        holdUntil = nil
        if phase == .error {
            phase = .rest   // didSet applies it: the hold is over
        } else {
            apply(phase, now: Date())
        }
    }

    private func shakeRequested() {
        switch visiblePhase {
        case .listening, .locked, .error:
            // A worded flash ("No speech detected") holds on without the shake.
            if !(visiblePhase == .error && errorMessage != nil) { shakeCount &+= 1 }
            if visiblePhase == .error, autoSettles {
                holdUntil = Date().addingTimeInterval(timing.errorHold)
                scheduleSettle(at: holdUntil!)
            }
        case .rest, .hidden, .processing:
            phase = .error
        }
    }

    // MARK: Counter

    /// Arms `showsCounter` when a count is there while processing, and drops it (with the wait) when the count goes
    /// or the pill leaves processing.
    private func updateCounter() {
        guard visiblePhase == .processing, tokenCount != nil else {
            counterTask?.cancel()
            counterTask = nil
            if showsCounter { showsCounter = false }
            return
        }
        if let key = counterKey, countedKeys.contains(key) {
            counterTask?.cancel()
            counterTask = nil
            if !showsCounter { showsCounter = true }
            return
        }
        guard !showsCounter, counterTask == nil, autoSettles else { return }
        counterTask = delayed(timing.counterDelay) { model in
            model.counterTask = nil
            // The count's wider pill would slide the tray's buttons from under the pointer: the wave stays until the
            // tray closes.
            guard model.visiblePhase == .processing, model.tokenCount != nil, model.openTray != .bottom else { return }
            model.showsCounter = true
            if let key = model.counterKey { model.countedKeys.insert(key) }
        }
    }

    /// The dictation whose count the pill shows: the one its tray acts on while processing.
    private var counterKey: UUID? {
        if case .processing(let key)? = tray?.dictation { key } else { nil }
    }

    // MARK: Hours

    /// `showsHours` from the hour mark on: at once for a recording already past it (a preview, an Undo-resumed long
    /// dictation), else when the hour comes; off whenever the pill isn't recording.
    private func scheduleHours() {
        hoursTask?.cancel()
        hoursTask = nil
        // Paused, the timer doesn't reach the hour meanwhile.
        if visiblePhase.isRecording, isRecordingPaused { return }
        guard visiblePhase.isRecording, let start = recordingStartedAt else {
            if showsHours { showsHours = false }
            return
        }
        let delay = start.addingTimeInterval(3600).timeIntervalSinceNow
        if delay <= 0 {
            if !showsHours { showsHours = true }
            return
        }
        if showsHours { showsHours = false }
        guard autoSettles else { return }
        hoursTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.visiblePhase.isRecording else { return }
            self.showsHours = true
        }
    }

    // MARK: Pointer

    /// Called by the controller whenever the pointer crosses the pill's hit area.
    /// Enter needs 80 ms of dwell, exit has a 150 ms grace, the tooltip needs 350 ms.
    func setPointerInside(_ inside: Bool) {
        guard inside != pointerInside else { return }
        pointerInside = inside
        hoverTask?.cancel()
        tooltipTask?.cancel()
        if inside {
            hoverTask = delayed(timing.hoverIn) { $0.isHovering = true }
            tooltipTask = delayed(timing.tooltipDelay) { model in
                if model.visiblePhase.isIdle { model.showsTooltip = true }
            }
        } else {
            if showsTooltip { showsTooltip = false }
            hoverTask = delayed(timing.hoverOut) { $0.isHovering = false }
            clearHoveredControl()
        }
    }

    /// The pill has buttons: hands-free's, or those of an instruction that waits for its check.
    var hasControls: Bool {
        visiblePhase == .locked || visiblePhase == .processing && waitingLength != nil && !isStacked
    }

    /// Which of the pill's buttons the pointer is over: hover styling, and its tooltip (`PillTooltips`).
    func setHoveredControl(_ control: PillControl?) {
        guard control != hoveredControl else { return }
        hoveredControl = control
        // Instruct's field stands where the tooltip would come up.
        if field == nil { controlTooltips.hover(control, timing: timing) }
    }

    /// The pointer left the pill, or the recording is over: no button is hovered, and no tooltip lingers.
    private func clearHoveredControl() {
        if hoveredControl != nil { hoveredControl = nil }
        controlTooltips.clear()
    }

    /// Shows a button tooltip without the hover delay (snapshots).
    func showControlTooltip(_ control: PillControl) {
        hoveredControl = control
        controlTooltips.show(control)
    }

    /// Resets hover state at once (panel hidden).
    func resetPointer() {
        pointerInside = false
        hoverTask?.cancel()
        tooltipTask?.cancel()
        if isHovering { isHovering = false }
        if showsTooltip { showsTooltip = false }
        clearHoveredControl()
        readerTooltips.clear()
        setPointerOverChip(false)
        trayPointer = nil
        trayTask?.cancel()
        if openTray != nil { openTray = nil }
        setHoveredTrayButton(nil)
    }

    // MARK: Tray

    /// The pointer is over a pill that shows a dictation, or over its tray (`owner`), or over neither (nil), as the
    /// controller tracks it. A tray opens after the hover's short dwell, at once when another one is open already (the
    /// pointer went from one pill to the next), and goes the moment the pointer has left both: the gap between pill
    /// and tray is inside the pill's hover margin, so crossing it never closes the tray.
    func setPointerOverTray(_ owner: PillTrayOwner?) {
        guard owner != trayPointer else { return }
        trayPointer = owner
        trayTask?.cancel()
        if let owner {
            if openTray != nil {
                openTray = owner
            } else {
                trayTask = delayed(timing.hoverIn) { $0.openTray = owner }
            }
        } else {
            if openTray != nil { openTray = nil }
            setHoveredTrayButton(nil)
        }
    }

    /// Which tray button the pointer is on: its shortcut shows over it after `timing.controlTooltipDelay`, or at once
    /// when another button's was up (`trayHintCarriesOver`). Off a button (the gap between two, say) the hint stays
    /// `timing.trayHintCarryOver`, so the next button's still comes at once.
    /// `headsToCard`: the pointer is on its way up to the card that's out (`PillTrayAim`). The buttons it crosses don't
    /// take the card's place then, unless it stops on one for `timing.trayHintAim`.
    func setHoveredTrayButton(_ button: PillTrayButton?, headsToCard: Bool = false) {
        guard button != hoveredTrayButton else {
            if headsToCard, isTrayHintHeld { holdTrayHint(over: button) }
            return
        }
        hoveredTrayButton = button
        if hoveredTrayInfo != nil, hoveredTrayInfo != button?.card { hoveredTrayInfo = nil }
        trayHintTask?.cancel()
        isTrayHintHeld = false
        if headsToCard, let trayHint, button?.card != trayHint.card {
            holdTrayHint(over: button)
        } else if let button {
            // The field stands where a card would come up.
            guard field == nil else { return }
            if trayHint != nil {
                trayHintCarriesOver = true
                trayHint = button
            } else {
                trayHintCarriesOver = false
                trayHintTask = delayed(timing.controlTooltipDelay) { model in
                    if model.hoveredTrayButton == button { model.trayHint = button }
                }
            }
        } else if trayHint != nil {
            trayHintTask = delayed(timing.trayHintCarryOver) { model in
                model.trayHint = nil
                model.trayHintCarriesOver = false
            }
        }
    }

    /// The pointer is on the "i" of `card`, or on none. At once, with no dwell: it's there only to be pointed at.
    func setHoveredTrayInfo(_ card: PillTrayButton?) {
        let card = card.flatMap { trayHint?.card == $0 ? $0 : nil }
        if card != hoveredTrayInfo { hoveredTrayInfo = card }
    }

    /// The card that's out stays while the pointer crosses `button` (or a gap) towards it. Stopped there, it's that
    /// button's turn.
    private func holdTrayHint(over button: PillTrayButton?) {
        trayHintTask?.cancel()
        isTrayHintHeld = true
        trayHintTask = delayed(timing.trayHintAim) { model in
            model.isTrayHintHeld = false
            guard model.hoveredTrayButton == button else { return }
            model.trayHintCarriesOver = button != nil
            model.trayHint = button
        }
    }

    /// Takes a button's card down at once: the field came up in its place.
    private func clearTrayHint() {
        trayHintTask?.cancel()
        isTrayHintHeld = false
        if trayHint != nil { trayHint = nil }
        trayHintCarriesOver = false
    }

    /// Opens `owner`'s tray at once, with the pointer on `button` and its shortcut over it (snapshots, films).
    /// `info`: the pointer on its card's "i".
    func showTray(_ owner: PillTrayOwner?, hovering button: PillTrayButton? = nil, info: Bool = false) {
        trayTask?.cancel()
        trayHintTask?.cancel()
        isTrayHintHeld = false
        openTray = owner
        hoveredTrayButton = button
        hoveredTrayInfo = info ? button?.card : nil
        trayHint = button
        trayHintCarriesOver = false
    }

    /// Whether `owner`'s tray is out now: its pill shows a dictation that has one, and the pointer opened it or one of
    /// its buttons is on (the pill shows no glyph of its own for them, so the tray stays to show it), or a click away
    /// turned its Send off (`PillTrayState.holdsSend`).
    func showsTray(_ owner: PillTrayOwner) -> Bool {
        guard isPresented, let state = trayState(owner) else { return false }
        if case .bottom = owner, !(visiblePhase.isRecording || visiblePhase == .processing) { return false }
        if case .stacked(let key) = owner, !stack.contains(where: { $0.key == key }) { return false }
        if state.isHidden { return false }
        return openTray == owner || state.isAimed || state.holdsSend || PillToggle.allCases.contains { state.isOn($0) }
    }

    /// The bottom pill is dim while a click away holds its dictation (the dashed pill), with its tray, as a stacked
    /// pill is (`PillStackMetrics.compactOpacity`), at its full size, until the pointer comes onto it or its tray. Only
    /// a click on it (or its plane) takes the click away back.
    var dims: Bool {
        holdsPaste && visiblePhase == .processing && !isHovering && openTray != .bottom
    }

    /// The stacked pill `key` is drawn small and dim (`PillStackMetrics.compactScale`): always, but while the pointer
    /// has its tray open, and but for the one whose field is open over it (an addition is dictated under it).
    func isCompact(_ key: UUID) -> Bool {
        openTray != .stacked(key) && stack.first { $0.key == key }?.waitingLength == nil
    }

    /// The tray `owner` shows: the bottom pill's, or a stacked pill's.
    func trayState(_ owner: PillTrayOwner) -> PillTrayState? {
        switch owner {
        case .bottom: tray
        case .stacked(let key): stack.first { $0.key == key }?.tray
        }
    }

    // MARK: Stack

    /// The older dictations still on their way, the nearest the pill first. Each gets a pill model of its own that
    /// draws it processing (its count after the usual wait, its glyphs, its dashed edge); one that leaves the stack
    /// drops its model, and its tray closes.
    func setStack(_ items: [PillStackItem]) {
        let bottomKey: UUID? = if case .processing(let key)? = tray?.dictation { key } else { nil }
        if let bottomKey, bottomKey != stackBottomKey, stack.contains(where: { $0.key == bottomKey }),
           !items.contains(where: { $0.key == bottomKey }) {
            descentKey = bottomKey
            descentCount += 1
        } else if let key = descentKey, items.contains(where: { $0.key == key }) {
            // Back up on the stack (a new dictation started): it leaves from there like any other.
            descentKey = nil
        }
        stackBottomKey = bottomKey
        // A count shown anywhere stays shown wherever its dictation goes next.
        for (key, child) in stackModels where child.showsCounter { countedKeys.insert(key) }
        for item in items {
            let child = stackModels[item.key] ?? makeStackModel()
            stackModels[item.key] = child
            if countedKeys.contains(item.key) { child.countedKeys.insert(item.key) }
            child.apply(item)
            child.updateCounter()
        }
        let keys = Set(items.map(\.key))
        for key in stackModels.keys where !keys.contains(key) { stackModels[key] = nil }
        countedKeys = countedKeys.filter { keys.contains($0) || $0 == bottomKey }
        updateCounter()
        if stack != items { stack = items }
        if case .stacked(let key)? = openTray, !keys.contains(key) {
            openTray = nil
            setHoveredTrayButton(nil)
        }
    }

    private func makeStackModel() -> PillModel {
        let child = PillModel(settings: settings, levelMeter: .preview(level: 0))
        child.timing = timing
        child.autoSettles = autoSettles
        child.isStacked = true
        child.phase = .processing
        return child
    }

    /// A stacked pill's dictation, as this pill model draws it.
    private func apply(_ item: PillStackItem) {
        if sessionModel != item.choice { sessionModel = item.choice }
        if polishes != item.tray.polishes { polishes = item.tray.polishes }
        if sends != item.tray.sends { sends = item.tray.sends }
        if holdsPaste != item.holdsPaste { holdsPaste = item.holdsPaste }
        if isNeverPasted != item.tray.writes { isNeverPasted = item.tray.writes }
        if isReady != item.isReady { isReady = item.isReady }
        if waitingLength != item.waitingLength { waitingLength = item.waitingLength }
        if tokenCount != item.count { tokenCount = item.count }
        if tray != item.tray { tray = item.tray }
    }

    // MARK: Model chip

    /// The chip above the pill is up only for a moment after a switch (Switch model, or the menu), and in
    /// hands-free while the pointer rests on the chip itself, so a click can open the model menu. Hovering the
    /// pill never brings it up: the tint alone says the model. With hints above the pill off
    /// (`AppSettings.showsPillHints`), a switch doesn't bring it up either.
    var showsChip: Bool {
        isChipFlashing && settings.showsPillHints || (visiblePhase == .locked && isPointerOverChip)
    }
    /// The pointer is on the chip (hands-free), set by the controller.
    private(set) var isPointerOverChip = false

    func setPointerOverChip(_ over: Bool) {
        if isPointerOverChip != over { isPointerOverChip = over }
    }

    /// What the chip above the pill names right now: the dictation's model; nil while it's down.
    var chipModel: ModelChoice? {
        showsChip ? sessionModel : nil
    }

    /// Says `text` over the pill, after `symbol`, for `timing.keyHintHold`; another meanwhile starts it over.
    func showKeyHint(_ text: String, symbol: String) {
        keyHintTask?.cancel()
        keyHint = text
        keyHintSymbol = symbol
        if autoSettles { keyHintTask = delayed(timing.keyHintHold) { $0.keyHint = nil } }
    }

    private func clearKeyHint() {
        keyHintTask?.cancel()
        if keyHint != nil { keyHint = nil }
    }

    /// Shows the chip for `timing.chipHold`; a switch meanwhile starts it over, and answers a word about a key
    /// ("Polish works on Gemini only", then fn ⇥ onto Gemini).
    func flashChip() {
        clearKeyHint()
        chipTask?.cancel()
        isChipFlashing = true
        if autoSettles { chipTask = delayed(timing.chipHold) { $0.endChipFlash() } }
    }

    /// Takes the chip down at once: fn D's handoff, as the dictation gives way.
    func endChipFlash() {
        chipTask?.cancel()
        chipTask = nil
        if isChipFlashing { isChipFlashing = false }
    }

    /// What the hands-free chip's menu offers, in Switch model order: the main model, then every model it steps to.
    var menuChoices: [ModelChoice] {
        settings.lineup.cycle
    }

    // MARK: Hello

    func beginHello(duration: TimeInterval) {
        helloTask?.cancel()
        isHelloActive = true
        helloTask = delayed(duration) { $0.isHelloActive = false }
    }

    private func delayed(_ seconds: TimeInterval, _ body: @escaping @MainActor (PillModel) -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            body(self)
        }
    }
}

/// Buttons of the hands-free pill. `resume`: Continue, on an instruction that waits for its check.
enum PillControl: Equatable, Sendable {
    case cancel, pause, stop, resume
}

/// Which button's tooltip is up, of a few side by side (hands-free's, the player's): the one the pointer has been on for
/// `PillTiming.controlTooltipDelay`, or at once when another button's was up, as macOS tooltips do. Off a button (the
/// gap between two, say) it stays `PillTiming.trayHintCarryOver`, so the next button's still comes at once.
@MainActor @Observable
final class PillTooltips<Target: Equatable & Sendable> {
    private(set) var shown: Target?
    /// It came straight over from the button next to it: it's there at once, with no fade, and the other's goes at once
    /// too.
    private(set) var carriesOver = false

    @ObservationIgnored private var hovered: Target?
    @ObservationIgnored private var task: Task<Void, Never>?

    func hover(_ target: Target?, timing: PillTiming) {
        guard target != hovered else { return }
        hovered = target
        task?.cancel()
        if target == nil {
            if shown != nil { change(to: nil, after: timing.trayHintCarryOver) }
        } else if shown != nil {
            carriesOver = true
            shown = target
        } else {
            carriesOver = false
            change(to: target, after: timing.controlTooltipDelay)
        }
    }

    /// Takes it down at once: the pointer left the pill, or the buttons went.
    func clear() {
        task?.cancel()
        hovered = nil
        if shown != nil { shown = nil }
        if carriesOver { carriesOver = false }
    }

    /// Up at once, without the hover delay (snapshots).
    func show(_ target: Target) {
        clear()
        hovered = target
        shown = target
    }

    private func change(to target: Target?, after seconds: TimeInterval) {
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.shown = target
            if target == nil { self.carriesOver = false }
        }
    }
}

struct PillTiming: Equatable, Sendable {
    var errorHold: TimeInterval = 1.6
    var hoverIn: TimeInterval = 0.08
    var hoverOut: TimeInterval = 0.15
    var tooltipDelay: TimeInterval = 0.35
    var controlTooltipDelay: TimeInterval = 0.5
    /// How long a button's hint (the tray's, hands-free's, the player's) stays once the pointer is off the button: long
    /// enough to reach the next one.
    var trayHintCarryOver: TimeInterval = 0.2
    /// How long the pointer may stop on another button on its way up to a card before that button's card comes instead.
    var trayHintAim: TimeInterval = 0.25
    /// How long a token count waits before the processing pill shows it (`PillModel.showsCounter`).
    var counterDelay: TimeInterval = 1.0
    /// How long the model chip stays after a switch, before it fades and the tint alone says the model.
    var chipHold: TimeInterval = 1.2
    /// How long a word about a key that did nothing stays over the pill (`PillModel.keyHint`).
    var keyHintHold: TimeInterval = 1.8
}

// MARK: - Tray and stack

/// Whether the pointer is on its way from a tray button up to that button's card. A card is wider than its
/// button, so the straight way to most of it goes over the buttons beside it: to Instruct's row, over Polish.
struct PillTrayAim {
    /// How far back the way is read from: long enough that one sideways step of a diagonal doesn't count as turning.
    static let memory: TimeInterval = 0.12

    private var trail: [(point: CGPoint, at: TimeInterval)] = []

    /// The pointer is at `point` now; going on the way it came, it would meet the lower edge of `card` (screen
    /// coordinates, up is more).
    mutating func headsTo(_ card: CGRect?, at point: CGPoint, now: TimeInterval) -> Bool {
        trail.removeAll { now - $0.at > Self.memory }
        defer { if trail.last?.point != point { trail.append((point, now)) } }
        guard let card, let from = trail.first?.point, from.y < card.minY, point.y > from.y else { return false }
        let x = from.x + (point.x - from.x) * (card.minY - from.y) / (point.y - from.y)
        return x >= card.minX && x <= card.maxX
    }
}

/// The buttons of a pill's tray (`PillTray`), in their order: Paste now, on a dictation whose text waits for an older
/// one's (`PillTrayState.canPasteNow`), then what each of the others turns on or off for the pill's dictation.
/// The tray's buttons, in its order (Paste now first, while it shows), and two that aren't buttons of their own but the
/// rows of the cards over the wand and the pencil (`PillTrayHintCard`): Polish with an instruction, and Instruct's field
/// for additional instructions.
enum PillToggle: String, CaseIterable, Sendable {
    case pasteNow, send, polish, write, polishInstructed, addInstructions

    var title: String {
        switch self {
        case .pasteNow: "Paste now"
        case .polish: "Polish"
        case .polishInstructed: "Polish with instruction"
        case .write: "Instruct"
        case .addInstructions: "With additional instructions"
        case .send: "Send"
        }
    }

    var symbolName: String {
        switch self {
        case .pasteNow: "arrow.down.to.line"
        case .polish, .polishInstructed: "wand.and.sparkles"
        case .write: "pencil"
        case .addInstructions: "plus"
        case .send: "paperplane.fill"
        }
    }

    /// The shortcut that does what this button does; Paste now and the cards' rows have none.
    var action: ShortcutAction? {
        switch self {
        case .pasteNow, .polishInstructed, .addInstructions: nil
        case .polish: .polish
        case .write: .write
        case .send: .send
        }
    }

    /// Polish, Polish with an instruction or Instruct: what Gemini writes, not where it goes.
    var rewrites: Bool {
        switch self {
        case .polish, .polishInstructed, .write: true
        case .pasteNow, .send, .addInstructions: false
        }
    }

    /// The button whose card this is a row of; nil for the buttons themselves.
    var cardOf: PillToggle? {
        switch self {
        case .polishInstructed: .polish
        case .addInstructions: .write
        case .pasteNow, .send, .polish, .write: nil
        }
    }

    init?(_ action: ShortcutAction) {
        switch action {
        case .polish: self = .polish
        case .write: self = .write
        case .send: self = .send
        case .pushToTalk, .handsFree, .pasteLast, .switchModel, .addToDictionary, .readAloud: return nil
        }
    }
}

/// The dictation a pill shows, for its tray: the one being recorded, or one being processed, by its job's key.
enum PillDictation: Hashable, Sendable {
    case recording
    case processing(UUID)
}

/// Which pill a tray belongs to: the one at the bottom (recording, or the newest dictation on its way), or one stacked
/// above it, by its dictation's key.
enum PillTrayOwner: Hashable, Sendable {
    case bottom
    case stacked(UUID)
}

/// One tray button: its pill and which button.
struct PillTrayButton: Hashable, Sendable {
    var owner: PillTrayOwner
    var toggle: PillToggle

    /// The button whose card this is a row of; itself for any other.
    var card: PillTrayButton { PillTrayButton(owner: owner, toggle: toggle.cardOf ?? toggle) }
}

/// A tray's buttons for one dictation: which are on, and which can be clicked.
struct PillTrayState: Equatable, Sendable {
    var dictation: PillDictation
    var polishes = false
    /// Polish follows an instruction said in the dictation (the wand menu's second row). Only with `polishes`.
    var polishInstructed = false
    var writes = false
    var sends = false
    /// Polish and Instruct can change this dictation (everywhere while it records; while it's processed, on
    /// Gemini).
    var rewrites = true
    /// Send can (not while it's being pasted, nor with Instruct on: its text is never pasted by itself). On a dashed pill it takes the click away back, and comes on.
    var canSend = true
    /// Send was on, and a click away turned it off: the tray stays out, as it would for a button that's on, until
    /// the plane or a click on the pill takes the click away back and Send is on again.
    var holdsSend = false
    /// Its text is there and waits for an older dictation's: Paste now shows, first in the tray, and pastes it ahead of
    /// them. Not on a dashed pill: its text goes to a card, not into the field.
    var canPasteNow = false
    /// Each button's shortcut ("fn ↩", "fn P", "fn I"), shown over it while the pointer rests on it. Only the bottom
    /// pill's: the keys are for the dictation it shows, never for one stacked above it.
    var keys: [PillToggle: String] = [:]
    /// The talk key is down over this dictation on its way (an aimed press): the tray is out, for its keys.
    var isAimed = false
    /// On its way, and Instruct's field can open for it again: nothing else records or waits for a check.
    var canReopenField = false
    /// Instruct's, recorded and waiting for the check in its field. The tray stays out beside it, as it was while it
    /// recorded, so the field keeps the two it stands over; nothing in it can be changed any more.
    var waitsForCheck = false
    /// No tray at all: an addition on its way into that field, with nothing to turn on or off.
    var isHidden = false

    func isOn(_ toggle: PillToggle) -> Bool {
        switch toggle {
        case .pasteNow: false
        case .polish: polishes
        case .polishInstructed: polishes && polishInstructed
        case .write: writes
        case .send: sends
        // A field to open, not something that's on.
        case .addInstructions: false
        }
    }

    func isEnabled(_ toggle: PillToggle) -> Bool {
        guard !waitsForCheck else { return false }
        return switch toggle {
        case .pasteNow: canPasteNow
        case .send: canSend
        case .polish, .polishInstructed, .write: rewrites
        case .addInstructions: canAddInstructions
        }
    }

    /// Instruct's field can open: while the dictation records, and on its way, where its request is stopped for it.
    var canAddInstructions: Bool { rewrites && (dictation == .recording || canReopenField) }

    /// The buttons the tray has, in order: Paste now only while it can. The cards' rows aren't buttons.
    var buttons: [PillToggle] {
        PillToggle.allCases.filter { ($0 != .pasteNow || canPasteNow) && $0.cardOf == nil }
    }

    /// Why a dimmed button can't change the dictation (VoiceOver's hint).
    func reason(_ toggle: PillToggle) -> String {
        guard !waitsForCheck else { return "It waits for the check in the field above." }
        return switch toggle {
        case .pasteNow: "Its text isn’t there yet"
        case .send: writes ? "Instruct’s text comes up on a card, so there’s nothing to send." : "It’s being pasted"
        case .polish, .polishInstructed, .write: "Gemini only"
        case .addInstructions: "Another dictation records or waits for its check"
        }
    }

    /// The same in a word or two, beside its name on its card.
    func shortReason(_ toggle: PillToggle) -> String {
        switch toggle {
        case .send: writes ? "Not with Instruct" : "Being pasted"
        default: reason(toggle)
        }
    }
}

/// The selected text a dictation works on, over the pill in the chip's place for as long as it does: Instruct's while
/// it's dictated and written ("25 words"), and the text Polish
/// rewrites on GigaAM while Gemini does. How many words, never which: the user knows what they selected.
struct PillSelectionChip: Equatable, Sendable {
    /// Instruct (`.write`) or Polish: its glyph leads the chip.
    var toggle: PillToggle
    var words: Int

    var text: String { "\(words) \(words == 1 ? "word" : "words")" }

    var symbolName: String { toggle.symbolName }
}

/// A dictation still on its way, on a pill stacked above the bottom one (`PillModel.stack`).
struct PillStackItem: Equatable, Sendable {
    var key: UUID
    var choice: ModelChoice
    var tray: PillTrayState
    var holdsPaste = false
    /// Its text is there, waiting for an older one's (`PillModel.isReady`).
    var isReady = false
    /// It waits for the check in its field (`PillModel.waitingLength`).
    var waitingLength: String?
    var count: PillTokenCount?
}

extension PillPhase {
    /// `.rest` and `.hidden`: no dictation on screen.
    var isIdle: Bool { self == .rest || self == .hidden }
}

// MARK: - Visibility rules

/// Pure resolution of "is the pill on screen" from the mode and the phase (SPEC §4.13).
enum PillVisibility {
    /// The mode allows a pill at all (Never doesn't; toasts still appear).
    static func isPillAllowed(mode: PillMode) -> Bool {
        mode != .never
    }

    static func showsPill(phase: PillPhase, mode: PillMode, isHelloActive: Bool = false) -> Bool {
        guard isPillAllowed(mode: mode) else { return false }
        if phase.isActive { return true }
        return mode == .always || isHelloActive
    }

    /// The panel exists on screen while the pill or any toast is visible.
    static func needsPanel(showsPill: Bool, toastCount: Int) -> Bool {
        showsPill || toastCount > 0
    }
}
