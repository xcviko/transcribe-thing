import Foundation
import Testing
@testable import TranscribeThing

// MARK: - Pure gating

@Suite struct OnboardingGateTests {
    private func inputs(mic: PermissionState = .granted, ax: PermissionState = .granted,
                        engine: EngineID = .gigaam, local: LocalModelState = .ready,
                        key: KeyStatus = .missing, stored: Bool = false) -> OnboardingGate.Inputs {
        OnboardingGate.Inputs(microphone: mic, accessibility: ax, engine: engine, localState: local,
                              keyStatus: key, hasStoredKey: stored)
    }

    @Test(arguments: [(-3, OnboardingStep.welcome), (0, .welcome), (2, .model), (3, .tryIt), (4, .more), (5, .calls), (6, .done),
                      (99, .done)])
    func resumeClampsTheStoredStep(_ stored: Int, _ expected: OnboardingStep) {
        #expect(OnboardingStep.resuming(from: stored) == expected)
    }

    @Test func sixSteps() {
        #expect(OnboardingStep.allCases == [.welcome, .permissions, .model, .tryIt, .more, .calls, .done])
        #expect(OnboardingStepIndex.tryIt == OnboardingStep.tryIt.rawValue, "the Hub's Practice button lands on the chat")
        #expect(OnboardingStepIndex.welcome == OnboardingStep.welcome.rawValue)
    }

    /// Old layout: welcome, permissions, model, shortcuts, try it, done. Done came back as the last step then; it's
    /// Calls now, which that build never showed.
    @Test(arguments: [(-1, OnboardingStep.welcome), (0, .welcome), (1, .permissions), (2, .model),
                      (3, .tryIt), (4, .tryIt), (5, .more), (9, .done)])
    func sixStepProgressMapsOntoTheMergedSteps(_ old: Int, _ expected: OnboardingStep) {
        #expect(OnboardingStep.resuming(from: AppSettings.onboardingStep(fromSixStepIndex: old)) == expected)
    }

    @Test func freeStepsNeverBlock() {
        let blocked = inputs(mic: .denied, ax: .denied, local: .notInstalled)
        for step in [OnboardingStep.welcome, .tryIt, .more, .calls, .done] {
            #expect(OnboardingGate.canContinue(step, blocked))
        }
    }

    @Test func permissionsNeedBothForContinue() {
        #expect(!OnboardingGate.canContinue(.permissions, inputs(mic: .notDetermined, ax: .notDetermined)))
        #expect(!OnboardingGate.canContinue(.permissions, inputs(mic: .granted, ax: .notDetermined)))
        #expect(!OnboardingGate.canContinue(.permissions, inputs(mic: .denied, ax: .granted)))
        #expect(OnboardingGate.canContinue(.permissions, inputs(mic: .granted, ax: .granted)))
    }

    @Test func accessibilityIsSkippableOnlyOnceTheMicIsAllowed() {
        #expect(OnboardingGate.canSkipAccessibility(inputs(mic: .granted, ax: .notDetermined)))
        #expect(OnboardingGate.canSkipAccessibility(inputs(mic: .granted, ax: .denied)))
        #expect(!OnboardingGate.canSkipAccessibility(inputs(mic: .notDetermined, ax: .notDetermined)))
        #expect(!OnboardingGate.canSkipAccessibility(inputs(mic: .denied, ax: .notDetermined)))
        #expect(!OnboardingGate.canSkipAccessibility(inputs(mic: .granted, ax: .granted)))
    }

    @Test(arguments: [
        (LocalModelState.ready, true), (.installed, true), (.preparing(since: .distantPast), true),
        (.downloading(DownloadProgress(fraction: 0.2)), true), (.notInstalled, false), (.failed("disk"), false),
    ])
    func localEngineReadiness(_ state: LocalModelState, _ usable: Bool) {
        for engine in EngineID.localEngines {
            #expect(OnboardingGate.canContinue(.model, inputs(engine: engine, local: state)) == usable)
        }
    }

    @Test func cloudEngineNeedsAWorkingKey() {
        let valid = KeyStatus.valid(KeyInfo(limitRemaining: 3))
        for engine in EngineID.geminiEngines {
            #expect(OnboardingGate.canContinue(.model, inputs(engine: engine, local: .notInstalled, key: valid, stored: true)))
            #expect(!OnboardingGate.canContinue(.model, inputs(engine: engine, key: .missing)))
            #expect(!OnboardingGate.canContinue(.model, inputs(engine: engine, key: .checking, stored: true)))
            #expect(!OnboardingGate.canContinue(.model, inputs(engine: engine, key: .invalid("401"), stored: true)))
            #expect(!OnboardingGate.canContinue(.model, inputs(engine: engine, key: .noCredit(nil), stored: true)))
            #expect(OnboardingGate.canContinue(.model, inputs(engine: engine, key: .offline, stored: true)))
            #expect(!OnboardingGate.canContinue(.model, inputs(engine: engine, key: .offline, stored: false)))
        }
    }

    @Test func cloudSelectionIgnoresLocalModelState() {
        #expect(!OnboardingGate.canContinue(.model, inputs(engine: .geminiFlash, local: .ready, key: .missing)))
    }

    @Test func primaryTitles() {
        let downloading = inputs(local: .downloading(DownloadProgress(fraction: 0.4)))
        #expect(OnboardingGate.primaryTitle(.welcome, inputs(), practiceStarted: false) == "Get Started")
        #expect(OnboardingGate.primaryTitle(.model, downloading, practiceStarted: false) == "Continue")
        #expect(OnboardingGate.primaryTitle(.model, inputs(), practiceStarted: false) == "Continue")
        #expect(OnboardingGate.primaryTitle(.tryIt, inputs(), practiceStarted: false) == "Skip Practice")
        #expect(OnboardingGate.primaryTitle(.tryIt, inputs(), practiceStarted: true) == "Continue")
        #expect(OnboardingGate.primaryTitle(.calls, inputs(), practiceStarted: true) == "Continue")
        #expect(OnboardingGate.primaryTitle(.done, inputs(), practiceStarted: true) == "Start Dictating")
    }

    @Test func keyFormatChecks() {
        #expect(OnboardingGate.keyFormatProblem("sk-o") == nil)
        #expect(OnboardingGate.keyFormatProblem("sk-or-v1-abc") == nil)
        #expect(OnboardingGate.keyFormatProblem("  sk-or-v1-abc  ") == nil)
        #expect(OnboardingGate.keyFormatProblem("sk-proj-12345") != nil)
        #expect(OnboardingGate.keyFormatProblem("sk-or-v1 abc") != nil)
        #expect(!OnboardingGate.keyIsCheckable("sk-or-v1-abc"))
        #expect(OnboardingGate.keyIsCheckable("sk-or-v1-" + String(repeating: "a", count: 64)))
        #expect(!OnboardingGate.keyIsCheckable("sk-proj-" + String(repeating: "a", count: 64)))
    }

    /// The zip and its unpacked folder are both on disk for a moment: what GigaAM v3's install takes, and a quarter
    /// more, as ModelStore checks it.
    @Test func diskHeadroomIsTwentyFivePercent() throws {
        let needed = try #require(OnboardingGate.requiredDiskBytes(for: .gigaam))
        #expect(needed == Int64((Double(409_369_862 + 443_353_203) * 1.25).rounded(.up)))
        #expect(OnboardingGate.requiredDiskBytes(for: .parakeet) == nil, "nothing downloads it any more")
        #expect(OnboardingGate.requiredDiskBytes(for: .geminiFlash) == nil)
    }

    @Test func practiceReadinessOrder() {
        func eval(mic: PermissionState = .granted, ax: PermissionState = .granted, engine: EngineID = .gigaam,
                  local: LocalModelState = .ready, key: KeyStatus = .missing, stored: Bool = false) -> PracticeReadiness {
            PracticeReadiness.evaluate(microphone: mic, accessibility: ax, engine: engine, localState: local,
                                       keyStatus: key, hasStoredKey: stored)
        }
        #expect(eval(mic: .denied, ax: .denied, local: .notInstalled) == .needsMicrophone)
        #expect(eval(ax: .notDetermined) == .needsAccessibility)
        #expect(eval() == .ready)
        #expect(eval(local: .preparing(since: .distantPast)) == .warmingUp(.gigaam))
        #expect(eval(local: .installed) == .warmingUp(.gigaam))
        #expect(eval(local: .downloading(DownloadProgress(fraction: 0.62))) == .downloading(.gigaam, 0.62))
        #expect(eval(local: .failed("x")) == .notDownloaded(.gigaam))
        #expect(eval(engine: .geminiFlash, key: .missing) == .needsKey(.geminiFlash))
        #expect(eval(engine: .geminiFlash, key: .valid(KeyInfo()), stored: true) == .ready)
        #expect(eval(local: .downloading(DownloadProgress(fraction: 0.1))).allowsPractice == false)
        #expect(eval(local: .installed).allowsPractice)
    }

    @Test func illustratedKeysFollowBindings() {
        #expect(IllustratedKey.keys(for: .fn) == [.fn])
        #expect(IllustratedKey.keys(for: .fnSpace) == [.fn, .space])
        #expect(IllustratedKey.keys(for: .escape) == [.escape])
        #expect(IllustratedKey.keys(for: .rightOption) == [.option])
        // V isn't on the drawing, so the chord can't be shown as held.
        #expect(IllustratedKey.keys(for: .commandFnV).isEmpty)
        #expect(IllustratedKey.keys(for: nil).isEmpty)
    }

    @Test func practiceStatMath() {
        let stat = PracticeStat(words: 38, seconds: 11)
        #expect(stat.wordsPerMinute == 207)
        #expect(stat.isMeaningful)
        #expect(!PracticeStat(words: 2, seconds: 3).isMeaningful)
        #expect(!PracticeStat(words: 10, seconds: 0.5).isMeaningful)
    }
}

// MARK: - Model behavior

@MainActor
@Suite struct OnboardingModelTests {
    private func makeModel(step: Int = 0, _ configure: (inout OnboardingContext) -> Void = { _ in }) -> OnboardingModel {
        let env = AppEnvironment.preview()
        env.settings.onboardingCompleted = false
        env.settings.onboardingStep = step
        var ctx = OnboardingContext(env: env)
        configure(&ctx)
        return OnboardingModel(context: ctx)
    }

    /// The More step's scenes go by one after another, back to the first; a clicked row stays on the stage.
    @Test func theMoreStepGoesByUntilARowIsClicked() {
        let model = makeModel(step: OnboardingStep.more.rawValue)
        #expect(model.step == .more && model.canContinue && model.primaryTitle == "Continue")
        var seen = [model.moreFeature]
        for _ in 1..<MoreFeature.allCases.count {
            model.showNextMore()
            seen.append(model.moreFeature)
        }
        #expect(seen == MoreFeature.allCases)
        model.showNextMore()
        #expect(model.moreFeature == .polish)
        model.pickMore(.readAloud)
        model.showNextMore()
        #expect(model.moreFeature == .readAloud)
        for feature in MoreFeature.allCases { #expect(model.ctx.settings.shortcuts[feature.action] != nil) }
    }

    @Test func resumesAtTheSavedStepAndPersistsNavigation() {
        let model = makeModel(step: 2)
        #expect(model.step == .model)
        model.goNext()
        #expect(model.step == .tryIt)
        #expect(model.ctx.settings.onboardingStep == 3)
        #expect(model.movingForward)
        model.goNext()
        #expect(model.step == .more)
        #expect(model.ctx.settings.onboardingStep == 4)
        model.goNext()
        #expect(model.step == .calls)
        #expect(model.ctx.settings.onboardingStep == 5)
        model.goNext()
        #expect(model.step == .done)
        #expect(model.ctx.settings.onboardingStep == 6)
        model.goBack()
        model.goBack()
        model.goBack()
        model.goBack()
        #expect(model.step == .model)
        #expect(!model.movingForward)
        #expect(model.ctx.settings.onboardingStep == 2)
    }

    /// Someone who quit a six-step build on Shortcuts or Try it comes back to the merged step, once.
    @Test(arguments: [(3, OnboardingStep.tryIt), (4, .tryIt), (5, .more), (2, .model)])
    func resumesSixStepProgressSavedByAnOlderBuild(_ old: Int, _ expected: OnboardingStep) throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defaults.set(old, forKey: SettingsKey.onboardingStep.defaultsKey)

        let settings = AppSettings(defaults: defaults)
        #expect(settings.onboardingStep == expected.rawValue)
        #expect(defaults.object(forKey: SettingsKey.onboardingStep.defaultsKey) == nil, "the six-step value is moved, not kept")
        #expect(defaults.integer(forKey: SettingsKey.onboardingResumeStep.defaultsKey) == expected.rawValue)
        let model = makeModel { ctx in ctx.settings = settings }
        #expect(model.step == expected)

        // Five-step values saved from now on are read as they are, never migrated again.
        settings.onboardingStep = OnboardingStep.done.rawValue
        #expect(AppSettings(defaults: defaults).onboardingStep == OnboardingStep.done.rawValue)
    }

    @Test func hubPracticeLinkOpensTheMergedStep() {
        let model = makeModel(step: 0)
        model.externalStepChanged(OnboardingStepIndex.tryIt)
        #expect(model.step == .tryIt)
    }

    @Test func primaryActionRespectsTheGate() {
        let model = makeModel(step: 1) { ctx in ctx.permissions = .preview(mic: .granted, ax: .notDetermined) }
        #expect(!model.canContinue)
        model.primaryAction()
        #expect(model.step == .permissions)
        #expect(model.canSkipAccessibility)
        model.skipAccessibility()
        #expect(model.skipAccessibilityArmed)
        #expect(model.step == .permissions)
        model.skipAccessibility()
        #expect(model.step == .model)
    }

    @Test func modelStepBlocksUntilSomethingIsUsable() {
        let model = makeModel(step: 2) { ctx in
            ctx.models = .preview(states: [.gigaam: .notInstalled])
            ctx.account = .preview(status: .missing)
        }
        #expect(!model.canContinue)
        model.select(.geminiFlash)
        #expect(!model.canContinue, "Gemini isn't picked here")
    }

    /// Someone who came for Gemini needs no download for Russian: the step can be skipped while nothing's usable, and
    /// the practice offers the download again.
    @Test func modelStepCanBeSkippedUntilItsReady() {
        let model = makeModel(step: 2) { ctx in
            ctx.models = .preview(states: [.gigaam: .notInstalled])
            ctx.account = .preview(status: .missing)
        }
        #expect(model.canSkipModel)
        model.skipModel()
        #expect(model.step == .tryIt && !model.canSkipModel)
        #expect(model.practiceReadiness == .notDownloaded(.gigaam))

        let ready = makeModel(step: 2) { ctx in ctx.models = .preview(states: [.gigaam: .ready]) }
        #expect(!ready.canSkipModel, "Continue is there")
        ready.skipModel()
        #expect(ready.step == .model)
    }

    /// Onboarding replayed with a Gemini main model: its key is what the step needs.
    @Test func aGeminiMainModelNeedsItsKey() {
        let missing = makeModel(step: 2) { ctx in
            ctx.models = .preview(states: [.gigaam: .notInstalled])
            ctx.account = .preview(status: .missing)
            ctx.settings.lineup.main = .gemini
        }
        #expect(missing.gateInputs.engine == .geminiFlash)
        #expect(missing.showsKeyField)
        #expect(!missing.canContinue)

        let connected = makeModel(step: 2) { ctx in
            ctx.models = .preview(states: [.gigaam: .notInstalled])
            ctx.account = .preview(status: .valid(KeyInfo(limitRemaining: 4.2)))
            ctx.settings.lineup.main = .gemini
        }
        #expect(connected.canContinue)
        #expect(!connected.showsKeyField)
        connected.replaceKey()
        #expect(connected.showsKeyField)
    }

    @Test func keyFormatErrorShowsOnSubmit() {
        let model = makeModel(step: 2)
        model.updateKeyDraft("sk-proj-abcdef")
        model.submitKeyDraft()
        #expect(model.keyFormatError != nil)
        model.updateKeyDraft("sk-or-v1-")
        #expect(model.keyFormatError == nil)
    }

    @Test func diskCheckBlocksTheDownload() {
        let model = makeModel(step: 2) { ctx in ctx.models = .preview(states: [.gigaam: .notInstalled]) }
        model.stageDisk(free: 100_000_000)
        #expect(!model.hasEnoughDisk(for: .gigaam))
        model.download(.gigaam)
        #expect(!model.celebrateReady.contains(.gigaam))
        model.stageDisk(free: 10_000_000_000)
        model.download(.gigaam)
        #expect(model.celebrateReady.contains(.gigaam))
    }

    /// The model step's Download fetches GigaAM v3, the one model on this Mac, as Models' would: it lands, and loads
    /// for the first dictation, the main model on a fresh install.
    @Test func theModelStepDownloadsGigaAMv3() async throws {
        let fake = FakeEngine(.gigaam, installed: false)
        let model = makeModel(step: 2) { ctx in
            ctx.models = ModelStore(paths: .temporary(), settings: ctx.settings, engines: [.gigaam(.v3): fake],
                                    gate: InferenceGate(), freeDiskBytes: { 50_000_000_000 })
        }
        model.stageDisk(free: 10_000_000_000)
        #expect(model.selectedEngine == .gigaam && model.ctx.settings.lineup.main == .gigaam)
        #expect(model.ctx.models.state(of: .gigaam) == .notInstalled)
        model.download(model.selectedEngine)
        #expect(model.celebrateReady.contains(.gigaam))
        await waitForObserved { model.ctx.models.state(of: .gigaam) == .ready }
        #expect(fake.isInstalled())
        #expect(await fake.isLoaded)
        #expect(EngineID.gigaam.approxDownloadBytes == 409_369_862, "the card's Downloads once · 409 MB")
    }

    @Test func holdingFnLightsTheKeysWithoutTickingALesson() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        #expect(model.isHoldingPushToTalk)
        #expect(model.livePhase == .listening)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.8))
        #expect(model.heldPushToTalk)
        #expect(!model.triedHandsFree)
        #expect(model.livePhase == .rest)
        #expect(model.completedLessons.isEmpty, "with a model ready, only words in the chat count")
    }

    @Test func keysTickTheLessonsWhileTheModelDownloads() {
        let model = makeModel(step: 3) { ctx in
            ctx.models = .preview(states: [.gigaam: .downloading(DownloadProgress(fraction: 0.4))])
        }
        #expect(model.lessonsFollowKeys)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.8))
        #expect(model.completedLessons == [.pushToTalk])
        #expect(model.currentLesson == .handsFree)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(2))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(2.1))
        #expect(model.completedLessons == [.pushToTalk, .handsFree])
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true), now: t0.addingTimeInterval(2.5))
        #expect(model.currentLesson == nil)
        #expect(model.primaryTitle == "Continue")
    }

    @Test func keysOutsideThePracticeStepOnlyLightUp() {
        let model = makeModel(step: 1)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true))
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true))
        #expect(model.pressedKeys == [.fn, .escape])
        #expect(model.completedLessons.isEmpty)
        #expect(!model.handsFreeLatched)
    }

    @Test func fnSpaceLatchesAndFnFinishes() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(0.1))
        #expect(model.triedHandsFree)
        #expect(model.handsFreeLatched)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(0.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.25))
        #expect(model.handsFreeLatched)
        #expect(model.livePhase == .locked)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(3))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(3.1))
        #expect(!model.handsFreeLatched)
    }

    /// fn+Space only starts hands-free: pressed again it stays latched through fn's release, as the real pill does.
    @Test func fnSpaceAgainKeepsHandsFreeLatched() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(0.1))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(0.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.25))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(3))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(3.1))
        #expect(model.handsFreeLatched)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(3.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(3.25))
        #expect(model.handsFreeLatched)
        #expect(model.livePhase == .locked)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(6))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(6.1))
        #expect(!model.handsFreeLatched)
    }

    /// Space held before fn is no chord for the router (Space reaches the app, fn is a push-to-talk press): a lone fn
    /// press, which finishes hands-free, and from rest a hold.
    @Test func spaceBeforeFnIsAPushToTalkPress() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(0.1))
        #expect(!model.handsFreeLatched)
        #expect(model.livePhase == .listening)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(0.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.25))
        #expect(!model.triedHandsFree)

        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(2))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(2.1))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(2.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(2.25))
        #expect(model.handsFreeLatched)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(5))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(5.1))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(5.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(5.25))
        #expect(!model.handsFreeLatched)
    }

    /// Esc cancels hands-free: the stage leaves it with no real dictation to end (Accessibility skipped).
    @Test func escEndsHandsFree() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .space, isDown: true), now: t0.addingTimeInterval(0.1))
        model.handleRawKey(RawKeyEvent(key: .space, isDown: false), now: t0.addingTimeInterval(0.2))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.25))
        #expect(model.livePhase == .locked)
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true), now: t0.addingTimeInterval(1))
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: false), now: t0.addingTimeInterval(1.1))
        #expect(!model.handsFreeLatched)
        #expect(model.livePhase == .rest)
    }

    /// fn pressed twice quickly is two taps: hands-free starts only with fn Space.
    @Test func aDoublePressDoesNotLatchHandsFree() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.12))
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(0.3))
        #expect(!model.handsFreeLatched)
        #expect(!model.triedHandsFree)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: false), now: t0.addingTimeInterval(0.4))
    }

    @Test func repeatedKeyDownsAreIgnored() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0)
        model.handleRawKey(RawKeyEvent(key: .fn, isDown: true), now: t0.addingTimeInterval(0.2))
        model.handleRawKey(RawKeyEvent(key: .other(12), isDown: true), now: t0.addingTimeInterval(0.3))
        #expect(model.pressedKeys == [.fn])
    }

    @Test func dictatedTextSendsAndCompletesTheFirstLesson() {
        let model = makeModel(step: 3)
        let t0 = Date()
        model.pillPhaseChanged(from: .hidden, to: .listening, now: t0)
        model.pillPhaseChanged(from: .listening, to: .processing, now: t0.addingTimeInterval(4))
        model.updateDraft("Heading to the gym at four, then dinner.", now: t0.addingTimeInterval(4.6))
        #expect(model.draft.isEmpty)
        #expect(model.completedLessons == [.pushToTalk])
        #expect(model.messages.map(\.sender) == [.alex, .me, .alex])
        #expect(model.practiceStat == PracticeStat(words: 8, seconds: 4))
        #expect(model.currentLesson == .handsFree)
        #expect(model.primaryTitle == "Continue")
    }

    /// Pretends the pipeline recorded (hands-free or held) and pasted `text` into the practice field.
    private func dictate(_ text: String, handsFree: Bool, into model: OnboardingModel, at t0: Date) {
        model.pillPhaseChanged(from: .hidden, to: handsFree ? .locked : .listening, now: t0)
        model.pillPhaseChanged(from: handsFree ? .locked : .listening, to: .processing, now: t0.addingTimeInterval(4))
        model.updateDraft(text, now: t0.addingTimeInterval(4.6))
        model.pillPhaseChanged(from: .processing, to: .hidden, now: t0.addingTimeInterval(5))
    }

    @Test func eachLessonTicksForTheWayItWasDictated() {
        let model = makeModel(step: 3)
        let t0 = Date()
        dictate("Heading to the gym at four, then dinner.", handsFree: false, into: model, at: t0)
        #expect(model.completedLessons == [.pushToTalk])

        // Holding the key again doesn't pass for hands-free: a hint says how.
        dictate("Probably the farmers market in the morning.", handsFree: false, into: model, at: t0.addingTimeInterval(10))
        #expect(model.completedLessons == [.pushToTalk])
        #expect(model.practiceHint == .tryHandsFree)
        #expect(model.currentLesson == .handsFree)

        dictate("And then a long lunch with Sam, if the weather holds.", handsFree: true, into: model, at: t0.addingTimeInterval(20))
        #expect(model.completedLessons == [.pushToTalk, .handsFree])
        #expect(model.practiceHint == nil)
        #expect(model.currentLesson == .cancel)
        #expect(model.messages.map(\.sender) == [.alex, .me, .alex, .me, .alex, .me, .alex])
    }

    @Test func aHoldThatGoesHandsFreeCountsAsHandsFree() {
        let model = makeModel(step: 3)
        let t0 = Date()
        // The pill starts held, then fn Space latches it.
        model.pillPhaseChanged(from: .hidden, to: .listening, now: t0)
        model.pillPhaseChanged(from: .listening, to: .locked, now: t0.addingTimeInterval(0.4))
        model.pillPhaseChanged(from: .locked, to: .processing, now: t0.addingTimeInterval(5))
        model.updateDraft("Long answer, spoken with my hands off the keyboard.", now: t0.addingTimeInterval(5.5))
        #expect(model.completedLessons == [.handsFree])
        #expect(model.currentLesson == .pushToTalk)
    }

    @Test func typedTextDoesNotCountAsDictation() {
        let model = makeModel(step: 3)
        model.updateDraft("h")
        model.updateDraft("hi")
        model.submitDraft()
        #expect(model.completedLessons.isEmpty)
        #expect(model.practiceHint == .typedInstead)
        #expect(model.messages.last?.sender == .me)
    }

    @Test func escWhileRecordingCompletesTheCancelLesson() {
        let model = makeModel(step: 3)
        model.pillPhaseChanged(from: .hidden, to: .listening)
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true))
        #expect(model.completedLessons.contains(.cancel))
        #expect(model.messages.last?.sender == .note)
        #expect(model.messages.last?.text == OnboardingModel.cancelNote)
    }

    /// Undo after a cancel picks the recording back up hands-free; what it then pastes is a hands-free answer.
    @Test func undoResumingHandsFreeFinishesTheHandsFreeLesson() {
        let model = makeModel(step: 3)
        let t0 = Date()
        dictate("Heading to the gym at four, then dinner.", handsFree: false, into: model, at: t0)
        model.pillPhaseChanged(from: .hidden, to: .listening, now: t0.addingTimeInterval(10))
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true), now: t0.addingTimeInterval(12))
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: false), now: t0.addingTimeInterval(12.1))
        model.pillPhaseChanged(from: .listening, to: .hidden, now: t0.addingTimeInterval(12.1))
        #expect(model.completedLessons == [.pushToTalk, .cancel])
        #expect(model.draft.isEmpty, "nothing pasted on cancel")

        model.pillPhaseChanged(from: .hidden, to: .locked, now: t0.addingTimeInterval(14))
        model.pillPhaseChanged(from: .locked, to: .processing, now: t0.addingTimeInterval(20))
        model.updateDraft("Actually, the plan is a long walk and then pizza.", now: t0.addingTimeInterval(20.5))
        #expect(model.completedLessons == [.pushToTalk, .handsFree, .cancel])
        #expect(model.currentLesson == nil)
    }

    /// Stands in for `DictationController.committedPillPhase` while the real pill shows a press that never commits.
    private final class DictationPhaseBox {
        var phase: PillPhase = .rest
    }

    /// fn down brings the pill up before the press commits, but that isn't a recording yet: a paste or an
    /// autocorrect then isn't taken for dictation.
    @Test func aTapThatShowsThePillIsNotARecording() {
        let committed = DictationPhaseBox()
        let model = makeModel(step: 3) { ctx in ctx.dictationPhase = { committed.phase } }
        model.ctx.pillModel.phase = .listening
        model.updateDraft("Sounds good", now: Date())
        #expect(!model.isSendingDictation)
        #expect(model.draft == "Sounds good")
        #expect(model.messages.map(\.sender) == [.alex])
        #expect(model.livePhase == .rest, "the stage follows what was committed (and the keys)")
    }

    /// Keys that only reach the event tap: the real pill stands in for a hold only while it really records, not
    /// while it shows a press that hasn't committed.
    @Test func theFallbackHoldCheckIgnoresAnUncommittedPress() async throws {
        let committed = DictationPhaseBox()
        let model = makeModel(step: 3) { ctx in
            ctx.dictationPhase = { committed.phase }
            ctx.isPreview = false
        }
        committed.phase = .listening
        model.pillPhaseChanged(from: .rest, to: .listening)
        // The pill still shows the press, but nothing records.
        model.ctx.pillModel.phase = .listening
        committed.phase = .rest
        model.pillPhaseChanged(from: .listening, to: .rest)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!model.heldPushToTalk)

        committed.phase = .listening
        model.pillPhaseChanged(from: .rest, to: .listening)
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.heldPushToTalk, "a real hold still counts")
    }

    @Test func escBeforeThePressCommitsDoesntCompleteTheCancelLesson() {
        let committed = DictationPhaseBox()
        let model = makeModel(step: 3) { ctx in ctx.dictationPhase = { committed.phase } }
        model.ctx.pillModel.phase = .listening
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true))
        #expect(!model.completedLessons.contains(.cancel), "nothing was recording")
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: false))

        committed.phase = .listening
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true))
        #expect(model.completedLessons.contains(.cancel))
    }

    @Test func escWhileIdleDoesNothing() {
        let model = makeModel(step: 3)
        model.handleRawKey(RawKeyEvent(key: .escape, isDown: true))
        #expect(model.completedLessons.isEmpty)
    }

    @Test func noSpeechShowsTheMicHint() {
        let model = makeModel(step: 3)
        model.pillPhaseChanged(from: .processing, to: .error)
        #expect(model.practiceHint == .noSpeech)
        model.pillPhaseChanged(from: .error, to: .listening)
        #expect(model.practiceHint == nil)
    }

    @Test func finishCompletesOnboardingAndAppliesPreferences() {
        let model = makeModel(step: OnboardingStep.done.rawValue)
        #expect(model.step == .done)
        #expect(model.openAtLogin)
        model.finish()
        #expect(model.ctx.settings.onboardingCompleted)
        #expect(model.ctx.settings.onboardingStep == 0)
    }

    @Test func fnCardAppearsOnlyWhenFnIsUsedAndBusy() {
        let model = makeModel(step: 1)
        model.fnKeyUsageOverride = .doNothing
        #expect(!model.showsFnKeyCard)
        model.fnKeyUsageOverride = .other("Emoji & Symbols")
        #expect(model.showsFnKeyCard)
        model.ctx.settings.shortcuts[.pushToTalk] = .rightOption
        model.ctx.settings.shortcuts[.handsFree] = .f13
        #expect(!model.showsFnKeyCard)
    }
}

// MARK: - Copy style

/// Visible copy uses the typographic apostrophe (’). A straight tick looks cheap next to the rest of the app,
/// most of all in the serif display titles.
@Suite struct CopyStyleTests {
    /// Sample dictation keeps the ASCII apostrophe the engines produce.
    private static let dictatedSamples: Set<String> = [
        "Let's push the review to Thursday and ship on Monday.",
        "Let's move the design review to Thursday afternoon so Maya can join, and I'll send the updated deck tonight. Also, can someone check whether the staging build picked up the new onboarding copy?",
        "Let's move the design review to Thursday afternoon so Maya can join.",
    ]

    /// Single-line string literals on one line of Swift, comments skipped.
    static func stringLiterals(in line: String) -> [String] {
        var literals: [String] = []
        var current = ""
        var inString = false
        var chars = Array(line)[...]
        while let c = chars.popFirst() {
            if inString {
                if c == "\\" {
                    current.append(c)
                    if let next = chars.popFirst() { current.append(next) }
                } else if c == "\"" {
                    inString = false
                    literals.append(current)
                } else {
                    current.append(c)
                }
            } else if c == "/", chars.first == "/" {
                break
            } else if c == "\"" {
                if chars.starts(with: "\"\"") { break }
                inString = true
                current = ""
            }
        }
        return literals
    }

    @Test func literalScannerSkipsCommentsAndEscapes() {
        #expect(Self.stringLiterals(in: #"Text("You’re set") // don't"#) == ["You’re set"])
        #expect(Self.stringLiterals(in: #"f("a \"b\" c", "it's")"#) == [#"a \"b\" c"#, "it's"])
    }

    @Test func uiCopyUsesTypographicApostrophes() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TranscribeThing")
        var offenders: [String] = []
        for folder in ["UI", "Pill"] {
            let dir = sources.appendingPathComponent(folder)
            let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
            #expect(!files.isEmpty, "No sources under \(dir.path)")
            for file in files {
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                for (index, line) in lines.enumerated() {
                    for literal in Self.stringLiterals(in: line)
                    where literal.contains("'") && !Self.dictatedSamples.contains(literal) {
                        offenders.append("\(file.lastPathComponent):\(index + 1): \(literal)")
                    }
                }
            }
        }
        #expect(offenders.isEmpty, "Use ’ instead of ' in: \(offenders.joined(separator: "\n"))")
    }
}

// MARK: - Switch model

@Suite struct OnboardingSwitchModelGateTests {
    private static func lineup(main: ModelChoice = .gigaam, on: [ModelChoice]) -> ModelLineup {
        var lineup = ModelLineup.default
        lineup.main = main
        for choice in ModelChoice.allCases { lineup.setSwitchable(choice, on.contains(choice)) }
        return lineup
    }

    @Test func theLessonNeedsAStepAndAWorkingKeyForIt() {
        let valid = KeyStatus.valid(KeyInfo(limitRemaining: 3))
        func usable(_ lineup: ModelLineup, _ key: KeyStatus) -> Bool {
            OnboardingGate.switchModelUsable(lineup: lineup, keyStatus: key, hasStoredKey: true)
        }
        #expect(usable(Self.lineup(on: [.gemini]), valid))
        #expect(!usable(Self.lineup(on: []), valid), "nothing to step to")
        #expect(!usable(Self.lineup(on: [.gemini]), .missing))
        #expect(!usable(Self.lineup(on: [.gemini]), .invalid("401")))
        #expect(usable(Self.lineup(on: [.gemini]), .offline))
        #expect(usable(Self.lineup(main: .gemini, on: [.gigaam]), .missing), "GigaAM on this Mac needs no key")
    }

    @Test func noteNamesTheActualSwitchModelBinding() {
        func note(_ binding: Shortcut?, _ lineup: ModelLineup) -> String {
            OnboardingGate.lineupNote(binding: binding, lineup: lineup)
        }
        let fnTab = note(.fnTab, Self.lineup(on: [.gemini]))
        #expect(fnTab.contains(Shortcut.fnTab.compactDescription.replacingOccurrences(of: " ", with: "\u{00A0}")))
        let custom = note(.rightCommand, Self.lineup(on: [.gemini]))
        #expect(custom.contains(Shortcut.rightCommand.compactDescription.replacingOccurrences(of: " ", with: "\u{00A0}")))
        #expect(!custom.contains("fn"))
        #expect(note(nil, Self.lineup(on: [.gemini])).contains("Settings"))
        #expect(note(.fnTab, Self.lineup(on: [])).contains("Settings"))
        #expect(!note(.fnTab, Self.lineup(on: [.gemini])).contains("cleaned up"))
    }

    @Test func theDefaultNoteNamesGemini() {
        #expect(OnboardingGate.lineupNote(binding: .fnTab, lineup: .default)
            == "For punctuation, English or a long talk where every word counts, press fn\u{00A0}⇥ while dictating "
                + "to use Gemini 3.8 Flash. Add its OpenRouter key later in API Keys.")
    }

    @Test func theNoteNamesAMainModelOtherThanGigaAM() {
        #expect(OnboardingGate.lineupNote(binding: .fnTab, lineup: Self.lineup(main: .gemini, on: [.gigaam]))
            == "Your dictations start on Gemini 3.8 Flash, your main model. Change it anytime in Models.")
        #expect(OnboardingGate.lineupNote(binding: nil, lineup: Self.lineup(main: .gemini, on: []))
            == "Your dictations start on Gemini 3.8 Flash, your main model. Change it anytime in Models.")
    }
}

@MainActor
@Suite struct OnboardingSwitchModelTests {
    private func makeModel(_ configure: (inout OnboardingContext) -> Void = { _ in }) -> OnboardingModel {
        let env = AppEnvironment.preview()
        env.settings.onboardingCompleted = false
        env.settings.onboardingStep = OnboardingStep.model.rawValue
        var ctx = OnboardingContext(env: env)
        configure(&ctx)
        return OnboardingModel(context: ctx)
    }

    @Test func theModelStepIsGigaAMv3OnThisMac() {
        let model = makeModel()
        for engine in EngineID.allCases {
            model.select(engine)
            #expect(model.selectedEngine == .gigaam, "\(engine) isn’t picked here")
        }
        #expect(model.ctx.settings.lineup.main == .gigaam)
    }

    /// The line under the card names the model Switch model steps to.
    @Test func theLineupNoteNamesTheNextModel() {
        var lineup = ModelLineup.default
        #expect(OnboardingGate.lineupNote(binding: .fnTab, lineup: lineup).contains("to use Gemini 3.8 Flash"))
        lineup.main = .gemini
        #expect(OnboardingGate.lineupNote(binding: .fnTab, lineup: lineup)
            .hasPrefix("Your dictations start on Gemini 3.8 Flash, your main model."))
    }

    @Test func switchModelLessonShowsOnlyWhenAStepWouldAnswer() {
        #expect(makeModel().showsSwitchModelLesson, "the preview key is valid")
        #expect(!makeModel { ctx in ctx.account = .preview(status: .missing) }.showsSwitchModelLesson)
        #expect(!makeModel { ctx in ctx.settings.lineup.setSwitchable(.gemini, false) }.showsSwitchModelLesson,
                "nothing to step to")
    }

    /// The practice step's checks follow the main model: Gemini needs the key, GigaAM on this Mac doesn't.
    @Test func theGateFollowsTheMainEngine() {
        let gigaam = makeModel { ctx in ctx.account = .preview(status: .missing) }
        #expect(gigaam.gateInputs.engine == .gigaam)
        let gemini = makeModel { ctx in
            ctx.account = .preview(status: .missing)
            ctx.settings.lineup.main = .gemini
        }
        #expect(gemini.gateInputs.engine == .geminiFlash)
        #expect(gemini.practiceReadiness != .ready)
    }
}
