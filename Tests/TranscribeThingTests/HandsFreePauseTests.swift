import Foundation
import Testing
@testable import TranscribeThing

/// Pause on the hands-free pill: the mic closes, what was said is kept, and the dictation goes on, finishes or is canceled
/// as one.
@MainActor
@Suite(.serialized) struct HandsFreePauseTests {
    typealias Rig = DictationResumeTests.Rig

    // MARK: The machine

    @Test func pauseStopsTheClockAndGoesOn() {
        var m = DictationMachine()
        #expect(m.handle(.pause, now: 1).isEmpty && !m.isPaused, "nothing to pause")
        _ = m.handle(.handsFreeToggle, now: 10)
        #expect(m.handle(.pause, now: 25) == [.pauseCapture, .playSound(.pasteHeld)])
        #expect(m.isPaused && m.isRecording && m.mode == .handsFree && m.capture == .locked(startedAt: 10))
        #expect(m.handle(.pause, now: 85) == [.continueCapture, .playSound(.pasteTakenBack)])
        #expect(!m.isPaused && m.capture == .locked(startedAt: 70), "15 s recorded, the minute away left out")
    }

    /// Push-to-talk has a key held down: there's nothing to pause.
    @Test func onlyHandsFreePauses() {
        var m = DictationMachine()
        _ = m.handle(.pttDown, now: 1)
        _ = m.handle(.timer(.arming), now: 1.2)
        #expect(m.handle(.pause, now: 2).isEmpty && !m.isPaused)
    }

    /// Paused, fn Space goes on, a tap of fn finishes, a key with fn (fn P) works on it and leaves it paused.
    @Test func theKeysWhilePaused() {
        func paused() -> DictationMachine {
            var m = DictationMachine()
            _ = m.handle(.handsFreeToggle, now: 10)
            _ = m.handle(.pause, now: 20)
            return m
        }
        var m = paused()
        _ = m.handle(.pttDown, now: 30)
        #expect(m.handle(.handsFreeToggle, now: 30.1) == [.continueCapture, .playSound(.pasteTakenBack)])
        #expect(m.handle(.pttUp, now: 30.2).isEmpty && m.isRecording && !m.isPaused, "fn of fn Space doesn't finish it")
        m = paused()
        _ = m.handle(.pttDown, now: 30)
        #expect(m.handle(.pttUp, now: 30.1) == [.stopCaptureAndTranscribe(mode: .handsFree), .playSound(.stop)])
        #expect(!m.isPaused && !m.isRecording)
        m = paused()
        _ = m.handle(.pttDown, now: 30)
        #expect(m.handle(.polish, now: 30.1) == [.polish] && m.isPaused)
        for input in [DictationMachine.Input.cancel, .pillCancel, .discard, .pillStop] {
            m = paused()
            _ = m.handle(input, now: 31)
            #expect(!m.isPaused && !m.isRecording, "\(input)")
        }
        // The next dictation starts unpaused.
        _ = m.handle(.handsFreeToggle, now: 40)
        #expect(!m.isPaused)
    }

    // MARK: The dictation

    /// Hands-free for `seconds`, then Pause.
    private func paused(_ rig: Rig, after first: Recording) {
        rig.h.controller.start()
        rig.h.recorder.next = first
        rig.h.controller.send(.handsFreeToggle)
        rig.now += first.duration
        rig.h.pill.onPause?()
    }

    @Test func bothPartsAreOneDictation() async throws {
        let rig = Rig()
        rig.result = { _, _ in "one two" }
        let first = DictationResumeTests.speech(seconds: 3), second = DictationResumeTests.speech(seconds: 2)
        paused(rig, after: first)
        #expect(!rig.h.recorder.isCapturing, "the mic is closed")
        #expect(rig.h.pill.phase == .locked && rig.h.pill.isRecordingPaused && rig.h.controller.machine.isRecording)
        #expect(rig.h.toasts.notices.isEmpty && rig.transcribed.isEmpty)
        let shown = try #require(rig.h.pill.recordingStartedAt), at = try #require(rig.h.pill.recordingPausedAt)
        #expect(abs(at.timeIntervalSince(shown) - 3) < 0.6, "the timer stands at what was recorded")

        rig.now += 60
        rig.h.recorder.next = second
        rig.h.pill.onPause?()
        #expect(rig.h.recorder.isCapturing && rig.h.recorder.lastPrefix?.id == first.id && !rig.h.pill.isRecordingPaused)
        let start = try #require(rig.h.pill.recordingStartedAt)
        #expect(abs(Date().timeIntervalSince(start) - 3) < 0.6, "and goes on from there")
        rig.now += 2
        rig.h.controller.send(.pillStop)
        try await waitUntil { rig.pasted == ["one two"] && rig.h.controller.machine.activeJobs == 0 }
        #expect(rig.transcribed.count == 1 && rig.transcribed.first?.id == first.id)
        #expect(rig.transcribed.first?.samples.count == first.samples.count + second.samples.count)
    }

    /// The check while it's paused: what was recorded is transcribed, with no mic opened for it.
    @Test func finishedWhilePaused() async throws {
        let rig = Rig()
        rig.result = { _, _ in "one" }
        let first = DictationResumeTests.speech(seconds: 3)
        paused(rig, after: first)
        rig.now += 30
        rig.h.controller.send(.pillStop)
        #expect(!rig.h.pill.isRecordingPaused && rig.h.controller.machine.activeJobs == 1)
        try await waitUntil { rig.pasted == ["one"] && rig.h.controller.machine.activeJobs == 0 }
        #expect(rig.h.recorder.starts == 1 && rig.transcribed.first?.samples.count == first.samples.count)
    }

    /// Esc while it's paused offers Undo with all of it, as ever.
    @Test func canceledWhilePaused() throws {
        let rig = Rig()
        let first = DictationResumeTests.speech(seconds: 3)
        paused(rig, after: first)
        rig.h.controller.handle(.cancel)
        #expect(!rig.h.controller.machine.isRecording && rig.notice("dictation.canceled") != nil)
        rig.h.recorder.next = DictationResumeTests.speech(seconds: 1)
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(rig.h.recorder.lastPrefix?.id == first.id && rig.h.recorder.isCapturing && !rig.h.pill.isRecordingPaused)
    }

    /// The mic can't open again: what was recorded isn't lost, Undo has it.
    @Test func aMicThatWontOpenAgainKeepsTheFirstPart() throws {
        let rig = Rig()
        let first = DictationResumeTests.speech(seconds: 3)
        paused(rig, after: first)
        rig.h.recorder.startError = .noMicrophone
        rig.h.pill.onPause?()
        #expect(!rig.h.controller.machine.isRecording && rig.notice("dictation.canceled") != nil)
        rig.h.recorder.startError = nil
        try rig.click(.undoCancel, in: "dictation.canceled")
        #expect(rig.h.recorder.lastPrefix?.id == first.id)
    }

    /// Paused over and over, each part follows the last.
    @Test func pausedTwice() async throws {
        let rig = Rig()
        rig.result = { _, _ in "all" }
        let parts = [2.0, 1, 3].map { DictationResumeTests.speech(seconds: $0) }
        paused(rig, after: parts[0])
        for part in parts.dropFirst() {
            rig.now += 20
            rig.h.recorder.next = part
            rig.h.pill.onPause?()
            rig.now += part.duration
            rig.h.pill.onPause?()
        }
        rig.h.controller.send(.pillStop)
        try await waitUntil { rig.pasted == ["all"] }
        #expect(rig.transcribed.first?.samples.count == parts.map(\.samples.count).reduce(0, +))
    }

    /// Paused, the hour doesn't come: the timer stays as wide as it was.
    @Test func thePausedTimerNeverReachesTheHour() {
        let model = PillModel.preview(phase: .locked, recordingFor: 3599)
        model.recordingPausedAt = Date()
        model.recordingStartedAt = Date().addingTimeInterval(-3700)
        #expect(!model.showsHours)
        model.recordingPausedAt = nil
        #expect(model.showsHours)
    }
}
