import Foundation

/// Samples of the voices a call's transcript already has, sent ahead of the audio of its next request (its next part, or
/// speech an answer left out), so a name stays with its voice. Names alone don't do it: told only that "Speaker 1" and
/// "Speaker 2" were heard, Gemini numbered the voices of the next part anew, and two people traded names halfway
/// through a meeting.
///
/// A speaker's sample is cut from the middle of their longest turns, where nobody else has a phrase: the times are the
/// model's own and drift by a second or two in a long part, so a turn's edges may be someone else's. Someone who only
/// ever said a few words has none, and goes by name. The person's own comes from their mic when it has a clean one
/// (`CallVoiceSample`).
enum CallVoices {
    /// Where a speaker's sample is in the reel.
    struct Voice: Equatable, Sendable {
        var speaker: String
        var start: TimeInterval
        var end: TimeInterval
    }

    struct Reel: Equatable, Sendable {
        /// The samples one after another, as an .m4a.
        var data: Data
        var seconds: TimeInterval
        var voices: [Voice]
    }

    /// The turns a speaker's sample is cut from, and how much of each.
    static let clipsPerVoice = 2
    static let clipSeconds: TimeInterval = 7
    /// Less of a turn than this isn't worth a place.
    static let minClipSeconds: TimeInterval = 2.5
    /// Left out at both ends of a turn that has it to spare.
    static let margin: TimeInterval = 1.5
    /// Phrases of one speaker this close are one turn.
    static let maxGap: TimeInterval = 1.5
    /// Silence between a speaker's clips, and between speakers.
    static let pause: TimeInterval = 0.3
    static let voicePause: TimeInterval = 1
    /// The speakers who said the most, when there are more.
    static let maxVoices = 8
    /// The share of a clip with speech in it: less, and the times there are off.
    static let minVoicedShare = 0.4

    /// Where each speaker of `segments` can be heard alone, on the segments' clock: the best stretches first, for the
    /// speakers who said the most first. Phrases said while muted aren't in the audio.
    static func stretches(in segments: [CallTranscript.Segment]) -> [(speaker: String, stretches: [CallInterval])] {
        let ordered = segments.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var turns: [(speaker: String, start: TimeInterval, end: TimeInterval)] = []
        // Where the phrases before end: one that runs into the next speaker's makes both unsure there.
        var reached: TimeInterval = 0
        for phrase in ordered {
            if let last = turns.last, last.speaker == phrase.speaker, !phrase.duringMute,
               phrase.start - last.end <= maxGap {
                turns[turns.count - 1].end = max(last.end, phrase.end)
            } else {
                if let last = turns.last { turns[turns.count - 1].end = min(last.end, phrase.start) }
                turns.append((phrase.duringMute ? "" : phrase.speaker, max(phrase.start, reached), phrase.end))
            }
            reached = max(reached, phrase.end)
        }
        var talk: [String: TimeInterval] = [:]
        var found: [String: [CallInterval]] = [:]
        for turn in turns where !turn.speaker.isEmpty {
            let length = turn.end - turn.start
            talk[turn.speaker, default: 0] += max(0, length)
            guard length >= minClipSeconds else { continue }
            let edge = min(margin, (length - minClipSeconds) / 2)
            let clip = min(clipSeconds, length - 2 * edge), middle = (turn.start + turn.end) / 2
            found[turn.speaker, default: []].append(CallInterval(start: middle - clip / 2, end: middle + clip / 2))
        }
        // The longest first; as long, the later one: a voice is asked about in what comes next.
        return talk.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.compactMap { speaker, _ in
            found[speaker].map { stretches in
                (speaker, stretches.sorted {
                    let one = $0.end - $0.start, other = $1.end - $1.start
                    return one != other ? one > other : $0.start > $1.start
                })
            }
        }
    }

    /// The reel for what `segments` have so far (on the call's clock), or nil when no one but the person can be heard
    /// alone. `person`: their name and where their mic's sample is from, which goes first.
    static func make(_ plan: CallTranscriber.Plan, segments: [CallTranscript.Segment],
                     person: (name: String, spans: [CallInterval])?,
                     read: @Sendable (URL, Range<Int>) throws -> [Float]) throws -> (samples: [Float], voices: [Voice])? {
        var samples: [Float] = []
        var voices: [Voice] = []
        func silence(_ seconds: TimeInterval) -> [Float] {
            [Float](repeating: 0, count: Int((seconds * Recording.sampleRate).rounded()))
        }
        func add(_ speaker: String, _ clips: [[Float]]) {
            if !voices.isEmpty { samples += silence(voicePause) }
            let start = Double(samples.count) / Recording.sampleRate
            for (index, clip) in clips.enumerated() {
                if index > 0 { samples += silence(pause) }
                samples += clip
            }
            voices.append(Voice(speaker: speaker, start: start, end: Double(samples.count) / Recording.sampleRate))
        }
        if let person {
            let own = try CallVoiceSample.samples(plan, spans: person.spans, read: read)
            if !own.isEmpty { add(person.name, [own]) }
        }
        let total = max(plan.remote == nil ? 0 : plan.remoteSamples, plan.mic == nil ? 0 : plan.micSamples)
        var heard = 0
        for (speaker, stretches) in Self.stretches(in: segments) where heard < maxVoices && speaker != person?.name {
            var clips: [[Float]] = []
            for stretch in stretches.prefix(3 * clipsPerVoice) where clips.count < clipsPerVoice {
                let from = Int((stretch.start * Recording.sampleRate).rounded())
                let to = min(total, Int((stretch.end * Recording.sampleRate).rounded()))
                guard to > from else { continue }
                let clip = try CallTranscriber.mixed(plan, from..<to, read: read)
                let length = Double(clip.count) / Recording.sampleRate
                guard VoicedFrames(clip).seconds(from: 0, to: length) >= minVoicedShare * length else { continue }
                clips.append(clip)
            }
            guard !clips.isEmpty else { continue }
            add(speaker, clips)
            heard += 1
        }
        return heard > 0 ? (samples, voices) : nil
    }

    // MARK: Names learned later

    /// "NAME: Speaker 1 = Александр": how an answer says whose voice a numbered one is, so they have one name all
    /// through (`CallPrompts.voicesNames`).
    private static let nameLine = try! NSRegularExpression(
        pattern: #"^[\s*_`\[]*NAME[\]*_]*\s*:\s*(.+?)\s*(?:=|→|->)\s*(.+?)[\s*_`.\]]*$"#, options: [.anchorsMatchLines])

    /// `answer` without its name lines, and the names in them: numbered speaker → name.
    static func names(in answer: String) -> (rest: String, names: [String: String]) {
        let whole = NSRange(answer.startIndex..., in: answer)
        var names: [String: String] = [:]
        for match in nameLine.matches(in: answer, range: whole) {
            guard let speaker = Range(match.range(at: 1), in: answer), let name = Range(match.range(at: 2), in: answer)
            else { continue }
            names[String(answer[speaker])] = String(answer[name])
        }
        guard !names.isEmpty else { return (answer, [:]) }
        return (nameLine.stringByReplacingMatches(in: answer, range: whole, withTemplate: ""), names)
    }

    /// The renames `names` make: only a numbered speaker heard before (`roster`), to a real name that no one heard
    /// before has, and that no two of them get.
    static func renames(_ names: [String: String], roster: [String], me: String) -> [String: String] {
        func key(_ name: String) -> String { name.trimmingCharacters(in: .whitespaces).lowercased() }
        let taken = Set(roster.map(key) + [key(me), "me"])
        let proposed = names.filter { speaker, name in
            roster.contains(speaker) && CallVideoNames.isGeneric(speaker) && !name.isEmpty
                && name.count <= CallVideoNames.maxNameLength && !CallVideoNames.isGeneric(name)
                && !taken.contains(key(name))
        }
        var count: [String: Int] = [:]
        for name in proposed.values { count[key(name), default: 0] += 1 }
        return proposed.filter { count[key($0.value)] == 1 }
    }
}
