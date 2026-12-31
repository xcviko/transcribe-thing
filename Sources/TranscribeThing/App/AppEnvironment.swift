import AppKit
import Observation

/// Composition root, built once by the AppDelegate (or per snapshot via `preview()`).
@MainActor
final class AppEnvironment {
    let paths: AppPaths
    let settings: AppSettings
    let keyStore: KeyFileStore
    let levelMeter: LevelMeter
    let devices: AudioDeviceCatalog
    let recorder: AudioRecorder
    let openRouterClient: OpenRouterClient
    let account: OpenRouterAccount
    /// The user's OpenAI-compatible endpoint, which takes Gemini's requests instead of OpenRouter while it's set up
    /// and on.
    let proxy: VertexProxyAccount
    /// The Fish Audio key (API Keys), and fn S's reading aloud with its voices.
    let fishAudio: FishAudioAccount
    let readAloud: ReadAloud
    /// Words a model suggests for the dictionary from the Gemini dictations, now and then.
    let suggestions: DictionarySuggestions
    let models: ModelStore
    let transcription: TranscriptionService
    let history: HistoryStore
    /// Recorded calls, apart from History (`CallStore`), how they're noticed and recorded (`CallMonitor`), and
    /// transcribed (`CallTranscriber`).
    let calls: CallStore
    let callTranscriber: CallTranscriber
    let callMonitor: CallMonitor
    /// The browser extension: the socket its hosts reach (`BrowserBridge`), which tells `callMonitor` about calls in
    /// web pages, and its setup in each browser (`BrowserExtension`).
    let browserBridge: BrowserBridge
    let browserExtension: BrowserExtension
    let permissions: PermissionsCenter
    let hotkeys: HotkeyMonitor
    let inserter: TextInserter
    private let russianKeyboard = RussianKeyboard()
    let secureInput: SecureInputMonitor
    let launchAtLogin: LaunchAtLogin
    let sounds: SoundPlayer
    let pillModel: PillModel
    let toasts: ToastCenter
    let pill: PillController
    /// Clicks away from the app while a dictation is processed (General → Pasting's "Hold the paste after a click").
    let clickAway: ClickAwayMonitor
    let dictation: DictationController
    let updates: UpdateCenter
    let windows: WindowCoordinator
    let menuBar: MenuBarController
    /// The diagnostic log's launch, settings, permissions and microphone lines, and Export Logs….
    let diagnostics: DiagnosticsCenter
    /// Files dropped on Home: as long as the app, so one still being read when the Hub closes is asked about when it
    /// opens again.
    let imports = FileImport()
    /// Preview environments never start services.
    let isPreview: Bool
    /// What the launch's import from calls-thing did (`CallsThingImport`): logged once the log has started.
    var callsImport: CallsThingImport.Outcome = .notRun

    private var isStarted = false
    private var maintenanceTask: Task<Void, Never>?
    private var compressionTask: Task<Void, Never>?
    private var activationObserver: MainNotificationObserver?
    /// While the screen is locked the hotkeys do nothing.
    private let screenLock = ScreenLockMonitor()

    init(paths: AppPaths, settings: AppSettings, keyStore: KeyFileStore, levelMeter: LevelMeter,
         devices: AudioDeviceCatalog, recorder: AudioRecorder, openRouterClient: OpenRouterClient,
         account: OpenRouterAccount, proxy: VertexProxyAccount, models: ModelStore,
         transcription: TranscriptionService,
         history: HistoryStore, calls: CallStore, permissions: PermissionsCenter, hotkeys: HotkeyMonitor,
         inserter: TextInserter, secureInput: SecureInputMonitor, launchAtLogin: LaunchAtLogin,
         sounds: SoundPlayer, pillModel: PillModel, toasts: ToastCenter, pill: PillController,
         dictation: DictationController, updates: UpdateCenter, windows: WindowCoordinator,
         menuBar: MenuBarController, isPreview: Bool) {
        self.paths = paths
        self.settings = settings
        self.keyStore = keyStore
        self.levelMeter = levelMeter
        self.devices = devices
        self.recorder = recorder
        self.openRouterClient = openRouterClient
        self.account = account
        self.proxy = proxy
        fishAudio = isPreview ? .preview(status: .works(FishKeyInfo(scopes: ["tts:write"])))
            : FishAudioAccount(keyStore: KeyFileStore(url: paths.fishAudioKeyFile))
        readAloud = ReadAloud(settings: settings, account: fishAudio)
        suggestions = DictionarySuggestions(settings: settings, history: history,
                                            fileURL: isPreview ? nil : paths.dictionarySuggestionsFile)
        self.models = models
        self.transcription = transcription
        self.history = history
        self.calls = calls
        let callModel: @MainActor () -> CallModel = { [settings] in settings.callModel }
        callTranscriber = CallTranscriber(store: calls,
                                          send: CallTranscriber.openRouter(client: openRouterClient, account: account,
                                                                           proxy: proxy, model: callModel),
                                          sendText: CallTranscriber.openRouterText(client: openRouterClient,
                                                                                   account: account, proxy: proxy,
                                                                                   model: callModel),
                                          videoNames: CallTranscriber.endpointVideoNames(proxy: proxy,
                                                                                         model: callModel))
        // A preview never listens, and its extension's files go to a temporary folder.
        browserBridge = BrowserBridge(socketPath: isPreview ? nil : BrowserBridge.socketPath(for: paths),
                                      safariSocketPath: isPreview ? nil : SafariExtension.socketPath)
        browserExtension = isPreview
            ? .preview(browsers: [])
            : BrowserExtension(places: .live(paths: paths), bridge: browserBridge)
        callMonitor = CallMonitor(settings: settings, store: calls, transcriber: callTranscriber,
                                  dependencies: .live(settings: settings, bridge: browserBridge))
        self.permissions = permissions
        self.hotkeys = hotkeys
        self.inserter = inserter
        self.secureInput = secureInput
        self.launchAtLogin = launchAtLogin
        self.sounds = sounds
        self.pillModel = pillModel
        self.toasts = toasts
        self.pill = pill
        // A preview never listens to the mouse.
        clickAway = ClickAwayMonitor(listens: !isPreview)
        self.dictation = dictation
        self.updates = updates
        self.windows = windows
        self.menuBar = menuBar
        self.isPreview = isPreview
        diagnostics = DiagnosticsCenter(log: .shared, settings: settings, keyStore: keyStore, account: account,
                                        proxy: proxy, permissions: permissions, devices: devices)
        windows.environment = self
        menuBar.environment = self
        wire()
    }

    static func live() -> AppEnvironment {
        let paths = AppPaths.live()
        // Before AppSettings: its load() writes values back, and the import copies only the call settings this app
        // doesn't have. While calls-thing runs, it's asked to quit; Not Now goes on without the import this time.
        let callsImport = CallsThingImport.atLaunch(destination: paths,
                                                    whileCallsThingRuns: CallsThingImport.askToQuitCallsThing)
        let settings = AppSettings()
        let environment = assemble(
            paths: paths,
            settings: settings,
            keyStore: KeyFileStore(url: paths.keyFile),
            levelMeter: LevelMeter(),
            devices: AudioDeviceCatalog(),
            makeAccount: { keyStore, client in OpenRouterAccount(keyStore: keyStore, client: client) },
            proxy: VertexProxyAccount(keyStore: KeyFileStore(url: paths.vertexProxyKeyFile), settings: settings),
            models: ModelStore(paths: paths, settings: settings),
            history: HistoryStore(paths: paths, settings: settings),
            calls: CallStore(paths: paths, settings: settings),
            permissions: PermissionsCenter(),
            hotkeys: HotkeyMonitor(settings: settings),
            secureInput: SecureInputMonitor(),
            launchAtLogin: LaunchAtLogin(),
            makeUpdates: { settings, toasts in UpdateCenter.live(settings: settings, toasts: toasts, paths: paths) },
            isPreview: false
        )
        environment.callsImport = callsImport
        if let notice = CallsThingImport.notice(for: callsImport) { environment.toasts.post(notice) }
        return environment
    }

    /// In-memory everything with fixture data; nothing is started. `releases`: what the update feed lists (by
    /// default nothing newer than the preview's version).
    static func preview(releases: [Release] = PreviewFixtures.releases(upTo: PreviewFixtures.installedVersion)) -> AppEnvironment {
        let settings = AppSettings.inMemory()
        settings.onboardingCompleted = true
        return assemble(
            paths: .temporary(),
            settings: settings,
            keyStore: .inMemory(),
            levelMeter: .preview(level: 0.55),
            devices: .preview(),
            makeAccount: { _, _ in .preview(status: .valid(PreviewFixtures.keyInfo)) },
            proxy: .preview(status: .notSet, settings: settings),
            models: .preview(states: [.gigaam: .ready], settings: settings),
            history: .preview(entries: PreviewFixtures.history()),
            calls: .preview(calls: []),
            permissions: .preview(mic: .granted, ax: .granted),
            hotkeys: .preview(),
            secureInput: .preview(),
            launchAtLogin: .preview(),
            makeUpdates: { settings, toasts in UpdateCenter.preview(settings: settings, toasts: toasts, releases: releases) },
            isPreview: true
        )
    }

    private static func assemble(
        paths: AppPaths, settings: AppSettings, keyStore: KeyFileStore, levelMeter: LevelMeter,
        devices: AudioDeviceCatalog,
        makeAccount: (KeyFileStore, OpenRouterClient) -> OpenRouterAccount,
        proxy: VertexProxyAccount,
        models: ModelStore, history: HistoryStore, calls: CallStore, permissions: PermissionsCenter,
        hotkeys: HotkeyMonitor,
        secureInput: SecureInputMonitor, launchAtLogin: LaunchAtLogin,
        makeUpdates: (AppSettings, ToastCenter) -> UpdateCenter, isPreview: Bool
    ) -> AppEnvironment {
        let recorder = AudioRecorder(levelMeter: levelMeter, devices: devices, settings: settings)
        // Music on the speakers is taken out of the mic while dictating.
        let client = OpenRouterClient()
        let account = makeAccount(keyStore, client)
        let transcription = TranscriptionService(models: models, account: account, client: client, proxy: proxy)
        transcription.vocabulary = { [settings] in settings.dictionary.words }
        transcription.reasoningEffort = { [settings] in settings.reasoningEffort(for: $0) }
        let inserter = TextInserter()
        let sounds = SoundPlayer(settings: settings)
        let pillModel = PillModel(settings: settings, levelMeter: levelMeter)
        let toasts = ToastCenter()
        let pill = PillController(model: pillModel, toasts: toasts, settings: settings)
        let dictation = DictationController(
            settings: settings, recorder: recorder, transcription: transcription, models: models,
            account: account, history: history, inserter: inserter, hotkeys: hotkeys,
            permissions: permissions, sounds: sounds, pillModel: pillModel, toasts: toasts)
        return AppEnvironment(
            paths: paths, settings: settings, keyStore: keyStore, levelMeter: levelMeter, devices: devices,
            recorder: recorder, openRouterClient: client, account: account, proxy: proxy, models: models,
            transcription: transcription, history: history, calls: calls, permissions: permissions, hotkeys: hotkeys,
            inserter: inserter, secureInput: secureInput, launchAtLogin: launchAtLogin, sounds: sounds,
            pillModel: pillModel, toasts: toasts, pill: pill, dictation: dictation,
            updates: makeUpdates(settings, toasts),
            windows: WindowCoordinator(settings: settings), menuBar: MenuBarController(),
            isPreview: isPreview)
    }

    /// Cross-object references that are safe in previews too (no side effects).
    private func wire() {
        dictation.devices = devices
        dictation.clickAway = clickAway
        // A click on the pill or a card that went through to the app below is still the app's own.
        clickAway.isOwnContent = { [weak pill] point in pill?.takesClick(at: point) ?? false }
        dictation.openHub = { [weak self] section in self?.windows.showHub(section) }
        dictation.onActivityChanged = { [weak self] activity in
            self?.menuBar.show(activity)
            self?.updates.noteUse()
        }
        dictation.onDictationDelivered = { [weak self] in self?.updates.dictationDelivered() }
        russianKeyboard.returnSeconds = { [weak settings] in settings?.keyboardReturnSeconds ?? 0 }
        russianKeyboard.isBusy = { [weak dictation] in (dictation?.activity ?? .idle) != .idle }
        dictation.onRussianDictationTaken = { [weak russianKeyboard] in russianKeyboard?.dictationTaken() }
        dictation.onDictationFailed = { [weak self] in self?.updates.dictationFailed() }
        dictation.installUpdate = { [weak self] in self?.installUpdate() }
        updates.isDictationActive = { [weak dictation] in (dictation?.activity ?? .idle) != .idle }
        updates.blocksRestart = { [weak self] in
            guard let self else { return false }
            return dictation.pendingJobCount > 0 || !dictation.homeWork.isEmpty || callMonitor.isBusy
                || callTranscriber.isWorking || calls.isWorking || (NSApp.isActive && windows.hasVisibleWindow)
        }
        history.isInUse = { [weak dictation] id in dictation?.isInFlight(id) ?? false }
        // Each dictation is on disk while it's recorded and transcribed, until History has it (none in a preview).
        recorder.journal = history.journal
        let builder = menuBar.builder
        pillModel.contextMenuProvider = { builder.makeMenu(includeQuit: false) }
        inserter.eventTapActive = { [weak hotkeys] in hotkeys?.isTapActive ?? false }
        devices.onDevicesChanged = { [weak self] in self?.devicesChanged() }
        // A key the user saved or removed replaces the one older builds kept in the Keychain: never asked for again.
        account.onKeyChanged = { [weak settings] in settings?.keychainKeyMigrated = true }
        // Key-down doesn't wait ~25 ms for TCC: the permissions center probes it off the main thread (again at
        // every capture start); only a state that isn't granted asks TCC here.
        recorder.isMicrophoneAllowed = { [weak permissions] in
            permissions?.microphone == .granted || AudioRecorder.isMicrophoneAuthorized
        }
        wireCalls()
        wireReadAloud()
        wireSuggestions()
    }

    /// Dictionary suggestions ask the Gemini model picked for them, through the user's provider, and GigaAM hears the
    /// dictations again behind every dictation.
    private func wireSuggestions() {
        let transcription = transcription, models = models, history = history
        suggestions.ask = { text, prompt, engine, effort in
            guard let route = PolishSelectionModel(engine: engine)?.route(effort: effort) else {
                throw AppError.engineFailed(engine, "\(engine.modelName) can’t be asked.")
            }
            let result = try await transcription.polishText(text, route: route, prompt: prompt,
                                                           timeout: TextRoute.timeout(forCharacterCount: text.count) * 4)
            return (result.text, result.costUSD)
        }
        suggestions.hearAgain = { entry in
            // On disk (loaded or not): a check never starts a download.
            switch models.state(of: .gigaam) {
            case .installed, .preparing, .ready: break
            case .notInstalled, .downloading, .failed: return nil
            }
            guard
                  let recording = await history.loadRecordingInBackground(for: entry) else { return nil }
            let text = try? await models.transcribeLocal(.gigaam, samples: recording.samples, background: true)
            return text?.isEmpty == false ? text : nil
        }
        suggestions.canAsk = { [weak self] in
            guard let self else { return false }
            let engine = settings.dictionarySuggestionEngine
            switch CloudRoute.keyStatus(for: engine, account: account, proxy: proxy) {
            case .valid, .checking, .failed: return true
            case .missing, .invalid, .noCredit, .offline: return false
            }
        }
    }

    /// fn S: the controller hears the key, Read Aloud reads; its summary is Gemini's, its player is the pill, and Esc
    /// stops it while it reads.
    private func wireReadAloud() {
        dictation.readAloud = readAloud
        let transcription = transcription
        readAloud.summarize = { text, engine, effort, progress in
            guard let route = PolishSelectionModel(engine: engine)?.route(effort: effort) else {
                throw AppError.engineFailed(engine, "\(engine.modelName) can’t be asked.")
            }
            let result = try await transcription.polishText(text, route: route, prompt: ReadAloudSummary.prompt,
                                                            progress: progress)
            return Polish.message(from: result.text)
        }
        readAloud.estimate = { [weak self] engine in
            TokenEstimate.learned(from: self?.history.entries ?? [], modelID: engine.openRouterModelID)
        }
        readAloud.onChange = { [weak self] in self?.readAloudChanged() }
        readAloud.onProblem = { [weak self] problem in self?.toasts.post(ReadAloudNotice.notice(for: problem)) }
        pillModel.onReaderCommand = { [weak readAloud] command in readAloud?.perform(command) }
        pillModel.onReaderScrub = { [weak readAloud] event in readAloud?.scrub(event) }
        pillModel.onReaderPointer = { [weak readAloud] over in readAloud?.setPointerOver(over) }
        readAloud.onSound = { [weak sounds] sound in sounds?.play(sound) }
    }

    private func readAloudChanged() {
        pillModel.reader = readAloud.pill
        hotkeys.readerStops = readAloud.isUp
        // While the player waits (held, summarized, the voice on its way) the dictation pill speaks for it.
        dictation.readAloudChanged()
    }

    /// A call's question is a toast (sticky: unanswered, the call waits in the Calls tab); deleting a call stops its
    /// transcription, or its recording.
    private func wireCalls() {
        callTranscriber.userName = { [settings] in settings.displayName }
        callTranscriber.vocabulary = { [settings] in settings.dictionary.words }
        callTranscriber.model = { [settings] in settings.callModel }
        callTranscriber.dictationEstimate = { [weak self] engine in
            TokenEstimate.learned(from: self?.history.entries ?? [], modelID: engine.openRouterModelID)
        }
        // The local model tells Gemini when the person spoke, from their own mic.
        calls.onRemove = { [weak self] ids in
            for id in ids { self?.callTranscriber.cancel(id) }
            self?.callMonitor.removed(ids)
        }
        callMonitor.onAsk = { [weak toasts, settings] info in
            toasts?.post(.transcribeCall(info.id, service: info.title, keeps: settings.callTranscription == .onClick))
        }
        callMonitor.onAnswered = { [weak toasts] id in toasts?.dismiss(dedupeKey: Notice.callQuestionKey(id)) }
        // The extension's button adds the site it's on, or takes it off.
        browserBridge.onSite = { [settings] host, records in
            if records { settings.recordCalls(onSite: host) } else { settings.stopRecordingCalls(onSite: host) }
            return settings.callSources.sites
        }
        dictation.answerCall = { [weak callMonitor] id, answer in callMonitor?.answer(answer, callID: id) }
        // What the call engine notices, as brief notices above the pill; never over a dictation's pill.
        callMonitor.notices = CallNotices(toasts: toasts, settings: settings) { [weak dictation] in
            (dictation?.activity ?? .idle) != .idle
        }
    }

    /// Starts services in the SPEC §4.14 order.
    func start() {
        guard !isPreview, !isStarted else { return }
        isStarted = true
        do {
            try paths.ensureDirectories()
        } catch {
            Log.app.error("Couldn't create app folders: \(error.localizedDescription, privacy: .public)")
        }
        diagnostics.log.start(directory: paths.logs)
        CallsThingImport.logEvent(callsImport, to: diagnostics.log)
        // Before anything reads the key. Older builds kept it in the login keychain; reading it there may ask for the
        // keychain password, a last time.
        KeychainMigration.run(into: keyStore, from: .live, settings: settings)
        // After the migration, so the settings line knows whether a key is saved.
        diagnostics.start()
        history.load()
        // Browsers that have the extension reach this copy of the app, and load this version of it.
        browserExtension.reprepare()
        browserBridge.start()
        devices.start()
        permissions.refresh()
        models.start()
        let account = account
        Task { await account.validate() }
        let proxy = proxy
        if proxy.isConfigured { Task { await proxy.validate() } }
        sounds.preload()
        pill.start()
        dictation.start()
        permissions.onAccessibilityGranted = { [weak self] in self?.startHotkeys() }
        hotkeys.onTapAvailabilityChanged = { [weak self] available in
            DiagnosticLog.shared.event(.hotkeys, "tap.changed", ["available": available])
            if !available { self?.permissions.pollInBackground() }
            self?.dictation.shortcutAvailabilityChanged(available)
        }
        startHotkeys()
        // Once the hotkeys work: reading the calls takes longer the more there are, and nothing before this needs them.
        calls.load()
        // A call that waited to go on when the app quit is transcribed now, if its wait is over.
        callMonitor.transcribeDue()
        // Secure input hides keys from the tap: the hotkeys register them with macOS while it's on.
        secureInput.onChange = { [weak self] in self?.hotkeys.refreshSecureInputKeys() }
        secureInput.start()
        screenLock.onChange = { [weak self] locked in self?.hotkeys.isScreenLocked = locked }
        screenLock.start()
        menuBar.start()
        observeDockIconSetting()
        windows.updateActivationPolicy()
        if !settings.onboardingCompleted {
            windows.showOnboarding()
        }
        observeAutoDelete()
        observeCallRecording()
        observeCallSites()
        observeCallState()
        scheduleMaintenance()
        scheduleCompression()
        warmUpHub()
        updates.start()
        activationObserver = MainNotificationObserver(center: .default, name: NSApplication.didBecomeActiveNotification) {
            [weak self] in self?.didBecomeActive()
        }
    }

    /// Coming back to transcribe-thing, often from System Settings or a browser: statuses that only change out there.
    private func didBecomeActive() {
        // Approved or removed in Login Items.
        launchAtLogin.refresh()
        // A key a request rejected or found out of credit may have been fixed on openrouter.ai.
        switch account.status {
        case .invalid, .noCredit: account.refreshIfStale(maxAge: 30)
        default: break
        }
        // A proxy key the proxy rejected may have been fixed on the proxy since.
        if case .keyRejected = proxy.status { proxy.refreshIfStale(maxAge: 30) }
    }

    /// Called at quit: persist what's pending and release the event tap.
    func stop() {
        browserBridge.stop()
        diagnostics.stop()
        history.flush()
        calls.flushNow()
        inserter.flushPendingRestore()
        hotkeys.stop()
        maintenanceTask?.cancel()
        compressionTask?.cancel()
        updates.stop()
    }

    /// The pill's "Update": Software Update shows the download and the restart.
    func installUpdate() {
        windows.showHub(.softwareUpdate)
        updates.installUpdate()
    }

    /// The event tap needs Accessibility; until it's granted, PermissionsCenter polls and calls back here.
    /// A running monitor without a live tap retries right away (its own probe would take up to 3 s).
    private func startHotkeys() {
        guard !hotkeys.isTapActive else { return }
        // At launch no availability callback fires, so the result is passed on here.
        if hotkeys.start() {
            Log.app.info("Hotkeys active")
            DiagnosticLog.shared.event(.hotkeys, "tap.started", ["available": true])
            dictation.shortcutAvailabilityChanged(true)
        } else {
            DiagnosticLog.shared.event(.hotkeys, "tap.started", ["available": false])
            permissions.pollInBackground()
            dictation.shortcutAvailabilityChanged(false)
        }
    }

    private func observeDockIconSetting() {
        withObservationTracking {
            _ = settings.showDockIcon
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.windows.updateActivationPolicy()
                self?.observeDockIconSetting()
            }
        }
    }

    /// A shorter "Auto-delete history" (or calls) deletes what it no longer keeps right away, not at the next
    /// maintenance pass.
    private func observeAutoDelete() {
        withObservationTracking {
            _ = settings.autoDeleteHistoryDays
            _ = settings.autoDeleteCallsDays
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.history.deleteExpired()
                self?.calls.deleteExpired()
                self?.observeAutoDelete()
            }
        }
    }

    /// Calls are noticed while the setting isn't Off, from launch and from the moment it changes.
    private func observeCallRecording() {
        let mode = withObservationTracking {
            settings.callRecording
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeCallRecording() }
        }
        if mode == .off { callMonitor.stop() } else { callMonitor.start() }
    }

    /// The extension's button in every browser profile shows the sites calls are noticed on, as General → Calls
    /// changes them.
    private func observeCallSites() {
        let sites = withObservationTracking {
            settings.callSources.sites
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeCallSites() }
        }
        browserBridge.tell(sites: sites)
    }

    /// The menu bar's red dot while a call is recorded, asked about or kept.
    private func observeCallState() {
        let state = withObservationTracking {
            callMonitor.state
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeCallState() }
        }
        menuBar.showCall(recording: CallsList.liveInfo(state) != nil)
    }

    /// transcribe-thing runs for weeks at a time: Auto-delete runs every hour, not only at launch (loading the
    /// history runs it too).
    private func scheduleMaintenance() {
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                guard !Task.isCancelled else { return }
                self?.history.deleteExpired()
                self?.calls.deleteExpired()
                self?.suggestions.checkIfDue()
            }
        }
        // And once the launch has settled.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            self?.suggestions.checkIfDue()
        }
    }

    /// The main window, made ahead of the first click on it once the launch has settled: while nobody has touched the
    /// Mac for a moment, and nothing is dictated, read or recorded.
    private func warmUpHub() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.windows.warmUpHub { [weak self] in
                guard let self else { return false }
                let anyInput = CGEventType(rawValue: ~0)!
                return dictation.activity == .idle && dictation.pendingJobCount == 0 && !readAloud.isUp
                    && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > 1.5
            }
        }
    }

    /// Once the launch has settled, the recordings older builds kept as WAV are compressed in the background.
    private func scheduleCompression() {
        compressionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let history = self?.history else { return }
            await history.compressLegacyRecordings()
        }
    }

    /// The device list changed (the catalog calls only after a scan that changed something, the launch scan
    /// included). A picked mic that is gone (AirPods put away, a USB mic unplugged) falls back to Automatic, so a
    /// choice always stays selected and the next dictation just works: Automatic follows macOS, which makes the
    /// AirPods the input again when they reconnect. When the gone mic is back, it's the pick again (unless the user
    /// picked another since), so a device that only dropped out for a moment doesn't lose its place. A capture
    /// already running is left alone (`deviceLost` handles it).
    private func devicesChanged() {
        if let lost = settings.microphoneUIDBeforeFallback, settings.microphoneUID == nil,
           InputDevicePolicy.isBack(lost, devices: devices.devices) {
            settings.microphoneUID = lost
            return
        }
        guard let pick = settings.microphoneUID,
              !InputDevicePolicy.keepsPick(pick, devices: devices.devices) else { return }
        settings.microphoneUID = nil
        settings.microphoneUIDBeforeFallback = pick
    }
}
