import Foundation
import Observation

/// What the pill shows while Read Aloud reads (`PillModel.reader`): it takes the resting pill's place.
struct ReaderPillState: Equatable, Sendable {
    static let barCount = 25

    /// Reading a summary (fn S twice) rather than the text itself.
    var isSummary = false
    /// "Summary" is up over the player: for `ReadAloud.titleTime` after it starts reading one.
    var titleIsUp = true
    /// Gemini is writing the summary, or the first words haven't come yet.
    var isLoading = true
    /// It has spoken already, and waits again (switched to a summary): it stays the player it is meanwhile.
    var hadVoice = false
    /// It hasn't spoken yet: the pill itself waits for it, and grows into the player with the first sound.
    var waitsOnPill: Bool { isLoading && !hadVoice }
    var isPlaying = true
    /// The pointer is dragging along the bars: the reading holds still until it's let go.
    var isScrubbing = false
    /// fn S is held: since when. A white line runs round the player's edge for `ReadAloud.summaryHold`; let go before
    /// it's round, it reads, held till it is, it reads a summary.
    var holdStartedAt: Date?
    /// How much Gemini has thought or written of the summary: the dictation pill counts it while the player waits.
    var count: PillTokenCount?
    /// 0...1: how far it has read of what has come.
    var progress: Double = 0
    /// The bars' heights, 0...1, over what has come so far, the whole width: as more comes, the same voice takes
    /// fewer bars. No times: how long it lasts doesn't matter.
    var bars: [Float] = Array(repeating: 0.14, count: barCount)
    var speed: Double = 1
    /// Read to the end: the player stays for a while, to play it again, and this is how long it still does.
    var ended: ToastCountdown?
}

/// What the player's buttons do: Stop and Pause on the player, as hands-free's X and finish; the rest beside it.
enum ReaderCommand: String, CaseIterable, Sendable {
    case playPause, back, speed, summary, stop

    /// The buttons beside the player, while the pointer is on it.
    static let tray: [ReaderCommand] = [.back, .speed, .summary]

    var title: String {
        switch self {
        case .playPause: "Pause"
        case .back: "Back 10 Seconds"
        case .speed: "Speed"
        case .summary: "Summary"
        case .stop: "Stop"
        }
    }
}

/// The pointer on the player's bars: down, moved, let go. Where, as a fraction of the bars' width.
enum ReaderScrub: Equatable, Sendable {
    case begin(Double), move(Double), end
}

/// The summary read instead of the text (fn S held): written to be heard, not read. Numbers in words, since the voice
/// gets their Russian cases wrong, and no punctuation it would stumble over. The example does more than the rules: at
/// Helium's minimal effort they alone left it sounding like a document. Tuned by ear (Gemini 4 Neon listened to the
/// voice read nine texts); telling it to cut sentences shorter still made it choppy.
enum ReadAloudSummary {
    static let prompt = """
    I'll send you text between <transcript> and </transcript> tags: something I selected to listen to instead of reading. Tell me what it says, in the text's own language. A voice will read your words aloud and I'll hear them once, on the go, with nothing to look back at. So don't write a summary: write down what you'd say if you had read it and were telling me about it over the phone. Return it between <message> and </message> tags and nothing outside them.

    What to tell:
    - The main thing first. Then what follows from it, what was decided, what to do and by when, and why. A problem goes together with what's done about it.
    - Few things, said clearly. Leave out how it was checked, rare cases, when a meeting was, figures that change nothing. About a third of the text's length, at most 200 words.
    - Add nothing, and don't make it stronger or weaker than it is: what's only possible or planned stays so. If the text speaks to me, speak to me the same way and as informally: its "I" stays "I", its "you" stays "you".
    - If it asks me something, say what's behind it first and end with the question itself, short, one at a time.

    How to say it:
    - Short sentences, one thought in each, in words people talk with: who does what, not "was done". "So", "but", "because", not "moreover" or "in this case". In English, contractions.
    - Name a thing again when "it" could be two things. Say what something is before you say what happens to it.
    - Three names or items in a row at most. If there are more, say what they have in common and name the one or two that matter.
    - One figure in a sentence, two at most, rounded when the exact value doesn't matter, but not so far that a change looks smaller or bigger.
    - Every number, date, time, sum, percentage and unit in words, the way people say them.
    - Only periods, commas and question marks, and hyphens inside words spelled with one. No colons, semicolons, dashes, brackets, quotation marks, slashes or lists.
    - Names of products and people, and English terms inside another language, stay in their own spelling: don't translate or transliterate them. Cities and countries are said in the text's language.
    - What only the eye can use, such as code, file names, item numbers, links and symbols, you say in plain words or leave out.

    An example. The text:
    **Экспорт в PDF:** готово, стоит с 14:20.
    - **Скорость:** 40 страниц за 1,8 с вместо 11,4 с (-84%), замерял на 12 файлах.
    - **Шрифты:** Inter и PT Serif встраиваются, эмодзи пока ч/б - ограничение CoreText.
    - **Размер:** ~2,3 МБ (было 9 МБ); при >200 стр. режется на части по 100.
    Осталось: оглавление (1-2 дня) и колонтитулы. Делать оглавление сейчас или после релиза 15.03?

    What you'd say:
    <message>
    Экспорт в PDF готов и уже стоит. Он стал раз в шесть быстрее, сорок страниц теперь сохраняются меньше чем за две секунды. И сами файлы стали легче, чуть больше двух мегабайт вместо девяти. Шрифты встраиваются нормально, а вот эмодзи пока чёрно-белые, это ограничение CoreText. Ещё не хватает оглавления и колонтитулов. На оглавление уйдёт день или два. Делать его сейчас или уже после релиза пятнадцатого марта?
    </message>
    """
}

/// fn S: the selected text read aloud by a Fish Audio voice, or a Gemini summary of it (fn S held). The pill becomes
/// a player while it reads (`ReaderPillState`), with its buttons beside it on hover; fn S again pauses, or calls it off
/// before the voice has come; Esc stops.
@MainActor @Observable
final class ReadAloud {
    enum Phase: Equatable {
        /// fn S is down on the selected text: nothing is asked until it's let go or held through (`endHold`).
        case idle, holding, summarizing, reading
        /// Read to the end: the player stays up for `endedHold`, to play it again, go back or hear the summary.
        case ended
    }

    private(set) var phase: Phase = .idle
    /// What the pill shows; nil while nothing is read.
    private(set) var pill: ReaderPillState?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let account: FishAudioAccount
    @ObservationIgnored private let client: FishAudioClient
    /// Gemini's summary of a text, its stream's progress told as it goes.
    @ObservationIgnored var summarize: ((String, EngineID, ReasoningEffort,
                                         @escaping @Sendable (ChatStreamProgress) -> Void) async throws -> String)?
    /// How a model's stream reads as a count (`TokenEstimate`): learned from History.
    @ObservationIgnored var estimate: (@MainActor (EngineID) -> TokenEstimate)?
    /// A problem worth a card: no key, a key refused, no connection.
    @ObservationIgnored var onProblem: ((ReadAloudProblem) -> Void)?
    /// fn S's answer: the voice takes a few seconds to come (`SoundEffect.readStart`, `.readSummary`).
    @ObservationIgnored var onSound: ((SoundEffect) -> Void)?
    /// The pill changed (`pill`).
    @ObservationIgnored var onChange: (() -> Void)?
    /// Speech in place of Fish Audio's (tests): text, voice, key → PCM.
    @ObservationIgnored var speechOverride: ((String, ReadAloudVoice, String) -> AsyncThrowingStream<Data, Error>)?

    @ObservationIgnored private var player: ReadAloudPlayer?
    @ObservationIgnored private var original = ""
    @ObservationIgnored private var summaryText: String?
    @ObservationIgnored private var parts: [String] = []
    @ObservationIgnored private var voice: ReadAloudVoice = .female
    @ObservationIgnored private var isSummary = false
    /// Since when the player has been up with a summary (`ReaderPillState.titleIsUp`), as the system's uptime.
    @ObservationIgnored private var titleSince: TimeInterval?
    /// Some of its voice has come since it started (`ReaderPillState.hadVoice`).
    @ObservationIgnored private var hadVoice = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// The summary's count so far, while Gemini writes it.
    @ObservationIgnored private var summaryCount: PillTokenCount?
    /// fn S is down (`hold`, `beginHold`): since when, as the system's uptime.
    @ObservationIgnored private var holdStartedAt: TimeInterval?
    /// The selected text, while fn S is held before anything is read.
    @ObservationIgnored private var heldText = ""
    /// Paused because a dictation started over it: fn S's own press does that, so its toggle goes by how it was.
    @ObservationIgnored private var pausedForDictation = false
    /// The mic is open for a dictation (`pauseForDictation`, `dictationEnded`).
    @ObservationIgnored private var isDictating = false
    /// The pointer is dragging along the bars (`scrub`), and whether it was playing when it went down.
    @ObservationIgnored private var scrubbing = false
    @ObservationIgnored private var playsAfterScrub = false

    init(settings: AppSettings, account: FishAudioAccount, client: FishAudioClient = FishAudioClient()) {
        self.settings = settings
        self.account = account
        self.client = client
    }

    /// Something is read, or on its way to be. One read to the end isn't: the next fn S reads what's selected then.
    var isActive: Bool { phase != .idle && phase != .ended }

    /// The player (or the pill waiting for it) is up: Esc takes it away.
    var isUp: Bool { phase != .idle }

    /// How long the player stays once it has read to the end; the pointer on it stops the time.
    @ObservationIgnored var endedHold: TimeInterval = 10
    @ObservationIgnored private var ended: ToastCountdown?
    @ObservationIgnored private var leaving: Task<Void, Never>?
    @ObservationIgnored private var isPointerOver = false

    /// Something is asked and none of its voice has come yet: the summary is being written, or the first sound is on its
    /// way.
    private var isWaiting: Bool {
        phase == .summarizing || phase == .reading && player?.levels.isEmpty != false
    }

    /// fn S is down and the player waits for it: let go, or held through (`endHold`).
    var isHolding: Bool { holdStartedAt != nil }

    /// How long "Summary" stays over the player. After that its button, white while it's on, says so.
    static let titleTime: TimeInterval = 2

    /// How long fn S is held for a summary: let go sooner, it's a tap.
    static let summaryHold: TimeInterval = 0.5

    /// How long fn S is down before it starts to look held: a click is over by then, so the white line round the edge
    /// doesn't start on one (`holdProgress`).
    static let clickLimit: TimeInterval = 0.3

    /// How far round the edge the white line is `held` seconds into a hold: nil within `clickLimit` (no line yet), then
    /// 0 to 1 at `summaryHold`.
    static func holdProgress(_ held: TimeInterval) -> Double? {
        guard held >= clickLimit else { return nil }
        return min(1, (held - clickLimit) / (summaryHold - clickLimit))
    }

    // MARK: Starting

    /// fn S tapped while it reads (its press started a dictation, which paused it: `pauseForDictation`): it pauses or
    /// goes on, by how it was when fn went down.
    func pressedAgain() {
        guard isActive else { return }
        let wasPlaying = pausedForDictation
        pausedForDictation = false
        if wasPlaying {
            // fn's own press paused it already.
            publish()
        } else if let player, phase == .reading, !player.isPlaying {
            player.play()
            publish()
        }
    }

    /// fn S down on the selected `text` (since `since`, the system's uptime): the player comes up, a white line running
    /// round its edge, and nothing is asked yet. Let go before `summaryHold`, it's read; held through, summarized
    /// (`endHold`).
    func hold(_ text: String, since: TimeInterval) {
        stop()
        guard account.apiKey() != nil else {
            onProblem?(.noKey)
            return
        }
        guard !ReadAloudText.cleaned(text).isEmpty else { return }
        heldText = text
        holdStartedAt = since
        phase = .holding
        publish()
    }

    /// fn S down while it reads: the line runs round its edge as before a reading (`endHold`).
    func beginHold(since: TimeInterval) {
        guard phase == .summarizing || phase == .reading else { return }
        holdStartedAt = since
        // Let go, it may go on: the output is up by then.
        player?.warmUp()
        publish()
    }

    /// fn S let go (`summary` false), or held through `summaryHold` (true). Before a reading, the text is read, or
    /// summarized. During one, a tap pauses or goes on (`pressedAgain`), and a hold reads a summary instead. Before its
    /// voice has come there's nothing to pause: a tap calls it off, the summary's request too, and a hold over a
    /// summary already on its way changes nothing.
    func endHold(summary: Bool) {
        guard holdStartedAt != nil else { return }
        holdStartedAt = nil
        if phase == .holding {
            let text = heldText
            heldText = ""
            read(text, summary: summary)
            return
        }
        if summary, !isSummary {
            setSummary(true)
        } else if isWaiting, !summary {
            DiagnosticLog.shared.event(.dictation, "readAloud.calledOff", ["summary": isSummary])
            stop()
        } else if isWaiting {
            // fn's own press paused it.
            if pausedForDictation { player?.play() }
            pausedForDictation = false
        } else {
            pressedAgain()
        }
        publish()
    }

    /// The selected `text` read aloud, or a summary of it.
    func read(_ text: String, summary: Bool) {
        stop()
        guard account.apiKey() != nil else {
            onProblem?(.noKey)
            return
        }
        original = ReadAloudText.cleaned(text)
        guard !original.isEmpty else { return }
        summaryText = nil
        voice = settings.readAloudVoice
        DiagnosticLog.shared.event(.dictation, "readAloud.start", ["characters": original.count, "summary": summary])
        onSound?(summary ? .readSummary : .readStart)
        isSummary = summary
        startTicker()
        begin()
    }

    /// Reads the text (or its summary) from the start.
    private func begin() {
        work?.cancel()
        player?.stop()
        let player = ReadAloudPlayer()
        player.rate = settings.readAloudSpeed
        player.onEnded = { [weak self] in self?.finish() }
        self.player = player
        pausedForDictation = false
        scrubbing = false
        summaryCount = nil
        if isSummary, summaryText == nil {
            phase = .summarizing
            publish()
            let text = original, engine = settings.readAloudSummaryEngine, effort = settings.readAloudSummaryEffort
            let estimate = self.estimate?(engine) ?? TokenEstimate()
            let progress: @Sendable (ChatStreamProgress) -> Void = { [weak self] streamed in
                Task { @MainActor [weak self] in
                    guard let self, self.phase == .summarizing else { return }
                    self.summaryCount = estimate.count(for: streamed)
                    self.publish()
                }
            }
            work = Task { [weak self] in
                do {
                    guard let summarize = self?.summarize else { throw CancellationError() }
                    let summary = ReadAloudText.cleaned(try await summarize(text, engine, effort, progress))
                    guard !Task.isCancelled, let self else { return }
                    guard !summary.isEmpty else { throw AppError.engineFailed(engine, "It returned no text.") }
                    self.summaryText = summary
                    self.speak(summary)
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled else { return }
                    let reason = (error as? AppError).map { $0.detail ?? $0.localizedDescription }
                        ?? error.localizedDescription
                    self?.fail(.summary(reason))
                }
            }
        } else {
            speak(isSummary ? summaryText ?? original : original)
        }
    }

    private func speak(_ text: String) {
        phase = .reading
        parts = ReadAloudText.parts(text)
        // Not into an open mic: it starts once the dictation is over.
        if isDictating { pausedForDictation = true } else { player?.play() }
        download(from: 0)
        publish()
    }

    /// Fetches the parts from `index` on, one after another, into the player.
    private func download(from index: Int) {
        work?.cancel()
        guard let key = account.apiKey() else {
            fail(.noKey)
            return
        }
        let parts = parts, voice = voice, client = client
        let speech = speechOverride ?? { text, voice, key in client.speech(text: text, voice: voice, apiKey: key) }
        work = Task { [weak self] in
            var index = index
            while index < parts.count {
                do {
                    for try await piece in speech(parts[index], voice, key) {
                        guard !Task.isCancelled, let self else { return }
                        self.player?.append(piece)
                    }
                    guard !Task.isCancelled else { return }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.fail(.speech(error as? FishAudioError ?? .server(status: 0, message: error.localizedDescription)))
                    return
                }
                index += 1
            }
            self?.player?.finishInput()
        }
    }

    // MARK: Controls

    func togglePause() {
        goOnFromEnd()
        guard let player, phase == .reading else { return }
        pausedForDictation = false
        if player.isPlaying { player.pause() } else { player.play() }
        publish()
    }

    /// A dictation started: the reading pauses, so the mic doesn't hear it, and one whose voice is still on its way
    /// waits with it. It goes on by itself once the recording is over (`dictationEnded`).
    func pauseForDictation() {
        isDictating = true
        // Read to the end, it only waited to be played again.
        if phase == .ended { return stop() }
        guard let player, player.isPlaying else { return }
        pausedForDictation = true
        player.pause()
        publish()
    }

    /// The recording is over: what paused for it goes on. Not while fn S is held, whose own press started that recording:
    /// its tap or hold decides (`endHold`).
    func dictationEnded() {
        isDictating = false
        guard pausedForDictation, holdStartedAt == nil else { return }
        pausedForDictation = false
        player?.play()
        publish()
    }

    func back(_ seconds: TimeInterval = 10) {
        guard let player else { return }
        let hadEnded = goOnFromEnd()
        player.seek(to: player.position - Int(seconds * ReadAloudPlayer.sampleRate))
        if hadEnded { player.play() }
        publish()
    }

    func cycleSpeed() {
        let speed = ReadAloudSpeed.next(after: settings.readAloudSpeed)
        settings.readAloudSpeed = speed
        player?.rate = speed
        publish()
    }

    /// A summary instead of the text, or back. fn S held `sounds`, as a reading's start does; the player's own button
    /// doesn't: the click is seen on it.
    func setSummary(_ on: Bool, sounds: Bool = true) {
        guard isUp, on != isSummary else { return }
        goOnFromEnd()
        isSummary = on
        titleSince = nil
        DiagnosticLog.shared.event(.dictation, "readAloud.summary", ["on": on])
        if on, sounds { onSound?(.readSummary) }
        begin()
    }

    func perform(_ command: ReaderCommand) {
        switch command {
        case .playPause: togglePause()
        case .back: back()
        case .speed: cycleSpeed()
        case .summary: setSummary(!isSummary, sounds: false)
        case .stop: stop()
        }
    }

    /// The pointer on the bars, as on a voice message in Telegram: the reading holds still while it's dragged, follows
    /// it, and goes on from where it's let go if it was playing (paused, it stays paused). It never goes past what has
    /// come: the bars are only that.
    func scrub(_ event: ReaderScrub) {
        // Dragged back from the end, it reads on from there.
        var hadEnded = false
        if case .begin = event { hadEnded = goOnFromEnd() }
        guard phase == .reading, let player else { return }
        switch event {
        case .begin(let fraction):
            scrubbing = true
            playsAfterScrub = player.isPlaying || hadEnded
            if !isDictating { pausedForDictation = false }
            if player.isPlaying { player.pause() }
            seek(player, to: fraction)
        case .move(let fraction):
            guard scrubbing else { return }
            seek(player, to: fraction)
        case .end:
            guard scrubbing else { return }
            scrubbing = false
            if playsAfterScrub { player.play() }
            playsAfterScrub = false
        }
        publish()
    }

    private func seek(_ player: ReadAloudPlayer, to fraction: Double) {
        let received = player.samples.count
        // Not right at the end of what came, while more is coming: it would only wait there.
        let last = player.inputFinished ? received : max(0, received - Int(0.3 * ReadAloudPlayer.sampleRate))
        player.seek(to: min(last, Int(min(1, max(0, fraction)) * Double(received))))
    }

    /// Read to the end: the player stays, all its bars read, its time running out along its bottom edge.
    private func finish() {
        guard phase == .reading, player != nil else { return stop() }
        DiagnosticLog.shared.event(.dictation, "readAloud.ended")
        phase = .ended
        ticker?.cancel()
        ticker = nil
        ended = ToastCountdown(total: endedHold, remaining: endedHold, resumedAt: isPointerOver ? nil : Date())
        leaveWhenDue()
        publish()
    }

    /// The player's time after the end, while it runs.
    private func leaveWhenDue() {
        leaving?.cancel()
        guard let ended, ended.isRunning else { return }
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ended.remaining(at: Date())))
            guard !Task.isCancelled, let self, self.phase == .ended else { return }
            self.stop()
        }
    }

    /// Played again, gone back in or switched to its summary: it reads on, and stays. True when it had ended.
    @discardableResult
    private func goOnFromEnd() -> Bool {
        guard phase == .ended else { return false }
        leaving?.cancel()
        ended = nil
        phase = .reading
        startTicker()
        return true
    }

    /// The pointer came onto the player or left it: while it's there, one read to the end stays.
    func setPointerOver(_ over: Bool) {
        guard over != isPointerOver else { return }
        isPointerOver = over
        if over, phase == .reading || phase == .ended { player?.warmUp() }
        guard let ended else { return }
        self.ended = over ? ended.paused(at: Date()) : ended.resumed(at: Date(), grace: ToastCenter.resumeGrace)
        leaveWhenDue()
        publish()
    }

    func stop() {
        guard phase != .idle || player != nil else { return }
        leaving?.cancel()
        leaving = nil
        ended = nil
        work?.cancel()
        work = nil
        ticker?.cancel()
        ticker = nil
        player?.stop()
        player = nil
        phase = .idle
        // The next hold starts plain: left on, its edge was white all round at once, as if a summary were on its way.
        isSummary = false
        titleSince = nil
        hadVoice = false
        summaryCount = nil
        pausedForDictation = false
        holdStartedAt = nil
        heldText = ""
        scrubbing = false
        playsAfterScrub = false
        pill = nil
        onChange?()
    }

    private func fail(_ problem: ReadAloudProblem) {
        if case .speech(let error) = problem { account.noteFailure(error) }
        DiagnosticLog.shared.event(.dictation, "readAloud.failed", ["why": problem.logCode])
        stop()
        onProblem?(problem)
    }

    // MARK: The pill

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                self?.publish()
            }
        }
    }

    /// The pill's state from the player's.
    private func publish() {
        guard phase != .idle else { return }
        var state = ReaderPillState()
        state.isSummary = isSummary
        state.speed = settings.readAloudSpeed
        state.isScrubbing = scrubbing
        state.count = phase == .summarizing ? summaryCount : nil
        state.holdStartedAt = holdStartedAt.map {
            Date(timeIntervalSinceNow: $0 - ProcessInfo.processInfo.systemUptime)
        }
        // While the bars are dragged it holds still, but shows what it'll do when they're let go.
        state.isPlaying = phase == .summarizing || (scrubbing ? playsAfterScrub : player?.isPlaying ?? false)
        state.ended = ended
        if phase == .reading || phase == .ended, let player, !player.levels.isEmpty {
            let covered = player.levels.count * ReadAloudPlayer.levelWindow
            state.isLoading = false
            hadVoice = true
            state.progress = phase == .ended ? 1 : min(1, Double(player.position) / Double(covered))
            state.bars = Self.bars(levels: player.levels)
        }
        state.hadVoice = hadVoice
        if isSummary, !state.waitsOnPill {
            let now = ProcessInfo.processInfo.systemUptime
            let since = titleSince ?? now
            titleSince = since
            state.titleIsUp = phase != .ended && now - since < Self.titleTime
        }
        if state != pill {
            pill = state
            onChange?()
        }
    }

    /// `ReaderPillState.barCount` heights over what has come so far, the whole width: the loudest tenth of a second in
    /// each bar's stretch. Early on, with fewer tenths than bars, one tenth spans several bars.
    nonisolated static func bars(levels: [Float], count: Int = ReaderPillState.barCount) -> [Float] {
        guard !levels.isEmpty else { return Array(repeating: 0.14, count: count) }
        let perBar = Double(levels.count) / Double(count)
        return (0..<count).map { bar in
            let start = min(levels.count - 1, Int(Double(bar) * perBar))
            let end = min(levels.count, max(start + 1, Int(Double(bar + 1) * perBar)))
            let peak = levels[start..<end].max() ?? 0
            return max(0.14, min(1, peak))
        }
    }
}

enum ReadAloudProblem: Sendable {
    case noKey
    case speech(FishAudioError)
    /// Gemini couldn't write the summary: why.
    case summary(String)

    var logCode: String {
        switch self {
        case .noKey: "noKey"
        case .speech(let error): String(describing: error)
        case .summary: "summary"
        }
    }
}

/// The cards Read Aloud's problems come up as.
enum ReadAloudNotice {
    static let key = "readAloud.problem"

    static func notice(for problem: ReadAloudProblem) -> Notice {
        let keys = NoticeAction(title: "Open API Keys", kind: .openHub(.apiKeys), isPrimary: true)
        switch problem {
        case .noKey:
            return Notice(dedupeKey: key, style: .warning, symbol: "speaker.wave.2",
                          title: "Read Aloud needs a Fish Audio key",
                          body: "The voices are Fish Audio’s. Add a key and Read Aloud reads the selected text.",
                          actions: [keys], lifetime: .seconds(10), sound: .alert)
        case .speech(.invalidKey):
            return Notice(dedupeKey: key, style: .warning, symbol: "key.fill",
                          title: "Fish Audio rejected the key",
                          body: "It may have been revoked or mistyped.", actions: [keys], lifetime: .seconds(10),
                          sound: .alert)
        case .speech(let error):
            return Notice(dedupeKey: key, style: .warning, symbol: "speaker.slash",
                          title: "Couldn’t read the text aloud", body: error.message, lifetime: .seconds(8),
                          sound: .alert)
        case .summary(let reason):
            return Notice(dedupeKey: key, style: .warning, symbol: "text.line.first.and.arrowtriangle.forward",
                          title: "Couldn’t sum the text up", body: reason, lifetime: .seconds(8), sound: .alert)
        }
    }
}
