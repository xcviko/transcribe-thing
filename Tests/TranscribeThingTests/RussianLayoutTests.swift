import AppKit
import Testing
@testable import TranscribeThing

/// General → Experimental → "Russian keyboard after pasting Russian": which dictations turn it, that it waits for the paste, and
/// when the layout before comes back. Nothing here switches the real keyboard.
@MainActor
@Suite(.serialized) struct RussianLayoutTests {
    private static let abc = KeyboardSource(id: "ABC", languages: ["en", "acf"])
    private static let russian = KeyboardSource(id: "RussianWin", languages: ["ru", "be", "bg"])

    /// A keyboard and a clock of its own.
    @MainActor private final class Fake {
        var current: KeyboardSource? = RussianLayoutTests.abc
        var enabled = [RussianLayoutTests.abc, RussianLayoutTests.russian]
        var now: TimeInterval = 1000
        var typedAt: TimeInterval = 0
        var seconds = 15
        var busy = false

        func keyboard() -> RussianKeyboard {
            let keyboard = RussianKeyboard(system: .init(
                current: { self.current }, enabled: { self.enabled }, select: { self.current = $0; return true },
                secondsSinceTyping: { self.now - self.typedAt }, now: { self.now }))
            keyboard.returnSeconds = { self.seconds }
            keyboard.isBusy = { self.busy }
            return keyboard
        }
    }

    @Test func aLayoutIsRussianByItsOwnLanguage() {
        func isRussian(_ languages: [String]) -> Bool { KeyboardSource(id: "x", languages: languages).isRussian }
        #expect(isRussian(["ru", "be", "bg", "bs_Cyrl"]) && isRussian(["ru-RU"]))
        #expect(!isRussian(["bg", "ru"]) && !isRussian(["en", "ru"]) && !isRussian(["rue"]) && !isRussian([]))
    }

    @Test func aTextIsRussianByMostOfItsLetters() {
        #expect(RussianKeyboard.isRussian("Залей это на GitHub, пожалуйста"))
        #expect(!RussianKeyboard.isRussian("Push it to GitHub, пожалуйста"))
        #expect(!RussianKeyboard.isRussian("123, 456."))
    }

    /// The layout before comes back after the time set without typing, counted from the last key or the paste.
    @Test func theLayoutComesBackOnceTypingStops() {
        let fake = Fake(), keyboard = fake.keyboard()
        keyboard.dictationTaken()
        #expect(fake.current == Self.russian)
        fake.now += 10
        #expect(keyboard.check() == 5 && fake.current == Self.russian)
        fake.typedAt = fake.now
        fake.now += 14
        #expect(keyboard.check() == 1 && fake.current == Self.russian, "typing starts the wait over")
        fake.now += 1
        #expect(keyboard.check() == nil && fake.current == Self.abc)
        fake.current = Self.russian
        fake.now += 100
        #expect(keyboard.check() == nil && fake.current == Self.russian, "picked by hand afterwards, it stays")
    }

    /// Another dictation, still going or just pasted, starts the wait over, and the first layout is the one that comes back.
    @Test func anotherDictationStartsTheWaitOver() {
        let fake = Fake(), keyboard = fake.keyboard()
        keyboard.dictationTaken()
        fake.now += 14
        fake.busy = true
        #expect(keyboard.check() == 1)
        fake.now += 60
        #expect(keyboard.check() == 1 && fake.current == Self.russian)
        fake.busy = false
        fake.now += 5
        keyboard.dictationTaken()
        fake.now += 14
        #expect(keyboard.check() == 1 && fake.current == Self.russian)
        fake.now += 1
        #expect(keyboard.check() == nil && fake.current == Self.abc)
    }

    @Test func whatTheUserPickedStays() {
        let already = Fake(), first = already.keyboard()
        already.current = Self.russian
        first.dictationTaken()
        already.now += 100
        #expect(first.check() == nil && already.current == Self.russian, "Russian before the dictation")

        let away = Fake(), second = away.keyboard()
        second.dictationTaken()
        away.current = KeyboardSource(id: "German", languages: ["de"])
        away.now += 100
        #expect(second.check() == nil && away.current?.id == "German", "switched away by hand")

        let never = Fake(), third = never.keyboard()
        never.seconds = 0
        third.dictationTaken()
        never.now += 10_000
        #expect(third.check() == nil && never.current == Self.russian)

        let none = Fake(), fourth = none.keyboard()
        none.enabled = [Self.abc]
        fourth.dictationTaken()
        #expect(none.current == Self.abc, "no Russian layout to turn to")
    }

    /// How many times the keyboard would turn Russian after one dictation on `engine`, with the setting on for `models`.
    private func turns(_ engine: EngineID, on models: Set<ModelChoice>, text: String = "привет",
                       outcome: InsertionOutcome = .pasted) async throws -> Int {
        let h = DictationControllerTests.make()
        h.settings.modelsTurningKeyboardRussian = models
        var turns = 0, inserted = 0
        h.controller.onRussianDictationTaken = { turns += 1 }
        h.controller.transcribeOverride = { _, engine in TranscriptResult(text: text, engine: engine, processingTime: 0.1) }
        h.controller.insertOverride = { _ in inserted += 1; return outcome }
        h.controller.enqueue(DictationControllerTests.recording(), engine: engine)
        try await waitUntil { h.controller.machine.activeJobs == 0 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(inserted == (text.isEmpty ? 0 : 1))
        return turns
    }

    @Test func onlyAPastedRussianDictationByAPickedModelTurnsIt() async throws {
        #expect(try await turns(.gigaam, on: []) == 0, "off by default")
        #expect(try await turns(.gigaam, on: [.gigaam]) == 1)
        #expect(try await turns(.geminiHelium, on: [.gigaam]) == 0)
        #expect(try await turns(.geminiHelium, on: [.gigaam, .helium]) == 1)
        #expect(try await turns(.geminiHelium, on: [.helium], text: "Hello there") == 0)
        #expect(try await turns(.gigaam, on: [.gigaam], text: "") == 0)
        #expect(try await turns(.gigaam, on: [.gigaam], outcome: .failed("no ⌘V")) == 0)
        #expect(try await turns(.gigaam, on: [.gigaam], outcome: .passwordField) == 0)
    }

    @Test func theSettingIsOffUntilPickedAndKept() throws {
        let name = "tt-layout-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func load() -> AppSettings { AppSettings(defaults: defaults, microphoneProbe: { MicrophoneMigrationProbe() }) }
        let settings = load()
        #expect(settings.modelsTurningKeyboardRussian.isEmpty && settings.keyboardReturnSeconds == 15)
        settings.modelsTurningKeyboardRussian = [.gigaam, .helium]
        settings.keyboardReturnSeconds = 0
        #expect(load().modelsTurningKeyboardRussian == [.gigaam, .helium] && load().keyboardReturnSeconds == 0)
        settings.keyboardReturnSeconds = 45
        #expect(load().keyboardReturnSeconds == 45)
        defaults.set(-5, forKey: SettingsKey.keyboardReturnSeconds.defaultsKey)
        #expect(load().keyboardReturnSeconds == 15)
    }

    /// Paste Last puts GigaAM's text in again, and leaves the keyboard alone.
    @Test func pasteLastLeavesItAlone() async throws {
        let h = DictationControllerTests.make()
        h.settings.modelsTurningKeyboardRussian = [.gigaam]
        var turns = 0, again = 0
        h.controller.transcribeOverride = { _, engine in TranscriptResult(text: "привет", engine: engine, processingTime: 0.1) }
        h.controller.insertOverride = { _ in .pasted }
        h.controller.enqueue(DictationControllerTests.recording(), engine: .gigaam)
        try await waitUntil { h.controller.machine.activeJobs == 0 && h.history.lastSuccessful != nil }
        h.controller.onRussianDictationTaken = { turns += 1 }
        h.controller.pasteLastOverride = { _ in again += 1; return .pasted }
        h.controller.pasteLast()
        try await waitUntil { again == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(turns == 0)
    }

    /// An inserter on a clipboard of its own, whose target reads the text `after` its ⌘V (nil: never).
    private func inserter(readsAfter after: TimeInterval?) -> (TextInserter, NSPasteboard) {
        let pasteboard = NSPasteboard(name: .init("tt-layout-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("original", forType: .string)
        let name = pasteboard.name
        let inserter = TextInserter(pasteboard: pasteboard, system: .init(
            canPostEvents: { true }, modifiersHeld: { false }, inspectFocus: { .unknown }, pasteKeyCode: { 9 },
            postPaste: { _ in
                if let after {
                    DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                        _ = NSPasteboard(name: name).string(forType: .string)
                    }
                }
                return true
            }))
        inserter.previousReadWait = .milliseconds(600)
        return (inserter, pasteboard)
    }

    @Test func itWaitsForTheAppToTakeThePaste() async {
        let (late, lateBoard) = inserter(readsAfter: 0.2)
        defer { lateBoard.releaseGlobally() }
        let (outcome, paste) = await late.insertCounted("привет")
        let sent = ContinuousClock.now
        #expect(outcome == .pasted)
        #expect(await late.wasTaken(paste: paste))
        #expect(ContinuousClock.now - sent >= .milliseconds(120), "not before the app read it")
        #expect(await !late.wasTaken(paste: paste + 1), "a paste that never went out")

        let (never, neverBoard) = inserter(readsAfter: nil)
        defer { neverBoard.releaseGlobally() }
        let unread = await never.insertCounted("привет").paste
        #expect(await !never.wasTaken(paste: unread), "nothing took it, so the keyboard stays")
    }
}
