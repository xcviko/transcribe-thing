import Foundation
import Observation

enum PillMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case always, whileDictating, never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: "Always"
        case .whileDictating: "While dictating"
        case .never: "Never"
        }
    }

    var subtitle: String {
        switch self {
        case .always: "A slim bar waits at the bottom of the screen."
        case .whileDictating: "Appears when you start talking."
        case .never: "Only notices appear."
        }
    }
}

/// User preferences. Every property writes through to its store the moment it is set.
@MainActor @Observable
final class AppSettings {
    static let switchHintLimit = 3

    var onboardingCompleted: Bool = false { didSet { store.set(onboardingCompleted, .onboardingCompleted) } }
    /// Resume point for onboarding: an `OnboardingStep` raw value (five steps).
    var onboardingStep: Int = 0 { didSet { store.set(onboardingStep, .onboardingResumeStep) } }
    /// The models as Models lists them: their order, the main model every dictation starts on, and which
    /// others the Switch model shortcut steps to.
    var lineup: ModelLineup = .default {
        didSet {
            store.setJSON(lineup, .lineup)
            // A hands-free model that is now the main one, or that Switch model no longer reaches, is gone: turned
            // back on later, it stays off for hands-free until picked again.
            if let choice = handsFreeModel, !lineup.steps.contains(choice) { handsFreeModel = nil }
        }
    }
    /// Each model's color (Models): the pill wears the dictation's model's, and its tile, the sidebar chip and
    /// History's marks show it.
    var modelColors: ModelColors = .default { didSet { store.setJSON(modelColors, .modelColors) } }
    /// The level each Gemini model thinks at (the Reasoning menu on its row in Models), its own default until picked
    /// (`EngineID.defaultReasoningEffort`). Every request to the model goes at it (`reasoningEffort(for:)`), calls' too.
    var reasoningEfforts: ReasoningEfforts = .default {
        didSet { store.setJSON(reasoningEfforts, .geminiReasoningEfforts) }
    }
    /// The Gemini model calls go to (General → Calls → Model): Gemini 4 Neon until another is picked
    /// (`CallModel.default`). Only one this build offers; a stored value it doesn't (a retired model, a newer build's)
    /// reads as Gemini 4 Neon.
    var callEngine: EngineID = CallModel.default.engine {
        didSet {
            if !EngineID.callModels.contains(callEngine) { callEngine = CallModel.default.engine }
            store.set(callEngine.rawValue, .callModel)
        }
    }
    /// The level each Gemini model thinks at for calls (General → Calls → Reasoning, the call model's): each model
    /// keeps its own, apart from dictation's, Medium until picked. A call's requests go at the call model's
    /// (`callModel`).
    var callReasoningEfforts: ReasoningEfforts = .calls {
        didSet {
            if !callReasoningEfforts.forCalls { callReasoningEfforts.forCalls = true }
            store.setJSON(callReasoningEfforts, .callReasoningEfforts)
        }
    }
    /// How many times the pill has shown the Switch model hint (it shows at most `switchHintLimit` times).
    var switchHintShownCount: Int = 0 { didSet { store.set(switchHintShownCount, .switchHintShownCount) } }
    var pillMode: PillMode = .whileDictating { didSet { store.set(pillMode.rawValue, .pillMode) } }
    var soundsEnabled: Bool = true { didSet { store.set(soundsEnabled, .soundsEnabled) } }
    /// What floats above the pill to say what's going on: the model's name after a switch, the Switch model hint, a
    /// word about a key that did nothing. Off, the pill's color tells the model, and the keys work all the same.
    var showsPillHints: Bool = true { didSet { store.set(showsPillHints, .showsPillHints) } }
    /// General → Experimental → Race requests: how many times each Gemini dictation's request goes at once, the first
    /// answer pasted and the rest stopped (`CloudHedge.race`). Off by default: once.
    var raceRequests: RaceRequests = .off { didSet { store.set(raceRequests.rawValue, .raceRequests) } }
    /// General → Experimental → "Russian keyboard after pasting Russian": the models whose pasted Russian text turns the keyboard
    /// to the user's Russian layout (`RussianKeyboard`). None by default.
    var modelsTurningKeyboardRussian: Set<ModelChoice> = [] {
        didSet { store.setJSON(ModelChoice.stored(modelsTurningKeyboardRussian), .modelsTurningKeyboardRussian) }
    }
    /// How many seconds without typing until the layout it replaced comes back; 0: never.
    var keyboardReturnSeconds: Int = 15 { didSet { store.set(keyboardReturnSeconds, .keyboardReturnSeconds) } }
    static let keyboardReturnPresets = [10, 15, 30]
    static let keyboardReturnRange = 1...3600
    /// The only mic dictation opens while it is connected. nil = Automatic: the system default input (Bluetooth
    /// included) at the moment a dictation starts. A picked mic that goes away falls back to Automatic
    /// (`InputDevicePolicy.keepsPick`), and is picked again when it's back (`microphoneUIDBeforeFallback`).
    var microphoneUID: String? = nil {
        didSet {
            store.set(microphoneUID, .microphoneUID)
            microphoneUIDBeforeFallback = nil
        }
    }
    /// The mic that was picked when it went away and Automatic took over (`AppEnvironment`): picked again once it can
    /// record, unless the user has picked a mic (Automatic included) since, which forgets it. Not stored: a relaunch
    /// keeps Automatic.
    @ObservationIgnored var microphoneUIDBeforeFallback: String?
    /// The mic a call's own side is recorded on, apart from dictation's: someone who dictates into the Mac's mic still
    /// talks into their AirPods in a call, often from across the room. nil = Automatic: macOS's default input, which
    /// call apps take too, followed as it changes during the call (`MicTrackSource`). A picked one stays picked while
    /// it's away; the call takes the default meanwhile (`InputDevicePolicy.choose`).
    var callMicrophoneUID: String? = nil { didSet { store.set(callMicrophoneUID, .callMicrophoneUID) } }
    var showDockIcon: Bool = false { didSet { store.set(showDockIcon, .showDockIcon) } }
    /// The model a hands-free dictation switches to as it starts (Models), as if Switch model had stepped to it: a long
    /// dictation is usually one for Gemini. nil: the main model, as when holding the key.
    var handsFreeModel: ModelChoice? = nil { didSet { store.set(handsFreeModel?.rawValue, .handsFreeModel) } }
    /// `handsFreeModel` while Switch model reaches it and it isn't the main model; nil otherwise. A hands-free
    /// dictation is on a model of the cycle, like any other: fn ⇥ steps on from it, the pill's menu checks it, and a
    /// model on this Mac in the cycle is loaded at launch.
    var handsFreeChoice: ModelChoice? {
        handsFreeModel.flatMap { lineup.steps.contains($0) ? $0 : nil }
    }
    /// The models whose text the app pastes with one space after it, so the next dictation doesn't run into it
    /// (General → Pasting). History and Copy keep the text as it was.
    var modelsAddingSpace: Set<ModelChoice> = [] {
        didSet { store.setJSON(ModelChoice.stored(modelsAddingSpace), .modelsAddingSpace) }
    }
    /// The models whose text the app pastes without a single final period (`PastedText`). History and Copy keep the
    /// text as it was.
    var modelsRemovingFinalPeriod: Set<ModelChoice> = [] {
        didSet { store.setJSON(ModelChoice.stored(modelsRemovingFinalPeriod), .modelsRemovingFinalPeriod) }
    }
    /// General → Pasting → "Hold the paste after a click": a click outside the app's own windows while a dictation is
    /// processed keeps its text from being pasted; it comes up on a card instead (`DictationController.clickedAway`).
    /// On by default.
    var holdsPasteAfterClick: Bool = true { didSet { store.set(holdsPasteAfterClick, .holdsPasteAfterClick) } }
    /// General → Pasting → "Paste Instruct's text right away": off, a written dictation's text comes up on a card with
    /// what Gemini changed, to read before it goes in (`DictationController.writtenCard`). Off by default: Write adds
    /// and fixes facts, which are worth a look first.
    var pastesWrittenText: Bool = false { didSet { store.set(pastesWrittenText, .pastesWrittenText) } }

    /// General → Pasting's space, for text `model` wrote, held or hands-free alike.
    func addsSpace(by model: ModelChoice) -> Bool {
        modelsAddingSpace.contains(model)
    }

    /// General → Pasting's final period, for text `model` wrote, held or hands-free alike.
    func removesFinalPeriod(by model: ModelChoice) -> Bool {
        modelsRemovingFinalPeriod.contains(model)
    }
    /// The two languages Translate (fn T) goes between (General → Translate). Two different languages: picking one the
    /// other already has swaps them.
    /// What the app calls the person (General → Your name): Home's greeting and their name in call transcripts.
    /// Empty: the first name of this Mac's account (`macFirstName`).
    var userName: String = "" { didSet { store.set(userName, .userName) } }

    /// The name the app uses for the person: theirs from General, else the Mac account's first name.
    var displayName: String? {
        let own = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        return own.isEmpty ? Self.macFirstName : own
    }

    /// The first name of this Mac's account ("Sam Smith" → "Sam").
    static var macFirstName: String? { HubGreeting.firstName(fullName: NSFullUserName(), accountName: NSUserName()) }

    var translationPair: TranslationPair = .default {
        didSet { store.setJSON(translationPair, .translationPair) }
    }
    /// Words, names and terms Gemini 3.8 Flash gets as a hint, with their spelling (Hub → Dictionary, fn D).
    var dictionary = UserDictionary() {
        didSet {
            store.setJSON(dictionary, .dictionary)
            if dictionary.grouping != oldValue.grouping { store.setJSON(dictionary.grouping, .dictionaryGroups) }
        }
    }
    /// Whether calls (in the apps and sites of `callSources`) are noticed and recorded, asking first (the default) or
    /// not (`CallMonitor`). The menu bar's Start Call Recording works whatever this says.
    var callRecording: CallRecordingMode = .ask { didSet { store.set(callRecording.rawValue, .callRecording) } }
    /// When a kept call is transcribed: by itself once it ends (the default), or only when the person clicks
    /// Transcribe in the Calls tab, so nothing is spent without asking.
    var callTranscription: CallTranscriptionMode = .afterCall {
        didSet { store.set(callTranscription.rawValue, .callTranscription) }
    }
    /// The apps and sites whose calls are noticed (General → Calls; sites also from the extension's button): Discord
    /// and Telegram until changed.
    var callSources: CallSources = .defaults { didSet { store.setJSON(callSources, .callSources) } }
    /// Dictionary suggestions (`DictionarySuggestions`): a model reads the Gemini dictations now and then and suggests
    /// words for the dictionary.
    var suggestsDictionaryWords: Bool = true {
        didSet { store.set(suggestsDictionaryWords, .suggestsDictionaryWords) }
    }
    /// How often, in days: 1 or 7, never longer than History keeps dictations (`DictionarySuggestions.periodDays`).
    var dictionaryCheckDays: Int = 1 { didSet { store.set(dictionaryCheckDays, .dictionaryCheckDays) } }
    /// The Gemini model that reads them: Gemini 4 Neon until picked.
    var dictionarySuggestionEngine: EngineID = .geminiNeon {
        didSet {
            if !EngineID.geminiEngines.contains(dictionarySuggestionEngine) { dictionarySuggestionEngine = .geminiNeon }
            store.set(dictionarySuggestionEngine.rawValue, .dictionarySuggestionModel)
        }
    }
    /// How hard it thinks: High until picked, since nobody waits for it.
    var dictionarySuggestionEffort: ReasoningEffort = .high {
        didSet { store.set(dictionarySuggestionEffort.rawValue, .dictionarySuggestionEffort) }
    }
    /// GigaAM hears each Gemini dictation again, on this Mac, for the model to compare.
    var dictionarySecondOpinion: Bool = true {
        didSet { store.set(dictionarySecondOpinion, .dictionarySecondOpinion) }
    }
    /// Read Aloud's voice (fn S): Fish Audio's female or male one.
    var readAloudVoice: ReadAloudVoice = .female { didSet { store.set(readAloudVoice.rawValue, .readAloudVoice) } }
    /// How fast Read Aloud reads, 0.5× to 2× (`ReadAloudSpeed`).
    var readAloudSpeed: Double = 1 {
        didSet {
            let clamped = ReadAloudSpeed.clamped(readAloudSpeed)
            if clamped != readAloudSpeed { readAloudSpeed = clamped }
            store.set(readAloudSpeed, .readAloudSpeed)
        }
    }
    /// The Gemini model that sums the text up before it's read (fn S twice): Gemini 4 Neon until picked.
    var readAloudSummaryEngine: EngineID = .geminiNeon {
        didSet {
            if !EngineID.geminiEngines.contains(readAloudSummaryEngine) { readAloudSummaryEngine = .geminiNeon }
            store.set(readAloudSummaryEngine.rawValue, .readAloudSummaryModel)
        }
    }
    /// How hard that model thinks about the summary.
    var readAloudSummaryEffort: ReasoningEffort = .medium {
        didSet { store.set(readAloudSummaryEffort.rawValue, .readAloudSummaryEffort) }
    }
    /// Brief, silent notices above the pill about the call being recorded: noticed, muted or unmuted, ended
    /// (`CallNotices`).
    var showsCallNotices: Bool = true { didSet { store.set(showsCallNotices, .showsCallNotices) } }
    /// The Calls tab's note about the browser extension, after a call in a browser that has none, was closed.
    var browserExtensionHintDismissed: Bool = false {
        didSet { store.set(browserExtensionHintDismissed, .browserExtensionHintDismissed) }
    }
    /// Days a transcript and its recording stay in History; 0 = Never deleted (`HistoryStore.deleteExpired`).
    var autoDeleteHistoryDays: Int = 0 { didSet { store.set(autoDeleteHistoryDays, .autoDeleteHistoryDays) } }
    /// Days a call and its audio stay in the Calls tab; 0 = Never deleted (`CallStore.deleteExpired`). Apart from
    /// History's: calls used to go with it, and a short History period took them all.
    var autoDeleteCallsDays: Int = 0 { didSet { store.set(autoDeleteCallsDays, .autoDeleteCallsDays) } }
    var shortcuts: ShortcutBindings = .defaults { didSet { store.setJSON(shortcuts, .shortcuts) } }
    var hasShownWelcomeHello: Bool = false { didSet { store.set(hasShownWelcomeHello, .hasShownWelcomeHello) } }
    /// Checks GitHub in the background and announces new versions. Off: no reminders and no badges, though the
    /// Software Update page still checks when opened.
    var checkForUpdatesAutomatically: Bool = true {
        didSet { store.set(checkForUpdatesAutomatically, .checkForUpdatesAutomatically) }
    }
    /// A newer version found by the automatic checks installs itself, with a restart at a quiet moment
    /// (`UpdateCenter.autoInstallIfDue`); off, it's announced, to install with Update.
    var installUpdatesAutomatically: Bool = true {
        didSet { store.set(installUpdatesAutomatically, .installUpdatesAutomatically) }
    }
    /// The newest version the pill has announced ("x.y.z"): each version is announced once, whatever the answer.
    var announcedUpdateVersion: String? = nil { didSet { store.set(announcedUpdateVersion, .announcedUpdateVersion) } }
    /// The version that ran last time, so the first launch after an update can say so. nil on a fresh install.
    var lastLaunchedVersion: String? = nil { didSet { store.set(lastLaunchedVersion, .lastLaunchedVersion) } }
    /// The version just updated to, until its "Updated to …" has shown after a dictation (`UpdateCenter`). Kept across
    /// launches, so quitting before dictating doesn't lose it.
    var updatedVersionToAnnounce: String? = nil {
        didSet { store.set(updatedVersionToAnnounce, .updatedVersionToAnnounce) }
    }
    /// The OpenRouter key older builds kept in the login keychain is settled: moved to its key file, never there, or
    /// a key was saved or removed since (`KeychainMigration`). From then on the Keychain is never asked again.
    var keychainKeyMigrated: Bool = false { didSet { store.set(keychainKeyMigrated, .keychainKeyMigrated) } }
    /// The user's OpenAI-compatible endpoint (Models → API keys): its base URL as `VertexProxy.normalizedBaseURL`
    /// gives it, nil when none is set. A host-only value (what builds before the endpoint was generic saved for the
    /// Vertex proxy) still reads as `<host>/api/v1`. The name is from then, kept so a saved URL needs no migration.
    /// Its key is in its own key file (`AppPaths.vertexProxyKeyFile`), never here.
    var vertexProxyURL: String? = nil { didSet { store.set(vertexProxyURL, .vertexProxyURL) } }
    /// Where every cloud request goes (Models → API keys → Provider): OpenRouter, or the user's own endpoint, never the
    /// other. Every cloud request is Gemini's: dictations, Polish, Translate, Write, files, calls and their
    /// summaries. The other provider's key (and the endpoint's URL) stay saved. Stored under `cloudProvider`, and
    /// mirrored into `vertexProxyEnabled` (the "Use for Gemini" switch it replaced) for an older build.
    var cloudProvider: CloudProvider = .openRouter {
        didSet {
            store.set(cloudProvider.rawValue, .cloudProvider)
            store.set(cloudProvider == .vertexProxy, .vertexProxyEnabled)
            providerNeedsMigration = false
        }
    }
    /// No provider stored yet: a build from before the choice. `resolveCloudProvider` picks it once the endpoint's
    /// account knows whether it's set up.
    @ObservationIgnored private(set) var providerNeedsMigration = false
    /// What an older build stored for "Use for Gemini" (on by default), read by the provider's migration only.
    @ObservationIgnored private var storedUseForGemini = true

    /// The provider for a build from before the choice, once: the custom endpoint where one was set up (a base URL and
    /// a key) with "Use for Gemini" on, OpenRouter for everyone else. Nothing once a provider is stored.
    func resolveCloudProvider(endpointConfigured: Bool) {
        guard providerNeedsMigration else { return }
        cloudProvider = Self.migratedCloudProvider(endpointConfigured: endpointConfigured,
                                                   useForGemini: storedUseForGemini)
    }

    nonisolated static func migratedCloudProvider(endpointConfigured: Bool, useForGemini: Bool) -> CloudProvider {
        endpointConfigured && useForGemini ? .vertexProxy : .openRouter
    }

    @ObservationIgnored private let store: SettingsStore
    /// Read once at most, by the migration of the removed built-in-over-Bluetooth switch.
    @ObservationIgnored private let microphoneProbe: () -> MicrophoneMigrationProbe

    /// `microphoneProbe` is asked only when an older build's "Use the built-in mic even when AirPods are
    /// connected" may have to become an explicit mic choice.
    init(defaults: UserDefaults = .standard,
         microphoneProbe: @escaping () -> MicrophoneMigrationProbe = { .current() }) {
        store = SettingsStore(defaults: defaults)
        self.microphoneProbe = microphoneProbe
        load()
    }

    private init(store: SettingsStore) {
        self.store = store
        microphoneProbe = { MicrophoneMigrationProbe() }
        load()
    }

    /// Nothing touches disk: for previews, snapshots and tests.
    static func inMemory() -> AppSettings {
        AppSettings(store: SettingsStore(defaults: nil))
    }

    // MARK: Calls

    /// Adds `app` to the apps whose calls are noticed, once. Returns whether it was added (never a browser).
    @discardableResult
    func recordCalls(in app: CallSources.App) -> Bool {
        var sources = callSources
        guard sources.add(app) else { return false }
        callSources = sources
        return true
    }

    /// Adds `host`'s site to the sites whose calls are noticed, once.
    func recordCalls(onSite host: String) {
        var sources = callSources
        if sources.add(site: host) { callSources = sources }
    }

    /// Takes the sites covering `host` off the list.
    func stopRecordingCalls(onSite host: String) {
        var sources = callSources
        sources.remove(site: host)
        if sources != callSources { callSources = sources }
    }

    func stopRecordingCalls(in bundleID: String) {
        callSources.removeApp(bundleID)
    }

    // MARK: Models

    /// The engine every dictation starts on: the main model's.
    var mainEngine: EngineID { lineup.main.engine }

    /// Some model Switch model can reach runs on `engine` on this Mac (GigaAM), so it's worth loading. Hands-free's
    /// model is one of them (`handsFreeChoice`).
    func usesLocalModel(_ engine: EngineID) -> Bool {
        engine.isLocal && lineup.cycle.contains { $0.engine == engine }
    }

    /// The models on this Mac that Switch model can reach: what launch loads.
    var localModelsInUse: [EngineID] {
        EngineID.localEngines.filter(usesLocalModel)
    }

    /// Why `choice` can't leave Your models now, or nil when it can: every dictation starts on the main model, and the
    /// model calls go to stays until calls get another. The hands-free model can go: hands-free goes back to the main
    /// model, as when it's switched off (`lineup`).
    func removalBlock(_ choice: ModelChoice) -> String? {
        if choice == lineup.main { return "\(choice.modelName) is the main model. Pick another one first." }
        if choice.engine == callEngine {
            return "Calls use \(choice.modelName). Pick another model for them in General → Calls first."
        }
        return nil
    }

    /// General → Calls → Model's options: the Gemini models in Your models, and the one calls go to now even if it
    /// isn't there.
    var callModelOptions: [EngineID] {
        EngineID.callModels.filter { $0 == callEngine || lineup.order.contains(ModelChoice(engine: $0)) }
    }

    /// The level `engine` thinks at: the one picked in Models for a Gemini model; nil for a model that doesn't reason.
    func reasoningEffort(for engine: EngineID) -> ReasoningEffort? {
        reasoningEfforts[engine]
    }

    /// The model calls go to (General → Calls → Model) and the level it thinks at (General → Calls → Reasoning), as a
    /// call's requests send them (`CallTranscriber`), read as each request goes.
    var callModel: CallModel {
        CallModel(engine: callEngine, effort: callReasoningEfforts[callEngine] ?? .medium)
    }

    /// The lineup that stands for what an older build stored, or nil when it stored nothing the lineup replaces (the
    /// engine is Parakeet or absent, and neither switch flag is there). Gemini takes part unless its old flag said no
    /// (the clean-up flag has nothing left to say: clean-up is gone); a Gemini selection from builds before 0.2.0
    /// (Gemini 3.1 Pro too) is the main model again. Parakeet's place is GigaAM's, as in any stored lineup.
    nonisolated static func migratedLineup(storedEngine: EngineID?, switchCleanup: Bool?,
                                           switchEngines: [String]?) -> ModelLineup? {
        let geminiWasMain = storedEngine?.isGemini == true
        guard geminiWasMain || switchCleanup != nil || switchEngines != nil else { return nil }
        var lineup = ModelLineup.default
        lineup.setSwitchable(.gemini, switchEngines.map { $0.contains(EngineID.geminiFlash.rawValue) } ?? true)
        if geminiWasMain { lineup.main = .gemini }
        return lineup
    }

    /// The stored hands-free model, read leniently. The removed Parakeet becomes GigaAM, and the removed Gemini 4 Argon
    /// Gemini 3.8 Flash (`ModelChoice.init(stored:)`), which `ModelLineup` turns on where they were. The removed
    /// clean-up was Parakeet's text tidied, so it becomes GigaAM too while Switch model reaches GigaAM (`ModelLineup`
    /// turns it on where clean-up was), and otherwise no model of its own: the main model, which is then GigaAM or
    /// one GigaAM was switched off for.
    nonisolated static func handsFreeModel(stored raw: String?, lineup: ModelLineup) -> ModelChoice? {
        guard raw == ModelChoice.retiredCleanup else { return raw.flatMap(ModelChoice.init(stored:)) }
        return lineup.steps.contains(.gigaam) ? .gigaam : nil
    }

    /// A Pasting rule's models from before GigaAM: GigaAM checked where Parakeet was (`parakeet`: the rule as stored
    /// named it), the other model on this Mac then.
    nonisolated static func withGigaAMLikeParakeet(_ models: Set<ModelChoice>, parakeet: Bool) -> Set<ModelChoice> {
        var models = models
        if parakeet { models.insert(.gigaam) } else { models.remove(.gigaam) }
        return models
    }

    /// A Pasting rule's models from before `choice` (a Gemini 4) came, or came back: it's checked where Gemini 3.8 Flash
    /// is, the Gemini it's most like.
    nonisolated static func withLikeFlash(_ models: Set<ModelChoice>, _ choice: ModelChoice) -> Set<ModelChoice> {
        var models = models
        if models.contains(.gemini) { models.insert(choice) } else { models.remove(choice) }
        return models
    }

    /// Onboarding had six steps (welcome, permissions, model, shortcuts, try it, done) until shortcuts and try it
    /// became one: someone who quit on either of them comes back to the merged step.
    nonisolated static func onboardingStep(fromSixStepIndex index: Int) -> Int {
        switch index {
        case ..<0: 0
        case 0...3: index
        default: index - 1
        }
    }

    /// Initial values come from the store. `init` calls this as a method, so each assignment's `didSet` fires and
    /// writes the value back: one read leniently (the lineup, the model colors) is stored as this build reads it.
    private func load() {
        if let v = store.bool(.onboardingCompleted) { onboardingCompleted = v }
        if let v = store.int(.onboardingResumeStep) {
            onboardingStep = max(0, v)
        } else if let legacy = store.int(.onboardingStep) {
            // Saved by a six-step build: move it over once, under the new key.
            onboardingStep = Self.onboardingStep(fromSixStepIndex: legacy)
            store.set(onboardingStep, .onboardingResumeStep)
            store.remove(.onboardingStep)
        }
        // Where Parakeet ran (on this Mac, or through OpenRouter until that was removed), or the main model of a build
        // before 0.2.0. Parakeet is retired either way, so a lineup that had it has GigaAM in its place.
        let storedEngine = store.string(.selectedEngine).flatMap(EngineID.init(rawValue:))
        // Read before the lineup is stored back without clean-up: Pasting's rules follow it below.
        let cleanupWasMain = (store.json(.lineup) as StoredMainModel?)?.main == ModelChoice.retiredCleanup
        if let v: ModelLineup = store.json(.lineup) {
            lineup = v
        } else if let migrated = Self.migratedLineup(storedEngine: storedEngine,
                                                     switchCleanup: store.bool(.switchCleanup),
                                                     switchEngines: store.json(.switchEngines)) {
            // Once: the old keys go below, and the lineup stands for them from now on.
            lineup = migrated
            store.setJSON(migrated, .lineup)
        }
        // A Gemini selection from builds before 0.2.0 is the lineup's main model now, and Parakeet is retired: the key
        // has nothing left to say.
        store.remove(.selectedEngine)
        store.remove(.switchCleanup)
        store.remove(.switchEngines)
        if let v: ModelColors = store.json(.modelColors) { modelColors = v }
        // A level stored for a retired model (Gemini 4 Argon's) is dropped as it's read (`ReasoningEfforts`).
        if let v: ReasoningEfforts = store.json(.geminiReasoningEfforts) { reasoningEfforts = v }
        if let v = store.string(.callModel).flatMap(EngineID.init(rawValue:)) { callEngine = v }
        if var v: ReasoningEfforts = store.json(.callReasoningEfforts) {
            v.forCalls = true
            callReasoningEfforts = v
        }
        // GigaAM runs v3, the one version left: the version picked when it had three (v3, v3 e2e or Multilingual)
        // has nothing left to say.
        store.remove(.gigaamVariant)
        // Calls go to Gemini 3.8 Flash, the only Gemini left: the model picked for them (Flash, or the removed Gemini 4
        // Argon) has nothing left to say.
        store.remove(.callEngine)
        if let v = store.int(.switchHintShownCount) { switchHintShownCount = max(0, v) }
        if let v = store.string(.pillMode).flatMap(PillMode.init(rawValue:)) { pillMode = v }
        // Older builds could hide the pill for an hour; that deadline has no meaning now.
        store.remove(.pillHiddenUntil)
        // General had a color for the capsule itself; color means the model now (Models), and the pill is graphite
        // again.
        store.remove(.pillColor)
        if let v = store.bool(.soundsEnabled) { soundsEnabled = v }
        if let v = store.bool(.showsPillHints) { showsPillHints = v }
        // Asking twice was a switch for a day (General → Experimental), then every dictation did it. Race requests
        // has its own key (`raceRequests`), off until picked: the old switches say nothing about it.
        store.remove(.sendsTwice)
        store.remove(.measuresSendingTwice)
        // A number this build doesn't offer (from a newer one) leaves it off.
        if let v = store.int(.raceRequests).flatMap(RaceRequests.init(rawValue:)) { raceRequests = v }
        if let v: [String] = store.json(.modelsTurningKeyboardRussian) { modelsTurningKeyboardRussian = ModelChoice.read(v) }
        if let v = store.int(.keyboardReturnSeconds), v == 0 || Self.keyboardReturnRange.contains(v) {
            keyboardReturnSeconds = v
        }
        // Older builds had a volume slider; sounds now play at their files' own level. A slider left at zero
        // meant no sounds, so it turns "Play sounds" off once, and the old key goes.
        if let volume = store.double(.soundVolume) {
            if volume <= 0, soundsEnabled {
                soundsEnabled = false
                store.set(false, .soundsEnabled)
            }
            store.remove(.soundVolume)
        }
        microphoneUID = store.string(.microphoneUID)
        callMicrophoneUID = store.string(.callMicrophoneUID)
        migrateBuiltInOverBluetoothOnce()
        if let v = store.bool(.showDockIcon) { showDockIcon = v }
        // Gemini's prompt is fixed in code now (`EngineID.geminiSystemPrompt`) and changes only with the app, and
        // clean-up is gone: a prompt stored by an older build, edited or not, goes.
        store.remove(.geminiSystemPrompt)
        store.remove(.cleanupSystemPrompt)
        store.remove(.cleanupEnabled)
        // The model Polish Selection once let the user pick (Polish Selection is gone too): the stored choice goes.
        store.remove(.polishSelectionModel)
        // Clean-up is gone, and the levels Gemini models think at are stored anew (`geminiReasoningEfforts`): the
        // levels and clean-up model choice older builds stored have no meaning any more.
        for key in [SettingsKey.reasoningEfforts, .cleanupModel, .cleanupReasoningEfforts, .cleanupReasoningEffort] {
            store.remove(key)
        }
        // Recordings have no length limit, every paste puts the clipboard back, and a recording's audio lives as long
        // as its History entry (`autoDeleteHistoryDays`): these settings have no meaning any more.
        for key in [SettingsKey.maxRecordingMinutes, .restoreClipboard, .keepFailedRecordingsDays,
                    .keepSuccessfulRecordingsDays] {
            store.remove(key)
        }
        // A double press of push-to-talk no longer starts hands-free, and Return no longer finishes it (fn and the
        // pill's check button do): both switches have no meaning any more.
        store.remove(.doublePressForHandsFree)
        store.remove(.returnFinishesHandsFree)
        handsFreeModel = Self.handsFreeModel(stored: store.string(.handsFreeModel), lineup: lineup)
        // Pasting's two switches held for every model; each is picked per model now. One an older build turned on
        // holds for all of them, once: the old keys go. The removed clean-up, Gemini 4 Argon and Parakeet drop out of
        // the sets (`ModelChoice.read`), and the sets are stored back without them. Where clean-up was the main
        // model, Parakeet took its place then: its Pasting rules too, on or off, as every dictation had them.
        // Whether a rule had Parakeet is kept for GigaAM's first rules below.
        func storedRules(_ raw: [String]) -> (rules: Set<ModelChoice>, parakeet: Bool) {
            let parakeet = cleanupWasMain ? raw.contains(ModelChoice.retiredCleanup)
                : raw.contains(ModelChoice.retiredParakeet)
            return (ModelChoice.read(raw), parakeet)
        }
        var parakeetAddsSpace = false
        var parakeetRemovesFinalPeriod = false
        if let v: [String] = store.json(.modelsAddingSpace) {
            (modelsAddingSpace, parakeetAddsSpace) = storedRules(v)
        } else if store.bool(.addSpaceAfterText) == true {
            modelsAddingSpace = Set(ModelChoice.allCases)
            parakeetAddsSpace = true
        }
        if let v: [String] = store.json(.modelsRemovingFinalPeriod) {
            (modelsRemovingFinalPeriod, parakeetRemovesFinalPeriod) = storedRules(v)
        } else if store.bool(.removeFinalPeriod) == true {
            modelsRemovingFinalPeriod = Set(ModelChoice.allCases)
            parakeetRemovesFinalPeriod = true
        }
        store.remove(.addSpaceAfterText)
        store.remove(.removeFinalPeriod)
        // Gemini 4 Argon, which was given Gemini 3.8 Flash's Pasting rules once, is gone: so is the mark of that.
        store.remove(.argonPastingAdded)
        // Gemini 4 Carbon and Hydrogen start with Gemini 3.8 Flash's, once, then keep their own. Once again for whoever
        // ran 0.6.0 or 0.6.1, which took them out of the rules and dropped the marks.
        if store.bool(.carbonPastingAdded) != true {
            modelsAddingSpace = Self.withLikeFlash(modelsAddingSpace, .carbon)
            modelsRemovingFinalPeriod = Self.withLikeFlash(modelsRemovingFinalPeriod, .carbon)
            store.set(true, .carbonPastingAdded)
        }
        if store.bool(.hydrogenPastingAdded) != true {
            modelsAddingSpace = Self.withLikeFlash(modelsAddingSpace, .hydrogen)
            modelsRemovingFinalPeriod = Self.withLikeFlash(modelsRemovingFinalPeriod, .hydrogen)
            store.set(true, .hydrogenPastingAdded)
        }
        // GigaAM arrived after that too: it starts with Parakeet's, once, and keeps its own from then on (Parakeet's
        // went with it).
        if store.bool(.gigaamPastingAdded) != true {
            modelsAddingSpace = Self.withGigaAMLikeParakeet(modelsAddingSpace, parakeet: parakeetAddsSpace)
            modelsRemovingFinalPeriod = Self.withGigaAMLikeParakeet(modelsRemovingFinalPeriod,
                                                                    parakeet: parakeetRemovesFinalPeriod)
            store.set(true, .gigaamPastingAdded)
        }
        // Gemini 4 Neon arrived after GigaAM: it starts with Gemini 3.8 Flash's, once, then keeps its own.
        if store.bool(.neonPastingAdded) != true {
            modelsAddingSpace = Self.withLikeFlash(modelsAddingSpace, .neon)
            modelsRemovingFinalPeriod = Self.withLikeFlash(modelsRemovingFinalPeriod, .neon)
            store.set(true, .neonPastingAdded)
        }
        // Gemini Helium arrived after Neon: the same, once.
        if store.bool(.heliumPastingAdded) != true {
            modelsAddingSpace = Self.withLikeFlash(modelsAddingSpace, .helium)
            modelsRemovingFinalPeriod = Self.withLikeFlash(modelsRemovingFinalPeriod, .helium)
            store.set(true, .heliumPastingAdded)
        }
        // Pasting's rules went by the way of dictating too (held, hands-free) for a while: now by the model alone.
        store.remove(.modesAddingSpace)
        store.remove(.modesRemovingFinalPeriod)
        if let v = store.bool(.holdsPasteAfterClick) { holdsPasteAfterClick = v }
        if let v = store.bool(.pastesWrittenText) { pastesWrittenText = v }
        // A language this build doesn't know (from a newer one) leaves the default pair.
        if let v: TranslationPair = store.json(.translationPair), v.first != v.second { translationPair = v }
        if let v = store.string(.userName) { userName = v }
        if let v: UserDictionary = store.json(.dictionary) {
            var loaded = v
            if let grouping: UserDictionary.Grouping = store.json(.dictionaryGroups) { loaded.grouping = grouping }
            dictionary = loaded
        }
        if let v = store.int(.autoDeleteHistoryDays), v >= 0 { autoDeleteHistoryDays = v }
        // Never until picked: History's period isn't taken over, since calls going with it is what this replaced.
        if let v = store.int(.autoDeleteCallsDays), v >= 0 { autoDeleteCallsDays = v }
        if let v = store.string(.callRecording).flatMap(CallRecordingMode.init(rawValue:)) { callRecording = v }
        if let v = store.string(.callTranscription).flatMap(CallTranscriptionMode.init(rawValue:)) { callTranscription = v }
        if let v: CallSources = store.json(.callSources) { callSources = v }
        // Apps and sites never recorded ("Never for …"), from before calls were only the ones on a list.
        store.remove(.callExclusions)
        if let v = store.bool(.showsCallNotices) { showsCallNotices = v }
        // "Words in the pill", for GigaAM's live words, which are gone.
        store.remove(.liveTextLayout)
        if let v = store.bool(.suggestsDictionaryWords) { suggestsDictionaryWords = v }
        if let v = store.int(.dictionaryCheckDays), [1, 7].contains(v) { dictionaryCheckDays = v }
        if let v = store.string(.dictionarySuggestionModel).flatMap(EngineID.init(rawValue:)) {
            dictionarySuggestionEngine = v
        }
        if let v = store.string(.dictionarySuggestionEffort).flatMap(ReasoningEffort.init(rawValue:)),
           dictionarySuggestionEngine.reasoningEfforts.contains(v) { dictionarySuggestionEffort = v }
        if let v = store.bool(.dictionarySecondOpinion) { dictionarySecondOpinion = v }
        if let v = store.string(.readAloudVoice).flatMap(ReadAloudVoice.init(rawValue:)) { readAloudVoice = v }
        if let v = store.double(.readAloudSpeed) { readAloudSpeed = v }
        if let v = store.string(.readAloudSummaryModel).flatMap(EngineID.init(rawValue:)) { readAloudSummaryEngine = v }
        if let v = store.string(.readAloudSummaryEffort).flatMap(ReasoningEffort.init(rawValue:)),
           readAloudSummaryEngine.reasoningEfforts.contains(v) { readAloudSummaryEffort = v }
        if let v = store.bool(.browserExtensionHintDismissed) { browserExtensionHintDismissed = v }
        if let v = store.string(.vertexProxyURL), !v.isEmpty { vertexProxyURL = v }
        if let v = store.string(.cloudProvider).flatMap(CloudProvider.init(rawValue:)) {
            cloudProvider = v
        } else {
            storedUseForGemini = store.bool(.vertexProxyEnabled) ?? true
            providerNeedsMigration = true
        }
        if var v: ShortcutBindings = store.json(.shortcuts) {
            // W off the talk key (fn W) was Write's default until 0.8.0; saved with the other keys, it would stay. It's
            // Instruct's I there now (fn I).
            if let talkKey = v[.pushToTalk], let write = v[.write], write == .fnW || write.keyOnTalkKey(talkKey) == KeyCode.ansiW,
               let instruct = ShortcutBindings.defaultShortcut(for: .write, pushToTalk: talkKey) {
                v[.write] = instruct
            }
            shortcuts = v
        }
        // Polish moved from fn ↩ to fn P (when ↩ finished a hands-free dictation): a build that had it on fn ↩ by default
        // moves it, once, unless fn P is taken. Bound to fn ↩ again after that, it stays.
        if store.bool(.polishMovedToFnP) != true {
            if shortcuts[.polish] == .fnReturn, shortcuts.conflict(for: .fnP, excluding: .polish) == nil {
                shortcuts[.polish] = .fnP
                // Saved before Send existed, which found fn ↩ taken by Polish and started unbound: fn ↩ is free now.
                let send = ShortcutBindings.sendShortcut(after: shortcuts[.pushToTalk])
                if shortcuts[.send] == nil, shortcuts.conflict(for: send, excluding: .send) == nil {
                    shortcuts[.send] = send
                }
            }
            store.set(true, .polishMovedToFnP)
        }
        if let v = store.bool(.hasShownWelcomeHello) { hasShownWelcomeHello = v }
        if let v = store.bool(.checkForUpdatesAutomatically) { checkForUpdatesAutomatically = v }
        if let v = store.bool(.installUpdatesAutomatically) { installUpdatesAutomatically = v }
        announcedUpdateVersion = store.string(.announcedUpdateVersion)
        lastLaunchedVersion = store.string(.lastLaunchedVersion)
        updatedVersionToAnnounce = store.string(.updatedVersionToAnnounce)
        if let v = store.bool(.keychainKeyMigrated) { keychainKeyMigrated = v }
        // General → Experimental's "Show Parakeet's text while Gemini works" is gone: Gemini's text is the one pasted.
        store.remove(.showsParakeetWhileGemini)
    }
}

// MARK: - Migrations

extension AppSettings {
    /// Older builds had "Use the built-in mic even when AirPods are connected", on by default: with the mic on
    /// Automatic and a Bluetooth default, dictation used the built-in mic, and otherwise the switch did nothing.
    /// The picked mic is now the only choice, so the built-in mic becomes the pick only where the switch was on
    /// (explicitly, or by default on an install past onboarding), the mic was Automatic, the built-in mic can
    /// record, and the switch was doing something right now: the default input is Bluetooth. A switch the user
    /// turned on explicitly also pins the built-in mic while it is the default anyway (nothing changes today, and
    /// AirPods later still don't take over). A USB or other wired default, or a closed lid, stays Automatic.
    /// Once: the old key goes and a marker stays.
    nonisolated static func migratedMicrophoneUID(current: String?, storedPreferBuiltIn: Bool?,
                                                  onboardingCompleted: Bool,
                                                  probe: () -> MicrophoneMigrationProbe) -> String? {
        guard current == nil, storedPreferBuiltIn ?? onboardingCompleted else { return current }
        let inputs = probe()
        guard let builtIn = inputs.availableBuiltInUID else { return current }
        switch inputs.defaultInput {
        case .bluetooth: return builtIn
        case .builtInMicrophone where storedPreferBuiltIn == true: return builtIn
        default: return current
        }
    }

    fileprivate func migrateBuiltInOverBluetoothOnce() {
        guard store.bool(.microphoneChoiceMigrated) != true else { return }
        let uid = Self.migratedMicrophoneUID(current: microphoneUID,
                                             storedPreferBuiltIn: store.bool(.preferBuiltInMicOverBluetooth),
                                             onboardingCompleted: onboardingCompleted,
                                             probe: microphoneProbe)
        if uid != microphoneUID {
            microphoneUID = uid
            store.set(uid, .microphoneUID)
        }
        store.remove(.preferBuiltInMicOverBluetooth)
        store.set(true, .microphoneChoiceMigrated)
    }
}

/// The inputs at the moment the removed switch is migrated: what that switch was deciding then.
struct MicrophoneMigrationProbe: Sendable, Equatable {
    enum DefaultInput: Sendable, Equatable { case bluetooth, builtInMicrophone, other }
    /// The macOS default input's kind; nil when there is none.
    var defaultInput: DefaultInput?
    /// The Mac's own mic, only when it can record now (not with the lid closed).
    var availableBuiltInUID: String?

    static func current() -> Self {
        let records = CoreAudioHAL.inputRecords()
        let builtIn = CoreAudioHAL.builtInMicrophoneUID()
        let defaultID = CoreAudioHAL.defaultInputDeviceID()
        let defaultDevice = records.first { $0.audioID == defaultID }?.device
        return Self(defaultInput: defaultDevice.map { device in
                        device.isBluetooth ? .bluetooth : device.id == builtIn ? .builtInMicrophone : .other
                    },
                    availableBuiltInUID: records.first { $0.device.id == builtIn && $0.device.isAvailable }?.device.id)
    }
}

// MARK: - Storage

enum SettingsKey: String, CaseIterable {
    /// `selectedEngine` held where Parakeet ran (on this Mac or through OpenRouter; named when it was the main
    /// model): read once by the lineup's migration and removed at load, as Parakeet is retired.
    /// `onboardingStep` holds a six-step index from older builds, read once and moved to `onboardingResumeStep`.
    /// `soundVolume` is the removed volume slider's, read once (zero turns sounds off) and removed.
    /// `pillHiddenUntil` is the removed "Hide Pill for 1 Hour" deadline, removed at load.
    /// `pillColor` is the removed capsule color (General › Pill & Sounds), removed at load: color means the model now
    /// (`modelColors`).
    /// `preferBuiltInMicOverBluetooth` is the removed built-in-over-AirPods switch, turned into a mic choice once
    /// (`microphoneChoiceMigrated` records that) and removed.
    case onboardingCompleted, onboardingStep, onboardingResumeStep, selectedEngine, pillMode, pillColor, pillHiddenUntil
    case soundsEnabled, soundVolume, microphoneUID, preferBuiltInMicOverBluetooth, showDockIcon
    /// `maxRecordingMinutes` (the removed "Maximum recording length"), `restoreClipboard` (the removed "Restore the
    /// clipboard after pasting"), `keepFailedRecordingsDays` and `keepSuccessfulRecordingsDays` (how long audio was
    /// kept, now as long as its entry) are removed at load. So is `doublePressForHandsFree` (the removed
    /// "Double-press to go hands-free").
    case maxRecordingMinutes, doublePressForHandsFree
    case restoreClipboard, keepFailedRecordingsDays, keepSuccessfulRecordingsDays, shortcuts, hasShownWelcomeHello
    case checkForUpdatesAutomatically, installUpdatesAutomatically, announcedUpdateVersion, lastLaunchedVersion,
         updatedVersionToAnnounce
    /// `switchEngines` (the extra models Switch model stepped to) and `switchCleanup` (whether it stepped to the
    /// removed clean-up) are folded into `lineup` once and removed at load.
    case switchEngines, switchCleanup, switchHintShownCount, microphoneChoiceMigrated
    /// `cleanupEnabled` is the removed "Clean up Parakeet transcripts" switch (every dictation), removed at load:
    /// clean-up became a model in `lineup`, and is gone now.
    /// `reasoningEfforts` (an older build's Thinking level per Gemini model), `cleanupModel` (the clean-up model choice),
    /// `cleanupReasoningEfforts` (each clean-up model's level) and `cleanupReasoningEffort` (Flash Lite's level from
    /// before that choice) are removed at load: every model thinks at a fixed level, and clean-up is gone.
    case reasoningEfforts, cleanupEnabled, cleanupReasoningEffort
    case cleanupModel, cleanupReasoningEfforts
    /// `geminiSystemPrompt` and `cleanupSystemPrompt` are the prompts Models used to edit, removed at load: Gemini's
    /// is fixed in code now, and clean-up is gone.
    case geminiSystemPrompt, cleanupSystemPrompt
    /// `addSpaceAfterText` and `removeFinalPeriod` are Pasting's switches from when they held for every model, read
    /// once into `modelsAddingSpace` and `modelsRemovingFinalPeriod` and removed at load.
    case addSpaceAfterText, removeFinalPeriod, autoDeleteHistoryDays, autoDeleteCallsDays, lineup, modelColors
    case keychainKeyMigrated
    case handsFreeModel, modelsAddingSpace, modelsRemovingFinalPeriod, dictionary
    /// Pasting's rules by the way of dictating, from when they had them: removed at load.
    case modesAddingSpace, modesRemovingFinalPeriod
    /// General → Pasting's "Hold the paste after a click".
    case holdsPasteAfterClick
    case pastesWrittenText
    /// The Dictionary page's groups, apart from the words (`UserDictionary.Grouping`).
    case dictionaryGroups
    /// The removed "Return finishes a hands-free dictation", removed at load. Stored under its first name, from when
    /// Return also sent what it finished.
    case returnFinishesHandsFree = "returnSendsHandsFree"
    /// Polish's default left fn ↩ for fn P: set once its old default has been moved (`load`).
    case polishMovedToFnP, showsPillHints
    /// The day-old switches of asking twice (`CloudHedge`), removed at load. Race requests is `raceRequests`.
    case sendsTwice, measuresSendingTwice
    /// How many times a Gemini dictation's request goes at once (`RaceRequests`: 1, 2 or 3).
    case raceRequests
    case modelsTurningKeyboardRussian, keyboardReturnSeconds
    case polishSelectionModel, translationPair, userName
    /// How calls are recorded (`CallRecordingMode`), the apps and sites recorded (`CallSources`), and the ones never
    /// recorded that a list replaced (removed at load).
    case callRecording, callTranscription, callSources, callExclusions, showsCallNotices
    /// The OpenAI-compatible endpoint's base URL, and the provider every cloud request goes to (`cloudProvider`).
    /// `vertexProxyEnabled` is the "Use for Gemini" switch it replaced: read once by the provider's migration, then kept
    /// in step with the provider for an older build.
    case vertexProxyURL, vertexProxyEnabled, cloudProvider
    /// The level each Gemini model thinks at (`ReasoningEfforts`). `callEngine` (the model calls went to before calls
    /// moved out to calls-thing: Gemini 3.8 Flash, or the removed Gemini 4 Argon) is removed at load.
    case geminiReasoningEfforts, callEngine
    /// The Gemini model calls go to (`AppSettings.callEngine`), an `EngineID` raw value, and each model's level for
    /// calls (`AppSettings.callReasoningEfforts`). calls-thing kept them as `callModel` and `geminiReasoningEfforts`
    /// (`CallsThingImport`).
    case callModel, callReasoningEfforts
    /// Set once Pasting's rules had given the removed Gemini 4 Argon Gemini 3.8 Flash's checks; removed at load.
    case argonPastingAdded
    /// Set once Pasting's rules have given Gemini 4 Carbon Gemini 3.8 Flash's checks (`load`).
    case carbonPastingAdded
    /// Set once Pasting's rules have given GigaAM Parakeet's checks (`load`), which went with Parakeet since.
    case gigaamPastingAdded
    /// Set once Pasting's rules have given Gemini 4 Hydrogen Gemini 3.8 Flash's checks (`load`).
    case hydrogenPastingAdded
    /// Set once Pasting's rules have given Gemini 4 Neon Gemini 3.8 Flash's checks (`load`).
    case neonPastingAdded
    /// The mic calls are recorded on (`AppSettings.callMicrophoneUID`); absent: macOS's default input.
    case callMicrophoneUID
    /// Set once Pasting's rules have given Gemini Helium Gemini 3.8 Flash's checks (`load`).
    case heliumPastingAdded
    /// GigaAM's picked version (`GigaAMEngine.Variant` raw value) from when it had three, removed at load: GigaAM v3
    /// is the one left.
    case gigaamVariant
    /// The Calls tab's browser extension note was closed.
    case browserExtensionHintDismissed
    /// The removed "Show Parakeet's text while Gemini works" (General → Experimental), removed at load.
    case showsParakeetWhileGemini
    /// Read Aloud's voice, speed, and the model and level of its summaries.
    case readAloudVoice, readAloudSpeed, readAloudSummaryModel, readAloudSummaryEffort
    /// Dictionary suggestions: on, how often, the model and its level, GigaAM as a second opinion.
    case suggestsDictionaryWords, dictionaryCheckDays, dictionarySuggestionModel, dictionarySuggestionEffort
    case dictionarySecondOpinion
    /// How the pill laid out GigaAM's live words (removed): removed at load.
    case liveTextLayout

    var defaultsKey: String { "tt.\(rawValue)" }
}

extension DictationMachine.Mode {
    /// A set of modes as stored (General → Pasting's): raw values in declaration order, so the value is stable.
    static func stored(_ modes: Set<Self>) -> [String] {
        allCases.filter(modes.contains).map(\.rawValue)
    }

    /// A stored set, read leniently: a mode this build doesn't know is dropped.
    static func read(_ raw: [String]) -> Set<Self> {
        Set(raw.compactMap(Self.init(rawValue:)))
    }
}

/// UserDefaults when given one, otherwise a dictionary. A named suite would still write a plist
/// into ~/Library/Preferences, which previews and tests must not do.
@MainActor
private final class SettingsStore {
    private let defaults: UserDefaults?
    private var memory: [String: Any] = [:]

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    private func object(_ key: SettingsKey) -> Any? {
        if let defaults { return defaults.object(forKey: key.defaultsKey) }
        return memory[key.defaultsKey]
    }

    private func write(_ value: Any?, _ key: SettingsKey) {
        if let defaults {
            if let value { defaults.set(value, forKey: key.defaultsKey) } else { defaults.removeObject(forKey: key.defaultsKey) }
        } else {
            memory[key.defaultsKey] = value
        }
    }

    func set(_ value: Bool, _ key: SettingsKey) { write(value, key) }
    func set(_ value: Int, _ key: SettingsKey) { write(value, key) }
    func set(_ value: Double, _ key: SettingsKey) { write(value, key) }
    func set(_ value: String?, _ key: SettingsKey) { write(value, key) }
    func remove(_ key: SettingsKey) { write(nil, key) }

    func setJSON<T: Encodable>(_ value: T, _ key: SettingsKey) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        write(data, key)
    }

    func bool(_ key: SettingsKey) -> Bool? { object(key) as? Bool }
    func int(_ key: SettingsKey) -> Int? { (object(key) as? NSNumber)?.intValue }
    func double(_ key: SettingsKey) -> Double? { (object(key) as? NSNumber)?.doubleValue }
    func string(_ key: SettingsKey) -> String? { object(key) as? String }

    func json<T: Decodable>(_ key: SettingsKey) -> T? {
        guard let data = object(key) as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Only the main model of a stored lineup, as stored: names a removed model too (`ModelChoice.retiredCleanup`).
private struct StoredMainModel: Decodable {
    var main: String?
}
