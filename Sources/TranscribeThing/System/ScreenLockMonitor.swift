import AppKit
import CoreGraphics

/// Whether the screen is locked: read from the session when it starts, then followed through loginwindow's
/// notifications. While it is, the hotkeys do nothing (`HotkeyMonitor.isScreenLocked`): fn on the lock screen would
/// start a dictation nobody sees, with its sound, and paste it into the password field.
@MainActor
final class ScreenLockMonitor {
    private(set) var isLocked = false
    /// The screen locked (true) or unlocked (false).
    var onChange: ((Bool) -> Void)?

    private var observers: [MainDistributedObserver] = []

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            MainDistributedObserver(name: Notification.Name("com.apple.screenIsLocked")) { [weak self] in
                self?.apply(true)
            },
            MainDistributedObserver(name: Notification.Name("com.apple.screenIsUnlocked")) { [weak self] in
                self?.apply(false)
            },
        ]
        apply(Self.sessionIsLocked())
    }

    private func apply(_ locked: Bool) {
        guard locked != isLocked else { return }
        isLocked = locked
        DiagnosticLog.shared.event(.hotkeys, "screen.locked", ["locked": locked])
        onChange?(locked)
    }

    /// The session's own answer (`CGSSessionScreenIsLocked`), for when the app starts with the screen locked.
    nonisolated static func sessionIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
