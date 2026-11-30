import Carbon.HIToolbox
import Foundation
import os

/// The tap's keys while Secure Event Input is on.
///
/// A focused password field, Terminal's Secure Keyboard Entry, or a browser that leaves it on after a password field
/// (Chrome does) turns Secure Event Input on. macOS then gives the event tap modifier changes but no keys: holding fn
/// still talks, but fn Space, Esc and the keys pressed during a dictation never arrive. Hot keys registered with the
/// system (Carbon's `RegisterEventHotKey`) still fire then, with fn as one of their modifiers (`fnModifier`: without
/// it, fn Space doesn't match Space). So while secure input is on, the keys the tap would act on right now are
/// registered here, and `HotkeyMonitor` hands their presses to the tap's router as if the tap had seen them. The rest
/// of the time nothing is registered: an event tap sees a key before hot keys do, so a key the tap takes never
/// reaches one anyway.
@MainActor
final class SecureInputHotkeys {
    struct HotKey: Hashable, Sendable {
        var keyCode: UInt16
        /// Carbon modifier bits (`cmdKey`, `optionKey`, ..., `SecureInputHotkeys.fnModifier`).
        var modifiers: UInt32
    }

    /// fn as a Carbon hot key modifier (`kEventKeyModifierFnMask`).
    nonisolated static let fnModifier = UInt32(1 << 17)
    /// "TTSI": this app's secure input hot keys.
    nonisolated private static let signature = OSType(0x5454_5349)

    /// A registered key went down (true) or up (false).
    var onKey: ((_ keyCode: UInt16, _ isDown: Bool) -> Void)?

    private struct Registration {
        var id: UInt32
        var ref: EventHotKeyRef
    }

    private var registered: [HotKey: Registration] = [:]
    private var keysByID: [UInt32: HotKey] = [:]
    /// Keys macOS refused (⌥ or ⇧ alone with a key, since macOS 15): asked for once.
    private var refused: Set<HotKey> = []
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?

    var registeredKeys: Set<HotKey> { Set(registered.keys) }

    /// Registers `wanted` and unregisters every other key.
    func update(_ wanted: Set<HotKey>) {
        let before = registered.count
        for (key, registration) in registered where !wanted.contains(key) {
            UnregisterEventHotKey(registration.ref)
            registered[key] = nil
            keysByID[registration.id] = nil
        }
        let missing = wanted.subtracting(registered.keys).subtracting(refused)
        if !missing.isEmpty, installHandler() {
            for key in missing { register(key) }
        }
        if (before == 0) != registered.isEmpty {
            DiagnosticLog.shared.event(.hotkeys, "secureInput.hotkeys", ["count": registered.count])
        }
    }

    /// Unregisters everything and removes the handler.
    func removeAll() {
        update([])
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    private func register(_ key: HotKey) {
        let id = nextID
        nextID &+= 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key.keyCode), key.modifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            registered[key] = Registration(id: id, ref: ref)
            keysByID[id] = key
        } else {
            refused.insert(key)
            Log.hotkey.error("Secure input hot key \(key.keyCode, privacy: .public)/\(key.modifiers, privacy: .public) refused: \(status, privacy: .public)")
        }
    }

    private func installHandler() -> Bool {
        if handler != nil { return true }
        let specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                         nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard read == noErr, id.signature == SecureInputHotkeys.signature else { return OSStatus(eventNotHandledErr) }
            let isDown = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let hotkeys = Unmanaged<SecureInputHotkeys>.fromOpaque(userData).takeUnretainedValue()
            // Carbon delivers hot keys on the main thread.
            MainActor.assumeIsolated { hotkeys.fired(id.id, isDown: isDown) }
            return noErr
        }, specs.count, specs, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr {
            Log.hotkey.error("Secure input hot key handler not installed: \(status, privacy: .public)")
            handler = nil
        }
        return handler != nil
    }

    private func fired(_ id: UInt32, isDown: Bool) {
        guard let key = keysByID[id] else { return }
        onKey?(key.keyCode, isDown)
    }
}

extension SecureInputHotkeys {
    /// The keys the tap acts on under `config` (`HotkeyRouter`), as hot keys: the shortcuts with a key that work any
    /// time (hands-free, paste last, push to talk on a key), Esc while a dictation is busy or a cancel's notice can
    /// close, and the keys live during a dictation (Switch model, Polish, Translate, Send, Add to dictionary).
    /// Modifier-only shortcuts need none: modifier changes still reach the tap. A shortcut pressed off a held key (F5
    /// Space) has no hot key form. A hot key matches its modifiers exactly, so Esc and the keys live during
    /// a dictation also come with the talk key's and hands-free's modifiers held (Esc with fn still down).
    nonisolated static func hotKeys(for config: HotkeyRouter.Config) -> Set<HotKey> {
        guard !config.isSuspended else { return [] }
        let bindings = config.bindings
        let held = [ShortcutAction.pushToTalk, .handsFree].compactMap { bindings[$0] }
            .map { Set($0.modifiers.map(\.modifier)) }
            .filter { !$0.isEmpty }
        var keys = Set<HotKey>()

        func add(_ shortcut: Shortcut, alsoHeld: Bool) {
            guard let keyCode = shortcut.keyCode, shortcut.heldKeyCode == nil else { return }
            let own = Set(shortcut.modifiers.map(\.modifier))
            var sets: Set<Set<Shortcut.Modifier>> = [own]
            if alsoHeld { sets.formUnion(held.map { own.union($0) }) }
            // On a laptop keyboard fn is what makes an F-key one, and the shortcut sets that fn aside.
            if KeyNames.functionKeys.contains(keyCode) { sets.formUnion(sets.map { $0.union([.function]) }) }
            // fn ↩ arrives as Keypad Enter.
            let codes = keyCode == KeyCode.returnKey ? [keyCode, KeyCode.keypadEnter] : [keyCode]
            for code in codes {
                for modifiers in sets { keys.insert(HotKey(keyCode: code, modifiers: carbonModifiers(modifiers))) }
            }
        }

        for action in [ShortcutAction.pushToTalk, .handsFree, .pasteLast] {
            if let shortcut = bindings[action] { add(shortcut, alsoHeld: false) }
        }
        if config.isBusy || config.cardClose { add(.escape, alsoHeld: true) }
        if config.isRecording || config.isProcessing {
            for action in ShortcutAction.allCases where action.isDuringDictation {
                guard let shortcut = bindings[action], !shortcut.getsInTheWayOfTyping else { continue }
                if !config.isRecording, !action.isLiveWhileProcessing { continue }
                if action == .switchModel, !config.switchesModels { continue }
                add(shortcut, alsoHeld: true)
            }
        }
        return keys
    }

    nonisolated static func carbonModifiers(_ modifiers: Set<Shortcut.Modifier>) -> UInt32 {
        modifiers.reduce(UInt32(0)) { bits, modifier in
            switch modifier {
            case .function: bits | fnModifier
            case .control: bits | UInt32(controlKey)
            case .option: bits | UInt32(optionKey)
            case .shift: bits | UInt32(shiftKey)
            case .command: bits | UInt32(cmdKey)
            }
        }
    }
}
