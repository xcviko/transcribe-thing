import Foundation

// What the Calls tab shows, worked out apart from its views: the list by day and its search, the badge, each call's
// words (title, speakers, where it ran, notes, problems), the transcript and the summary as text to copy, the tasks
// ticked off, and the speakers' colors.

/// One day of calls in the Calls tab, newest first.
struct CallDay: Identifiable, Equatable {
    /// Start of the day.
    let id: Date
    let title: String
    var calls: [CallRecord]
}

enum CallsList {
    /// The calls the tab lists: the store's, the live one brought up to date (a browser's tab read since it was kept),
    /// and the live call being asked about, which the store doesn't have until it's kept.
    static func calls(_ stored: [CallRecord], live state: CallMonitor.State) -> [CallRecord] {
        guard let info = liveInfo(state) else { return stored }
        if let index = stored.firstIndex(where: { $0.id == info.id }) {
            var calls = stored
            calls[index].service = info.service ?? calls[index].service
            calls[index].pageTitle = info.pageTitle ?? calls[index].pageTitle
            calls[index].muteIntervals = info.mutes
            calls[index].muteKnown = info.muteKnown
            return calls
        }
        guard case .asking = state else { return stored }
        var record = CallRecord(id: info.id, startedAt: info.startedAt, appName: info.appName, bundleID: info.bundleID,
                                service: info.service, pageTitle: info.pageTitle, manual: info.manual,
                                status: .recording)
        record.muteIntervals = info.mutes
        record.muteKnown = info.muteKnown
        return ([record] + stored).sorted { $0.startedAt > $1.startedAt }
    }

    /// The call being recorded and asked about, or kept; a suspicion isn't shown anywhere yet.
    static func liveInfo(_ state: CallMonitor.State) -> CallMonitor.CallInfo? {
        switch state {
        case .asking(let info), .recording(let info): info
        case .idle, .suspected, .ending: nil
        }
    }

    /// The live call waiting for "Transcribe your call?".
    static func askingID(_ state: CallMonitor.State) -> UUID? {
        if case .asking(let info) = state { return info.id }
        return nil
    }

    /// Newest day first, newest call first within a day.
    static func days(_ calls: [CallRecord], now: Date = Date(), calendar: Calendar = .current) -> [CallDay] {
        var days: [CallDay] = []
        for call in calls.sorted(by: { $0.startedAt > $1.startedAt }) {
            let start = calendar.startOfDay(for: call.startedAt)
            if days.last?.id != start {
                days.append(CallDay(id: start, title: Fmt.relativeDay(call.startedAt, now: now, calendar: calendar),
                                    calls: []))
            }
            days[days.count - 1].calls.append(call)
        }
        return days
    }

    /// What a call is searched in, each text on its own: the title (the summary's, as shown and as the model wrote it,
    /// and where the call happened), the app, the speakers (as the model named them and as renamed) and what was said.
    static func searched(_ call: CallRecord) -> [String] {
        let titles: [String?] = [CallFormat.generatedTitle(call), call.summary?.title.map(CallMention.plain),
                                 CallFormat.source(call), call.appName]
        var texts = titles.compactMap { $0 }
        for speaker in call.transcript?.speakers ?? [] { texts += [speaker, call.name(of: speaker)] }
        texts += call.transcript?.segments.map(\.text) ?? []
        return texts
    }

    static let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Case- and diacritic-insensitive match on what a call is searched in. The rule, read text by text: the page asks
    /// `CallSearch`, which finds the same calls fast enough for every letter typed.
    static func filter(_ calls: [CallRecord], query: String) -> [CallRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return calls }
        return calls.filter { call in
            searched(call).contains { $0.range(of: needle, options: searchOptions) != nil }
        }
    }

    /// Whether a call waits for the person: an answer to "Transcribe your call?", a Transcribe after the app quit
    /// during it, or a Retry.
    static func needsAttention(_ call: CallRecord) -> Bool {
        switch call.status {
        case .unconfirmed, .failed, .interrupted: true
        // A call kept to transcribe when the person likes, or about to be: nothing to nag about.
        case .recording, .transcribing, .waiting, .done: false
        }
    }

    /// The count on the Calls tab: the calls waiting for the person, and the live call being asked about.
    static func badgeCount(_ stored: [CallRecord], live state: CallMonitor.State) -> Int {
        let waiting = stored.filter(needsAttention).count
        guard let asking = askingID(state), !stored.contains(where: { $0.id == asking }) else { return waiting }
        return waiting + 1
    }
}

// MARK: - Words

/// A note on how a call's transcript was made: a few words for the call's card, the sentence for its tooltip.
struct CallNote: Equatable, Hashable {
    var label: String
    var text: String
}

/// Something that kept a side of the call from being recorded, and where it's fixed.
struct CallProblem: Equatable, Hashable {
    var text: String
    var pane: SettingsPane?
}

enum CallFormat {
    /// What the call is called wherever it's named: the title its summary gave it ("Friday release and long files"),
    /// else where it happened (`source`): a call not summed up yet (recording, transcribing), or summed up before
    /// titles.
    static func title(_ call: CallRecord) -> String {
        generatedTitle(call) ?? source(call)
    }

    /// The title the call's summary gave it, the speakers it mentions renamed (`plain`); nil without one.
    static func generatedTitle(_ call: CallRecord) -> String? {
        guard let title = call.summary?.title else { return nil }
        let shown = plain(call, title).trimmingCharacters(in: .whitespacesAndNewlines)
        return shown.isEmpty ? nil : shown
    }

    /// Where the call happened: "Google Meet · Meet – abc-defg-hij", "Telegram", "Menu bar recording", "Interview.mp4" (a call made from a file). The call's
    /// title until it has one of its own, then the line under it.
    static func source(_ call: CallRecord) -> String {
        if let file = call.file { return file.name }
        if call.manual { return "Menu bar recording" }
        let name = call.title
        guard let page = call.pageTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty,
              page.caseInsensitiveCompare(name) != .orderedSame else { return name }
        return "\(name) · \(page)"
    }

    /// The service's name alone, as the question about it says: "Google Meet", "Telegram".
    static func shortTitle(_ call: CallRecord) -> String {
        if let file = call.file { return file.name }
        return call.manual ? "Menu bar recording" : call.title
    }

    /// The window's title on the call's page: its own title, else the service's name (`shortTitle`).
    static func windowTitle(_ call: CallRecord) -> String {
        generatedTitle(call) ?? shortTitle(call)
    }

    /// Where a titled call happened, on its page under the title: "Google Meet in Google Chrome", "Telegram", "Menu
    /// bar recording" (the tab's page title is in `source`, the line's tooltip). nil for a call without a title of its
    /// own, whose title says it already.
    static func origin(_ call: CallRecord) -> String? {
        guard generatedTitle(call) != nil else { return nil }
        let name = shortTitle(call)
        guard !call.manual, let bundleID = call.bundleID, CallAppKind.of(bundleID) == .browser,
              name.caseInsensitiveCompare(call.appName) != .orderedSame else { return name }
        return "\(name) in \(call.appName)"
    }

    /// "Matvey, Аня, Participant 2": everyone who spoke, by the names the person gave them, in the order they first
    /// spoke. nil before there's a transcript with anyone in it.
    static func speakers(_ call: CallRecord) -> String? {
        let names = (call.transcript?.speakers ?? []).map(call.name(of:))
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    /// The line under a call's title in the list: who spoke, and where the call happened once the title no longer
    /// says it ("Google Meet · Matvey, Аня, Participant 2"); nil for a call with neither.
    static func rowSubtitle(_ call: CallRecord) -> String? {
        let place = generatedTitle(call) == nil ? nil : shortTitle(call)
        let parts = [place, speakers(call)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Where the call ran: "In Google Chrome", "In the Telegram app", "Your mic and all sound, from the menu bar"; for
    /// one made from a file, where that was: "From a video in ~/Media".
    static func place(_ call: CallRecord) -> String {
        if let file = call.file {
            let kind = file.isVideo ? "From a video" : "From an audio file"
            let folder = (file.path as NSString).deletingLastPathComponent
            guard !folder.isEmpty else { return kind }
            return "\(kind) in \((folder as NSString).abbreviatingWithTildeInPath)"
        }
        if call.manual { return "Your mic and all sound, from the menu bar" }
        if let bundleID = call.bundleID, CallAppKind.of(bundleID) == .browser { return "In \(call.appName)" }
        return "In the \(call.appName) app"
    }

    /// "2:10 PM".
    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// "Thursday, October 9 at 2:10 PM": the detail page's date.
    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).month(.wide).day().hour().minute())
    }

    /// The call's length so far: a live one's from its start, an ended one's from its tracks.
    static func duration(_ call: CallRecord, now: Date) -> TimeInterval {
        call.status == .recording ? max(0, now.timeIntervalSince(call.startedAt)) : call.duration
    }

    /// What's worth knowing about how the transcript was made: mutes, mute not followed, another tab's sound.
    static func notes(_ call: CallRecord) -> [String] {
        shortNotes(call).map(\.text)
    }

    /// `notes`, each with a few words that stand for it on the call's card: "Muted 2 times (1:20)", "Mute not known",
    /// "Another tab’s sound", "May be cut off at 03:10", "May miss speech after 41:20".
    static func shortNotes(_ call: CallRecord) -> [CallNote] {
        var notes: [CallNote] = []
        let mutes = call.muteIntervals
        if !mutes.isEmpty {
            let total = Fmt.duration(mutes.reduce(0) { $0 + $1.duration })
            let muted = mutes.count == 1 ? "You were muted once (\(total))"
                                         : "You were muted \(mutes.count) times (\(total) in all)"
            let label = mutes.count == 1 ? "Muted once (\(total))" : "Muted \(mutes.count) times (\(total))"
            // A call recorded before the mic was silenced while muted still has what was said then.
            notes.append(CallNote(label: label, text: call.micSilencedWhenMuted ? "\(muted); your mic wasn’t recorded then."
                                                                                 : "\(muted)."))
        }
        if call.isImported {
            // Nothing about mutes or tabs is known of a file, and nothing needs saying.
        } else if call.manual {
            notes.append(CallNote(label: "Mute not followed", text: "Mute isn’t followed in a menu bar recording: "
                                      + "what you said while muted is in the transcript."))
        } else if !call.muteKnown {
            notes.append(CallNote(label: "Mute not known", text: "Mute isn’t known for this app: what you said while "
                                      + "muted may be in the transcript."))
        }
        if !call.otherBrowserAudio.isEmpty {
            notes.append(CallNote(label: "Another tab’s sound", text: "Another tab played sound during the call, so it "
                                      + "may be mixed into their side."))
        }
        if let cut = call.cutOffAt {
            notes.append(CallNote(label: "May be cut off at \(CallPrompts.clock(cut))",
                                  text: "The transcript may be cut off at \(CallPrompts.clock(cut)): Gemini’s answer ran "
                                      + "out of room there."))
        }
        if !call.missedSpeech.isEmpty {
            let places = call.missedSpeech.map { missedPlace($0, in: call) }
            let label = places.count == 1 ? "May miss speech \(places[0])" : "May miss speech in \(places.count) places"
            notes.append(CallNote(label: label, text: "The transcript may miss speech \(listed(places)): Gemini left "
                                      + "it out, and asking again didn’t work. Transcribe Again can try again."))
        }
        return notes
    }

    /// "after 41:20" for a stretch to the call's end, else "between 12:05 and 14:30".
    private static func missedPlace(_ stretch: CallInterval, in call: CallRecord) -> String {
        let start = CallPrompts.clock(stretch.start)
        guard stretch.end < call.duration - 1 else { return "after \(start)" }
        return "between \(start) and \(CallPrompts.clock(stretch.end))"
    }

    /// "a", "a, and b", "a, b, and c": a place may say "between" with an "and" of its own.
    private static func listed(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + ", and " + items[items.count - 1]
    }

    /// Why a side wasn't recorded (or stopped), with the Privacy & Security pane that fixes it when there is one.
    static func problems(_ call: CallRecord) -> [CallProblem] {
        var problems: [CallProblem] = []
        // A silent other side said nothing about the permission when it's granted: nobody spoke there (calls saved
        // before the app asked macOS, too).
        if let problem = call.remoteProblem,
           problem != CallStore.silentTapMessage || SystemAudioPermission.current() != .authorized {
            if problem == CallStore.silentTapMessage {
                problems.append(CallProblem(text: "Their side wasn’t recorded: allow System Audio Recording in "
                                                + "Privacy & Security.", pane: .systemAudio))
            } else {
                let lead = call.remoteFile == nil ? "Their side wasn’t recorded" : "Their side stopped recording"
                problems.append(CallProblem(text: "\(lead). \(sentence(problem))", pane: .systemAudio))
            }
        }
        if let problem = call.micProblem {
            let lead = call.micFile == nil ? "Your side wasn’t recorded" : "Your mic stopped for a while"
            let pane: SettingsPane? = problem.localizedCaseInsensitiveContains("permission") ? .microphone : nil
            problems.append(CallProblem(text: "\(lead). \(sentence(problem))", pane: pane))
        }
        return problems
    }

    /// Why transcription failed, as a sentence.
    static func failure(_ call: CallRecord) -> String {
        sentence(call.error.flatMap { $0.isEmpty ? nil : $0 } ?? "Something went wrong.")
    }

    /// The transcript as plain text, a line per phrase: "[02:14] Matvey: Text". What was said muted says so.
    static func copyText(_ call: CallRecord) -> String {
        guard let transcript = call.transcript else { return "" }
        return transcript.segments.map { segment in
            let name = call.name(of: segment.speaker) + (segment.duringMute ? " (muted)" : "")
            return "[\(CallPrompts.clock(segment.start))] \(name): \(segment.text)"
        }.joined(separator: "\n")
    }

    // MARK: Summary

    /// The call's speaker `name` is, as the transcript names them (the model's name, matched case aside); nil for
    /// someone who isn't one of the call's speakers.
    static func speaker(_ call: CallRecord, named name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let speakers = call.transcript?.speakers ?? []
        if speakers.contains(name) { return name }
        return speakers.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The speaker a task's owner is, as the transcript names them; nil for an owner who isn't one of the call's
    /// speakers, or no owner.
    static func ownerSpeaker(_ call: CallRecord, _ task: CallTask) -> String? {
        task.owner.flatMap { speaker(call, named: $0) }
    }

    /// A stretch of a summary's text as the page shows it: `speaker`, the call's speaker it names, if it's a mention
    /// of one.
    struct Shown: Equatable {
        var text: String
        var speaker: String?
    }

    /// A summary's text as the page shows it (`CallMention`): a mention of a speaker the person renamed is their new
    /// name, as is (not declined); one of a speaker not renamed keeps the word the model wrote ("Ане"), and so does
    /// one of a name that isn't the call's speaker. A text without mentions (summaries made before them) is as is.
    static func shown(_ call: CallRecord, _ text: String) -> [Shown] {
        CallMention.pieces(text).map { piece in
            switch piece {
            case .text(let words):
                return Shown(text: words)
            case .mention(let name, let form):
                guard let speaker = speaker(call, named: name) else { return Shown(text: form) }
                return Shown(text: call.speakerNames[speaker] ?? form, speaker: speaker)
            }
        }
    }

    /// A summary's text as plain text, the speakers renamed (`shown`).
    static func plain(_ call: CallRecord, _ text: String) -> String {
        shown(call, text).map(\.text).joined()
    }

    /// A task's owner as the page shows them: renamed when they're one of the call's speakers, else as written.
    static func ownerName(_ call: CallRecord, _ task: CallTask) -> String? {
        if let speaker = ownerSpeaker(call, task) { return call.name(of: speaker) }
        guard let owner = task.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty else { return nil }
        return owner
    }

    /// "[x] Matvey: Send the notes (Friday)", "[ ] Book the room".
    static func taskLine(_ call: CallRecord, _ task: CallTask) -> String {
        let owner = ownerName(call, task).map { "\($0): " } ?? ""
        let due = task.due.map { " (\(plain(call, $0)))" } ?? ""
        return "[\(task.done ? "x" : " ")] \(owner)\(plain(call, task.text))\(due)"
    }

    /// The summary as plain text to copy: the call's title on top when the summary gave it one, then each part that
    /// has something, under its heading, the speakers renamed. Empty without a summary.
    static func summaryText(_ call: CallRecord) -> String {
        guard let summary = call.summary else { return "" }
        var sections: [String] = []
        if let title = generatedTitle(call) { sections.append(title) }
        if !summary.summary.isEmpty { sections.append("Summary\n\(plain(call, summary.summary))") }
        func list(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            sections.append(([title] + items.map { "- \(plain(call, $0))" }).joined(separator: "\n"))
        }
        list("Key points", summary.keyPoints)
        list("Decided", summary.decided)
        if !summary.tasks.isEmpty {
            sections.append((["Tasks"] + summary.tasks.map { taskLine(call, $0) }).joined(separator: "\n"))
        }
        list("Open", summary.open)
        return sections.joined(separator: "\n\n")
    }

    /// "2/3 tasks": the summary's tasks ticked off, of all; nil without any.
    static func taskCount(_ call: CallRecord) -> String? {
        guard let tasks = call.summary?.tasks, !tasks.isEmpty else { return nil }
        let done = tasks.filter(\.done).count
        return "\(done)/\(tasks.count) \(tasks.count == 1 ? "task" : "tasks")"
    }

    /// `text` ending in a period.
    private static func sentence(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix(".") ? text : text + "."
    }
}

// MARK: - Speakers

/// Which color a speaker wears in a call's transcript: the mic's side in one family, the other side's in another,
/// each speaker the next color of their side's in the order they first speak. Keyed by the name the model gave, so a
/// rename keeps the color.
struct CallSpeakerSlot: Equatable, Hashable {
    var side: CallSide
    /// Into the side's colors, wrapping round.
    var index: Int
}

enum CallSpeakerPalette {
    static func slots(_ transcript: CallTranscript?) -> [String: CallSpeakerSlot] {
        var slots: [String: CallSpeakerSlot] = [:]
        var counts: [CallSide: Int] = [:]
        for segment in transcript?.segments ?? [] where slots[segment.speaker] == nil {
            let index = counts[segment.side, default: 0]
            slots[segment.speaker] = CallSpeakerSlot(side: segment.side, index: index)
            counts[segment.side] = index + 1
        }
        return slots
    }
}

// MARK: - Settings

extension CallRecordingMode {
    /// General → Calls → Record calls.
    var title: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask First"
        case .automatic: "Automatically"
        }
    }

    static let pickerOrder: [CallRecordingMode] = [.off, .ask, .automatic]
}

enum CallsCopy {
    /// What a call being transcribed says, before the count: "Transcribing with Gemini 4 Neon", its part when it has
    /// several (", part 2 of 3"), then "Writing the summary with Gemini 4 Neon".
    @MainActor static func working(_ progress: CallProgress?, model: EngineID) -> String {
        let name = (progress?.engine ?? model).shortName
        guard let progress else { return "Transcribing with \(name)" }
        switch progress.step {
        case .summary: return "Writing the summary with \(name)"
        case .transcript:
            return "Transcribing with \(name)" + (progress.parts > 1 ? ", part \(progress.part) of \(progress.parts)" : "")
        }
    }

    /// Over the transcript of a call whose parts aren't all there: "The first 2 of 3 parts. The rest is on its way."
    /// nil once they are.
    @MainActor static func partsSoFar(_ progress: CallProgress) -> String? {
        guard progress.partsDone < progress.parts else { return nil }
        let done = progress.partsDone == 1 ? "Part 1 of \(progress.parts)."
            : "The first \(progress.partsDone) of \(progress.parts) parts."
        return done + (progress.hasFailed ? " Retry transcribes the call from the start." : " The rest is on its way.")
    }

    /// What General → Calls says about the model calls go to.
    static func modelSubtitle(_ engine: EngineID) -> String {
        switch engine {
        case .geminiNeon: "Gets names and terms right more often than Gemini 3.8 Flash, at about four times its price."
        case .geminiFlash: "About a quarter of Gemini 4 Neon’s price, and better at telling apart voices in a call "
            + "you only listened to."
        default: "Writes the transcript and summary of every call."
        }
    }

    /// What General → Calls says about the call model's Reasoning.
    static func reasoningSubtitle(_ model: CallModel) -> String {
        "How long \(model.engine.modelName) thinks before it writes a transcript and summary, apart from its "
            + "level for dictation. Higher is slower and costs more."
    }

    /// How long the mic and sound have to stay on together: "20 seconds".
    static var confirmAfter: String { "\(Int(CallDetector.Settings().confirmAfter)) seconds" }
    /// Where mute is followed, in their apps and in the browser.
    static let muteFollowed = "Zoom, Discord, Slack, Google Meet, Telemost and Telegram"

    /// What counts as a call, for the empty Calls tab.
    static var whatIsACall: String {
        "A call is noticed in the apps and sites listed in General → Calls, once it uses your microphone and plays "
            + "sound for \(confirmAfter)."
    }

    /// General → Calls' footer.
    static var settingsFooter: String {
        "A call is noticed in the apps and sites above, once it uses your microphone and plays sound for "
            + "\(confirmAfter). Mute is followed in \(muteFollowed). In Chrome, all of the browser’s sound is recorded. "
            + "The model above transcribes them, at the Reasoning level above."
    }

    /// The Transcribe button of a call waiting for it, with what it's likely to cost: "Transcribe · about $0.12".
    static func transcribeTitle(estimate: Double?) -> String {
        guard let estimate, estimate > 0 else { return "Transcribe" }
        return "Transcribe · about \(Fmt.usd(estimate))"
    }

    /// A call that waits to go on: "Transcribing in 1:40, unless the call goes on".
    static func waitLine(until: Date, now: Date) -> String {
        let left = max(0, until.timeIntervalSince(now))
        return "Transcribing in \(Fmt.duration(left.rounded(.up))), unless the call goes on"
    }

    /// General → Calls → Transcribe calls, under its title.
    static func transcriptionSubtitle(_ mode: CallTranscriptionMode) -> String {
        switch mode {
        case .afterCall: "Two minutes after the call ends, so a call you rejoin stays one call."
        case .onClick: "Calls wait in Calls until you click Transcribe: nothing is sent or spent before."
        }
    }

    /// Merge with Previous Call's question: what happens to the two.
    static func mergeMessage(_ call: CallRecord, into earlier: CallRecord) -> String {
        let gap = max(0, call.startedAt.timeIntervalSince(earlier.endedAt ?? earlier.startedAt
            .addingTimeInterval(earlier.duration)))
        let what = "This call goes after the \(earlier.title) call at \(CallFormat.time(earlier.startedAt)), "
            + "with the \(CallCostFormat.seconds(gap)) break between them, as one call."
        if earlier.status == .done, call.status == .done {
            return what + " Their transcripts are joined as they are; only the summary is made again."
        }
        return what + " It’s transcribed as one when you click Transcribe."
    }

    /// General → Calls → Auto-delete calls, under its title.
    static let autoDeleteSubtitle = "Apart from History: calls stay until you pick a period here."

    /// General → Calls → Apps, under its title; what went wrong with the last app picked, when something did.
    static let appsSubtitle = "Calls in these apps are noticed."
    static let browserPicked = "A browser’s calls go by site: add the site from the extension’s button in Chrome."
    static func alreadyListed(_ name: String) -> String { "\(name) is on the list already." }
    static func notAnApp(_ name: String) -> String { "\(name) isn’t an app calls can be noticed in." }

    /// General → Calls → Sites, under its title.
    static func sitesSubtitle(empty: Bool) -> String {
        empty ? "Nothing yet. In Chrome, open the site of your call and click the transcribe-thing extension’s "
                + "button: Record Calls Here."
              : "Calls on these sites are noticed in Chrome. Add one from the extension’s button, on its page."
    }

    /// The menu bar's line while a call is recorded: "Recording call · Google Meet · 12:34".
    static func menuStatus(_ info: CallMonitor.CallInfo, now: Date) -> String {
        let title = info.manual ? "All sound" : info.title
        return "Recording call · \(title) · \(Fmt.duration(now.timeIntervalSince(info.startedAt)))"
    }
}

/// What transcribing a call is likely to cost, from what the person's own calls cost (`CallRun`): dollars per second
/// of call on the same model, at the same level when any were, the median of the last ten that said a price. nil
/// without one: a price is never made up.
enum CallCostEstimate {
    static func estimate(seconds: TimeInterval, model: CallModel, from calls: [CallRecord]) -> Double? {
        let priced = calls.filter { call in
            call.status == .done && call.duration >= 60 && (call.runs.costUSD ?? 0) > 0
                && call.runs.contains { $0.engine == model.engine }
        }
        let sameLevel = priced.filter { $0.runs.contains { $0.engine == model.engine && $0.effort == model.effort } }
        let basis = (sameLevel.isEmpty ? priced : sameLevel).sorted { $0.startedAt > $1.startedAt }.prefix(10)
        guard !basis.isEmpty, seconds > 0 else { return nil }
        let perSecond = basis.map { ($0.runs.costUSD ?? 0) / $0.duration }.sorted()
        return perSecond[perSecond.count / 2] * seconds
    }
}
