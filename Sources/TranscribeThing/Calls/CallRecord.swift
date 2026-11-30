import Foundation

// A recorded call as the Calls store keeps it (`CallStore`, calls.json), and its transcript. Every time in here is
// seconds from the call's start: sample 0 of both its tracks, the mic's and the other side's.

/// A stretch of a call, in seconds from its start.
struct CallInterval: Codable, Equatable, Hashable, Sendable {
    var start: TimeInterval
    var end: TimeInterval

    init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = max(start, end)
    }

    var duration: TimeInterval { end - start }

    /// Seconds this and `start...end` have in common.
    func overlap(_ start: TimeInterval, _ end: TimeInterval) -> TimeInterval {
        max(0, min(self.end, end) - max(self.start, start))
    }

    func contains(_ time: TimeInterval) -> Bool { time >= start && time <= end }
}

/// Where a call stands.
enum CallStatus: String, Codable, Sendable {
    /// Still being recorded, kept: the live call is `CallMonitor.state`. One found at launch was cut off.
    case recording
    /// The call ended before the person answered "Transcribe your call?": its audio waits for Keep or Discard
    /// (`CallMonitor.keep(callID:)`, `discard(callID:)`), nothing is sent anywhere.
    case unconfirmed
    case transcribing
    /// Kept and ended, not transcribed yet: transcribed at `CallRecord.transcribeAt` (after a while in which the call
    /// can go on, `CallMonitor.rejoinWindow`), or, with that nil, when the person clicks Transcribe
    /// (`CallTranscriptionMode.onClick`).
    case waiting
    case done
    case failed
    /// The app quit (a crash, a forced quit, the Mac shutting down) while it recorded: its audio is kept up to there,
    /// and it's transcribed only when asked (`CallTranscriber.retranscribe`), since that costs money.
    case interrupted
}

/// Which side of the call a phrase was said on: into this Mac's mic, or by the other participants.
enum CallSide: String, Codable, Sendable {
    case local, remote
}

/// What was said in a call, both sides merged by time.
struct CallTranscript: Codable, Equatable, Sendable {
    struct Segment: Codable, Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval
        var side: CallSide
        /// As the model named them: someone's name heard in the call, "Participant 1", the person recording ("Sam",
        /// "Me"), "Nearby 1". `CallRecord.speakerNames` renames them for display.
        var speaker: String
        var text: String
        /// Said into the mic while the person was muted in the call app: the other side didn't hear it. Calls
        /// recorded since the mic is silenced while muted (`CallRecord.micSilencedWhenMuted`) rarely have one.
        var duringMute: Bool = false
    }

    var segments: [Segment]

    /// Every speaker, in the order they first speak.
    var speakers: [String] {
        var seen: Set<String> = []
        return segments.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
    }
}

/// The audio or video file a call was made from, dropped on Calls or picked with Transcribe a File… rather than
/// recorded (`CallStore.addImported`).
struct CallFileSource: Codable, Equatable, Hashable, Sendable {
    /// "Interview.mp4".
    var name: String
    /// Where the file was when it came in. Only its sound is kept with the call, never a copy of the file: the path is
    /// how a later step can send a video's picture to a model, to tell who is who, while the file is still there.
    var path: String
    /// The file has a picture, not only sound.
    var isVideo: Bool
    /// When it came in: Auto-delete counts from here, not from the call's start (the file's creation date), so a file
    /// recorded long ago isn't deleted as soon as it's added.
    var importedAt: Date
}

/// One recorded call: its audio in `Calls/<id>/` (`CallStore.folder(for:)`), what's known about it, its transcript.
/// One made from a file (`file`) has its sound as a single track, both sides mixed, kept as the other side's
/// (`remoteFile`): nothing in it is known to be the mic's.
struct CallRecord: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var startedAt: Date
    var endedAt: Date?
    /// The app's name as it showed then: "Telegram", "Google Chrome", "All sound" for a manual recording.
    var appName: String
    /// The app's main bundle id; nil for a manual recording, which takes every app's sound.
    var bundleID: String?
    var service: CallService?
    /// For a browser: the call tab's page title, without what the browser adds ("Meet – abc-defg-hij").
    var pageTitle: String?
    /// Started from the menu bar: the mic and everything the Mac played, mute not followed.
    var manual: Bool = false
    /// When the person was muted in the call app.
    var muteIntervals: [CallInterval] = []
    /// Whether mute could be followed at all: false when the app's Mute button couldn't be read, so
    /// `muteIntervals` being empty says nothing.
    var muteKnown: Bool = false
    /// The mic's track is silent in `muteIntervals`: zeroed as it was recorded and again when it was kept
    /// (`CallJournal`, `CallStore.adopt`). False for a call recorded before that, whose mic has what was said muted.
    var micSilencedWhenMuted: Bool = false
    /// The other side's voices were taken out of `micFile`, where it heard them (`EchoCanceller`, against the remote
    /// track). False when there was nothing to take out (no remote track, a silent one, or no echo of it in the mic:
    /// headphones), and for calls recorded before. Whenever the mic was cleaned at all (its noise too, with any
    /// remote sound), the mic as recorded is kept next to it as `CallStore.rawMicFile`.
    var echoCancelled: Bool = false
    /// How much quieter the echo got, in dB: the mic's level where only the other side talks, before less after
    /// (`EchoStats.echoReductionDB`); nil when not cancelled or nothing to measure it on.
    var echoReductionDB: Double?
    /// For a browser: when another tab played sound, which the other side's track has too.
    var otherBrowserAudio: [CallInterval] = []
    /// File names in the call's folder; nil when that track has no audio.
    var micFile: String?
    var remoteFile: String?
    /// The tracks kept for listening (`CallListening`): 48 kHz, both at one loudness, what the player plays. Both or
    /// neither of the tracks the call has; nil for calls recorded before, made from a file, or joined after the app
    /// quit, which play their 16 kHz tracks.
    var listeningMicFile: String?
    var listeningRemoteFile: String?
    var micSeconds: TimeInterval = 0
    var remoteSeconds: TimeInterval = 0
    /// Why a track has no audio or stopped: "No permission to record the sound of other apps".
    var micProblem: String?
    var remoteProblem: String?
    var status: CallStatus
    /// Why transcription failed, or what an interrupted call lost.
    var error: String?
    var transcript: CallTranscript?
    /// What the transcription requests cost, summed; nil before any answered.
    var costUSD: Double?
    /// Each request the transcript, the summary and the names took (`CallRun`); empty for a call transcribed before
    /// they were kept.
    var runs: [CallRun] = []
    /// A `.waiting` call is transcribed then, unless it goes on before (a rejoin); nil waits for Transcribe.
    var transcribeAt: Date?
    /// Where the transcript may stop short, in seconds from the call's start: an answer ran out of room there, and
    /// asking for the rest didn't work.
    var cutOffAt: TimeInterval?
    /// Stretches of the call, in seconds from its start, that an answer left out and asking again for failed: the
    /// transcript may miss speech there (`CallTranscriber.resume`). Transcribe Again tries again.
    var missedSpeech: [CallInterval] = []
    /// Speakers renamed by the person: the model's name → theirs.
    var speakerNames: [String: String] = [:]
    /// The speakers in `speakerNames` the app named from the call's video (`CallTranscriber.nameFromVideo`), not the
    /// person: the page says so, and a new transcript drops these names (its "Speaker 2" may be someone else). A
    /// rename by the person takes the speaker out.
    var videoNamedSpeakers: Set<String> = []
    /// What the call was about (`CallSummary`); nil before one was made: a call transcribed before summaries, or one
    /// whose summary failed.
    var summary: CallSummary?
    /// Why the last summary failed; Summarize tries again (`CallTranscriber.summarize`).
    var summaryError: String?
    /// The file it was made from; nil for a call the app recorded.
    var file: CallFileSource?

    init(id: UUID, startedAt: Date, endedAt: Date? = nil, appName: String, bundleID: String? = nil,
         service: CallService? = nil, pageTitle: String? = nil, manual: Bool = false, status: CallStatus) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.appName = appName
        self.bundleID = bundleID
        self.service = service
        self.pageTitle = pageTitle
        self.manual = manual
        self.status = status
    }

    /// The longer track's length: the call's.
    var duration: TimeInterval { max(micSeconds, remoteSeconds) }

    /// Made from a file, not recorded.
    var isImported: Bool { file != nil }

    /// When Auto-delete counts from: when a file came in, else when the call started.
    var keptSince: Date { file?.importedAt ?? startedAt }

    /// "Google Meet", "Telegram", "ChatGPT" (a site no service is known for, by its page), "FaceTime", "All sound":
    /// what the call is named by.
    var title: String { service?.name ?? pageTitle.flatMap { $0.isEmpty ? nil : $0 } ?? appName }

    /// `speaker` as the person renamed them.
    func name(of speaker: String) -> String { speakerNames[speaker] ?? speaker }

    /// `speaker`'s name came from the video, and the person hasn't changed it.
    func isNamedFromVideo(_ speaker: String) -> Bool { videoNamedSpeakers.contains(speaker) && speakerNames[speaker] != nil }

    private enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, appName, bundleID, service, pageTitle, manual, muteIntervals, muteKnown
        case micSilencedWhenMuted, echoCancelled, echoReductionDB
        case otherBrowserAudio, micFile, remoteFile, listeningMicFile, listeningRemoteFile, micSeconds, remoteSeconds
        case micProblem, remoteProblem, status
        case error, transcript, costUSD, runs, transcribeAt, cutOffAt, missedSpeech, speakerNames, videoNamedSpeakers
        case summary, summaryError, file
    }

    /// Lenient: anything but the id, the start, the app and the status may be missing (written by another build).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        appName = try c.decode(String.self, forKey: .appName)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        service = (try? c.decodeIfPresent(String.self, forKey: .service)).flatMap { $0.flatMap(CallService.init(rawValue:)) }
        pageTitle = try c.decodeIfPresent(String.self, forKey: .pageTitle)
        manual = try c.decodeIfPresent(Bool.self, forKey: .manual) ?? false
        muteIntervals = try c.decodeIfPresent([CallInterval].self, forKey: .muteIntervals) ?? []
        muteKnown = try c.decodeIfPresent(Bool.self, forKey: .muteKnown) ?? false
        micSilencedWhenMuted = try c.decodeIfPresent(Bool.self, forKey: .micSilencedWhenMuted) ?? false
        echoCancelled = try c.decodeIfPresent(Bool.self, forKey: .echoCancelled) ?? false
        echoReductionDB = try? c.decodeIfPresent(Double.self, forKey: .echoReductionDB)
        otherBrowserAudio = try c.decodeIfPresent([CallInterval].self, forKey: .otherBrowserAudio) ?? []
        micFile = try c.decodeIfPresent(String.self, forKey: .micFile)
        remoteFile = try c.decodeIfPresent(String.self, forKey: .remoteFile)
        listeningMicFile = try? c.decodeIfPresent(String.self, forKey: .listeningMicFile)
        listeningRemoteFile = try? c.decodeIfPresent(String.self, forKey: .listeningRemoteFile)
        micSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .micSeconds) ?? 0
        remoteSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .remoteSeconds) ?? 0
        micProblem = try c.decodeIfPresent(String.self, forKey: .micProblem)
        remoteProblem = try c.decodeIfPresent(String.self, forKey: .remoteProblem)
        // A status this build doesn't know (a newer one's) reads as failed: Retry still works on its audio.
        status = (try? c.decode(CallStatus.self, forKey: .status)) ?? .failed
        error = try c.decodeIfPresent(String.self, forKey: .error)
        transcript = try? c.decodeIfPresent(CallTranscript.self, forKey: .transcript)
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD)
        runs = (try? c.decodeIfPresent([CallRun].self, forKey: .runs)) ?? []
        transcribeAt = try? c.decodeIfPresent(Date.self, forKey: .transcribeAt)
        cutOffAt = try? c.decodeIfPresent(TimeInterval.self, forKey: .cutOffAt)
        missedSpeech = (try? c.decodeIfPresent([CallInterval].self, forKey: .missedSpeech)) ?? []
        speakerNames = try c.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        videoNamedSpeakers = (try? c.decodeIfPresent(Set<String>.self, forKey: .videoNamedSpeakers)) ?? []
        summary = try? c.decodeIfPresent(CallSummary.self, forKey: .summary)
        summaryError = try? c.decodeIfPresent(String.self, forKey: .summaryError)
        file = try? c.decodeIfPresent(CallFileSource.self, forKey: .file)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(appName, forKey: .appName)
        try c.encodeIfPresent(bundleID, forKey: .bundleID)
        try c.encodeIfPresent(service?.rawValue, forKey: .service)
        try c.encodeIfPresent(pageTitle, forKey: .pageTitle)
        try c.encode(manual, forKey: .manual)
        try c.encode(muteIntervals, forKey: .muteIntervals)
        try c.encode(muteKnown, forKey: .muteKnown)
        if micSilencedWhenMuted { try c.encode(micSilencedWhenMuted, forKey: .micSilencedWhenMuted) }
        if echoCancelled { try c.encode(echoCancelled, forKey: .echoCancelled) }
        try c.encodeIfPresent(echoReductionDB, forKey: .echoReductionDB)
        try c.encode(otherBrowserAudio, forKey: .otherBrowserAudio)
        try c.encodeIfPresent(micFile, forKey: .micFile)
        try c.encodeIfPresent(remoteFile, forKey: .remoteFile)
        try c.encodeIfPresent(listeningMicFile, forKey: .listeningMicFile)
        try c.encodeIfPresent(listeningRemoteFile, forKey: .listeningRemoteFile)
        try c.encode(micSeconds, forKey: .micSeconds)
        try c.encode(remoteSeconds, forKey: .remoteSeconds)
        try c.encodeIfPresent(micProblem, forKey: .micProblem)
        try c.encodeIfPresent(remoteProblem, forKey: .remoteProblem)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(error, forKey: .error)
        try c.encodeIfPresent(transcript, forKey: .transcript)
        try c.encodeIfPresent(costUSD, forKey: .costUSD)
        if !runs.isEmpty { try c.encode(runs, forKey: .runs) }
        try c.encodeIfPresent(transcribeAt, forKey: .transcribeAt)
        try c.encodeIfPresent(cutOffAt, forKey: .cutOffAt)
        if !missedSpeech.isEmpty { try c.encode(missedSpeech, forKey: .missedSpeech) }
        if !speakerNames.isEmpty { try c.encode(speakerNames, forKey: .speakerNames) }
        if !videoNamedSpeakers.isEmpty { try c.encode(videoNamedSpeakers.sorted(), forKey: .videoNamedSpeakers) }
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(summaryError, forKey: .summaryError)
        try c.encodeIfPresent(file, forKey: .file)
    }
}

/// When a kept call is transcribed (General → Calls → Transcribe calls).
enum CallTranscriptionMode: String, Codable, CaseIterable, Sendable {
    /// Once it ends (and a short wait in which it can go on, `CallMonitor.rejoinWindow`).
    case afterCall
    /// Only when the person clicks Transcribe: it waits in the Calls tab (`CallStatus.waiting`).
    case onClick

    var title: String {
        switch self {
        case .afterCall: "Right After the Call"
        case .onClick: "When I Click Transcribe"
        }
    }
}

/// How calls are recorded (General, later): not at all, asking each time, or always.
enum CallRecordingMode: String, Codable, CaseIterable, Sendable {
    /// Calls aren't noticed; the menu bar's Start Call Recording still records.
    case off
    /// A call starts recording as soon as it's suspected, and the app asks whether to transcribe it: No deletes it.
    case ask
    /// Every call noticed is recorded and transcribed.
    case automatic
}
