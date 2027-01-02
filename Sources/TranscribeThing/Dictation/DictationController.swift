import AppKit
import Observation

/// What the menu bar icon reflects.
enum DictationActivity: Equatable, Sendable { case idle, recording, processing }

/// Why a version asked for from Home didn't come: its row says so until it's dismissed or something else is made
/// for the recording.
struct HomeFailure: Equatable, Sendable {
    /// What was being made.
    var kind: TranscriptVersionKind
    /// Said after `kind.failureTitle`, which names the model already: "It took too long.", "OpenAI is unavailable."
    var reason: String
    /// The recording's audio couldn't be read, so trying again can't help.
    var isRecordingGone = false

    /// A transcription whose recording couldn't be read.
    static func recordingGone(_ kind: TranscriptVersionKind) -> HomeFailure {
        HomeFailure(kind: kind, reason: "Recording no longer kept", isRecordingGone: true)
    }
}

/// The capture surface the controller drives. `AudioRecorder` is the real one; tests substitute a fake so
/// no microphone is ever opened.
@MainActor
protocol DictationRecorder: AnyObject {
    var isCapturing: Bool { get }
    /// The capture's journal names the model and mode the dictation has now (Switch model, fn Space to hands-free), so a
    /// crash brings it back as it was.
    func relabelJournal()
    /// `prefix`: the canceled recording this capture continues (Undo). What `finish` and `cancel` return then
    /// starts with its audio and keeps its id and start time.
    func start(preferredDeviceUID: String?, continuing prefix: Recording?) throws
    /// Ends capture after `tail` more seconds of audio; `isCapturing` turns false at once.
    func finish(tail: TimeInterval) async -> Recording
    func cancel() -> Recording?
    /// `from` is a monotonic timestamp (`systemUptime`).
    func duckRecording(from: TimeInterval, duration: TimeInterval)
    /// The capture started (or last started) on a Bluetooth mic.
    var capturesFromBluetooth: Bool { get }
}

extension AudioRecorder: DictationRecorder {}

extension DictationRecorder {
    func relabelJournal() {}
}

/// Runs the dictation pipeline (SPEC §4.12): feeds hotkey/pill/recorder input into `DictationMachine`, executes
/// its effects, transcribes finished recordings concurrently and delivers the results strictly in order.
@MainActor @Observable
final class DictationController {
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let recorder: AudioRecorder
    @ObservationIgnored private let transcription: TranscriptionService
    @ObservationIgnored private let models: ModelStore
    @ObservationIgnored private let account: OpenRouterAccount
    @ObservationIgnored private let history: HistoryStore
    @ObservationIgnored private let inserter: TextInserter
    @ObservationIgnored private let hotkeys: HotkeyMonitor
    @ObservationIgnored private let permissions: PermissionsCenter
    @ObservationIgnored private let sounds: SoundPlayer
    @ObservationIgnored private let pillModel: PillModel
    @ObservationIgnored private let toasts: ToastCenter

    // Wiring the composition root adds after init.
    @ObservationIgnored var devices: AudioDeviceCatalog?
    /// Clicks away from the app while a dictation is processed (`clickedAway`); it listens only while one is.
    @ObservationIgnored var clickAway: ClickAwayMonitor?
    @ObservationIgnored var openHub: ((HubSection) -> Void)?
    @ObservationIgnored var onActivityChanged: ((DictationActivity) -> Void)?
    /// A dictation's text was just pasted where the user is typing (not paste-last, not a toast's Paste Here).
    @ObservationIgnored var onDictationDelivered: (() -> Void)?
    /// A Russian dictation, by a model picked for it (`AppSettings.modelsTurningKeyboardRussian`), was just taken by the
    /// app it was pasted into (`RussianKeyboard`).
    @ObservationIgnored var onRussianDictationTaken: (() -> Void)?
    /// A dictation ended with the error shake (a failure, silence, no speech).
    @ObservationIgnored var onDictationFailed: (() -> Void)?
    /// The update toast's "Update".
    @ObservationIgnored var installUpdate: (() -> Void)?
    /// "Transcribe your call?" answered in its toast: the call's id, and the answer (`CallMonitor`).
    @ObservationIgnored var answerCall: ((UUID, CallAnswer) -> Void)?
    /// fn S: the selected text read aloud (`ReadAloud`).
    @ObservationIgnored var readAloud: ReadAloud?

    // Seams for tests: time, capture, transcription and insertion can be replaced.
    @ObservationIgnored var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored var captureDevice: any DictationRecorder
    @ObservationIgnored var transcribeOverride: (@MainActor (Recording, EngineID) async throws -> TranscriptResult)?
    /// Tests: a request with its prompt (nil: the plain transcript's) and where it names its generations, as Gemini's
    /// stream does; wins over `transcribeOverride`.
    @ObservationIgnored var requestOverride:
        (@MainActor (Recording, EngineID, String?, @escaping @Sendable (String) -> Void) async throws -> TranscriptResult)?
    @ObservationIgnored var insertOverride: (@MainActor (String) async -> InsertionOutcome)?
    @ObservationIgnored var copyOverride: (@MainActor (String) -> Void)?
    @ObservationIgnored var pasteNowOverride: (@MainActor (String) async -> InsertionOutcome)?
    @ObservationIgnored var pasteLastOverride: (@MainActor (String) async -> InsertionOutcome)?
    /// Replaces the OpenRouter generation lookup that fills in a delivered cloud transcript's provider.
    @ObservationIgnored var providerLookupOverride: (@MainActor (String) async -> String?)?
    /// How long after a dictation the cost of its other raced requests is asked for (`CloudHedge.race`).
    @ObservationIgnored var cancelledGenerationDelay: Duration = .seconds(3)
    /// Replaces the whole generation lookup (provider, timing); wins over `providerLookupOverride`.
    @ObservationIgnored var generationLookupOverride: (@MainActor (String) async -> GenerationDetails?)?
    /// Tests: the selected text fn D and Write find, instead of asking Accessibility.
    @ObservationIgnored var selectionOverride: (@MainActor () async -> String?)?
    /// Tests: why `selectionOverride` found nothing (nothing selected, unless this says the app couldn't tell).
    @ObservationIgnored var selectionMissingOverride: FocusInspector.SelectionLookup.Outcome?
    /// Tests: what ⌘C copies where the app couldn't tell (`copiedSelection`). Without it, a test with
    /// `selectionOverride` never copies.
    @ObservationIgnored var selectionCopyOverride: (@MainActor () async -> TextInserter.SelectionCopy)?
    /// Replaces how long a job waits for its local model before saying so (`modelWaitNoticeDelay`).
    @ObservationIgnored var waitNoticeDelayOverride: TimeInterval?
    /// transcribe-thing itself is the frontmost app (Home's window, say): a continued dictation's transcript then stays
    /// in its row rather than being pasted into the app's own window.
    @ObservationIgnored var isOwnAppFrontmost: () -> Bool = { NSRunningApplication.current.isActive }
    /// TCC's answer right now (about 25 ms), asked only while the cached permission isn't granted.
    @ObservationIgnored var microphoneAuthorizedNow: () -> Bool = { AudioRecorder.isMicrophoneAuthorized }
    /// Replaces the sound player for the dictation cues.
    @ObservationIgnored var playCueOverride: (@MainActor (SoundEffect) -> Void)?
    /// Tests: Send's Return (`TextInserter.pressReturn`), instead of a key posted to the frontmost app.
    @ObservationIgnored var pressReturnOverride: (@MainActor () async -> TextInserter.ReturnOutcome)?
    /// How long after a sent dictation's paste Return is pressed (`sendReturnDelay`).
    @ObservationIgnored var returnDelay: Duration = DictationController.sendReturnDelay
    /// False in tests that fire the machine's timers by hand (`send(.timer(_:))`), so none fires on its own.
    @ObservationIgnored var runsTimers = true

    private(set) var machine = DictationMachine()
    private(set) var activity: DictationActivity = .idle
    /// Recordings waiting to be transcribed or delivered, oldest first.
    private(set) var pendingJobCount = 0
    /// What is being made for each recording right now, by recording id: a dictation's transcription, or Home work (`homeWork`). History shows it in the row, and its Versions menu offers nothing else for that
    /// recording meanwhile.
    private(set) var runningVersions: [UUID: TranscriptVersionKind] = [:]
    /// What Home is making for each recording right now, by recording id (its row can cancel it).
    private(set) var homeWork: [UUID: TranscriptVersionKind] = [:]
    /// Why the last version Home asked for didn't come, by recording id, until dismissed or new work starts.
    private(set) var homeFailures: [UUID: HomeFailure] = [:]
    /// The shortcut's event tap has been down for longer than `shortcutNoticeGrace`: fn does nothing.
    private(set) var isShortcutUnavailable = false
    /// What this dictation goes to instead of the main model (Switch model, the pill's menu); nil for the main
    /// model. It lasts while the dictation records: its job keeps it, the next dictation starts on the main model,
    /// and an Undo-resume brings back the canceled dictation's.
    private(set) var modelOverride: ModelChoice?
    /// The user picked this dictation's model (Switch model, the pill's menu), even if it's the main model again:
    /// hands-free then doesn't switch it to its own.
    @ObservationIgnored private var pickedModel = false
    /// Counts recordings: keys held for a lookup belong to the recording they were pressed in.
    @ObservationIgnored private var recordingGeneration = 0
    /// A key took this press's recording over (fn D in push-to-talk) and fn is still down: another fn D in the same
    /// press still adds what's selected.
    @ObservationIgnored private var pressTakenByKey = false
    /// The talk key went down over dictations on their way (`aimsAtDictationsOnTheirWay`): that press records nothing.
    /// While it's held, Polish's, Send's and Instruct's keys are for the newest of them, and its pill's tray is out with
    /// those keys under its buttons. Let go of it without one, and a second press within `secondPressWindow` records a
    /// new dictation after all; after that window the next press aims again.
    @ObservationIgnored private var talkKeyAim: TalkKeyAim?
    /// The talk key's press now down is an aimed one: its release (or interruption) ends the aim, never a recording.
    @ObservationIgnored private var pressIsAimed = false
    /// When the second press after an aimed one went down and started a dictation: let go within the tap threshold,
    /// it was a tap, and the dictation goes on hands-free instead of folding away (`releaseSecondPress`).
    @ObservationIgnored private var secondPressDownAt: TimeInterval?
    /// The text of a dictation an aimed press took the click away back for waited in the queue until it's known whether
    /// a second press follows (`waitsForSecondPress`).
    @ObservationIgnored private var textWaitedForSecondPress = false
    @ObservationIgnored private var aimTask: Task<Void, Never>?
    /// Brings up the pill's "fn again to dictate" (`PillModel.secondPressKey`), with the light start sound, once an
    /// aimed press is held `secondPressHintDelay` without a key.
    @ObservationIgnored private var aimHintTask: Task<Void, Never>?
    /// A dictation on its way whose Polish or Instruct a key flipped: it's sent again with what was picked last once
    /// the key is up (`.toggleKeyUp`), one request however many times a held key flipped it.
    @ObservationIgnored private weak var keyFlippedJob: Job?
    /// What's being toggled was clicked on the tray, not asked for by its key (`playToggleCue`).
    @ObservationIgnored private var isTrayClick = false
    @ObservationIgnored private var keyFlipTask: Task<Void, Never>?
    /// Rows whose Home work waits for the launch's recovery (`afterRecovery`).
    @ObservationIgnored private var waitingForRecovery: Set<UUID> = []
    /// The model and mode the recording's journal last named (`DictationRecorder.relabelJournal`).
    @ObservationIgnored private var journalLabel: (engine: EngineID, mode: DictationMachine.Mode)?
    /// How soon after letting go of an aimed talk key a second press records a new dictation.
    @ObservationIgnored var secondPressWindow: TimeInterval = 0.5
    /// How long an aimed press is held without a key before the pill says "fn again to dictate", with the light start
    /// sound (`.startLight`): fn ↩, fn P and fn I pressed quickly never bring them. Let go without a key, they come at
    /// once.
    @ObservationIgnored var secondPressHintDelay: Duration = .milliseconds(250)
    /// When a key's flips of a dictation on its way are settled even if the key's release never came.
    @ObservationIgnored var keyFlipSettle: Duration = .seconds(2)
    /// Tests: the model's answer for selected text (its `<message>` tags included), instead of a request. It gets the
    /// text, the model and its route.
    @ObservationIgnored var selectionRewriteOverride:
        (@MainActor (String, PolishSelectionModel, TextRoute?) async throws -> TranscriptResult)?
    /// Selected text being polished (`rewriteSelection`), or the last one.
    @ObservationIgnored private var selectionRewrite: SelectionRewrite?
    /// What a key does with the selection, waiting for a lookup, in the order they came: the press's own release waits
    /// with them (`heldRelease`), so what the press was is decided by its keys, not by when fn came up.
    @ObservationIgnored private var heldKeys: [SelectionAction] = []
    @ObservationIgnored private var heldRelease: DictationMachine.Input?
    /// The recording `heldKeys` were pressed in. A newer one's release (Esc, then fn again before the lookup
    /// answered) doesn't wait for them: they're dropped with the recording they belonged to.
    @ObservationIgnored private var heldKeysGeneration = 0
    /// This dictation is polished (`Polish`, the pill's wand while it's on Gemini). It lasts while the dictation records,
    /// as `modelOverride` does: its job keeps it, the next dictation starts without.
    private(set) var isPolishing = false
    /// Polish follows an instruction said in this dictation (the menu over the pill's wand: `Polish.instructedPrompt`).
    /// Only with `isPolishing`, and gone with it.
    private(set) var isPolishInstructed = false
    /// This dictation is written (`Write`, the pill's pencil, fn I): what's said goes to Gemini as an instruction.
    /// Never with Polish: turning one on turns the other off. For as long as Polish would be.
    private(set) var isWriting = false
    /// The text selected when Instruct came on: what's said is what to do with it. nil with nothing selected (a new
    /// text) or Instruct off.
    private(set) var writeSelection: String?
    /// The selection for Write has been looked up (`readSelectionForWrite`): the pill can count it.
    @ObservationIgnored private var writeSelectionKnown = false
    /// fn S: down since when (the system's uptime), or what its tap or hold decided while the selection was still
    /// being looked up.
    enum ReadAloudKey: Equatable {
        case idle
        case down(since: TimeInterval)
        case decided(summary: Bool)
    }
    @ObservationIgnored private(set) var readAloudKey: ReadAloudKey = .idle
    @ObservationIgnored private var readAloudHoldTask: Task<Void, Never>?
    /// Instruct's field for additional instructions is open over this recording (`openField`): once it's over, nothing is
    /// sent until the field's check.
    @ObservationIgnored private var isFieldOpen = false
    /// The field came back with its recording (Esc or Continue while it waited, or Undo): Esc cancels the recording
    /// then, also with the keyboard in the field, where it would close the field alone.
    @ObservationIgnored private var fieldCameBack = false
    /// What's in that field. Closed with its X, it keeps its text for the rest of the recording, should it open again.
    @ObservationIgnored private var draft: InstructionDraft?
    /// The recording under way is an addition to the instruction that waits (`waitingJob`): its text goes into that one's
    /// field, never to the cursor. Every recording is while one waits.
    @ObservationIgnored private var dictatesIntoField = false
    /// How long the recording that just ended ran, for the pill of an instruction that waits ("0:14").
    @ObservationIgnored private var recordedSeconds: TimeInterval = 0
    /// A dictation's text is there, and it waits because the keyboard is in the field: pasted now, it would go there.
    @ObservationIgnored private var textWaitsForField = false
    /// How long after the field gave the keyboard back such a text is pasted: the app under it takes the keyboard first.
    @ObservationIgnored var keyboardReturnDelay: Duration = .milliseconds(150)
    /// This dictation is sent (`Send`, the pill's paper plane, on any model): Return is pressed once its text is pasted.
    /// For as long as Polish would be.
    private(set) var isSending = false
    /// How long a push-to-talk hold lasts before the pill hints at Switch model.
    @ObservationIgnored var switchHintDelay: TimeInterval = 1.5
    /// How long the tap may stay down before the user is told (its own retries and brief drops stay quiet).
    @ObservationIgnored var shortcutNoticeGrace: Duration = .seconds(6)

    @ObservationIgnored private var timers: [DictationMachine.TimerID: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var queue: [Job] = []
    /// The job whose result is being delivered right now (it has already left `queue`).
    @ObservationIgnored private var deliveringJob: Job?
    /// A refusal found at key-down, reported only if the user commits to dictating (fn+← must stay silent).
    @ObservationIgnored private var pendingRefusal: AppError?
    /// A hold the main model refused that hands-free's own model could still take (fn Space on its way): told once the hold is a push-to-talk past a tap (`reportDeferredRefusal`).
    @ObservationIgnored private var deferredRefusal: AppError?
    @ObservationIgnored private var deferredRefusalTask: Task<Void, Never>?
    /// When the last error shake was requested (pill clicks during it open the Hub instead of recording).
    @ObservationIgnored private var lastErrorFlashAt: TimeInterval?
    /// A shake that came while the pill showed a press that hasn't committed (arming). It
    /// plays when the press folds away; a press that commits drops it, as a recording cuts one on screen.
    @ObservationIgnored private var isErrorFlashDeferred = false
    /// The words the deferred flash carries ("No speech detected"), or nil for the plain shake.
    @ObservationIgnored private var deferredErrorMessage: String?
    @ObservationIgnored private var deferredErrorModel: ModelChoice?
    @ObservationIgnored private var retained: [UUID: Recording] = [:]
    @ObservationIgnored private var retainedOrder: [UUID] = []
    @ObservationIgnored private var lastCancelledID: UUID?
    /// The engine each canceled recording kept for Undo was dictated with (Undo resumes on its model).
    @ObservationIgnored private var cancelledEngines: [UUID: EngineID] = [:]
    /// Kept recordings of polished dictations (canceled or failed): Undo and Retry polish them again.
    @ObservationIgnored private var polishIDs: Set<UUID> = []
    /// Kept recordings of Instruct's dictations, with the text selected for each ("" with none): Undo and Retry write
    /// them again. As plain dictations they'd paste the instruction itself.
    @ObservationIgnored private var writeSelections: [UUID: String] = [:]
    /// Kept recordings of Instruct's dictations whose field was open, with what's in it: Undo opens it again, and Retry
    /// sends it again.
    @ObservationIgnored private var drafts: [UUID: InstructionDraft] = [:]
    /// Those canceled while they waited for the field's check: Undo has them wait again, not record on.
    @ObservationIgnored private var waitedIDs: Set<UUID> = []
    /// Kept recordings of additions, with the field each was dictated into: Undo and Retry bring them there, as long as
    /// its instruction still waits.
    @ObservationIgnored private var fieldTargets: [UUID: InstructionDraft] = [:]
    /// Canceled recordings of sent dictations: Undo records on with Send on. A failed one's Retry never sends: its text
    /// comes whenever it comes, and Return then could land anywhere.
    @ObservationIgnored private var sendIDs: Set<UUID> = []
    /// How the recording under way is dictated, still set once it's over: a canceled one goes to History with it.
    @ObservationIgnored private var recordingMode: DictationMachine.Mode = .pushToTalk
    @ObservationIgnored private var switchHintTask: Task<Void, Never>?
    /// The push-to-talk hold (its key-down time) the hint timer runs for.
    @ObservationIgnored private var switchHintHold: TimeInterval?
    /// The canceled recording the capture in progress continues (Undo), while that capture runs.
    @ObservationIgnored private var continuing: Recording?
    /// The recording the next `.resumeCapture` effect continues.
    @ObservationIgnored private var resumeRequest: Recording?
    /// How the dictation the next `.resumeCapture` continues was dictated, when its paste should follow that rather
    /// than hands-free's (Home's Continue); and the same for the capture under way, while it runs.
    @ObservationIgnored private var resumeMode: DictationMachine.Mode?
    @ObservationIgnored private var continuingMode: DictationMachine.Mode?
    /// Hands-free paused (the pill's Pause): what was recorded so far (nil: next to nothing), and, when the dictation was
    /// itself brought back, the mode it was first dictated in. The mic is closed meanwhile.
    @ObservationIgnored private var pausedCapture: (recording: Recording?, mode: DictationMachine.Mode?)?
    /// History rows whose recording Home's Continue is reading back before it records on.
    @ObservationIgnored private var startingContinuations: Set<UUID> = []
    /// The History row whose dictation is being recorded on right now (Undo, Home's Continue): its row says so.
    private(set) var recordingOnID: UUID?
    /// When each failure notice (by dedupe key) last played its sound.
    @ObservationIgnored private var failureCueTimes: [String: TimeInterval] = [:]
    /// The task making each `homeWork` version, by recording id.
    @ObservationIgnored private var homeTasks: [UUID: Task<Void, Never>] = [:]
    /// The mic was opened for this recording: its device notice ("Using X instead", the AirPods hint) is
    /// decided once the user commits to dictating, so fn combos and quick taps don't use it up.
    @ObservationIgnored private var deviceNoticeDue = false
    @ObservationIgnored private var announcedFallbacks: Set<String> = []
    @ObservationIgnored private var bluetoothHintQuota = DailyQuota(limit: 1)
    /// The notice of each job waiting for its local model (`postModelWaitNotice`), by job id.
    @ObservationIgnored private var waitNoticeIDs: [UUID: UUID] = [:]
    @ObservationIgnored private var isStarted = false
    /// The job whose recording is being finished by the current effect batch (its stop cue waits for the tail).
    @ObservationIgnored private var finishingJob: Job?
    @ObservationIgnored private var isTapAvailable = true
    @ObservationIgnored private var shortcutNoticeTask: Task<Void, Never>?

    private static let retainedLimit = 8
    /// Audio kept in memory for Undo and Retry, in seconds, past which the oldest recordings History also has on disk
    /// are let go (`retain`): an hour-long recording alone is 230 MB of samples.
    @ObservationIgnored var retainedSecondsLimit: TimeInterval = 30 * 60
    private static let undoMinimumDuration: TimeInterval = 1
    private static let saveCancelledMinimumDuration: TimeInterval = 20
    /// Speech a recording a key took over must hold to stay for Undo (`Input.discard`).
    private static let takenOverKeepsVoicedSeconds = 1.0
    /// The same failure again within this long updates its notice silently.
    static let repeatedFailureQuietPeriod: TimeInterval = 2
    /// What Undo does after a cancel, in the cancel notices.
    nonisolated static let undoResumesHint = "Undo keeps recording, hands-free."

    init(settings: AppSettings, recorder: AudioRecorder, transcription: TranscriptionService,
         models: ModelStore, account: OpenRouterAccount, history: HistoryStore, inserter: TextInserter,
         hotkeys: HotkeyMonitor, permissions: PermissionsCenter, sounds: SoundPlayer,
         pillModel: PillModel, toasts: ToastCenter) {
        self.settings = settings
        self.recorder = recorder
        self.transcription = transcription
        self.models = models
        self.account = account
        self.history = history
        self.inserter = inserter
        self.hotkeys = hotkeys
        self.permissions = permissions
        self.sounds = sounds
        self.pillModel = pillModel
        self.toasts = toasts
        self.captureDevice = recorder
        recorder.journalLabel = { [weak self] in
            self.map { ($0.effectiveEngine, $0.machine.mode ?? $0.recordingMode) }
        }
    }

    /// Wires hotkey, pill, recorder and toast callbacks.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        hotkeys.onEvent = { [weak self] event in self?.handle(event) }
        recorder.onEvent = { [weak self] event in self?.handleRecorderEvent(event) }
        pillModel.onClick = { [weak self] in self?.pillClicked() }
        pillModel.onStackClick = { [weak self] key in self?.stackedPillClicked(key) }
        pillModel.onToggle = { [weak self] toggle, dictation in self?.toggle(toggle, on: dictation) }
        pillModel.onStop = { [weak self] in self?.send(.pillStop) }
        pillModel.onCancel = { [weak self] in self?.pillCanceled() }
        pillModel.onContinue = { [weak self] in self?.continueWaiting() }
        pillModel.onPause = { [weak self] in self?.send(.pause) }
        pillModel.onSelectModel = { [weak self] choice in self?.selectModelForCurrentDictation(choice) }
        pillModel.onFieldConfirm = { [weak self] in self?.fieldConfirmed() }
        pillModel.onFieldClose = { [weak self] in self?.fieldClosed() }
        pillModel.onFieldEsc = { [weak self] in self?.escPressed() }
        // On the next turn: the field's window gives the keyboard back in the middle of a refresh.
        pillModel.onFieldFocus = { [weak self] _ in Task { self?.fieldFocusChanged() } }
        pillModel.unavailableReason = { [weak self] choice in self?.unavailableReason(choice) }
        toasts.onAction = { [weak self] notice, action in self?.perform(action, from: notice) }
        toasts.onNoticesChange = { [weak self] in self?.syncEscKey() }
        toasts.onSound = { [weak self] sound in self?.playCue(sound) }
        let previous = models.onDownloadFinished
        models.onDownloadFinished = { [weak self] model in
            previous?(model)
            self?.downloadFinished(model)
        }
        let previousFailure = models.onFailure
        models.onFailure = { [weak self] engine, error in
            previousFailure?(engine, error)
            self?.modelFailed(engine, error)
        }
        history.onRemove = { [weak self] ids in self?.entriesRemoved(ids) }
        clickAway?.onClickAway = { [weak self] in self?.clickedAway() }
        observeMicrophonePermission()
        stateDidChange()
    }

    /// The sticky "transcribe-thing can't hear you" toast lasts only until access is on, however it was turned on
    /// (the toast's button, the Hub, System Settings on its own).
    private func observeMicrophonePermission() {
        withObservationTracking {
            _ = permissions.microphone
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.permissions.microphone == .granted { self.dismissMicrophoneNotices() }
                self.observeMicrophonePermission()
            }
        }
    }

    private func dismissMicrophoneNotices() {
        toasts.dismiss(dedupeKey: Self.microphoneDeniedKey)
        toasts.dismiss(dedupeKey: "mic.request")
    }

    private static let microphoneDeniedKey = "error.\(AppError.microphonePermissionDenied.code)"

    // MARK: - Inputs

    func handle(_ event: HotkeyEvent) {
        switch event {
        case .pttDown:
            pressTakenByKey = false
            secondPressDownAt = nil
            if let released = talkKeyAim?.releasedAt, clock() - released < secondPressWindow {
                // The second press: a new dictation after all. The pills the first one made solid are dashed again.
                holdAgainWhatAimTookBack()
                endAim()
                send(.pttDown)
                if machine.mode == .pushToTalk { secondPressDownAt = clock() }
            } else if aimsAtDictationsOnTheirWay {
                aim()
            } else {
                endAim()
                send(.pttDown)
            }
        case .pttUp where pressIsAimed:
            releaseAim(interrupted: false)
        case .pttInterrupted where pressIsAimed:
            releaseAim(interrupted: true)
        case .pttUp where holdsRelease:
            // The press's key for the selection is still being decided: its release follows the decision.
            heldRelease = .pttUp
        case .pttInterrupted where holdsRelease:
            heldRelease = .pttInterrupted
        case .pttUp:
            pressTakenByKey = false
            if !releaseSecondPress() { send(.pttUp) }
        case .pttInterrupted:
            pressTakenByKey = false
            secondPressDownAt = nil
            send(.pttInterrupted)
        case .handsFreeToggle:
            // fn Space off an aimed press: hands-free starts at once, there's no mistaking it for a key of the aim.
            // A new dictation, as a second press is: dashed pills stay dashed.
            endPressAim()
            send(.handsFreeToggle)
        case .cancel:
            endPressAim()
            escPressed()
        case .pasteLast: pasteLast()
        case .cycleEngine: send(.cycleEngine)
        case .cycleEngineRepeat: repeatCycle()
        case .polish: shortcutPressed(.polish)
        case .send: shortcutPressed(.send)
        case .write: shortcutPressed(.write)
        case .toggleRepeat(let action):
            if let toggle = PillToggle(action) { shortcutRepeated(toggle) }
        case .toggleKeyUp: settleKeyFlips()
        case .heldForSelection(let action, let key):
            // Only Add to dictionary's key is held for the selection (Polish's comes as its toggle).
            guard action == .addToDictionary else { return }
            actOnceSelectionIsKnown(.addToDictionary(key))
        case .readAloud:
            readAloudPressed()
        case .readAloudUp:
            readAloudReleased()
        case .readerStop:
            readAloud?.stop()
        case .cardClose:
            if selectionRewrite?.isRunning == true {
                playCue(.cancel)
                settleSelectionRewrite()
            } else {
                closeUndoNotice()
            }
        }
    }

    /// The Switch model shortcut: the next model for the dictation being recorded, in the order of the lineup from
    /// the main model on (`ModelLineup.cycle`), back to the main model after the last.
    func cycleEngine() {
        send(.cycleEngine)
    }

    /// The pill's model menu (hands-free): `choice` for the dictation being recorded, any model of the cycle.
    func selectModelForCurrentDictation(_ choice: ModelChoice) {
        guard machine.isRecording else { return }
        let target: ModelChoice? = choice == settings.lineup.main ? nil : choice
        guard target != modelOverride else { return }
        if let target, let refusal = switchRefusal(target) {
            rejectSwitch(blocked: [(target, refusal)])
            return
        }
        switchModel(to: target)
        stateDidChange()
    }

    /// The model the dictation being recorded goes to: the one picked for it, else the main model.
    var effectiveChoice: ModelChoice { modelOverride ?? settings.lineup.main }

    /// The engine that hears it: `effectiveChoice`'s.
    var effectiveEngine: EngineID { effectiveChoice.engine }

    /// The Switch model shortcut can do something: the cycle has another model that can take this dictation now
    /// (the main model always can).
    var canSwitchModels: Bool {
        let lineup = settings.lineup
        return lineup.cycle.contains { $0 != effectiveChoice && ($0 == lineup.main || switchRefusal($0) == nil) }
    }

    /// The menu's "Finish Dictation", like the pill's Stop. A menu opened during hands-free can outlive it (fn
    /// finished it meanwhile): then it does nothing.
    func finishHandsFree() {
        send(.pillStop)
    }

    /// Discards the current recording (menu or pill X).
    func cancelCurrent() {
        send(.pillCancel)
    }

    /// A button of a pill's tray (`PillTray`): Send, Polish or Instruct for the dictation that pill shows, as their
    /// keys did.
    ///
    /// While it records: on Gemini Polish and Instruct go on or off for it, with their glyphs, and by key with
    /// their sounds. Off Gemini they move the dictation to Gemini when the lineup has it, or say where they work. Send
    /// goes on or off on any model, except with Instruct on: its text isn't pasted, so there's nothing to send.
    ///
    /// While it's processed on Gemini, Polish and Instruct send it again with the new prompt at once (the request
    /// under way is stopped, and its cost still counts): one click, one request. Send says whether Return follows its
    /// paste. On GigaAM Polish and Instruct do nothing (the pill shows them off and dimmed).
    func toggle(_ toggle: PillToggle, on dictation: PillDictation, byKey: Bool = false) {
        DiagnosticLog.shared.event(.dictation, byKey ? "key.toggle" : "pill.button", [
            "button": toggle.rawValue, "on": { if case .recording = dictation { "recording" } else { "processing" } }()])
        isTrayClick = !byKey
        defer { isTrayClick = false }
        applyToggle(toggle, on: dictation, byKey: byKey)
        stateDidChange()
    }

    /// `toggle` without its log line: a held key's autorepeats come here too. A key's flip of a dictation on its way
    /// has it sent again only once the key is up (`settleKeyFlips`).
    private func applyToggle(_ toggle: PillToggle, on dictation: PillDictation, byKey: Bool) {
        switch dictation {
        case .recording:
            guard machine.isRecording else { return }
            guard !dictatesIntoField else {
                send(.keyUsed)
                showKeyHint("No \(toggle.title) here: this goes into the field", symbol: toggle.symbolName)
                return
            }
            switch toggle {
            case .addInstructions:
                openField()
            case .pasteNow:
                // A recording has no text yet.
                return
            case .send:
                // On any model: it's about where the text goes, not what's written. Instruct's goes nowhere by itself.
                guard !isWriting else {
                    send(.keyUsed)
                    sayInstructIsNotSent()
                    return
                }
                send(.send)
            case .polish:
                // Off Gemini, text selected right now is what's polished; with none the dictation is.
                if !effectiveChoice.isGemini, selectionModel != nil {
                    actOnceSelectionIsKnown(.polish(byKey: byKey))
                } else {
                    toggleOnGemini(toggle)
                }
            case .polishInstructed, .write:
                toggleOnGemini(toggle)
            }
        case .processing(let key):
            guard let job = queue.first(where: { $0.key == key }), !job.isForField else { return }
            if toggle == .send, job.writes { return sayInstructIsNotSent() }
            // The dashed pill: its plane, or any of the keys, takes the click away back. Its Polish and Instruct
            // buttons only turn on, leaving it dashed.
            if job.isHeldByClick, byKey || toggle == .send {
                takeBackClickAway(of: job, by: toggle, byKey: byKey)
                return
            }
            self.toggle(toggle, of: job, resendsNow: !byKey)
        }
    }

    /// The Polish, Send or Instruct shortcut (fn P, fn ↩, fn I): what the pill's button does, for the dictation being
    /// recorded, or with none recording, the newest one on its way. There Polish and Instruct have it sent again once
    /// the key is up (`settleKeyFlips`): held down, the key flips them at every autorepeat, and one request goes with
    /// what was picked last.
    private func shortcutPressed(_ toggle: PillToggle) {
        if machine.isRecording {
            self.toggle(toggle, on: .recording, byKey: true)
        } else if let job = queue.last(where: { !$0.isForField }) {
            talkKeyAim?.usedKey = true
            // The press was for this key, which is for the newest alone: it takes that one's click away back itself,
            // and the others stay dashed.
            holdAgainWhatAimTookBack()
            self.toggle(toggle, on: .processing(job.key), byKey: true)
        }
    }

    /// The key held down: on and off again at every autorepeat, with its sound each time. Send on any model; Polish and
    /// Instruct while it records on Gemini (elsewhere the first press moved it there or said why not), and on a
    /// dictation on its way on Gemini.
    private func shortcutRepeated(_ toggle: PillToggle) {
        if machine.isRecording {
            guard !dictatesIntoField, toggle == .send ? !isWriting : effectiveChoice.isGemini else { return }
            applyToggle(toggle, on: .recording, byKey: true)
        } else if let job = queue.last(where: { !$0.isForField }) {
            applyToggle(toggle, on: .processing(job.key), byKey: true)
        }
        stateDidChange()
    }

    /// A key's flips of a dictation on its way are settled: it's sent again, once, if what's picked now isn't what its
    /// request went with.
    private func settleKeyFlips() {
        keyFlipTask?.cancel()
        keyFlipTask = nil
        guard let job = keyFlippedJob else { return }
        keyFlippedJob = nil
        guard queue.contains(where: { $0 === job }), job.recording != nil, job.sent != job.choice else { return }
        DiagnosticLog.shared.event(.dictation, "processing.resent", [
            "polish": job.polishes, "write": job.writes, "answered": job.outcome != nil])
        run(job)
        stateDidChange()
    }

    /// A key of the talk key's press can do something for `job` on its way: it's pressed off the talk key (fn P off fn,
    /// F5 P off F5) and `job` can take it (Polish and Instruct on Gemini, Send unless it's Instruct's, and all of them on
    /// a dashed pill, whose click away they take back).
    private func takesKey(_ toggle: PillToggle, for job: Job) -> Bool {
        guard let action = toggle.action, let talkKey = settings.shortcuts[.pushToTalk],
              settings.shortcuts[action]?.keyOnTalkKey(talkKey) != nil else { return false }
        switch toggle {
        case .pasteNow, .addInstructions: return false
        // On a dashed pill every one of them takes the click away back (`takeBackClickAway(of:by:byKey:)`).
        case .polish, .polishInstructed, .write: return job.engine.isGemini || job.isHeldByClick
        case .send: return !job.writes
        }
    }

    // MARK: - The talk key over dictations on their way

    /// The talk key pressed now records nothing: dictations are on their way and the newest can take a key of its press.
    /// Almost always that press is for fn ↩, fn P or fn I; a new dictation takes a second press. Over dashed pills it
    /// takes their click away back at once (`aim`). While an instruction waits in its field the press is for the field: it
    /// records at once (`dictatesIntoField`).
    var aimsAtDictationsOnTheirWay: Bool {
        guard !machine.isRecording, waitingJob == nil, let job = queue.last else { return false }
        return PillToggle.allCases.contains { takesKey($0, for: job) }
    }

    /// The press goes down. Dashed pills are solid from this moment: the person is back where they dictated. Their
    /// three ticks up come with the hint, in place of its light start, so that fn ↩, fn P and fn I keep to their own
    /// sound; their texts wait until it's known that no second press follows (`waitsForSecondPress`), which would
    /// make them dashed again.
    private func aim() {
        aimTask?.cancel()
        aimHintTask?.cancel()
        talkKeyAim = TalkKeyAim(tookBack: takeBackHeldClickAways())
        pressIsAimed = true
        let delay = secondPressHintDelay
        aimHintTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let aim = self.talkKeyAim, !aim.usedKey else { return }
            self.talkKeyAim?.hintDue = true
            self.playCue(aim.hintCue)
            self.stateDidChange()
        }
        DiagnosticLog.shared.event(.dictation, "talkKey.aimed")
        stateDidChange()
    }

    /// The aimed press let go. After a key of it, that was all; without one, a second press records for
    /// `secondPressWindow` (the tray keeps its keys meanwhile). Another key that ended the hold ends it all, and what
    /// was dashed is dashed again: that wasn't a tap of the talk key.
    private func releaseAim(interrupted: Bool) {
        pressIsAimed = false
        settleKeyFlips()
        guard var aim = talkKeyAim else { return }
        if interrupted || aim.usedKey {
            holdAgainWhatAimTookBack()
            endAim()
        } else {
            aimHintTask?.cancel()
            // Let go before the hint came: it comes now, with its sound.
            if !aim.hintDue { playCue(aim.hintCue) }
            aim.releasedAt = clock()
            talkKeyAim = aim
            let window = secondPressWindow
            aimTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(window))
                guard !Task.isCancelled, let self, self.talkKeyAim?.releasedAt != nil else { return }
                self.endAim()
                self.stateDidChange()
            }
        }
        stateDidChange()
    }

    /// The second press after an aimed one let go: held, it was push-to-talk and ends as one (false: send the release
    /// on). A tap means a new dictation all the same, so it isn't dropped as a stray tap would be: it goes on
    /// hands-free, on the model it started on (not hands-free's own: it's the same dictation, the key just isn't held),
    /// and a tap of the key finishes it, as hands-free's always does.
    private func releaseSecondPress() -> Bool {
        guard let downAt = secondPressDownAt else { return false }
        secondPressDownAt = nil
        guard machine.mode == .pushToTalk, clock() - downAt < machine.config.tapThreshold else { return false }
        DiagnosticLog.shared.event(.dictation, "talkKey.secondTapHandsFree")
        send(.handsFreeToggle, keepsModel: true)
        return true
    }

    /// The aimed press ended by its chord (fn Space, Esc): no release follows.
    private func endPressAim() {
        guard pressIsAimed || talkKeyAim != nil else { return }
        pressIsAimed = false
        settleKeyFlips()
        holdAgainWhatAimTookBack()
        endAim()
    }

    private func endAim() {
        aimTask?.cancel()
        aimTask = nil
        aimHintTask?.cancel()
        aimHintTask = nil
        talkKeyAim = nil
    }

    /// The bottom pill's tray buttons' shortcuts, shown over each while the pointer is on it: "fn ↩", "fn P", "fn T".
    private var toggleKeyLabels: [PillToggle: String] {
        var keys: [PillToggle: String] = [:]
        for toggle in PillToggle.allCases {
            if let action = toggle.action, let shortcut = settings.shortcuts[action] {
                keys[toggle] = ShortcutFormatter.compact(shortcut)
            }
        }
        return keys
    }

    /// `keepsModel`: going hands-free leaves the dictation on its model instead of switching to hands-free's own (a
    /// tapped second press, `releaseSecondPress`).
    func send(_ input: DictationMachine.Input, keepsModel: Bool = false) {
        let wasArming = machine.capture.isArming
        let wasHandsFree = machine.mode == .handsFree
        let wasRecording = machine.isRecording
        if let mode = machine.mode { recordingMode = mode }
        if let startedAt = machine.recordingStartedAt { recordedSeconds = (machine.pausedAt ?? clock()) - startedAt }
        let effects = machine.handle(input, now: clock())
        let startsRecording = !wasRecording && machine.isRecording
        if startsRecording {
            recordingGeneration &+= 1
            dictatesIntoField = waitingJob != nil
            // Every press starts with an empty equalizer: the meter still holds the last recording's levels,
            // and a refused press never opens the mic, whose start would clear them.
            pillModel.levelMeter.reset()
        }
        // Hands-free from the key or the pill; an Undo goes on with the model it had. Before the mic
        // opens, so what's checked is whether the hands-free model can take the dictation.
        let entersHandsFree = !wasHandsFree && machine.mode == .handsFree && !input.isResume
        if entersHandsFree, !keepsModel { switchToHandsFreeModel() }
        var startsAfterRefusal = false
        if let refusal = deferredRefusal {
            if entersHandsFree {
                // fn Space came after all: hands-free, on its own model if it switched to it. One that didn't (the
                // user picked the model meanwhile, or turned Polish on) is refused as the hold was.
                clearDeferredRefusal()
                if let failure = beginCapture() {
                    execute(machine.handle(.captureFailed(failure), now: clock()))
                } else {
                    execute(effects)
                    startsAfterRefusal = true
                }
            } else if effects.contains(where: \.transcribes) {
                // Released as a push-to-talk before the report was due: nothing was recorded, and this is why.
                clearDeferredRefusal()
                execute([.cancelCapture(keepForUndo: false, notify: false), .showPill(.rest),
                         .notice(.captureFailed(refusal))])
            } else {
                execute(effects)
            }
        } else if let refusal = pendingRefusal, wasArming, machine.isRecording, !machine.capture.isArming {
            // The user committed (arming confirmed or hands-free) but capture was refused at key-down: for the main
            // model, which hands-free may have just left for one that can start.
            pendingRefusal = nil
            if !entersHandsFree, handsFreeCouldTakeOver {
                deferredRefusal = refusal
                execute(effects)
                reportDeferredRefusal(after: machine.config.tapThreshold - machine.config.armingDelay)
            } else if let failure = entersHandsFree && modelOverride != nil ? beginCapture() : refusal {
                execute(machine.handle(.captureFailed(failure), now: clock()))
            } else {
                execute(effects)
            }
        } else {
            execute(effects)
        }
        if !machine.isRecording {
            pendingRefusal = nil
            // A tap is no dictation: nothing to report.
            clearDeferredRefusal()
            if heldKeys.isEmpty { heldRelease = nil }
            // The dictation is over (its job and any kept recording hold the choice): the next one starts on the
            // main model.
            if modelOverride != nil { modelOverride = nil }
            pickedModel = false
            if isPolishing { isPolishing = false }
            if isPolishInstructed { isPolishInstructed = false }
            if isWriting { isWriting = false }
            if writeSelection != nil { writeSelection = nil }
            writeSelectionKnown = false
            isFieldOpen = false
            fieldCameBack = false
            draft = nil
            dictatesIntoField = false
            if isSending { isSending = false }
        }
        // A hold the main model refused isn't a start (`deferredRefusal`); hands-free taking it over is.
        if (!wasRecording || wasArming) && deferredRefusal == nil || startsAfterRefusal,
           machine.capture.isListeningOrLocked {
            DiagnosticLog.shared.event(.dictation, "dictation.started", [
                "mode": machine.mode, "model": effectiveChoice, "engine": effectiveEngine, "polish": isPolishing,
                "send": isSending ? true : nil,
                "undo": input.isResume ? true : nil, "mic": recorder.lastChoice?.device.transport,
                // Dictations still on their way when this one started: their pills stand above its own.
                "alongside": queue.isEmpty && deliveringJob == nil ? nil : queue.count + (isDelivering ? 1 : 0)])
            // The model on this Mac goes cold while it's idle: it warms up while the person speaks.
            if effectiveEngine.isLocal { models.warmUpLocalIfIdle() }
        }
        stateDidChange()
    }

    private func pillClicked() {
        if let flashedAt = lastErrorFlashAt, clock() - flashedAt < 1.5 {
            if toasts.notices.isEmpty { openHub?(.home) }
            return
        }
        guard pillModel.phase != .processing else {
            // The dashed pill: a click away held its paste, and this click on the pill takes that back. A processing
            // pill takes no other click: the pointer is on it for its tray.
            if let job = pillJob, job.isHeldByClick { takeBackClickAway(of: job) }
            return
        }
        // The resting pill: hands-free, also while earlier dictations are still on their way.
        send(.pillClick)
    }

    /// A click on a dashed pill stacked above (`PillModel.onStackClick`): its click away is taken back.
    private func stackedPillClicked(_ key: UUID) {
        guard let job = queue.first(where: { $0.key == key }), job.isHeldByClick else { return }
        takeBackClickAway(of: job)
    }

    private func handleRecorderEvent(_ event: AudioRecorderEvent) {
        switch event {
        case .deviceLost:
            send(.deviceLost)
        case .failed(let error):
            send(.captureFailed(error))
        case .firstBuffer:
            sounds.captureStarted()
        case .configurationChanged:
            break
        }
    }

    // MARK: - Effects

    private func execute(_ effects: [DictationMachine.Effect]) {
        defer { finishingJob = nil }
        // Esc while the only job is already being pasted: nothing to cancel, so no cancel cue either.
        var nothingCancelled = false
        for effect in effects {
            switch effect {
            case .startCapture, .resumeCapture:
                guard let failure = beginCapture(continuing: effect == .resumeCapture ? resumeRequest : nil) else {
                    continue
                }
                if machine.capture.isArming {
                    pendingRefusal = failure
                    continue
                }
                // Hands-free starts are deliberate: report right away and skip the rest of this batch
                // (no lock sound or pill for a session that never started).
                execute(machine.handle(.captureFailed(failure), now: clock()))
                return
            case .pauseCapture:
                pauseCapture()
            case .continueCapture:
                guard let failure = continueCapture() else { continue }
                execute(machine.handle(.captureFailed(failure), now: clock()))
                return
            case .stopCaptureAndTranscribe(let mode):
                // A vanished device has no tail worth waiting for, and what it cut off is half a message: never sent.
                let deviceLost = effects.contains(.notice(.deviceLostTranscribing))
                finishCapture(tail: deviceLost ? 0 : AudioRecorder.stopTail, mode: mode, sends: !deviceLost)
            case .cancelCapture(let keepForUndo, let notify):
                cancelCapture(keepForUndo: keepForUndo, notify: notify)
            case .discardCapture:
                cancelCapture(keepForUndo: true, notify: true, onlyWithSpeech: true)
            case .showPill:
                refreshPill()
            case .playSound(let sound):
                if sound == .cancel, nothingCancelled { continue }
                // The mic refused this press at key-down: nothing records, so no start sound. The refusal itself
                // shows once the hold is confirmed (an fn combo shows nothing).
                if sound == .start, pendingRefusal != nil { continue }
                // Instruct's field opened from a hold goes on hands-free: a click on the tray makes no sound.
                if sound == .lock, isTrayClick { continue }
                if sound == .stop, let job = finishingJob {
                    // Played once the tail is captured, so the cue never lands in the recording.
                    job.playsStopCue = true
                } else {
                    playCue(sound)
                }
            case .schedule(let id, let after):
                schedule(id, after: after)
            case .cancelTimer(let id):
                cancelTimer(id)
            case .cancelNewestJob:
                nothingCancelled = !cancelNewestJob()
            case .notice(let kind):
                post(kind)
            case .cycleEngine:
                advanceEngine()
            case .polish:
                togglePolish()
            case .polishInstructed:
                togglePolishInstructed()
            case .write:
                toggleWrite()
            case .send:
                toggleSend()
            }
        }
    }

    /// Returns the reason capture can't start, or nil once the mic is live. `prefix`: the canceled recording
    /// this capture continues (Undo).
    private func beginCapture(continuing prefix: Recording? = nil) -> AppError? {
        if let refusal = captureRefusal() { return refusal }
        if captureDevice.isCapturing {
            guard prefix != nil else { return nil }
            // A stray capture would leave the kept audio out; start over with it.
            if let stray = captureDevice.cancel() { discardJournal(of: stray.id) }
        }
        do {
            // A reading goes quiet, so the mic doesn't hear it.
            readAloud?.pauseForDictation()
            try captureDevice.start(preferredDeviceUID: settings.microphoneUID, continuing: prefix)
            sounds.captureStarting(bluetooth: captureDevice.capturesFromBluetooth)
            continuing = prefix
            continuingMode = prefix == nil ? nil : resumeMode
            deviceNoticeDue = captureDevice === recorder
            // The recorder trusts the cached permission (TCC costs ~25 ms here); re-probe it off the main
            // thread, so access turned off since is refused at the next press.
            permissions.refresh()
            return nil
        } catch let error as AppError {
            return error
        } catch {
            return .microphoneNotResponding(error.localizedDescription)
        }
    }

    /// Checks made before the mic opens: permission and whether the dictation's engine can run at all.
    /// Downloading or loading models are fine: the job waits for them.
    func captureRefusal() -> AppError? {
        switch permissions.microphone {
        case .granted:
            break
        case .notDetermined, .denied:
            // PermissionsCenter reads TCC asynchronously (right after launch it may not know yet), and nothing
            // tells it when the user turns the mic on in System Settings while transcribe-thing stays in the background.
            guard microphoneAuthorizedNow() else { return .microphonePermissionDenied }
            permissions.refresh()
            dismissMicrophoneNotices()
        }
        let engine = effectiveEngine
        if engine.isLocal { return localRefusal(engine) }
        if transcription.provider(for: engine) == .vertexProxy, let proxy = transcription.proxy {
            switch proxy.keyStatus {
            case .invalid(let message):
                // As OpenRouter's below: a key fixed on the proxy since works again after the background check.
                proxy.refreshIfStale(maxAge: 30)
                return .vertexProxy(.keyRejected(message))
            case .failed where proxy.isKeyUnreadable: return .vertexProxy(.keyUnreadable)
            case .missing: return .vertexProxy(.notSetUp)
            case .checking, .valid, .noCredit, .offline, .failed: return nil
            }
        }
        switch account.status {
        case .missing: return .openRouterMissingKey
        case .invalid(let message):
            // Usually final, but a single request's 401 (a brief OpenRouter outage, a key re-enabled since)
            // shouldn't block Gemini for good: check the key in the background, the next press sees the answer.
            account.refreshIfStale(maxAge: 30)
            return .openRouterInvalidKey(message)
        case .failed where account.isKeyUnreadable: return .openRouterKeyUnreadable
        case .checking, .valid, .noCredit, .offline, .failed: return nil
        }
    }

    /// Why the local model `engine` can't take a dictation at all, or nil when the job can wait for it (downloading,
    /// installed, loading, ready, no disk scan yet) or load it once more (a failed load).
    private func localRefusal(_ engine: EngineID) -> AppError? {
        switch models.state(of: engine) {
        case .notInstalled where !models.hasScannedDisk:
            // Launch: the first disk scan hasn't landed yet. The job waits for it.
            return nil
        case .notInstalled: return .modelNotDownloaded(engine)
        case .failed(let message):
            switch models.lastErrors[engine] {
            case .modelLoadFailed?:
                // The files are complete: the job loads the model once more before giving up, and a failure then
                // keeps the recording for Retry.
                return nil
            case let error?:
                // A failed download keeps its own error (Try Again, Manage Storage).
                return error
            case nil:
                return .modelLoadFailed(engine, message)
            }
        case .downloading, .installed, .preparing, .ready: return nil
        }
    }

    /// The pill's Pause: the mic closes (its light goes out, AirPods go back to playing), and what was recorded waits as a
    /// canceled recording does for Undo, its journal on disk included.
    private func pauseCapture() {
        let recording = (captureDevice.isCapturing ? captureDevice.cancel() : nil) ?? continuing
        pausedCapture = (recording, continuingMode)
        continuing = nil
        continuingMode = nil
        DiagnosticLog.shared.event(.dictation, "dictation.paused", ["seconds": recording?.duration])
    }

    /// Records on from where it was paused, or says why it can't: the audio so far is then kept for Undo, as when the mic
    /// of a dictation brought back fails (`cancelCapture`).
    private func continueCapture() -> AppError? {
        guard let paused = pausedCapture else { return nil }
        pausedCapture = nil
        if let failure = beginCapture(continuing: paused.recording) {
            continuing = paused.recording
            return failure
        }
        continuingMode = paused.mode
        DiagnosticLog.shared.event(.dictation, "dictation.unpaused")
        return nil
    }

    /// Queues the job right away (FIFO order is decided at release), then waits for the recorder's tail.
    private func finishCapture(tail: TimeInterval, mode: DictationMachine.Mode, sends: Bool = true) {
        let paused = pausedCapture
        pausedCapture = nil
        let resumedID = paused?.recording?.id ?? continuing?.id
        let resumedMode = paused?.mode ?? continuingMode
        continuing = nil
        continuingMode = nil
        guard captureDevice.isCapturing || paused?.recording != nil else {
            // Paused before anything was said, then finished.
            if paused != nil { reportNoSpeech(model: effectiveChoice) }
            return
        }
        // A resumed dictation keeps the canceled recording's id, already while its tail is captured.
        let job = Job(recording: nil, engine: effectiveEngine, id: resumedID)
        // Home's Continue pastes by the rules of how the dictation was first dictated.
        job.mode = resumedMode ?? mode
        // The main model may have changed under it (Models, a notice's "Use GigaAM v3"): only Gemini polishes.
        job.polishes = isPolishing && effectiveChoice.isGemini
        job.polishInstructed = job.polishes && isPolishInstructed
        job.writes = isWriting && effectiveChoice.isGemini
        job.writeSelection = job.writes ? writeSelection : nil
        job.sends = isSending && sends && !job.writes
        // The field is open: nothing is sent until its check. An addition goes into the field of the one that waits.
        job.draft = isFieldOpen && job.writes ? draft : nil
        job.closedDraft = job.draft == nil ? draft : nil
        job.waitsForCheck = job.draft != nil
        job.target = dictatesIntoField ? waitingJob?.draft : nil
        job.seconds = recordedSeconds
        job.stoppedAt = clock()
        queue.append(job)
        _ = machine.handle(.jobStarted, now: clock())
        finishingJob = job
        if let recording = paused?.recording {
            // Finished while paused: it's all here. On the next turn, once the stop cue is the job's to play.
            Task { [weak self] in self?.captured(recording, for: job) }
            return
        }
        let device = captureDevice
        // Immediate: the recorder must stop counting as capturing before this returns, or a quick
        // re-press would find the mic "busy" and never start the next recording.
        Task.immediate { [weak self] in
            let recording = await device.finish(tail: tail)
            self?.captured(recording, for: job)
        }
    }

    private func captured(_ recording: Recording, for job: Job) {
        if job.isCancelled {
            // Esc during the tail: the job already left the queue and the cancel cue has played.
            keepCancelled(recording, of: job)
            return
        }
        // Only now that the tail is captured: the cue stays out of the recording.
        if job.playsStopCue { playCue(.stop) }
        DiagnosticLog.shared.event(.dictation, "dictation.stopped", [
            "seconds": recording.duration, "voiced": recording.speech.voicedSeconds,
            "peakDBFS": (Double(recording.speech.peakDBFS) * 10).rounded() / 10])
        job.recording = recording
        if !job.waitsForCheck { sendOff(job, recording) }
        stateDidChange()
    }

    /// The recording goes to its model, unless it's flat and nothing was typed beside it.
    private func sendOff(_ job: Job, _ recording: Recording) {
        guard job.draft?.addition != nil || passesPreflight(recording) else {
            DiagnosticLog.shared.event(.dictation, "job.finished", [
                "engine": job.engine, "outcome": "silent", "sent": false])
            discardJournal(of: recording.id)
            queue.removeAll { $0 === job }
            _ = machine.handle(.jobEnded, now: clock())
            drain()
            return
        }
        run(job)
    }

    /// Rejects a flat recording (a muted, disconnected or blocked mic) before any engine sees it. Anything else goes
    /// to the model, however little of it sounds like speech: in a noisy café the model hears a voice a level check
    /// takes for noise, and it says itself when it heard none ("No speech detected").
    private func passesPreflight(_ recording: Recording) -> Bool {
        guard recording.speech.isSilent else { return true }
        postFailure(AppError.microphoneSilent.notice(recordingID: nil, fallbackEngine: nil))
        flashError()
        return false
    }

    /// "No speech detected", every time: said inside the pill, in place of the error glyph and without the shake.
    /// With no pill at all (Never mode) it is the quiet info notice instead. Shared by recordings the recorder
    /// finds speechless and engines that answer with no text. The pill wears `model`'s ring, as the dictation did.
    private func reportNoSpeech(model: ModelChoice?) {
        if settings.pillMode == .never {
            postFailure(AppError.noSpeech.notice(recordingID: nil, fallbackEngine: nil))
        }
        flashError(message: PillMetrics.noSpeechText, model: model)
    }

    /// `onlyWithSpeech`: a key took the recording over (`Input.discard`), so it's kept only if the user had said
    /// something in it; a hold that was only the way to the key goes without a trace.
    private func cancelCapture(keepForUndo: Bool, notify: Bool, onlyWithSpeech: Bool = false) {
        let resumed = continuing
        continuing = nil
        continuingMode = nil
        let recording = captureDevice.isCapturing ? captureDevice.cancel() : pausedCapture?.recording
        pausedCapture = nil
        let keepForUndo = keepForUndo
            && !(onlyWithSpeech && (recording?.speech.voicedSeconds ?? 0) < Self.takenOverKeepsVoicedSeconds)
        // "Dictation stopped · Undo" offers this recording or nothing, never an older one still retained.
        if keepForUndo { lastCancelledID = nil }
        if keepForUndo {
            DiagnosticLog.shared.event(.dictation, "dictation.canceled",
                                       ["seconds": recording?.duration, "voiced": recording?.speech.voicedSeconds])
            guard let recording else { return }
            keepCancelled(recording, engine: effectiveEngine, mode: recordingMode, polishes: isPolishing,
                          writing: writing, draft: isFieldOpen ? draft : nil,
                          target: dictatesIntoField ? waitingJob?.draft : nil, sends: isSending, notify: notify)
        } else if let resumed {
            // A resumed dictation whose mic failed: its audio (the kept part at least) stays for another Undo.
            keepCancelled(recording ?? resumed, engine: effectiveEngine, mode: recordingMode,
                          polishes: isPolishing, writing: writing, draft: isFieldOpen ? draft : nil,
                          target: dictatesIntoField ? waitingJob?.draft : nil, sends: isSending, notify: true)
        } else if let recording {
            discardJournal(of: recording.id)
        }
    }

    /// Keeps a canceled recording for Undo (and in history when it's long). Only one History keeps is kept on disk:
    /// the rest is the user's to Undo while the app runs, not to find again after a crash.
    /// What was typed in the field is kept however short the recording is.
    private func keepCancelled(_ recording: Recording, engine: EngineID, mode: DictationMachine.Mode,
                               polishes: Bool = false, writing: String? = nil, draft: InstructionDraft? = nil,
                               waited: Bool = false, target: InstructionDraft? = nil, sends: Bool = false,
                               notify: Bool) {
        guard recording.duration >= Self.undoMinimumDuration || draft?.addition != nil else {
            discardJournal(of: recording.id)
            return
        }
        retain(recording)
        cancelledEngines[recording.id] = engine
        if polishes { polishIDs.insert(recording.id) } else { polishIDs.remove(recording.id) }
        writeSelections[recording.id] = writing
        drafts[recording.id] = draft
        if waited { waitedIDs.insert(recording.id) } else { waitedIDs.remove(recording.id) }
        fieldTargets[recording.id] = target
        if sends { sendIDs.insert(recording.id) } else { sendIDs.remove(recording.id) }
        lastCancelledID = recording.id
        if let row = interruptedRow(recording.id) {
            // Home's Continue, canceled: the row stays one to continue, with all that's recorded so far and its own
            // mode, and Undo records on as Continue would.
            keepInterrupted(row, recording)
        } else if recording.duration >= Self.saveCancelledMinimumDuration {
            let file = history.saveAudio(recording)
            history.upsert(TranscriptEntry(
                id: recording.id, createdAt: recording.startedAt, text: "", engine: engine,
                status: .cancelled, audioDuration: recording.duration, voicedSeconds: recording.speech.voicedSeconds,
                mode: mode, audioFileName: file))
        } else {
            discardJournal(of: recording.id)
        }
        guard notify else { return }
        postCanceled(recording)
    }

    /// A dictation canceled on its way, or while it waited for its field's check.
    private func keepCancelled(_ recording: Recording, of job: Job) {
        keepCancelled(recording, engine: job.engine, mode: job.mode, polishes: job.polishes, writing: job.writing,
                      draft: job.draft, waited: job.waitsForCheck, target: job.target, sends: job.sends,
                      notify: !job.isDropped)
    }

    /// The History row of `id` when it's a dictation the app quit during (`TranscriptEntry.interruption`): whatever
    /// becomes of its Continue or Transcribe short of a transcript leaves it one to continue (`keepInterrupted`).
    private func interruptedRow(_ id: UUID) -> TranscriptEntry? {
        history.entry(id: id).flatMap { $0.status == .failed && $0.interruption != nil ? $0 : nil }
    }

    /// An interrupted row stays one to continue, its message and mode as they were, with all of `recording` (what was
    /// recorded on, too). `failure`: why a transcription of it didn't come, said under the row (`homeFailures`) above
    /// its Continue and Transcribe; `modelAnswer`: the model's empty answer, for the row's tooltip.
    private func keepInterrupted(_ row: TranscriptEntry, _ recording: Recording,
                                 failure: (kind: TranscriptVersionKind, error: AppError?)? = nil,
                                 modelAnswer: String? = nil) {
        var row = row
        row.audioDuration = recording.duration
        row.voicedSeconds = recording.speech.voicedSeconds
        row.audioFileName = history.saveAudio(recording) ?? row.audioFileName
        row.modelAnswer = modelAnswer
        history.upsert(row)
        guard let failure else { return }
        homeFailures[row.id] = HomeFailure(kind: failure.kind,
                                           reason: Self.homeFailureReason(failure.error, making: failure.kind))
        Log.engine.info("An interrupted dictation's transcription didn't come; its row stays to continue")
    }

    /// "Dictation canceled · Undo", nothing more (a long enough recording is in History too). After an Undo that
    /// couldn't pick the recording up, `note` says why. Only its button brings the recording back: the talk key
    /// always starts a new dictation, the notice staying up.
    private func postCanceled(_ recording: Recording, note: String? = nil) {
        toasts.post(Self.canceledNotice(recordingID: recording.id, note: note,
                                        isInstruction: waitedIDs.contains(recording.id)))
    }

    nonisolated static let canceledNoticeKey = "dictation.canceled"

    /// "Dictation canceled · Undo" (`postCanceled`). `isInstruction`: it was recorded, and waited for its field's check.
    nonisolated static func canceledNotice(recordingID: UUID?, note: String? = nil, isInstruction: Bool = false) -> Notice {
        Notice(dedupeKey: canceledNoticeKey, style: .info, symbol: "xmark.circle",
               title: isInstruction ? "Instruction canceled" : "Dictation canceled",
               body: note, actions: [undoAction],
               lifetime: .seconds(note == nil ? 6 : 10), recordingID: recordingID)
    }

    /// A dictation's recording that ends here without History keeping it (thrown away, or kept in memory for Undo
    /// only): its journal goes, or the next launch would bring it back as a failed entry. Every recording that
    /// leaves the recorder ends either here or in `HistoryStore.saveAudio`, which removes its journal once saved.
    private func discardJournal(of id: UUID) {
        history.discardJournal(of: id)
    }

    /// Posts a failure notice; the same failure again within `repeatedFailureQuietPeriod` of its last sound
    /// replaces the notice without replaying the sound.
    private func postFailure(_ notice: Notice) {
        var notice = notice
        if notice.sound != nil {
            let now = clock()
            if let last = failureCueTimes[notice.dedupeKey], now - last < Self.repeatedFailureQuietPeriod {
                notice.sound = nil
            } else {
                failureCueTimes[notice.dedupeKey] = now
            }
        }
        toasts.post(notice)
    }

    /// A toggle's sound, for its key: the eyes are on the text then. A click on the tray's button is seen on it, under
    /// the pointer, and makes none (as the player's Summary).
    private func playToggleCue(_ sound: SoundEffect) {
        if !isTrayClick { playCue(sound) }
    }

    private func playCue(_ sound: SoundEffect) {
        if let playCueOverride { playCueOverride(sound) } else { sounds.play(sound) }
        // Cues that play while the mic is open (start/lock pings, a model switch's tick, a notice's alert) stay out
        // of what the engine hears.
        guard captureDevice.isCapturing else { return }
        captureDevice.duckRecording(from: ProcessInfo.processInfo.systemUptime, duration: sounds.duration(of: sound))
    }

    /// Row 4 (selected mic unavailable) and row 10 (Bluetooth mic in use) of the error catalog.
    private func deviceNotice(for choice: InputDeviceChoice?) -> Notice? {
        guard let choice else { return nil }
        switch choice.reason {
        case .fallback(let missingUID):
            let key = missingUID ?? "default"
            guard !announcedFallbacks.contains(key) else { return nil }
            announcedFallbacks.insert(key)
            let missing = missingUID.flatMap { devices?.device(uid: $0)?.name } ?? "Your microphone"
            return Notice(dedupeKey: "mic.fallback", style: .warning, symbol: "mic.badge.xmark",
                          title: "Using \(choice.device.name) instead",
                          body: "\(missing) isn’t available right now.",
                          actions: [NoticeAction(title: "Choose Mic", kind: .chooseMicrophone, isPrimary: true)],
                          lifetime: .seconds(8), sound: .alert)
        case .selected, .systemDefault:
            guard choice.device.isBluetooth, devices?.builtInDevice?.isAvailable == true,
                  bluetoothHintQuota.take() else { return nil }
            return Notice(dedupeKey: "mic.bluetooth", style: .info, symbol: "airpods",
                          title: "AirPods aren’t great for dictation",
                          body: "The built-in mic starts faster and catches more words.",
                          actions: [NoticeAction(title: "Use Built-in Mic", kind: .useBuiltInMicrophone, isPrimary: true)],
                          // A tip, not a warning: no sound.
                          lifetime: .seconds(10))
        }
    }

    // MARK: - Timers

    private func schedule(_ id: DictationMachine.TimerID, after delay: TimeInterval) {
        cancelTimer(id)
        guard runsTimers else { return }
        let token = UUID()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled, let self, self.timers[id]?.token == token else { return }
            self.timers[id] = nil
            self.timerFired(id)
        }
        timers[id] = (token, task)
    }

    private func cancelTimer(_ id: DictationMachine.TimerID) {
        timers.removeValue(forKey: id)?.task.cancel()
    }

    private func timerFired(_ id: DictationMachine.TimerID) {
        send(.timer(id))
    }

    // MARK: - Jobs (concurrent transcription, FIFO delivery)

    fileprivate enum Outcome {
        case success(TranscriptResult)
        case failure(AppError)
    }

    @MainActor
    fileprivate final class Job {
        /// nil while the recorder is still capturing the tail.
        var recording: Recording?
        var engine: EngineID
        var outcome: Outcome?
        var task: Task<Void, Never>?
        var hintTask: Task<Void, Never>?
        var generation = 0
        var playsStopCue = false
        var isCancelled = false
        /// An addition canceled along with its field (`fieldClosed`): no notice says so.
        var isDropped = false
        /// A polished dictation (`Polish`): its audio goes to Gemini with Polish's prompt.
        var polishes = false
        /// Polish with an instruction said in the dictation (the menu over the pill's wand): Polish's prompt, told to
        /// follow it (`Polish.instructedPrompt`). Only with `polishes`.
        var polishInstructed = false
        /// A written dictation (`Write`): its audio goes to Gemini as notes for a text, never with Polish.
        var writes = false
        /// The text selected as Write came on: what's said changes it, and the answer replaces it.
        var writeSelection: String?
        /// What Undo and Retry need to write it again (`writeSelections`): its selection, "" with none; nil when it isn't
        /// Instruct's.
        var writing: String? { writes ? writeSelection ?? "" : nil }
        /// Instruct's field for additional instructions was open as it was recorded: what's in it goes with the request.
        var draft: InstructionDraft?
        /// What was in that field as its X closed it: not sent, and back in the field should it open again.
        var closedDraft: InstructionDraft?
        /// Recorded, and not sent yet: it waits for that field's check.
        var waitsForCheck = false
        /// An addition: its text goes into this field, if the instruction it's for still waits.
        var target: InstructionDraft?
        /// It waits in the field or goes into it: no key or tray button changes it, and no click away holds it.
        var isForField: Bool { waitsForCheck || target != nil }
        /// How long it was recorded.
        var seconds: TimeInterval = 0
        /// When its recording was stopped (`clock`); nil for one brought back.
        var stoppedAt: TimeInterval?
        /// A sent dictation (`Send`): Return once its text is pasted where the user is typing.
        var sends = false
        /// Paste now was clicked on its tray: it's pasted as soon as its text is there, ahead of older dictations.
        var pastesNow = false
        /// Its text came while an older dictation's wasn't pasted yet, so it waited (`drain`): its pill says "ready".
        var waited = false
        /// Who it is to its pill, from the stop to the paste: `id` changes once the recorder hands over the audio.
        let key = UUID()
        /// Its place among dictations, in the order they were made: the pills stand in it, whatever is pasted first.
        let order: Int
        private static var made = 0
        /// The user clicked away from the app while it was processed (`clickedAway`): its text comes up on a card, never
        /// pasted, unless a click on the dashed pill takes that back (`takeBackClickAway`).
        var isHeldByClick = false
        /// That click turned Send off: the dashed pill's tray stays out, and taking the click back turns it on again.
        var sendOffByClick = false
        /// What Gemini writes for it instead of its transcript, if anything.
        var rewrite: TranscriptVersionKind? {
            DictationController.rewriteKind(polishes: polishes, writes: writes, by: engine)
        }
        /// Held or hands-free: its paste follows General → Pasting's rules for that.
        var mode: DictationMachine.Mode = .pushToTalk
        /// Polish and Instruct as its request under way (or its answer waiting) asked for them; nil before one went.
        /// The pill's buttons change `polishes` and `writes` while it's processed, and it goes again at once.
        var sent: Choice?
        var choice: Choice {
            Choice(polishes: polishes, writes: writes, instructed: polishInstructed)
        }
        /// Generations Gemini named for the request under way, and those of requests stopped before (sent again with
        /// Polish): what these cost is added to the version that lands.
        var attemptGenerations: [String] = []
        var stoppedGenerations: [String] = []
        /// How many tokens its model is thinking or writing, as far as the stream shows (`streamed(_:for:)`): nil until
        /// the first streamed character, and always for GigaAM. The processing pill shows the newest job's.
        var count: PillTokenCount?
        /// How characters of the stream under way turn into that count, learned from History for its model.
        var estimate = TokenEstimate()
        private let placeholderID: UUID

        /// `id`: the id the recording will have (a resumed dictation's), when it is known before the audio is.
        init(recording: Recording?, engine: EngineID, id: UUID? = nil) {
            self.recording = recording
            self.engine = engine
            self.placeholderID = id ?? UUID()
            Self.made += 1
            self.order = Self.made
        }

        /// The recording's id once it exists (history, retry and undo all key on it).
        var id: UUID { recording?.id ?? placeholderID }

        func stop() {
            task?.cancel()
            hintTask?.cancel()
        }

        /// Polish and Instruct, for a dictation's request.
        struct Choice: Equatable {
            var polishes: Bool
            var writes = false
            var instructed = false
        }
    }

    /// Starts transcribing right away; the result is pasted at the cursor after every older job's. A
    /// recording that is already queued, being delivered, being recorded on or worked on from Home is never queued
    /// twice.
    /// `polishes`, `writing`: a polished or Instruct's dictation (with the text selected for it, "" with none), picked
    /// up again; `mode`: how it was dictated.
    /// `draft`: what was in Instruct's field, sent along; with `waits`, nothing is sent until that field's check, as
    /// before it was canceled. `target`: the field it was dictated into.
    func enqueue(_ recording: Recording, engine: EngineID, polishes: Bool = false, writing: String? = nil,
                 draft: InstructionDraft? = nil, waits: Bool = false, target: InstructionDraft? = nil,
                 mode: DictationMachine.Mode = .pushToTalk) {
        guard !isInFlight(recording.id) else { return }
        let job = Job(recording: recording, engine: engine)
        job.mode = mode
        job.seconds = recording.duration
        job.polishes = polishes && engine.isGemini
        if let writing, engine.isGemini {
            job.writes = true
            job.writeSelection = writing.isEmpty ? nil : writing
            job.draft = draft
            job.waitsForCheck = waits && draft != nil
        }
        if let target, waitingJob?.draft === target { job.target = target }
        queue.append(job)
        _ = machine.handle(.jobStarted, now: clock())
        if !job.waitsForCheck { run(job) }
        stateDidChange()
    }

    private func run(_ job: Job) {
        guard let recording = job.recording else { return }
        // Its paste puts the clipboard back: that is read while the dictation is transcribed, not at the ⌘V.
        inserter.prepareToPaste()
        job.stop()
        // A request that went before is stopped (or its answer dropped): what it cost counts for this dictation too.
        job.stoppedGenerations += job.attemptGenerations
        job.attemptGenerations = []
        job.generation += 1
        job.outcome = nil
        // Asked again (Polish, Instruct): Paste now and "ready" were for the text it had.
        job.pastesNow = false
        job.waited = false
        job.sent = job.choice
        let generation = job.generation
        let engine = job.engine
        job.count = nil
        job.estimate = TokenEstimate.learned(from: history.entries, modelID: engine.openRouterModelID)
        // Only a streamed answer has tokens to count: Gemini's (GigaAM has none).
        let progress = engine.isGemini ? streamProgress(for: job, generation: generation) : nil
        let generations: @Sendable (String) -> Void = { [weak self] id in
            Task { @MainActor [weak self] in self?.generationNamed(id, for: job, attempt: generation) }
        }
        let rewrite = job.rewrite
        let prompt = rewrite.flatMap {
            geminiPrompt(for: $0, selection: job.writeSelection, addition: job.draft?.addition,
                         instructed: job.polishes && job.polishInstructed)
        }
        // Race requests as it is when this attempt starts: a re-send reads it again.
        let hedge = settings.raceRequests.hedge
        job.task = Task { [weak self] in
            guard let self else { return }
            var outcome = await self.transcribe(recording, engine: engine, prompt: prompt, hedge: hedge,
                                                progress: progress, generations: generations)
            guard !Task.isCancelled, job.generation == generation else { return }
            if rewrite?.answersInMessageTags == true, case .success(var result) = outcome {
                // Once, from the whole answer: the client already took the message out of its tags, and read again a
                // message of "No speech." would come out empty.
                let answer = result.rawAnswer ?? result.text
                result.rawAnswer = answer
                result.text = Polish.message(from: answer)
                outcome = .success(result)
            }
            job.outcome = outcome
            job.hintTask?.cancel()
            self.dismissWaitNotice(for: job.id)
            self.drain()
        }
        // A cloud model that takes long is simply at work (Esc cancels it); only a local model that isn't there yet
        // is worth a word.
        guard engine.isLocal else { return }
        let hintDelay = waitNoticeDelayOverride ?? Self.modelWaitNoticeDelay
        job.hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(hintDelay))
            guard !Task.isCancelled, let self, job.outcome == nil, job.generation == generation else { return }
            self.postModelWaitNotice(for: job)
        }
    }

    /// Gemini named a generation of the dictation's request `attempt`: one of the request under way, or of one stopped
    /// since (its name came late).
    private func generationNamed(_ id: String, for job: Job, attempt: Int) {
        if job.generation == attempt {
            job.attemptGenerations.append(id)
        } else {
            job.stoppedGenerations.append(id)
        }
    }

    /// Where a dictation job's stream reports how far it has come: to the main actor, and on to the pill while the
    /// job still runs this attempt (`generation`).
    private func streamProgress(for job: Job, generation: Int) -> @Sendable (ChatStreamProgress) -> Void {
        { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, job.generation == generation else { return }
                self.streamed(progress, for: job.id)
            }
        }
    }

    /// A dictation's stream has come this far: its count, for the processing pill. Only a streamed request counts:
    /// Gemini's. Ignored once the job has its outcome or isn't queued any more (canceled, delivered), and for anything
    /// else (Home's work never counts).
    func streamed(_ progress: ChatStreamProgress, for id: UUID) {
        guard let job = queue.first(where: { $0.id == id }), job.outcome == nil,
              job.engine.isGemini else { return }
        job.count = job.estimate.count(for: progress)
        refreshPill()
    }

    /// `background`: Home's work, which lets dictations have the local model first. `progress`: a dictation's, for
    /// the pill (Home never passes one).
    /// `prompt`: another prompt for Gemini (Polish's, Instruct's: `geminiPrompt(for:)`).
    /// `hedge`: a dictation's cloud request goes 2 or 3 times at once when Race requests says so (`CloudHedge.race`);
    /// Home's never does.
    /// `generations`: a dictation's, which hears the generations Gemini names (`TranscriptionService.transcribe`).
    private func transcribe(_ recording: Recording, engine: EngineID, prompt: String? = nil, background: Bool = false,
                            hedge: CloudHedge? = nil,
                            progress: (@Sendable (ChatStreamProgress) -> Void)? = nil,
                            generations: (@Sendable (String) -> Void)? = nil) async -> Outcome {
        do {
            let overridden = requestOverride != nil || transcribeOverride != nil
            if engine.isLocal, !overridden, let model = models.model(for: engine) {
                try await waitForLocalModel(model)
            }
            let result: TranscriptResult
            if let requestOverride {
                result = try await requestOverride(recording, engine, prompt, generations ?? { _ in })
            } else if let transcribeOverride {
                result = try await transcribeOverride(recording, engine)
            } else {
                result = try await transcription.transcribe(recording, engine: engine, prompt: prompt, hedge: hedge,
                                                            background: background, progress: progress,
                                                            generations: generations)
            }
            return .success(result)
        } catch let error as AppError {
            return .failure(error)
        } catch is CancellationError {
            return .failure(.engineFailed(engine, "Canceled"))
        } catch {
            return .failure(.engineFailed(engine, error.localizedDescription))
        }
    }

    /// Why the OpenRouter key can't pay for a request right now, as far as the account knows (nil while it may: a
    /// check in progress, offline, a failed check). Switch model and Polish ask before any round trip.
    private var openRouterKeyProblem: AppError? {
        switch account.status {
        case .missing: .openRouterMissingKey
        case .invalid(let message): .openRouterInvalidKey(message)
        case .noCredit where account.status.isKeyLimitReached: .openRouterKeyLimit("")
        case .noCredit: .openRouterNoCredits("")
        case .failed where account.isKeyUnreadable: .openRouterKeyUnreadable
        case .checking, .valid, .offline, .failed: nil
        }
    }

    /// Why the custom endpoint can't take a request right now, as far as its account knows (nil while it may).
    private var vertexProxyKeyProblem: AppError? {
        guard let proxy = transcription.proxy else { return nil }
        let status = proxy.keyStatus
        return switch status {
        case .invalid(let message): .vertexProxy(.keyRejected(message))
        case .noCredit: .vertexProxy(.spendLimit(""))
        case .failed where proxy.isKeyUnreadable: .vertexProxy(.keyUnreadable)
        case .missing: .vertexProxy(.notSetUp)
        case .checking, .valid, .offline, .failed: nil
        }
    }

    /// Why the key `engine`'s requests go with can't pay for one now: the custom endpoint's for Gemini while it routes
    /// Gemini, else OpenRouter's. nil for a local engine.
    private func keyProblem(for engine: EngineID) -> AppError? {
        switch transcription.provider(for: engine) {
        case nil: nil
        case .vertexProxy?: vertexProxyKeyProblem
        case .openRouter?: openRouterKeyProblem
        }
    }

    /// How long a dictation waits for a local model that is still downloading or loading before a notice says so
    /// and offers another model.
    nonisolated static let modelWaitNoticeDelay: TimeInterval = 3

    /// A model still downloading can't transcribe yet: wait for it (Esc cancels a dictation, Cancel Home's work).
    private func waitForLocalModel(_ model: LocalModel) async throws {
        while true {
            try Task.checkCancellation()
            // Right after launch every model reads as not installed until the first disk scan lands.
            guard models.hasScannedDisk else {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            switch models.state(model: model) {
            case .downloading:
                try await Task.sleep(for: .milliseconds(300))
            case .installed:
                models.prepare(model: model)
                return
            case .notInstalled:
                throw AppError.modelNotDownloaded(model.engine)
            case .preparing, .ready, .failed:
                return
            }
        }
    }

    /// Pastes the oldest dictation once its text is there, then the next: in the order they were recorded, also while
    /// a newer one records (into the field in front, as each would have been). One whose Paste now was clicked goes
    /// ahead of them, and so does Instruct's text, which comes up on a card and is pasted nowhere, and an addition's, which
    /// goes into the field of the instruction that waits. That one itself holds nobody up. With the keyboard in the field
    /// nothing is pasted: it would land there (`fieldFocusChanged`).
    private func drain() {
        defer { stateDidChange() }
        let addition = queue.first { $0.target != nil }
        let next = isDelivering ? nil : queue.first(where: {
            ($0.pastesNow || $0.writes || $0 === addition) && $0.outcome != nil
        }) ?? queue.first { !$0.waitsForCheck }
        // What has its answer but isn't pasted now waits for an older one: its pill says "ready" until it's gone.
        for job in queue where job.outcome != nil && job !== next { job.waited = true }
        guard let head = next, let outcome = head.outcome else { return }
        if waitsForSecondPress(head) {
            textWaitedForSecondPress = true
            return
        }
        if pillModel.isFieldFocused, case .success = outcome, !head.writes, !head.isHeldByClick, head.target == nil {
            head.waited = true
            head.pastesNow = false
            textWaitsForField = true
            return
        }
        deliveringJob = head
        queue.removeAll { $0 === head }
        Task { [weak self] in
            guard let self else { return }
            await self.deliver(head, outcome)
            self.deliveringJob = nil
            _ = self.machine.handle(.jobEnded, now: self.clock())
            self.drain()
        }
    }

    private var isDelivering: Bool { deliveringJob != nil }

    /// Queued, being delivered, being recorded on again (Undo, Home's Continue), or worked on from Home.
    func isInFlight(_ id: UUID) -> Bool {
        queue.contains { $0.id == id } || deliveringJob?.id == id || continuing?.id == id || homeWork[id] != nil
            || startingContinuations.contains(id)
    }

    /// False when there was nothing left to cancel (the last result is already being delivered).
    @discardableResult
    private func cancelNewestJob() -> Bool {
        guard let job = queue.last else {
            // Only the one being pasted is left: its text is going in, but Esc still stops its Return.
            guard let delivering = deliveringJob, delivering.sends else { return false }
            delivering.sends = false
            DiagnosticLog.shared.event(.dictation, "send.canceled", [:])
            playCue(.sendOn)
            stateDidChange()
            return true
        }
        cancel(job)
        return true
    }

    private func cancel(_ job: Job) {
        DiagnosticLog.shared.event(.dictation, "job.canceled", [
            "engine": job.engine, "waited": job.waitsForCheck ? true : nil, "addition": job.target != nil ? true : nil])
        queue.removeAll { $0 === job }
        job.stop()
        job.isCancelled = true
        dismissWaitNotice(for: job.id)
        _ = machine.handle(.jobEnded, now: clock())
        if let recording = job.recording { keepCancelled(recording, of: job) }
        drain()
    }

    private func deliver(_ job: Job, _ outcome: Outcome) async {
        guard let recording = job.recording else { return }
        switch outcome {
        case .failure(.noSpeech):
            deliverSilence(job)
        case .failure(let error):
            deliverFailure(job, error)
        case .success(var result):
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // The engine answered and heard nothing: the user was silent (or, with plenty of speech, its miss).
            guard !text.isEmpty else {
                deliverSilence(job, result)
                return
            }
            // An answer with none of the tags it was asked for, from a model held to them (Gemini 4 Carbon), is stray
            // tokens or its own thoughts, not a transcript: not pasted, the recording kept to retry.
            if job.engine.answerNeedsTags, result.answerTags == TaggedTranscript.Tags.none {
                let notice = keepFailed(job, recording, .engineFailed(job.engine, "Its answer wasn’t a transcript."),
                                        modelAnswer: result.rawAnswer)
                DiagnosticLog.shared.event(.dictation, "job.finished", [
                    "engine": job.engine, "outcome": "untagged", "kept": true, "polished": job.polishes,
                    "answerChars": result.rawAnswer?.count, "finish": result.finishReason])
                Log.engine.info("\(job.engine.modelName, privacy: .public)'s answer had no tags; kept in History")
                postFailure(notice)
                return
            }
            forget(job.id)
            // An older notice's Retry or Undo would transcribe it yet again, or record on, now that its audio is kept.
            toasts.dismiss(recordingID: job.id)
            // Requests stopped on its way (sent again with Polish) cost something too: looked up later, as the other one
            // of a pair is.
            let known = Set(result.otherGenerationIDs + [result.generationID].compactMap { $0 })
            result.otherGenerationIDs += job.stoppedGenerations.filter { !known.contains($0) }
            // The transcript is the entry's one version (a polished dictation's is that). A written one keeps
            // what Gemini changed, which its card shows under the text.
            var version = result.version(job.rewrite, text: text)
            let notes = job.writes ? Write.notes(from: result.rawAnswer ?? "") : []
            if !notes.isEmpty { version.metadata.writeNotes = notes }
            // A row Home's Continue recorded on, stopped with the app itself in front (Home, most likely): its row
            // shows the text, and a paste would only land in the app's own window.
            let staysInRow = interruptedRow(job.id) != nil && isOwnAppFrontmost()
            DiagnosticLog.shared.event(.dictation, "job.finished", [
                "engine": result.engine, "outcome": "success", "seconds": result.processingTime,
                "retry": history.entry(id: job.id)?.status == .failed, "polished": job.polishes,
                "sends": job.sends ? true : nil,
                "delivered": goesIntoField(job) ? "field" : staysInRow ? "row" : job.writes || job.isHeldByClick ? "card" : nil,
                "addition": job.writes ? job.draft?.addition.map(\.count) : nil,
                "stoppedRequests": job.stoppedGenerations.isEmpty ? nil : job.stoppedGenerations.count])
            // Kept as long as the entry, so History can transcribe it again with another model. Saved again even when
            // a failed or canceled row had it: an Undo-resumed dictation's file holds only the part before the cancel.
            history.upsert(TranscriptEntry(
                id: job.id, createdAt: recording.startedAt, engine: result.engine, status: .success,
                audioDuration: recording.duration, voicedSeconds: recording.speech.voicedSeconds, mode: job.mode,
                audioFileName: history.saveAudio(recording), versions: [version]))
            resolveGeneration(of: version, entryID: job.id)
            // Only what is pasted follows General → Pasting, by the model that wrote it and how it was dictated:
            // History, the cards and Copy keep the text as it came.
            let model = version.kind.dictationModel
            // An addition: into the field, at its cursor, for the instruction that waits there.
            if goesIntoField(job), let target = job.target {
                target.insert(text)
                if !machine.isRecording { playCue(.paste) }
                return
            }
            if staysInRow {
                Log.app.info("A continued dictation stayed in its History row: \(Brand.name, privacy: .public) was in front")
                return
            }
            // Instruct's text is never pasted by itself: it comes up on a card, to read, then paste or copy.
            if job.writes {
                toasts.post(Self.writtenCard(text, notes: notes, by: model, in: job.mode, id: job.id,
                                             quiet: machine.isRecording))
                return
            }
            // The user clicked somewhere else meanwhile, up to the moment of its ⌘V: the text waits on its card, to paste
            // there or copy.
            let (insertion, paste) = job.isHeldByClick ? (InsertionOutcome.held, 0)
                : await insertCounted(pasted(text, by: model), unless: { job.isHeldByClick })
            if insertion == .held {
                toasts.post(Self.clickedAwayCard(text, by: model, in: job.mode, id: job.id, quiet: machine.isRecording))
                return
            }
            handleInsertion(insertion, text: text, by: model, in: job.mode, isDictation: true)
            if insertion == .pasted, let model, settings.modelsTurningKeyboardRussian.contains(model),
               RussianKeyboard.isRussian(text) { russianDictationPasted(paste) }
            // Only once its own text is in: a password field or a failed paste never sends anything.
            if job.sends, insertion == .pasted { await pressReturn(for: job, afterPaste: paste) }
        }
    }

    /// Russian text went out with ⌘V: the keyboard turns Russian once the app has taken it, never before, since the app
    /// reads ⌘V through the layout. The next dictation doesn't wait for it.
    private func russianDictationPasted(_ paste: Int) {
        guard onRussianDictationTaken != nil else { return }
        Task { [weak self] in
            guard let self else { return }
            let taken = if self.insertOverride != nil { true } else { await self.inserter.wasTaken(paste: paste) }
            if taken { self.onRussianDictationTaken?() }
        }
    }

    /// Send: how long after a dictation's ⌘V Return is pressed. ⌘V is only queued, and the app takes the text when its
    /// main thread gets to it; Return goes after it either way (keys reach an app in order), and this leaves an app
    /// that pastes asynchronously (a web page, an Electron app) time to put the text in before Return sends it.
    nonisolated static let sendReturnDelay: Duration = .milliseconds(150)

    /// Send's Return, `returnDelay` after the paste, in the app the text went to (`TextInserter.pressReturn`). The next
    /// dictation's paste waits for it.
    private func pressReturn(for job: Job, afterPaste paste: Int) async {
        try? await Task.sleep(for: returnDelay)
        // A click away (or a switch to another app) during the wait turned Send off.
        guard job.sends else { return }
        let outcome = if let pressReturnOverride { await pressReturnOverride() }
            else { await inserter.pressReturn(afterPaste: paste, while: { job.sends }) }
        DiagnosticLog.shared.event(.dictation, "send.return", ["outcome": outcome.rawValue])
    }

    /// Asks OpenRouter about a delivered cloud version in the background when its response left something out: the
    /// provider, the cost, or for a chat answer (one with token usage) how long the generation took, which a stream
    /// cut short before its accounting chunk never says. Fills only what's missing, on the entry's version unless
    /// that version changed meanwhile (deleted, or made again).
    private func resolveGeneration(of version: TranscriptVersion, entryID: UUID) {
        let metadata = version.metadata
        let needsDetails = metadata.generationID != nil
            && (metadata.provider == nil || metadata.costUSD == nil
                || (metadata.usage != nil && metadata.generationTime == nil))
        let pending = metadata.pendingGenerationIDs ?? []
        guard needsDetails || !pending.isEmpty else { return }
        let kind = version.kind
        Task { [weak self] in
            guard let self else { return }
            if needsDetails, let generationID = metadata.generationID,
               let details = await self.generationDetails(generationID),
               var entry = self.history.entry(id: entryID), entry.status == .success,
               entry.version(kind)?.metadata.generationID == generationID {
                entry.updateMetadata(of: kind) { metadata in
                    metadata.provider = metadata.provider ?? details.provider
                    metadata.latency = metadata.latency ?? details.latency
                    metadata.generationTime = metadata.generationTime ?? details.generationTime
                    metadata.costUSD = metadata.costUSD ?? details.costUSD
                    if details.reasoningTokens != nil, metadata.usage?.reasoningTokens == nil {
                        var usage = metadata.usage ?? TokenUsage()
                        usage.reasoningTokens = details.reasoningTokens
                        metadata.usage = usage
                    }
                }
                self.history.upsert(entry)
            }
            guard !pending.isEmpty else { return }
            // The other raced requests: OpenRouter records what a cancelled generation cost a moment after it
            // stopped. Each one's is added to this version's cost, all of them being one dictation.
            try? await Task.sleep(for: self.cancelledGenerationDelay)
            for id in pending {
                let cost = await self.generationDetails(id)?.costUSD
                DiagnosticLog.shared.event(.engine, "hedge.otherCost", ["cost": cost, "known": cost != nil])
                guard var entry = self.history.entry(id: entryID), entry.status == .success,
                      entry.version(kind)?.metadata.pendingGenerationIDs?.contains(id) == true else { continue }
                entry.updateMetadata(of: kind) { metadata in
                    if let cost { metadata.costUSD = (metadata.costUSD ?? 0) + cost }
                    let left = (metadata.pendingGenerationIDs ?? []).filter { $0 != id }
                    metadata.pendingGenerationIDs = left.isEmpty ? nil : left
                }
                self.history.upsert(entry)
            }
        }
    }

    /// OpenRouter's record of a generation, or the tests' stand-in for it.
    private func generationDetails(_ generationID: String) async -> GenerationDetails? {
        if let override = generationLookupOverride { return await override(generationID) }
        if let override = providerLookupOverride { return await override(generationID).map { GenerationDetails(provider: $0) } }
        return await transcription.generationDetails(generationID: generationID)
    }

    /// Speech a recording must hold for a cloud model's empty answer to be kept rather than taken for silence. Room
    /// noise has counted up to 0.6 s as voiced in real recordings, a cough or a breath near the mic about a second;
    /// 1.5 s is a short sentence at least. Below it, an empty answer is silence as it always was.
    nonisolated static let keepsUnheardSpeechVoicedSeconds: TimeInterval = 1.5

    /// A cloud model's empty answer for a recording with `keepsUnheardSpeechVoicedSeconds` of speech or more is the
    /// model's miss, not silence: the recording is kept as a failed row, with what the model answered, to retry or
    /// try another model on (`keepUnheard`).
    /// So is one for an instruction with something typed in its field, however little was said: the words would be lost.
    private func keepsUnheardSpeech(_ job: Job) -> Bool {
        job.engine.isGemini && ((job.recording?.speech.voicedSeconds ?? 0) >= Self.keepsUnheardSpeechVoicedSeconds
            || job.writes && job.draft?.addition != nil)
    }

    /// A recording that turned out to be silence leaves nothing behind: no history entry, no kept audio, no
    /// Retry. One that already had a failed or canceled row (a retry, a resumed dictation) takes the row and its
    /// audio along; "No speech detected" still says why, so a row never vanishes without a word.
    /// One a cloud model heard nothing in despite its speech is kept instead (`keepsUnheardSpeech`).
    /// `result`: the empty answer, when there was one. The log says how it looked, never what it said.
    private func deliverSilence(_ job: Job, _ result: TranscriptResult? = nil) {
        let keeps = keepsUnheardSpeech(job)
        let shape = result?.rawAnswer.map(TaggedTranscript.shape(of:))
        DiagnosticLog.shared.event(.dictation, "job.finished", [
            "engine": job.engine, "outcome": "noSpeech", "retry": history.entry(id: job.id)?.status == .failed,
            "polished": job.polishes,
            "voiced": job.recording?.speech.voicedSeconds, "kept": keeps,
            "answerChars": shape?.characters, "tags": result?.answerTags?.rawValue,
            "transcriptTags": shape?.hasTranscriptTags, "messageTags": shape?.hasMessageTags,
            "onlyTags": shape?.isOnlyTags, "noSpeechWords": shape?.isNoSpeechLiteral,
            "outsideChars": shape?.charactersOutsideTags, "finish": result?.finishReason,
            "reasoningTokens": result?.usage?.reasoningTokens, "outputTokens": result?.usage?.outputTokens])
        if keeps, let recording = job.recording {
            keepUnheard(job, recording, answer: result?.rawAnswer)
            return
        }
        if let row = interruptedRow(job.id), let recording = job.recording {
            // Home's Continue: the row the user brought back stays, to continue or transcribe with another model.
            retain(recording)
            keepInterrupted(row, recording, failure: (job.rewrite ?? transcriptKind(job.engine), .noSpeech),
                            modelAnswer: result?.rawAnswer)
            reportNoSpeech(model: ModelChoice(engine: job.engine))
            return
        }
        forget(job.id)
        discardJournal(of: job.id)
        let hadRow = history.entry(id: job.id).map { $0.status != .success } ?? false
        if hadRow { history.delete(job.id) }
        Log.engine.info("No speech from \(job.engine.rawValue, privacy: .public)")
        reportNoSpeech(model: ModelChoice(engine: job.engine))
    }

    /// "Gemini 3.8 Flash heard no speech": a failed row in History with the recording and `answer` (the model's, as it
    /// came), its notice offering Retry, and the pill saying it was kept.
    private func keepUnheard(_ job: Job, _ recording: Recording, answer: String?) {
        let notice = keepFailed(job, recording, .heardNoSpeech(job.engine), modelAnswer: answer)
        Log.engine.info("\(job.engine.rawValue, privacy: .public) heard no speech; kept in History")
        postFailure(notice)
        flashError(message: PillMetrics.keptNoSpeechText, model: ModelChoice(engine: job.engine))
    }

    private func deliverFailure(_ job: Job, _ error: AppError) {
        guard let recording = job.recording else { return }
        DiagnosticLog.shared.event(.dictation, "job.finished", [
            "engine": job.engine, "outcome": "failure", "code": error,
            "retry": history.entry(id: job.id)?.status == .failed, "polished": job.polishes])
        let notice = keepFailed(job, recording, error)
        Log.engine.error("Transcription failed: \(error.code, privacy: .public)")
        postFailure(notice)
        flashError()
    }

    /// Keeps a dictation that didn't come as a failed row: its audio saved and in memory for Retry, polished
    /// or written as it was, the row saying why. Returns its notice, which offers Retry.
    private func keepFailed(_ job: Job, _ recording: Recording, _ error: AppError, modelAnswer: String? = nil) -> Notice {
        retain(recording)
        if job.polishes { polishIDs.insert(job.id) } else { polishIDs.remove(job.id) }
        writeSelections[job.id] = job.writing
        drafts[job.id] = job.draft
        waitedIDs.remove(job.id)
        fieldTargets[job.id] = job.target
        sendIDs.remove(job.id)
        // Its Retry is the same model: another one for this recording is the user's call, from History, unless the
        // same model would likely fail again (Gemini's refusal): then the notice offers GigaAM v3 beside Retry.
        let notice = error.notice(recordingID: job.id, fallbackEngine: usableFallback(excluding: job.engine, after: error),
                                  engine: job.engine)
        if let row = interruptedRow(job.id) {
            // Home's Continue recorded on, then its transcription failed: the row stays one to continue.
            keepInterrupted(row, recording, failure: (job.rewrite ?? transcriptKind(job.engine), error),
                            modelAnswer: modelAnswer)
            return notice
        }
        let file = history.saveAudio(recording)
        var entry = TranscriptEntry(
            id: job.id, createdAt: recording.startedAt, text: "", engine: job.engine, status: .failed,
            audioDuration: recording.duration, voicedSeconds: recording.speech.voicedSeconds,
            errorMessage: notice.title, mode: job.mode,
            audioFileName: file ?? history.entry(id: job.id)?.audioFileName)
        entry.modelAnswer = modelAnswer
        history.upsert(entry)
        return notice
    }

    // MARK: - Insertion

    private func insert(_ text: String, unless held: @escaping @MainActor () -> Bool = { false }) async -> InsertionOutcome {
        await insertCounted(text, unless: held).outcome
    }

    /// `insert`, with the number of the paste (`TextInserter.insertCounted`) for Send's Return.
    private func insertCounted(_ text: String, unless held: @escaping @MainActor () -> Bool) async
        -> (outcome: InsertionOutcome, paste: Int) {
        if let insertOverride { return (held() ? .held : await insertOverride(text), inserter.pasteCount) }
        return await inserter.insertCounted(text, unless: held)
    }

    private func copy(_ text: String) {
        if let copyOverride { copyOverride(text) } else { inserter.copy(text) }
    }

    /// `text` as the app pastes it, by General → Pasting's rules for `model`, the one that wrote it: a space after it,
    /// no final period (`PastedText`). Text with no model (nil) goes as written.
    private func pasted(_ text: String, by model: ModelChoice?) -> String {
        guard let model else { return text }
        return PastedText.prepare(text, addsSpace: settings.addsSpace(by: model),
                                  removesFinalPeriod: settings.removesFinalPeriod(by: model))
    }

    /// `isDictation`: a dictation's own delivery, not paste-last or a toast's Paste Here. The pasted text is the
    /// confirmation; the pill just goes back to rest. `quiet`: a card's Paste Here, which pastes without a sound.
    /// `model` wrote `text` in a dictation of `mode`: a card's Paste Here follows their rules.
    private func handleInsertion(_ outcome: InsertionOutcome, text: String, by model: ModelChoice?,
                                 in mode: DictationMachine.Mode, isDictation: Bool, quiet: Bool = false) {
        Log.app.notice("Insertion outcome: \(String(describing: outcome), privacy: .public)")
        DiagnosticLog.shared.event(.dictation, "paste", ["outcome": outcome, "dictation": isDictation])
        switch outcome {
        case .pasted:
            // A paste landing mid-recording must not leak its tick into the new recording.
            if !quiet, !machine.isRecording { sounds.play(.paste) }
            if isDictation { onDictationDelivered?() }
        case .passwordField:
            toasts.post(transcriptCard(text, by: model, in: mode, title: "Not pasted into a password field",
                                       body: "Dictated text never goes into one.", pasteHere: false))
        case .accessibilityMissing:
            // Nothing goes on the clipboard unasked: the card holds the text until the user copies it.
            var notice = AppError.accessibilityMissing.notice(recordingID: nil, fallbackEngine: nil)
            notice.transcript = text
            notice.actions = [NoticeAction(title: "Allow Access", kind: .openSettingsPane(.accessibility), isPrimary: true),
                              NoticeAction(title: "Copy", kind: .copyText(text))]
            toasts.post(notice)
        case .failed(let reason):
            Log.app.error("Paste failed: \(reason, privacy: .public)")
            toasts.post(transcriptCard(text, by: model, in: mode, title: "Couldn’t paste",
                                       body: "Copy it, or try pasting again.", pasteHere: true))
        case .held:
            // A dictation's delivery puts it on its click-away card first; nothing else is held.
            break
        }
    }

    private func transcriptCard(_ text: String, by model: ModelChoice?, in mode: DictationMachine.Mode, title: String,
                                body: String, pasteHere: Bool) -> Notice {
        var actions: [NoticeAction] = []
        if pasteHere {
            actions.append(NoticeAction(title: "Paste Here", kind: .pasteText(text, by: model, in: mode),
                                        isPrimary: true))
        }
        actions.append(NoticeAction(title: "Copy", kind: .copyText(text), isPrimary: !pasteHere))
        return Notice(dedupeKey: "transcript.\(text.hashValue)", style: .info, symbol: "doc.on.clipboard",
                      title: title, body: body, transcript: text, actions: actions, lifetime: .seconds(20))
    }

    // MARK: - Paste last

    /// The last transcript is pasted where the user is typing, and the clipboard stays as it was, as with every paste.
    /// When it can't be pasted, a card holds it with Copy, like a dictation's.
    func pasteLast() {
        guard let last = history.lastSuccessful else {
            toasts.post(Notice(dedupeKey: "pasteLast.empty", style: .info, symbol: "text.badge.xmark",
                               title: "Nothing to paste yet", lifetime: .seconds(3)))
            return
        }
        let text = last.text, model = last.currentKind?.dictationModel, mode = last.mode
        if putIntoField(text) { return }
        Task { [weak self] in
            guard let self else { return }
            let outcome: InsertionOutcome
            let pasted = self.pasted(text, by: model)
            if let override = self.pasteLastOverride {
                outcome = await override(pasted)
            } else {
                outcome = await self.inserter.insert(pasted)
            }
            self.handleInsertion(outcome, text: text, by: model, in: mode, isDictation: false)
        }
    }

    // MARK: - Notice actions

    func perform(_ action: NoticeAction, from notice: Notice) {
        switch action.kind {
        case .copyText(let text):
            copy(text)
            if notice.isPasteCard {
                // The paste tick says it's taken, though not into a recording.
                if !machine.isRecording { playCue(.paste) }
            }
            return
        case .pasteText(let text, let model, let mode):
            toasts.dismiss(notice.id)
            if putIntoField(text) { return }
            Task { [weak self] in
                guard let self else { return }
                let outcome: InsertionOutcome
                let pasted = self.pasted(text, by: model)
                if let override = self.pasteNowOverride {
                    outcome = await override(pasted)
                } else {
                    outcome = await self.inserter.pasteNow(pasted)
                }
                // Anything but a paste brings the text back (a card, or the Accessibility notice).
                self.handleInsertion(outcome, text: text, by: model, in: mode, isDictation: false, quiet: true)
            }
            return
        default:
            break
        }
        toasts.dismiss(notice.id)
        switch action.kind {
        case .openSettingsPane(.accessibility) where permissions.accessibility != .granted:
            // The first request shows the system prompt, which also adds transcribe-thing to the list; later ones open
            // the pane. Both watch for the grant.
            permissions.requestAccessibility()
        case .openSettingsPane(let pane):
            permissions.open(pane)
        case .openHub(let section):
            openHub?(section)
        case .openURL(let url):
            NSWorkspace.shared.open(url)
        case .showInFinder(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .download(let engine):
            startDownload(engine)
        case .retry:
            retry(recordingID: notice.recordingID, engine: nil, from: notice)
        case .retryWith(let engine):
            retry(recordingID: notice.recordingID, engine: engine, from: notice)
        case .selectEngine(let engine):
            // "Use GigaAM v3": the model on this Mac in place of the main model that failed (a Gemini), loading if
            // it's on disk.
            if engine.isLocal, models.state(of: engine) == .installed { models.prepare(engine) }
            if settings.lineup.main.engine != engine { settings.lineup.main = ModelChoice(engine: engine) }
            let main = settings.lineup.main
            toasts.post(Notice(dedupeKey: "engine.selected", style: .success, symbol: main.symbolName,
                               title: "Now using \(main.modelName)", lifetime: .seconds(3)))
        case .undoCancel:
            undo(recordingID: notice.recordingID ?? lastCancelledID)
        case .chooseMicrophone:
            openHub?(.microphone)
        case .useBuiltInMicrophone:
            useBuiltInMicrophone()
        case .installUpdate:
            installUpdate?()
        case .keepCall(let id):
            answerCall?(id, .keep)
        case .discardCall(let id):
            answerCall?(id, .discard)
        case .dismiss, .copyText, .pasteText:
            break
        }
    }

    // MARK: - Home work

    /// The Versions menu: the row shows its version of `kind` (switching needs no audio).
    func showVersion(_ kind: TranscriptVersionKind, of entryID: UUID) {
        history.selectVersion(kind, of: entryID)
    }

    /// Home's Versions menu (and a failed or canceled row's Retry): makes the version of `kind` the entry doesn't
    /// have yet, into history only, from the recording. A version the entry already has is shown instead of being
    /// made twice.
    ///
    /// Home work stays in Home. It runs in a task of its own beside dictations, never in their queue, so it never
    /// holds a dictation's paste back, and Esc neither waits for it nor cancels it. The local model still takes one
    /// recording at a time: Home's waits behind every dictation's, though one it already started finishes first. No
    /// pill, notice or sound: its row shows it running (with Cancel, `cancelHomeWork(for:)`), then the new version,
    /// or why it didn't come (`homeFailures`). Deleting the row cancels it.
    func makeVersion(_ kind: TranscriptVersionKind, of entry: TranscriptEntry) {
        // A retired model's kind never runs, nor stands for the model that took its place.
        guard kind.isOffered else { return }
        switch kind {
        case .transcription, .gigaam: transcribeAgain(entry, as: kind)
        case .polish, .write: rewrite(entry, as: kind)
        // Nothing makes clean-ups or translations any more (History only reads old ones), and a selection has no
        // recording to make another version from.
        case .cleanup, .translation, .selection, .selectionTranslation: break
        }
    }

    /// Home: "Retry" of a failed or canceled row, or "Transcribe With" of a transcript, with any engine the
    /// transcript has no version from (one it has is shown instead): GigaAM as v3. Nothing happens while something
    /// else runs for the recording.
    func retry(_ entry: TranscriptEntry, with engine: EngineID) {
        transcribeAgain(entry, as: transcriptKind(engine))
    }

    /// `retry(_:with:)` with a transcript's kind: an engine's, or GigaAM v3's.
    private func transcribeAgain(_ entry: TranscriptEntry, as kind: TranscriptVersionKind) {
        let id = entry.id
        guard kind.isOffered, !isInFlight(id) else { return }
        if let current = history.entry(id: id), current.status == .success, current.hasVersion(kind) {
            showVersion(kind, of: id)
            return
        }
        transcribeInHome(id, as: kind)
    }

    /// Home's Polish of a row: Gemini on its recording again, with Polish's prompt. Lands
    /// as Retry and Transcribe With do: a new version of a transcript, or the text of a failed or canceled dictation.
    private func rewrite(_ entry: TranscriptEntry, as kind: TranscriptVersionKind) {
        let id = entry.id
        guard !isInFlight(id) else { return }
        if let current = history.entry(id: id), current.status == .success, current.hasVersion(kind) {
            showVersion(kind, of: id)
            return
        }
        transcribeInHome(id, as: kind)
    }

    /// Home work on a row's recording: the one kept in memory, else read back from History off the main actor (an
    /// imported file hours long takes seconds to decode), the row showing the work running while it's read. One that
    /// can't be read leaves the row saying it's no longer kept.
    private func transcribeInHome(_ id: UUID, as kind: TranscriptVersionKind) {
        if history.isRecovering {
            afterRecovery(of: id) { [weak self] in self?.transcribeInHome(id, as: kind) }
            return
        }
        if let kept = retained[id] {
            transcribeInHome(kept, as: kind)
            return
        }
        guard let entry = history.entry(id: id), entry.audioFileName != nil else {
            homeFailures[id] = .recordingGone(kind)
            return
        }
        beginHomeWork(kind, for: id)
        homeTasks[id] = Task { [weak self] in
            guard let self else { return }
            let recording = await self.history.loadRecordingInBackground(for: entry)
            guard !Task.isCancelled else { return }
            guard let recording else {
                _ = self.endHomeWork(for: id)
                self.homeFailures[id] = .recordingGone(kind)
                return
            }
            await self.makeInHome(kind, from: recording)
        }
    }

    /// Home work on a recording: a transcription by `kind`'s engine, or Gemini's Polish, landing in the
    /// recording's row (`land`).
    private func transcribeInHome(_ recording: Recording, as kind: TranscriptVersionKind) {
        let id = recording.id
        beginHomeWork(kind, for: id)
        homeTasks[id] = Task { [weak self] in
            await self?.makeInHome(kind, from: recording)
        }
    }

    /// The body of a Home task (`homeTasks`), once it has the recording.
    private func makeInHome(_ kind: TranscriptVersionKind, from recording: Recording) async {
        let engine = kind.engine
        // GigaAM v3's is made as itself.
        let made: TranscriptVersionKind? = if case .transcription = kind { nil } else { kind }
        let prompt = made.flatMap { geminiPrompt(for: $0) }
        var outcome = await transcribe(recording, engine: engine, prompt: prompt, background: true)
        guard endHomeWork(for: recording.id) else { return }
        if made?.answersInMessageTags == true, case .success(var result) = outcome {
            // Once, from the whole answer (see `run`).
            let answer = result.rawAnswer ?? result.text
            result.rawAnswer = answer
            result.text = Polish.message(from: answer)
            outcome = .success(result)
        }
        land(outcome, of: recording, engine: engine, as: made)
    }

    /// Gemini's prompt for a version of a recording other than its plain transcript: Polish's (`instructed`: with an
    /// instruction said in the dictation) or Instruct's (over `selection`, the text selected as it came on, if any).
    /// nil for a transcription, which takes the engine's own, and for what nothing makes any more.
    /// `addition`: what was in Instruct's field.
    func geminiPrompt(for kind: TranscriptVersionKind, selection: String? = nil, addition: String? = nil,
                      instructed: Bool = false) -> String? {
        switch kind {
        case .polish: instructed ? Polish.instructedPrompt : Polish.prompt
        case .write: Write.prompt(selection: selection, addition: addition)
        case .transcription, .gigaam, .cleanup, .translation, .selection, .selectionTranslation: nil
        }
    }

    /// The transcript `engine` writes for a dictation: GigaAM's as v3.
    private func transcriptKind(_ engine: EngineID) -> TranscriptVersionKind {
        .transcript(by: engine)
    }

    /// What Gemini (`engine`, the dictation's) writes for a dictation with Polish or Instruct on: Polish's message or
    /// Instruct's text; with neither, its transcript (nil).
    nonisolated static func rewriteKind(polishes: Bool, writes: Bool = false,
                                        by engine: EngineID = .geminiFlash) -> TranscriptVersionKind? {
        if writes { return .write(by: engine) }
        return polishes ? .polish(by: engine) : nil
    }

    /// An audio or video file dropped on Home (or picked with Transcribe File…): it becomes a History row of its own,
    /// as a dictation would, marked with the file's name, and `kind` (a transcription or Polish) makes its
    /// first version as Home work. From there it's a row like any other: Transcribe With, Polish, Retry. It pastes nothing.
    func transcribe(_ file: ImportedAudio, as kind: TranscriptVersionKind) {
        guard kind.isOffered else { return }
        var recording = Recording(samples: file.samples, startedAt: Date(), speech: file.speech)
        let audioFileName = history.saveAudio(recording)
        // `land` saves the recording again with its transcript: this keeps the file just written.
        if let audioFileName { recording.aacFile = history.recordingURL(named: audioFileName) }
        history.upsert(TranscriptEntry(
            id: recording.id, createdAt: recording.startedAt, text: "", engine: kind.engine, status: .cancelled,
            audioDuration: recording.duration, voicedSeconds: file.speech.voicedSeconds, audioFileName: audioFileName,
            importedFrom: file.fileName))
        DiagnosticLog.shared.event(.dictation, "home.imported", ["seconds": recording.duration, "kind": kind.rawValue])
        transcribeInHome(recording, as: kind)
    }

    /// Home's Cancel in the row: stops what is being made for the recording. Nothing of it lands; the entry stays as
    /// it was.
    func cancelHomeWork(for id: UUID) {
        guard let task = homeTasks.removeValue(forKey: id) else { return }
        task.cancel()
        homeWork[id] = nil
        stateDidChange()
    }

    /// The row's failure line, dismissed.
    func dismissHomeFailure(for id: UUID) {
        homeFailures[id] = nil
    }

    /// Rows deleted (Delete, Clear All, Auto-delete, the oldest past the history's limit) take their Home work along:
    /// nothing of it would land, and there is no Cancel left to stop it. The Hub's Undo brings the row back as it was.
    private func entriesRemoved(_ ids: [UUID]) {
        for id in ids {
            cancelHomeWork(for: id)
            homeFailures[id] = nil
        }
    }

    /// Home starts making `kind` for the recording: the row shows it running, and its last failure goes.
    private func beginHomeWork(_ kind: TranscriptVersionKind, for id: UUID) {
        homeFailures[id] = nil
        homeWork[id] = kind
        stateDidChange()
    }

    /// A Home task is done making its version: false when it was canceled meanwhile, and then nothing lands.
    private func endHomeWork(for id: UUID) -> Bool {
        guard !Task.isCancelled else { return false }
        homeTasks[id] = nil
        homeWork[id] = nil
        stateDidChange()
        return true
    }

    /// A transcription made from Home lands in its row. A transcript gets it as a new version, the current one (same
    /// row, date and audio; the others stay in its Versions menu); a failed or canceled dictation becomes that
    /// transcript. When it doesn't come, a transcript stays as it was and its row says why; a failed or canceled
    /// dictation's row says why itself, as History always has. An entry deleted meanwhile isn't brought back.
    /// What Gemini wrote before it stopped short lands as the version all the same, its details saying it finished
    /// for length, and the row says it may be cut off: an hour of a file's transcript isn't thrown away.
    private func land(_ outcome: Outcome, of recording: Recording, engine: EngineID,
                      as made: TranscriptVersionKind? = nil) {
        let id = recording.id
        guard let entry = history.entry(id: id) else { return }
        var outcome = outcome
        var cutOff = false
        if case .failure(.openRouterTruncated(let partial)) = outcome,
           !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outcome = .success(TranscriptResult(text: partial, engine: engine, processingTime: 0, finishReason: "length"))
            cutOff = true
        }
        let failure: AppError
        // What a cloud model answered when it heard no speech: a failed row keeps it for a closer look.
        var modelAnswer: String?
        switch outcome {
        case .success(let result):
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                failure = .noSpeech
                modelAnswer = result.rawAnswer
                break
            }
            forget(id)
            // An older notice's Retry or Undo would transcribe it yet again, or record on.
            toasts.dismiss(recordingID: id)
            var version = result.version(made, text: text)
            // Nothing timed it: the error carried only the text.
            if cutOff { version.metadata.processingTime = nil }
            if entry.status == .success {
                var updated = entry
                updated.addVersion(version)
                history.upsert(updated)
            } else {
                history.upsert(TranscriptEntry(
                    id: id, createdAt: recording.startedAt, engine: result.engine, status: .success,
                    audioDuration: recording.duration, voicedSeconds: recording.speech.voicedSeconds, mode: entry.mode,
                    audioFileName: history.saveAudio(recording), importedFrom: entry.importedFrom, versions: [version]))
            }
            resolveGeneration(of: version, entryID: id)
            DiagnosticLog.shared.event(.dictation, "home.finished", [
                "engine": result.engine, "made": made?.rawValue ?? "transcription",
                "outcome": cutOff ? "truncated" : "success", "seconds": result.processingTime])
            if cutOff {
                homeFailures[id] = HomeFailure(kind: version.kind,
                                               reason: "It stopped before finishing, so the text above may be cut off")
            }
            return
        case .failure(let error):
            failure = error
        }
        Log.engine.error("Home transcription failed: \(failure.code, privacy: .public)")
        DiagnosticLog.shared.event(.dictation, "home.finished",
                                   ["engine": engine, "made": made?.rawValue ?? "transcription", "outcome": "failure", "code": failure])
        let kind = made ?? transcriptKind(engine)
        guard entry.status != .success else {
            homeFailures[id] = HomeFailure(kind: kind, reason: Self.homeFailureReason(failure, making: kind))
            return
        }
        if let row = interruptedRow(id) {
            // Transcribe on a row cut off while it was recorded, or Continue on one quit while it was transcribed:
            // the row stays one to continue, saying why under it.
            keepInterrupted(row, recording, failure: (kind, failure), modelAnswer: modelAnswer)
            return
        }
        // Its row says why itself, naming the model as a failed dictation's does: the notice's title ("Gemini Flash
        // took too long"), or for an engine's own failure (titled only "Couldn't transcribe") the line naming it.
        let notice = failure.notice(recordingID: nil, fallbackEngine: nil, engine: engine)
        let reason = if case .engineFailed = failure, let body = notice.body { body } else { notice.title }
        var failed = TranscriptEntry(
            id: id, createdAt: recording.startedAt, text: "", engine: engine, status: .failed,
            audioDuration: recording.duration, voicedSeconds: recording.speech.voicedSeconds,
            errorMessage: reason, mode: entry.mode, audioFileName: history.saveAudio(recording) ?? entry.audioFileName,
            importedFrom: entry.importedFrom)
        failed.modelAnswer = modelAnswer
        history.upsert(failed)
    }

    /// Why a version asked for from Home didn't come, as its row says it after "Couldn't transcribe with Gemini
    /// Flash": that names the model already, so this says "It". A key, credit or connection problem reads the same
    /// whichever model it stopped.
    nonisolated static func homeFailureReason(_ error: AppError?, making kind: TranscriptVersionKind) -> String {
        switch (error, kind) {
        case (nil, _): "It returned no text."
        case (.timeout?, _): "It took too long."
        case (.openRouterTruncated?, _): "It stopped before finishing."
        // A clean-up is never made any more: it only completes the switch.
        case (let error?, .polish), (let error?, .selection), (let error?, .cleanup), (let error?, .translation),
             (let error?, .selectionTranslation), (let error?, .write):
            accountFailureReason(error) ?? error.notice(recordingID: nil, fallbackEngine: nil, engine: kind.engine).title
        case (.openRouterRefused?, _), (.openRouterBadRequest?, _): "It couldn’t process this recording."
        case (.engineFailed?, _): "It ran into a problem."
        case (.modelNotDownloaded?, _): "It isn’t downloaded yet."
        case (.modelLoadFailed?, _): "It couldn’t be loaded."
        case (.openRouterNoRoute?, _): "It isn’t available for your key."
        case (let error?, .transcription), (let error?, .gigaam):
            accountFailureReason(error) ?? error.notice(recordingID: nil, fallbackEngine: nil, engine: kind.engine).title
        }
    }

    /// A key, credit or connection problem, or OpenRouter's own: the same sentence whichever model it stopped.
    private nonisolated static func accountFailureReason(_ error: AppError) -> String? {
        switch error {
        case .openRouterMissingKey: "Add your OpenRouter key in API Keys."
        case .openRouterKeyUnreadable: "Your saved OpenRouter key couldn’t be read. Paste it again in API Keys."
        case .openRouterInvalidKey: "Your OpenRouter key was rejected."
        case .openRouterNoCredits: "You’re out of OpenRouter credit."
        case .openRouterKeyLimit: "Your OpenRouter key hit its spending limit."
        case .openRouterRateLimited: "OpenRouter is rate-limiting requests. Try again in a moment."
        case .openRouterServer: "OpenRouter ran into a problem."
        case .offline: "Couldn’t reach OpenRouter. Check your internet or VPN."
        case .regionBlocked: "It isn’t available in your region. Turn on your VPN."
        case .connectionBlocked: "OpenRouter’s firewall turned your network away. Try another VPN server."
        case .vertexProxy(let failure): vertexProxyFailureReason(failure)
        default: nil
        }
    }

    /// The OpenAI-compatible endpoint's own failures, in the same plain words; nil for one its notice's title says
    /// best.
    private nonisolated static func vertexProxyFailureReason(_ failure: VertexProxyFailure) -> String? {
        switch failure {
        case .notSetUp: "Your endpoint isn’t set up. Add its base URL and API key in API Keys."
        case .keyUnreadable: "Your endpoint’s saved API key couldn’t be read. Paste it again in API Keys."
        case .keyRejected: "Your endpoint rejected the API key."
        case .spendLimit: "Your endpoint hit a spend limit."
        case .unreachable: "Couldn’t reach your endpoint. Check its base URL in API Keys."
        case .rateLimited: "Gemini is busy on your endpoint. Try again in a moment."
        case .unavailable: "Your endpoint ran into a problem."
        case .forbidden: "Your endpoint refused the request."
        case .badRequest, .tooLarge: nil
        }
    }

    // MARK: - Retry and Undo from notices

    /// A notice's Retry or "Use … Instead": the dictation is transcribed again and pasted where the user is now. While
    /// another dictation records it goes on its way beside it, as one stopped just before would: its text is pasted
    /// first, into the field in front, and the new one's after it.
    private func retry(recordingID: UUID?, engine: EngineID?, from notice: Notice) {
        guard let id = recordingID else { return }
        if let waiting = queue.first(where: { $0.id == id }) {
            // Still in the queue ("Use … Instead" while its model loads): switch engines in place.
            if let engine, engine != waiting.engine, waiting.outcome == nil {
                waiting.engine = engine
                run(waiting)
                stateDidChange()
            }
            return
        }
        guard !isInFlight(id) else { return }
        // Transcribed since (from Home): its text is in History, and a notice never pastes it or makes it again.
        guard history.entry(id: id)?.status != .success else { return }
        guard let recording = recording(for: id) else {
            postRecordingGone()
            return
        }
        let chosen = engine ?? history.entry(id: id)?.engine ?? settings.mainEngine
        enqueue(recording, engine: chosen, polishes: polishIDs.contains(id), writing: writeSelections[id],
                draft: drafts[id], target: fieldTargets[id], mode: history.entry(id: id)?.mode ?? .pushToTalk)
    }

    /// Undo of a cancel: the dictation picks up again hands-free, its kept audio first, and nothing is transcribed
    /// or pasted until the user stops (Esc cancels it again, all of it).
    private func undo(recordingID: UUID?) {
        guard let id = recordingID, let recording = recording(for: id) else {
            postRecordingGone()
            return
        }
        // Transcribed since (from Home): there's no dictation left to pick up, and its text is in History.
        guard history.entry(id: id)?.status != .success else { return }
        // Already being transcribed (from Home) or recorded on.
        guard !isInFlight(id) else { return }
        // A dictation started meanwhile (the talk key after a cancel, hands-free, the pill) is the user's now: it goes on, and the canceled one waits for it.
        guard !machine.isRecording else {
            postCanceled(recording, note: "Finish this dictation first, then Undo.")
            return
        }
        // While an instruction waits, what's recorded goes into its field: only an addition made for it is brought back.
        if let waiting = waitingJob, fieldTargets[id] == nil || fieldTargets[id] !== waiting.draft {
            postCanceled(recording, note: "Send or cancel your instruction first, then Undo.")
            return
        }
        let row = history.entry(id: id)
        let engine = cancelledEngines[id] ?? row?.engine ?? settings.mainEngine
        // It was recorded whole and waited for its field's check: it waits again, with what was in the field.
        if waitedIDs.contains(id), let draft = drafts[id] {
            enqueue(recording, engine: engine, writing: writeSelections[id] ?? "", draft: draft, waits: true,
                    mode: row?.mode ?? .handsFree)
            return
        }
        // A row Home's Continue would record on (its Continue canceled) pastes as Continue does.
        let mode = row.flatMap { $0.status == .failed && $0.interruption != nil ? $0.mode : nil }
        if !recordOn(recording, engine: engine, mode: mode) {
            // The mic didn't start (its error is showing): the audio stays for another Undo.
            postCanceled(recording, note: Self.undoResumesHint)
        }
    }

    /// Records on after `recording`, hands-free, with the model it had (`engine`), Polish, Instruct and Send as they
    /// were: the same dictation goes on, its audio first, and nothing is transcribed or pasted until the user stops (Esc
    /// cancels it again, all of it). `mode`: how it was first dictated, for its paste; nil pastes as hands-free. False
    /// when the mic didn't start (`send` shows why).
    private func recordOn(_ recording: Recording, engine: EngineID, mode: DictationMachine.Mode? = nil) -> Bool {
        let id = recording.id
        let choice = ModelChoice(engine: engine)
        resumeRequest = recording
        resumeMode = mode
        modelOverride = choice == settings.lineup.main ? nil : choice
        isPolishing = polishIDs.contains(id)
        if let selection = writeSelections[id] {
            isWriting = true
            writeSelection = selection.isEmpty ? nil : selection
            writeSelectionKnown = true
            draft = drafts[id]
            isFieldOpen = draft != nil
            fieldCameBack = isFieldOpen
        }
        isSending = sendIDs.contains(id)
        send(.resume(prefix: recording.duration))
        resumeRequest = nil
        resumeMode = nil
        guard continuing?.id == id else { return false }
        // Why its last transcription didn't come is old news once it's recorded on.
        homeFailures[id] = nil
        return true
    }

    // MARK: - Continue from Home

    /// Home's Continue on a dictation the app quit during (`TranscriptEntry.interruption`).
    ///
    /// Cut off while it was recorded: it records on right away, hands-free (the pill shows it, as for any dictation),
    /// its saved audio first, as Undo does after a cancel. Once stopped, the whole of it is transcribed by the row's
    /// model and pasted wherever the user is then, by the rules of how it was first dictated, and the row becomes its
    /// transcript. Stopped with the app itself in front (Home's window), the transcript stays in the row, not pasted
    /// into it. Esc keeps it all in the row, still to continue (`keepCancelled`). Nothing happens while another
    /// dictation is being recorded (Home's button says so) or something already runs for the row; dictations still on
    /// their way are pasted first, as for any new dictation.
    ///
    /// Quit after, while it was transcribed: nothing was cut off, so it's transcribed from Home, as Retry does.
    ///
    /// A row of a model retired since (Parakeet, Gemini 4 Argon) goes on with the one that took its place
    /// (`EngineID.replacement`): GigaAM v3, Gemini 3.8 Flash.
    ///
    /// Either way, and for the row's Transcribe, a transcription that doesn't come leaves the row one to continue,
    /// with all that's recorded, saying why under it (`keepInterrupted`).
    func continueDictation(_ entry: TranscriptEntry) {
        let id = entry.id
        if history.isRecovering {
            afterRecovery(of: id) { [weak self] in self?.continueDictation(entry) }
            return
        }
        guard let row = history.entry(id: id), row.status == .failed,
              let interruption = row.interruption else { return }
        DiagnosticLog.shared.event(.dictation, "home.continue", [
            "interrupted": interruption.rawValue, "seconds": row.audioDuration, "busy": isInFlight(id) ? true : nil,
            "recording": machine.isRecording ? true : nil])
        let engine = row.engine.replacement
        guard interruption == .whileRecording else {
            retry(row, with: engine)
            return
        }
        guard !isInFlight(id), !machine.isRecording else { return }
        guard waitingJob == nil else {
            toasts.post(Notice(dedupeKey: "instruction.waits", style: .info, symbol: PillToggle.write.symbolName,
                               title: "Your instruction is waiting",
                               body: "Send or cancel it first, then continue this dictation.", lifetime: .seconds(5)))
            return
        }
        if let kept = retained[id] {
            _ = recordOn(kept, engine: engine, mode: row.mode)
            return
        }
        guard row.audioFileName != nil else {
            homeFailures[id] = .recordingGone(transcriptKind(engine))
            return
        }
        // Read off the main actor: a dictation that ran on for an hour takes a moment to decode.
        startingContinuations.insert(id)
        Task { [weak self] in
            guard let self else { return }
            let recording = await self.history.loadRecordingInBackground(for: row)
            self.startingContinuations.remove(id)
            guard let recording else {
                self.homeFailures[id] = .recordingGone(self.transcriptKind(engine))
                return
            }
            // Deleted, transcribed or taken up meanwhile, or another dictation started: nothing to record on now.
            guard let current = self.history.entry(id: id), current.status == .failed,
                  current.interruption == .whileRecording, !self.isInFlight(id),
                  !self.machine.isRecording else { return }
            _ = self.recordOn(recording, engine: current.engine.replacement, mode: current.mode)
        }
    }

    /// Home work on `id` asked for while the launch's recovery runs: it may be bringing a longer copy of that recording
    /// back, so `work` runs once it's done. Not in flight meanwhile (recovery leaves a recording in use alone), but a
    /// second click waits with the first instead of running twice.
    private func afterRecovery(of id: UUID, _ work: @escaping @MainActor () -> Void) {
        guard waitingForRecovery.insert(id).inserted else { return }
        Task { [weak self] in
            await self?.history.waitForRecovery()
            guard let self else { return }
            self.waitingForRecovery.remove(id)
            // Deleted meanwhile: nothing to work on (and nothing to pay for).
            guard self.history.entry(id: id) != nil else { return }
            work()
        }
    }

    /// `engine`'s model: GigaAM v3.
    private func startDownload(_ engine: EngineID) {
        guard let model = models.model(for: engine) else { return }
        models.download(model: model)
        toasts.post(Notice(dedupeKey: "download.\(model.id)", style: .info, symbol: "arrow.down.circle",
                           title: "Downloading \(model.displayName)",
                           body: "About \(Fmt.bytes(model.approxDownloadBytes)). You’ll get a notice when it’s ready.",
                           actions: [NoticeAction(title: "Show Progress", kind: .openHub(.models), isPrimary: true)],
                           lifetime: .seconds(6)))
    }

    private func downloadFinished(_ model: LocalModel) {
        let runsNow = model == models.model(for: model.engine) && model.engine == settings.mainEngine
        toasts.post(Notice(dedupeKey: "download.\(model.id)", style: .success, symbol: "checkmark.circle.fill",
                           title: "\(model.displayName) is ready",
                           body: runsNow ? "Hold \(pttHint) and start talking." : nil,
                           lifetime: .seconds(5), sound: .success))
    }

    /// Downloads and loads run in the background (often after the window that started them closed), so
    /// their failures surface as notices. A failed dictation's notice for the same error shares the dedupe key.
    private func modelFailed(_ engine: EngineID, _ error: AppError) {
        // A load nothing needs now (a model on this Mac that Switch model never reaches) stays quiet.
        if case .modelLoadFailed = error, !settings.usesLocalModel(engine) { return }
        // A load Home work waits for: its row says why. A dictation that needs the model says it in its own notice.
        if case .modelLoadFailed = error, homeWork.values.contains(where: { $0.isTranscript && $0.engine == engine }) {
            return
        }
        postFailure(error.notice(recordingID: nil, fallbackEngine: usableFallback(excluding: engine, after: error),
                                 engine: engine))
    }

    private func useBuiltInMicrophone() {
        guard let builtIn = devices?.devices.first(where: { $0.transport == .builtIn && $0.isAvailable }) else {
            openHub?(.microphone)
            return
        }
        settings.microphoneUID = builtIn.id
        toasts.post(Notice(dedupeKey: "mic.switched", style: .success, symbol: "laptopcomputer",
                           title: "Using \(builtIn.name)", lifetime: .seconds(3)))
    }

    /// A notice's Retry or Undo found no audio to use (Home says it in the row: `HomeFailure.recordingGone`).
    private func postRecordingGone() {
        toasts.post(Notice(dedupeKey: "recording.gone", style: .warning, symbol: "waveform.slash",
                           title: "That recording is gone",
                           body: "Its audio isn’t on this Mac any more.",
                           lifetime: .seconds(5), sound: .alert))
    }

    // MARK: - Machine notices

    private func post(_ kind: DictationMachine.NoticeKind) {
        switch kind {
        case .stoppedByOtherKey:
            guard let id = lastCancelledID, retained[id] != nil else { return }
            toasts.post(Notice(dedupeKey: Self.canceledNoticeKey, style: .info, symbol: "keyboard",
                               title: "Dictation stopped",
                               body: "You pressed another key while holding \(pttHint). \(Self.undoResumesHint)",
                               actions: [Self.undoAction],
                               lifetime: .seconds(6), recordingID: id))
        case .deviceLostTranscribing:
            toasts.post(Notice(dedupeKey: "mic.lost", style: .warning, symbol: "mic.slash.fill",
                               title: "Microphone disconnected",
                               body: waitingJob != nil && queue.last?.waitsForCheck == true
                                   ? "What you said up to that point waits under the field."
                                   : "\(Brand.name) is transcribing what you said up to that point.",
                               actions: [NoticeAction(title: "Choose Mic", kind: .chooseMicrophone, isPrimary: true)],
                               lifetime: .seconds(8), sound: .alert))
        case .captureFailed(let error):
            reportCaptureFailure(error)
        }
    }

    private func reportCaptureFailure(_ error: AppError) {
        DiagnosticLog.shared.event(.dictation, "dictation.refused", ["code": error, "engine": effectiveEngine])
        if error == .microphonePermissionDenied, permissions.microphone == .notDetermined {
            let permissions = permissions
            Task { _ = await permissions.requestMicrophone() }
            toasts.post(Notice(dedupeKey: "mic.request", style: .info, symbol: "mic.fill",
                               title: "Allow microphone access",
                               body: "Choose Allow in the macOS prompt, then try again.",
                               lifetime: .seconds(8)))
        } else {
            let engine = effectiveEngine
            postFailure(error.notice(recordingID: nil, fallbackEngine: usableFallback(excluding: engine, after: error),
                                     engine: engine))
        }
        flashError()
    }

    /// A dictation still waiting for its local model says so: "Still downloading GigaAM v3 · 42%" or "Getting
    /// GigaAM v3 ready…", with "Use … Instead" when another model could take it now. Nothing once the model is at
    /// work.
    private func postModelWaitNotice(for job: Job) {
        var fallback = usableFallback(excluding: job.engine)
        var notice: Notice
        switch models.state(of: job.engine) {
        case .downloading(let progress):
            notice = AppError.modelDownloading(job.engine, progress.fraction).notice(recordingID: nil, fallbackEngine: nil)
        case .preparing, .installed:
            // Only an engine that can start right now is any faster than waiting for this load.
            fallback = usableFallback(excluding: job.engine, readyNow: true)
            notice = AppError.modelPreparing(job.engine).notice(recordingID: nil, fallbackEngine: nil)
        case .notInstalled, .ready, .failed:
            return
        }
        notice.dedupeKey = "slow.\(job.id)"
        notice.recordingID = job.id
        notice.lifetime = .sticky
        notice.actions = fallback.map {
            [NoticeAction(title: "Use \($0.shortName) Instead", kind: .retryWith($0), isPrimary: true)]
        } ?? []
        waitNoticeIDs[job.id] = notice.id
        toasts.post(notice)
    }

    private func dismissWaitNotice(for jobID: UUID) {
        guard let id = waitNoticeIDs.removeValue(forKey: jobID) else { return }
        toasts.dismiss(id)
    }

    // MARK: - Shortcut availability

    /// The event tap came up or went down. Down for longer than a brief drop, it becomes a sticky notice
    /// (after onboarding, which explains Accessibility itself) and a Hub card; up again, both go away.
    func shortcutAvailabilityChanged(_ available: Bool) {
        guard available != isTapAvailable else { return }
        isTapAvailable = available
        shortcutNoticeTask?.cancel()
        shortcutNoticeTask = nil
        if available {
            if isShortcutUnavailable { isShortcutUnavailable = false }
            toasts.dismiss(dedupeKey: Notice.shortcutUnavailableKey)
            return
        }
        let grace = shortcutNoticeGrace
        shortcutNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, !self.isTapAvailable else { return }
            self.shortcutNoticeTask = nil
            self.isShortcutUnavailable = true
            guard self.settings.onboardingCompleted else { return }
            self.toasts.post(.shortcutUnavailable(accessibility: self.permissions.accessibility,
                                                  likelyStale: self.permissions.accessibilityLikelyStale,
                                                  shortcut: self.pttHint))
        }
    }

    private var pttHint: String { settings.shortcuts[.pushToTalk]?.compactDescription ?? "fn" }
    /// Cancel is always Esc.
    private var cancelHint: String { Shortcut.escape.compactDescription }

    // MARK: - Engines and recordings

    /// Engines to fall back to from `engine`, in the order they're tried: from Gemini, the model on this Mac, GigaAM
    /// v3; from GigaAM, none. Only models on this Mac: Gemini is never offered in another model's place.
    static func fallbackCandidates(for engine: EngineID) -> [EngineID] {
        engine.isCloud ? EngineID.localEngines : []
    }

    /// The engine offered in place of `engine`: "Retry with …" or "Use … Instead" for a saved recording, "Use …"
    /// when nothing was recorded. The first of `fallbackCandidates` that can run it: a local model once it's
    /// downloaded (one that isn't loaded yet loads for the retry), or only once it's loaded with `readyNow`; a cloud
    /// one while the key is valid, unless `error` (the key's, the credit's, the connection's) would stop it too.
    private func usableFallback(excluding engine: EngineID, after error: AppError? = nil,
                                readyNow: Bool = false) -> EngineID? {
        Self.fallbackCandidates(for: engine).first { candidate in
            if candidate.isLocal {
                switch models.state(of: candidate) {
                case .ready: return true
                case .installed, .preparing: return !readyNow
                case .notInstalled, .downloading, .failed: return false
                }
            }
            guard case .valid = account.status else { return false }
            return error?.stopsEveryCloudModel != true
        }
    }

    private func retain(_ recording: Recording) {
        retained[recording.id] = recording
        retainedOrder.removeAll { $0 == recording.id }
        retainedOrder.append(recording.id)
        while retainedOrder.count > Self.retainedLimit {
            let evicted = retainedOrder.removeFirst()
            retained[evicted] = nil
            cancelledEngines[evicted] = nil
            polishIDs.remove(evicted)
            writeSelections[evicted] = nil
            forgetField(of: evicted)
            sendIDs.remove(evicted)
        }
        // Past `retainedSecondsLimit` of audio, the oldest recordings whose audio History keeps on disk let go of
        // their samples (Undo and Retry read them back, and keep their model); the newest always stays.
        var seconds = retained.values.reduce(0) { $0 + $1.duration }
        for id in retainedOrder.dropLast() where seconds > retainedSecondsLimit {
            guard let kept = retained[id], history.entry(id: id)?.audioFileName != nil else { continue }
            retained[id] = nil
            seconds -= kept.duration
        }
    }

    /// The recordings kept in memory right now: tests.
    var retainedRecordingIDs: Set<UUID> { Set(retained.keys) }

    private func forget(_ id: UUID) {
        retained[id] = nil
        retainedOrder.removeAll { $0 == id }
        cancelledEngines[id] = nil
        polishIDs.remove(id)
        writeSelections[id] = nil
        forgetField(of: id)
        sendIDs.remove(id)
    }

    private func forgetField(of id: UUID) {
        drafts[id] = nil
        waitedIDs.remove(id)
        fieldTargets[id] = nil
    }

    // MARK: - Switch model

    /// Why `choice` can't take the dictation being recorded now, or nil when it can: the OpenRouter key when it goes
    /// through it (`openRouterKeyProblem`), then its model on this Mac when it runs on one (`localRefusal`).
    private func switchRefusal(_ choice: ModelChoice) -> AppError? {
        if choice.isGemini, let keyProblem = keyProblem(for: choice.engine) { return keyProblem }
        if choice.isLocal { return localRefusal(choice.engine) }
        return nil
    }

    /// The pill menu's suffix for a model that can't take this dictation now ("Needs key", "Not downloaded"); nil for
    /// the main model, which always can, and for any other that can.
    private func unavailableReason(_ choice: ModelChoice) -> String? {
        guard choice != settings.lineup.main, switchRefusal(choice) != nil else { return nil }
        let engine = choice.engine
        return EngineReadiness.of(engine, localState: models.state(of: engine),
                                  keyStatus: CloudRoute.keyStatus(for: engine, account: account,
                                                                  proxy: transcription.proxy),
                                  localError: models.lastErrors[engine],
                                  provider: transcription.provider(for: engine))
            .unavailableReason ?? "Unavailable"
    }

    /// The Switch model key held down: a step, with its tick, at every autorepeat of the keyboard, however fast
    /// (the ticks ring over each other). A modifier-only shortcut held steps at the same pace (the tap's repeat timer).
    /// Nothing to switch to, it stays quiet: the press already said why.
    private func repeatCycle() {
        guard machine.isRecording, canSwitchModels else { return }
        send(.cycleEngine)
    }

    /// The machine's `.cycleEngine`: the next model of the cycle after this dictation's, wrapping around to the main
    /// model. One that can't take the dictation now (`switchRefusal`) is skipped; with none to land on, the switch is
    /// rejected.
    private func advanceEngine() {
        let lineup = settings.lineup
        let cycle = lineup.cycle
        let current = effectiveChoice
        let start = cycle.firstIndex(of: current) ?? 0
        var blocked: [(choice: ModelChoice, error: AppError)] = []
        for offset in 1...cycle.count {
            let choice = cycle[(start + offset) % cycle.count]
            guard choice != current else { continue }
            if choice != lineup.main, let refusal = switchRefusal(choice) {
                blocked.append((choice, refusal))
                continue
            }
            switchModel(to: choice == lineup.main ? nil : choice)
            // Found it: the hint has nothing left to teach.
            if settings.switchHintShownCount < AppSettings.switchHintLimit {
                settings.switchHintShownCount = AppSettings.switchHintLimit
            }
            return
        }
        // A cycle of one has nothing to step to, and nothing to say.
        guard !blocked.isEmpty else { return }
        rejectSwitch(blocked: blocked)
    }

    /// Hands-free switches to `AppSettings.handsFreeModel` as it starts, as Switch model would but without its tick:
    /// the lock cue is the one sound. A model already picked for this dictation (Switch model while holding the key,
    /// even back to the main one) stays, and so does Gemini with Polish or Instruct on; one that can't take it now is refused as
    /// Switch model would.
    /// Hands-free would switch this push-to-talk hold to its own model, and that one can start: a hold the main model
    /// refused may still become a dictation (fn Space).
    private var handsFreeCouldTakeOver: Bool {
        guard machine.mode == .pushToTalk, let choice = settings.handsFreeChoice, !pickedModel, !isPolishing,
              !isWriting else {
            return false
        }
        return switchRefusal(choice) == nil
    }

    /// The deferred refusal, once the hold has outlasted a tap and is still a push-to-talk: the main model's notice,
    /// as a hold without hands-free in sight gets at once.
    private func reportDeferredRefusal(after delay: TimeInterval) {
        deferredRefusalTask?.cancel()
        guard runsTimers else { return }
        deferredRefusalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            guard !Task.isCancelled, let self, let refusal = self.deferredRefusal,
                  self.machine.mode == .pushToTalk, self.machine.capture.isListeningOrLocked else { return }
            self.clearDeferredRefusal()
            self.execute(self.machine.handle(.captureFailed(refusal), now: self.clock()))
            self.stateDidChange()
        }
    }

    private func clearDeferredRefusal() {
        deferredRefusal = nil
        deferredRefusalTask?.cancel()
        deferredRefusalTask = nil
    }

    private func switchToHandsFreeModel() {
        guard let choice = settings.handsFreeChoice, !pickedModel, !isPolishing, !isWriting else {
            return
        }
        if let refusal = switchRefusal(choice) {
            rejectSwitch(blocked: [(choice, refusal)])
            return
        }
        switchModel(to: choice, byUser: false)
    }

    /// The pill's Polish while dictating: Polish on for this dictation (the wand in the pill), or off when clicked
    /// again.
    /// Only a dictation on Gemini polishes: on another model the key moves it to Gemini or says why it can't
    /// (`applyToggle`), and this guard is for a model that changed in between.
    private func togglePolish() {
        guard effectiveChoice.isGemini else { return }
        isPolishing.toggle()
        // Polish with an instruction goes with it; Write and Polish never go together.
        isPolishInstructed = false
        if isPolishing { stopWriting() }
        playToggleCue(isPolishing ? .polishOn : .polishOff)
    }

    /// The menu over the pill's wand: Polish with an instruction said in the dictation, on (Polish with it, Write off),
    /// or off with Polish when it was on.
    private func togglePolishInstructed() {
        guard effectiveChoice.isGemini else { return }
        let on = !(isPolishing && isPolishInstructed)
        isPolishing = on
        isPolishInstructed = on
        if on { stopWriting() }
        playToggleCue(on ? .polishOn : .polishOff)
    }

    /// The pill's Write (the pencil, fn W) while dictating: Write on for this dictation, Polish off, and what's selected
    /// right now is the text it changes (`readSelectionForWrite`); or off when pressed again. On Gemini only, as
    /// Polish.
    private func toggleWrite() {
        guard effectiveChoice.isGemini else { return }
        if isWriting {
            stopWriting()
            playToggleCue(.polishOff)
            return
        }
        isWriting = true
        isPolishing = false
        isPolishInstructed = false
        // Its text comes up on a card, never pasted: there's nothing for Return to follow.
        isSending = false
        playToggleCue(.polishOn)
        readSelectionForWrite()
    }

    /// The recording under way for `writeSelections`, as `Job.writing`.
    private var writing: String? { isWriting ? writeSelection ?? "" : nil }

    /// Send's key or button with Instruct on: why nothing happened.
    private func sayInstructIsNotSent() {
        showKeyHint("Nothing to send: Instruct isn’t pasted", symbol: PillToggle.send.symbolName)
    }

    /// Its field goes with it; the text in it stays for the rest of the recording, should Instruct and the field come
    /// back.
    private func stopWriting() {
        isWriting = false
        writeSelection = nil
        writeSelectionKnown = false
        isFieldOpen = false
    }

    // MARK: - Instruct's field

    /// The instruction recorded and not sent: its field waits for the check. One at a time, since everything recorded
    /// meanwhile goes into that field.
    private var waitingJob: Job? { queue.first(where: \.waitsForCheck) }

    /// "With additional instructions" on Instruct's card: the field comes up over the pill, Instruct coming on with it if
    /// it was off. The recording goes on, hands-free: typing with the talk key held down would end the hold.
    private func openField() {
        guard !isFieldOpen else { return }
        if !isWriting || !effectiveChoice.isGemini {
            toggleOnGemini(.write)
            guard isWriting else { return }
        }
        if machine.mode == .pushToTalk { send(.handsFreeToggle, keepsModel: true) }
        guard machine.isRecording, isWriting else { return }
        draft = draft ?? InstructionDraft()
        isFieldOpen = true
        fieldCameBack = false
        DiagnosticLog.shared.event(.dictation, "field.opened")
    }

    /// The field's check, or Return in it. While the dictation records, Return finishes it, as the pill's check does.
    /// After that what was said goes with what's in the field, in one request, also with nothing in it.
    private func fieldConfirmed() {
        if machine.isRecording {
            if isFieldOpen, !dictatesIntoField { send(.pillStop) }
            return
        }
        guard pillModel.field?.canConfirm == true, let job = waitingJob else { return }
        DiagnosticLog.shared.event(.dictation, "field.confirmed", ["characters": job.draft?.addition?.count])
        sendWaiting(job)
    }

    private func sendWaiting(_ job: Job) {
        job.waitsForCheck = false
        // Still capturing its last words, it's sent off once they're there (`captured`).
        if let recording = job.recording { sendOff(job, recording) }
        stateDidChange()
    }

    /// The field's X: only the additional instructions are given up, never the instruction. While it records, it
    /// records on. Once it waits, there's nothing left to wait for: it's sent without them, and an addition being
    /// dictated or on its way into the field goes with the field. Until its text is there the field can open again
    /// (`reopenField(of:)`).
    private func fieldClosed() {
        if machine.isRecording, !dictatesIntoField {
            isFieldOpen = false
            stateDidChange()
            return
        }
        guard let job = waitingJob else { return }
        DiagnosticLog.shared.event(.dictation, "field.closed", [
            "characters": job.draft?.addition?.count, "listening": machine.isRecording ? true : nil])
        if machine.isRecording { send(.drop) }
        for addition in queue.filter({ $0.target != nil }) {
            addition.isDropped = true
            cancel(addition)
        }
        job.closedDraft = job.draft
        job.draft = nil
        sendWaiting(job)
    }

    /// The field can open for a dictation whose request is on its way: nothing else records or waits in it meanwhile.
    private func canReopenField(of job: Job) -> Bool {
        !machine.isRecording && waitingJob == nil && !job.isForField && job.engine.isGemini
            && queue.contains { $0 === job }
    }

    /// "With additional instructions" on Instruct's card once the dictation is recorded: its request is stopped, and it
    /// waits for the check again, with what was in the field before, if anything. Instruct comes on with it if it was off.
    private func reopenField(of job: Job) {
        guard canReopenField(of: job) else { return }
        if !job.writes {
            turnInstructOn(job)
            playToggleCue(.polishOn)
        }
        if keyFlippedJob === job {
            keyFlipTask?.cancel()
            keyFlipTask = nil
            keyFlippedJob = nil
        }
        DiagnosticLog.shared.event(.dictation, "field.reopened", ["answered": job.outcome != nil])
        job.stop()
        dismissWaitNotice(for: job.id)
        // Its answer, should it still come, is for a request that's no longer its own.
        job.generation += 1
        job.outcome = nil
        job.sent = nil
        job.count = nil
        job.pastesNow = false
        job.waited = false
        job.draft = job.draft ?? job.closedDraft ?? InstructionDraft()
        job.closedDraft = nil
        job.waitsForCheck = true
        // Those behind it needn't wait for it.
        drain()
    }

    /// An addition on its way into the field, if there's one; else the instruction that waits, for Undo.
    private func cancelWaiting() {
        guard let job = queue.last(where: { $0.target != nil }) ?? waitingJob else { return }
        cancel(job)
        playCue(.cancel)
    }

    /// Esc, a step back at a time. An instruction that waits for its check goes back to recording, as Continue has it, and
    /// the next Esc cancels that. An addition to it goes before that. With the keyboard in a field opened while
    /// recording, it takes away the field alone, as its X does.
    private func escPressed() {
        let isInField = pillModel.isFieldFocused && pillModel.field != nil
        if machine.isRecording {
            return isInField && !fieldCameBack && !dictatesIntoField ? fieldClosed() : send(.cancel)
        }
        if let waiting = waitingJob, isInField || queue.last === waiting, continueWaiting(byEsc: true) { return }
        if isInField { cancelWaiting() } else { send(.cancel) }
    }

    /// The pill's X: the recording's, or, with none, that of the instruction that waits in its field.
    private func pillCanceled() {
        if !machine.isRecording, waitingJob != nil { cancelWaiting() } else { send(.pillCancel) }
    }

    /// Continue comes up where hands-free's check was: the second click of a double one on it doesn't count.
    nonisolated static let continueDelay: TimeInterval = 0.5

    /// Continue on the pill of an instruction that waits for its check: it records on, hands-free, its audio first, with
    /// its selected text and its field as they are. Finished again, it waits again. `byEsc`: Esc, which goes back to the
    /// recording the same way. False when it doesn't record on.
    @discardableResult
    private func continueWaiting(byEsc: Bool = false) -> Bool {
        guard !machine.isRecording, let job = waitingJob, let recording = job.recording,
              !queue.contains(where: { $0.target != nil }),
              byEsc || job.stoppedAt.map({ clock() - $0 >= Self.continueDelay }) ?? true else { return false }
        DiagnosticLog.shared.event(.dictation, "field.continued", [
            "seconds": recording.duration, "esc": byEsc ? true : nil])
        let id = recording.id
        queue.removeAll { $0 === job }
        _ = machine.handle(.jobEnded, now: clock())
        // What `recordOn` brings it back with.
        writeSelections[id] = job.writing
        drafts[id] = job.draft
        polishIDs.remove(id)
        sendIDs.remove(id)
        waitedIDs.remove(id)
        guard !recordOn(recording, engine: job.engine, mode: job.mode) else { return true }
        // The mic didn't start (its error is showing): it waits as before.
        queue.append(job)
        _ = machine.handle(.jobStarted, now: clock())
        stateDidChange()
        return false
    }

    /// An addition whose instruction still waits. Its Retry may come once that one is sent: then it's a dictation like any
    /// other, pasted where the user is.
    private func goesIntoField(_ job: Job) -> Bool {
        job.target != nil && job.target === waitingJob?.draft
    }

    /// What's pasted while the keyboard is in the field (a card's Paste Here, Paste last) goes into it.
    private func putIntoField(_ text: String) -> Bool {
        guard pillModel.isFieldFocused, let draft = pillModel.field?.draft else { return false }
        draft.insert(text)
        return true
    }

    /// The keyboard came into the field or left it. Whose Esc is first goes with it (`HotkeyMonitor.onlyWaits`), and a
    /// text that waited for the keyboard to be back where the user types is pasted.
    private func fieldFocusChanged() {
        stateDidChange()
        guard !pillModel.isFieldFocused, textWaitsForField else { return }
        let delay = keyboardReturnDelay
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !self.pillModel.isFieldFocused, self.textWaitsForField else { return }
            self.textWaitsForField = false
            self.drain()
        }
    }

    /// The field as the pill shows it now; nil while it's closed.
    private var fieldNow: InstructionField? {
        if machine.isRecording, !dictatesIntoField {
            guard isFieldOpen, isWriting, effectiveChoice.isGemini, let draft else { return nil }
            return InstructionField(draft: draft, stage: .recording, isReady: writeSelectionKnown)
        }
        guard let draft = waitingJob?.draft else { return nil }
        let stage: InstructionField.Stage = machine.isRecording ? .listening
            : onTheirWay.contains { $0.target === draft } ? .transcribing : .waiting
        return InstructionField(draft: draft, stage: stage)
    }

    /// Write came on: what's selected right now is the text it changes, read as fn D reads it (Accessibility, else ⌘C
    /// where that can't tell), and the pill says what Write took. Dropped when the dictation is over by then, or Write
    /// went off.
    private func readSelectionForWrite() {
        let generation = recordingGeneration
        let override = selectionOverride, missing = selectionMissingOverride ?? .nothingSelected
        Task { [weak self] in
            var lookup = if let override {
                await override().map { FocusInspector.SelectionLookup(text: $0, outcome: .found) }
                    ?? FocusInspector.SelectionLookup(outcome: missing)
            } else {
                await Self.lookUpSelection(when: "write")
            }
            guard let self, self.recordingGeneration == generation, self.isWriting else { return }
            if Self.copyCanTell(lookup.outcome) { lookup = await self.copiedSelection(after: lookup) }
            guard self.recordingGeneration == generation, self.isWriting, self.machine.isRecording else { return }
            let text = lookup.text?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.writeSelection = text?.isEmpty == false ? lookup.text : nil
            self.writeSelectionKnown = true
            DiagnosticLog.shared.event(.dictation, "write.selection", [
                "found": self.writeSelection != nil, "words": self.writeSelection.map(Self.wordCount)])
            // The chip over the pill counts it for the rest of the dictation (`PillSelectionChip`).
            self.stateDidChange()
        }
    }

    nonisolated static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    /// The send shortcut while dictating: Send on for this dictation (the paper plane in the pill), with a flick up, or
    /// off when pressed again, with the same flick: Send has the one sound. On any model. The dictations on their way
    /// keep theirs: each Send was turned on for its own message, which goes with its own Return.
    private func toggleSend() {
        isSending.toggle()
        playToggleCue(.sendOn)
    }

    // MARK: - The selection

    /// fn D, decided by what's selected right when it's pressed (in a long hands-free dictation, not what was selected
    /// as it started; text selected after fn went down counts too). With text selected it goes into the dictionary.
    /// With nothing selected the pill says to select a word first, and the dictation goes on; where the app couldn't
    /// say (a password field, an app that didn't answer even to ⌘C) a card says why nothing happened, and a held press
    /// ends. The key never reaches the app.
    /// Polish's key off Gemini (`.polish`): with text selected it's polished (`rewriteSelection`);
    /// with none the dictation moves to Gemini, as on any model without a selection.
    /// Keys pressed while the first waits are decided the same way, in order, once the dictation is still on. A
    /// recording canceled meanwhile (Esc) drops them all, even with a new one started since.
    private func actOnceSelectionIsKnown(_ action: SelectionAction) {
        heldKeys.append(action)
        guard heldKeys.count == 1 else { return }
        let override = selectionOverride, missing = selectionMissingOverride ?? .nothingSelected
        let generation = recordingGeneration
        heldKeysGeneration = generation
        Task { [weak self] in
            var fresh = if let override {
                await override().map { FocusInspector.SelectionLookup(text: $0, outcome: .found) }
                    ?? FocusInspector.SelectionLookup(outcome: missing)
            } else {
                await Self.lookUpSelection(when: "key")
            }
            guard let self else { return }
            if Self.copyCanTell(fresh.outcome), self.recordingGeneration == generation {
                fresh = await self.copiedSelection(after: fresh)
            }
            let held = self.heldKeys
            self.heldKeys = []
            guard self.recordingGeneration == generation else {
                self.heldRelease = nil
                return
            }
            var interrupts = false
            var readsAloud = false
            for action in held {
                // A second fn D in a press the first one took over still adds what's selected.
                guard self.machine.isRecording || self.pressTakenByKey else { break }
                let key: KeyStroke
                switch action {
                case .addToDictionary(let stroke): key = stroke
                case .readAloud:
                    readsAloud = true
                    continue
                case .polish(let byKey):
                    guard self.machine.isRecording else { continue }
                    self.isTrayClick = !byKey
                    defer { self.isTrayClick = false }
                    if let text = fresh.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.rewriteSelection(text)
                    } else {
                        self.toggleOnGemini(.polish)
                    }
                    continue
                }
                if let selection = fresh.text {
                    self.addToDictionary(selection)
                } else if fresh.isKnown {
                    // Nothing selected: the key never reaches the app (a "d" in the text); the pill says why nothing
                    // happened, and the dictation goes on.
                    self.send(.keyUsed)
                    self.showKeyHint("Select a word to add it to your dictionary",
                                     symbol: ShortcutAction.addToDictionary.symbolName)
                } else {
                    self.cantReadSelection(fresh.outcome)
                    interrupts = interrupts || key.interruptsHold
                }
            }
            if readsAloud, self.machine.isRecording {
                self.startReadAloud(fresh)
            }
            if interrupts, self.machine.isRecording { self.send(.pttInterrupted) }
            if let release = self.heldRelease {
                self.heldRelease = nil
                self.send(release)
            }
        }
    }

    /// fn's release waits for the keys held in its own recording; with none, or only a canceled recording's, it goes
    /// through.
    private var holdsRelease: Bool {
        !heldKeys.isEmpty && heldKeysGeneration == recordingGeneration
    }

    /// What a key does with the text selected right when it's pressed: fn D adds it to the dictionary, Polish
    /// off Gemini polishes it.
    private enum SelectionAction {
        case addToDictionary(KeyStroke)
        case polish(byKey: Bool)
        /// fn S: read aloud; pressed twice while the selection is looked up, a summary.
        case readAloud
    }

    /// Polish or Instruct on (or off) for the dictation being recorded. Gemini does both: off it the
    /// dictation moves to Gemini, or the pill says why not, and the dictation goes on (to the machine a key pressed
    /// during the hold: its release isn't a tap).
    private func toggleOnGemini(_ toggle: PillToggle) {
        guard effectiveChoice.isGemini || switchesToGemini() else {
            send(.keyUsed)
            showKeyHint("\(toggle.title) works on Gemini only", symbol: toggle.symbolName)
            return
        }
        switch toggle {
        case .polish: send(.polish)
        case .polishInstructed: send(.polishInstructed)
        case .write: send(.write)
        case .send, .pasteNow, .addInstructions: break
        }
    }

    // MARK: - Read aloud

    /// fn S, pressed during the dictation fn started. A tap reads what's selected; held `ReadAloud.summaryHold`, it
    /// reads a summary, nothing asked until one or the other. While a reading is on, that dictation gives way and a
    /// tap pauses it or goes on, a hold reads a summary instead. With nothing selected the pill says to select some
    /// text, and the dictation goes on. Not in hands-free: a dictation that long isn't thrown away for it.
    private func readAloudPressed() {
        guard let readAloud else { return }
        if machine.isRecording, machine.mode == .handsFree {
            send(.keyUsed)
            showKeyHint("Finish the dictation to read aloud", symbol: ShortcutAction.readAloud.symbolName)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if readAloud.isActive {
            // A tap pauses or goes on, a hold reads a summary: the line round the player's edge counts it out. Held
            // before the recording gives way, so its end doesn't start the reading again.
            readAloudKey = .down(since: now)
            readAloud.beginHold(since: now)
            if machine.isRecording {
                pressTakenByKey = true
                send(.discard)
            }
            scheduleSummaryHold(from: now)
            stateDidChange()
            return
        }
        guard machine.isRecording || !heldKeys.isEmpty else { return }
        readAloudKey = .down(since: now)
        scheduleSummaryHold(from: now)
        actOnceSelectionIsKnown(.readAloud)
    }

    /// fn S let go: before `ReadAloud.summaryHold` a tap, read it (or, while it reads, pause or go on).
    private func readAloudReleased() {
        guard case .down = readAloudKey else { return }
        readAloudHoldTask?.cancel()
        readAloudKey = .decided(summary: false)
        settleReadAloudKey()
    }

    /// fn S still down `ReadAloud.summaryHold` after it went down: a summary.
    private func scheduleSummaryHold(from since: TimeInterval) {
        readAloudHoldTask?.cancel()
        readAloudHoldTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ReadAloud.summaryHold))
            guard !Task.isCancelled, let self, case .down(let at) = self.readAloudKey, at == since else { return }
            self.readAloudKey = .decided(summary: true)
            self.settleReadAloudKey()
        }
    }

    /// What fn S's tap or hold decided, once the player holds for it (the selection is known): it's done, and the key
    /// is free. Before that (the lookup still out) the decision waits for `startReadAloud`.
    private func settleReadAloudKey() {
        guard let readAloud, case .decided(let summary) = readAloudKey, readAloud.isHolding else { return }
        readAloudKey = .idle
        readAloud.endHold(summary: summary)
        stateDidChange()
    }

    /// The selection fn S found: the recording gives way without a trace, and the player comes up holding for the
    /// key: let go, it reads; held through, it reads a summary. Decided already (the key was quick), it starts.
    private func startReadAloud(_ lookup: FocusInspector.SelectionLookup) {
        guard let readAloud else { return }
        guard let text = lookup.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if lookup.isKnown {
                send(.keyUsed)
                showKeyHint("Select some text to hear it read aloud", symbol: ShortcutAction.readAloud.symbolName)
            } else {
                cantReadSelectionToRead(lookup.outcome)
            }
            return
        }
        pillModel.endChipFlash()
        pressTakenByKey = true
        send(.discard)
        switch readAloudKey {
        case .down(let since):
            readAloud.hold(text, since: since)
        case .decided(let summary):
            readAloudKey = .idle
            readAloud.read(text, summary: summary)
        case .idle:
            readAloud.read(text, summary: false)
        }
        stateDidChange()
    }

    private func cantReadSelectionToRead(_ outcome: FocusInspector.SelectionLookup.Outcome) {
        let title = outcome == .passwordField ? "Not from a password field"
            : outcome == .tooLong ? "That’s too much text to read aloud" : "Can’t read the selection here"
        toasts.post(Notice(dedupeKey: "readAloud.selection", style: .warning, symbol: "speaker.wave.2",
                           title: title, lifetime: .seconds(6)))
    }

    // MARK: - Selected text, polished

    /// The Gemini that takes selected text: the first among the models fn ⇥ steps through that can be asked now (its
    /// key). nil without one: Polish then says it's Gemini's, as with nothing selected.
    private var selectionModel: PolishSelectionModel? {
        settings.lineup.cycle.first { $0.isGemini && switchRefusal($0) == nil }
            .flatMap { PolishSelectionModel(engine: $0.engine) }
    }

    /// fn P over selected text on GigaAM: the recording gives way without a trace, the pill turns into the
    /// rewrite, and the text goes to Gemini (`selectionModel`) at its Reasoning level. The message
    /// comes up on a card (`rewrittenCard`), to paste over the selection or copy, and History keeps it.
    private func rewriteSelection(_ text: String) {
        guard let model = selectionModel else { return toggleOnGemini(.polish) }
        let route = model.route(effort: model.engine.flatMap(settings.reasoningEffort(for:)))
        settleSelectionRewrite()
        let work = SelectionRewrite(model: model,
                                    estimate: TokenEstimate.learned(from: history.entries, modelID: route?.model))
        work.words = Self.wordCount(text)
        selectionRewrite = work
        DiagnosticLog.shared.event(.dictation, "selection.rewrite", [
            "what": "polish", "characters": text.count, "model": model.rawValue,
            "effort": route?.effort])
        // The chip would come back over the rewrite, naming the dictation's model.
        pillModel.endChipFlash()
        pressTakenByKey = true
        send(.discard)
        playToggleCue(.polishOn)
        let prompt = Polish.textPrompt
        let progress: @Sendable (ChatStreamProgress) -> Void = { [weak self] streamed in
            Task { @MainActor [weak self] in
                guard let self, self.selectionRewrite === work, work.isRunning else { return }
                work.count = work.estimate.count(for: streamed)
                self.refreshPill()
            }
        }
        let override = selectionRewriteOverride, transcription = transcription
        work.task = Task { [weak self] in
            let outcome: Result<TranscriptResult, AppError>
            do {
                let result = if let override {
                    try await override(text, model, route)
                } else if let route {
                    try await transcription.polishText(text, route: route, prompt: prompt, progress: progress)
                } else {
                    throw AppError.engineFailed(model.engine ?? .geminiFlash, "\(model.modelName) can’t be asked.")
                }
                outcome = .success(result)
            } catch let error as AppError {
                outcome = .failure(error)
            } catch {
                outcome = .failure(.engineFailed(model.engine ?? .geminiFlash, ModelStore.oneLine(error)))
            }
            self?.finishSelectionRewrite(work, outcome)
        }
        stateDidChange()
    }

    /// Gemini answered: its message on a card and in History, or why not. Dropped when Esc or a newer rewrite came
    /// first.
    private func finishSelectionRewrite(_ work: SelectionRewrite, _ outcome: Result<TranscriptResult, AppError>) {
        guard selectionRewrite === work, !work.isSettled else { return }
        work.finish()
        defer { stateDidChange() }
        switch outcome {
        case .success(let result):
            let message = Polish.message(from: result.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return selectionRewriteFailed(work, "It returned no text.") }
            DiagnosticLog.shared.event(.dictation, "selection.finished", [
                "model": work.model.rawValue, "outcome": "success", "seconds": result.processingTime,
                "words": Self.wordCount(message)])
            let version = result.version(work.kind, text: message)
            let entry = TranscriptEntry(engine: work.model.engine ?? .geminiFlash, audioDuration: 0, voicedSeconds: 0,
                                        versions: [version])
            history.upsert(entry)
            resolveGeneration(of: version, entryID: entry.id)
            toasts.post(Self.rewrittenCard(message, by: work.model, id: entry.id,
                                           quiet: machine.isRecording))
        case .failure(let error):
            DiagnosticLog.shared.event(.dictation, "selection.finished",
                                       ["model": work.model.rawValue, "outcome": "failure", "code": error.code])
            selectionRewriteFailed(work, Self.homeFailureReason(error, making: work.kind))
        }
    }

    private func selectionRewriteFailed(_ work: SelectionRewrite, _ reason: String) {
        if !machine.isRecording, !hasPendingWork { pillModel.shakeTrigger += 1 }
        toasts.post(Notice(dedupeKey: "selection.failed", style: .warning,
                           symbol: "wand.and.sparkles", title: "Couldn’t polish the selected text",
                           body: reason, lifetime: .seconds(8), sound: .alert))
    }

    /// Esc, or a newer one: what Gemini still writes is stopped and dropped.
    private func settleSelectionRewrite() {
        guard let work = selectionRewrite, work.isRunning else { return }
        work.settle()
        stateDidChange()
    }

    nonisolated static let rewrittenCardPrefix = "dictation.rewritten."

    /// "Polished by Gemini 4 Neon": the selected text rewritten, to paste over it while it's still
    /// selected (as written: General → Pasting is for dictations) or copy. Up as long as a written dictation's card
    /// (`writtenCard`), for the reading.
    nonisolated static func rewrittenCard(_ text: String, by model: PolishSelectionModel, id: UUID,
                                          quiet: Bool = false) -> Notice {
        let seconds = (12 + Double(wordCount(text)) / 20) * ToastCountdown.speed
        return Notice(dedupeKey: rewrittenCardPrefix + id.uuidString, style: .info,
                      symbol: "wand.and.sparkles", title: "Polished by \(model.modelName)", transcript: text,
                      actions: [NoticeAction(title: "Paste Here", kind: .pasteText(text, by: nil, in: .pushToTalk),
                                             isPrimary: true),
                                NoticeAction(title: "Copy", kind: .copyText(text))],
                      lifetime: .seconds(seconds), sound: quiet ? nil : .polishReady, recordingID: id,
                      isPasteCard: true, waitsForDictation: true)
    }

    /// The pill's Polish or Instruct off Gemini: the dictation moves to Gemini, as Switch model would take it
    /// there, when Gemini is in the lineup's cycle and can take it now (its key). True once it's on Gemini.
    private func switchesToGemini() -> Bool {
        guard machine.isRecording, let gemini = settings.lineup.cycle.first(where: \.isGemini),
              switchRefusal(gemini) == nil else { return false }
        selectModelForCurrentDictation(gemini)
        return effectiveChoice.isGemini
    }

    /// Accessibility couldn't say what's selected, but ⌘C can: the app shows no focused element (Chrome, Electron
    /// apps, VS Code), doesn't say what's selected in it, or didn't answer in time.
    private static func copyCanTell(_ outcome: FocusInspector.SelectionLookup.Outcome) -> Bool {
        outcome == .noFocusedElement || outcome == .selectionUnsupported || outcome == .timedOut
    }

    /// What ⌘C copies where Accessibility couldn't say (`TextInserter.copySelection`): only for a key pressed for the
    /// selection, never as a dictation starts, so clipboard history doesn't get every dictation. The lookup as it
    /// was when copying can't be tried. Logged with the outcome and the length, never the text.
    private func copiedSelection(after lookup: FocusInspector.SelectionLookup) async -> FocusInspector.SelectionLookup {
        let copy: TextInserter.SelectionCopy
        if let selectionCopyOverride {
            copy = await selectionCopyOverride()
        } else if selectionOverride != nil {
            return lookup
        } else {
            copy = await inserter.copySelection()
        }
        let result: FocusInspector.SelectionLookup = switch copy {
        case .text(let text) where text.count > FocusInspector.maxSelection:
            .init(outcome: .tooLong, app: lookup.app)
        case .text(let text): .init(text: text, outcome: .found, app: lookup.app)
        case .nothing: .init(outcome: .nothingSelected, app: lookup.app)
        case .unavailable: lookup
        }
        DiagnosticLog.shared.event(.dictation, "selection.copied", [
            "app": lookup.app ?? "none", "outcome": result.outcome.rawValue, "characters": result.text?.count])
        return result
    }

    /// fn D where the app couldn't say what's selected: the key isn't typed over what may be, and a card says why
    /// nothing happened (a push-to-talk hold ends with it). A selection too long for Accessibility is too long for the
    /// dictionary too.
    private func cantReadSelection(_ outcome: FocusInspector.SelectionLookup.Outcome) {
        switch outcome {
        case .tooLong:
            postDictionaryRefusal(.tooLong)
        case .passwordField:
            toasts.post(Notice(dedupeKey: Self.dictionaryNoteKey, style: .warning, symbol: "character.book.closed",
                               title: "Not from a password field", lifetime: .seconds(6)))
        default:
            toasts.post(Notice(dedupeKey: Self.dictionaryNoteKey, style: .warning, symbol: "character.book.closed",
                               title: "Can’t read the selection here",
                               body: "This app doesn’t share what’s selected. You can add the word in Dictionary.",
                               actions: [NoticeAction(title: "Open Dictionary", kind: .openHub(.dictionary),
                                                      isPrimary: true)],
                               lifetime: .seconds(8)))
        }
    }

    /// A word about a key over the pill for a moment (`PillModel.keyHint`); with no pill on screen (Never), a short
    /// notice in its place.
    /// Nothing with General → "Hints above the pill" off.
    private func showKeyHint(_ text: String, symbol: String) {
        guard settings.showsPillHints else { return }
        if pillModel.isPresented {
            pillModel.showKeyHint(text, symbol: symbol)
        } else {
            toasts.post(Notice(dedupeKey: "key.hint", style: .info, symbol: "info.circle", title: text,
                               lifetime: .seconds(3)))
        }
    }

    /// A look at the selection, logged with the app and the outcome (`when`: "key" for fn D, "write" as Write comes
    /// on), never the text: why fn D or fn W found nothing in some app shows in the log.
    private nonisolated static func lookUpSelection(when: String) async -> FocusInspector.SelectionLookup {
        let lookup = await FocusInspector.lookUpSelection()
        // For Write, nothing selected is the usual case (a new text): only fn D logs it.
        if lookup.outcome != .found, when == "key" || lookup.outcome != .nothingSelected {
            DiagnosticLog.shared.event(.dictation, "selection.none", ["when": when, "app": lookup.app ?? "none",
                                                                      "why": lookup.outcome.rawValue])
        }
        return lookup
    }

    // MARK: - The pill's buttons while a dictation is processed

    /// Polish, Send or Instruct clicked on the pill of a dictation being processed, as it would be while it records:
    /// lit on its tray, by key with their sounds. Polish and Instruct have it sent to
    /// Gemini again at once, with the new prompt (still capturing its tail, its request goes with what's chosen then:
    /// `captured`); Send only has Return pressed after its paste. On GigaAM Polish and Instruct do nothing: there's
    /// no prompt to change.
    private func toggle(_ toggle: PillToggle, of job: Job, resendsNow: Bool = true) {
        switch toggle {
        case .polish, .polishInstructed, .write:
            guard job.engine.isGemini else { return }
            switch toggle {
            case .polish:
                job.polishes.toggle()
                job.polishInstructed = false
                if job.polishes { job.writes = false }
                playToggleCue(job.polishes ? .polishOn : .polishOff)
            case .polishInstructed:
                let on = !(job.polishes && job.polishInstructed)
                job.polishes = on
                job.polishInstructed = on
                if on { job.writes = false }
                playToggleCue(on ? .polishOn : .polishOff)
            default:
                // Instruct. On its way the selection, if any, is the one read as it came on while it recorded. Its text
                // isn't pasted, so Send goes off with it.
                if job.writes { job.writes = false } else { turnInstructOn(job) }
                playToggleCue(job.writes ? .polishOn : .polishOff)
            }
            DiagnosticLog.shared.event(.dictation, "processing.toggle", [
                "button": toggle.rawValue, "polish": job.polishes, "write": job.writes ? true : nil, "instructed": job.polishInstructed ? true : nil])
            if !resendsNow {
                if let other = keyFlippedJob, other !== job { settleKeyFlips() }
                keyFlippedJob = job
                keyFlipTask?.cancel()
                let settle = keyFlipSettle
                keyFlipTask = Task { [weak self] in
                    try? await Task.sleep(for: settle)
                    guard !Task.isCancelled else { return }
                    self?.settleKeyFlips()
                }
            } else if job.recording != nil, job.sent != job.choice {
                DiagnosticLog.shared.event(.dictation, "processing.resent", [
                    "polish": job.polishes, "write": job.writes, "answered": job.outcome != nil])
                run(job)
            }
        case .send:
            // A click away holds its text on a card: there's no paste for Return to follow. The plane and Send's key
            // take the click away back first (`takeBackClickAway(of:by:byKey:)`).
            guard !job.isHeldByClick else { return }
            job.sends.toggle()
            playToggleCue(.sendOn)
            DiagnosticLog.shared.event(.dictation, "processing.toggle", ["button": "send", "on": job.sends])
        case .pasteNow:
            pasteNow(job)
        case .addInstructions:
            reopenField(of: job)
        }
    }

    private func turnInstructOn(_ job: Job) {
        job.writes = true
        job.polishes = false
        job.polishInstructed = false
        job.sends = false
        job.sendOffByClick = false
    }

    /// Paste now, on the tray of a dictation whose text waits for an older one's: it goes in at once (right after the
    /// one being pasted this moment, if any), ahead of them, with its Send; they follow in their order. Its pill leaves
    /// from where it stands.
    private func pasteNow(_ job: Job) {
        guard canPasteNow(job) else { return }
        job.pastesNow = true
        DiagnosticLog.shared.event(.dictation, "processing.pasteNow", [
            "ahead": queue.prefix { $0 !== job }.count, "sends": job.sends ? true : nil])
        drain()
    }

    /// Its text is there and waited for an older dictation's to be pasted first: its pill says "ready" until it's gone,
    /// while it's pasted too. One pasted the moment its text came never says it, nor one with no words (no speech):
    /// it never pastes.
    private func showsReady(_ job: Job) -> Bool {
        guard job.waited, case .success(let result)? = job.outcome,
              job === deliveringJob || queue.contains(where: { $0 === job }) else { return false }
        return !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Ready and still waiting, not one whose text goes to a card (held by a click away, or Instruct's) or into the field,
    /// not already on its way in. Nor any while the keyboard is in the field: the paste would go there.
    private func canPasteNow(_ job: Job) -> Bool {
        showsReady(job) && job !== deliveringJob && !job.isHeldByClick && !job.writes && !job.isForField
            && !job.pastesNow && !pillModel.isFieldFocused
    }

    // MARK: - A click away holds the paste

    /// A click (left or right button) outside the app's own windows (`ClickAwayMonitor`). With General → Pasting's "Hold
    /// the paste after a click" on, a dictation being processed (from its stop until its text is pasted, it fails or
    /// it's canceled) isn't pasted: the user may be typing somewhere else by now. The pill's outline turns dashed, and
    /// its text comes up on a card instead (`clickedAwayCard`), and three ticks roll down (`.pasteHeld`), the one sound of
    /// the click: Send goes off for it too, and the plane leaves the pill; the tray stays out, and the plane there, or a
    /// click on the pill, takes the click away back and turns Send on again. While a new dictation records the click is
    /// quiet, as the card is. One click is enough; another changes nothing. It holds every dictation on its way at the
    /// click, each on its own pill; a dictation still recording isn't one of them: clicking into another field is part
    /// of dictating it. Switching to another app (⌘Tab) counts as a click away. With the setting off the text is pasted
    /// wherever the user is now, but Send still goes off: its Return would send the message somewhere else. Instruct's
    /// dictations don't notice a click: their text comes up on a card either way.
    func clickedAway() {
        let holds = settings.holdsPasteAfterClick
        // The one being pasted right now too, until its ⌘V goes (`insert(_:unless:)`) and its Return after it.
        let jobs = (queue + [deliveringJob].compactMap { $0 })
            .filter { !$0.isHeldByClick && !$0.writes && !$0.isForField && (holds || $0.sends) }
        guard !jobs.isEmpty else { return }
        var sendOff = false
        for job in jobs {
            if holds { job.isHeldByClick = true }
            if job.sends {
                job.sends = false
                // Taking the click back (the dashed pill) turns it on again; without a hold there's nothing to take back.
                job.sendOffByClick = holds
                sendOff = true
            }
        }
        if holds {
            if !machine.isRecording { playCue(.pasteHeld) }
        } else if sendOff {
            // Nothing held: Send's own sound, as when its key turns it off.
            playCue(.sendOn)
        }
        DiagnosticLog.shared.event(.dictation, "processing.clickedAway",
                                   ["sendOff": sendOff ? true : nil, "held": holds ? nil : false])
        stateDidChange()
    }

    /// A click on a dashed pill takes the click away back for its dictation: the outline is solid again, the dictation
    /// is pasted after all (where the user is now), and Send is on again if that click turned it off, with the plane.
    /// Three ticks go up (`.pasteTakenBack`), quiet while a new dictation records. Other dashed pills stay held. A click
    /// elsewhere holds it again.
    private func takeBackClickAway(of job: Job, quietly: Bool = false) {
        guard job.isHeldByClick, queue.contains(where: { $0 === job }) else { return }
        job.isHeldByClick = false
        var sendOn = false
        if job.sendOffByClick {
            job.sendOffByClick = false
            job.sends = true
            sendOn = true
        }
        if !quietly, !machine.isRecording { playCue(.pasteTakenBack) }
        DiagnosticLog.shared.event(.dictation, "processing.clickTakenBack", ["sendOn": sendOn ? true : nil])
        stateDidChange()
    }

    /// Every dashed dictation's click away taken back, silently, as the talk key goes down over them (`aim`): they're
    /// pasted in order, where the user is now, unless `holdAgainWhatAimTookBack` follows. Returns them.
    private func takeBackHeldClickAways() -> [Job] {
        let held = queue.filter(\.isHeldByClick)
        for job in held { takeBackClickAway(of: job, quietly: true) }
        return held
    }

    /// The aimed press turned out to be something else than a tap of the talk key (a second press for a new dictation,
    /// fn Space, one of its keys, another key): the dictations it took the click away back for are held again, silently,
    /// with Send off as it was.
    private func holdAgainWhatAimTookBack() {
        guard let held = talkKeyAim?.tookBack, !held.isEmpty else { return }
        talkKeyAim?.tookBack = []
        for job in held where !job.isHeldByClick && queue.contains(where: { $0 === job }) {
            job.isHeldByClick = true
            guard job.sends else { continue }
            job.sends = false
            job.sendOffByClick = true
        }
        DiagnosticLog.shared.event(.dictation, "processing.heldAgain", ["count": held.count])
    }

    /// An aimed press took its click away back, and a second press may still make it dashed again: its text waits for
    /// that instead of being pasted.
    private func waitsForSecondPress(_ job: Job) -> Bool {
        talkKeyAim?.tookBack.contains { $0 === job } == true
    }

    /// The plane clicked on a dashed pill, or Polish's, Instruct's or Send's key pressed over it: the click
    /// away is taken back, as a click on the pill would, and the button does what it does. The pill's outline is solid
    /// again and its text is pasted where the user is now. The plane, and Send's key, turn Send on (Return follows the
    /// paste); Polish and Instruct turn on or off as their keys do. One sound, the key's own (a click has none):
    /// the taking back is quiet under it. Off Gemini, Polish and Instruct change nothing but the taking back, which plays
    /// its three ticks.
    private func takeBackClickAway(of job: Job, by toggle: PillToggle, byKey: Bool) {
        switch toggle {
        case .send:
            takeBackClickAway(of: job, quietly: true)
            job.sends = true
            playToggleCue(.sendOn)
            DiagnosticLog.shared.event(.dictation, "processing.toggle", ["button": "send", "on": true, "tookBack": true])
        case .polish, .polishInstructed, .write:
            guard job.engine.isGemini else { return takeBackClickAway(of: job) }
            takeBackClickAway(of: job, quietly: true)
            self.toggle(toggle, of: job, resendsNow: !byKey)
        case .pasteNow, .addInstructions:
            break
        }
    }

    /// Listens for clicks only while one would hold a dictation's paste.
    private var watchesClicks: Bool {
        (queue + [deliveringJob].compactMap { $0 }).contains {
            !$0.isHeldByClick && !$0.writes && !$0.isForField && (settings.holdsPasteAfterClick || $0.sends)
        }
    }

    nonisolated static let clickedAwayCardPrefix = "dictation.clickedAway."
    nonisolated static let writtenCardPrefix = "dictation.written."

    /// Instruct's text, which is never pasted by itself: a card of the text with no title over it (VoiceOver says one),
    /// what Gemini corrected or added under it if anything, Paste Here (by Pasting's rules for `model`, the one that
    /// wrote it, in a dictation of `mode`) and Copy. Up longer than a clicked-away card, for the reading: 12 s and a
    /// second for every 20 words, longer while the pointer is over it, and waiting while a dictation records.
    nonisolated static func writtenCard(_ text: String, notes: [Write.Note], by model: ModelChoice?,
                                        in mode: DictationMachine.Mode, id: UUID, quiet: Bool = false) -> Notice {
        let words = text.split(whereSeparator: \.isWhitespace).count
        let seconds = (12 + Double(words) / 20) * ToastCountdown.speed
        return Notice(dedupeKey: writtenCardPrefix + id.uuidString, style: .info, symbol: "pencil",
                      title: "Instruct", showsTitle: false, transcript: text,
                      writeNotes: notes.isEmpty ? nil : notes,
                      actions: [NoticeAction(title: "Paste Here", kind: .pasteText(text, by: model, in: mode),
                                             isPrimary: true),
                                NoticeAction(title: "Copy", kind: .copyText(text))],
                      lifetime: .seconds(seconds), sound: quiet ? nil : .polishReady, recordingID: id,
                      isPasteCard: true, waitsForDictation: true)
    }

    /// "Not pasted: you clicked away": a card of the dictation's text (`Notice.isPasteCard`), Paste Here (by General →
    /// Pasting's rules for `model`, the one that wrote it, in a dictation of `mode`) and Copy. Neither ↩ nor Esc is
    /// its: the user clicked into something else, and is likely typing there. Up for 6 s and a second for every 20
    /// words, longer while the pointer is over it; its countdown waits while a dictation records
    /// (`Notice.waitsForDictation`). One per dictation (`id`). `quiet`: it comes up without its sound.
    nonisolated static func clickedAwayCard(_ text: String, by model: ModelChoice?, in mode: DictationMachine.Mode,
                                            id: UUID, quiet: Bool = false) -> Notice {
        let words = text.split(whereSeparator: \.isWhitespace).count
        let seconds = (6 + Double(words) / 20) * ToastCountdown.speed
        return Notice(dedupeKey: clickedAwayCardPrefix + id.uuidString, style: .info, symbol: "cursorarrow.click",
                      title: "Not pasted: you clicked away", transcript: text,
                      actions: [NoticeAction(title: "Paste Here", kind: .pasteText(text, by: model, in: mode),
                                             isPrimary: true),
                                NoticeAction(title: "Copy", kind: .copyText(text))],
                      lifetime: .seconds(seconds), sound: quiet ? nil : .polishReady, isPasteCard: true,
                      waitsForDictation: true)
    }

    // MARK: - A cancel's notice

    /// A cancel's notice ("Dictation canceled · Undo", "Dictation stopped · Undo") is up and nothing records or is
    /// processed: bare Esc closes it, as its X does, and the app keeps the key (`syncEscKey`). While a dictation is
    /// busy Esc cancels that one instead, and the notice stays.
    private var escClosesUndoNotice: Bool {
        !machine.isBusy && toasts.notices.contains { $0.dedupeKey == Self.canceledNoticeKey }
    }

    /// Esc with a cancel's notice up (`escClosesUndoNotice`): it goes.
    private func closeUndoNotice() {
        guard escClosesUndoNotice else { return }
        DiagnosticLog.shared.event(.dictation, "undo.closedByEsc")
        toasts.dismiss(dedupeKey: Self.canceledNoticeKey)
    }

    /// The Undo button of a cancel's notice: only a click on it brings the recording back.
    nonisolated static var undoAction: NoticeAction { NoticeAction(title: "Undo", kind: .undoCancel, isPrimary: true) }

    /// Esc is the app's while selected text is being rewritten (it stops that) or a cancel's notice can close
    /// (`escClosesUndoNotice`), and reaches other apps the rest of
    /// the time (while a dictation is busy, it cancels that one).
    private func syncEscKey() {
        let takesEsc = escClosesUndoNotice || selectionRewrite?.isRunning == true && !machine.isBusy
        if hotkeys.cardClose != takesEsc { hotkeys.cardClose = takesEsc }
    }

    // MARK: - Dictionary

    /// The dictionary key over a selection: the selection goes into the dictionary (`UserDictionary`), and a one-line
    /// toast names the word for a second. A push-to-talk hold was only the way to the key, so its dictation gives way
    /// (kept for Undo only if something was said in it); a hands-free dictation goes on, fn's release included.
    private func addToDictionary(_ text: String) {
        let before = settings.dictionary
        let result = settings.dictionary.add(text)
        if machine.mode != .pushToTalk {
            send(.keyUsed)
        } else {
            pressTakenByKey = true
            pillModel.endChipFlash()
            send(.discard)
        }
        switch result {
        case .added(let word, let replaced):
            DiagnosticLog.shared.event(.dictation, "dictionary.added", [
                "characters": word.count, "words": settings.dictionary.words.count, "respelled": replaced != nil])
            toasts.post(Self.dictionaryCard(added: word, replacing: replaced))
        case .alreadyThere(let word):
            toasts.post(Self.dictionaryCard(alreadyThere: word))
        case .invalid(let reason):
            postDictionaryRefusal(reason)
        }
    }

    private func postDictionaryRefusal(_ reason: UserDictionary.InvalidReason) {
        toasts.post(Notice(dedupeKey: Self.dictionaryNoteKey, style: .warning, symbol: "character.book.closed",
                           title: "Select a word or a name", body: Self.dictionaryRefusal(reason),
                           lifetime: .seconds(8), sound: .alert))
    }

    /// Why a selection can't go into the dictionary, in the card's words.
    nonisolated static func dictionaryRefusal(_ reason: UserDictionary.InvalidReason) -> String {
        switch reason {
        case .empty: "Nothing’s left once the punctuation around it is trimmed."
        case .lines: "The dictionary takes one line at a time."
        case .tooLong: "The dictionary takes up to \(UserDictionary.maxLength) characters at a time."
        case .tags: "The dictionary can’t take “<” or “>”."
        }
    }

    /// What fn D did with a word: added, or already there. The next fn D's takes its place.
    nonisolated static let dictionaryCardKey = "dictionary.added"
    /// "Select a word or a name", "Can’t read the selection here".
    nonisolated static let dictionaryNoteKey = "dictionary.note"

    /// How long fn D's one line stays: a second on screen (`ToastCountdown.speed`). fn D was meant; the toast only
    /// names the word.
    nonisolated static let dictionaryCardLifetime: NoticeLifetime = .seconds(2)

    /// "Added “Wispr Flow”", or "“WISPR” replaces “Wispr”" for a spelling it took the place of: one line, no buttons,
    /// gone in a second. Taking a word out is the Dictionary page's.
    nonisolated static func dictionaryCard(added word: String, replacing replaced: String? = nil) -> Notice {
        let title = replaced.map { "“\(word)” replaces “\($0)”" } ?? "Added “\(word)”"
        return Notice(dedupeKey: dictionaryCardKey, style: .info, symbol: "character.book.closed", title: title,
                      lifetime: dictionaryCardLifetime, sound: .dictionaryAdded)
    }

    /// "Already there: “Wispr Flow”", as briefly, without the sound of an add.
    nonisolated static func dictionaryCard(alreadyThere word: String) -> Notice {
        Notice(dedupeKey: dictionaryCardKey, style: .info, symbol: "character.book.closed",
               title: "Already there: “\(word)”", lifetime: dictionaryCardLifetime)
    }

    /// Another choice for this dictation. The user's own pick (Switch model, the pill's menu) brings up the chip with
    /// the model's name and a soft tick; hands-free's own model as fn Space comes shows in the pill's tint alone.
    /// Polish and Instruct go off away from Gemini.
    private func switchModel(to choice: ModelChoice?, byUser: Bool = true) {
        modelOverride = choice
        if byUser { pickedModel = true }
        if isPolishing, !effectiveChoice.isGemini { isPolishing = false; isPolishInstructed = false }
        if isWriting, !effectiveChoice.isGemini { stopWriting() }
        if byUser { pillModel.engineChipPulse &+= 1 }
        if pillModel.showsTabHint { pillModel.showsTabHint = false }
        if byUser { playToggleCue(.modelSwitch) }
        // Hands-free's own switch is settled by `send`, which knows whether fn Space came.
        if byUser { retryRefusedCapture() }
    }

    /// The model the hold was refused for (`pendingRefusal`, `deferredRefusal`) is no longer the dictation's: the mic
    /// opens for the new one, and the old refusal is never told. Only the new model's own refusal is, when it has one.
    private func retryRefusedCapture() {
        guard pendingRefusal != nil || deferredRefusal != nil else { return }
        pendingRefusal = nil
        clearDeferredRefusal()
        guard let failure = beginCapture() else { return }
        if machine.capture.isArming {
            pendingRefusal = failure
        } else {
            execute(machine.handle(.captureFailed(failure), now: clock()))
        }
    }

    /// A switch that can't happen: the model stays, the pill shakes, and a notice says why. What the OpenRouter key
    /// can't pay for (every step it blocked), or else the first blocked step's own problem ("GigaAM v3 isn’t
    /// downloaded yet", with Download).
    private func rejectSwitch(blocked: [(choice: ModelChoice, error: AppError)]) {
        pillModel.shakeTrigger += 1
        let keyProblem = openRouterKeyProblem
        let keyBlocked = blocked.filter { keyProblem != nil && $0.error == keyProblem }.map(\.choice)
        if !keyBlocked.isEmpty {
            if case .invalid = account.status { account.refreshIfStale(maxAge: 30) }
            toasts.post(Self.switchWithoutKeyNotice(account.status, blocked: keyBlocked))
        } else if let first = blocked.first {
            var notice = first.error.notice(recordingID: nil, fallbackEngine: nil, engine: first.choice.engine)
            notice.dedupeKey = Self.switchModelNoticeKey
            toasts.post(notice)
        }
    }

    /// What a switch to models the OpenRouter key can't pay for (`blocked`, in cycle order) says: "Flash needs an
    /// OpenRouter key", "Flash needs OpenRouter credit".
    static func switchWithoutKeyNotice(_ status: KeyStatus, blocked: [ModelChoice]) -> Notice {
        let list = ModelChoice.sentenceList(blocked.isEmpty ? [.gemini] : blocked)
        let subject = "\(list.names) \(list.isPlural ? "need" : "needs")"
        if case .noCredit = status {
            return Notice(dedupeKey: switchModelNoticeKey, style: .warning, symbol: "creditcard",
                          title: "\(subject) OpenRouter credit", body: "Add credit to switch models.",
                          actions: [NoticeAction(title: "Add Credit", kind: .openURL(OpenRouterLinks.credits), isPrimary: true)],
                          lifetime: .seconds(8))
        }
        let body = switch status {
        case .invalid: "OpenRouter rejected yours. Update it to switch models."
        case .failed: "\(Brand.name) can’t read yours. Check it to switch models."
        default: "Add one to switch models while dictating."
        }
        let button = switch status {
        case .invalid, .failed: "Update Key"
        default: "Add Key"
        }
        return Notice(dedupeKey: switchModelNoticeKey, style: .warning, symbol: "key.fill",
                      title: "\(subject) an OpenRouter key", body: body,
                      actions: [NoticeAction(title: button, kind: .openHub(.apiKeys), isPrimary: true)],
                      lifetime: .seconds(8))
    }

    static let switchModelNoticeKey = "switchModel"

    /// Starts the hint timer when a push-to-talk hold confirms, and hides the hint when the hold ends.
    private func updateSwitchHint() {
        guard case .listening(let downAt) = machine.capture else {
            switchHintTask?.cancel()
            switchHintTask = nil
            switchHintHold = nil
            if pillModel.showsTabHint { pillModel.showsTabHint = false }
            return
        }
        guard switchHintHold != downAt else { return }
        switchHintHold = downAt
        switchHintTask?.cancel()
        guard runsTimers else { return }
        let delay = max(0, downAt + switchHintDelay - clock())
        switchHintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.showSwitchHintIfDue()
        }
    }

    /// The hint timer's action (tests call it directly): a push-to-talk hold on the main model that has lasted
    /// `switchHintDelay` shows the Switch model hint, its first `AppSettings.switchHintLimit` times.
    func showSwitchHintIfDue() {
        guard case .listening(let downAt) = machine.capture, clock() - downAt >= switchHintDelay - 0.01,
              !pillModel.showsTabHint, modelOverride == nil, canSwitchModels, settings.showsPillHints,
              settings.shortcuts[.switchModel] != nil,
              settings.switchHintShownCount < AppSettings.switchHintLimit else { return }
        settings.switchHintShownCount += 1
        pillModel.showsTabHint = true
    }

    private func recording(for id: UUID) -> Recording? {
        if let kept = retained[id] { return kept }
        return history.entry(id: id).flatMap { history.loadRecording(for: $0) }
    }

    // MARK: - Pill and status

    private var hasPendingWork: Bool { !queue.isEmpty || isDelivering }

    /// The pill's phase as recordings count it: a press that hasn't committed reads as the phase under it (rest or
    /// processing), though the pill already shows it, so a quick tap or an fn combo is never taken for a
    /// recording (onboarding practice).
    var committedPillPhase: PillPhase {
        let phase = pillModel.phase
        guard machine.capture.isUncommittedPress, phase.isRecording else { return phase }
        return pendingJobCount > 0 ? .processing : .rest
    }

    /// A one-shot error shake. PillModel keeps the flourish on screen for its minimum time and settles back by
    /// itself, even when the next `refreshPill` already asks for rest.
    /// `message` says it in words inside the capsule instead of the glyph and the shake.
    private func flashError(message: String? = nil, model: ModelChoice? = nil) {
        lastErrorFlashAt = clock()
        onDictationFailed?()
        showErrorFlash(message: message, model: model)
    }

    /// Only a real recording suppresses the shake. The dots of a press that hasn't committed hold it back
    /// until the press folds away (a quick tap, an fn combo), so the shake is never lost to it.
    private func showErrorFlash(message: String? = nil, model: ModelChoice? = nil) {
        guard !machine.capture.isListeningOrLocked else { return }
        if machine.capture.isUncommittedPress {
            isErrorFlashDeferred = true
            deferredErrorMessage = message
            deferredErrorModel = model
            return
        }
        isErrorFlashDeferred = false
        deferredErrorMessage = nil
        deferredErrorModel = nil
        // Leave any recording phase first, so the shake lands on the idle/processing pill.
        refreshPill()
        // Turns an idle or processing pill into the error flash, or re-shakes one already showing. Set after the
        // refresh: leaving for rest or processing clears the words.
        pillModel.errorMessage = message
        pillModel.errorModel = message == nil ? nil : model
        pillModel.shakeTrigger += 1
    }

    /// Plays the shake held back during a press once the press has folded away, or drops it if the press
    /// committed.
    private func replayDeferredErrorFlash() {
        guard isErrorFlashDeferred, !machine.capture.isUncommittedPress else { return }
        isErrorFlashDeferred = false
        guard machine.capture == .idle else { return }
        lastErrorFlashAt = clock()
        showErrorFlash(message: deferredErrorMessage, model: deferredErrorModel)
    }

    /// Read Aloud's pill changed: while the player waits for its voice (fn S held, the summary written, the first
    /// words on their way) the dictation pill waits for it as for a dictation's text, and only the voice brings the
    /// player out of it. Read on every change while it waits, and once more as it stops.
    func readAloudChanged() {
        let waits = readerWaits
        guard waits || readerWaited else { return }
        readerWaited = waits
        refreshPill()
    }

    /// The player waits for its voice: the dictation pill shows it processing, the summary's count in it.
    private var readerWaits: Bool { readAloud?.pill?.waitsOnPill == true }
    @ObservationIgnored private var readerWaited = false

    private func refreshPill() {
        let rewrite = selectionRewrite?.isRunning == true ? selectionRewrite : nil
        let reader = readerWaits && rewrite == nil ? readAloud?.pill : nil
        let idle: PillPhase = hasPendingWork || rewrite != nil || reader != nil ? .processing : .rest
        let phase: PillPhase
        switch machine.capture {
        case .arming, .listening:
            // From key-down on: an empty equalizer until the first buffer, then the voice.
            phase = .listening
        case .locked, .lockedStopPending:
            phase = .locked
        case .idle:
            phase = idle
        }
        // An idle request doesn't cut the error flourish short: PillModel holds it for its minimum time.
        if pillModel.phase != phase { pillModel.phase = phase }
        // The dictation's model from key-down until its text lands: the tint (and the chip) stay through processing.
        let session: ModelChoice? = if phase.isRecording || modelOverride != nil {
            effectiveChoice
        } else if phase == .processing, let job = pillJob {
            ModelChoice(engine: job.engine)
        } else if phase == .processing, let rewrite {
            rewrite.model.choice
        } else {
            // Read Aloud's too: its pill is white-edged (`readerEdge`), whichever model writes the summary.
            nil
        }
        if pillModel.sessionModel != session { pillModel.sessionModel = session }
        let polishes = phase.isRecording ? isPolishing && effectiveChoice.isGemini
            : phase == .processing && (pillJob.map(\.polishes) ?? (rewrite != nil))
        if pillModel.polishes != polishes { pillModel.polishes = polishes }
        let sends = phase.isRecording ? isSending : phase == .processing && pillJob?.sends == true
        if pillModel.sends != sends { pillModel.sends = sends }
        // Dashed while the dictation on the pill is held by a click away, and still as the pill leaves with it: only
        // the next dictation (or a processing pill that isn't one held) is solid again.
        let holdsPaste = phase == .processing ? pillJob?.isHeldByClick == true
            : phase.isRecording ? false : pillModel.holdsPaste
        if pillModel.holdsPaste != holdsPaste { pillModel.holdsPaste = holdsPaste }
        // Dashed from the moment Instruct comes on: its text is never pasted by itself. As the pill leaves, too.
        let isNeverPasted = phase.isRecording ? isWriting && effectiveChoice.isGemini
            : phase == .processing ? pillJob?.writes == true : pillModel.isNeverPasted
        if pillModel.isNeverPasted != isNeverPasted { pillModel.isNeverPasted = isNeverPasted }
        // Recorded, and nothing sent: it waits for its field's check.
        let waitingLength = phase == .processing ? pillJob.flatMap(lengthIfWaiting) : nil
        if pillModel.waitingLength != waitingLength { pillModel.waitingLength = waitingLength }
        // Its text is there, waiting for an older one's: "ready", never the wave of one still being written.
        let isReady = phase == .processing && pillJob.map(showsReady) == true
        if pillModel.isReady != isReady { pillModel.isReady = isReady }
        // The same job's count: with several in flight, the newest one's.
        let count = phase == .processing ? (pillJob.map(\.count) ?? rewrite?.count ?? reader?.count) : nil
        if pillModel.tokenCount != count { pillModel.tokenCount = count }
        // With a dictation on the pill, the reading is behind it (`PillModel.readerIsBehind`).
        let readerIsOnPill = phase == .processing && pillJob == nil && reader != nil
        if pillModel.readerIsOnPill != readerIsOnPill { pillModel.readerIsOnPill = readerIsOnPill }
        // White while fn S is held, filling; round, it's a summary, and it stays white until the voice comes.
        let readerEdge: ReaderEdge? = if phase == .processing, pillJob == nil, let reader {
            reader.isSummary ? .full : reader.holdStartedAt.map { .filling(since: $0) }
        } else {
            nil
        }
        if pillModel.readerEdge != readerEdge { pillModel.readerEdge = readerEdge }
        // The selected text it works on, counted over the pill: Instruct's while it's dictated and written (its field,
        // while it's open, has that place), the text Polish rewrites on GigaAM while Gemini does.
        let field = fieldNow
        let selectionChip: PillSelectionChip? = if field != nil {
            nil
        } else if phase.isRecording, isWriting, effectiveChoice.isGemini, let writeSelection {
            PillSelectionChip(toggle: .write, words: Self.wordCount(writeSelection))
        } else if phase == .processing, let job = pillJob {
            job.writes ? job.writeSelection.map { PillSelectionChip(toggle: .write, words: Self.wordCount($0)) } : nil
        } else if phase == .processing, let rewrite {
            PillSelectionChip(toggle: .polish, words: rewrite.words)
        } else {
            nil
        }
        if pillModel.selectionChip != selectionChip { pillModel.selectionChip = selectionChip }

        if phase.isRecording, let started = machine.recordingStartedAt {
            let wallStart = Date().addingTimeInterval(started - clock())
            if pillModel.recordingStartedAt.map({ abs($0.timeIntervalSince(wallStart)) > 0.5 }) ?? true {
                pillModel.recordingStartedAt = wallStart
            }
            let pausedAt = machine.pausedAt.map { Date().addingTimeInterval($0 - clock()) }
            if (pillModel.recordingPausedAt == nil) != (pausedAt == nil) { pillModel.recordingPausedAt = pausedAt }
        } else if pillModel.recordingStartedAt != nil {
            pillModel.recordingStartedAt = nil
        }

        // The tray beside the pill acts on the dictation it shows: the one recording, or the newest on its way.
        // An addition to an instruction that waits has none.
        let tray: PillTrayState? = if phase.isRecording, dictatesIntoField {
            nil
        } else if phase.isRecording {
            PillTrayState(dictation: .recording, polishes: polishes,
                          polishInstructed: polishes && isPolishInstructed,
                          writes: isWriting && effectiveChoice.isGemini, sends: sends, canSend: !isWriting,
                          keys: toggleKeyLabels)
        } else if phase == .processing, let job = pillJob {
            {
                var state = trayState(of: job)
                state.keys = toggleKeyLabels
                state.isAimed = talkKeyAim != nil && queue.last === job
                return state
            }()
        } else {
            nil
        }
        if pillModel.tray != tray { pillModel.tray = tray }
        // An aimed press records nothing: held a moment without a key, or let go without one, the pill says what
        // records, until a key of the press goes to the dictation or the second press's window has passed.
        let secondPressKey: String? = if let aim = talkKeyAim, aim.showsHint, phase == .processing,
                                         let job = pillJob, queue.last === job,
                                         let talkKey = settings.shortcuts[.pushToTalk] {
            ShortcutFormatter.compact(talkKey)
        } else {
            nil
        }
        if pillModel.secondPressKey != secondPressKey { pillModel.secondPressKey = secondPressKey }
        // Every other dictation on its way stands above it, on a pill of its own, the newest nearest.
        let bottom = phase.isRecording ? nil : pillJob
        let stacked = onTheirWay.filter { $0 !== bottom }.reversed()
        pillModel.setStack(stacked.map { job in
            PillStackItem(key: job.key, choice: ModelChoice(engine: job.engine), tray: trayState(of: job),
                          holdsPaste: job.isHeldByClick, isReady: showsReady(job),
                          waitingLength: lengthIfWaiting(job), count: job.count)
        })
        // Last: its window comes up over the pill as it is now.
        if pillModel.field != field { pillModel.field = field }
    }

    /// How long an instruction that waits for its field's check was recorded ("0:14"); nil for any other dictation.
    private func lengthIfWaiting(_ job: Job) -> String? {
        job.waitsForCheck ? Fmt.duration(job.seconds) : nil
    }

    /// The job the processing pill speaks for: the newest dictation on its way, being transcribed, waiting with its
    /// text, or being pasted (one pasted ahead of older ones with Paste now is still the newest).
    private var pillJob: Job? { onTheirWay.last }

    /// Every dictation on its way, the one being pasted too, in the order they were made: the pills stand in it.
    private var onTheirWay: [Job] {
        guard let deliveringJob else { return queue }
        return (queue + [deliveringJob]).sorted { $0.order < $1.order }
    }

    /// The tray of a dictation on its way: Polish and Instruct on Gemini only, Send on any (on a dashed pill it takes
    /// the click away back: `takeBackClickAway(of:by:byKey:)`) but not with Instruct on. Nothing changes one being pasted right now.
    private func trayState(of job: Job) -> PillTrayState {
        let queued = queue.contains { $0 === job }
        return PillTrayState(dictation: .processing(job.key), polishes: job.polishes,
                             polishInstructed: job.polishes && job.polishInstructed, writes: job.writes,
                             sends: job.sends, rewrites: queued && job.engine.isGemini,
                             canSend: queued && !job.writes, holdsSend: job.isHeldByClick && job.sendOffByClick,
                             canPasteNow: canPasteNow(job), canReopenField: canReopenField(of: job),
                             waitsForCheck: job.waitsForCheck, isHidden: job.target != nil)
    }

    private func stateDidChange() {
        // Nothing left on its way to take the aimed press's keys (it was pasted), or a recording started.
        if talkKeyAim != nil, machine.isRecording || queue.isEmpty { endAim() }
        // What held a text back is over: it's pasted, or goes to its card if its pill is dashed again.
        if textWaitedForSecondPress, talkKeyAim?.tookBack.isEmpty ?? true {
            textWaitedForSecondPress = false
            drain()
        }
        let isBusy = machine.isRecording || machine.activeJobs > 0
        if hotkeys.isBusy != isBusy { hotkeys.isBusy = isBusy }
        // An instruction can wait for long: a reading started meanwhile is stopped by Esc first.
        let onlyWaits = !machine.isRecording && waitingJob != nil && machine.activeJobs == 1 && !pillModel.isFieldFocused
        if hotkeys.onlyWaits != onlyWaits { hotkeys.onlyWaits = onlyWaits }
        if hotkeys.isRecording != machine.isRecording { hotkeys.isRecording = machine.isRecording }
        let onTheirWay = !machine.isRecording && queue.contains { !$0.isForField }
        if hotkeys.isProcessing != onTheirWay { hotkeys.isProcessing = onTheirWay }
        let watches = watchesClicks
        if let clickAway, clickAway.isWatching != watches { clickAway.isWatching = watches }
        // A card held by a click away waits for this one.
        if toasts.isDictating != machine.isRecording { toasts.isDictating = machine.isRecording }
        // The mic is closed: a reading that went quiet for it goes on.
        if machine.capture == .idle { readAloud?.dictationEnded() }
        if machine.isRecording, captureDevice.isCapturing {
            let label = (engine: effectiveEngine, mode: machine.mode ?? recordingMode)
            // Unchanged, the journal writes nothing.
            if journalLabel.map({ $0.engine != label.engine || $0.mode != label.mode }) ?? true {
                captureDevice.relabelJournal()
                journalLabel = label
            }
        } else {
            journalLabel = nil
        }
        syncEscKey()
        updateSwitchHint()
        let count = queue.count + (isDelivering ? 1 : 0)
        if pendingJobCount != count { pendingJobCount = count }
        var running = homeWork
        for job in (deliveringJob.map { [$0] } ?? []) + queue where job.recording != nil && !job.waitsForCheck {
            running[job.id] = job.rewrite ?? transcriptKind(job.engine)
        }
        if runningVersions != running { runningVersions = running }
        if recordingOnID != continuing?.id { recordingOnID = continuing?.id }
        refreshPill()
        replayDeferredErrorFlash()
        if !machine.isRecording {
            deviceNoticeDue = false
        } else if machine.capture.isListeningOrLocked, deviceNoticeDue {
            deviceNoticeDue = false
            if let notice = deviceNotice(for: recorder.lastChoice) { toasts.post(notice) }
        }
        let next: DictationActivity = machine.capture.isListeningOrLocked ? .recording
            // One that waits for the user isn't being worked on.
            : isDelivering || queue.contains { !$0.waitsForCheck } || selectionRewrite?.isRunning == true ? .processing
            : .idle
        if next != activity {
            activity = next
            sounds.setDictationActive(next != .idle)
            onActivityChanged?(next)
        }
    }
}

extension DictationMachine.Capture {
    var isArming: Bool {
        if case .arming = self { true } else { false }
    }

    /// Key down but not committed yet (arming). The pill shows it, but nothing counts it as a recording.
    var isUncommittedPress: Bool { isArming }

    /// Recording past the confirm delay. Arming already shows the pill and plays the start sound, but notices and
    /// the menu bar state wait, so fn combos and quick taps show nothing else.
    var isListeningOrLocked: Bool {
        switch self {
        case .listening, .locked, .lockedStopPending: true
        case .idle, .arming: false
        }
    }
}

/// "At most N times a day" for gentle notices.
struct DailyQuota: Equatable {
    let limit: Int
    private var day: Date?
    private var used = 0

    init(limit: Int) {
        self.limit = limit
    }

    mutating func take(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let today = calendar.startOfDay(for: now)
        if today != day {
            day = today
            used = 0
        }
        guard used < limit else { return false }
        used += 1
        return true
    }
}

extension DictationMachine.Effect {
    /// The recording goes to be transcribed.
    var transcribes: Bool {
        if case .stopCaptureAndTranscribe = self { true } else { false }
    }
}

/// An aimed press of the talk key (`DictationController.talkKeyAim`).
private struct TalkKeyAim {
    /// The dashed dictations whose click away the press took back: held again if it wasn't a tap after all.
    var tookBack: [DictationController.Job] = []
    /// A key of the press went to the dictation on its way.
    var usedKey = false
    /// When the press was let go without one: a second press records until `secondPressWindow` after it.
    var releasedAt: TimeInterval?
    /// The press has been held `secondPressHintDelay` without a key.
    var hintDue = false

    /// The pill says "fn again to dictate": no key of the press went to the dictation, and it was held a moment or let
    /// go.
    var showsHint: Bool { !usedKey && (hintDue || releasedAt != nil) }

    /// The hint's sound: a light start, or three ticks up when the press took a click away back.
    var hintCue: SoundEffect { tookBack.isEmpty ? .startLight : .pasteTakenBack }
}
