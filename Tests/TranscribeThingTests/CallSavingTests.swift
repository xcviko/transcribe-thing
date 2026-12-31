import Foundation
import Testing
@testable import TranscribeThing

/// What a quit or an update's restart must not cost a call: a change not saved yet, a recording being finished, a
/// merge halfway through its files.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct CallSavingTests {
    private func makeStore() async -> (store: CallStore, paths: AppPaths) {
        let paths = AppPaths.temporary()
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        return (store, paths)
    }

    private func saved(_ paths: AppPaths) throws -> [CallRecord] {
        try CallStore.readRecords(from: Data(contentsOf: paths.callsFile))
    }

    @Test func quittingSavesAChangeMadeJustBefore() async throws {
        let (store, paths) = await makeStore()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let call = CallRecord(id: UUID(), startedAt: Date(), appName: "Discord", status: .done)
        store.upsert(call)
        store.rename(speaker: "Speaker 2", to: "Anna", in: call.id)
        store.flushNow()
        #expect(try saved(paths).first?.speakerNames == ["Speaker 2": "Anna"], "on disk as it returns")

        try FileManager.default.removeItem(at: paths.callsFile)
        store.flushNow()
        #expect(!FileManager.default.fileExists(atPath: paths.callsFile.path), "nothing changed: nothing written")
    }

    /// Quit before the calls were read: the empty list never takes their place.
    @Test func quittingBeforeTheCallsAreReadKeepsThem() async throws {
        let (store, paths) = await makeStore()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        store.upsert(CallRecord(id: UUID(), startedAt: Date(), appName: "Discord", status: .done))
        store.flushNow()
        CallStore(paths: paths, settings: .inMemory()).flushNow()
        #expect(try saved(paths).count == 1)
    }

    /// A launch with nothing to bring back or settle leaves calls.json as it is.
    @Test func aLaunchThatChangesNothingWritesNothing() async throws {
        let paths = AppPaths.temporary()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        let id = UUID()
        let written = Data("""
            { "version": 1, "calls": [ { "id": "\(id.uuidString)", "startedAt": "2026-10-01T10:00:00Z",
            "appName": "Zoom", "status": "done" } ] }
            """.utf8)
        try written.write(to: paths.callsFile)
        let store = CallStore(paths: paths, settings: .inMemory())
        store.load()
        await store.waitForRecovery()
        store.flushNow()
        #expect(store.calls.map(\.id) == [id])
        #expect(try Data(contentsOf: paths.callsFile) == written)
    }

    /// A call that ended is still being finished: an update's restart waits until it's in the store.
    @Test func aCallBeingFinishedKeepsTheMonitorBusy() async throws {
        let rig = CallMonitorTests.Rig()
        defer { try? FileManager.default.removeItem(at: rig.paths.root) }
        #expect(!rig.monitor.isBusy)
        rig.monitor.startManual()
        #expect(rig.monitor.isBusy)
        rig.monitor.stop(keep: true)
        #expect(!rig.monitor.isRecording && rig.monitor.isBusy, "its files are being closed and encoded")
        await rig.monitor.waitForEndings()
        #expect(!rig.monitor.isBusy)
        await rig.transcriber.waitUntilIdle()
    }

    // MARK: Merging

    /// Two calls 10 s apart, 3 s and 2 s long, each with a mic track.
    private func twoCalls(in store: CallStore) throws -> (earlier: CallRecord, later: CallRecord) {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func stored(at offset: TimeInterval, seconds: Double) throws -> CallRecord {
            var call = CallRecord(id: UUID(), startedAt: start.addingTimeInterval(offset),
                                  endedAt: start.addingTimeInterval(offset + seconds), appName: "Discord",
                                  bundleID: "com.hnc.Discord", service: .discord, status: .waiting)
            let folder = store.folder(for: call.id)
            _ = try CallAudio.write(CallRejoinTests.voice(seconds: seconds, pitch: 220),
                                    to: folder.appendingPathComponent("mic.m4a"))
            call.micFile = "mic.m4a"
            call.micSeconds = seconds
            store.upsert(call)
            return call
        }
        return (try stored(at: 0, seconds: 3), try stored(at: 10, seconds: 2))
    }

    /// While two calls are merged, both say so, and neither can be merged again, transcribed or continued.
    @Test func bothCallsAreMarkedWhileTheyMerge() async throws {
        let (store, paths) = await makeStore()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let (earlier, later) = try twoCalls(in: store)
        let transcriber = CallTranscriber(store: store) { _, _, _, _ in CloudResult(text: "[]") }
        let merge = Task { await store.merge(later.id, into: earlier.id)?.call }
        await waitForObserved { !store.merging.isEmpty }
        #expect(store.merging == [earlier.id, later.id] && store.isWorking)
        #expect(store.callBefore(later) == nil)
        let second = await store.merge(later.id, into: earlier.id)?.call
        #expect(second == nil, "one merge at a time")
        #expect(store.merging == [earlier.id, later.id], "the one refused leaves the first one's marks")
        transcriber.transcribe(later.id)
        #expect(!transcriber.isWorking)
        #expect(store.continuedCall(continuedBy: "com.hnc.Discord", service: .discord, pageTitle: nil, manual: false,
                                    startedAt: later.startedAt.addingTimeInterval(20)) == nil)
        let merged = try #require(await merge.value)
        #expect(store.merging.isEmpty && !store.isWorking)
        #expect(store.calls.map(\.id) == [earlier.id] && abs(merged.duration - 12) < 0.1)
    }

    /// A merge that can't read a track leaves both calls as they were, unmarked.
    @Test func aMergeThatFailsClearsItsMarks() async throws {
        let (store, paths) = await makeStore()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let (earlier, later) = try twoCalls(in: store)
        try Data([1]).write(to: store.folder(for: later.id).appendingPathComponent("mic.m4a"))
        let merged = await store.merge(later.id, into: earlier.id)?.call
        #expect(merged == nil && store.merging.isEmpty && store.calls.count == 2)
        #expect(store.callBefore(later)?.id == earlier.id)
    }

    /// The earlier call deleted while the two merge: it stays deleted, and the later one stays as it was.
    @Test func aCallDeletedWhileItMergesStaysDeleted() async throws {
        let (store, paths) = await makeStore()
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let (earlier, later) = try twoCalls(in: store)
        let merge = Task { await store.merge(later.id, into: earlier.id)?.call }
        await waitForObserved { !store.merging.isEmpty }
        store.delete(earlier.id)
        let merged = await merge.value
        #expect(merged == nil)
        await store.flush()
        #expect(store.calls.map(\.id) == [later.id] && store.merging.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.folder(for: earlier.id).path))
        #expect(FileManager.default.fileExists(atPath: store.folder(for: later.id).appendingPathComponent("mic.m4a").path))
    }
}
