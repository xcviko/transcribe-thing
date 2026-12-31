import AVFoundation
import Foundation
import Testing
@testable import TranscribeThing

// Save Recording…: a dictation's own file, and a call's two tracks as the one the models hear.

private let rate = Recording.sampleRate

private func tone(_ frequency: Double, seconds: Double, level: Float = 0.2) -> [Float] {
    (0..<Int(seconds * rate)).map { level * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
}

/// How loud `samples` are from `start` to `end` seconds.
private func rms(_ samples: [Float], _ start: Double, _ end: Double) -> Float {
    let piece = samples[Int(start * rate)..<min(samples.count, Int(end * rate))]
    return (piece.reduce(0) { $0 + $1 * $1 } / Float(max(1, piece.count))).squareRoot()
}

@MainActor @Suite(.serialized) struct RecordingSaveTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func date(_ text: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return try #require(formatter.date(from: text))
    }

    /// Both sides in one file, as the requests have them: the mic silent while muted, the length of the longer track.
    @Test func aCallIsSavedAsTheOneTrackTheModelHears() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let mic = folder.appendingPathComponent("mic.m4a"), remote = folder.appendingPathComponent("remote.m4a")
        try RecordingFile.aac(tone(300, seconds: 4), mic)
        try RecordingFile.aac([Float](repeating: 0, count: Int(3 * rate)) + tone(900, seconds: 3), remote)
        var call = CallRecord(id: UUID(), startedAt: try Self.date("2026-12-26 15:09:04"), appName: "Telegram", status: .done)
        call.micFile = "mic.m4a"
        call.remoteFile = "remote.m4a"
        call.micSeconds = 4
        call.remoteSeconds = 6
        call.muteIntervals = [CallInterval(start: 1, end: 2)]
        let file = try #require(RecordingFileToSave.call(call, mic: mic, remote: remote))
        #expect(file.name == "\(CallFormat.title(call)) 2026-12-26.m4a" && file.type == .mpeg4Audio)

        let saved = folder.appendingPathComponent("saved.m4a")
        try file.save(to: saved)
        let samples = try #require(RecordingFile.read(saved))
        #expect(abs(Double(samples.count) / rate - 6) < RecordingFile.lengthTolerance)
        let one: Float = 0.2 * CallMix.gain / Float(2).squareRoot()
        #expect(abs(rms(samples, 0.2, 0.8) - one) < 0.01, "the mic, at its level in the mix")
        #expect(rms(samples, 1.2, 1.8) < 0.005, "muted")
        #expect(abs(rms(samples, 3.2, 3.8) - one * Float(2).squareRoot()) < 0.015, "both at once")
        #expect(abs(rms(samples, 4.5, 5.5) - one) < 0.01, "the other side alone")
    }

    /// One track is the file as it is; a call without audio has nothing to save. The names a file can't have are
    /// cleaned.
    @Test func oneTrackIsCopied() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("audio.m4a")
        try RecordingFile.aac(tone(300, seconds: 2), audio)
        var call = CallRecord(id: UUID(), startedAt: Date(), appName: "", status: .done)
        #expect(RecordingFileToSave.call(call, mic: nil, remote: nil) == nil)
        call.file = CallFileSource(name: "Interview: part 1.mp4", path: "", isVideo: true, importedAt: Date())
        let file = try #require(RecordingFileToSave.call(call, mic: nil, remote: audio))
        #expect(file.name == "Interview- part 1.m4a")
        let saved = folder.appendingPathComponent("saved.m4a")
        try file.save(to: saved)
        #expect(try Data(contentsOf: saved) == Data(contentsOf: audio))
        #expect(RecordingFileToSave.fileName("  ", or: "Call") == "Call")
    }

    /// A dictation's file goes as it's kept, the very bytes sent to the model, named by when it was said.
    @Test func aDictationIsSavedAsItsKept() throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        try RecordingFile.aac(tone(300, seconds: 2), audio)
        var entry = TranscriptEntry(createdAt: try Self.date("2026-12-26 15:09:04"), text: "Привет", engine: .gigaam,
                                    status: .success, audioDuration: 2, voicedSeconds: 1)
        #expect(RecordingFileToSave.dictation(entry, audio: audio).name == "Dictation 2026-12-26 at 15.09.04.m4a")
        entry.importedFrom = "Voice 12.ogg"
        let file = RecordingFileToSave.dictation(entry, audio: audio)
        #expect(file.name == "Voice 12.m4a")
        let saved = folder.appendingPathComponent(file.name)
        try file.save(to: saved)
        #expect(try Data(contentsOf: saved) == Data(contentsOf: audio))
        #expect(RecordingFileToSave.dictation(entry, audio: folder.appendingPathComponent("a.wav")).type == .wav)
    }

    /// It says it's there, with the folder to open; the next one is offered the same folder. A file it replaces stays
    /// whole when the new one can't be made; Cancel writes nothing.
    @Test func savingAsksWhereAndSaysHowItWent() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let toasts = AppEnvironment.preview().toasts
        let saves = RecordingSaves()
        let destination = folder.appendingPathComponent("call.m4a")
        var offered: [URL?] = []
        saves.ask = { _, folder in
            offered.append(folder)
            return destination
        }
        let id = UUID()
        await saves.save(RecordingFileToSave(name: "call.m4a") { try Data("one".utf8).write(to: $0) }, of: id, toasts: toasts)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "one" && saves.running.isEmpty)
        var notice = try #require(toasts.notices.last)
        #expect(notice.title == "Recording saved" && notice.actions.first?.kind == .showInFinder(destination))

        await saves.save(RecordingFileToSave(name: "call.m4a") { _ in throw CocoaError(.fileWriteOutOfSpace) }, of: id, toasts: toasts)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "one", "what was there stays")
        notice = try #require(toasts.notices.last)
        #expect(notice.title == "Couldn’t save the recording" && notice.body != nil)

        await saves.save(RecordingFileToSave(name: "call.m4a") { try Data("two".utf8).write(to: $0) }, of: id, toasts: toasts)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "two")
        #expect(offered.map { $0?.standardizedFileURL.path } == [nil, folder.standardizedFileURL.path, folder.standardizedFileURL.path])

        saves.ask = { _, _ in nil }
        await saves.save(RecordingFileToSave(name: "call.m4a") { _ in Issue.record("canceled") }, of: id, toasts: toasts)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["call.m4a"], "nothing left beside it")
    }
}
