import Foundation

/// The Gemini model a call's requests go to (General → Calls → Model, `AppSettings.callModel`), and the level it
/// thinks at (`AppSettings.callReasoningEfforts`): the transcript's audio requests, the summary's text one and the
/// names step's. Its idle timeout is the model's (`EngineID.cloudTimeout`).
struct CallModel: Equatable, Sendable {
    var engine: EngineID
    var effort: ReasoningEffort

    /// Gemini 4 Neon at medium: what calls use until another model or level is picked.
    static let `default` = CallModel(engine: .geminiNeon, effort: .medium)

    /// The model's OpenRouter slug ("google/gemini-4-neon"); the user's endpoint takes the same.
    var modelID: String { engine.openRouterModelID ?? "google/gemini-4-neon" }
}

/// Transcribes a recorded call with the model picked in General → Calls, at the Reasoning level picked for it there
/// (`CallModel`), one request per chunk. The two tracks, the mic's and the other side's, are mixed into one mono track (`CallMix`), the mic silent while the person was muted; the tracks stay apart on
/// disk, for the player. The prompt (`CallPrompts.call`) names the person ("Sam", or "Me"), says when they were muted,
/// and asks for every voice: theirs, the other participants', anyone in the room with them ("Nearby 1"). The answer is a
/// line per phrase, "[MM:SS-MM:SS] Speaker: text" (`CallPrompts.format`, read by `CallTranscriptParser`, which still
/// takes the JSON array earlier builds asked for). A phrase is this Mac's side when its speaker is the person or someone
/// nearby, else the other side's (`CallSides`).
///
/// So Gemini knows which voice in the mix is the person's, each request carries, before the call's audio, a short
/// sample of their voice from the same call: stretches where they spoke and the other side was quiet
/// (`CallVoiceSample`). The prompt then says the first audio
/// is that sample, not to be transcribed, and that times are from the start of the second. Every chunk gets the same
/// sample; a call without enough of it clean goes without one.
///
/// A call longer than `maxChunkSeconds` goes in chunks, both tracks cut at the same places, the speakers named so far
/// carried into the next chunk's prompt, with a sample of each one's voice in place of the person's alone
/// (`CallVoices`): a name stays with its voice. An answer that learns who "Speaker 1" is says so on a line of its own,
/// and they're renamed in the parts before. Each chunk goes whole, its silences too; only a chunk with no speech in it at
/// all (`SpeechAnalyzer`) isn't sent: it would cost money for nothing. Every answer is kept as it came, in the call's
/// folder (`CallStore.answersFolder`), so a transcript that went wrong can be looked at. Runs once a kept call ends,
/// and again on Retry (`retranscribe`). What happens goes to the diagnostic log, never what was said.
///
/// An answer can also end as if done long before its chunk's audio does, or skip minutes in the middle. Where the
/// chunk still has speech after its last phrase, or in a long stretch with no phrase (`ResumeRules`), that stretch goes
/// in a request of its own with the speakers named so far, and its phrases are merged in by time (`resume`); what
/// those requests cost is added to the call's. An answer cut off by its token limit is read as far as it goes and
/// asked for the rest the same way, from its last phrase; only when that fails does the call say where the transcript
/// may stop (`CallRecord.cutOffAt`). A request for a stretch that fails leaves the call saying it may miss speech
/// there (`CallRecord.missedSpeech`): Transcribe Again tries again.
///
/// The call is summed up too (`CallSummary`). A call of one chunk gets its summary in the same answer, in tagged blocks
/// after the transcript (`CallPrompts.call` with `summary`). A longer one asks only for the transcript in each chunk,
/// then sends the whole transcript, text only, in one more request (`sendText`, `CallSummaryPrompt.text`), kept as
/// `answers/summary.txt` and added to what the call cost; so does a one-chunk answer that came without any of the
/// blocks, or one whose transcript more requests added to (its blocks were of what it had). A summary that fails
/// leaves the call done with its transcript, and says why (`CallRecord.summaryError`):
/// Summarize (`summarize`) tries again, and sums up a call transcribed before summaries, from its transcript alone.
///
/// While it runs, the call's row and page say how far it is (`CallProgress`): the part, the tokens the model is thinking
/// or writing, and the phrases of the parts already there. When a later part fails, those stay on the page until it's
/// transcribed again.
///
/// A call made from a file dropped on Calls (`importFile`, `CallRecord.file`) goes the same way, in the same chunks,
/// with two differences: it's one track with no mic of its own, so nothing tells when the person spoke (no mic hint,
/// no sample); and the prompt asks about a recording of anything, which the person may not be in (`CallPrompts.file`).
/// A video's call then takes one more step, after its summary: its speakers still called "Speaker 2" are named from
/// the picture (`nameFromVideo`, `CallVideoNames`), only while the Calls requests go through the person's endpoint.
@MainActor
final class CallTranscriber {
    /// One request: the chunk's audio as an .m4a, the system prompt, the chunk's length, and the sample of the
    /// person's voice (`CallVoiceSample`, an .m4a) that goes before the chunk's audio, nil without one. Throws
    /// `AppError`; an answer cut off by its token limit as `AppError.openRouterTruncated` with what came of it.
    typealias Send = @Sendable (_ audio: Data, _ prompt: String, _ seconds: TimeInterval,
                                _ voiceSample: Data?) async throws -> CloudResult
    /// One text-only request: the transcript to sum up, and the system prompt. Throws `AppError`; an answer cut off by
    /// its token limit as `AppError.openRouterTruncated` with what came of it.
    typealias SendText = @Sendable (_ text: String, _ prompt: String) async throws -> CloudResult
    /// The names step's request: the silent copy of a call's video (`CallVideoCopy`, an .mp4), uploaded, then asked
    /// about with the prompt (`CallVideoNames.prompt`). Throws `AppError`.
    typealias SendVideo = @Sendable (_ video: URL, _ prompt: String) async throws -> CloudResult

    /// How a video's call gets its speakers named from the picture (`nameFromVideo`).
    struct VideoNames {
        /// Whether the step runs now: only while the Calls requests go through the person's endpoint, which has the
        /// Files API the video goes up through. On OpenRouter it's skipped: no Files API, and no known size limit.
        var isAvailable: @MainActor () -> Bool
        var send: SendVideo
    }

    /// Longest chunk in one request: well under the ~1 h 47 min a request's budget takes at 16 kbps, so the answer's
    /// tokens (a line for every phrase, `OpenRouterClient.transcriptionMaxTokens`) are never the limit.
    nonisolated static let maxChunkSeconds: TimeInterval = 45 * 60
    /// Speech a chunk of a track needs to be worth a request.
    nonisolated static let minimumVoicedSeconds: TimeInterval = 0.5

    private let store: CallStore
    private let send: Send
    /// The summary's text-only request; nil leaves a long call without a summary (tests that don't test it).
    private let sendText: SendText?
    /// The person's first name, which the mic's speaker gets; "Me" without one.
    var userName: @MainActor () -> String? = { nil }
    /// The user's dictionary, as dictation's Gemini gets it (`UserDictionary.prompt`): a hint for the names and terms
    /// said in the call. Read when a transcription or summary starts.
    var vocabulary: @MainActor () -> [String] = { [] }
    /// The model calls go to and its level, as a transcription starts: what its requests are marked with (`CallRun`).
    var model: @MainActor () -> CallModel = { .default }
    /// How many tokens a character of a model's thinking is, from its dictations: until its calls tell.
    var dictationEstimate: @MainActor (EngineID) -> TokenEstimate = { _ in TokenEstimate() }
    /// Reads a stretch of a track's file; replaceable in tests.
    var read: @Sendable (_ url: URL, _ range: Range<Int>) throws -> [Float] = { try CallAudio.read($0, range: $1) }
    /// The longest part a call is sent in; shorter in tests.
    var partSeconds = CallTranscriber.maxChunkSeconds
    /// Where events go; a test's own log in tests.
    var log: DiagnosticLog = .shared
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Summaries being written on their own (`summarize`).
    private var summaryTasks: [UUID: Task<Void, Never>] = [:]

    /// A call is being transcribed or summarized, or its speakers named: an update's restart waits for it.
    var isWorking: Bool { !tasks.isEmpty || !summaryTasks.isEmpty || !nameTasks.isEmpty }
    /// The names step; nil never runs it (tests that don't test it).
    private let videoNames: VideoNames?
    /// Names steps running (`nameFromVideo`).
    private var nameTasks: [UUID: Task<Void, Never>] = [:]

    init(store: CallStore, send: @escaping Send, sendText: SendText? = nil, videoNames: VideoNames? = nil) {
        self.store = store
        self.send = send
        self.sendText = sendText
        self.videoNames = videoNames
    }

    /// The live request: the model calls go to (`model`, read as each request goes: `AppSettings.callModel`) at
    /// its level, through the Vertex proxy while it routes Gemini (`VertexProxyAccount.routesGemini`, decided for each
    /// request), else through OpenRouter with the account's key. A proxy that's set up never hands a request to
    /// OpenRouter. The answer comes back as the model wrote it (no `<transcript>` tags are asked for or taken off).
    static func openRouter(client: OpenRouterClient, account: OpenRouterAccount, proxy: VertexProxyAccount? = nil,
                           model: @escaping @MainActor () -> CallModel = { .default }) -> Send {
        return { audio, prompt, seconds, voiceSample in
            let (target, key, call) = try await route(client: client, account: account, proxy: proxy, model: model)
            do {
                var result = try await target.transcribe(
                    audio: audio, format: UploadFormat.m4a.rawValue, model: call.modelID, systemPrompt: prompt,
                    effort: call.effort,
                    maxTokens: OpenRouterClient.transcriptionMaxTokens(audioSeconds: seconds, effort: call.effort),
                    apiKey: key, timeout: call.engine.cloudTimeout, extractsTags: false, progress: CallStream.heard,
                    voiceSample: voiceSample)
                if target.service == .vertexProxy {
                    result.provider = CallRun.endpoint
                    if let proxy { await MainActor.run { proxy.noteCloudSuccess() } }
                }
                return result
            } catch let error as AppError {
                if target.service == .vertexProxy, let proxy { await MainActor.run { proxy.noteCloudFailure(error) } }
                throw error
            }
        }
    }

    /// The summary's live request: the transcript as text to the model calls go to at its level, the same way a
    /// call's audio goes (`openRouter`). No audio, so it costs a fraction of the transcript.
    static func openRouterText(client: OpenRouterClient, account: OpenRouterAccount, proxy: VertexProxyAccount? = nil,
                               model: @escaping @MainActor () -> CallModel = { .default }) -> SendText {
        return { text, prompt in
            let (target, key, call) = try await route(client: client, account: account, proxy: proxy, model: model)
            var textRoute = TextRoute(model: call.modelID, effort: call.effort, provider: .googleAIStudio)
            // Counted on the call's page as it thinks.
            textRoute.streamsReasoning = true
            let timeout = max(call.engine.cloudTimeout, TextRoute.timeout(forCharacterCount: text.count))
            do {
                var result = try await target.sendText(text, route: textRoute, systemPrompt: prompt, apiKey: key,
                                                       timeout: timeout, progress: CallStream.heard)
                if target.service == .vertexProxy {
                    result.provider = CallRun.endpoint
                    if let proxy { await MainActor.run { proxy.noteCloudSuccess() } }
                }
                return result
            } catch let error as AppError {
                if target.service == .vertexProxy, let proxy { await MainActor.run { proxy.noteCloudFailure(error) } }
                throw error
            }
        }
    }

    /// The names step's live request, through the person's endpoint only (`VertexProxyAccount.routesGemini`, set up):
    /// the video up through its Files API (`OpenRouterClient.uploadVideo`), then the question to the model calls go to
    /// at its level (`askAboutVideo`). Without the endpoint the step doesn't run (`VideoNames.isAvailable`), and
    /// a request that finds it gone by the time it goes fails rather than going to OpenRouter.
    static func endpointVideoNames(proxy: VertexProxyAccount,
                                   model: @escaping @MainActor () -> CallModel = { .default }) -> VideoNames {
        VideoNames(isAvailable: { proxy.routesGemini && proxy.isConfigured }) { video, prompt in
            let route = await MainActor.run { () -> Result<(OpenRouterClient, String, CallModel), AppError> in
                guard proxy.routesGemini, proxy.isConfigured else { return .failure(.vertexProxy(.notSetUp)) }
                guard let key = proxy.apiKey(), let client = proxy.client() else {
                    return .failure(.vertexProxy(.keyUnreadable))
                }
                return .success((client, key, model()))
            }
            let (client, key, call) = try route.get()
            var stage = "upload"
            do {
                let file = try await client.uploadVideo(video, displayName: video.lastPathComponent, apiKey: key)
                stage = "ask"
                // An answer cut off by its token limit comes back as it is (finish "length"), with what it cost.
                var result = try await client.askAboutVideo(
                    fileURI: file.uri, text: prompt, model: call.modelID, effort: call.effort,
                    maxTokens: videoNamesMaxTokens, apiKey: key,
                    timeout: max(call.engine.cloudTimeout, videoNamesTimeout))
                result.provider = CallRun.endpoint
                await MainActor.run { proxy.noteCloudSuccess() }
                return result
            } catch let error as AppError {
                await MainActor.run { proxy.noteCloudFailure(error) }
                throw NamesStageFailure(stage: stage, error: error)
            }
        }
    }

    /// The names step's answer is a few lines of JSON; the rest is room to think, and to look through a long video.
    nonisolated static let videoNamesMaxTokens = 32_768
    /// How long the names step's answer may go without a byte: a model looking through a long video can be quiet for
    /// minutes before it says anything.
    nonisolated static let videoNamesTimeout: TimeInterval = 600

    /// Where a call's request goes, with which key, and to which model at which level: the Vertex proxy while it
    /// routes Gemini, else OpenRouter.
    private nonisolated static func route(
        client: OpenRouterClient, account: OpenRouterAccount, proxy: VertexProxyAccount?,
        model: @escaping @MainActor () -> CallModel
    ) async throws -> (OpenRouterClient, String, CallModel) {
        let route = await MainActor.run { () -> Result<(OpenRouterClient, String, CallModel), AppError> in
            let call = model()
            if let proxy, proxy.routesGemini {
                guard proxy.isConfigured else { return .failure(.vertexProxy(.notSetUp)) }
                guard let key = proxy.apiKey(), let proxyClient = proxy.client() else {
                    return .failure(.vertexProxy(.keyUnreadable))
                }
                return .success((proxyClient, key, call))
            }
            guard let key = account.apiKey() else { return .failure(.openRouterMissingKey) }
            return .success((client, key, call))
        }
        return try route.get()
    }

    func isTranscribing(_ id: UUID) -> Bool { tasks[id] != nil }

    func isSummarizing(_ id: UUID) -> Bool { summaryTasks[id] != nil }

    func isNamingSpeakers(_ id: UUID) -> Bool { nameTasks[id] != nil }

    /// Transcribes the call (again): `.transcribing`, then `.done` with the transcript and what it cost, or `.failed`
    /// with why. A transcription of it already running goes on. Nothing while the call is being merged: its files are
    /// about to change, and the merged call waits for Transcribe.
    func transcribe(_ id: UUID) {
        guard tasks[id] == nil, !store.merging.contains(id), let call = store.call(id: id) else { return }
        // Names for the old transcript's speakers would land on the new one's.
        stopNames(id)
        guard call.micFile != nil || call.remoteFile != nil else {
            log.event(.calls, "transcription.failed", ["call": Self.shortID(id), "error": "noAudio"])
            store.update(id) {
                $0.status = .failed
                $0.error = "The call has no audio"
            }
            return
        }
        // Transcribe Again makes the summary again too.
        stopSummary(id)
        store.update(id) {
            $0.status = .transcribing
            $0.error = nil
        }
        let plan = Plan(remote: store.audioURL(of: call, track: .remote), mic: store.audioURL(of: call, track: .mic),
                        remoteSamples: Int(call.remoteSeconds * Recording.sampleRate),
                        micSamples: Int(call.micSeconds * Recording.sampleRate),
                        mutes: call.muteIntervals, userName: userName(), service: call.service?.name,
                        answers: store.answersFolder(for: id), callID: id, vocabulary: vocabulary(),
                        file: call.file?.name)
        let send = send, sendText = sendText, read = read, log = log
        let callModel = model(), partSeconds = partSeconds
        let progress = startProgress(id, .transcript, model: callModel)
        tasks[id] = Task { [weak self] in
            let outcome: Result<Outcome, any Error>
            do {
                outcome = .success(try await Self.run(plan, maxChunkSeconds: partSeconds, send: send,
                                                      summarize: sendText, progress: progress, read: read, log: log))
            } catch {
                outcome = .failure(error)
            }
            self?.finish(id, outcome, model: callModel)
        }
    }

    private func startProgress(_ id: UUID, _ step: CallProgress.Step, model: CallModel) -> CallProgress {
        // A dictation's answer is short words in tags, no guide to a transcript's: only its thinking is.
        let fallback = TokenEstimate(reasoningPerCharacter: dictationEstimate(model.engine).reasoningPerCharacter)
        let runs = store.calls.lazy.flatMap { $0.runs.reversed() }
        let progress = CallProgress(engine: model.engine, step: step, estimates: .init(
            transcript: .learned(from: runs.filter { $0.kind == .transcript }, engine: model.engine, fallback: fallback),
            summary: .learned(from: runs.filter { $0.kind == .summary }, engine: model.engine, fallback: fallback)))
        store.progress[id] = progress
        return progress
    }

    /// Retry: the same as `transcribe`, from scratch.
    func retranscribe(_ id: UUID) {
        transcribe(id)
    }

    /// A file dropped on Calls (or picked with Transcribe a File…) as a call of its own (`CallStore.addImported`),
    /// transcribed at once whatever Record calls is set to: the person asked for this one, there's nothing to ask
    /// first. nil when its sound couldn't be kept.
    @discardableResult
    func importFile(_ audio: ImportedAudio) async -> CallRecord? {
        guard let record = await store.addImported(audio) else { return nil }
        transcribe(record.id)
        return store.call(id: record.id) ?? record
    }

    /// Sums up a done call from its transcript alone, text only, no audio: a call transcribed before summaries, or
    /// one whose summary failed. The new summary keeps the ticks of the old one's tasks; what it cost is added to the
    /// call's. Nothing while the call is being transcribed or summed up already.
    func summarize(_ id: UUID) {
        guard tasks[id] == nil, summaryTasks[id] == nil, let sendText, let call = store.call(id: id),
              call.status == .done, let transcript = call.transcript, !transcript.segments.isEmpty else { return }
        store.summarizing.insert(id)
        store.update(id) { $0.summaryError = nil }
        let me = CallPrompts.speakerName(for: userName())
        let service = call.service?.name, file = call.file?.name, answers = store.answersFolder(for: id), log = log
        let words = vocabulary()
        let callModel = model()
        let progress = startProgress(id, .summary, model: callModel)
        summaryTasks[id] = Task { [weak self] in
            let outcome: Result<SummaryOutcome, any Error>
            do {
                outcome = .success(try await Self.summarize(transcript, me: me, service: service, file: file,
                                                            answers: answers, sendText: sendText, progress: progress,
                                                            log: log, callID: id, vocabulary: words))
            } catch {
                outcome = .failure(error)
            }
            self?.finishSummary(id, outcome, model: callModel)
        }
    }

    /// Stops a transcription, a summary being written and a names step (the call was deleted).
    func cancel(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        stopSummary(id)
        stopNames(id)
        store.progress[id] = nil
    }

    private func stopSummary(_ id: UUID) {
        guard let task = summaryTasks.removeValue(forKey: id) else { return }
        task.cancel()
        store.summarizing.remove(id)
        store.progress[id] = nil
    }

    private func stopNames(_ id: UUID) {
        nameTasks.removeValue(forKey: id)?.cancel()
        store.namingSpeakers.remove(id)
        store.namingResult[id] = nil
    }

    /// Returns once no transcription, summary or names step runs: tests.
    func waitUntilIdle() async {
        while let task = tasks.values.first ?? summaryTasks.values.first ?? nameTasks.values.first { await task.value }
    }

    private func finishSummary(_ id: UUID, _ outcome: Result<SummaryOutcome, any Error>, model: CallModel) {
        summaryTasks[id] = nil
        store.summarizing.remove(id)
        store.progress[id] = nil
        switch outcome {
        case .success(let outcome):
            log.event(.calls, "summary.finished", [
                "call": Self.shortID(id), "tasks": outcome.summary.tasks.count, "cost": outcome.costUSD,
            ])
            store.update(id) {
                $0.summary = outcome.summary.keepingDone(from: $0.summary)
                $0.summaryError = nil
                if let cost = outcome.costUSD { $0.costUSD = ($0.costUSD ?? 0) + cost }
                if let run = outcome.run { $0.runs.append(run.on(model)) }
            }
        case .failure(let error):
            guard !(error is CancellationError) else { return }
            Log.engine.error("Call summary failed: \(String(describing: error), privacy: .public)")
            log.event(.calls, "summary.failed", ["call": Self.shortID(id), "error": Self.code(of: error)])
            store.update(id) { $0.summaryError = error.localizedDescription }
        }
    }

    private func finish(_ id: UUID, _ outcome: Result<Outcome, any Error>, model: CallModel) {
        tasks[id] = nil
        switch outcome {
        case .success(let outcome):
            log.event(.calls, "transcription.finished", [
                "call": Self.shortID(id), "phrases": outcome.transcript.segments.count,
                "requests": outcome.requests, "skippedSilent": outcome.skippedSilent, "sample": outcome.sampleSeconds,
                "resumed": outcome.resumed,
                "cutOff": outcome.cutOffAt.map(CallPrompts.clock),
                "missed": outcome.missedSpeech.isEmpty ? nil : outcome.missedSpeech.count, "cost": outcome.costUSD,
                "summary": outcome.summary != nil ? "ok" : (outcome.summaryError != nil ? "failed" : "none"),
            ])
            // The video's names were for the old transcript's speakers: the new one's step names them again.
            store.clearVideoNames(in: id)
            store.update(id) {
                $0.status = .done
                $0.transcript = outcome.transcript
                // Renamed by the person while the first parts were there to read: still theirs.
                for (speaker, name) in outcome.renamed {
                    if let own = $0.speakerNames.removeValue(forKey: speaker) { $0.speakerNames[name] = own }
                }
                $0.costUSD = outcome.costUSD
                // The new transcript's requests take the old one's place, as its cost does.
                $0.runs = outcome.runs.map { $0.on(model) }
                $0.transcribeAt = nil
                $0.cutOffAt = outcome.cutOffAt
                $0.missedSpeech = outcome.missedSpeech
                $0.error = nil
                $0.summary = outcome.summary?.keepingDone(from: $0.summary)
                $0.summaryError = outcome.summaryError
            }
            store.progress[id] = nil
            nameFromVideo(id)
        case .failure(let error):
            guard !(error is CancellationError) else { return }
            Log.engine.error("Call transcription failed: \(String(describing: error), privacy: .public)")
            log.event(.calls, "transcription.failed", ["call": Self.shortID(id), "error": Self.code(of: error)])
            store.update(id) {
                $0.status = .failed
                $0.error = error.localizedDescription
            }
            if store.progress[id]?.fail() == false { store.progress[id] = nil }
        }
    }

    // MARK: Names from the video

    /// The names step for a done call made from a video (`CallVideoNames`): a silent small copy of the video
    /// (`CallVideoCopy`) and the transcript go to the model, which says whose tile lights up for each speaker; the
    /// sure answers rename the speakers still called "Speaker 2" (`CallVideoNames.renames`), as the person would by
    /// hand. Only through the person's endpoint (`VideoNames.isAvailable`), and only when there's a speaker to name and
    /// the video is still where it was. What it costs is added to the call's; its answer is kept as
    /// `answers/names.txt`. It never fails the call: a failure is logged, and the speakers keep their names.
    func nameFromVideo(_ id: UUID) {
        guard let videoNames, nameTasks[id] == nil, let call = store.call(id: id), call.status == .done,
              let file = call.file, let transcript = call.transcript, !transcript.segments.isEmpty
        else { return }
        let short = Self.shortID(id)
        func skip(_ reason: String) { self.log.event(.calls, "names.skipped", ["call": short, "reason": reason]) }
        guard file.isVideo else { return skip("audioOnly") }
        guard videoNames.isAvailable() else { return skip("notEndpoint") }
        let me = CallPrompts.speakerName(for: userName())
        guard !CallVideoNames.nameable(transcript, speakerNames: call.speakerNames, me: me).isEmpty else {
            return skip("nothingToName")
        }
        guard !file.path.isEmpty, FileManager.default.isReadableFile(atPath: file.path) else {
            Log.engine.info("A call's video is gone: its speakers aren't named from it")
            return skip("videoGone")
        }
        store.namingSpeakers.insert(id)
        store.namingResult[id] = nil
        log.event(.calls, "names.started", ["call": short, "videoSeconds": (call.duration * 10).rounded() / 10])
        let source = URL(fileURLWithPath: file.path), prompt = CallVideoNames.prompt(transcript)
        let answers = store.answersFolder(for: id), send = videoNames.send, events = log
        nameTasks[id] = Task { [weak self] in
            let outcome: Result<NamesOutcome, any Error>
            do {
                outcome = .success(try await Self.askNames(source: source, prompt: prompt, send: send,
                                                           answers: answers, log: events, callID: id))
            } catch {
                outcome = .failure(error)
            }
            // Stopped (Transcribe Again, deleted): `stopNames` has tidied up, and a newer step may be running.
            guard !Task.isCancelled else { return }
            self?.finishNames(id, outcome, me: me)
        }
    }

    struct NamesOutcome: Sendable {
        /// nil: the answer held no JSON object.
        var guesses: [String: CallVideoNames.Guess]?
        var costUSD: Double?
        var run: CallRun?
    }

    /// The step failed, and where: making the copy ("copy"), uploading it ("upload"), asking about it ("ask"), or the
    /// request as one ("send"), with how far it got, for the log.
    struct NamesFailure: Error, LocalizedError {
        var stage: String
        var error: any Error
        var videoBytes: Int?
        var copySeconds: Double?
        var seconds: Double?

        var errorDescription: String? { error.localizedDescription }
    }

    /// What `endpointVideoNames` throws: the endpoint's failure, and whether the upload or the question failed.
    struct NamesStageFailure: Error, LocalizedError {
        var stage: String
        var error: AppError

        var errorDescription: String? { error.localizedDescription }
    }

    /// The copy made, sent with the prompt, its answer kept and read; the copy deleted whatever happens.
    nonisolated static func askNames(source: URL, prompt: String, send: SendVideo, answers: URL?, log: DiagnosticLog,
                                     callID: UUID?) async throws -> NamesOutcome {
        let call = callID.map(shortID)
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("call-video-\(UUID().uuidString.lowercased()).mp4", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: copy) }
        let started = ContinuousClock.now
        do {
            try await CallVideoCopy.make(from: source, to: copy)
        } catch {
            if error is CancellationError { throw error }
            throw NamesFailure(stage: "copy", error: error, copySeconds: seconds(started.duration(to: .now)))
        }
        let made = started.duration(to: .now)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? NSNumber)?.intValue
        try Task.checkCancellation()
        let asked = ContinuousClock.now
        var answer: String
        var result: CloudResult?
        do {
            let answered = try await send(copy, prompt)
            result = answered
            answer = answered.text
        } catch AppError.openRouterTruncated(let partial) {
            answer = partial
        } catch {
            if error is CancellationError { throw error }
            let staged = error as? NamesStageFailure
            throw NamesFailure(stage: staged?.stage ?? "send", error: staged?.error ?? error, videoBytes: bytes,
                               copySeconds: seconds(made), seconds: seconds(asked.duration(to: .now)))
        }
        let elapsed = asked.duration(to: .now)
        if let answers {
            do {
                try FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
                try Data(answer.utf8).write(to: answers.appendingPathComponent("names.txt", isDirectory: false),
                                            options: .atomic)
            } catch {
                Log.engine.error("Couldn't keep a call's names answer: \(error.localizedDescription, privacy: .public)")
            }
        }
        let guesses = CallVideoNames.parse(answer)
        log.event(.calls, "names.request", [
            "call": call, "videoBytes": bytes, "copySeconds": seconds(made), "seconds": seconds(elapsed),
            "answerChars": answer.count, "entries": guesses?.count, "sure": guesses?.values.filter(\.isSure).count,
            "finish": result == nil ? "length" : result?.finishReason, "cost": result?.costUSD,
        ])
        return NamesOutcome(guesses: guesses, costUSD: result?.costUSD,
                            run: CallRun(kind: .names, result: result, elapsed: elapsed))
    }

    private nonisolated static func seconds(_ duration: Duration) -> Double {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return (value * 10).rounded() / 10
    }

    /// The step's answer applied: the renames it makes against the call as it is now (a speaker the person renamed
    /// meanwhile keeps their name), and what it cost added to the call's. Counts only in the log, never a name.
    private func finishNames(_ id: UUID, _ outcome: Result<NamesOutcome, any Error>, me: String) {
        nameTasks[id] = nil
        store.namingSpeakers.remove(id)
        switch outcome {
        case .success(let outcome):
            guard let call = store.call(id: id), let transcript = call.transcript else { return }
            let renames = CallVideoNames.renames(outcome.guesses ?? [:], transcript: transcript,
                                                 speakerNames: call.speakerNames, me: me)
            store.nameFromVideo(renames, in: id)
            if let cost = outcome.costUSD { store.update(id) { $0.costUSD = ($0.costUSD ?? 0) + cost } }
            if let run = outcome.run {
                let callModel = model()
                store.update(id) { $0.runs.append(run.on(callModel)) }
            }
            // Nothing renamed while someone is still "Speaker 2" (not because the person named them meanwhile): said.
            let unnamed = !CallVideoNames.nameable(transcript, speakerNames: call.speakerNames, me: me).isEmpty
            store.namingResult[id] = renames.isEmpty && unnamed
                ? CallStore.NamingResult(message: "Couldn’t tell who’s who from the video.") : nil
            log.event(.calls, "names.finished", [
                "call": Self.shortID(id), "speakers": transcript.speakers.count,
                "generic": transcript.speakers.filter(CallVideoNames.isGeneric).count, "renamed": renames.count,
                "readable": outcome.guesses != nil, "cost": outcome.costUSD,
            ])
        case .failure(let error):
            guard !(error is CancellationError) else { return }
            Log.engine.error("Naming a call's speakers from its video failed: \(String(describing: error), privacy: .public)")
            let staged = error as? NamesFailure
            log.event(.calls, "names.failed", [
                "call": Self.shortID(id), "error": Self.code(of: error), "stage": staged?.stage,
                "videoBytes": staged?.videoBytes, "copySeconds": staged?.copySeconds, "seconds": staged?.seconds,
            ])
            store.namingResult[id] = CallStore.NamingResult(message: "Couldn’t look at the video.",
                                                            detail: error.localizedDescription)
        }
    }

    /// An error as the log names it: `AppError.code`, the transcriber's own, or its type.
    nonisolated static func code(of error: any Error) -> String {
        if let error = error as? AppError { return error.code }
        if let error = error as? Failure { return error.code }
        if let error = error as? CallVideoCopy.Failure { return "video.\(error.code)" }
        if let error = error as? NamesFailure { return code(of: error.error) }
        if let error = error as? NamesStageFailure { return error.error.code }
        return String(describing: type(of: error))
    }

    /// The first part of a call's id: enough to tell calls apart in the log.
    nonisolated static func shortID(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    // MARK: Work

    /// What one call's transcription needs, read on the main actor.
    struct Plan: Sendable {
        var remote: URL?
        var mic: URL?
        var remoteSamples: Int
        var micSamples: Int
        /// When the person was muted: their mic is silenced there before it's mixed, and the prompt says so.
        var mutes: [CallInterval]
        var userName: String?
        var service: String?
        /// Where each answer is kept as it came (`<chunk>-mix.txt`, `<chunk>-mix-rest-<n>.txt`); nil keeps none.
        var answers: URL?
        /// For the log.
        var callID: UUID?
        /// The user's dictionary, for the prompts.
        var vocabulary: [String]
        /// The name of the file the call was made from (`CallRecord.file`): it's asked about as a recording of
        /// anything (`CallPrompts.file`), not as a call this app recorded. nil for a recorded call.
        var file: String?

        init(remote: URL?, mic: URL?, remoteSamples: Int, micSamples: Int, mutes: [CallInterval], userName: String?,
             service: String?, answers: URL? = nil, callID: UUID? = nil, vocabulary: [String] = [], file: String? = nil) {
            self.vocabulary = vocabulary
            self.file = file
            self.remote = remote
            self.mic = mic
            self.remoteSamples = remoteSamples
            self.micSamples = micSamples
            self.mutes = mutes
            self.userName = userName
            self.service = service
            self.answers = answers
            self.callID = callID
            self.file = file
        }
    }

    struct Outcome: Sendable {
        var transcript: CallTranscript
        var costUSD: Double?
        /// Where the transcript may stop short, on the call's clock: the end of what a cut-off answer had, when asking
        /// for the rest didn't work.
        var cutOffAt: TimeInterval?
        /// Stretches, on the call's clock, an answer left out and a request of their own failed to fill in.
        var missedSpeech: [CallInterval] = []
        /// Requests sent (one per chunk), and chunks left out as silent.
        var requests = 0
        var skippedSilent = 0
        /// More requests, for speech a chunk's answer left out (`resume`).
        var resumed = 0
        /// The sample of the person's voice each request carried, pauses included; nil without one.
        var sampleSeconds: TimeInterval?
        /// What the call was about; nil with no speech, or when it failed (`summaryError` says why).
        var summary: CallSummary?
        var summaryError: String?
        /// Each request that answered, in order.
        var runs: [CallRun] = []
        /// Numbered speakers a later part gave a name, "Speaker 1" → "Александр": the transcript has the names.
        var renamed: [String: String] = [:]
    }

    struct SummaryOutcome: Sendable {
        var summary: CallSummary
        var costUSD: Double?
        var run: CallRun?
    }

    enum Failure: Error, LocalizedError, Equatable {
        /// An answer with something in it and nothing readable as a transcript: `lines` lines, none of them a phrase.
        case unreadableAnswer(chunk: Int, chunks: Int, lines: Int)
        /// A summary's answer without any of its blocks whole.
        case noSummary

        var errorDescription: String? {
            switch self {
            case .unreadableAnswer(let chunk, let chunks, let lines):
                let part = chunks > 1 ? " for part \(chunk) of \(chunks)" : ""
                let none = lines == 1 ? "its one line" : "any of its \(lines) lines"
                return "Gemini’s answer\(part) wasn’t a transcript: \(Brand.name) couldn’t read \(none). "
                    + "The answer is kept with the call: Show in Finder, then the answers folder."
            case .noSummary:
                return "Gemini’s answer had no summary in it"
            }
        }

        var code: String {
            switch self {
            case .unreadableAnswer: "unreadableAnswer"
            case .noSummary: "noSummary"
            }
        }
    }

    /// Every chunk of at most `maxChunkSeconds`, both tracks mixed, one request at a time, with more requests for what
    /// a chunk's answer left out (`resume`), then the summary: from the answer of a call of one chunk, else (or when
    /// that answer had none of it, or more requests added to it) from `summarize`'s text-only request. Every request
    /// carries the sample of the person's voice (`voiceSample`) when the call has one.
    nonisolated static func run(_ plan: Plan, maxChunkSeconds: TimeInterval = maxChunkSeconds,
                                resume rules: ResumeRules = .default, send request: @escaping Send,
                                summarize: SendText? = nil, progress: CallProgress? = nil,
                                read: @Sendable (URL, Range<Int>) throws -> [Float],
                                log: DiagnosticLog = .shared) async throws -> Outcome {
        let send: Send = { audio, prompt, seconds, sample in
            try await CallProgress.counting(progress) { try await request(audio, prompt, seconds, sample) }
        }
        let total = max(plan.remote == nil ? 0 : plan.remoteSamples, plan.mic == nil ? 0 : plan.micSamples)
        let me = CallPrompts.speakerName(for: plan.userName)
        let ranges = chunks(totalSamples: total, maxSeconds: maxChunkSeconds)
        let call = plan.callID.map(shortID)
        // A file has no mic of its own to take the person's voice from.
        let sample = ranges.isEmpty || plan.file != nil ? nil : try await voiceSample(plan, read: read, log: log)
        log.event(.calls, "transcription.started", [
            "call": call, "chunks": ranges.count,
            "remote": plan.remote == nil ? nil : Double(plan.remoteSamples) / Recording.sampleRate,
            "mic": plan.mic == nil ? nil : Double(plan.micSamples) / Recording.sampleRate,
            "mutes": plan.mutes.count, "sample": sample?.seconds,
            "sampleStretches": sample?.spans.count,
        ])
        if let answers = plan.answers {
            // A Retry's answers replace the last try's.
            try? FileManager.default.removeItem(at: answers)
            try? FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
        }
        var segments: [CallTranscript.Segment] = []
        var costs: [Double] = []
        var roster: [String] = []
        var sides = CallSides(me: me)
        var outcome = Outcome(transcript: CallTranscript(segments: []))
        outcome.sampleSeconds = sample?.seconds
        // A call of one chunk is summed up in the same answer as its transcript.
        let inlineSummary = ranges.count == 1
        var summary: CallSummary?

        for (index, range) in ranges.enumerated() {
            try Task.checkCancellation()
            let chunk = index + 1
            let offset = Double(range.lowerBound) / Recording.sampleRate
            await progress?.startPart(chunk, of: ranges.count)
            let ahead = try await voices(plan, segments: segments, me: me, sample: sample, read: read, log: log)
            guard let audio = try await chunkAudio(plan, range, budget: ahead.budget, read: read) else {
                outcome.skippedSilent += 1
                log.event(.calls, "transcription.skipped", ["call": call, "chunk": chunk])
                await progress?.finishPart(chunk, transcript: CallTranscriptMerge.merge(segments, mutes: plan.mutes))
                continue
            }
            let prompt = Self.prompt(plan, me: me, roster: roster, local: sides.speakers, at: offset,
                                     seconds: audio.seconds, voiceSample: sample != nil, voices: ahead.voices,
                                     summary: inlineSummary)
            let started = ContinuousClock.now
            var text: String
            var result: CloudResult?
            do {
                let answered = try await send(audio.data, prompt, audio.seconds, ahead.data)
                result = answered
                text = answered.text
            } catch AppError.openRouterTruncated(let partial) {
                text = partial
            }
            let elapsed = started.duration(to: .now)
            outcome.requests += 1
            outcome.runs.append(CallRun(kind: .transcript, result: result, audioSeconds: audio.seconds, elapsed: elapsed))
            if let answers = plan.answers {
                let file = answers.appendingPathComponent("\(chunk)-mix.txt", isDirectory: false)
                do {
                    try Data(text.utf8).write(to: file, options: .atomic)
                } catch {
                    Log.engine.error("Couldn't keep a call's answer: \(error.localizedDescription, privacy: .public)")
                }
            }
            let named = CallVoices.names(in: text)
            let parsed = CallTranscriptParser.parse(named.rest, side: .remote, duration: audio.seconds,
                                                    defaultSpeaker: plan.file == nil ? nil : CallPrompts.firstSpeaker,
                                                    speakers: [me] + roster)
            let truncated = result == nil
            costs += [result?.costUSD].compactMap { $0 }
            if inlineSummary { summary = CallSummaryParser.parse(text) }
            log.event(.calls, "transcription.request", [
                "call": call, "chunk": chunk, "chunks": ranges.count, "audio": audio.seconds,
                "chars": text.count, "format": parsed.format.rawValue, "phrases": parsed.segments.count,
                "skipped": parsed.skipped, "finish": truncated ? "length" : result?.finishReason,
                "cost": result?.costUSD, "seconds": Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18, "sample": sample?.seconds,
                "summaryBlocks": inlineSummary ? CallSummaryParser.blocksFound(in: text) : nil,
            ])
            if parsed.format == .unreadable, !truncated {
                throw Failure.unreadableAnswer(chunk: chunk, chunks: ranges.count, lines: parsed.skipped)
            }
            var said = parsed.segments.map { segment -> CallTranscript.Segment in
                var segment = segment
                segment.side = sides.side(of: segment.speaker)
                return segment
            }
            func rename(_ names: [String: String]) {
                let renames = CallVoices.renames(names, roster: roster, me: me)
                guard !renames.isEmpty else { return }
                log.event(.calls, "transcription.named", ["call": call, "chunk": chunk, "speakers": renames.count])
                for index in segments.indices { segments[index].speaker = renames[segments[index].speaker] ?? segments[index].speaker }
                for index in said.indices { said[index].speaker = renames[said[index].speaker] ?? said[index].speaker }
                roster = roster.map { renames[$0] ?? $0 }
                outcome.renamed.merge(renames) { old, _ in old }
            }
            rename(named.names)
            roster = Self.roster(roster, adding: said)
            // An answer that stopped early, was cut off, or left a long stretch out, while the audio there has
            // speech: asked again for that stretch.
            if truncated || !said.isEmpty {
                let chunkPart = Chunk(number: chunk, range: range, seconds: audio.seconds, voiced: audio.voiced)
                let resumed = try await resume(said, cutOff: truncated, in: chunkPart, plan: plan, rules: rules,
                                               me: me, roster: &roster, sides: &sides, sample: sample,
                                               before: segments,
                                               chunks: ranges.count, send: send, read: read, log: log)
                said = resumed.segments
                // An answer's own summary that stays has the names it was written with.
                if resumed.added > 0 || !inlineSummary { rename(resumed.names) }
                costs += resumed.costs
                outcome.runs += resumed.runs
                outcome.resumed += resumed.requests
                // The summary in this answer is of what it had: the whole transcript is summed up on its own.
                if resumed.added > 0, summarize != nil { summary = nil }
                if let cut = resumed.cutOffAt {
                    let reached = offset + cut
                    outcome.cutOffAt = min(outcome.cutOffAt ?? reached, reached)
                    Log.engine.error("A call's answer was cut off at \(CallPrompts.clock(reached), privacy: .public)")
                }
                outcome.missedSpeech += resumed.missed.map {
                    CallInterval(start: offset + $0.start, end: offset + $0.end)
                }
            }
            segments += said.map { $0.shifted(by: offset) }
            await progress?.finishPart(chunk, transcript: CallTranscriptMerge.merge(segments, mutes: plan.mutes))
        }
        outcome.transcript = CallTranscriptMerge.merge(segments, mutes: plan.mutes)
        if !outcome.transcript.segments.isEmpty {
            if let summary {
                outcome.summary = summary
            } else if let summarize {
                do {
                    await progress?.startSummary()
                    let summed = try await Self.summarize(outcome.transcript, me: me, service: plan.service,
                                                          file: plan.file, answers: plan.answers, sendText: summarize,
                                                          progress: progress, log: log, callID: plan.callID,
                                                          vocabulary: plan.vocabulary)
                    outcome.summary = summed.summary
                    costs += [summed.costUSD].compactMap { $0 }
                    if let run = summed.run { outcome.runs.append(run) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The transcript stands: Summarize tries again.
                    Log.engine.error("Call summary failed: \(String(describing: error), privacy: .public)")
                    log.event(.calls, "summary.failed", ["call": call, "error": code(of: error)])
                    outcome.summaryError = error.localizedDescription
                }
            } else if inlineSummary {
                outcome.summaryError = Failure.noSummary.localizedDescription
            }
        }
        outcome.costUSD = costs.isEmpty ? nil : costs.reduce(0, +)
        return outcome
    }

    /// The summary of `transcript` from one text-only request, its answer kept as `answers/summary.txt`. Throws the
    /// request's failure, or `Failure.noSummary` for an answer without any of the blocks whole; a cut-off answer is
    /// read as far as it goes. `file`: the call was made from that file, and is summed up as a recording of anything.
    nonisolated static func summarize(_ transcript: CallTranscript, me: String, service: String?, file: String? = nil,
                                      answers: URL?, sendText: SendText, progress: CallProgress? = nil,
                                      log: DiagnosticLog,
                                      callID: UUID?, vocabulary: [String] = []) async throws -> SummaryOutcome {
        let call = callID.map(shortID)
        let text = CallSummaryPrompt.transcript(transcript)
        let started = ContinuousClock.now
        var answer: String
        var result: CloudResult?
        let prompt = file.map { CallSummaryPrompt.text(me: me, file: $0) } ?? CallSummaryPrompt.text(me: me, service: service)
        do {
            let answered = try await CallProgress.counting(progress) {
                try await sendText(text, UserDictionary.prompt(prompt, with: vocabulary, heard: false))
            }
            result = answered
            answer = answered.text
        } catch AppError.openRouterTruncated(let partial) {
            answer = partial
        }
        let elapsed = started.duration(to: .now)
        if let answers {
            do {
                try FileManager.default.createDirectory(at: answers, withIntermediateDirectories: true)
                try Data(answer.utf8).write(to: answers.appendingPathComponent("summary.txt", isDirectory: false),
                                            options: .atomic)
            } catch {
                Log.engine.error("Couldn't keep a call's summary answer: \(error.localizedDescription, privacy: .public)")
            }
        }
        let summary = CallSummaryParser.parse(answer)
        log.event(.calls, "summary.request", [
            "call": call, "phrases": transcript.segments.count, "chars": text.count, "answerChars": answer.count,
            "blocks": CallSummaryParser.blocksFound(in: answer), "tasks": summary?.tasks.count,
            "finish": result == nil ? "length" : result?.finishReason, "cost": result?.costUSD,
            "seconds": Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18,
        ])
        guard let summary else { throw Failure.noSummary }
        return SummaryOutcome(summary: summary, costUSD: result?.costUSD,
                              run: CallRun(kind: .summary, result: result, elapsed: elapsed))
    }

    /// The chunk as one request's .m4a within `budget` (base64 bytes), or nil when it has no speech worth sending; with
    /// where in it there's speech, to tell what its answer left out (`resume`).
    private nonisolated static func chunkAudio(
        _ plan: Plan, _ range: Range<Int>, budget: Int, read: @Sendable (URL, Range<Int>) throws -> [Float]
    ) async throws -> (data: Data, seconds: TimeInterval, voiced: VoicedFrames)? {
        guard !range.isEmpty else { return nil }
        let samples = try mixed(plan, range, read: read)
        let speech = SpeechAnalyzer.stats(for: samples)
        guard !speech.isSilent, speech.voicedSeconds >= minimumVoicedSeconds else { return nil }
        let voiced = VoicedFrames(samples)
        let data = try await Task.detached(priority: .userInitiated) {
            try CloudAudio.forChat(samples, budget: budget)
        }.value
        return (data, Double(samples.count) / Recording.sampleRate, voiced)
    }

    /// The system prompt of a request for `seconds` of the call from `start` (on the call's clock): a call's
    /// (`CallPrompts.call`, with the mutes in that stretch), or a file's (`CallPrompts.file`),
    /// with the dictionary.
    private nonisolated static func prompt(_ plan: Plan, me: String, roster: [String], local: [String],
                                           at start: TimeInterval, seconds: TimeInterval, voiceSample: Bool,
                                           voices: [CallVoices.Voice], summary: Bool) -> String {
        let mutes = plan.mutes.compactMap { mute -> CallInterval? in
            guard mute.overlap(start, start + seconds) > 0 else { return nil }
            return CallInterval(start: max(0, mute.start - start), end: min(seconds, mute.end - start))
        }
        return UserDictionary.prompt(
            plan.file.map { CallPrompts.file(name: $0, me: me, roster: roster, voices: voices, summary: summary) }
                ?? CallPrompts.call(me: me, service: plan.service, roster: roster, local: local, mutes: mutes,
                                    seconds: seconds, voiceSample: voiceSample, voices: voices,
                                    summary: summary),
            with: plan.vocabulary, heard: true)
    }

    // MARK: What an answer left out

    /// When a chunk's answer is taken to have left speech out, and how it's asked for again (`resume`). Gemini 3.8
    /// Flash sometimes ends its answer as if done (finish "stop", not cut off) long before its audio ends: a 40-minute
    /// chunk written out to 21:13, a Slack call without its last minutes.
    struct ResumeRules: Sendable {
        /// An answer whose last phrase ends at least this long before its chunk does, with at least `tailVoiced` of
        /// speech after it, stopped early. A call's last minute rarely holds 20 s of voice nobody wrote down; a minute
        /// of hold music or room noise after the last words rarely does either, and it's a cheap request if it does.
        var tailSeconds: TimeInterval = 60
        var tailVoiced: TimeInterval = 20
        /// A stretch at least this long with no phrase in it, from the chunk's start or between two phrases, with at
        /// least `gapVoiced` of speech, was left out. Longer than the end's: a pause mid-call (a shared screen, a
        /// video, someone reading) is more often real.
        var gapSeconds: TimeInterval = 120
        var gapVoiced: TimeInterval = 30
        /// The request for a stretch starts this long before it (and, for a gap, ends this long after), so the
        /// phrase cut at its edge is heard whole; what it writes of the phrases around it is left out.
        var lead: TimeInterval = 5
        /// Requests for one stretch, each one going on from where the one before stopped, as long as each brings a
        /// phrase.
        var rounds = 3
        /// Requests for what one chunk's answer left out, all stretches together: a bound on what it costs.
        var maxRequests = 6
        /// A phrase a request writes again with words already in the transcript within this long of it, its times
        /// apart (a long chunk's times can drift), is left out; only phrases of `echoCharacters` letters and digits
        /// or more, so a second "Да." stays.
        var echoSeconds: TimeInterval = 300
        var echoCharacters = 12

        static let `default` = ResumeRules()
    }

    /// A stretch of a chunk, on the chunk's clock, that its answer has no phrase in though it holds speech.
    struct Stretch: Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        /// Up to the chunk's end: the answer stopped early. Else a gap before the first phrase or between two.
        var isTail: Bool
    }

    /// A chunk being transcribed: its number, its samples on the call's, its length, and where it has speech.
    struct Chunk: Sendable {
        var number: Int
        var range: Range<Int>
        var seconds: TimeInterval
        var voiced: VoicedFrames
    }

    /// The first stretch from `cursor` on (chunk's clock) that `segments` leave out though it holds enough speech
    /// (`ResumeRules`), the gaps before the end; nil when there's none.
    nonisolated static func untranscribed(_ segments: [CallTranscript.Segment], seconds: TimeInterval,
                                          voiced: VoicedFrames, rules: ResumeRules,
                                          from cursor: TimeInterval = 0) -> Stretch? {
        guard !segments.isEmpty else { return nil }
        var reach: TimeInterval = 0
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            if reach >= cursor,
               let gap = worthAsking(Stretch(start: reach, end: segment.start, isTail: false), voiced, rules) {
                return gap
            }
            reach = max(reach, segment.end)
        }
        guard reach >= cursor else { return nil }
        return worthAsking(Stretch(start: reach, end: seconds, isTail: true), voiced, rules)
    }

    /// `stretch` when it's long enough and holds enough speech for its kind.
    private nonisolated static func worthAsking(_ stretch: Stretch, _ voiced: VoicedFrames,
                                                _ rules: ResumeRules) -> Stretch? {
        let (length, speech) = stretch.isTail
            ? (rules.tailSeconds, rules.tailVoiced) : (rules.gapSeconds, rules.gapVoiced)
        guard stretch.end - stretch.start >= length,
              voiced.seconds(from: stretch.start, to: stretch.end) >= speech else { return nil }
        return stretch
    }

    /// What `resume` came back with: all the chunk's phrases (on its clock), what the requests cost, how many went,
    /// and how many phrases they added.
    struct Resumed: Sendable {
        var segments: [CallTranscript.Segment]
        var costs: [Double] = []
        var runs: [CallRun] = []
        var requests = 0
        var added = 0
        /// Where the chunk's transcript may stop short (on its clock): an answer was cut off by its token limit, and
        /// asking for the rest didn't work. nil when it did, or nothing was cut off.
        var cutOffAt: TimeInterval?
        /// Stretches (on the chunk's clock) still left out because their request failed: the one that failed, and
        /// any after it the chunk would have asked for.
        var missed: [CallInterval] = []
        /// Names the answers gave numbered speakers (`CallVoices.names`).
        var names: [String: String] = [:]
    }

    /// An answer cut off by its token limit: where it reached, and its last phrase, which may stop mid-word. The rest
    /// is asked for from that phrase's start, and what comes back from there takes its place.
    private struct CutOff {
        var reach: TimeInterval
        var last: CallTranscript.Segment?
    }

    /// The chunk's phrases (`said`, on its clock) with what its answer left out asked for again: each stretch with
    /// speech and no phrase (`untranscribed`), in order, in a request of its own with the same prompt as the chunk's
    /// (a call's or a file's, without the summary; with the person's mic phrases or the sample of their voice, as the
    /// chunk had) and the speakers named so far, from a few seconds before it; then again from where that answer
    /// stopped, while each brings a phrase (`ResumeRules.rounds`). A new phrase counts only when its middle falls in
    /// the stretch: what it writes again of the phrases around it is already there. `cutOff`: the chunk's answer ran
    /// out of tokens, so its rest is asked for first, from the start of its last phrase, whatever its length; an
    /// answer for a stretch that runs out goes on the same way. Answers are kept as `<chunk>-mix-rest-<n>.txt`, and
    /// each request is logged (`transcription.resumed`), never what was said. A request that fails leaves the chunk as
    /// far as it got, the transcript standing, and says where it may stop short (`Resumed.cutOffAt`) or what it may
    /// miss (`Resumed.missed`). `chunks`: how many the call has, for the prompt.
    nonisolated static func resume(
        _ said: [CallTranscript.Segment], cutOff: Bool = false, in chunk: Chunk, plan: Plan, rules: ResumeRules,
        me: String, roster: inout [String], sides: inout CallSides, sample: CallVoiceSample.Sample?,
        before: [CallTranscript.Segment] = [], chunks: Int = 1, send: Send,
        read: @Sendable (URL, Range<Int>) throws -> [Float], log: DiagnosticLog
    ) async throws -> Resumed {
        let call = plan.callID.map(shortID)
        let offset = Double(chunk.range.lowerBound) / Recording.sampleRate
        var resumed = Resumed(segments: said)
        var cut: CutOff?
        var forced: Stretch?
        /// The voices so far, made for the first request.
        var ahead: Ahead?
        if cutOff {
            let last = said.max { $0.start < $1.start }
            cut = CutOff(reach: said.map(\.end).max() ?? 0, last: last)
            forced = Stretch(start: last?.start ?? 0, end: chunk.seconds, isTail: true)
        }
        var cursor: TimeInterval = 0
        scan: while resumed.requests < rules.maxRequests,
                    var stretch = forced ?? untranscribed(resumed.segments, seconds: chunk.seconds,
                                                          voiced: chunk.voiced, rules: rules, from: cursor) {
            forced = nil
            let end = stretch.end
            for _ in 0..<max(1, rules.rounds) {
                guard resumed.requests < rules.maxRequests else { break scan }
                try Task.checkCancellation()
                resumed.requests += 1
                let from = max(0, stretch.start - rules.lead)
                let to = stretch.isTail ? chunk.seconds : min(chunk.seconds, stretch.end + rules.lead)
                let first = chunk.range.lowerBound
                let lower = first + Int((from * Recording.sampleRate).rounded())
                let upper = min(chunk.range.upperBound, first + Int((to * Recording.sampleRate).rounded()))
                let voicedSeconds = chunk.voiced.seconds(from: stretch.start, to: stretch.end)
                // On the call's clock: the audio asked about, and the speech in the stretch.
                var fields: [(String, (any DiagnosticValue)?)] = [
                    ("call", call), ("chunk", chunk.number),
                    ("kind", cut != nil ? "cutOff" : stretch.isTail ? "end" : "gap"),
                    ("from", offset + from), ("to", offset + to), ("voiced", voicedSeconds),
                ]
                func logged() {
                    log.event(.calls, "transcription.resumed", fields: fields.compactMap { key, value in
                        value.map { DiagnosticField(key, $0.diagnosticText) }
                    })
                }
                let started = ContinuousClock.now
                var text: String
                var result: CloudResult?
                let seconds: TimeInterval
                do {
                    let samples = try mixed(plan, lower..<max(lower, upper), read: read)
                    seconds = Double(samples.count) / Recording.sampleRate
                    let voices: Ahead
                    if let ahead {
                        voices = ahead
                    } else {
                        voices = try await Self.voices(
                            plan, segments: before + resumed.segments.map { $0.shifted(by: offset) }, me: me,
                            sample: sample, read: read, log: log)
                        ahead = voices
                    }
                    let budget = voices.budget
                    let data = try await Task.detached(priority: .userInitiated) {
                        try CloudAudio.forChat(samples, budget: budget)
                    }.value
                    let prompt = Self.prompt(plan, me: me, roster: roster, local: sides.speakers, at: offset + from,
                                             seconds: seconds, voiceSample: sample != nil, voices: voices.voices,
                                             summary: false)
                    do {
                        let answered = try await send(data, prompt, seconds, voices.data)
                        result = answered
                        text = answered.text
                    } catch AppError.openRouterTruncated(let partial) {
                        text = partial
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    Log.engine.error(
                        "A call's request for what an answer left out failed: \(String(describing: error), privacy: .public)")
                    fields.append(("error", code(of: error)))
                    logged()
                    // A cut-off answer's rest says where the transcript may stop; any other, what it may miss.
                    if cut == nil {
                        resumed.missed = missedStretches(after: stretch, in: resumed.segments, chunk: chunk,
                                                         rules: rules)
                    }
                    break scan
                }
                if let answers = plan.answers {
                    let file = answers.appendingPathComponent("\(chunk.number)-mix-rest-\(resumed.requests).txt",
                                                              isDirectory: false)
                    do {
                        try Data(text.utf8).write(to: file, options: .atomic)
                    } catch {
                        Log.engine.error("Couldn't keep a call's answer: \(error.localizedDescription, privacy: .public)")
                    }
                }
                let truncated = result == nil
                resumed.costs += [result?.costUSD].compactMap { $0 }
                resumed.runs.append(CallRun(kind: .more, result: result, audioSeconds: seconds,
                                            elapsed: started.duration(to: .now)))
                let named = CallVoices.names(in: text)
                resumed.names.merge(named.names) { old, _ in old }
                let parsed = CallTranscriptParser.parse(
                    named.rest, side: .remote, duration: seconds,
                    defaultSpeaker: plan.file == nil ? nil : CallPrompts.firstSpeaker, speakers: [me] + roster)
                // The last phrase of the cut-off answer before this one: this one's phrases from its start replace it.
                let replaced = cut?.last.flatMap { last in
                    resumed.segments.firstIndex(of: last).map { resumed.segments.remove(at: $0) }
                }
                let upTo = stretch.isTail ? TimeInterval.infinity : stretch.end
                let kept = parsed.segments.map { $0.shifted(by: from) }.filter { segment in
                    let middle = (segment.start + segment.end) / 2
                    return middle >= stretch.start && middle < upTo
                        && !isEcho(segment, of: resumed.segments, rules: rules)
                }.map { segment -> CallTranscript.Segment in
                    var segment = segment
                    segment.side = sides.side(of: segment.speaker)
                    return segment
                }
                // Nothing in its place: it stands.
                if kept.isEmpty, let replaced { resumed.segments.append(replaced) }
                let elapsed = started.duration(to: .now)
                fields += [
                    ("audio", seconds), ("chars", text.count), ("format", parsed.format.rawValue),
                    ("phrases", parsed.segments.count), ("kept", kept.count),
                    ("finish", truncated ? "length" : result?.finishReason), ("cost", result?.costUSD),
                    ("seconds", Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18),
                ]
                logged()
                resumed.segments += kept
                resumed.added += kept.count
                roster = Self.roster(roster, adding: kept)
                if truncated {
                    // This answer ran out of tokens too: on from its last phrase, as long as it got further.
                    let last = kept.max { $0.start < $1.start }
                    cut = CutOff(reach: kept.map(\.end).max() ?? cut?.reach ?? stretch.start, last: last ?? replaced)
                    guard let last, last.start > stretch.start else { break scan }
                    stretch = Stretch(start: last.start, end: stretch.end, isTail: stretch.isTail)
                    continue
                }
                cut = nil
                // Nothing new: Gemini heard nothing more there. Something: the rest of the stretch, if it still has
                // enough speech.
                guard let reached = kept.map(\.end).max(), reached > stretch.start,
                      let rest = worthAsking(Stretch(start: reached, end: stretch.end, isTail: stretch.isTail),
                                             chunk.voiced, rules)
                else { break }
                stretch = rest
            }
            // Out of rounds with an answer still cut off: the transcript stops there.
            if cut != nil { break }
            cursor = end
        }
        resumed.cutOffAt = cut?.reach
        return resumed
    }

    /// The stretch whose request failed and every one after it in the chunk that `untranscribed` would have asked
    /// for, on the chunk's clock: what the transcript may miss.
    private nonisolated static func missedStretches(after failed: Stretch, in segments: [CallTranscript.Segment],
                                                    chunk: Chunk, rules: ResumeRules) -> [CallInterval] {
        func interval(_ stretch: Stretch) -> CallInterval {
            CallInterval(start: stretch.start, end: stretch.isTail ? chunk.seconds : stretch.end)
        }
        var missed = [interval(failed)]
        var cursor = failed.isTail ? chunk.seconds : failed.end
        while let later = untranscribed(segments, seconds: chunk.seconds, voiced: chunk.voiced, rules: rules,
                                        from: cursor), later.end > cursor {
            missed.append(interval(later))
            cursor = later.end
        }
        return missed
    }

    /// `segment` says again, in the same words, a phrase of `segments` within `ResumeRules.echoSeconds` of it.
    private nonisolated static func isEcho(_ segment: CallTranscript.Segment, of segments: [CallTranscript.Segment],
                                           rules: ResumeRules) -> Bool {
        let words = gist(segment.text)
        guard words.count >= rules.echoCharacters else { return false }
        return segments.contains { abs($0.start - segment.start) <= rules.echoSeconds && gist($0.text) == words }
    }

    /// A phrase's letters and digits, lowercased: the same words however they're punctuated.
    private nonisolated static func gist(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }

    /// The sample of the person's voice every chunk's request carries (`CallVoiceSample`), the same for all of them;
    /// nil when the call has too little of it clean. A sample that can't be made leaves the requests without one, as before: it only helps.
    nonisolated static func voiceSample(_ plan: Plan, read: @Sendable (URL, Range<Int>) throws -> [Float],
                                        log: DiagnosticLog) async throws -> CallVoiceSample.Sample? {
        let call = plan.callID.map(shortID)
        do {
            guard let picked = try CallVoiceSample.make(plan, read: read) else {
                log.event(.calls, "transcription.sample", ["call": call, "sample": "none"])
                return nil
            }
            try Task.checkCancellation()
            let samples = picked.samples
            let data = try await Task.detached(priority: .userInitiated) { try CloudAudio.forChat(samples) }.value
            return CallVoiceSample.Sample(data: data, seconds: Double(samples.count) / Recording.sampleRate,
                                          spans: picked.spans)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.engine.error("Couldn't make a call's voice sample: \(error.localizedDescription, privacy: .public)")
            log.event(.calls, "transcription.sample", ["call": call, "sample": "failed", "error": code(of: error)])
            return nil
        }
    }

    /// What goes ahead of a request's audio, and the base64 bytes left for the audio: they share the request's budget.
    struct Ahead: Sendable {
        var data: Data?
        /// Whose voices are in it; empty when it's the person's sample alone, or nothing.
        var voices: [CallVoices.Voice] = []

        var budget: Int {
            OpenRouterClient.maxBase64Bytes - (data.map { OpenRouterClient.base64Length(ofByteCount: $0.count) } ?? 0)
        }
    }

    /// The voices of `segments`, everyone the call's transcript has so far (`CallVoices`); the person's sample alone
    /// while there's no one else to tell from it, and when the reel can't be made.
    private nonisolated static func voices(
        _ plan: Plan, segments: [CallTranscript.Segment], me: String, sample: CallVoiceSample.Sample?,
        read: @Sendable (URL, Range<Int>) throws -> [Float], log: DiagnosticLog
    ) async throws -> Ahead {
        let alone = Ahead(data: sample?.data)
        guard !segments.isEmpty else { return alone }
        let call = plan.callID.map(shortID)
        do {
            guard let made = try CallVoices.make(plan, segments: segments, person: sample.map { (me, $0.spans) },
                                                 read: read) else { return alone }
            try Task.checkCancellation()
            let data = try await Task.detached(priority: .userInitiated) { try CloudAudio.forChat(made.samples) }.value
            log.event(.calls, "transcription.voices", [
                "call": call, "voices": made.voices.count, "seconds": Double(made.samples.count) / Recording.sampleRate,
            ])
            return Ahead(data: data, voices: made.voices)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.engine.error("Couldn't make a call's voices: \(error.localizedDescription, privacy: .public)")
            log.event(.calls, "transcription.voices", ["call": call, "error": code(of: error)])
            return alone
        }
    }

    /// Samples `range` of the call as one track: each track's stretch read (a track over before it, or silent all
    /// through it, left out), the mic zeroed in the mutes (again: a call recorded before the journal did, or a mute
    /// noted late), both mixed (`CallMix.mix`).
    nonisolated static func mixed(_ plan: Plan, _ range: Range<Int>,
                                  read: @Sendable (URL, Range<Int>) throws -> [Float]) throws -> [Float] {
        func track(_ url: URL?, samples: Int) throws -> [Float]? {
            guard let url, range.lowerBound < samples else { return nil }
            let stretch = try read(url, range.clamped(to: 0..<samples))
            return stretch.contains { $0 != 0 } ? stretch : nil
        }
        let remote = try track(plan.remote, samples: plan.remoteSamples)
        var mic = try track(plan.mic, samples: plan.micSamples)
        if var samples = mic {
            CallMix.silence(&samples, first: range.lowerBound, mutes: plan.mutes)
            mic = samples.contains { $0 != 0 } ? samples : nil
        }
        return CallMix.mix(mic: mic, remote: remote, length: range.count)
    }

    /// Where a call of `totalSamples` is cut into requests: as few chunks as keep each within `maxSeconds`, all the
    /// same length, both tracks cut at the same places.
    nonisolated static func chunks(totalSamples: Int, maxSeconds: TimeInterval) -> [Range<Int>] {
        guard totalSamples > 0 else { return [] }
        let maxLength = max(1, Int(maxSeconds * Recording.sampleRate))
        let count = (totalSamples + maxLength - 1) / maxLength
        let length = (totalSamples + count - 1) / count
        return stride(from: 0, to: totalSamples, by: length).map { $0..<min(totalSamples, $0 + length) }
    }

    /// `roster` with the speakers of `segments` it doesn't have yet, in the order they speak.
    nonisolated static func roster(_ roster: [String], adding segments: [CallTranscript.Segment]) -> [String] {
        var names = roster
        for segment in segments where !names.contains(segment.speaker) { names.append(segment.speaker) }
        return names
    }
}

// MARK: - Sides

/// Which side of the call a speaker in the mixed answer is on: the person recording ("Sam", or "Me") and anyone in
/// the room with them ("Nearby 1") are this Mac's side, everyone else the other side. Kept per call, by the names the
/// model gave, which a rename on the call's page never changes, so a renamed speaker keeps their side.
struct CallSides: Sendable {
    let me: String
    /// This Mac's side's speakers so far, the person first.
    private(set) var speakers: [String]

    init(me: String) {
        self.me = me
        speakers = [me]
    }

    /// The person ("Me" too, whatever their name), or "Nearby" with a number.
    func isLocal(_ speaker: String) -> Bool {
        let name = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        if speakers.contains(name) { return true }
        if name.caseInsensitiveCompare(me) == .orderedSame || name.caseInsensitiveCompare("Me") == .orderedSame {
            return true
        }
        return name.range(of: #"^nearby(\s*\d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `speaker`'s side, remembered for the chunks after.
    mutating func side(of speaker: String) -> CallSide {
        guard isLocal(speaker) else { return .remote }
        if !speakers.contains(speaker) { speakers.append(speaker) }
        return .local
    }
}

// MARK: - Prompts

/// The system prompt of a call's requests. English instructions; the transcript stays in the language spoken.
enum CallPrompts {
    /// What the person recording is called: their first name, else "Me".
    static func speakerName(for userName: String?) -> String {
        let name = userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Me" : name
    }

    /// What an answer with no speech in it says.
    static let noSpeech = "NO SPEECH"

    /// How the answer is written: the transcript alone, or (`summary`) the transcript, then the summary's blocks after
    /// it (`CallSummaryPrompt.blocks`). `subject` is what the audio is ("call", "recording"), and `firstSpeaker` how
    /// the first unnamed speaker is called, in the example line and the tasks' owners.
    static func format(summary: Bool, me: String = "Me", subject: String = "call",
                       firstSpeaker: String = "Participant 1") -> String {
        let lines = format.replacingOccurrences(of: "Participant 1:", with: "\(firstSpeaker):")
        guard summary else { return lines }
        return lines.replacingOccurrences(of: transcriptOnly, with: transcriptFirst)
            + "\n\nAfter the transcript, on a new line: "
            + CallSummaryPrompt.blocks(me: me, subject: subject, firstSpeaker: firstSpeaker)
            + " With no speech at all, answer only \(noSpeech), with no blocks."
    }

    /// How a file's first speaker not known by name is called; then "Speaker 2" and so on.
    static let firstSpeaker = "Speaker 1"

    private static let transcriptOnly = "Answer with only the transcript, nothing before or after it:"
    private static let transcriptFirst = "Answer with the transcript first, nothing before it:"

    static let format = """
        Answer with only the transcript, nothing before or after it: one line per phrase, in order, each line \
        [start-end] Speaker: what they said
        for example: [01:05-01:12] Participant 1: Да, слышу тебя хорошо.
        Times are MM:SS from the start of this audio (H:MM:SS from an hour on). Keep each phrase on its own single \
        line. Start a new line when the speaker changes, and split a long turn at a sentence end about every 30 \
        seconds. Write what is said in the language it's said in, never translated, with punctuation; leave out \
        stutters, false starts and filler sounds. Use straight quotes "like this", never «» or „“, and a plain hyphen \
        "-" where a dash goes, never a long dash (— or –). Leave out anything that isn't speech. With no speech at all, answer \
        \(noSpeech).
        """

    /// One chunk of the call, both sides mixed. `me` is the person recording; `roster`, the speakers of the chunks
    /// before, `local` the ones on this Mac's side; `mutes`, when the person was muted, from the chunk's start.
    /// `voiceSample`: the request's first audio is a sample of the person's voice (`CallVoiceSample`), the chunk the
    /// second, and the prompt says so first. `summary`: the answer sums up the call after its transcript (a call of one
    /// chunk).
    /// `voices`: the first audio holds the voices heard so far, the person's among them when it has a sample
    /// (`CallVoices`), in place of the person's alone.
    /// `seconds`, the chunk's length: mutes over `wholeMuteShare` of it say no voice is the person's.
    static func call(me: String, service: String?, roster: [String], local: [String] = [],
                     mutes: [CallInterval], seconds: TimeInterval? = nil, voiceSample: Bool = false,
                     voices: [CallVoices.Voice] = [], summary: Bool = false) -> String {
        let named = me != "Me"
        let who = named ? me : "The person who recorded it"
        var lines: [String] = []
        if !voices.isEmpty {
            lines.append(voicesParagraph(voices, subject: "call"))
        } else if voiceSample {
            lines.append(voiceSampleParagraph(me: me))
        }
        lines += [
            "\(voiceSample || !voices.isEmpty ? "The second audio" : "This audio") is a recording of a call"
                + "\(service.map { " on \($0)" } ?? ""), both sides mixed into one track: "
                + "the person who recorded it, on their own microphone, and the other participants, one or several, as "
                + "the call app played them, maybe with its codec's sound. People in the same room as the person who "
                + "recorded it may be heard too.",
            (named ? "The person who recorded it is \(me): call them \"\(me)\"." : "Call the person who recorded it \"Me\".")
                + " Theirs is usually the nearest, clearest voice. Call anyone else in the room with them \"Nearby 1\", "
                + "\"Nearby 2\" and so on.",
            "\(who) may not speak at all in this call: they may be muted or only listening. Name a voice "
                + "\(named ? me : "\"Me\"") only when "
                + (voiceSample ? "it matches the sample or the conversation makes it clear" : "the conversation makes it clear")
                + "; when unsure, it's one of the other participants.",
            "Tell the other participants apart. Name one by their name when the call makes it clear: they introduce "
                + "themselves, or someone addresses them by name and they answer (\"Аня, ты как?\" then Аня speaks). "
                + "Otherwise call them \"Participant 1\", \"Participant 2\" and so on, in the order they first speak. "
                + "One person keeps one name all through.",
            "If \(named ? me : "the person who recorded it") used speakers rather than headphones, the other "
                + "participants may be heard twice, a moment apart: write each phrase once.",
        ]
        if let seconds, seconds > 0,
           mutes.reduce(0, { $0 + $1.overlap(0, seconds) }) >= wholeMuteShare * seconds {
            lines.append("\(who) was muted for the whole call: no voice in it is \(named ? me : "\"Me\"").")
        } else if !mutes.isEmpty {
            let spans = mutes.map { "\(clock($0.start)) to \(clock($0.end))" }.joined(separator: ", ")
            lines.append("\(named ? me : "The person who recorded it") was muted in the call during \(spans). Their "
                         + "microphone is silent then: any voice heard then is one of the other participants, never "
                         + "\"\(me)\".")
        }
        if !roster.isEmpty {
            let names = roster.map { name in
                guard local.contains(name) else { return name }
                return name == me ? "\(name) (who recorded the call)" : "\(name) (in the room with \(named ? me : "them"))"
            }
            lines.append("Earlier in this call these speakers were heard: \(names.joined(separator: ", ")). "
                         + "Use the same names for the same voices; number new ones after them.")
        }
        lines.append(format(summary: summary, me: me))
        if let names = voicesNames(voices) { lines.append(names) }
        return lines.joined(separator: "\n\n")
    }

    /// One chunk of a recording from a file (`name`), dropped on Calls: not a call this app recorded, so nothing is
    /// known of who is in it. It may be a call, an interview, a meeting or a lecture, with one voice or several, and
    /// `me` (the person using the app) may or may not be one of them: a voice is theirs only when the conversation makes
    /// it clear. No sample of their voice, no mutes. `roster`: the speakers of the chunks before. `summary`: the
    /// answer sums it up after its transcript (a file of one chunk).
    static func file(name: String, me: String, roster: [String], voices: [CallVoices.Voice] = [],
                     summary: Bool = false) -> String {
        let named = me != "Me"
        let them = named ? me : "\"Me\""
        var lines = voices.isEmpty ? [] : [voicesParagraph(voices, subject: "recording")]
        lines += [
            "\(voices.isEmpty ? "This audio" : "The second audio") is a recording from the file \"\(name)\". It may be a call, an interview, a meeting, a lecture "
                + "or anything else people say, with one speaker or several, recorded on one microphone or mixed from "
                + "a call.",
            (named ? "The person who asked for this transcript is \(me)." : "Call the person who asked for this "
                + "transcript \"Me\".")
                + " They may be one of the speakers, or not be in it at all. Name a voice \(them) only when the "
                + "conversation makes it clear it's them"
                + (named ? " (someone calls them \(me) and they answer, or they say who they are)" : "")
                + "; when unsure, it's one of the other speakers.",
            "Tell the speakers apart. Name one by their name when the recording makes it clear: they introduce "
                + "themselves, or someone addresses them by name and they answer (\"Аня, ты как?\" then Аня speaks). "
                + "Otherwise call them \"\(firstSpeaker)\", \"Speaker 2\" and so on, in the order they first speak. "
                + "One person keeps one name all through.",
        ]
        if !roster.isEmpty {
            lines.append("Earlier in this recording these speakers were heard: \(roster.joined(separator: ", ")). "
                         + "Use the same names for the same voices; number new ones after them.")
        }
        lines.append(format(summary: summary, me: me, subject: "recording", firstSpeaker: firstSpeaker))
        if let names = voicesNames(voices) { lines.append(names) }
        return lines.joined(separator: "\n\n")
    }

    /// Mutes over this share of a chunk count as the whole of it: a mute noticed a moment late, or let go just
    /// before the end.
    static let wholeMuteShare = 0.95

    /// What the request's first audio is when it holds the voices heard so far, and where each one is.
    static func voicesParagraph(_ voices: [CallVoices.Voice], subject: String) -> String {
        let list = voices.map { "\(clock($0.start))-\(clock($0.end.rounded(.up))) \($0.speaker)" }.joined(separator: "\n")
        return "You get two audios. The first holds samples of the voices heard earlier in this \(subject), one speaker "
            + "after another:\n\(list)\n"
            + "Listen to it first and use it to recognize them: in the transcript the same voice has the same name, "
            + "whoever speaks first here, and a voice that isn't in it is someone new. Don't transcribe the first audio, "
            + "nothing in it goes in the transcript. The second audio is another part of the \(subject): transcribe only "
            + "that one. Times are from the start of the second audio."
    }

    /// How the answer says whose voice a numbered one is, when there's a numbered one: the app renames them in the parts
    /// before (`CallVoices.names`).
    static func voicesNames(_ voices: [CallVoices.Voice]) -> String? {
        guard let numbered = voices.first(where: { CallVideoNames.isGeneric($0.speaker) })?.speaker else { return nil }
        return "If this part makes it clear what \(numbered), or another numbered speaker from the first audio, is called, "
            + "still write \(numbered) in the transcript, and add one line after it, the only thing that may follow the "
            + "transcript: NAME: \(numbered) = their name"
    }

    /// What the request's first audio is when a sample of the person's voice goes with the call.
    static func voiceSampleParagraph(me: String) -> String {
        let named = me != "Me"
        let whose = named ? "\(me)'s voice" : "the voice of the person who recorded the call (\"Me\")"
        let them = named ? me : "them"
        return "You get two audios. The first is a short sample of \(whose), recorded on their own microphone during "
            + "this call: a few moments when only they spoke, joined with short pauses. Use it only to recognize "
            + "\(them) in the call; don't transcribe it, nothing in it goes in the transcript. The second audio is the "
            + "call: transcribe only that one. Times are from the start of the second audio."
    }

    /// "MM:SS" ("H:MM:SS" from an hour on).
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Answers

/// Reads Gemini's answer into segments. The answer is a line per phrase, "[MM:SS-MM:SS] Speaker: text", read a line at
/// a time: a line that isn't one (a remark before or after, a code fence) is skipped and counted, never the whole
/// answer lost for it. It forgives what models do: "H:MM:SS", a fraction, plain seconds in brackets, no end time, a
/// dash of any kind, list markers and bold around the time or the name, a speaker named with a colon in it (known
/// from the speakers so far), every phrase on one line (`phrases(in:)`). The JSON array earlier builds asked for is
/// still read, and a malformed one (a quote not
/// escaped, an answer cut off) gives up only the objects that are broken.
enum CallTranscriptParser {
    /// How the answer was read.
    enum Format: String, Sendable {
        /// A line per phrase.
        case lines
        /// The JSON array.
        case json
        /// A JSON array that didn't parse whole: its objects one by one.
        case salvaged
        /// Nothing said: an empty answer, "[]", "NO SPEECH".
        case empty
        /// Something, and nothing readable in it.
        case unreadable
    }

    struct Parsed: Sendable {
        var segments: [CallTranscript.Segment]
        var format: Format
        /// Lines (or JSON objects) that held something and couldn't be read.
        var skipped: Int
    }

    /// The answer's phrases; throws `CallTranscriber.Failure.unreadableAnswer` for an answer with nothing readable.
    static func segments(from answer: String, side: CallSide, duration: TimeInterval, defaultSpeaker: String? = nil,
                         speakers: [String] = []) throws -> [CallTranscript.Segment] {
        let parsed = parse(answer, side: side, duration: duration, defaultSpeaker: defaultSpeaker, speakers: speakers)
        if parsed.format == .unreadable {
            throw CallTranscriber.Failure.unreadableAnswer(chunk: 1, chunks: 1, lines: parsed.skipped)
        }
        return parsed.segments
    }

    /// The answer read as well as it can be. `speakers` are names already known, matched first: one with a colon in
    /// it is still one name.
    static func parse(_ answer: String, side: CallSide, duration: TimeInterval, defaultSpeaker: String? = nil,
                      speakers: [String] = []) -> Parsed {
        // The summary's blocks after the transcript (`CallSummaryParser`) are no part of it.
        let answer = CallSummaryParser.transcriptPart(of: answer)
        let fallback = defaultSpeaker ?? (side == .remote ? "Participant 1" : "Me")
        let known = (speakers + [defaultSpeaker].compactMap { $0 }).filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        let byLine = lines(answer, known: known)
        if !byLine.items.isEmpty {
            return Parsed(segments: finish(byLine.items, side: side, duration: duration, fallback: fallback),
                          format: .lines, skipped: byLine.skipped)
        }
        if answer.contains("{"), let json = json(answer), !json.items.isEmpty {
            return Parsed(segments: finish(json.items, side: side, duration: duration, fallback: fallback),
                          format: json.format, skipped: json.skipped)
        }
        if saysNothing(answer) { return Parsed(segments: [], format: .empty, skipped: 0) }
        return Parsed(segments: [], format: .unreadable, skipped: max(1, byLine.skipped))
    }

    /// One phrase as read, before its times are settled.
    struct Item: Equatable {
        var start: TimeInterval?
        var end: TimeInterval?
        /// nil: the line named nobody (the speaker before, else the side's default).
        var speaker: String?
        var text: String
    }

    // MARK: Lines

    private static let time = #"\d{1,2}(?::\d{1,2}){1,2}(?:[.,]\d+)?|\d+(?:[.,]\d+)?s?"#
    /// An optional list marker and bold, the time in brackets (or bare when it has a colon), then the rest.
    private static let linePattern = try! NSRegularExpression(pattern:
        #"^(?:[-*•>]\s+|\d{1,3}[.)]\s+)?(?:\*\*|__)?\s*([\[(])?\s*("# + time + #")(?:\s*(?:-|–|—|~|→|to|\.\.)\s*("#
        + time + #"))?\s*([\])])?(?:\*\*|__)?\s*(.*)$"#)

    static func lines(_ answer: String, known: [String]) -> (items: [Item], skipped: Int) {
        var items: [Item] = []
        var skipped = 0
        for raw in answer.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            for piece in phrases(in: String(raw), known: known) {
                let line = piece.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("```") || isNoSpeech(line) { continue }
                guard var phrase = item(line, known: known) else {
                    skipped += 1
                    continue
                }
                // A line with a time and nothing said: nothing to keep, nothing wrong.
                guard !phrase.text.isEmpty else { continue }
                if phrase.speaker == nil { phrase.speaker = items.last?.speaker }
                items.append(phrase)
            }
        }
        return (items, skipped)
    }

    /// A clock time, "MM:SS" or "H:MM:SS", maybe with a fraction.
    private static let clockTime = #"\d{1,2}(?::\d{1,2}){1,2}(?:[.,]\d+)?"#
    /// Two clock times in square brackets, "[00:04-00:07]": where a phrase may start inside a line.
    private static let phraseStart = try! NSRegularExpression(pattern:
        #"\[\s*(?:"# + clockTime + #")\s*(?:-|–|—|~|→|to|\.\.)\s*(?:"# + clockTime + #")\s*\]"#)
    /// What may go before a line's own first phrase: a list marker, bold.
    private static let lineLead = try! NSRegularExpression(
        pattern: #"^\s*(?:[-*•>]\s+|\d{1,3}[.)]\s+)?(?:\*\*|__)?\s*$"#)

    /// A line cut where each of its phrases starts. Gemini sometimes writes the whole transcript on one line:
    /// "[00:00-00:03] Participant 1: Нормально. [00:04-00:07] Матвей: А у тебя?". A phrase starts inside a line only at
    /// a start and end time in square brackets followed by a speaker and a colon, so brackets in what was said
    /// ("[смеётся]", or times in brackets with no name after them) stay in the text. Bold just before the times, and a
    /// list marker before that, go with the phrase they open.
    static func phrases(in line: String, known: [String]) -> [String] {
        let ns = line as NSString
        let matches = phraseStart.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [line] }
        var cuts: [Int] = []
        for (index, match) in matches.enumerated() {
            let after = NSMaxRange(match.range)
            let next = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
            let rest = ns.substring(with: NSRange(location: after, length: max(0, next - after)))
            guard speakerAndText(rest, known: known).0 != nil else { continue }
            let cut = phraseOpening(at: match.range.location, in: ns)
            // The line's own first phrase, a list marker or bold before it at most: no cut.
            let before = ns.substring(to: cut)
            let whole = NSRange(location: 0, length: (before as NSString).length)
            guard lineLead.firstMatch(in: before, range: whole) == nil else { continue }
            if cut > (cuts.last ?? 0) { cuts.append(cut) }
        }
        guard !cuts.isEmpty else { return [line] }
        var pieces: [String] = []
        var start = 0
        for cut in cuts {
            pieces.append(ns.substring(with: NSRange(location: start, length: cut - start)))
            start = cut
        }
        pieces.append(ns.substring(from: start))
        return pieces
    }

    /// Where the phrase whose times open at `bracket` starts: with the bold just before them ("**[00:04-00:07]
    /// Аня:**"), and a list marker before that ("- [00:04-00:07]").
    private static func phraseOpening(at bracket: Int, in line: NSString) -> Int {
        func isSpace(_ index: Int) -> Bool {
            Unicode.Scalar(line.character(at: index)).map(CharacterSet.whitespaces.contains) ?? false
        }
        var start = bracket
        if start >= 2, ["**", "__"].contains(line.substring(with: NSRange(location: start - 2, length: 2))) {
            start -= 2
        }
        var marker = start
        while marker > 0, isSpace(marker - 1) { marker -= 1 }
        guard marker > 0, marker < start, "-*•>".utf16.contains(line.character(at: marker - 1)),
              marker == 1 || isSpace(marker - 2) else { return start }
        return marker - 1
    }

    /// "[01:05-01:12] Аня: Да." as a phrase; nil for a line that isn't one.
    static func item(_ line: String, known: [String]) -> Item? {
        let ns = line as NSString
        guard let match = linePattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        func group(_ index: Int) -> String? {
            let range = match.range(at: index)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
        let opened = group(1) != nil, closed = group(4) != nil
        guard let startText = group(2), opened == closed else { return nil }
        // A bare number is a time only in brackets: "2. Item" or "2024 was..." isn't.
        guard opened || startText.contains(":") else { return nil }
        guard let start = seconds(startText) else { return nil }
        let end = group(3).flatMap { seconds($0) }
        let (speaker, text) = speakerAndText(group(5) ?? "", known: known)
        return Item(start: start, end: end, speaker: speaker, text: text)
    }

    /// "Аня: Да, слышу" → ("Аня", "Да, слышу"); a known name first, so "HR: Аня: Привет" with "HR: Аня" known is
    /// her. Without a name before a colon, all of it is the text.
    static func speakerAndText(_ rest: String, known: [String]) -> (String?, String) {
        var rest = rest.trimmingCharacters(in: .whitespaces)
        // "[00:01-00:03] - Аня: …", "[00:01-00:03]: Аня: …".
        for mark in ["- ", "– ", "— ", ": "] where rest.hasPrefix(mark) {
            rest = String(rest.dropFirst(mark.count)).trimmingCharacters(in: .whitespaces)
        }
        let unbolded = rest.drop { $0 == "*" || $0 == "_" }
        for name in known where unbolded.hasPrefix(name) {
            let after = unbolded.dropFirst(name.count).drop { $0 == "*" || $0 == "_" || $0 == " " }
            if after.first == ":" { return (name, cleanText(after.dropFirst())) }
        }
        guard let colon = rest.firstIndex(of: ":") else { return (nil, cleanText(Substring(rest))) }
        let name = rest[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "*_ \t"))
        let words = name.split(separator: " ").count
        let opensLikeText = name.first.map { "[(«\"“'".contains($0) } ?? true
        guard !name.isEmpty, name.count <= 60, words <= 6, !opensLikeText else {
            return (nil, cleanText(Substring(rest)))
        }
        return (name, cleanText(rest[rest.index(after: colon)...]))
    }

    private static func cleanText(_ text: Substring) -> String {
        var text = text.trimmingCharacters(in: .whitespaces)
        // Bold the model closed after the name: "**Аня:** Привет".
        while text.hasPrefix("**") || text.hasPrefix("__") { text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        return text
    }

    private static func isNoSpeech(_ line: String) -> Bool {
        let bare = line.trimmingCharacters(in: CharacterSet(charactersIn: "[]().*_ "))
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return bare == "no speech" || bare.isEmpty
    }

    /// An answer that says nothing was said: empty, an empty fence, "[]", "NO SPEECH".
    private static func saysNothing(_ answer: String) -> Bool {
        answer.split(whereSeparator: \.isNewline).allSatisfy { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            return line.isEmpty || line.hasPrefix("```") || line == "[]" || isNoSpeech(line)
        }
    }

    // MARK: JSON

    private static let objectPattern = try! NSRegularExpression(pattern: #"\{[^{}]*\}"#)

    /// The JSON array, whole, else its objects one at a time.
    private static func json(_ answer: String) -> (items: [Item], format: Format, skipped: Int)? {
        if let open = answer.firstIndex(of: "["), let close = answer.lastIndex(of: "]"), open < close,
           let array = (try? JSONSerialization.jsonObject(with: Data(answer[open...close].utf8))) as? [Any] {
            let objects = array.compactMap { $0 as? [String: Any] }
            return (objects.compactMap(item), .json, array.count - objects.count)
        }
        let ns = answer as NSString
        var items: [Item] = []
        var skipped = 0
        for match in objectPattern.matches(in: answer, range: NSRange(location: 0, length: ns.length)) {
            let text = ns.substring(with: match.range)
            if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] {
                if let item = item(object) { items.append(item) }
            } else if let item = looseItem(text) {
                items.append(item)
            } else {
                skipped += 1
            }
        }
        return (items, .salvaged, skipped)
    }

    private static func item(_ object: [String: Any]) -> Item? {
        let text = (object["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        let speaker = (object["speaker"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Item(start: seconds(object["start"]), end: seconds(object["end"]),
                    speaker: speaker.flatMap { $0.isEmpty ? nil : $0 }, text: text)
    }

    private static let loosePattern = try! NSRegularExpression(pattern:
        #""(start|end|speaker|text)"\s*:\s*(?:"((?:[^\\]|\\.)*?)"\s*(?=,\s*"(?:start|end|speaker|text)"\s*:|\s*\})|(-?\d+(?:\.\d+)?))"#)

    /// An object JSON can't read for a quote the model didn't escape: `{"text": "Он сказал "да"", …}`. Each field is
    /// taken up to where the next field (or the object's end) starts.
    private static func looseItem(_ object: String) -> Item? {
        let ns = object as NSString
        var fields: [String: Any] = [:]
        for match in loosePattern.matches(in: object, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1))
            if match.range(at: 2).location != NSNotFound {
                let raw = ns.substring(with: match.range(at: 2))
                fields[key] = raw.replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\n"#, with: " ")
            } else if match.range(at: 3).location != NSNotFound {
                fields[key] = Double(ns.substring(with: match.range(at: 3))).map { NSNumber(value: $0) }
            }
        }
        return item(fields)
    }

    // MARK: Times

    /// Items as segments: an item without a start follows the one before, one without an end lasts until the next
    /// (at most 5 s), every time within the audio.
    private static func finish(_ items: [Item], side: CallSide, duration: TimeInterval,
                               fallback: String) -> [CallTranscript.Segment] {
        var placed: [(start: TimeInterval, end: TimeInterval?, speaker: String, text: String)] = []
        for item in items {
            let start = item.start ?? placed.last.map { $0.end ?? $0.start } ?? 0
            placed.append((start, item.end, item.speaker ?? fallback, item.text))
        }
        let limit = max(0, duration)
        return placed.enumerated().map { index, item in
            let start = min(max(0, item.start), limit)
            let next = placed.dropFirst(index + 1).first.map { min(max(0, $0.start), limit) }
            let end = min(max(start, item.end ?? next ?? min(limit, start + 5)), limit)
            return CallTranscript.Segment(start: start, end: max(start, end), side: side, speaker: item.speaker,
                                          text: item.text)
        }
    }

    /// "MM:SS", "H:MM:SS", "SS", with or without a fraction ("." or ","), an "s" after plain seconds, or a number.
    static func seconds(_ value: Any?) -> TimeInterval? {
        if let number = value as? NSNumber { return number.doubleValue }
        guard var text = (value as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: ",", with: ".")
        if text.hasSuffix("s"), !text.contains(":") { text.removeLast() }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }
}

/// Both sides' segments as one transcript.
enum CallTranscriptMerge {
    /// By start time (the other side first at the same moment: the mic's answer follows what it answers), each of the
    /// mic's segments marked when at least half of it, or its start for one with no length, fell in a mute.
    static func merge(_ segments: [CallTranscript.Segment], mutes: [CallInterval]) -> CallTranscript {
        let marked = segments.map { segment -> CallTranscript.Segment in
            var segment = segment
            guard segment.side == .local else { return segment }
            let length = segment.end - segment.start
            if length <= 0 {
                segment.duringMute = mutes.contains { $0.contains(segment.start) }
            } else {
                let muted = mutes.reduce(0) { $0 + $1.overlap(segment.start, segment.end) }
                segment.duringMute = muted >= length / 2
            }
            return segment
        }
        let ordered = marked.enumerated().sorted { lhs, rhs in
            if lhs.element.start != rhs.element.start { return lhs.element.start < rhs.element.start }
            if lhs.element.side != rhs.element.side { return lhs.element.side == .remote }
            return lhs.offset < rhs.offset
        }
        return CallTranscript(segments: ordered.map(\.element))
    }
}

extension CallTranscript.Segment {
    /// The segment moved `seconds` later: a chunk's times on the call's clock.
    func shifted(by seconds: TimeInterval) -> Self {
        var segment = self
        segment.start += seconds
        segment.end += seconds
        return segment
    }
}

/// Where a chunk of a call has speech, as SpeechAnalyzer hears it (`SpeechAnalyzer.voicedFrames`, the chunk measured
/// whole, as when it's checked for any): how much of it any stretch holds, without keeping the samples.
struct VoicedFrames: Sendable {
    let frameSeconds: TimeInterval
    /// Voiced frames before each frame, all of them last.
    private let before: [Int32]

    init(_ samples: [Float], sampleRate: Double = Recording.sampleRate,
         parameters: SpeechAnalyzer.Parameters = SpeechAnalyzer.Parameters()) {
        frameSeconds = parameters.frameSeconds
        let frameLength = max(1, Int(sampleRate * parameters.frameSeconds))
        let levels = samples.isEmpty ? [] : SpeechAnalyzer.frameLevels(samples, frameLength: frameLength)
        var before = [Int32](repeating: 0, count: levels.count + 1)
        for (index, voiced) in SpeechAnalyzer.voicedFrames(levels, parameters: parameters).enumerated() {
            before[index + 1] = before[index] + (voiced ? 1 : 0)
        }
        self.before = before
    }

    /// Seconds of speech from `start` to `end`, seconds from the chunk's start.
    func seconds(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        let frames = before.count - 1
        guard frames > 0, end > start else { return 0 }
        let first = min(frames, max(0, Int((start / frameSeconds).rounded(.down))))
        let last = min(frames, max(first, Int((end / frameSeconds).rounded(.up))))
        return Double(before[last] - before[first]) * frameSeconds
    }
}
