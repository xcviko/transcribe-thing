import Carbon.HIToolbox
import CoreGraphics
import Foundation
import IOKit.hidsystem

// Shortcut model, display and validation. UI-free and safe to use from the event-tap thread
// (only `KeyNames.printable` touches Text Input Sources, and it does so on the main thread only).

// MARK: - Key codes (Carbon HIToolbox Events.h, kVK_*)

enum KeyCode {
    static let function = UInt16(kVK_Function)          // 63
    static let command = UInt16(kVK_Command)            // 55 (left)
    static let rightCommand = UInt16(kVK_RightCommand)  // 54
    static let shift = UInt16(kVK_Shift)                // 56 (left)
    static let rightShift = UInt16(kVK_RightShift)      // 60
    static let option = UInt16(kVK_Option)              // 58 (left)
    static let rightOption = UInt16(kVK_RightOption)    // 61
    static let control = UInt16(kVK_Control)            // 59 (left)
    static let rightControl = UInt16(kVK_RightControl)  // 62
    static let capsLock = UInt16(kVK_CapsLock)          // 57
    static let space = UInt16(kVK_Space)                // 49
    static let escape = UInt16(kVK_Escape)              // 53
    static let returnKey = UInt16(kVK_Return)           // 36
    static let keypadEnter = UInt16(kVK_ANSI_KeypadEnter) // 76

    /// The key a shortcut means by `keyCode`: with fn held, Keypad Enter is Return, since fn ↩ on a laptop keyboard
    /// sends Keypad Enter (as fn ⌫ sends Forward Delete). Without fn it stays the keypad's own Enter.
    static func canonical(_ keyCode: UInt16, functionDown: Bool) -> UInt16 {
        keyCode == keypadEnter && functionDown ? returnKey : keyCode
    }
    static let tab = UInt16(kVK_Tab)                    // 48
    static let delete = UInt16(kVK_Delete)              // 51
    static let forwardDelete = UInt16(kVK_ForwardDelete) // 117
    static let ansiV = UInt16(kVK_ANSI_V)               // 9
    static let ansiD = UInt16(kVK_ANSI_D)               // 2
    static let ansiP = UInt16(kVK_ANSI_P)               // 35
    static let ansiT = UInt16(kVK_ANSI_T)               // 17
    static let ansiW = UInt16(kVK_ANSI_W)               // 13
    static let ansiI = UInt16(kVK_ANSI_I)               // 34
    static let ansiS = UInt16(kVK_ANSI_S)               // 1
    static let ansiC = UInt16(kVK_ANSI_C)               // 8
    static let f5 = UInt16(kVK_F5)                      // 96
    static let f13 = UInt16(kVK_F13)                    // 105

    /// Key codes that arrive as flagsChanged (never keyDown/keyUp).
    static let modifierKeyCodes: Set<UInt16> = [
        function, command, rightCommand, shift, rightShift,
        option, rightOption, control, rightControl, capsLock,
    ]
}

// MARK: - Device-dependent modifier bits (IOKit/hidsystem/IOLLEvent.h)

enum DeviceModifierMask {
    static let leftControl = UInt64(NX_DEVICELCTLKEYMASK)     // 0x0001
    static let leftShift = UInt64(NX_DEVICELSHIFTKEYMASK)     // 0x0002
    static let rightShift = UInt64(NX_DEVICERSHIFTKEYMASK)    // 0x0004
    static let leftCommand = UInt64(NX_DEVICELCMDKEYMASK)     // 0x0008
    static let rightCommand = UInt64(NX_DEVICERCMDKEYMASK)    // 0x0010
    static let leftOption = UInt64(NX_DEVICELALTKEYMASK)      // 0x0020
    static let rightOption = UInt64(NX_DEVICERALTKEYMASK)     // 0x0040
    static let rightControl = UInt64(NX_DEVICERCTLKEYMASK)    // 0x2000
}

// MARK: - Physical modifier state

/// Which modifier keys are physically down, side-aware.
/// Fn must be tracked from flagsChanged keycode 63 only: keyDown events for arrows, F-keys and
/// navigation keys carry `.maskSecondaryFn` even when Fn is not held.
struct ModifierSnapshot: Equatable, Sendable {
    var leftControl = false, rightControl = false
    var leftOption = false, rightOption = false
    var leftShift = false, rightShift = false
    var leftCommand = false, rightCommand = false
    var function = false

    init() {}

    init(flags: CGEventFlags, functionDown: Bool) {
        self.init(rawFlags: flags.rawValue, functionDown: functionDown)
    }

    /// Works for both `CGEventFlags.rawValue` and `NSEvent.ModifierFlags.rawValue`
    /// (same NX_* bit layout, including the device-dependent low bits).
    init(rawFlags raw: UInt64, functionDown: Bool) {
        func sides(_ family: UInt64, _ left: UInt64, _ right: UInt64) -> (Bool, Bool) {
            guard raw & family != 0 else { return (false, false) }
            let l = raw & left != 0, r = raw & right != 0
            // Synthetic events often carry only the device-independent bit: treat it as the left key.
            return (l || r) ? (l, r) : (true, false)
        }
        (leftControl, rightControl) = sides(CGEventFlags.maskControl.rawValue, DeviceModifierMask.leftControl, DeviceModifierMask.rightControl)
        (leftOption, rightOption) = sides(CGEventFlags.maskAlternate.rawValue, DeviceModifierMask.leftOption, DeviceModifierMask.rightOption)
        (leftShift, rightShift) = sides(CGEventFlags.maskShift.rawValue, DeviceModifierMask.leftShift, DeviceModifierMask.rightShift)
        (leftCommand, rightCommand) = sides(CGEventFlags.maskCommand.rawValue, DeviceModifierMask.leftCommand, DeviceModifierMask.rightCommand)
        function = functionDown
    }

    var isEmpty: Bool { self == ModifierSnapshot() }

    func sides(of modifier: Shortcut.Modifier) -> (left: Bool, right: Bool) {
        switch modifier {
        case .function: (function, false)
        case .control: (leftControl, rightControl)
        case .option: (leftOption, rightOption)
        case .shift: (leftShift, rightShift)
        case .command: (leftCommand, rightCommand)
        }
    }

    /// The held set expressed as shortcut modifiers (both sides held => `.either`).
    var asModifierKeys: [Shortcut.ModifierKey] {
        Shortcut.Modifier.allCases.compactMap { m in
            let (l, r) = sides(of: m)
            switch (l, r) {
            case (false, false): return nil
            case (true, true): return .init(m, .either)
            case (true, false): return .init(m, m == .function ? .either : .left)
            case (false, true): return .init(m, .right)
            }
        }
    }

    var count: Int {
        [leftControl, rightControl, leftOption, rightOption, leftShift, rightShift,
         leftCommand, rightCommand, function].filter { $0 }.count
    }
}

// MARK: - Shortcut model

/// A rebindable shortcut: modifier-only (fn, Right ⌥, ⌃⌥), modifier + key (fn Space, ⌃⌘V), a single key (F13, Esc),
/// or a key pressed while another is held (F5 Space: hold F5, press Space).
/// JSON for fn+Space: `{"modifiers":[{"modifier":"function","side":"either"}],"keyCode":49}`; for F5 Space:
/// `{"modifiers":[],"chord":[96,49]}`, the held key first.
struct Shortcut: Codable, Hashable, Sendable {
    /// Declaration order is display order: fn first, then Apple's ⌃⌥⇧⌘.
    enum Modifier: String, Codable, CaseIterable, Sendable {
        case function, control, option, shift, command
    }

    enum Side: String, Codable, Sendable {
        case either, left, right
    }

    struct ModifierKey: Codable, Hashable, Sendable {
        var modifier: Modifier
        var side: Side

        init(_ modifier: Modifier, _ side: Side = .either) {
            self.modifier = modifier
            // Fn has no left/right variant.
            self.side = modifier == .function ? .either : side
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(try c.decode(Modifier.self, forKey: .modifier),
                      try c.decodeIfPresent(Side.self, forKey: .side) ?? .either)
        }
    }

    /// Normalized: at most one entry per modifier family, sorted in display order.
    private(set) var modifiers: [ModifierKey]
    /// nil means a modifier-only shortcut.
    private(set) var keyCode: UInt16?
    /// A key already held when `keyCode` is pressed: F5 of F5 Space. Never without a key. Only push to talk's own key
    /// works here (`ShortcutValidator`), so these are pressed off the talk key the way fn Space is off fn.
    private(set) var heldKeyCode: UInt16?

    init(heldKeyCode: UInt16? = nil, modifiers: [ModifierKey], keyCode: UInt16? = nil) {
        var byFamily: [Modifier: Side] = [:]
        for mk in modifiers {
            if let existing = byFamily[mk.modifier], existing != mk.side {
                byFamily[mk.modifier] = .either      // left + right => either
            } else {
                byFamily[mk.modifier] = mk.side
            }
        }
        // A held key with nothing pressed after it is just that key; held twice, it is still one key.
        var keyCode = keyCode, heldKeyCode = heldKeyCode
        if keyCode == nil { swap(&keyCode, &heldKeyCode) }
        if heldKeyCode == keyCode { heldKeyCode = nil }
        let functionDown = byFamily[.function] != nil
        // An F-key is itself, fn or not: on an Apple keyboard fn is what makes it an F-key rather than a media key (or
        // Karabiner holds fn to send it), never a second key of the shortcut. So F5 pressed is F5, not fn F5, and
        // Space pressed with F5 held is F5 Space.
        if [keyCode, heldKeyCode].contains(where: { $0.map(KeyNames.functionKeys.contains) == true }) {
            byFamily[.function] = nil
        }
        self.modifiers = Modifier.allCases.compactMap { m in byFamily[m].map { ModifierKey(m, $0) } }
        // fn ↩ recorded on a laptop keyboard (older builds saved it as fn ⌤) is fn ↩.
        self.keyCode = keyCode.map { KeyCode.canonical($0, functionDown: functionDown) }
        self.heldKeyCode = heldKeyCode
    }

    /// `chord` holds the held key and the key, for F5 Space; `keyCode` the key of every other shortcut. A build from
    /// before held keys reads a chord as no key at all (nothing fires), never as a bare Space it would take from apps.
    private enum CodingKeys: String, CodingKey { case modifiers, keyCode, chord }

    // Decoding goes through the normalizing init so hand-edited or older JSON can't produce duplicates.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let modifiers = try c.decodeIfPresent([ModifierKey].self, forKey: .modifiers) ?? []
        if let chord = try c.decodeIfPresent([UInt16].self, forKey: .chord), let key = chord.last {
            self.init(heldKeyCode: chord.count > 1 ? chord.first : nil, modifiers: modifiers, keyCode: key)
        } else {
            self.init(modifiers: modifiers, keyCode: try c.decodeIfPresent(UInt16.self, forKey: .keyCode))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(modifiers, forKey: .modifiers)
        if let heldKeyCode, let keyCode {
            try c.encode([heldKeyCode, keyCode], forKey: .chord)
        } else {
            try c.encodeIfPresent(keyCode, forKey: .keyCode)
        }
    }

    var isModifierOnly: Bool { keyCode == nil && !modifiers.isEmpty }
    var isEmpty: Bool { modifiers.isEmpty && keyCode == nil }
    func contains(_ modifier: Modifier) -> Bool { modifiers.contains { $0.modifier == modifier } }
    var usesFunctionKey: Bool { contains(.function) }

    /// The key a shortcut can be pressed off while this one is held, as fn Space is off fn: F5 for push to talk on F5.
    /// Only a key on its own that types nothing (`KeyNames.canBeHeld`); nil for fn, ⌃⌥D or Keypad Enter.
    var holdableKey: UInt16? {
        guard modifiers.isEmpty, heldKeyCode == nil, let keyCode, KeyNames.canBeHeld(keyCode) else { return nil }
        return keyCode
    }

    /// The fn held around an F-key isn't part of the shortcut (`init`), so matching sets it aside.
    var setsFunctionAside: Bool {
        [keyCode, heldKeyCode].contains { $0.map(KeyNames.functionKeys.contains) == true }
    }

    /// A key that types on its own: T, ⇧T, ⌥T or Tab, with no fn, ⌃ or ⌘ and no key held first. Bound to something
    /// used while dictating, every Tab typed in hands-free (and, for Polish, Translate and Send, every T typed while a
    /// dictation is on its way) would be taken.
    var typesText: Bool {
        guard heldKeyCode == nil, let keyCode, !KeyNames.functionKeys.contains(keyCode) else { return false }
        return Set(modifiers.map(\.modifier)).isDisjoint(with: [.control, .command, .function])
    }

    /// A lone modifier pressed all the time while typing: ⇧ on either side, or ⌘, ⌥ or ⌃ on the left (or either) side.
    /// Bound to something used while dictating, every capital, every ⌘C would set it off in hands-free.
    var isTypingModifier: Bool {
        guard isModifierOnly, modifiers.count == 1, let only = modifiers.first else { return false }
        switch only.modifier {
        case .shift: return true
        case .function: return false
        case .command, .option, .control: return only.side != .right
        }
    }

    /// What a key used while dictating can't be: a key that types (`typesText`) or a modifier that's part of typing
    /// (`isTypingModifier`).
    var getsInTheWayOfTyping: Bool { typesText || isTypingModifier }

    // MARK: Well-known shortcuts

    static let fn = Shortcut(modifiers: [.init(.function)])
    static let fnSpace = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.space)
    static let fnTab = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.tab)
    static let fnReturn = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.returnKey)
    static let fnD = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiD)
    static let fnP = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiP)
    static let fnT = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiT)
    static let fnW = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiW)
    static let fnI = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiI)
    static let fnS = Shortcut(modifiers: [.init(.function)], keyCode: KeyCode.ansiS)
    static let escape = Shortcut(modifiers: [], keyCode: KeyCode.escape)
    static let commandFnV = Shortcut(modifiers: [.init(.command), .init(.function)], keyCode: KeyCode.ansiV)
    static let rightOption = Shortcut(modifiers: [.init(.option, .right)])
    static let rightCommand = Shortcut(modifiers: [.init(.command, .right)])
    static let f13 = Shortcut(modifiers: [], keyCode: KeyCode.f13)

    /// `key` pressed while `talkKey` (push to talk) is held, as the defaults pair fn with Space or P: fn P for fn, ⌃P
    /// for Right ⌃ (either side, so it's pressed with the key already down), F5 P for F5. Nil for a talk key nothing
    /// can be pressed off: a combination with a key (⌃⌥D), or a key that types (Keypad Enter).
    static func onTalkKey(_ key: UInt16, talkKey: Shortcut) -> Shortcut? {
        if talkKey.isModifierOnly {
            let shortcut = Shortcut(modifiers: talkKey.modifiers.map { .init($0.modifier) }, keyCode: key)
            // fn F5 is F5 (`init`): not pressed off fn.
            return shortcut.modifiers.count == talkKey.modifiers.count ? shortcut : nil
        }
        guard let held = talkKey.holdableKey, held != key else { return nil }
        return Shortcut(heldKeyCode: held, modifiers: [], keyCode: key)
    }

    /// The key this shortcut adds to `talkKey`, when it is exactly `onTalkKey` of it: P of fn P for fn, of ⌃P for
    /// Right ⌃, of F5 P for F5. Nil for anything else (⌘ fn V, F5 ⌥Space, fn P with Right ⌃).
    func keyOnTalkKey(_ talkKey: Shortcut) -> UInt16? {
        guard let keyCode, Self.onTalkKey(keyCode, talkKey: talkKey) == self else { return nil }
        return keyCode
    }

    // MARK: Matching

    /// Exactly the required modifiers are down (respecting sides) and nothing else.
    func modifiersMatchExactly(_ s: ModifierSnapshot) -> Bool {
        for m in Modifier.allCases {
            let (l, r) = s.sides(of: m)
            guard let req = modifiers.first(where: { $0.modifier == m }) else {
                if l || r { return false }
                continue
            }
            switch req.side {
            case .either: if !(l || r) { return false }
            case .left: if !l || r { return false }
            case .right: if !r || l { return false }
            }
        }
        return true
    }

    /// All required modifiers are down (extra modifiers allowed).
    func requiredModifiersHeld(_ s: ModifierSnapshot) -> Bool {
        modifiers.allSatisfy { req in
            let (l, r) = s.sides(of: req.modifier)
            switch req.side {
            case .either: return l || r
            case .left: return l
            case .right: return r
            }
        }
    }

    /// Key event matches this key-based shortcut exactly (key code + exact modifiers), with its held key among
    /// `heldKeys` (F5 of F5 Space). An F-key's fn doesn't count (`init`): F5 comes with fn on an Apple keyboard whose
    /// F-keys are media keys, and without it elsewhere.
    func matches(keyCode code: UInt16, modifiers snapshot: ModifierSnapshot, heldKeys: Set<UInt16> = []) -> Bool {
        guard keyCode == code else { return false }
        if let heldKeyCode, !heldKeys.contains(heldKeyCode) { return false }
        var snapshot = snapshot
        if setsFunctionAside { snapshot.function = false }
        return modifiersMatchExactly(snapshot)
    }

    /// Some key press triggers both: the same key, the same modifier families, and sides that can coincide
    /// (`.either` meets anything; left and right never meet). ⌥ and Right ⌥ overlap; Left ⌥ and Right ⌥ don't. A
    /// key without a held key goes off with one held too, so Space overlaps F5 Space; F5 Space and F6 Space don't.
    func overlaps(_ other: Shortcut) -> Bool {
        guard keyCode == other.keyCode, modifiers.count == other.modifiers.count else { return false }
        if let mine = heldKeyCode, let theirs = other.heldKeyCode, mine != theirs { return false }
        return zip(modifiers, other.modifiers).allSatisfy { a, b in
            a.modifier == b.modifier && Self.sidesMeet(a.side, b.side)
        }
    }

    /// Modifier-only, and held on the way to `other` (a larger modifier-only chord): a chord that fires on
    /// press would fire here before `other` is complete.
    func isHeldOnTheWay(to other: Shortcut) -> Bool {
        guard isModifierOnly, other.isModifierOnly, modifiers.count < other.modifiers.count else { return false }
        return modifiers.allSatisfy { mine in
            other.modifiers.contains { $0.modifier == mine.modifier && Self.sidesMeet($0.side, mine.side) }
        }
    }

    private static func sidesMeet(_ a: Side, _ b: Side) -> Bool {
        a == .either || b == .either || a == b
    }

    // MARK: Display conveniences

    var displayTokens: [String] { ShortcutFormatter.tokens(self) }
    var compactDescription: String { ShortcutFormatter.compact(self) }
    var spokenDescription: String { ShortcutFormatter.spoken(self) }
    var keycaps: [Keycap] { ShortcutFormatter.keycaps(self) }
}

// MARK: - Actions and bindings

/// What can be bound. Cancel isn't: it is always Esc (`Shortcut.escape`), live only while a dictation records or
/// transcribes.
enum ShortcutAction: String, Codable, CaseIterable, Sendable, Identifiable, CodingKeyRepresentable {
    case pushToTalk, handsFree, pasteLast, switchModel
    /// Polish this dictation (`Polish`) on Gemini; off Gemini, it moves the dictation there.
    case polish
    /// While dictating with text selected: the selection goes into the user's dictionary (`UserDictionary`).
    case addToDictionary
    /// Translate this dictation (`Translate`) on Gemini; off Gemini, it moves the dictation there.
    case translate
    /// Send this dictation: Return is pressed once its text is pasted (a chat message goes out). On any model.
    case send
    /// Write this dictation (`Write`) on Gemini: what's said is notes for a text, and with text selected, how to change
    /// it. Declared last, as the newest: bindings are stored in declaration order, and a saved binding of an older
    /// action that clashes with its default keeps it.
    case write
    /// With text selected: a voice reads it aloud (`ReadAloud`); pressed twice, a summary of it. Newer than Write, so
    /// declared after it.
    case readAloud

    var id: String { rawValue }

    /// Live only while a dictation records: outside one its keys reach apps.
    var isDuringDictation: Bool {
        switch self {
        case .switchModel, .polish, .addToDictionary, .translate, .send, .write, .readAloud: true
        case .pushToTalk, .handsFree, .pasteLast: false
        }
    }

    /// Live too while a dictation is on its way (being transcribed): Polish and Translate have it sent again on
    /// Gemini, Send has Return pressed after its paste. The pill's buttons do the same with a click (`PillToggle`).
    var isLiveWhileProcessing: Bool {
        switch self {
        case .polish, .translate, .send, .write: true
        case .pushToTalk, .handsFree, .pasteLast, .switchModel, .addToDictionary, .readAloud: false
        }
    }

    /// Polish, Translate and Send: each press turns one on or off for a dictation (a button of the pill's tray), and
    /// held down they flip again at every autorepeat.
    var isToggle: Bool { isLiveWhileProcessing }

    var title: String {
        switch self {
        case .pushToTalk: "Push to talk"
        case .handsFree: "Hands-free"
        case .pasteLast: "Paste last transcript"
        case .switchModel: "Switch model"
        case .polish: "Polish"
        case .addToDictionary: "Add to dictionary"
        case .translate: "Translate"
        case .send: "Send"
        case .write: "Instruct"
        case .readAloud: "Read aloud"
        }
    }

    /// The line under it in Shortcuts, only where the name doesn't say when it works or what it does.
    var hint: String? {
        switch self {
        case .switchModel: "While you dictate."
        case .polish: "Gemini rewrites the dictation into the message you meant. On GigaAM, it goes to Gemini."
        case .addToDictionary: "With a word selected, while you dictate."
        case .translate: "Gemini translates the dictation. On GigaAM, it goes to Gemini."
        case .send: "Presses Return once your text is pasted. While you dictate."
        case .write: "Gemini does what you say: rewrites the selected text, or writes a new one from your words."
        case .readAloud: "Reads the selected text aloud. Hold to hear a summary of it."
        case .pushToTalk, .handsFree, .pasteLast: nil
        }
    }

    var symbolName: String {
        switch self {
        case .pushToTalk: "mic.fill"
        case .handsFree: "lock.fill"
        case .pasteLast: "doc.on.clipboard"
        case .switchModel: "sparkles"
        case .polish: "wand.and.sparkles"
        case .addToDictionary: "character.book.closed"
        case .translate: "translate"
        case .send: "paperplane"
        case .write: "pencil"
        case .readAloud: "speaker.wave.2"
        }
    }

    var defaultShortcut: Shortcut { ShortcutBindings.defaults[self] ?? .fn }
}

/// Action → shortcut map. Encodes as a flat JSON object keyed by action in declaration order,
/// with `null` for a deliberately unbound action. A missing key decodes to the default, so new
/// actions added later get their default binding instead of silently being unbound. A key for an action
/// that no longer exists (copyLast, retired for paste last; cancel, which is always Esc now) is ignored, and the
/// other bindings survive.
struct ShortcutBindings: Codable, Equatable, Sendable {
    var bindings: [ShortcutAction: Shortcut]

    init(bindings: [ShortcutAction: Shortcut]) {
        self.bindings = bindings
    }

    /// The user's own Wispr Flow configuration.
    static let defaults = ShortcutBindings(bindings: [
        .pushToTalk: .fn,
        .handsFree: .fnSpace,
        .pasteLast: .commandFnV,
        .switchModel: .fnTab,
        // P for Polish, D for Dictionary, T for Translate, ↩ for Send, I for Instruct (W, for Write, until 0.8.0),
        // S for Speak.
        .polish: .fnP,
        .addToDictionary: .fnD,
        .translate: .fnT,
        // fn's, as `sendShortcut(after:)` makes it.
        .send: .fnReturn,
        .write: .fnI,
        .readAloud: .fnS,
    ])

    /// The key each default presses off the talk key: fn Space, fn Tab, fn P, fn D, fn T, fn ↩, fn I, fn S.
    static let keysOnTalkKey: [ShortcutAction: UInt16] = [
        .handsFree: KeyCode.space, .switchModel: KeyCode.tab, .polish: KeyCode.ansiP,
        .addToDictionary: KeyCode.ansiD, .translate: KeyCode.ansiT, .send: KeyCode.returnKey, .write: KeyCode.ansiI,
        .readAloud: KeyCode.ansiS,
    ]

    /// Send's default: ↩ with the push-to-talk key's modifiers, on either side, so it's pressed with the key already
    /// held (fn ↩ for fn, ⌃↩ for Right ⌃), as fn P is for Polish. A push-to-talk with no modifier (F13), or one whose ↩
    /// would type (Right ⌥, Right ⇧), gets fn ↩.
    static func sendShortcut(after pushToTalk: Shortcut?) -> Shortcut {
        guard let pushToTalk, !pushToTalk.modifiers.isEmpty else { return .fnReturn }
        let send = Shortcut(modifiers: pushToTalk.modifiers.map { .init($0.modifier) }, keyCode: KeyCode.returnKey)
        // ⌥↩ for Right ⌥ types (a line break in many apps): it would be taken in hands-free. fn ↩ instead.
        return send.typesText ? .fnReturn : send
    }

    /// `action`'s default next to this push to talk. A talk key that is a key on its own and types nothing (F5, F13)
    /// carries them all, as fn does: F5 Space, F5 Tab, F5 P, F5 D, F5 T, F5 ↩. Otherwise `defaults`, with Send's ↩
    /// on the talk key's modifiers (`sendShortcut(after:)`).
    static func defaultShortcut(for action: ShortcutAction, pushToTalk: Shortcut?) -> Shortcut? {
        if let key = keysOnTalkKey[action], let pushToTalk, pushToTalk.holdableKey != nil {
            return Shortcut.onTalkKey(key, talkKey: pushToTalk)
        }
        return action == .send ? sendShortcut(after: pushToTalk) : defaults[action]
    }

    /// What `action` goes back to (the recorder's Reset): its default next to this push to talk.
    func defaultShortcut(for action: ShortcutAction) -> Shortcut? {
        Self.defaultShortcut(for: action, pushToTalk: bindings[.pushToTalk])
    }

    /// Push to talk just went from `old` to the binding it has now: the shortcuts pressed off the old talk key move onto
    /// the new one (fn P → F5 P, fn Space → F5 Space; F5 P → ⌃P for Right ⌃), so they're still pressed with the key you
    /// hold. Only hands-free and the keys used while dictating, and only exactly on the old key
    /// (`Shortcut.keyOnTalkKey`): paste last pressed off the talk key would start a dictation first. One that would
    /// clash with another binding or get in the way where it lands (⌃Space is macOS's) stays. Returns what each moved
    /// action had.
    mutating func moveOntoTalkKey(from old: Shortcut?, system: SystemKeyboardState = .current) -> [ShortcutAction: Shortcut] {
        guard let old, let talkKey = bindings[.pushToTalk], talkKey != old else { return [:] }
        var moved: [ShortcutAction: Shortcut] = [:]
        for action in ShortcutAction.allCases where Self.keysOnTalkKey[action] != nil {
            guard let current = bindings[action], let key = current.keyOnTalkKey(old),
                  let target = Shortcut.onTalkKey(key, talkKey: talkKey), target != current else { continue }
            var candidate = self
            candidate[action] = nil
            let validation = ShortcutValidator.validate(target, for: action, bindings: candidate, system: system)
            guard validation.errors.isEmpty, validation.warnings.isEmpty else { continue }
            bindings[action] = target
            moved[action] = current
        }
        // F5 Space left behind by a talk key that's no longer F5 can never go off: its default next to the new talk key
        // (fn Space for Right ⌥), or nothing.
        repairUnusable(system: system)
        return moved
    }

    /// A shortcut that can never work, or works against typing, can't stay: one held off a key that isn't push to
    /// talk's (F5 Space with fn to talk), or a key used while dictating that types (Tab, ⌥↩, ⇧ alone). Each goes back to
    /// its default next to push to talk, or is unbound when that default is taken or unusable too. Returns what changed.
    @discardableResult
    mutating func repairUnusable(system: SystemKeyboardState = .current) -> [ShortcutAction] {
        var repaired: [ShortcutAction] = []
        for action in ShortcutAction.allCases where action != .pushToTalk {
            guard let current = bindings[action], isUnusable(current, for: action) else { continue }
            var candidate = self
            candidate[action] = nil
            let fallback = Self.defaultShortcut(for: action, pushToTalk: bindings[.pushToTalk])
            let fits = fallback.map { !isUnusable($0, for: action)
                && ShortcutValidator.validate($0, for: action, bindings: candidate, system: system).errors.isEmpty } ?? false
            bindings[action] = fits ? fallback : nil
            repaired.append(action)
        }
        return repaired
    }

    private func isUnusable(_ shortcut: Shortcut, for action: ShortcutAction) -> Bool {
        if let held = shortcut.heldKeyCode, held != bindings[.pushToTalk]?.holdableKey { return true }
        return action.isDuringDictation && shortcut.getsInTheWayOfTyping
    }

    /// Undoes `moveOntoTalkKey`: each action in `previous` still on `talkKey` gets back what it had. One changed since
    /// keeps the change.
    mutating func restore(_ previous: [ShortcutAction: Shortcut], movedOnto talkKey: Shortcut) {
        for (action, shortcut) in previous {
            guard let key = bindings[action]?.keyOnTalkKey(talkKey), key == shortcut.keyCode,
                  !isUnusable(shortcut, for: action),
                  // Given to another action since (fn P to paste last): it stays where it moved.
                  conflict(for: shortcut, excluding: action) == nil else { continue }
            bindings[action] = shortcut
        }
    }

    subscript(_ action: ShortcutAction) -> Shortcut? {
        get { bindings[action] }
        set { bindings[action] = newValue }
    }

    /// The user bound this key on its own (bare Esc for push-to-talk, say): the app's own uses of it (Esc closing a
    /// cancel's notice) leave it alone.
    func claims(bareKey keyCode: UInt16) -> Bool {
        bindings.values.contains { $0.matches(keyCode: keyCode, modifiers: ModifierSnapshot()) }
    }

    /// First other action (in declaration order) whose shortcut some key press would trigger together with
    /// this one (⌥ and Right ⌥ clash as much as two identical shortcuts do).
    func conflict(for shortcut: Shortcut, excluding: ShortcutAction) -> ShortcutAction? {
        ShortcutAction.allCases.first { $0 != excluding && bindings[$0]?.overlaps(shortcut) == true }
    }

    /// A modifier-only binding other than push to talk fires the moment its keys are held, so it must not be
    /// the start of another modifier-only binding: that one would fire it first. Push to talk as the start
    /// of another chord is intended (fn, then fn ⌃ for hands-free). Returns the action that clashes, and
    /// whether `shortcut` is the shorter one.
    func prefixClash(for shortcut: Shortcut, as action: ShortcutAction) -> (other: ShortcutAction, isShorter: Bool)? {
        for other in ShortcutAction.allCases where other != action {
            guard let theirs = bindings[other] else { continue }
            if action != .pushToTalk, shortcut.isHeldOnTheWay(to: theirs) { return (other, true) }
            if other != .pushToTalk, theirs.isHeldOnTheWay(to: shortcut) { return (other, false) }
        }
        return nil
    }

    /// Exchanges two bindings (the "Swap" answer to a conflict).
    mutating func swap(_ a: ShortcutAction, _ b: ShortcutAction) {
        let first = bindings[a]
        bindings[a] = bindings[b]
        bindings[b] = first
    }

    private struct ActionKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ action: ShortcutAction) { stringValue = action.rawValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: ActionKey.self)
        for action in ShortcutAction.allCases {
            if let shortcut = bindings[action] {
                try c.encode(shortcut, forKey: ActionKey(action))
            } else {
                try c.encodeNil(forKey: ActionKey(action))
            }
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: ActionKey.self)
        var result = Self.defaults.bindings
        var defaulted: [ShortcutAction] = []
        for action in ShortcutAction.allCases {
            let key = ActionKey(action)
            guard c.contains(key) else {
                defaulted.append(action)
                continue
            }
            if try c.decodeNil(forKey: key) {
                result[action] = nil
            } else {
                result[action] = try c.decode(Shortcut.self, forKey: key)
            }
        }
        bindings = result
        // A key used while dictating saved on a key that types (Tab, T, ⇧ alone) took every Tab typed in hands-free,
        // every T typed while a dictation was on its way; a chord held off a key that isn't push to talk's (F5 Space,
        // with fn to talk) never went off. Each goes back to its default (fn Tab, fn T, fn Space).
        for action in ShortcutAction.allCases where action != .pushToTalk {
            guard let shortcut = bindings[action], isUnusable(shortcut, for: action) else { continue }
            bindings[action] = nil
            defaulted.append(action)
        }
        // An action newer than the saved bindings follows the push to talk they have (⌃↩ for Right ⌃, F5 P for F5).
        for action in defaulted { bindings[action] = Self.defaultShortcut(for: action, pushToTalk: bindings[.pushToTalk]) }
        // An action newer than the saved bindings starts unbound when its default is already the user's for
        // something else (Polish's fn P next to a hands-free set to fn P): the user's binding keeps working.
        for action in defaulted {
            guard let shortcut = bindings[action],
                  let other = conflict(for: shortcut, excluding: action), !defaulted.contains(other) else { continue }
            bindings[action] = nil
        }
        // Two saved bindings that now press the same keys (fn F13 is F13, since an F-key is itself): the later action
        // (push to talk is first) goes back to its default, or is unbound, so push to talk keeps working.
        for (index, action) in ShortcutAction.allCases.enumerated() {
            guard let shortcut = bindings[action], let other = conflict(for: shortcut, excluding: action),
                  let otherIndex = ShortcutAction.allCases.firstIndex(of: other), otherIndex < index else { continue }
            bindings[action] = nil
            if let fallback = Self.defaultShortcut(for: action, pushToTalk: bindings[.pushToTalk]),
               conflict(for: fallback, excluding: action) == nil {
                bindings[action] = fallback
            }
        }
    }
}

// MARK: - Display

enum FunctionKeyStyle: String, Codable, Sendable { case fn, globe, globeFn }

/// One key cap as drawn by `KeyChip`: "fn" with a globe, "⌘", "space", "esc", "V", or "⌃" with a "left" caption.
struct Keycap: Hashable, Sendable {
    var label: String
    var systemImage: String?
    var side: Shortcut.Side = .either
    var isWide = false

    var sideCaption: String? {
        switch side {
        case .either: nil
        case .left: "left"
        case .right: "right"
        }
    }
}

enum ShortcutFormatter {
    static func symbol(_ m: Shortcut.Modifier, style: FunctionKeyStyle = .fn) -> String {
        switch m {
        case .function:
            switch style {
            case .fn: "fn"
            case .globe: "🌐"
            case .globeFn: "🌐 fn"
            }
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }

    static func word(_ m: Shortcut.Modifier, style: FunctionKeyStyle = .fn) -> String {
        switch m {
        case .function: style == .fn ? "Fn" : "Globe"
        case .control: "Control"
        case .option: "Option"
        case .shift: "Shift"
        case .command: "Command"
        }
    }

    /// Keycap tokens: ["fn", "Space"], ["Right ⌥"], ["⌃", "⌘", "V"], ["F5", "Space"]. A held key comes first.
    static func tokens(_ s: Shortcut, style: FunctionKeyStyle = .fn) -> [String] {
        var out = s.heldKeyCode.map { [KeyNames.name(for: $0)] } ?? []
        out += s.modifiers.map { mk -> String in
            switch mk.side {
            case .either: symbol(mk.modifier, style: style)
            case .left: "Left \(symbol(mk.modifier, style: style))"
            case .right: "Right \(symbol(mk.modifier, style: style))"
            }
        }
        if let k = s.keyCode { out.append(KeyNames.name(for: k)) }
        return out
    }

    /// Menu-style string: "⌃⌘V", "fn Space", "Right ⌥", "F5 Space", "F5 ⌥Space".
    static func compact(_ s: Shortcut, style: FunctionKeyStyle = .fn) -> String {
        if let held = s.heldKeyCode {
            return "\(KeyNames.name(for: held)) \(compact(Shortcut(modifiers: s.modifiers, keyCode: s.keyCode), style: style))"
        }
        let t = tokens(s, style: style)
        let allSymbols = s.modifiers.allSatisfy { $0.side == .either && $0.modifier != .function }
        if allSymbols, s.keyCode != nil, !s.modifiers.isEmpty { return t.joined() }
        return t.joined(separator: " ")
    }

    /// Words for VoiceOver and tooltips: "Right Option", "Fn + Space", "F5 + Space".
    static func spoken(_ s: Shortcut, style: FunctionKeyStyle = .fn) -> String {
        var parts = s.heldKeyCode.map { [KeyNames.spokenName(for: $0)] } ?? []
        parts += s.modifiers.map { mk -> String in
            switch mk.side {
            case .either: word(mk.modifier, style: style)
            case .left: "Left \(word(mk.modifier, style: style))"
            case .right: "Right \(word(mk.modifier, style: style))"
            }
        }
        if let k = s.keyCode { parts.append(KeyNames.spokenName(for: k)) }
        return parts.joined(separator: " + ")
    }

    /// Structured caps for the chip renderer.
    static func keycaps(_ s: Shortcut) -> [Keycap] {
        var caps = s.heldKeyCode.map { [Keycap(label: KeyNames.keycapLabel(for: $0))] } ?? []
        caps += s.modifiers.map { mk -> Keycap in
            if mk.modifier == .function {
                return Keycap(label: "fn", systemImage: "globe")
            }
            return Keycap(label: symbol(mk.modifier), side: mk.side)
        }
        if let k = s.keyCode {
            caps.append(Keycap(label: KeyNames.keycapLabel(for: k), isWide: k == KeyCode.space))
        }
        return caps
    }
}

/// Human-readable names for virtual key codes.
enum KeyNames {
    private struct Names { let symbol: String; let spoken: String; let keycap: String }

    private static let special: [UInt16: Names] = {
        var d: [Int: Names] = [
            kVK_Space: Names(symbol: "Space", spoken: "Space", keycap: "space"),
            kVK_Return: Names(symbol: "↩", spoken: "Return", keycap: "return"),
            kVK_Tab: Names(symbol: "⇥", spoken: "Tab", keycap: "tab"),
            kVK_Delete: Names(symbol: "⌫", spoken: "Delete", keycap: "delete"),
            kVK_ForwardDelete: Names(symbol: "⌦", spoken: "Forward Delete", keycap: "⌦"),
            kVK_Escape: Names(symbol: "Esc", spoken: "Escape", keycap: "esc"),
            kVK_LeftArrow: Names(symbol: "←", spoken: "Left Arrow", keycap: "←"),
            kVK_RightArrow: Names(symbol: "→", spoken: "Right Arrow", keycap: "→"),
            kVK_UpArrow: Names(symbol: "↑", spoken: "Up Arrow", keycap: "↑"),
            kVK_DownArrow: Names(symbol: "↓", spoken: "Down Arrow", keycap: "↓"),
            kVK_Home: Names(symbol: "↖", spoken: "Home", keycap: "home"),
            kVK_End: Names(symbol: "↘", spoken: "End", keycap: "end"),
            kVK_PageUp: Names(symbol: "⇞", spoken: "Page Up", keycap: "⇞"),
            kVK_PageDown: Names(symbol: "⇟", spoken: "Page Down", keycap: "⇟"),
            kVK_Help: Names(symbol: "Help", spoken: "Help", keycap: "help"),
            kVK_ANSI_KeypadEnter: Names(symbol: "⌤", spoken: "Keypad Enter", keycap: "enter"),
            kVK_ANSI_KeypadClear: Names(symbol: "⌧", spoken: "Clear", keycap: "clear"),
        ]
        let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                     kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (i, code) in fKeys.enumerated() {
            let name = "F\(i + 1)"
            d[code] = Names(symbol: name, spoken: name, keycap: name)
        }
        return Dictionary(uniqueKeysWithValues: d.map { (UInt16($0.key), $0.value) })
    }()

    /// US ANSI legends, used off the main thread and when no ASCII-capable layout can be read.
    private static let ansiFallback: [UInt16: String] = {
        let pairs: [(Int, String)] = [
            (kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"), (kVK_ANSI_D, "D"), (kVK_ANSI_E, "E"),
            (kVK_ANSI_F, "F"), (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"), (kVK_ANSI_I, "I"), (kVK_ANSI_J, "J"),
            (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"), (kVK_ANSI_M, "M"), (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"),
            (kVK_ANSI_P, "P"), (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"), (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"),
            (kVK_ANSI_U, "U"), (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"), (kVK_ANSI_Y, "Y"),
            (kVK_ANSI_Z, "Z"), (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"),
            (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"),
            (kVK_ANSI_9, "9"), (kVK_ANSI_Minus, "-"), (kVK_ANSI_Equal, "="), (kVK_ANSI_LeftBracket, "["),
            (kVK_ANSI_RightBracket, "]"), (kVK_ANSI_Backslash, "\\"), (kVK_ANSI_Semicolon, ";"),
            (kVK_ANSI_Quote, "'"), (kVK_ANSI_Comma, ","), (kVK_ANSI_Period, "."), (kVK_ANSI_Slash, "/"),
            (kVK_ANSI_Grave, "`"),
        ]
        return Dictionary(uniqueKeysWithValues: pairs.map { (UInt16($0.0), $0.1) })
    }()

    static let functionKeys: Set<UInt16> = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ].map { UInt16($0) })

    /// Keys whose keyDown carries `.maskSecondaryFn` even without Fn physically held.
    static let fnFlaggedKeys: Set<UInt16> = functionKeys.union([
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End,
        kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help,
    ].map { UInt16($0) })

    /// Letters, digits and punctuation: keys that type a character.
    static func isCharacterKey(_ keyCode: UInt16) -> Bool { ansiFallback[keyCode] != nil }

    /// Keys a shortcut can hold before its key (F5 of F5 Space): the F-keys, which type nothing, so holding one down
    /// for a moment before deciding what's next costs nothing. Letters, Space, Return and arrows are typing.
    static func canBeHeld(_ keyCode: UInt16) -> Bool { functionKeys.contains(keyCode) }

    static func name(for keyCode: UInt16) -> String {
        if let s = special[keyCode] { return s.symbol }
        return printable(keyCode)?.uppercased() ?? "Key \(keyCode)"
    }

    static func spokenName(for keyCode: UInt16) -> String {
        if let s = special[keyCode] { return s.spoken }
        return printable(keyCode)?.uppercased() ?? "Key \(keyCode)"
    }

    static func keycapLabel(for keyCode: UInt16) -> String {
        if let s = special[keyCode] { return s.keycap }
        return printable(keyCode)?.uppercased() ?? "\(keyCode)"
    }

    /// Character the key produces in the current ASCII-capable layout, so shortcuts show Latin
    /// letters even while the user types in Russian. Text Input Sources are main-thread only.
    static func printable(_ keyCode: UInt16) -> String? {
        if Thread.isMainThread,
           let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let s = KeyboardLayout.translate(keyCode: keyCode, carbonModifiers: 0, source: src),
           !s.isEmpty,
           s.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespaces.contains($0) }) {
            return s
        }
        return ansiFallback[keyCode]
    }
}

/// UCKeyTranslate wrapper.
enum KeyboardLayout {
    /// `carbonModifiers`: Carbon-style modifier bits (cmdKey, shiftKey, optionKey, controlKey from Events.h).
    static func translate(keyCode: UInt16, carbonModifiers: UInt32, source: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout -> String? in
            var deadKeyState: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown),
                                        (carbonModifiers >> 8) & 0xFF, UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                        &deadKeyState, chars.count, &length, &chars)
            guard status == noErr else { return nil }
            return String(utf16CodeUnits: chars, count: length)
        }
    }
}

// MARK: - Validation

/// Why a binding may get in the way. It never blocks saving: the recorder saves the shortcut and shows
/// this underneath, one line plus an optional second.
struct ShortcutWarning: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// macOS or apps react to the same combination (only symbolic hot keys that are on right now).
        case systemShortcut
        /// Pressed while typing: a plain key, ⇧ or ⌥ with a key, or ⇧ alone.
        case typing
        /// Esc bound to an action: apps stop getting it.
        case escape
        /// F1–F12 control brightness and volume on Apple keyboards.
        /// A lone ⌘, ⌥ or ⌃ is part of other shortcuts; the right-hand key rarely is.
        case loneModifier
        /// "Press 🌐 key to" also does something when fn is pressed on its own.
        case globeKey
    }

    var kind: Kind
    var text: String
    var detail: String?

    init(_ kind: Kind, _ text: String, detail: String? = nil) {
        self.kind = kind
        self.text = text
        self.detail = detail
    }
}

struct ShortcutValidation: Equatable, Sendable {
    /// Why it can't work at all: nothing was pressed, another action uses it (or starts with it), or the key it holds
    /// first isn't push to talk.
    var errors: [String] = []
    /// Why it may get in the way, most specific first. Never blocks saving.
    var warnings: [ShortcutWarning] = []
    /// Another action already bound to this shortcut (offer "Swap").
    var conflict: ShortcutAction?

    var isAcceptable: Bool { errors.isEmpty }
}

/// The keyboard settings that decide which warnings apply.
struct SystemKeyboardState: Equatable, Sendable {
    /// Keyboard Settings › Keyboard Shortcuts entries that are on right now.
    var hotKeys: [SystemSymbolicHotKeys.HotKey]
    /// "Press 🌐 key to"; nil when never changed (behaves like Emoji & Symbols).
    var fnUsage: FnKeyAdvisor.Usage?

    /// This Mac's settings, read on every call: they can change while the app runs.
    static var current: SystemKeyboardState {
        SystemKeyboardState(hotKeys: SystemSymbolicHotKeys.active(in: SystemSymbolicHotKeys.readPreferences()),
                            fnUsage: FnKeyAdvisor.usage)
    }
}

/// Anything can be bound. Only an empty shortcut, a clash with another transcribe-thing action (the recorder offers
/// Swap for a duplicate) and a held key that isn't push to talk's are errors; everything else that may get in the way
/// is a warning.
enum ShortcutValidator {
    /// Who else reacts to a combination Keyboard Settings can't turn off.
    enum Owner: Sendable { case macOS, apps }

    /// Combinations macOS or apps always react to. Not exhaustive. Those Keyboard Settings can turn off are
    /// `SystemSymbolicHotKeys` and warn only while they are on (⌘Space, ⌃Space, screenshots, …).
    static let fixedShortcuts: [(shortcut: Shortcut, owner: Owner, purpose: String)] = {
        func combo(_ modifiers: [Shortcut.Modifier], _ key: Int) -> Shortcut {
            Shortcut(modifiers: modifiers.map { .init($0) }, keyCode: UInt16(key))
        }
        return [
            (combo([.command], kVK_Tab), .macOS, "the app switcher"),
            (combo([.control, .command], kVK_Space), .macOS, "Emoji & Symbols"),
            (combo([.option, .command], kVK_Escape), .macOS, "Force Quit"),
            (combo([.control, .command], kVK_ANSI_Q), .macOS, "locking the screen"),
            (combo([.function], kVK_ANSI_E), .macOS, "Emoji & Symbols"),
            (combo([.function], kVK_ANSI_F), .macOS, "full screen"),
            (combo([.function], kVK_ANSI_Q), .macOS, "Quick Note"),
            (combo([.function], kVK_ANSI_N), .macOS, "Notification Center"),
            (combo([.function], kVK_ANSI_C), .macOS, "Control Center"),
            (combo([.function], kVK_ANSI_A), .macOS, "the Dock"),
            (combo([.command], kVK_ANSI_Q), .apps, "Quit"),
            (combo([.command], kVK_ANSI_W), .apps, "Close Window"),
            (combo([.command], kVK_ANSI_H), .apps, "Hide"),
            (combo([.command], kVK_ANSI_M), .apps, "Minimize"),
            (combo([.command], kVK_ANSI_C), .apps, "Copy"),
            (combo([.command], kVK_ANSI_V), .apps, "Paste"),
            (combo([.command], kVK_ANSI_X), .apps, "Cut"),
            (combo([.command], kVK_ANSI_Z), .apps, "Undo"),
            (combo([.command], kVK_ANSI_A), .apps, "Select All"),
            (combo([.command], kVK_ANSI_S), .apps, "Save"),
        ]
    }()

    /// `bindings` supplies the other actions for duplicate detection; `system` decides which warnings apply.
    static func validate(_ s: Shortcut, for action: ShortcutAction, bindings: ShortcutBindings = .defaults,
                         system: SystemKeyboardState = .current) -> ShortcutValidation {
        var v = ShortcutValidation()
        if s.isEmpty {
            v.errors.append("Press a key or a key combination.")
            return v
        }
        if let held = s.heldKeyCode {
            // A held key is the talk key's, as fn is fn Space's: the router knows it's down because push to talk took it.
            if action == .pushToTalk {
                v.errors.append("Push to talk is one key or combination, not one key held and then another.")
                return v
            }
            if bindings[.pushToTalk]?.holdableKey != held {
                let talkKey = bindings[.pushToTalk].map { " (\($0.compactDescription))" } ?? ""
                v.errors.append("Only push to talk\(talkKey) can be the key you hold first.")
                return v
            }
        }
        if action.isDuringDictation, s.isTypingModifier {
            v.errors.append("\(action.title) can’t be \(s.compactDescription) alone: it’s pressed all the time while you "
                + "type, and would go off while you dictate hands-free. Use the right-hand key, or add fn.")
            return v
        }
        if action.isDuringDictation, s.typesText {
            // Live in hands-free, while the user's hands are free to type, and (Polish, Translate, Send) while a
            // dictation is on its way, when the user is typing again.
            let when = action.isLiveWhileProcessing ? "while you dictate hands-free or a dictation is on its way"
                : "while you dictate hands-free"
            v.errors.append("\(action.title) needs fn, ⌃ or ⌘ with it, or the talk key held first: on its own, "
                + "\(s.compactDescription) would stop typing \(when).")
            return v
        }
        if action == .addToDictionary, s.isModifierOnly {
            // The key is held while the selection is read, and modifiers can't be held back from the app.
            v.errors.append("Add to dictionary needs a key, like fn D.")
            return v
        }
        v.warnings = warnings(for: s, action: action, system: system)

        if let other = bindings.conflict(for: s, excluding: action) {
            v.conflict = other
            v.errors.append("Already used for \(other.title.lowercased()).")
        } else if let clash = bindings.prefixClash(for: s, as: action), let theirs = bindings[clash.other] {
            // The PTT modifiers being a prefix of the hands-free chord is intended (fn / fn+Space).
            let name = "\(clash.other.title.lowercased()) (\(theirs.compactDescription))"
            v.errors.append(clash.isShorter
                ? "This is part of \(name) and would go off every time you press that."
                : "This starts with \(name), which would go off first.")
        }
        return v
    }

    /// Everything that may get in the way, most specific first. The router swallows a bound key everywhere
    /// (switch model's only during a dictation), so "apps won't get it" is literal.
    static func warnings(for s: Shortcut, action: ShortcutAction, system: SystemKeyboardState) -> [ShortcutWarning] {
        // Pressed off a held talk key (F5 Space), it goes off only while that key is down: the rest of the time Space
        // types, and macOS still gets its ⌃Space.
        if s.heldKeyCode != nil { return [] }
        var out: [ShortcutWarning] = []
        let mods = Set(s.modifiers.map(\.modifier))
        let combo = s.compactDescription
        let appsLoseIt = "Apps won’t get \(combo) while it’s bound here."

        if let hotKey = system.hotKeys.first(where: { $0.matches(s) }) {
            let text = hotKey.purpose.map { "macOS also uses \(combo) for \($0)." }
                ?? "macOS also uses \(combo) for a shortcut in Keyboard Settings."
            out.append(ShortcutWarning(.systemShortcut, text,
                                       detail: "Turn it off in Keyboard Settings › Keyboard Shortcuts if you don’t use it."))
        } else if let fixed = fixedShortcuts.first(where: { $0.shortcut.keyCode == s.keyCode && $0.shortcut.modifiers == s.modifiers }) {
            switch fixed.owner {
            case .macOS:
                out.append(ShortcutWarning(.systemShortcut, "macOS also uses \(combo) for \(fixed.purpose)."))
            case .apps:
                out.append(ShortcutWarning(.systemShortcut, "Apps use \(combo) for \(fixed.purpose).", detail: appsLoseIt))
            }
        } else if let key = s.keyCode, s.modifiers == [.init(.command)], KeyNames.isCharacterKey(key) {
            out.append(ShortcutWarning(.systemShortcut, "Apps often use \(combo) for their own commands.", detail: appsLoseIt))
        }

        if let key = s.keyCode {
            let typesText = mods.isDisjoint(with: [.control, .command, .function])
            if key == KeyCode.escape {
                if mods.isEmpty && !action.isDuringDictation {
                    out.append(ShortcutWarning(.escape, "Apps won’t get Esc while it’s bound here."))
                }
            } else if typesText && !KeyNames.functionKeys.contains(key) && !action.isDuringDictation {
                out.append(ShortcutWarning(.typing, "This will fire while you type.", detail: appsLoseIt))
            }
        } else if s.modifiers.count == 1, let only = s.modifiers.first {
            switch (only.modifier, only.side) {
            case (.shift, _):
                out.append(ShortcutWarning(.typing, "⇧ alone is pressed all the time while typing."))
            case (.command, .either), (.command, .left):
                out.append(ShortcutWarning(.loneModifier, "⌘ alone is part of most shortcuts.",
                                           detail: "Right ⌘ is rarely used and works better."))
            case (.option, .either), (.option, .left):
                out.append(ShortcutWarning(.loneModifier, "⌥ alone types special characters.",
                                           detail: "Right ⌥ works better."))
            case (.control, .either), (.control, .left):
                out.append(ShortcutWarning(.loneModifier, "⌃ alone is common in terminals and editors.",
                                           detail: "Right ⌃ or fn works better."))
            default:
                break
            }
        }

        if s.isModifierOnly && mods.contains(.function) {
            out.append(contentsOf: FnKeyAdvisor.warnings(for: system.fnUsage))
        }
        return out
    }
}

/// Keyboard Settings › Keyboard Shortcuts, from ~/Library/Preferences/com.apple.symbolichotkeys.plist.
/// Undocumented format: `AppleSymbolicHotKeys` maps an id to `enabled` and `value.parameters` =
/// [character, virtual key code, NSEvent-style modifier mask], 65535 = none. An id the plist doesn't list,
/// or lists as on without a value, uses its macOS default.
enum SystemSymbolicHotKeys {
    struct HotKey: Equatable, Sendable {
        var id: Int
        var keyCode: UInt16
        /// ⇧⌃⌥⌘ plus the function bit, which macOS stores for arrows and F-keys (and for fn combos).
        var modifierMask: UInt64

        init(id: Int, keyCode: UInt16, modifierMask: UInt64) {
            self.id = id
            self.keyCode = keyCode
            self.modifierMask = modifierMask & SystemSymbolicHotKeys.relevantMask
        }

        /// What it does, for "macOS also uses ⌃Space for input sources."; nil for ids we don't know.
        var purpose: String? { SystemSymbolicHotKeys.purpose(of: id) }

        func matches(_ s: Shortcut) -> Bool {
            s.keyCode == keyCode && SystemSymbolicHotKeys.modifierMask(for: s) == modifierMask
        }
    }

    private static let shift = CGEventFlags.maskShift.rawValue
    private static let control = CGEventFlags.maskControl.rawValue
    private static let option = CGEventFlags.maskAlternate.rawValue
    private static let command = CGEventFlags.maskCommand.rawValue
    private static let function = CGEventFlags.maskSecondaryFn.rawValue
    static let relevantMask = shift | control | option | command | function

    /// macOS defaults (all on out of the box) for the ids that commonly meet a dictation shortcut.
    static let defaults: [HotKey] = [
        HotKey(id: 27, keyCode: UInt16(kVK_ANSI_Grave), modifierMask: command),
        HotKey(id: 28, keyCode: UInt16(kVK_ANSI_3), modifierMask: shift | command),
        HotKey(id: 29, keyCode: UInt16(kVK_ANSI_3), modifierMask: shift | control | command),
        HotKey(id: 30, keyCode: UInt16(kVK_ANSI_4), modifierMask: shift | command),
        HotKey(id: 31, keyCode: UInt16(kVK_ANSI_4), modifierMask: shift | control | command),
        HotKey(id: 32, keyCode: UInt16(kVK_UpArrow), modifierMask: control | function),
        HotKey(id: 33, keyCode: UInt16(kVK_DownArrow), modifierMask: control | function),
        HotKey(id: 36, keyCode: UInt16(kVK_F11), modifierMask: function),
        HotKey(id: 52, keyCode: UInt16(kVK_ANSI_D), modifierMask: option | command),
        HotKey(id: 60, keyCode: UInt16(kVK_Space), modifierMask: control),
        HotKey(id: 61, keyCode: UInt16(kVK_Space), modifierMask: control | option),
        HotKey(id: 64, keyCode: UInt16(kVK_Space), modifierMask: command),
        HotKey(id: 65, keyCode: UInt16(kVK_Space), modifierMask: option | command),
        HotKey(id: 79, keyCode: UInt16(kVK_LeftArrow), modifierMask: control | function),
        HotKey(id: 81, keyCode: UInt16(kVK_RightArrow), modifierMask: control | function),
        HotKey(id: 98, keyCode: UInt16(kVK_ANSI_Slash), modifierMask: shift | command),
        HotKey(id: 184, keyCode: UInt16(kVK_ANSI_5), modifierMask: shift | command),
    ]

    static func purpose(of id: Int) -> String? {
        switch id {
        case 7...13, 57: "keyboard navigation"
        case 27: "switching windows"
        case 28...31, 184: "screenshots"
        case 32: "Mission Control"
        case 33: "app windows"
        case 36: "Show Desktop"
        case 52: "hiding the Dock"
        case 59: "VoiceOver"
        case 60, 61: "input sources"
        case 64: "Spotlight"
        case 65: "Finder search"
        case 79...82, 118...133: "switching Spaces"
        case 98: "the Help menu"
        default: nil
        }
    }

    /// The `AppleSymbolicHotKeys` dictionary; nil when it can't be read (then every default applies).
    static func readPreferences() -> [String: Any]? {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain) as? [String: Any]
    }

    /// The hot keys that are on, from `preferences` laid over the macOS defaults, in id order.
    static func active(in preferences: [String: Any]?) -> [HotKey] {
        var result: [HotKey] = []
        var listed = Set<Int>()
        for (key, value) in preferences ?? [:] {
            guard let id = Int(key), let entry = value as? [String: Any] else { continue }
            listed.insert(id)
            guard bool(entry["enabled"]) == true else { continue }
            let parameters = (entry["value"] as? [String: Any])?["parameters"] as? [Int]
            if let parameters, parameters.count >= 3 {
                let code = parameters[1]
                guard code != 65535, (0...Int(UInt16.max)).contains(code) else { continue }
                result.append(HotKey(id: id, keyCode: UInt16(code), modifierMask: UInt64(truncatingIfNeeded: parameters[2])))
            } else if let fallback = defaults.first(where: { $0.id == id }) {
                result.append(fallback)
            }
        }
        result += defaults.filter { !listed.contains($0.id) }
        return result.sorted { $0.id < $1.id }
    }

    /// The mask macOS would store for `s`: the function bit comes with fn itself and with the keys that
    /// always report it (arrows, F-keys, navigation keys).
    static func modifierMask(for s: Shortcut) -> UInt64 {
        var mask: UInt64 = 0
        for key in s.modifiers {
            switch key.modifier {
            case .shift: mask |= shift
            case .control: mask |= control
            case .option: mask |= option
            case .command: mask |= command
            case .function: mask |= function
            }
        }
        if let code = s.keyCode, KeyNames.fnFlaggedKeys.contains(code) { mask |= function }
        return mask
    }

    /// Settings written by different macOS versions store `enabled` as a boolean or as 0/1.
    private static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let b as Bool: b
        case let n as NSNumber: n.boolValue
        case let i as Int: i != 0
        default: nil
        }
    }
}

/// Globe/Fn key system behavior (com.apple.HIToolbox AppleFnUsageType) and the F-key mode.
enum FnKeyAdvisor {
    enum Usage: Int, Sendable {
        case doNothing = 0, changeInputSource = 1, showEmojiAndSymbols = 2, startDictation = 3

        /// Matches the wording of "Press 🌐 key to" in Keyboard settings.
        var settingName: String {
            switch self {
            case .doNothing: "Do Nothing"
            case .changeInputSource: "Change Input Source"
            case .showEmojiAndSymbols: "Show Emoji & Symbols"
            case .startDictation: "Start Dictation"
            }
        }

        var shortName: String {
            switch self {
            case .doNothing: "Nothing"
            case .changeInputSource: "Input Sources"
            case .showEmojiAndSymbols: "Emoji & Symbols"
            case .startDictation: "Dictation"
            }
        }
    }

    /// nil when the key is absent (system default, which behaves like Emoji & Symbols).
    static var usage: Usage? {
        CFPreferencesAppSynchronize("com.apple.HIToolbox" as CFString)
        guard let v = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString,
                                                "com.apple.HIToolbox" as CFString) as? Int
        else { return nil }
        return Usage(rawValue: v)
    }


    /// For a binding that is fn on its own (or fn with other modifiers): what else pressing fn does.
    static func warnings(for usage: Usage?) -> [ShortcutWarning] {
        let fix = "Set “Press 🌐 key to” to Do Nothing in Keyboard Settings."
        switch usage {
        case .doNothing?:
            return []
        case .changeInputSource?:
            return [ShortcutWarning(.globeKey, "The 🌐 key also switches input sources.", detail: fix)]
        case .showEmojiAndSymbols?, nil:
            return [ShortcutWarning(.globeKey, "The 🌐 key may also open Emoji & Symbols.", detail: fix)]
        case .startDictation?:
            return [ShortcutWarning(.globeKey, "Pressing 🌐 twice may also start Apple Dictation.", detail: fix)]
        }
    }
}
