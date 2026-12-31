import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// A recording as a file of the person's own: the audio the models hear, not the app's working files.
/// - A dictation is kept as the very file that's sent: it's copied.
/// - A call is kept as two tracks, the person's mic and the other side, and is only one while it's being sent. It's mixed
///   here the same way (`CallTranscriber.mixed`), over the same parts, so the file sounds as the model heard it: the mic
///   silent while muted, 16 kHz, at the same bit rate.
/// - A call made from a file has one track: it's copied.
struct RecordingFileToSave: Sendable {
    /// What the save panel suggests, with its extension.
    var name: String
    /// Writes the audio to a new file at the URL.
    var write: @Sendable (URL) throws -> Void

    var type: UTType { name.lowercased().hasSuffix(".wav") ? .wav : .mpeg4Audio }

    /// "Dictation 2026-12-26 at 15.09.04.m4a", or the name of the file it was made from.
    static func dictation(_ entry: TranscriptEntry, audio: URL) -> RecordingFileToSave {
        let title = entry.importedFrom.map { ($0 as NSString).deletingPathExtension }
            ?? "Dictation \(day(entry.createdAt)) at \(time(entry.createdAt))"
        return RecordingFileToSave(name: "\(fileName(title, or: "Dictation")).\(audio.pathExtension)") {
            try FileManager.default.copyItem(at: audio, to: $0)
        }
    }

    /// "Friday release 2026-12-26.m4a": the call's title and its day; one made from a file has that file's name. nil
    /// for a call without audio.
    static func call(_ call: CallRecord, mic: URL?, remote: URL?) -> RecordingFileToSave? {
        guard mic != nil || remote != nil else { return nil }
        let title = call.file.map { ($0.name as NSString).deletingPathExtension }
            ?? "\(fileName(CallFormat.title(call), or: "Call")) \(day(call.startedAt))"
        let name = "\(fileName(title, or: "Call")).m4a"
        if mic == nil, let remote {
            return RecordingFileToSave(name: name) { try FileManager.default.copyItem(at: remote, to: $0) }
        }
        let plan = CallTranscriber.Plan(remote: remote, mic: mic,
                                        remoteSamples: Int(call.remoteSeconds * Recording.sampleRate),
                                        micSamples: Int(call.micSeconds * Recording.sampleRate),
                                        mutes: call.muteIntervals, userName: nil, service: nil)
        return RecordingFileToSave(name: name) { try mix(plan, to: $0) }
    }

    /// The call `plan` describes as one .m4a, a part at a time, as its requests take it.
    static func mix(_ plan: CallTranscriber.Plan, to url: URL,
                    read: @Sendable (URL, Range<Int>) throws -> [Float] = { try CallAudio.read($0, range: $1) }) throws {
        let total = max(plan.remote == nil ? 0 : plan.remoteSamples, plan.mic == nil ? 0 : plan.micSamples)
        guard total > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let parts = CallTranscriber.chunks(totalSamples: total, maxSeconds: CallTranscriber.maxChunkSeconds)
        try CloudAudio.writeM4A(bitRate: RecordingFile.bitRate,
                                reservingSeconds: Double(total) / Recording.sampleRate, to: url) { append in
            for part in parts { try autoreleasepool { try append(CallTranscriber.mixed(plan, part, read: read)) } }
        }
    }

    /// Writes the audio beside its place first: `destination` is a whole file or what was there before.
    func save(to destination: URL) throws {
        let manager = FileManager.default
        let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination,
                                     create: true)
        defer { try? manager.removeItem(at: folder) }
        let made = folder.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
        try write(made)
        // The panel has asked about a file already there.
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: made)
        } else {
            try manager.moveItem(at: made, to: destination)
        }
    }

    /// `title` without what a file's name can't have ("/", ":"), and not too long; `fallback` for one with nothing left.
    static func fileName(_ title: String, or fallback: String) -> String {
        var name = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if name.count > 80 { name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? fallback : name
    }

    private static func day(_ date: Date) -> String { stamp(date, "yyyy-MM-dd") }
    private static func time(_ date: Date) -> String { stamp(date, "HH.mm.ss") }

    private static func stamp(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

/// Save Recording… in a dictation's menu, a call's, and on a call's page: asks where, writes the file off the main thread
/// (an hour's call takes a few seconds to mix), and says it's there.
@MainActor @Observable
final class RecordingSaves {
    /// Dictations and calls being written now: asked for again, they'd be written twice.
    private(set) var running: Set<UUID> = []
    /// Where the last one went: the next is offered the same folder.
    @ObservationIgnored private var folder: URL?
    /// Asks where to save; replaced in tests. nil: canceled.
    @ObservationIgnored var ask: (RecordingFileToSave, URL?) async -> URL? = RecordingSaves.panel

    func save(_ file: RecordingFileToSave, of id: UUID, toasts: ToastCenter) async {
        guard !running.contains(id), let destination = await ask(file, folder), !running.contains(id) else { return }
        folder = destination.deletingLastPathComponent()
        running.insert(id)
        let saved = await Task.detached(priority: .userInitiated) { Result { try file.save(to: destination) } }.value
        running.remove(id)
        switch saved {
        case .success: toasts.post(Self.saved(destination))
        case .failure(let error):
            Log.app.error("Couldn’t save a recording: \(error.localizedDescription, privacy: .public)")
            toasts.post(Self.failed(error.localizedDescription))
        }
    }

    static func saved(_ url: URL) -> Notice {
        Notice(dedupeKey: "recording.saved", style: .success, symbol: "checkmark.circle", title: "Recording saved",
               actions: [NoticeAction(title: "Show in Finder", kind: .showInFinder(url))], lifetime: .seconds(10))
    }

    static func failed(_ why: String) -> Notice {
        Notice(dedupeKey: "recording.saved", style: .error, symbol: "exclamationmark.triangle",
               title: "Couldn’t save the recording", body: why)
    }

    private static func panel(_ file: RecordingFileToSave, in folder: URL?) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [file.type]
        panel.nameFieldStringValue = file.name
        panel.directoryURL = folder ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        return await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
        }
    }
}

extension HubContext {
    /// Save Recording… of a dictation: the file it was transcribed from.
    func saveRecording(_ entry: TranscriptEntry) {
        guard !isPreview else { return }
        guard let audio = history.savedRecordingURL(for: entry) else {
            toasts.post(RecordingSaves.failed("It’s no longer on this Mac."))
            return
        }
        Task { await recordingSaves.save(.dictation(entry, audio: audio), of: entry.id, toasts: toasts) }
    }

    /// Save Recording… of a call: both sides in one file.
    func saveRecording(_ call: CallRecord) {
        guard !isPreview, !calls.merging.contains(call.id),
              let file = RecordingFileToSave.call(call, mic: calls.audioURL(of: call, track: .mic),
                                                  remote: calls.audioURL(of: call, track: .remote)) else { return }
        Task { await recordingSaves.save(file, of: call.id, toasts: toasts) }
    }
}
