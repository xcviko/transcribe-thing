import Foundation
import os
import Testing
@testable import TranscribeThing

// The voices heard so far, sent ahead of a call's next request so a name stays with its voice (`CallVoices`), and the
// names a later part gives numbered speakers. No real request: Gemini is a fake.

private let rate = Recording.sampleRate

private func phrase(_ start: Double, _ end: Double, _ speaker: String, muted: Bool = false) -> CallTranscript.Segment {
    var segment = CallTranscript.Segment(start: start, end: end, side: .remote, speaker: speaker, text: "…")
    segment.duringMute = muted
    return segment
}

@Suite struct CallVoicesTests {
    /// A speaker is heard in the middle of their longest turns, phrases of one turn joined; never where someone else
    /// has a phrase, nor while muted. A few words have no sample. Who said the most goes first.
    @Test func samplesComeFromTheMiddleOfTheLongestTurns() throws {
        let found = CallVoices.stretches(in: [
            phrase(0, 8, "Speaker 1"), phrase(8.5, 20, "Speaker 1"),
            phrase(20, 24, "Аня"),
            phrase(24, 25, "Олег"),
            phrase(30, 34, "Speaker 1"),
            phrase(40, 60, "Sam", muted: true),
            phrase(70, 80, "Аня"), phrase(77, 79, "Олег"),
        ])
        #expect(found.map(\.speaker) == ["Speaker 1", "Аня"], "Олег said too little, Sam was muted")
        #expect(found[0].stretches == [CallInterval(start: 6.5, end: 13.5), CallInterval(start: 30.75, end: 33.25)])
        // Until Олег cuts in, and nothing of what comes after him: it may be either.
        #expect(found[1].stretches == [CallInterval(start: 71.5, end: 75.5), CallInterval(start: 20.75, end: 23.25)])
        #expect(CallVoices.stretches(in: []).isEmpty)
    }

    /// The reel: the person first, from their mic, then each voice, with where each one is. A stretch with no speech in
    /// it isn't anyone's voice. No one but the person: no reel, their sample goes alone.
    @Test func theReelSaysWhereEachVoiceIs() throws {
        let speech = ImportedAudioTests.speechLike(seconds: 60, rate: rate)
        var remote = speech
        for index in Int(40 * rate)..<Int(60 * rate) { remote[index] = 0 }
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/remote.m4a"), mic: URL(fileURLWithPath: "/mic.m4a"),
                                        remoteSamples: remote.count, micSamples: speech.count, mutes: [],
                                        userName: "Sam", service: nil)
        let track = remote
        let read: @Sendable (URL, Range<Int>) throws -> [Float] = { url, range in
            Array((url.lastPathComponent == "mic.m4a" ? [Float](repeating: 0, count: speech.count) : track)[range])
        }
        let segments = [phrase(0, 10, "Аня"), phrase(12, 22, "Sam"), phrase(24, 34, "Speaker 1"), phrase(42, 58, "Олег")]
        let made = try #require(try CallVoices.make(plan, segments: segments,
                                                    person: ("Sam", [CallInterval(start: 1, end: 9)]), read: read))
        #expect(made.voices.map(\.speaker) == ["Sam", "Speaker 1", "Аня"] || made.voices.map(\.speaker) == ["Sam", "Аня", "Speaker 1"])
        #expect(made.voices[0].start == 0 && made.voices[0].end == 8)
        #expect(made.voices[1].start == 9 && made.voices[1].end == 16 && made.voices[2].start == 17)
        #expect(Double(made.samples.count) / rate == 24)
        #expect(try CallVoices.make(plan, segments: [phrase(12, 22, "Sam")], person: ("Sam", [CallInterval(start: 1, end: 9)]),
                                    read: read) == nil)
        #expect(try CallVoices.make(plan, segments: [], person: nil, read: read) == nil)
    }

    @Test func aNameLineIsReadAndTakenOut() {
        let answer = "[00:01-00:03] Speaker 1: Это Александр.\n[00:04-00:05] Аня: Имя: Олег = друг.\n\nNAME: Speaker 1 = Александр"
        let read = CallVoices.names(in: answer)
        #expect(read.names == ["Speaker 1": "Александр"])
        #expect(!read.rest.contains("NAME") && read.rest.contains("Имя: Олег = друг."))
        #expect(CallVoices.names(in: "**NAME: Speaker 2 = Аня**").names == ["Speaker 2": "Аня"])
        #expect(CallVoices.names(in: "[00:01-00:03] Аня: Да.").names.isEmpty)

        let roster = ["Speaker 1", "Speaker 2", "Даниил", "Sam"]
        func renames(_ names: [String: String]) -> [String: String] { CallVoices.renames(names, roster: roster, me: "Sam") }
        #expect(renames(["Speaker 1": "Александр"]) == ["Speaker 1": "Александр"])
        #expect(renames(["Speaker 1": "даниил", "Speaker 2": "Sam"]).isEmpty, "someone else is called that")
        #expect(renames(["Speaker 1": "Аня", "Speaker 2": "аня"]).isEmpty, "two to one name")
        #expect(renames(["Даниил": "Олег", "Speaker 9": "Олег", "Speaker 1": "Speaker 2"]).isEmpty)
    }

    /// The meeting that went wrong: two unnamed voices, in parts. The second part goes with both voices and where they
    /// are; its answer learns who Speaker 1 is, and they have that name in the part before too, and from then on.
    @Test func aLaterPartHearsTheVoicesAndNamesThem() async throws {
        let sent = OSAllocatedUnfairLock(initialState: [(prompt: String, voices: Data?)]())
        let audio = ImportedAudioTests.speechLike(seconds: 91, rate: rate)
        let plan = CallTranscriber.Plan(remote: URL(fileURLWithPath: "/audio.m4a"), mic: nil, remoteSamples: Int(90 * rate),
                                        micSamples: 0, mutes: [], userName: nil, service: nil, file: "Встреча.m4a")
        let outcome = try await CallTranscriber.run(plan, maxChunkSeconds: 30, send: { _, prompt, _, voices in
            let part = sent.withLock { sent in
                sent.append((prompt, voices))
                return sent.count
            }
            let text = switch part {
            case 1: "[00:01-00:12] Speaker 1: Мы клиника.\n[00:13-00:26] Speaker 2: А мы делаем продукт."
            case 2: "[00:01-00:10] Speaker 2: Давайте дальше.\n[00:12-00:26] Speaker 1: Меня зовут Александр.\n"
                + "NAME: Speaker 1 = Александр"
            default: "[00:01-00:10] Александр: Договорились.\n[00:12-00:26] Speaker 2: До встречи."
            }
            return CloudResult(text: text)
        }, read: { _, range in Array(audio[range]) })
        let requests = sent.withLock { $0 }
        #expect(requests.count == 3)
        #expect(requests[0].voices == nil && requests[0].prompt.hasPrefix("This audio is a recording from the file"))
        #expect(!requests[0].prompt.contains("NAME:"))
        #expect(requests[1].voices != nil && requests[2].voices != nil)
        let second = requests[1].prompt
        #expect(second.hasPrefix("You get two audios. The first holds samples of the voices heard earlier in this recording, "
                                 + "one speaker after another:\n00:00-00:07 Speaker 2\n00:08-00:15 Speaker 1\n"))
        #expect(second.contains("The second audio is a recording from the file \"Встреча.m4a\"."))
        #expect(second.contains("Earlier in this recording these speakers were heard: Speaker 1, Speaker 2."))
        #expect(second.hasSuffix("NAME: Speaker 2 = their name"))
        #expect(requests[2].prompt.contains("these speakers were heard: Александр, Speaker 2."))
        #expect(outcome.transcript.segments.map(\.speaker)
            == ["Александр", "Speaker 2", "Speaker 2", "Александр", "Александр", "Speaker 2"])
        #expect(outcome.renamed == ["Speaker 1": "Александр"])
    }
}
