import CoreGraphics
import Foundation

/// Pure capture rules for the shortcut recorder, fed with key codes and raw modifier flags
/// (`NSEvent.modifierFlags.rawValue` shares the NX_* bit layout with `CGEventFlags`, device bits included).
///
/// - Modifier-only: the largest set held during the gesture is committed once everything is released.
/// - Combination: committed on the first non-modifier keyDown, with the modifiers held at that moment.
/// - A key that can be held (`KeyNames.canBeHeld`: F5) waits instead, except for push to talk: another key pressed while
///   it's down commits both (F5 Space), its release commits it alone (F5).
/// - Bare Esc cancels recording.
/// - Bare ⌫ or ⌦ clears the binding for actions that may be left unbound.
struct ShortcutCaptureEngine: Equatable, Sendable {
    enum Result: Equatable, Sendable { case none, commit(Shortcut), cancel, clear }

    /// A key that can be held, down and waiting for what comes next, with the modifiers held as it went down.
    private struct HeldKey: Equatable, Sendable {
        var keyCode: UInt16
        var modifiers: ModifierSnapshot
    }

    let action: ShortcutAction
    /// What is physically held right now, as the shortcut it would become on release.
    private(set) var held: Shortcut?

    private var functionDown = false
    private var largest = ModifierSnapshot()
    private var heldKey: HeldKey?

    init(action: ShortcutAction) {
        self.action = action
    }

    /// Actions that still work without a shortcut (pill click, menu bar, the pill's model chip) or are optional.
    static func canClear(_ action: ShortcutAction) -> Bool {
        switch action {
        case .handsFree, .pasteLast, .switchModel, .polish, .addToDictionary, .translate, .send, .write, .readAloud: true
        case .pushToTalk: false
        }
    }

    mutating func flagsChanged(keyCode: UInt16, rawFlags: UInt64) -> Result {
        if keyCode == KeyCode.function {
            functionDown = rawFlags & CGEventFlags.maskSecondaryFn.rawValue != 0
        }
        let snapshot = ModifierSnapshot(rawFlags: rawFlags, functionDown: functionDown)
        // A held key waits for its own release or the next key; modifiers coming and going meanwhile (the fn Karabiner
        // holds around F5) commit nothing.
        if heldKey != nil { return .none }
        // Same size but different keys (Left ⌥ swapped for Right ⌥): the latest press wins.
        if snapshot.count >= largest.count, snapshot.count > 0 { largest = snapshot }
        held = snapshot.isEmpty ? nil : Shortcut(modifiers: Self.modifierOnlyKeys(snapshot))

        if snapshot.isEmpty, largest.count > 0 {
            let shortcut = Shortcut(modifiers: Self.modifierOnlyKeys(largest))
            reset()
            return .commit(shortcut)
        }
        return .none
    }

    mutating func keyDown(keyCode: UInt16, rawFlags: UInt64, isRepeat: Bool) -> Result {
        guard !isRepeat else { return .none }
        // Fn keeps its tracked value: arrows and F-keys report the Fn flag without Fn being held.
        let snapshot = ModifierSnapshot(rawFlags: rawFlags, functionDown: functionDown)
        // With an F-key held, its fn doesn't count: Esc still cancels.
        var bare = snapshot
        if heldKey != nil { bare.function = false }
        if bare.isEmpty && keyCode == KeyCode.escape {
            reset()
            return .cancel
        }
        if bare.isEmpty && (keyCode == KeyCode.delete || keyCode == KeyCode.forwardDelete) {
            // Push to talk can't be cleared: ⌫ there stops recording, as on the other rows, instead of making every
            // Backspace start a dictation.
            reset()
            return Self.canClear(action) ? .clear : .cancel
        }
        if let heldKey {
            // F5 held, then Space: F5 Space, with the modifiers held for Space.
            let shortcut = Shortcut(heldKeyCode: heldKey.keyCode, modifiers: Self.comboKeys(snapshot), keyCode: keyCode)
            reset()
            return .commit(shortcut)
        }
        // Push to talk is held on its own: nothing is pressed off itself.
        if action != .pushToTalk, KeyNames.canBeHeld(keyCode) {
            heldKey = HeldKey(keyCode: keyCode, modifiers: snapshot)
            held = Shortcut(modifiers: Self.comboKeys(snapshot), keyCode: keyCode)
            return .none
        }
        // fn ↩ on a laptop keyboard arrives as Keypad Enter; `Shortcut` records it as fn ↩.
        let shortcut = Shortcut(modifiers: Self.comboKeys(snapshot), keyCode: keyCode)
        reset()
        return .commit(shortcut)
    }

    /// A held key let go with nothing pressed after it is the shortcut on its own (F5), with the modifiers it went down
    /// with.
    mutating func keyUp(keyCode: UInt16) -> Result {
        guard let heldKey, heldKey.keyCode == keyCode else { return .none }
        let shortcut = Shortcut(modifiers: Self.comboKeys(heldKey.modifiers), keyCode: keyCode)
        reset()
        return .commit(shortcut)
    }

    mutating func reset() {
        largest = ModifierSnapshot()
        held = nil
        heldKey = nil
    }

    /// Modifier-only shortcuts keep a Right-side key (Right ⌥ is the classic PTT); a left key means "either",
    /// so the shortcut works with whichever hand.
    static func modifierOnlyKeys(_ snapshot: ModifierSnapshot) -> [Shortcut.ModifierKey] {
        snapshot.asModifierKeys.map { key in
            key.side == .right ? key : Shortcut.ModifierKey(key.modifier, .either)
        }
    }

    /// Combinations ignore sides: ⌘V pressed with the right ⌘ is still ⌘V.
    static func comboKeys(_ snapshot: ModifierSnapshot) -> [Shortcut.ModifierKey] {
        snapshot.asModifierKeys.map { Shortcut.ModifierKey($0.modifier, .either) }
    }
}

/// What the recorder does with a captured shortcut: save it (maybe with a warning), offer Swap, or, when it
/// can't work (another action uses it or starts with it), keep the old one.
enum ShortcutEdit {
    enum Outcome: Equatable, Sendable {
        case unchanged
        /// Saved; `warning` is why it may get in the way.
        case apply(warning: ShortcutWarning?)
        case reject(String)
        /// Another action uses it and could take this action's current shortcut instead.
        case offerSwap(ShortcutAction)
    }

    /// `bindings` holds every action's saved shortcut; `swapAllowed` is false when the other binding can't be
    /// written (no settings) or this action has nothing to give back.
    static func evaluate(_ shortcut: Shortcut, for action: ShortcutAction, bindings: ShortcutBindings,
                         swapAllowed: Bool, system: SystemKeyboardState = .current) -> Outcome {
        guard shortcut != bindings[action] else { return .unchanged }
        let validation = ShortcutValidator.validate(shortcut, for: action, bindings: bindings, system: system)
        guard let other = validation.conflict else {
            if let error = validation.errors.first { return .reject(error) }
            return .apply(warning: validation.warnings.first)
        }
        // Validate again without the clashing binding to see whether anything else is wrong.
        var withoutOther = bindings
        withoutOther[other] = nil
        if let error = ShortcutValidator.validate(shortcut, for: action, bindings: withoutOther, system: system).errors.first {
            return .reject(error)
        }
        guard swapAllowed, let mine = bindings[action] else {
            return .reject("\(other.title) already uses this shortcut.")
        }
        var afterSwap = withoutOther
        afterSwap[action] = shortcut
        guard ShortcutValidator.validate(mine, for: other, bindings: afterSwap, system: system).errors.isEmpty else {
            return .reject("\(other.title) already uses this shortcut.")
        }
        return .offerSwap(other)
    }

    /// The warning to show once Swap is done: this action's new shortcut first, then the one `other` received.
    static func warningAfterSwap(_ swapped: ShortcutBindings, action: ShortcutAction, other: ShortcutAction,
                                 system: SystemKeyboardState = .current) -> ShortcutWarning? {
        for owner in [action, other] {
            guard let shortcut = swapped[owner] else { continue }
            if let warning = ShortcutValidator.validate(shortcut, for: owner, bindings: swapped, system: system).warnings.first {
                return warning
            }
        }
        return nil
    }

    /// A lone ⌘, ⌥ or ⌃ (either side, or the left one) gets in the way of typing; the right-hand key
    /// alone rarely does. Returns that right-hand binding, or nil when there is nothing better to offer.
    static func betterSide(for shortcut: Shortcut) -> Shortcut? {
        guard shortcut.keyCode == nil, shortcut.modifiers.count == 1, let only = shortcut.modifiers.first,
              [.command, .option, .control].contains(only.modifier), only.side != .right else { return nil }
        return Shortcut(modifiers: [.init(only.modifier, .right)])
    }

    /// The bindings after Swap: `action` takes `shortcut`, `other` takes what `action` had.
    static func swapping(_ bindings: ShortcutBindings, action: ShortcutAction, to shortcut: Shortcut,
                         with other: ShortcutAction) -> ShortcutBindings {
        var result = bindings
        result[other] = bindings[action]
        result[action] = shortcut
        return result
    }
}
