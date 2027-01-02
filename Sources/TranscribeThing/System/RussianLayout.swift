import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A keyboard layout turned on in System Settings.
struct KeyboardSource: Equatable, Sendable {
    var id: String
    /// Every language it can write, its own first: "Russian - PC" also has Belarusian and Bulgarian, and a Bulgarian
    /// layout may have Russian further down.
    var languages: [String]

    var isRussian: Bool {
        guard let first = languages.first else { return false }
        return first == "ru" || first.hasPrefix("ru-") || first.hasPrefix("ru_")
    }
}

/// General → Experimental → "Russian keyboard after pasting Russian": a pasted Russian dictation turns the keyboard to the
/// user's Russian layout, as what's typed next to it is most likely Russian too. The layout it replaced comes back after
/// `AppSettings.keyboardReturnSeconds` without typing. Only what this turned goes back: a layout the user picked
/// themselves, before or since, is theirs.
@MainActor
final class RussianKeyboard {
    /// What touches the system, injectable so tests never switch the real keyboard. Text Input Sources are main-thread
    /// APIs, hence the main actor.
    struct System {
        var current: @MainActor () -> KeyboardSource?
        var enabled: @MainActor () -> [KeyboardSource]
        var select: @MainActor (KeyboardSource) -> Bool
        /// Since the last key went down, in any app.
        var secondsSinceTyping: @MainActor () -> TimeInterval
        var now: @MainActor () -> TimeInterval
    }

    enum Outcome: String {
        case already, switched
        /// No Russian layout is turned on in System Settings.
        case missing
        case failed
    }

    /// Seconds without typing until the layout goes back; 0: never.
    var returnSeconds: () -> Int = { 0 }
    /// A dictation is recorded or written: the wait starts over once it's done.
    var isBusy: () -> Bool = { false }
    var log: DiagnosticLog = .shared

    private let system: System
    /// The layout this replaced, while it's to come back, and since when the wait runs.
    private var replaced: (source: KeyboardSource, since: TimeInterval)?
    private var timer: Task<Void, Never>?

    init(system: System = .live) {
        self.system = system
    }

    /// The app in front took a Russian dictation. Another one while the keyboard is still Russian starts the wait over.
    func dictationTaken() {
        let outcome = turn()
        log.event(.dictation, "layout.russian", ["outcome": outcome.rawValue])
        guard replaced != nil else { return }
        timer?.cancel()
        timer = Task { [weak self] in
            while let wait = self?.check(), !Task.isCancelled { try? await Task.sleep(for: .seconds(wait)) }
        }
    }

    private func turn() -> Outcome {
        let current = system.current()
        if current?.isRussian == true {
            replaced?.since = system.now()
            return .already
        }
        replaced = nil
        guard let russian = system.enabled().first(where: \.isRussian) else { return .missing }
        guard system.select(russian) else { return .failed }
        replaced = current.map { ($0, system.now()) }
        return .switched
    }

    /// Puts the layout back once it's time. How long until it's worth another look; nil when there's nothing left to do.
    func check() -> TimeInterval? {
        guard let (source, since) = replaced else { return nil }
        let after = TimeInterval(returnSeconds())
        guard after > 0, system.current()?.isRussian == true else {
            replaced = nil
            return nil
        }
        if isBusy() {
            replaced?.since = system.now()
            return 1
        }
        let quiet = min(system.now() - since, system.secondsSinceTyping())
        guard quiet >= after else { return max(0.1, after - quiet) }
        replaced = nil
        log.event(.dictation, "layout.back", ["outcome": system.select(source) ? "switched" : "failed", "after": after])
        return nil
    }

    /// Whether a dictation is in Russian: a Gemini writes any language, and what it writes may be in another one.
    nonisolated static func isRussian(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter(\.properties.isAlphabetic)
        return !letters.isEmpty && letters.count { (0x0400...0x04FF).contains($0.value) } * 2 > letters.count
    }
}

extension RussianKeyboard.System {
    static var live: Self {
        .init(current: { TISCopyCurrentKeyboardInputSource().map { source($0.takeRetainedValue()) } ?? nil },
              enabled: { enabledSources().compactMap(source) },
              select: { wanted in
                  guard let match = enabledSources().first(where: { source($0)?.id == wanted.id }) else { return false }
                  return TISSelectInputSource(match) == noErr
              },
              secondsSinceTyping: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) },
              now: { ProcessInfo.processInfo.systemUptime })
    }

    private static func enabledSources() -> [TISInputSource] {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable: true,
            kTISPropertyInputSourceIsEnabled: true,
        ]
        return TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    private static func source(_ source: TISInputSource) -> KeyboardSource? {
        guard let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        let languages = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
            .map { Unmanaged<CFArray>.fromOpaque($0).takeUnretainedValue() as? [String] ?? [] }
        return KeyboardSource(id: Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String,
                              languages: languages ?? [])
    }
}
