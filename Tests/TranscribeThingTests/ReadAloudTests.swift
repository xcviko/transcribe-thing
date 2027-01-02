import Carbon.HIToolbox
import Foundation
import Testing
@testable import TranscribeThing

/// Read Aloud (fn S): the text cut into parts for Fish Audio, the speed steps, what Fish Audio's answers mean, and the
/// key that starts it.
@Suite struct ReadAloudTextTests {
    /// The first part is short so the voice starts soon; each part ends where a sentence does, and nothing is lost.
    @Test func partsEndAtSentencesAndKeepEverything() {
        let sentence = "Это предложение для проверки того, как текст режется на части. "
        let text = String(repeating: sentence, count: 40).trimmingCharacters(in: .whitespaces)
        let parts = ReadAloudText.parts(text)
        #expect(parts.count > 2)
        #expect(parts[0].count <= ReadAloudText.firstPartLimit)
        #expect(parts.dropFirst().allSatisfy { $0.count <= ReadAloudText.partLimit })
        #expect(parts.allSatisfy { $0.hasSuffix(".") })
        #expect(parts.joined(separator: " ") == text)
    }

    @Test func aShortTextIsOnePart() {
        #expect(ReadAloudText.parts("Привет.") == ["Привет."])
        #expect(ReadAloudText.parts("   ").isEmpty)
    }

    /// A text with no sentence end still breaks between words, never inside one.
    @Test func aRunOnTextBreaksBetweenWords() {
        let text = Array(repeating: "слово", count: 200).joined(separator: " ")
        let parts = ReadAloudText.parts(text)
        #expect(parts.allSatisfy { !$0.hasPrefix("ово") && $0.split(separator: " ").allSatisfy { $0 == "слово" } })
        #expect(parts.joined(separator: " ") == text)
    }

    /// Markdown's marks, links' addresses and code aren't read out.
    @Test func cleaningLeavesWhatAVoiceShouldSay() {
        let text = """
        # Заголовок
        - **Жирный** пункт со [ссылкой](https://example.com)
        > цитата и `код`
        ```
        let x = 1
        ```
        Голый адрес https://example.com/path тоже уходит.
        """
        let cleaned = ReadAloudText.cleaned(text)
        #expect(cleaned == "Заголовок Жирный пункт со ссылкой цитата и код Голый адрес тоже уходит.")
    }

    @Test func paragraphsStayApart() {
        #expect(ReadAloudText.cleaned("Первый\nабзац.\n\nВторой.") == "Первый абзац.\n\nВторой.")
    }

    /// The player's button goes 1× → 1.25× … 2× → 1×; a speed from the slider steps to the next one up.
    @Test func speedSteps() {
        #expect(ReadAloudSpeed.next(after: 1) == 1.25)
        #expect(ReadAloudSpeed.next(after: 2) == 1)
        #expect(ReadAloudSpeed.next(after: 0.8) == 1)
        #expect(ReadAloudSpeed.next(after: 1.3) == 1.5)
        #expect(ReadAloudSpeed.label(1) == "1×" && ReadAloudSpeed.label(1.25) == "1.25×"
                && ReadAloudSpeed.label(0.5) == "0.5×")
        #expect(ReadAloudSpeed.clamped(3) == 2 && ReadAloudSpeed.clamped(0.1) == 0.5
                && ReadAloudSpeed.clamped(1.333) == 1.35)
    }

    /// The bars are what has come, the whole width, however little: as more comes, the same voice takes fewer bars.
    @Test func barsSpanWhatCame() {
        let loudThenQuiet: [Float] = Array(repeating: 0.8, count: 50) + Array(repeating: 0, count: 50)
        let bars = ReadAloud.bars(levels: loudThenQuiet)
        #expect(bars.count == ReaderPillState.barCount)
        #expect(bars.prefix(ReaderPillState.barCount / 2).allSatisfy { $0 == 0.8 })
        #expect(bars.suffix(ReaderPillState.barCount / 2).allSatisfy { $0 < 0.2 })
        let early = ReadAloud.bars(levels: [0.6, 0.9, 0.7])
        #expect(early.count == ReaderPillState.barCount && early.allSatisfy { $0 >= 0.6 }, "three tenths, the whole width")
        #expect(ReadAloud.bars(levels: []).allSatisfy { $0 < 0.2 })
    }
}

@Suite struct FishAudioClientTests {
    /// The free model, PCM the player streams, and the voice picked: a request without the model header would go to
    /// the paid one.
    @Test func speechAsksForTheFreeModelsPCM() throws {
        #expect(FishAudioClient.model == "s3-pro-free")
        let body = FishAudioClient.speechBody(text: "Привет", voice: .male)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["text"] as? String == "Привет")
        #expect(json["reference_id"] as? String == ReadAloudVoice.male.referenceID)
        #expect(json["format"] as? String == "pcm" && json["sample_rate"] as? Int == 24_000)
    }

    @Test func keyInfoReadsScopesAndWhatsLeft() {
        let data = Data(#"{"key_type":"scoped","scopes":["tts:write"],"effective_scopes":["tts:write","models:read"],"spend_remaining_usd":"4.20"}"#.utf8)
        let info = FishAudioClient.keyInfo(from: data)
        #expect(info.canSpeak && info.spendRemaining == 4.2)
        let classic = FishAudioClient.keyInfo(from: Data(#"{"key_type":"classic","scopes":[]}"#.utf8))
        #expect(classic.canSpeak, "a classic key can do everything")
        let readOnly = FishAudioClient.keyInfo(from: Data(#"{"effective_scopes":["models:read"]}"#.utf8))
        #expect(!readOnly.canSpeak)
    }

    @Test func statusesSayWhatWentWrong() {
        #expect(FishAudioClient.error(status: 401, data: Data()) == .invalidKey)
        #expect(FishAudioClient.error(status: 402, data: Data()) == .noCredit)
        #expect(FishAudioClient.error(status: 429, data: Data()) == .rateLimited)
        #expect(FishAudioClient.error(status: 400, data: Data(#"{"message":"Reference not found","status":400}"#.utf8))
                == .server(status: 400, message: "Reference not found"))
        #expect(FishAudioAccount.status(for: FishAudioError.invalidKey) == .invalid)
        #expect(FishAudioAccount.status(for: FishAudioError.offline) == .offline)
        #expect(FishAudioAccount.mask("sk-fish-abcdefgh1234") == "sk-fish-••••1234")
    }

    /// Read Aloud's problems come up as cards; a missing or refused key leads to API Keys.
    @Test func problemsLeadToTheKey() {
        let noKey = ReadAloudNotice.notice(for: .noKey)
        #expect(noKey.actions.map(\.kind) == [.openHub(.apiKeys)])
        let refused = ReadAloudNotice.notice(for: .speech(.invalidKey))
        #expect(refused.actions.map(\.kind) == [.openHub(.apiKeys)])
        #expect(ReadAloudNotice.notice(for: .speech(.offline)).body == "No connection.")
    }
}

/// fn S is pressed off fn, as fn P is: during the hold. Esc stops a reading only while one is on.
@Suite struct ReadAloudRouterTests {
    @Test func fnSDuringTheHoldReadsAloud() {
        var router = HotkeyRouter()
        let config = HotkeyRouter.Config()
        let fnFlag = CGEventFlags.maskSecondaryFn.rawValue
        let down = router.handle(HotkeyInput(kind: .flagsChanged, keyCode: KeyCode.function, flags: fnFlag),
                                 config: config)
        #expect(down.events == [.pttDown])
        let s = router.handle(HotkeyInput(kind: .keyDown, keyCode: KeyCode.ansiS, flags: fnFlag), config: config)
        #expect(s.events == [.readAloud] && s.swallow)
        // Held: its repeats say nothing; let go, it's told, as a tap reads and a hold summarizes.
        let repeated = router.handle(HotkeyInput(kind: .keyDown, keyCode: KeyCode.ansiS, flags: fnFlag, isRepeat: true),
                                     config: config)
        #expect(repeated.events.isEmpty && repeated.swallow)
        let up = router.handle(HotkeyInput(kind: .keyUp, keyCode: KeyCode.ansiS, flags: fnFlag), config: config)
        #expect(up.events == [.readAloudUp] && up.swallow)
    }

    @Test func escStopsAReadingOnlyWhileItReads() {
        var router = HotkeyRouter()
        var config = HotkeyRouter.Config()
        let passed = router.handle(HotkeyInput(kind: .keyDown, keyCode: KeyCode.escape, flags: 0), config: config)
        #expect(passed.events.isEmpty && !passed.swallow)
        _ = router.handle(HotkeyInput(kind: .keyUp, keyCode: KeyCode.escape, flags: 0), config: config)
        config.readerStops = true
        let stop = router.handle(HotkeyInput(kind: .keyDown, keyCode: KeyCode.escape, flags: 0), config: config)
        #expect(stop.events == [.readerStop] && stop.swallow)
    }

    /// An instruction that waits for its check is canceled by Esc, after a reading started meanwhile is stopped. A
    /// dictation on its way goes first, as ever.
    @Test func escStopsAReadingBeforeItCancelsAnInstructionThatWaits() {
        func esc(reads: Bool, onlyWaits: Bool) -> [HotkeyEvent] {
            var router = HotkeyRouter()
            var config = HotkeyRouter.Config()
            config.isBusy = true
            config.onlyWaits = onlyWaits
            config.readerStops = reads
            return router.handle(HotkeyInput(kind: .keyDown, keyCode: KeyCode.escape, flags: 0), config: config).events
        }
        #expect(esc(reads: true, onlyWaits: true) == [.readerStop])
        #expect(esc(reads: false, onlyWaits: true) == [.cancel])
        #expect(esc(reads: true, onlyWaits: false) == [.cancel])
    }
}

/// fn S in the app: the dictation fn started gives way, and what's selected is read.
@MainActor
@Suite(.serialized) struct ReadAloudControllerTests {
    typealias Switch = SwitchModelControllerTests

    static func make(selection: String?, key: String? = "sk-fish-test00000000")
        -> (SwitchModelControllerTests.Rig, ReadAloud) {
        let (rig, _) = Switch.make()
        rig.h.controller.start()
        rig.h.controller.selectionOverride = { selection }
        let account = FishAudioAccount(keyStore: .inMemory(key))
        let reader = ReadAloud(settings: rig.h.settings, account: account)
        // Nothing comes: the reading waits for its first words, with no network and no sound.
        reader.speechOverride = { _, _, _ in AsyncThrowingStream { _ in } }
        reader.onProblem = { [weak rig] problem in rig?.h.toasts.post(ReadAloudNotice.notice(for: problem)) }
        rig.h.controller.readAloud = reader
        return (rig, reader)
    }

    /// A tap: the player comes up holding while the key is down, nothing asked; let go, it reads.
    @Test func fnSReadsTheSelection() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { reader.isActive }
        #expect(reader.phase == .holding && reader.pill?.holdStartedAt != nil, "held: nothing asked yet")
        rig.h.controller.handle(.readAloudUp)
        #expect(reader.phase == .reading && reader.pill?.isSummary == false && reader.pill?.holdStartedAt == nil)
        #expect(rig.h.controller.machine.capture == .idle && rig.transcribed.isEmpty, "the dictation gave way")
        reader.stop()
        #expect(!reader.isActive && reader.pill == nil)
    }

    /// The white line starts only once fn S is down longer than a click, and is round as the summary is asked.
    @Test func theLineStartsAfterAClick() {
        #expect(ReadAloud.holdProgress(0) == nil && ReadAloud.holdProgress(ReadAloud.clickLimit - 0.01) == nil)
        #expect(ReadAloud.holdProgress(ReadAloud.clickLimit) == 0)
        let middle = (ReadAloud.clickLimit + ReadAloud.summaryHold) / 2
        #expect(abs((ReadAloud.holdProgress(middle) ?? 0) - 0.5) < 0.001)
        #expect(ReadAloud.holdProgress(ReadAloud.summaryHold) == 1 && ReadAloud.holdProgress(3) == 1)
    }

    /// Held through: a summary, asked only then; letting go after changes nothing.
    @Test func fnSHeldReadsASummary() async throws {
        let (rig, reader) = Self.make(selection: "Длинный текст, который надо пересказать.")
        var askedAt: [ContinuousClock.Instant] = []
        reader.summarize = { _, _, _, _ in askedAt.append(.now); try await Task.sleep(for: .seconds(30)); return "" }
        Switch.hold(rig)
        let pressed = ContinuousClock.now
        rig.h.controller.handle(.readAloud)
        try await waitUntil(timeout: .seconds(5)) { reader.phase == .summarizing && !askedAt.isEmpty }
        #expect(askedAt.count == 1)
        #expect(try #require(askedAt.first) - pressed >= .seconds(ReadAloud.summaryHold - 0.02), "not before the line is round")
        #expect(reader.pill?.isSummary == true && reader.pill?.holdStartedAt == nil)
        rig.h.controller.handle(.readAloudUp)
        #expect(reader.phase == .summarizing)
        reader.stop()
    }

    /// While the player waits for its voice, the dictation pill waits for it as for a dictation's text: processing, the
    /// white line round its own edge while fn S is held, then the summary's count while Gemini writes, the edge white
    /// all along, never the model's color. The player stays in it until the voice comes.
    @Test func theDictationPillWaitsForTheVoice() async throws {
        let (rig, reader) = Self.make(selection: "Длинный текст, который надо пересказать.")
        reader.onChange = { [weak rig, weak reader] in
            guard let rig, let reader else { return }
            rig.h.pill.reader = reader.pill
            rig.h.controller.readAloudChanged()
        }
        var stream: (@Sendable (ChatStreamProgress) -> Void)?
        reader.summarize = { _, _, _, progress in
            stream = progress
            try await Task.sleep(for: .seconds(30))
            return ""
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { reader.phase == .holding }
        #expect(rig.h.pill.phase == .processing && rig.h.pill.sessionModel == nil)
        if case .filling? = rig.h.pill.readerEdge {} else { Issue.record("the line runs round") }
        #expect(!rig.h.pill.showsReader, "no player before the voice")
        try await waitUntil(timeout: .seconds(2)) { reader.phase == .summarizing && stream != nil }
        #expect(rig.h.pill.readerEdge == .full && rig.h.pill.phase == .processing && rig.h.pill.sessionModel == nil)
        stream?(ChatStreamProgress(reasoningCharacters: 900))
        try await waitUntil { rig.h.pill.tokenCount?.phase == .thinking }
        stream?(ChatStreamProgress(reasoningCharacters: 900, outputCharacters: 300))
        try await waitUntil { rig.h.pill.tokenCount?.phase == .writing }
        #expect(rig.h.pill.readerEdge == .full)
        reader.stop()
        try await waitUntil { rig.h.pill.phase != .processing && rig.h.pill.tokenCount == nil }
        #expect(rig.h.pill.readerEdge == nil)
    }

    /// After a summary, the next fn S starts plain: the line runs round again, nothing looks asked yet, and a tap reads.
    /// The summary's mark used to stay on, and the edge was white all round at once.
    @Test func afterASummaryTheNextHoldStartsPlain() async throws {
        let (rig, reader) = Self.make(selection: "Длинный текст, который надо пересказать.")
        rig.h.controller.readAloud = reader
        reader.onChange = { [weak rig, weak reader] in
            guard let rig, let reader else { return }
            rig.h.pill.reader = reader.pill
            rig.h.controller.readAloudChanged()
        }
        reader.summarize = { _, _, _, _ in try await Task.sleep(for: .seconds(30)); return "" }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil(timeout: .seconds(5)) { reader.phase == .summarizing }
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        reader.stop()
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { reader.phase == .holding }
        #expect(reader.pill?.isSummary == false)
        if case .filling? = rig.h.pill.readerEdge {} else { Issue.record("the line runs round, not full at once") }
        rig.h.controller.handle(.readAloudUp)
        #expect(reader.phase == .reading && rig.h.pill.readerEdge == nil)
        reader.stop()
    }

    /// Before the voice has come, a tap calls it off: the summary's request stops too. A hold over a summary already on
    /// its way changes nothing.
    @Test func aTapCallsOffWhatHasntSpokenYet() async throws {
        let (rig, reader) = Self.make(selection: "Длинный текст, который надо пересказать.")
        var asked = 0, stopped = 0
        reader.summarize = { _, _, _, _ in
            asked += 1
            do { try await Task.sleep(for: .seconds(30)) } catch { stopped += 1; throw error }
            return ""
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil(timeout: .seconds(5)) { reader.phase == .summarizing && asked == 1 }
        rig.h.controller.handle(.readAloudUp)
        #expect(reader.phase == .summarizing, "letting the hold go isn't a tap")
        reader.beginHold(since: 0)
        reader.endHold(summary: true)
        #expect(reader.phase == .summarizing && asked == 1)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        #expect(!reader.isActive && reader.pill == nil)
        try await waitUntil { stopped == 1 }
        // The voice asked for and not here yet: the same.
        reader.speechOverride = { _, _, _ in AsyncThrowingStream { _ in } }
        reader.read("Прочитай меня вслух.", summary: false)
        #expect(reader.phase == .reading)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        #expect(!reader.isActive)
    }

    /// The wait in lines: still while fn S is held, read through for a text, folded into one for a summary, always inside
    /// the push-to-talk pill, and no jump from the held lines into either.
    @Test func theLinesSayWhatItWaitsFor() {
        #expect(ReaderWait(ReaderPillState()) == .text)
        #expect(ReaderWait(ReaderPillState(holdStartedAt: Date())) == .held)
        #expect(ReaderWait(ReaderPillState(isSummary: true, holdStartedAt: Date())) == .summary)
        let held = ReaderLines.strokes(.held, at: 0)
        #expect(held == ReaderLines.strokes(.held, at: 5) && held.count == 3)
        #expect(ReaderLines.strokes(.text, at: 0) == held && ReaderLines.strokes(.summary, at: 0) == held)
        for time in stride(from: 0.0, to: 5, by: 0.05) {
            for wait in [ReaderWait.held, .text, .summary] {
                for stroke in ReaderLines.strokes(wait, at: time) {
                    #expect(abs(stroke.x) <= 14.01 && stroke.x + stroke.width <= 14.01 && abs(stroke.y) <= 5.01)
                    #expect((0...1).contains(stroke.opacity))
                }
            }
        }
        let folded = ReaderLines.strokes(.summary, at: ReaderLines.foldingPeriod * 0.7).filter { $0.opacity > 0.01 }
        #expect(folded.count == 1 && folded.first?.y == 0, "one line is left")
        let read = ReaderLines.strokes(.text, at: ReaderLines.readingPeriod * 0.82).filter { $0.opacity > 0.9 }
        #expect(read.map(\.width) == ReaderLines.widths, "every line read")
    }

    /// The voice comes: the lines, however they stood, become one line along the player's bars, then nothing but the bars.
    @Test func theLinesBecomeTheBars() {
        for wait in [ReaderWait.text, .summary] {
            for time in stride(from: 0.0, to: 2.4, by: 0.3) {
                let lines = ReaderLines.strokes(wait, at: time)
                #expect(ReaderLines.handover(lines, progress: 0) == lines, "from where they stood")
                let halfway = ReaderLines.handover(lines, progress: 0.6).filter { $0.opacity > 0.01 }
                #expect(halfway.count == 1 && halfway.first?.y == 0 && (halfway.first?.width ?? 0) > 60)
                #expect(abs((halfway.first.map { $0.x + $0.width / 2 } ?? 9)) < 0.01, "in the middle")
                #expect(ReaderLines.handover(lines, progress: 1).allSatisfy { $0.opacity < 0.001 })
            }
        }
    }

    /// The pill that waited is gone as the player grows out of it, in the same turn; the next dictation has a pill of its
    /// own again. Switched to a summary, the player waits as it is, and the pill never takes over.
    @Test func theWaitingPillBecomesThePlayer() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        let pill = rig.h.pill
        rig.result = { _, _ in "words" }
        reader.onChange = { [weak rig, weak reader] in
            guard let rig, let reader else { return }
            rig.h.pill.reader = reader.pill
            rig.h.controller.readAloudChanged()
        }
        var speak: AsyncThrowingStream<Data, Error>.Continuation?
        reader.speechOverride = { _, _, _ in AsyncThrowingStream { speak = $0 } }
        reader.summarize = { _, _, _, _ in try await Task.sleep(for: .seconds(30)); return "" }
        reader.read("Прочитай меня вслух.", summary: false)
        try await waitUntil { speak != nil }
        #expect(pill.readerIsOnPill && pill.readerWait == .text && !pill.showsReader)
        speak?.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 60) * 2))
        try await waitUntil { pill.showsReader }
        #expect(pill.readerReplacesPill && pill.phase == .rest)

        reader.setSummary(true)
        #expect(reader.phase == .summarizing && pill.showsReader && !pill.readerIsOnPill && pill.phase == .rest)
        Switch.hold(rig)
        #expect(!pill.readerReplacesPill && pill.readerIsBehind)
        try await Switch.release(rig)
        try await waitUntil { pill.showsReader }
        #expect(!pill.readerReplacesPill, "the dictation's pill leaves as ever, under the player coming down")
        reader.stop()
    }

    /// Read to the end, the player stays: its time runs out and it goes, the pointer on it stops the time, and a dictation
    /// or a new reading takes its place.
    @Test func thePlayerStaysAfterTheEnd() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { $0.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 0.4) * 2)); $0.finish() }
        }
        func readThrough() async throws {
            reader.read("Прочитай меня вслух.", summary: false)
            try await waitUntil(timeout: .seconds(6)) { reader.phase == .ended }
        }
        reader.endedHold = 0.4
        try await readThrough()
        #expect(!reader.isActive && reader.isUp && reader.pill?.ended?.isRunning == true && reader.pill?.progress == 1)
        #expect(reader.pill?.isPlaying == false && reader.pill?.isLoading == false)
        try await waitUntil { !reader.isUp }
        #expect(reader.pill == nil)

        // Under the pointer it stays, however long.
        try await readThrough()
        reader.setPointerOver(true)
        #expect(reader.pill?.ended?.isRunning == false)
        try await Task.sleep(for: .milliseconds(600))
        #expect(reader.phase == .ended)
        // Played again, from the start.
        reader.togglePause()
        #expect(reader.phase == .reading && reader.pill?.ended == nil && reader.pill?.isPlaying == true)
        #expect((reader.pill?.progress ?? 1) < 0.9)
        try await waitUntil(timeout: .seconds(6)) { reader.phase == .ended }
        #expect(reader.pill?.ended?.isRunning == false, "the pointer is still on it")
        reader.setPointerOver(false)
        try await waitUntil(timeout: .seconds(4)) { !reader.isUp }

        // A dictation takes it away at once; so does Esc.
        reader.endedHold = 60
        try await readThrough()
        Switch.hold(rig)
        #expect(!reader.isUp && rig.h.pill.phase == .listening)
        rig.h.controller.handle(.cancel)
        try await readThrough()
        rig.h.controller.handle(.readerStop)
        #expect(!reader.isUp)
        // Dragged back from the end, it reads on.
        try await readThrough()
        reader.scrub(.begin(0.1))
        reader.scrub(.end)
        #expect(reader.phase == .reading && reader.pill?.isPlaying == true)
        reader.stop()
    }

    /// A dictation while a summary is on its way: it has the pill, and the reading waits behind it, small, until the
    /// pointer comes onto it. Its voice, come meanwhile, isn't heard by the mic: it starts once the recording is over.
    @Test func aDictationSendsTheReadingBehindIt() async throws {
        let (rig, reader) = Self.make(selection: "Длинный текст, который надо пересказать.")
        let pill = rig.h.pill
        rig.result = { _, _ in "words" }
        reader.onChange = { [weak rig, weak reader] in
            guard let rig, let reader else { return }
            rig.h.pill.reader = reader.pill
            rig.h.controller.readAloudChanged()
        }
        var finish: CheckedContinuation<String, Never>?
        reader.summarize = { _, _, _, _ in await withCheckedContinuation { finish = $0 } }
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { $0.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 60) * 2)) }
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil(timeout: .seconds(5)) { reader.phase == .summarizing && finish != nil }
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        #expect(pill.readerIsOnPill && !pill.readerIsBehind, "alone, it waits on the pill itself")

        Switch.hold(rig)
        #expect(pill.phase == .listening && pill.readerIsBehind && pill.isReaderCompact && pill.readerEdge == nil)
        #expect(reader.phase == .summarizing, "still on its way")
        pill.setPointerOverReader(true, button: nil)
        #expect(!pill.isReaderCompact)
        pill.setPointerOverReader(false, button: nil)
        finish?.resume(returning: "Короткий пересказ.")
        try await waitUntil { pill.reader?.isLoading == false }
        #expect(pill.reader?.isPlaying == false, "not into the open mic")
        #expect(pill.readerIsBehind)

        try await Switch.release(rig)
        #expect(reader.pill?.isPlaying == true, "the recording over, it reads")
        try await waitUntil { pill.showsReader && !pill.readerIsBehind }
        reader.stop()
        #expect(!pill.showsReaderPill)
    }

    /// Behind a dictation the pointer finds the small player where it's drawn, above the pill; grown, all of it and its
    /// buttons; with the pill free again, it's in the pill's place.
    @Test func thePointerFindsThePlayerWhereItStands() async throws {
        let model = PillModel(settings: .inMemory(), levelMeter: .preview(level: 0.5, animated: false))
        let regions = PillHitRegions()
        let canvas = PillCanvasMetrics.size
        let host = PillHostingView(rootView: PillCanvasView(model: model, toasts: ToastCenter(), regions: regions))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: canvas)
        let panel = PillPanel(size: canvas)
        panel.contentView = host
        panel.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        let pillMiddle = canvas.height - PillCanvasMetrics.pillBottomInset - PillMetrics.maxHeight / 2
        model.reader = ReaderPillState(isLoading: false)
        try await waitUntil { regions.reader.map { abs($0.midY - pillMiddle) < 2 } == true }
        #expect(model.showsReader && !model.isReaderCompact)

        model.phase = .listening
        #expect(model.readerIsBehind && model.isReaderCompact)
        let small = ReaderPillMetrics.compactSize.width * PillStackMetrics.compactScale + 2 * PillMetrics.hoverMargin
        try await waitUntil { regions.reader.map { $0.maxY < pillMiddle && abs($0.width - small) < 8 } == true }
        #expect(abs((regions.reader?.midX ?? 0) - canvas.width / 2) < 2)

        model.setPointerOverReader(true, button: nil)
        let whole = ReaderPillMetrics.width + 2 * PillMetrics.hoverMargin
        try await waitUntil { regions.reader.map { $0.maxY < pillMiddle && abs($0.width - whole) < 2 } == true }
        try await waitUntil { regions.readerButtons[.stop].map { $0.maxY < pillMiddle } == true }
        #expect(regions.readerTray != nil)

        model.phase = .rest
        try await waitUntil { regions.reader.map { abs($0.midY - pillMiddle) < 2 } == true }
    }

    /// Playing, it pauses for a dictation and goes on by itself after; paused by hand, it stays paused.
    @Test func aReadingGoesOnAfterADictation() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        rig.result = { _, _ in "words" }
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { $0.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 60) * 2)) }
        }
        reader.read("Прочитай меня вслух.", summary: false)
        try await waitUntil { reader.pill?.isLoading == false }
        Switch.hold(rig)
        #expect(reader.pill?.isPlaying == false)
        try await Switch.release(rig)
        #expect(reader.pill?.isPlaying == true)
        reader.togglePause()
        Switch.hold(rig)
        try await Switch.release(rig)
        #expect(reader.pill?.isPlaying == false)
        reader.stop()
    }

    /// Let go before the selection is known: a tap all the same, read as soon as it's there.
    @Test func aQuickTapReadsOnceTheSelectionIsKnown() async throws {
        let (rig, reader) = Self.make(selection: nil)
        rig.h.controller.selectionOverride = {
            try? await Task.sleep(for: .milliseconds(150))
            return "Прочитай меня вслух."
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        try await waitUntil { reader.isActive }
        #expect(reader.phase == .reading && reader.pill?.isSummary == false)
        reader.stop()
    }

    /// Nothing selected: the pill says so and the dictation goes on.
    @Test func nothingSelectedKeepsTheDictation() async throws {
        let (rig, reader) = Self.make(selection: nil)
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { rig.h.pill.keyHint != nil }
        #expect(rig.h.pill.keyHintSymbol == ShortcutAction.readAloud.symbolName)
        #expect(!reader.isActive && rig.h.controller.machine.isRecording)
    }

    /// Without a Fish Audio key: a card that leads to API Keys.
    @Test func noKeyLeadsToAPIKeys() async throws {
        let (rig, reader) = Self.make(selection: "Текст.", key: nil)
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { rig.notice(ReadAloudNotice.key) != nil }
        #expect(!reader.isActive)
        #expect(rig.notice(ReadAloudNotice.key)?.actions.first?.kind == .openHub(.apiKeys))
    }

    /// fn S tapped again while it reads: its press paused the reading, and the tap keeps it paused; once more, it goes
    /// on. Held through instead, it reads a summary.
    @Test func fnSAgainPausesAndGoesOn() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { stream in
                stream.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 60) * 2))
                stream.finish()
            }
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { reader.isActive }
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        try await waitUntil { reader.pill?.isLoading == false }
        #expect(reader.pill?.isPlaying == true)
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        #expect(reader.pill?.holdStartedAt != nil, "the line runs round while it's held")
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        try await waitUntil { reader.pill?.isPlaying == false }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        try await waitUntil { reader.pill?.isPlaying == true }
        reader.summarize = { _, _, _, _ in try await Task.sleep(for: .seconds(30)); return "" }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil(timeout: .seconds(2)) { reader.phase == .summarizing }
        rig.h.controller.handle(.readAloudUp)
        #expect(rig.transcribed.isEmpty)
        reader.stop()
    }

    /// fn S answers at once with the wooden bar, as the voice takes a few seconds to come; a summary, with the bar
    /// going up. Nothing else the player does sounds: the voice itself says it.
    @Test func fnSSoundsTheBar() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        var sounds: [SoundEffect] = []
        reader.onSound = { sounds.append($0) }
        reader.summarize = { _, _, _, _ in try await Task.sleep(for: .seconds(30)); return "" }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        try await waitUntil { reader.isActive }
        #expect(sounds.isEmpty, "held: nothing asked, nothing sounds")
        rig.h.controller.handle(.readAloudUp)
        #expect(sounds == [.readStart])
        reader.perform(.speed)
        reader.perform(.back)
        reader.perform(.summary)
        #expect(sounds == [.readStart], "the player's own button is silent")
        reader.perform(.summary)
        reader.setSummary(true)
        #expect(sounds == [.readStart, .readSummary], "fn S held isn't")
        reader.stop()
        #expect(sounds == [.readStart, .readSummary])
    }

    /// "Summary" comes up over the player as it turns to one, and goes by itself.
    @Test func theSummaryTitleGoesByItself() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { stream in
                stream.yield(Data(count: Int(ReadAloudPlayer.sampleRate * 30) * 2))
                stream.finish()
            }
        }
        reader.summarize = { _, _, _, _ in "<message>Коротко.</message>" }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        try await waitUntil { reader.pill?.isLoading == false }
        reader.perform(.summary)
        #expect(reader.pill?.isSummary == true && reader.pill?.titleIsUp == true)
        try await waitUntil(timeout: .seconds(6)) { reader.pill?.titleIsUp == false }
        #expect(reader.pill?.isSummary == true && reader.isActive)
        reader.stop()
    }

    /// Dragged along its bars, as a voice message in Telegram: the reading holds still (showing it'll go on), follows
    /// the pointer, and goes on from where it's let go. Paused, it stays paused.
    @Test func draggingAlongTheBarsMovesTheReading() async throws {
        let (rig, reader) = Self.make(selection: "Прочитай меня вслух.")
        let seconds = 4.0
        reader.speechOverride = { _, _, _ in
            AsyncThrowingStream { stream in
                stream.yield(Data(count: Int(ReadAloudPlayer.sampleRate * seconds) * 2))
                stream.finish()
            }
        }
        Switch.hold(rig)
        rig.h.controller.handle(.readAloud)
        rig.h.controller.handle(.readAloudUp)
        rig.h.controller.handle(.pttUp)
        try await waitUntil { reader.pill?.isLoading == false }
        reader.scrub(.begin(0.5))
        #expect(reader.pill?.isScrubbing == true && reader.pill?.isPlaying == true)
        #expect(abs((reader.pill?.progress ?? 0) - 0.5) < 0.05)
        reader.scrub(.move(0.25))
        #expect(abs((reader.pill?.progress ?? 0) - 0.25) < 0.05)
        reader.scrub(.end)
        #expect(reader.pill?.isScrubbing == false && reader.pill?.isPlaying == true, "let go: it goes on")
        reader.togglePause()
        reader.scrub(.begin(0.75))
        reader.scrub(.end)
        #expect(reader.pill?.isPlaying == false, "paused, it stays paused")
        #expect(abs((reader.pill?.progress ?? 0) - 0.75) < 0.05)
        reader.stop()
    }
}

/// The player on a real audio engine, with silence: it plays what streams in to the end, at its speed, and goes back.
@MainActor
@Suite(.serialized) struct ReadAloudPlayerTests {
    static func silence(seconds: Double) -> Data {
        Data(count: Int(ReadAloudPlayer.sampleRate * seconds) * 2)
    }

    @Test func playsWhatStreamsInToTheEnd() async throws {
        let player = ReadAloudPlayer()
        var ended = false
        player.onEnded = { ended = true }
        player.rate = 2
        player.play()
        // Not enough to start on: it waits for more.
        player.append(Self.silence(seconds: 0.2))
        try await Task.sleep(for: .milliseconds(150))
        #expect(player.position == 0)
        player.append(Self.silence(seconds: 0.8))
        player.finishInput()
        try await waitUntil(timeout: .seconds(4)) { ended }
        #expect(player.duration == 1)
        #expect(player.levels.count == 10)
        player.stop()
    }

    /// Put somewhere by hand, it goes on with what's there: the output is still up, and it doesn't wait for more to
    /// come, though the rest is still on its way.
    @Test func goesOnAtOnceAfterAPauseOrAMove() async throws {
        let player = ReadAloudPlayer()
        player.append(Self.silence(seconds: 40))
        player.play()
        try await waitUntil(timeout: .seconds(3)) { player.seconds > 0.2 }
        player.pause()
        #expect(player.engineStarted, "the output stays up through a pause")
        // Less than a preroll from the end of what has come.
        let near = player.samples.count - Int(0.4 * ReadAloudPlayer.sampleRate)
        for index in [Int(20 * ReadAloudPlayer.sampleRate), near] {
            player.seek(to: index)
            #expect(player.position == index)
            let start = ContinuousClock.now
            player.play()
            #expect(ContinuousClock.now - start < .milliseconds(100), "nothing holds the main thread up")
            try await waitUntil(timeout: .seconds(1)) { player.position > index }
            player.pause()
        }
        player.stop()
        #expect(!player.engineStarted)
    }

    /// Given to the output piece by piece, it reads across the pieces to the end.
    @Test func readsAcrossItsPieces() async throws {
        let player = ReadAloudPlayer()
        var ended = false
        player.onEnded = { ended = true }
        player.rate = 2
        player.append(Self.silence(seconds: 25))
        player.finishInput()
        player.seek(to: Int(8 * ReadAloudPlayer.sampleRate))
        player.play()
        try await waitUntil(timeout: .seconds(14)) { ended }
        #expect(player.position == player.samples.count)
        player.play()
        #expect(player.position < Int(ReadAloudPlayer.sampleRate), "played again, from the start")
        player.stop()
    }

    @Test func goesBackAndPauses() async throws {
        let player = ReadAloudPlayer()
        player.append(Self.silence(seconds: 3))
        player.play()
        try await waitUntil(timeout: .seconds(3)) { player.seconds > 0.5 }
        player.pause()
        let paused = player.position
        try await Task.sleep(for: .milliseconds(200))
        #expect(player.position == paused && !player.isPlaying)
        player.seek(to: player.position - Int(10 * ReadAloudPlayer.sampleRate))
        #expect(player.position == 0)
        player.truncate(at: Int(ReadAloudPlayer.sampleRate))
        #expect(player.duration == 1 && !player.inputFinished)
        player.stop()
    }
}
