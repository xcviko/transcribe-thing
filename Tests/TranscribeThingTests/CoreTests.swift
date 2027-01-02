import AVFAudio
import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import TranscribeThing

// MARK: - Shortcut model

@Suite struct ShortcutModelTests {
    @Test func fnSpaceEncodesToTheDocumentedJSON() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(Shortcut.fnSpace), as: UTF8.self)
        #expect(json == #"{"keyCode":49,"modifiers":[{"modifier":"function","side":"either"}]}"#)
    }

    @Test(arguments: ShortcutAction.allCases)
    func defaultBindingRoundTrips(_ action: ShortcutAction) throws {
        let shortcut = try #require(ShortcutBindings.defaults[action])
        let decoded = try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(shortcut))
        #expect(decoded == shortcut)
    }

    @Test func decodingNormalizesSidesAndOrder() throws {
        let json = #"{"modifiers":[{"modifier":"command","side":"left"},{"modifier":"control"},{"modifier":"command","side":"right"}],"keyCode":9}"#
        let decoded = try JSONDecoder().decode(Shortcut.self, from: Data(json.utf8))
        #expect(decoded == Shortcut(modifiers: [.init(.control), .init(.command)], keyCode: KeyCode.ansiV))
        #expect(decoded.modifiers.map(\.modifier) == [.control, .command])
    }

    @Test func functionModifierHasNoSide() {
        #expect(Shortcut.ModifierKey(.function, .right).side == .either)
    }

    @Test func exactMatchingRespectsSides() {
        let commandLeftControlC = Shortcut(modifiers: [.init(.command), .init(.control, .left)], keyCode: KeyCode.ansiC)
        var snapshot = ModifierSnapshot()
        snapshot.leftControl = true
        snapshot.leftCommand = true
        #expect(commandLeftControlC.modifiersMatchExactly(snapshot))
        snapshot.rightControl = true
        #expect(!commandLeftControlC.modifiersMatchExactly(snapshot))
        #expect(commandLeftControlC.requiredModifiersHeld(snapshot))

        var fnOnly = ModifierSnapshot()
        fnOnly.function = true
        #expect(Shortcut.fn.modifiersMatchExactly(fnOnly))
        fnOnly.leftShift = true
        #expect(!Shortcut.fn.modifiersMatchExactly(fnOnly))
    }

    @Test func deviceBitsResolveSides() {
        let raw = CGEventFlags.maskCommand.rawValue | DeviceModifierMask.rightCommand
        let snapshot = ModifierSnapshot(rawFlags: raw, functionDown: false)
        #expect(snapshot.rightCommand && !snapshot.leftCommand)
        #expect(Shortcut.rightCommand.modifiersMatchExactly(snapshot))
    }
}

// MARK: - Display

@Suite struct ShortcutDisplayTests {
    // Runs off the main thread, so letter keys use the deterministic US ANSI legends.
    @Test func defaultBindingsDisplay() throws {
        let b = ShortcutBindings.defaults
        let ptt = try #require(b[.pushToTalk])
        #expect(ptt.displayTokens == ["fn"])
        #expect(ptt.compactDescription == "fn")
        #expect(ptt.spokenDescription == "Fn")

        let handsFree = try #require(b[.handsFree])
        #expect(handsFree.displayTokens == ["fn", "Space"])
        #expect(handsFree.compactDescription == "fn Space")
        #expect(handsFree.spokenDescription == "Fn + Space")

        // Cancel isn't bound: it is always Esc.
        #expect(Shortcut.escape.displayTokens == ["Esc"])
        #expect(Shortcut.escape.spokenDescription == "Escape")

        let paste = try #require(b[.pasteLast])
        #expect(paste.displayTokens == ["fn", "⌘", "V"])
        #expect(paste.compactDescription == "fn ⌘ V")
        #expect(paste.spokenDescription == "Fn + Command + V")

    }

    @Test func sidedModifiersNameTheirSide() {
        let leftControl = Shortcut(modifiers: [.init(.command), .init(.control, .left)], keyCode: KeyCode.ansiC)
        #expect(leftControl.displayTokens == ["Left ⌃", "⌘", "C"])
        #expect(leftControl.compactDescription == "Left ⌃ ⌘ C")
        #expect(leftControl.spokenDescription == "Left Control + Command + C")
        #expect(leftControl.keycaps.first?.sideCaption == "left")
    }

    @Test func symbolOnlyCombosAreCompact() {
        let ctrlCmdV = Shortcut(modifiers: [.init(.command), .init(.control)], keyCode: KeyCode.ansiV)
        #expect(ctrlCmdV.compactDescription == "⌃⌘V")
        #expect(Shortcut.rightOption.compactDescription == "Right ⌥")
        #expect(Shortcut.rightOption.spokenDescription == "Right Option")
    }

    @Test func keycapsForChips() {
        #expect(Shortcut.fnSpace.keycaps == [
            Keycap(label: "fn", systemImage: "globe"),
            Keycap(label: "space", isWide: true),
        ])
        #expect(Shortcut.escape.keycaps.map(\.label) == ["esc"])
    }

    @Test @MainActor func mainThreadNamesComeFromAnASCIILayout() {
        let name = KeyNames.name(for: KeyCode.ansiV)
        #expect(name.count == 1)
        #expect(name == name.uppercased())
    }
}

// MARK: - Bindings

@Suite struct ShortcutBindingsTests {
    @Test func encodesAsAStableObjectKeyedByAction() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let first = try encoder.encode(ShortcutBindings.defaults)
        let second = try encoder.encode(ShortcutBindings(bindings: ShortcutBindings.defaults.bindings))
        #expect(first == second)

        let object = try #require(try JSONSerialization.jsonObject(with: first) as? [String: Any])
        #expect(Set(object.keys) == Set(ShortcutAction.allCases.map(\.rawValue)))
        #expect(try JSONDecoder().decode(ShortcutBindings.self, from: first) == .defaults)
    }

    @Test func unboundActionsSurviveAndMissingKeysGetDefaults() throws {
        var bindings = ShortcutBindings.defaults
        bindings[.pasteLast] = nil
        let data = try JSONEncoder().encode(bindings)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""pasteLast":null"#))
        #expect(try JSONDecoder().decode(ShortcutBindings.self, from: data) == bindings)

        let partial = #"{"pushToTalk":{"modifiers":[{"modifier":"option","side":"right"}]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(partial.utf8))
        #expect(decoded[.pushToTalk] == .rightOption)
        #expect(decoded[.handsFree] == .fnSpace)
    }

    /// Older builds saved fn ↩ recorded on a laptop as fn ⌤ (Keypad Enter, which is what the keyboard sends): it loads
    /// as fn ↩. The keypad's Enter without fn stays itself. Polish, newer than these bindings, gets its default (fn P).
    @Test func fnKeypadEnterLoadsAsFnReturnAndKeepsItsAction() throws {
        let stored = #"{"handsFree":{"keyCode":76,"modifiers":[{"modifier":"function","side":"either"}]},"#
            + #""pasteLast":{"keyCode":76,"modifiers":[]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(stored.utf8))
        #expect(decoded[.handsFree] == .fnReturn)
        #expect(decoded[.pasteLast] == Shortcut(modifiers: [], keyCode: KeyCode.keypadEnter))
        #expect(decoded[.polish] == .fnP)
        #expect(decoded[.switchModel] == .fnTab, "a default nobody else has still comes")

        let untouched = try JSONDecoder().decode(ShortcutBindings.self, from: Data("{}".utf8))
        #expect(untouched == .defaults)
    }

    /// Cancel is always Esc now, but bindings saved while it could be changed still carry it (here F13).
    @Test func storedBindingsWithCancelStillLoad() throws {
        let stored = #"{"cancel":{"keyCode":105,"modifiers":[]},"handsFree":null,"#
            + #""pushToTalk":{"modifiers":[{"modifier":"option","side":"right"}]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(stored.utf8))
        #expect(decoded[.pushToTalk] == .rightOption)
        #expect(decoded[.handsFree] == nil, "deliberately unbound stays unbound")
        #expect(decoded[.pasteLast] == .commandFnV && decoded[.switchModel] == .fnTab)
        let reencoded = String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self)
        #expect(!reencoded.contains("cancel"))
    }

    /// Copy last transcript is gone (paste last copies too), but bindings saved while it existed still carry it.
    @Test(arguments: [Self.storedCopyLast, #""copyLast":null"#])
    func aRetiredCopyLastKeyKeepsEveryOtherBinding(_ copyLast: String) throws {
        let stored = Self.storedBindings(copyLast: copyLast)
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(stored.utf8))
        #expect(decoded == Self.customized)
        let reencoded = String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self)
        #expect(!reencoded.contains("copyLast"))
    }

    static let storedCopyLast = #""copyLast":{"keyCode":8,"modifiers":[{"modifier":"command","side":"either"},{"modifier":"control","side":"left"}]}"#

    /// What an earlier build saved (sorted keys): custom push to talk and hands-free, paste last unbound.
    static func storedBindings(copyLast: String) -> String {
        #"{"cancel":{"keyCode":53,"modifiers":[]},"# + copyLast
            + #","handsFree":{"keyCode":49,"modifiers":[{"modifier":"control","side":"either"},{"modifier":"option","side":"either"}]},"#
            + #""pasteLast":null,"pushToTalk":{"modifiers":[{"modifier":"option","side":"right"}]}}"#
    }

    /// Saved before Switch model existed: it gets its default binding, and the others stay as they were.
    static let customized = ShortcutBindings(bindings: [
        .pushToTalk: .rightOption,
        .handsFree: Shortcut(modifiers: [.init(.control), .init(.option)], keyCode: KeyCode.space),
        // Added after it was saved: their defaults.
        .switchModel: .fnTab,
        .polish: .fnP,
        .addToDictionary: .fnD,
        // Send would follow their push to talk, but ⌥↩ types: fn ↩.
        .send: .fnReturn,
        .write: .fnI,
        .readAloud: .fnS,
    ])

    @Test func conflictsAndSwap() {
        var bindings = ShortcutBindings.defaults
        #expect(bindings.conflict(for: .fn, excluding: .handsFree) == .pushToTalk)
        #expect(bindings.conflict(for: .fn, excluding: .pushToTalk) == nil)
        bindings.swap(.pushToTalk, .handsFree)
        #expect(bindings[.pushToTalk] == .fnSpace)
        #expect(bindings[.handsFree] == .fn)
    }

    /// Add to dictionary's key is held while the selection is read: a modifier alone can't be.
    @Test func addToDictionaryNeedsAKey() {
        let rightCommand = Shortcut(modifiers: [.init(.command, .right)], keyCode: nil)
        let validation = ShortcutValidator.validate(rightCommand, for: .addToDictionary, bindings: .defaults,
                                                    system: ShortcutPolicyTests.stock(fnUsage: .doNothing))
        #expect(validation.errors == ["Add to dictionary needs a key, like fn D."])
    }

    @Test(arguments: ShortcutAction.allCases)
    func defaultsValidateCleanly(_ action: ShortcutAction) throws {
        let shortcut = try #require(ShortcutBindings.defaults[action])
        let validation = ShortcutValidator.validate(shortcut, for: action, bindings: .defaults,
                                                    system: ShortcutPolicyTests.stock(fnUsage: .doNothing))
        #expect(validation.errors.isEmpty)
        #expect(validation.warnings.isEmpty)
    }
}

// MARK: - Held keys (F5 Space)

/// A shortcut pressed off a held key: F5 held, then Space. The key held is push to talk's, as fn is fn Space's.
@Suite struct HeldKeyShortcutTests {
    static let f5 = Shortcut(modifiers: [], keyCode: KeyCode.f5)
    static let f5Space = onF5(KeyCode.space)
    static func onF5(_ key: UInt16) -> Shortcut { Shortcut(heldKeyCode: KeyCode.f5, modifiers: [], keyCode: key) }
    static let quiet = SystemKeyboardState(hotKeys: [], fnUsage: .doNothing)
    static let rightControl = Shortcut(modifiers: [.init(.control, .right)])
    static func control(_ key: UInt16) -> Shortcut { Shortcut(modifiers: [.init(.control)], keyCode: key) }

    /// The user's saved bindings as they are now: push to talk F5, hands-free ⌥Space, the rest ⌃ with a key (from when
    /// push to talk was Right ⌃), Switch model Right ⌃ ⌘.
    static let usersBindings = #"{"addToDictionary":{"keyCode":2,"modifiers":[{"modifier":"control","side":"either"}]},"#
        + #""handsFree":{"keyCode":49,"modifiers":[{"modifier":"option","side":"either"}]},"#
        + #""pasteLast":{"keyCode":9,"modifiers":[{"modifier":"control","side":"either"}]},"#
        + #""polish":{"keyCode":35,"modifiers":[{"modifier":"control","side":"either"}]},"#
        + #""pushToTalk":{"keyCode":96,"modifiers":[]},"#
        + #""send":{"keyCode":36,"modifiers":[{"modifier":"control","side":"either"}]},"#
        + #""switchModel":{"modifiers":[{"modifier":"control","side":"right"},{"modifier":"command","side":"either"}]},"#
        + #""translate":{"keyCode":17,"modifiers":[{"modifier":"control","side":"either"}]}}"#

    private static func sortedJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// The held key is stored apart from the key, so a build from before held keys reads F5 Space as no key at all
    /// (nothing fires) rather than as a bare Space it would take from every app.
    @Test func aChordEncodesItsHeldKeyApart() throws {
        #expect(try Self.sortedJSON(Self.f5Space) == #"{"chord":[96,49],"modifiers":[]}"#)
        let decoded = try JSONDecoder().decode(Shortcut.self, from: Data(#"{"modifiers":[],"chord":[96,49]}"#.utf8))
        #expect(decoded == Self.f5Space)

        struct OlderBuild: Decodable { var modifiers: [Shortcut.ModifierKey]; var keyCode: UInt16? }
        let older = try JSONDecoder().decode(OlderBuild.self, from: JSONEncoder().encode(Self.f5Space))
        #expect(older.keyCode == nil && older.modifiers.isEmpty)
    }

    /// Everything saved before loads as it did and saves byte for byte the same, aside from Translate, which is gone with
    /// its key, and Write and Read aloud: saved before they existed, they get their defaults on their talk key (F5 I,
    /// F5 S).
    @Test func oldBindingsLoadAndSaveAsBefore() throws {
        #expect(try Self.sortedJSON(Shortcut.fnSpace) == #"{"keyCode":49,"modifiers":[{"modifier":"function","side":"either"}]}"#)
        #expect(try Self.sortedJSON(Shortcut.fn) == #"{"modifiers":[{"modifier":"function","side":"either"}]}"#)
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(Self.usersBindings.utf8))
        #expect(decoded[.pushToTalk] == Self.f5)
        #expect(decoded[.handsFree] == Shortcut(modifiers: [.init(.option)], keyCode: KeyCode.space))
        #expect(decoded[.polish] == Self.control(KeyCode.ansiP))
        #expect(decoded.bindings.filter { $0.key != .write && $0.key != .readAloud }.values
            .allSatisfy { $0.heldKeyCode == nil })
        #expect(decoded[.write] == Self.onF5(KeyCode.ansiI))
        #expect(decoded[.readAloud] == Self.onF5(KeyCode.ansiS))
        var withoutNew = decoded
        withoutNew[.write] = nil
        withoutNew[.readAloud] = nil
        let saved = try Self.sortedJSON(withoutNew)
        #expect(saved == Self.usersBindings
            .replacingOccurrences(of: #","translate":{"keyCode":17,"modifiers":[{"modifier":"control","side":"either"}]}}"#,
                                  with: #","write":null}"#)
            .replacingOccurrences(of: #""pushToTalk":{"keyCode":96,"modifiers":[]},"#,
                                  with: #""pushToTalk":{"keyCode":96,"modifiers":[]},"readAloud":null,"#))
    }

    @Test func normalizing() {
        // fn held around F5 isn't part of it.
        #expect(Shortcut(heldKeyCode: KeyCode.f5, modifiers: [.init(.function)], keyCode: KeyCode.space) == Self.f5Space)
        // fn ↩ on a laptop is Keypad Enter; with F5's fn held, it's F5 ↩.
        #expect(Shortcut(heldKeyCode: KeyCode.f5, modifiers: [.init(.function)], keyCode: KeyCode.keypadEnter)
                == Self.onF5(KeyCode.returnKey))
        // Held twice, or held with nothing after it: just the key.
        #expect(Shortcut(heldKeyCode: KeyCode.f5, modifiers: [], keyCode: KeyCode.f5) == Self.f5)
        #expect(Shortcut(heldKeyCode: KeyCode.f5, modifiers: [], keyCode: nil) == Self.f5)
        #expect(!Self.f5Space.isModifierOnly && !Self.f5Space.isEmpty)
    }

    // Off the main thread, so letters use the US ANSI legends.
    @Test func display() {
        #expect(Self.f5Space.displayTokens == ["F5", "Space"])
        #expect(Self.f5Space.compactDescription == "F5 Space")
        #expect(Self.f5Space.spokenDescription == "F5 + Space")
        #expect(Self.f5Space.keycaps == [Keycap(label: "F5"), Keycap(label: "space", isWide: true)])
        #expect(Self.onF5(KeyCode.ansiP).compactDescription == "F5 P")
        let optionSpace = Shortcut(heldKeyCode: KeyCode.f5, modifiers: [.init(.option)], keyCode: KeyCode.space)
        #expect(optionSpace.compactDescription == "F5 ⌥Space")
        #expect(optionSpace.spokenDescription == "F5 + Option + Space")
    }

    @Test @MainActor func noMenuHint() {
        #expect(MenuActionItem.keyEquivalent(for: Self.f5Space) == nil, "a menu would show it as Space")
    }

    @Test func matchingNeedsTheHeldKeyDown() {
        let none = ModifierSnapshot()
        #expect(Self.f5Space.matches(keyCode: KeyCode.space, modifiers: none, heldKeys: [KeyCode.f5]))
        #expect(!Self.f5Space.matches(keyCode: KeyCode.space, modifiers: none))
        #expect(!Self.f5Space.matches(keyCode: KeyCode.space, modifiers: none, heldKeys: [UInt16(kVK_F6)]))
        var fn = ModifierSnapshot()
        fn.function = true
        #expect(Self.f5Space.matches(keyCode: KeyCode.space, modifiers: fn, heldKeys: [KeyCode.f5]), "F5's fn")
        var option = ModifierSnapshot()
        option.leftOption = true
        #expect(!Self.f5Space.matches(keyCode: KeyCode.space, modifiers: option, heldKeys: [KeyCode.f5]))
        // A key with no held key still goes off with one held.
        #expect(Shortcut(modifiers: [], keyCode: KeyCode.space).matches(keyCode: KeyCode.space, modifiers: none,
                                                                         heldKeys: [KeyCode.f5]))
    }

    @Test func overlaps() {
        #expect(Self.f5Space.overlaps(Self.f5Space))
        #expect(Self.f5Space.overlaps(Shortcut(modifiers: [], keyCode: KeyCode.space)), "Space goes off with F5 held")
        #expect(!Self.f5Space.overlaps(Shortcut(heldKeyCode: UInt16(kVK_F6), modifiers: [], keyCode: KeyCode.space)))
        #expect(!Self.f5Space.overlaps(.fnSpace))
        #expect(!Self.f5Space.overlaps(Self.f5))
    }

    /// With a plain key to talk (F5, F13), every default is pressed off it as it is off fn. Otherwise as before.
    @Test func defaultsFollowThePushToTalkKey() throws {
        let expected: [ShortcutAction: UInt16] = [
            .handsFree: KeyCode.space, .switchModel: KeyCode.tab, .polish: KeyCode.ansiP,
            .addToDictionary: KeyCode.ansiD, .send: KeyCode.returnKey, .write: KeyCode.ansiI,
        ]
        for (action, key) in expected {
            #expect(ShortcutBindings.defaultShortcut(for: action, pushToTalk: Self.f5) == Self.onF5(key), "\(action)")
            #expect(ShortcutBindings.defaultShortcut(for: action, pushToTalk: .f13)
                    == Shortcut(heldKeyCode: KeyCode.f13, modifiers: [], keyCode: key))
            #expect(ShortcutBindings.defaultShortcut(for: action, pushToTalk: .fn) == ShortcutBindings.defaults[action])
        }
        #expect(ShortcutBindings.defaultShortcut(for: .pasteLast, pushToTalk: Self.f5) == .commandFnV)
        #expect(ShortcutBindings.defaultShortcut(for: .pushToTalk, pushToTalk: Self.f5) == .fn)
        // A modifier to talk: Send's ↩ goes with it, the others stay fn's.
        #expect(ShortcutBindings.defaultShortcut(for: .send, pushToTalk: Self.rightControl) == Self.control(KeyCode.returnKey))
        #expect(ShortcutBindings.defaultShortcut(for: .polish, pushToTalk: Self.rightControl) == .fnP)
        // A key that types can't be held for these: as before.
        let keypadEnter = Shortcut(modifiers: [], keyCode: KeyCode.keypadEnter)
        #expect(ShortcutBindings.defaultShortcut(for: .handsFree, pushToTalk: keypadEnter) == .fnSpace)
        #expect(ShortcutBindings.defaultShortcut(for: .send, pushToTalk: keypadEnter) == .fnReturn)

        var bindings = ShortcutBindings.defaults
        bindings[.pushToTalk] = Self.f5
        #expect(bindings.defaultShortcut(for: .handsFree) == Self.f5Space, "the recorder's Reset")
        for action in ShortcutAction.allCases where action != .pushToTalk {
            let shortcut = try #require(bindings.defaultShortcut(for: action))
            var withIt = bindings
            withIt[action] = shortcut
            let validation = ShortcutValidator.validate(shortcut, for: action, bindings: withIt, system: Self.quiet)
            #expect(validation.errors.isEmpty && validation.warnings.isEmpty, "\(action)")
        }
    }

    /// Saved with F5 to talk before an action existed: the action comes on F5 too.
    @Test func newActionsComeOnTheSavedTalkKey() throws {
        let saved = #"{"pushToTalk":{"keyCode":96,"modifiers":[]},"polish":null}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(saved.utf8))
        #expect(decoded[.handsFree] == Self.f5Space)
        #expect(decoded[.send] == Self.onF5(KeyCode.returnKey))
        #expect(decoded[.polish] == nil, "unbound on purpose stays unbound")
    }

    private func validate(_ shortcut: Shortcut, for action: ShortcutAction, pushToTalk: Shortcut = HeldKeyShortcutTests.f5,
                          _ changes: [ShortcutAction: Shortcut] = [:]) -> ShortcutValidation {
        var bindings = ShortcutBindings.defaults
        bindings[.pushToTalk] = pushToTalk
        for (action, shortcut) in changes { bindings[action] = shortcut }
        return ShortcutValidator.validate(shortcut, for: action, bindings: bindings, system: Self.quiet)
    }

    @Test func onlyPushToTalkCanBeHeldFirst() {
        let clean = validate(Self.f5Space, for: .handsFree)
        #expect(clean.errors.isEmpty && clean.warnings.isEmpty, "Space off F5 doesn't fire while you type")
        #expect(validate(Self.f5Space, for: .handsFree, pushToTalk: .fn).errors
                == ["Only push to talk (fn) can be the key you hold first."])
        let f6Space = Shortcut(heldKeyCode: UInt16(kVK_F6), modifiers: [], keyCode: KeyCode.space)
        #expect(validate(f6Space, for: .polish).errors == ["Only push to talk (F5) can be the key you hold first."])
        #expect(validate(Self.f5Space, for: .pushToTalk).errors
                == ["Push to talk is one key or combination, not one key held and then another."])
    }

    /// The keys used while dictating are live in hands-free, when your hands are free to type, and Polish, Send
    /// and Instruct also while a dictation is on its way: a key that types on its own (I, ⇧I, ⌥I, Tab) is refused for
    /// them, and one saved by an older build goes back to its default at load. fn I, ⌃I, ⌘I and I off a held talk key
    /// are fine.
    @Test func theThreeNeedMoreThanATypingKey() throws {
        let i = Shortcut(modifiers: [], keyCode: KeyCode.ansiI)
        #expect(i.typesText && Shortcut(modifiers: [.init(.shift)], keyCode: KeyCode.ansiI).typesText)
        #expect(!Shortcut.fnI.typesText && !Self.onF5(KeyCode.ansiI).typesText && !Self.f5.typesText)
        let refused = validate(i, for: .write, pushToTalk: .fn)
        #expect(refused.errors == ["Instruct needs fn, ⌃ or ⌘ with it, or the talk key held first: on its own, "
                                   + "I would stop typing while you dictate hands-free or a dictation is on its way."])
        #expect(validate(.fnI, for: .write, pushToTalk: .fn).errors.isEmpty)
        #expect(validate(Shortcut(modifiers: [.init(.control)], keyCode: KeyCode.ansiI), for: .write,
                         pushToTalk: .fn).errors.isEmpty)
        // Switch model is live only while you record, but in hands-free you type: a bare Tab is refused too.
        let tab = Shortcut(modifiers: [], keyCode: KeyCode.tab)
        #expect(validate(tab, for: .switchModel, pushToTalk: .fn).errors
                == ["Switch model needs fn, ⌃ or ⌘ with it, or the talk key held first: on its own, "
                    + "⇥ would stop typing while you dictate hands-free."])
        #expect(validate(Shortcut(modifiers: [], keyCode: KeyCode.ansiD), for: .addToDictionary, pushToTalk: .fn)
                .errors.count == 1)
        #expect(validate(.fnTab, for: .switchModel, pushToTalk: .fn).errors.isEmpty)

        let saved = #"{"pushToTalk":{"modifiers":[{"modifier":"function","side":"either"}]},"#
            + #""write":{"keyCode":34,"modifiers":[]},"polish":{"keyCode":35,"modifiers":[]},"#
            + #""send":{"keyCode":36,"modifiers":[{"modifier":"control","side":"either"}]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(saved.utf8))
        #expect(decoded[.write] == .fnI && decoded[.polish] == .fnP, "bare I and P go back to fn I and fn P")
        #expect(decoded[.send] == Shortcut(modifiers: [.init(.control)], keyCode: KeyCode.returnKey), "⌃↩ stays")

        // The bare Tab an older build let Switch model have goes back to fn Tab.
        let bareTab = #"{"pushToTalk":{"modifiers":[{"modifier":"function","side":"either"}]},"#
            + #""switchModel":{"keyCode":48,"modifiers":[]},"addToDictionary":{"keyCode":2,"modifiers":[]}}"#
        let reset = try JSONDecoder().decode(ShortcutBindings.self, from: Data(bareTab.utf8))
        #expect(reset[.switchModel] == .fnTab && reset[.addToDictionary] == .fnD)
    }

    @Test func chordsClash() {
        let twice = validate(Self.f5Space, for: .polish, [.handsFree: Self.f5Space])
        #expect(twice.conflict == .handsFree && twice.errors == ["Already used for hands-free."])
        let bareSpace = validate(Shortcut(modifiers: [], keyCode: KeyCode.space), for: .send, [.handsFree: Self.f5Space])
        #expect(bareSpace.conflict == nil && bareSpace.errors.count == 1, "a key that types is refused first")
        let bareSpaceForPaste = validate(Shortcut(modifiers: [], keyCode: KeyCode.space), for: .pasteLast,
                                         [.handsFree: Self.f5Space])
        #expect(bareSpaceForPaste.conflict == .handsFree, "Space would go off with F5 held too")
        #expect(validate(Self.onF5(KeyCode.ansiP), for: .polish, [.handsFree: Self.f5Space]).errors.isEmpty)
        // Swap is offered for a duplicate, as for any other shortcut.
        var bindings = ShortcutBindings.defaults
        bindings[.pushToTalk] = Self.f5
        bindings[.handsFree] = Self.f5Space
        bindings[.polish] = Self.onF5(KeyCode.ansiP)
        #expect(ShortcutEdit.evaluate(Self.f5Space, for: .polish, bindings: bindings, swapAllowed: true, system: Self.quiet)
                == .offerSwap(.handsFree))
    }

    // MARK: Push to talk changes on the Shortcuts page

    private func record(_ shortcut: Shortcut, for action: ShortcutAction = .pushToTalk,
                        in bindings: ShortcutBindings = .defaults, writable: Bool = true)
        -> (saved: Bool, bindings: ShortcutBindings, message: RecorderMessage?) {
        RecorderMessage.recording(shortcut, for: action, in: bindings, settingsWritable: writable, system: Self.quiet)
    }

    /// fn to F5: hands-free and the keys used while dictating go along (fn P → F5 P), paste last stays, and the line
    /// under push to talk says so.
    @Test func fnToF5TakesTheOthersAlong() {
        let recorded = record(Self.f5)
        #expect(recorded.saved)
        let after = recorded.bindings
        #expect(after[.pushToTalk] == Self.f5)
        #expect(after[.handsFree] == Self.f5Space)
        #expect(after[.switchModel] == Self.onF5(KeyCode.tab))
        #expect(after[.polish] == Self.onF5(KeyCode.ansiP) && after[.write] == Self.onF5(KeyCode.ansiI))
        #expect(after[.send] == Self.onF5(KeyCode.returnKey) && after[.addToDictionary] == Self.onF5(KeyCode.ansiD))
        #expect(after[.pasteLast] == .commandFnV, "paste last off F5 would start a dictation first")
        guard case .moved(let old, let talkKey, let previous, let warning)? = recorded.message else {
            Issue.record("expected the moved line, got \(String(describing: recorded.message))")
            return
        }
        #expect(old == .fn && talkKey == Self.f5 && warning == nil)
        #expect(previous[.handsFree] == .fnSpace && previous[.polish] == .fnP && previous.count == 7)
        #expect(RecorderMessage.movedLine(to: talkKey, actions: previous.keys)
                == "Also on F5 now: hands-free, switch model, polish, instruct, send, add to dictionary "
                    + "and read aloud.")

        // Move Back puts them on fn again; push to talk stays F5.
        var back = after
        back.restore(previous, movedOnto: talkKey)
        var expected = ShortcutBindings.defaults
        expected[.pushToTalk] = Self.f5
        #expect(back == expected)

        // And back to fn: they come along again.
        #expect(record(.fn, in: after).bindings == .defaults)

        // fn P given to paste last meanwhile: Move Back leaves Polish on F5 P instead of a second fn P.
        var taken = after
        taken[.pasteLast] = .fnP
        taken.restore(previous, movedOnto: talkKey)
        #expect(taken[.polish] == Self.onF5(KeyCode.ansiP) && taken[.pasteLast] == .fnP)
        #expect(taken[.handsFree] == .fnSpace)
    }

    /// An action that moves with push to talk and isn't in the line would move without a word.
    @Test func theMovedLineCanNameEveryActionThatMoves() {
        #expect(Set(RecorderMessage.pageOrder) == Set(ShortcutBindings.keysOnTalkKey.keys))
    }

    /// The user's own case: push to talk was Right ⌃, with ⌃P, ⌃↩ and ⌃D pressed off it (and ⌃T for
    /// Translate, since removed: it's ignored). Set to F5, those go to F5 P, F5 ↩ and F5 D. Hands-free (⌥Space), Switch
    /// model (Right ⌃ ⌘, no key) and paste last (⌃V) stay.
    @Test func rightControlToF5MovesTheUsersControlKeys() throws {
        var before = try JSONDecoder().decode(ShortcutBindings.self, from: Data(Self.usersBindings.utf8))
        before[.pushToTalk] = Self.rightControl
        let recorded = record(Self.f5, in: before)
        let after = recorded.bindings
        #expect(after[.polish] == Self.onF5(KeyCode.ansiP))
        #expect(after[.send] == Self.onF5(KeyCode.returnKey) && after[.addToDictionary] == Self.onF5(KeyCode.ansiD))
        #expect(after[.handsFree] == before[.handsFree])
        #expect(after[.switchModel] == before[.switchModel])
        #expect(after[.pasteLast] == Self.control(KeyCode.ansiV))
        if case .moved(_, _, let previous, _)? = recorded.message {
            #expect(RecorderMessage.movedLine(to: Self.f5, actions: previous.keys)
                    == "Also on F5 now: polish, send and add to dictionary.")
        } else {
            Issue.record("expected the moved line")
        }
    }

    /// One that would clash where it lands, or get in the way there, stays where it was.
    @Test func aMoveThatWouldClashOrGetInTheWayStays() {
        var taken = ShortcutBindings.defaults
        taken[.pasteLast] = Self.onF5(KeyCode.ansiP)
        let clash = record(Self.f5, in: taken).bindings
        #expect(clash[.polish] == .fnP, "F5 P is paste last's")
        #expect(clash[.write] == Self.onF5(KeyCode.ansiI))

        // Right ⌥ to talk: ⌥Space would fire while you type, so hands-free stays fn Space; ⌥P, ⌥D and ⌥Tab type, and
        // they'd be taken while you type in hands-free: they stay fn P, fn D and fn Tab.
        let option = record(.rightOption).bindings
        #expect(option[.handsFree] == .fnSpace)
        #expect(option[.polish] == .fnP)
        #expect(option[.addToDictionary] == .fnD)
        #expect(option[.switchModel] == .fnTab)
    }

    /// Off F5 to a talk key nothing can be pressed off as F5 Space was (Right ⌥), the F5 chords can never go off: each
    /// goes back to its default (fn Space, fn Tab…), and Move Back doesn't bring a dead one back.
    @Test func leavingF5TakesItsChordsBackToTheirDefaults() {
        let onF5 = record(Self.f5).bindings
        #expect(onF5[.handsFree] == Self.f5Space)
        let recorded = record(.rightOption, in: onF5)
        let after = recorded.bindings
        #expect(after[.handsFree] == .fnSpace && after[.switchModel] == .fnTab && after[.polish] == .fnP)
        #expect(after[.write] == .fnI && after[.addToDictionary] == .fnD && after[.send] == .fnReturn)
        #expect(!after.bindings.values.contains { $0.heldKeyCode != nil })
        var back = after
        back.restore([.handsFree: Self.f5Space], movedOnto: .rightOption)
        #expect(back[.handsFree] == .fnSpace)

        // Saved that way by this build before the fix: loading repairs it.
        var dead = onF5
        dead[.pushToTalk] = .fn
        let reloaded = try? JSONDecoder().decode(ShortcutBindings.self, from: JSONEncoder().encode(dead))
        #expect(reloaded == .defaults)
    }

    /// v0.4.0 kept fn F13 apart from F13; an F-key is itself now, so hands-free on fn F13 next to push to talk on
    /// F13 would be the same key: hands-free goes back to its default, and F13 stays push to talk.
    @Test func aBindingThatBecameTheSameKeyAsPushToTalkGoesBack() throws {
        let saved = #"{"pushToTalk":{"keyCode":105,"modifiers":[]},"#
            + #""handsFree":{"keyCode":105,"modifiers":[{"modifier":"function","side":"either"}]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(saved.utf8))
        #expect(decoded[.pushToTalk] == .f13)
        #expect(decoded[.handsFree] != .f13)
        #expect(decoded[.handsFree].map { decoded.conflict(for: $0, excluding: .handsFree) == nil } ?? true)
    }

    /// A lone ⇧, or ⌘ / ⌥ / ⌃ on the left, is pressed all the time while typing: refused for the keys used while
    /// dictating, and reset at load. Right ⌘ alone is fine. Send next to Right ⌥ is fn ↩: ⌥↩ types.
    @Test func typingModifiersAndSendNextToRightOption() throws {
        let shift = Shortcut(modifiers: [.init(.shift)])
        #expect(shift.isTypingModifier && Shortcut(modifiers: [.init(.command)]).isTypingModifier)
        #expect(!Shortcut.rightCommand.isTypingModifier && !Shortcut.fn.isTypingModifier)
        #expect(validate(shift, for: .switchModel, pushToTalk: .fn).errors.count == 1)
        #expect(validate(shift, for: .polish, pushToTalk: .fn).errors.count == 1)
        #expect(validate(.rightCommand, for: .switchModel, pushToTalk: .fn).errors.isEmpty)

        let saved = #"{"pushToTalk":{"modifiers":[{"modifier":"option","side":"right"}]},"#
            + #""switchModel":{"modifiers":[{"modifier":"shift","side":"either"}]}}"#
        let decoded = try JSONDecoder().decode(ShortcutBindings.self, from: Data(saved.utf8))
        #expect(decoded[.switchModel] == .fnTab, "⇧ alone goes back to fn Tab")
        #expect(decoded[.send] == .fnReturn, "Send next to Right ⌥ is fn ↩, not ⌥↩")
        #expect(ShortcutBindings.sendShortcut(after: Shortcut(modifiers: [.init(.control, .right)]))
                == Shortcut(modifiers: [.init(.control)], keyCode: KeyCode.returnKey), "⌃↩ for Right ⌃ stays")
    }

    /// Nothing moves when the new talk key can't carry them (⌃⌥D), when nothing was on the old one, when another
    /// action is recorded, or when the other bindings can't be written.
    @Test func whenNothingMoves() {
        let controlOptionD = Shortcut(modifiers: [.init(.control), .init(.option)], keyCode: KeyCode.ansiD)
        var free = ShortcutBindings.defaults
        free[.addToDictionary] = nil
        let combo = record(controlOptionD, in: free)
        #expect(combo.saved && combo.message == nil && combo.bindings[.polish] == .fnP)

        let polish = record(Shortcut(modifiers: [.init(.control)], keyCode: KeyCode.ansiP), for: .polish)
        #expect(polish.bindings[.handsFree] == .fnSpace && polish.message == nil)

        let unwritable = record(Self.f5, writable: false)
        #expect(unwritable.saved && unwritable.bindings[.handsFree] == .fnSpace && unwritable.message == nil)
    }
}

// MARK: - Shortcut policy

private func combo(_ key: Int, _ modifiers: Shortcut.Modifier...) -> Shortcut {
    Shortcut(modifiers: modifiers.map { .init($0) }, keyCode: UInt16(key))
}

private func chord(_ keys: Shortcut.ModifierKey...) -> Shortcut {
    Shortcut(modifiers: keys)
}

/// Any shortcut can be bound. Errors are only an empty shortcut and a clash with another action; everything
/// else that used to be refused is a warning, and macOS shortcuts warn only while they are on.
@Suite struct ShortcutPolicyTests {
    enum Expected: Equatable, Sendable {
        case clean
        /// Saved; the first (shown) warning is of this kind.
        case warning(ShortcutWarning.Kind)
        case error
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var shortcut: Shortcut
        var action: ShortcutAction
        var system: SystemKeyboardState = ShortcutPolicyTests.quiet
        var bindings: ShortcutBindings = .defaults
        var expected: Expected

        var testDescription: String { name }
    }

    /// Every macOS shortcut off, 🌐 does nothing, F-keys are media keys.
    static let quiet = SystemKeyboardState(hotKeys: [], fnUsage: .doNothing)

    /// A Mac nobody has customized: every default macOS shortcut on.
    static func stock(fnUsage: FnKeyAdvisor.Usage? = nil) -> SystemKeyboardState {
        SystemKeyboardState(hotKeys: SystemSymbolicHotKeys.active(in: nil), fnUsage: fnUsage)
    }

    static let controlOptionPTT = {
        var bindings = ShortcutBindings.defaults
        bindings[.pushToTalk] = chord(.init(.control), .init(.option))
        return bindings
    }()

    static let cases: [Case] = [
        // Errors: can't work at all.
        Case(name: "nothing pressed", shortcut: Shortcut(modifiers: []), action: .pushToTalk, expected: .error),
        Case(name: "duplicate of hands-free", shortcut: .fnSpace, action: .pasteLast, expected: .error),
        Case(name: "Right ⌃ fires on the way to a ⌃⌥ push to talk", shortcut: chord(.init(.control, .right)),
             action: .handsFree, bindings: controlOptionPTT, expected: .error),

        // macOS shortcuts Keyboard Settings can turn off: a warning only while on.
        Case(name: "⌃Space, input sources on", shortcut: combo(kVK_Space, .control), action: .handsFree,
             system: stock(), expected: .warning(.systemShortcut)),
        Case(name: "⌃Space, input sources off", shortcut: combo(kVK_Space, .control), action: .handsFree, expected: .clean),
        Case(name: "⌘Space, Spotlight on", shortcut: combo(kVK_Space, .command), action: .pushToTalk,
             system: stock(), expected: .warning(.systemShortcut)),
        Case(name: "⌘Space, Spotlight off", shortcut: combo(kVK_Space, .command), action: .pushToTalk, expected: .clean),
        Case(name: "⌃⌥Space, on", shortcut: combo(kVK_Space, .control, .option), action: .handsFree,
             system: stock(), expected: .warning(.systemShortcut)),
        Case(name: "⇧⌘4, on", shortcut: combo(kVK_ANSI_4, .shift, .command), action: .pasteLast,
             system: stock(), expected: .warning(.systemShortcut)),
        Case(name: "⇧⌘4, off", shortcut: combo(kVK_ANSI_4, .shift, .command), action: .pasteLast, expected: .clean),
        Case(name: "⌃← (Spaces), on", shortcut: combo(kVK_LeftArrow, .control), action: .pasteLast,
             system: stock(), expected: .warning(.systemShortcut)),
        Case(name: "⌃← (Spaces), off", shortcut: combo(kVK_LeftArrow, .control), action: .pasteLast, expected: .clean),
        Case(name: "F11 (Show Desktop), on", shortcut: combo(kVK_F11), action: .pushToTalk,
             system: stock(), expected: .warning(.systemShortcut)),

        // Combinations nothing can turn off: always a light warning.
        Case(name: "⌘Tab", shortcut: combo(kVK_Tab, .command), action: .handsFree, expected: .warning(.systemShortcut)),
        Case(name: "⌃⌘Space", shortcut: combo(kVK_Space, .control, .command), action: .handsFree,
             expected: .warning(.systemShortcut)),
        Case(name: "⌥⌘Esc", shortcut: combo(kVK_Escape, .option, .command), action: .handsFree,
             expected: .warning(.systemShortcut)),
        Case(name: "⌘Q", shortcut: combo(kVK_ANSI_Q, .command), action: .pasteLast, expected: .warning(.systemShortcut)),
        Case(name: "⌘V", shortcut: combo(kVK_ANSI_V, .command), action: .pasteLast, expected: .warning(.systemShortcut)),
        Case(name: "⌘K (any ⌘ letter)", shortcut: combo(kVK_ANSI_K, .command), action: .pasteLast,
             expected: .warning(.systemShortcut)),
        Case(name: "fn E (Globe letter)", shortcut: combo(kVK_ANSI_E, .function), action: .pasteLast,
             expected: .warning(.systemShortcut)),

        // Keys that type.
        Case(name: "plain V", shortcut: combo(kVK_ANSI_V), action: .pasteLast, expected: .warning(.typing)),
        Case(name: "plain Space", shortcut: combo(kVK_Space), action: .handsFree, expected: .warning(.typing)),
        Case(name: "⇧V", shortcut: combo(kVK_ANSI_V, .shift), action: .pasteLast, expected: .warning(.typing)),
        Case(name: "⌥V", shortcut: combo(kVK_ANSI_V, .option), action: .pasteLast, expected: .warning(.typing)),
        Case(name: "⇧ alone", shortcut: chord(.init(.shift)), action: .pushToTalk, expected: .warning(.typing)),
        Case(name: "Right ⇧ alone", shortcut: chord(.init(.shift, .right)), action: .pushToTalk,
             expected: .warning(.typing)),

        // Esc.
        Case(name: "Esc for push to talk", shortcut: .escape, action: .pushToTalk, expected: .warning(.escape)),

        // F-keys.
        // An F-key is just a key: no word about media keys (Karabiner or the Keyboard setting may make it F5 anyway),
        // and fn F5 is F5.
        Case(name: "F5", shortcut: combo(kVK_F5), action: .pushToTalk, expected: .clean),
        Case(name: "fn F5", shortcut: combo(kVK_F5, .function), action: .pushToTalk, expected: .clean),
        Case(name: "F13", shortcut: .f13, action: .pushToTalk, expected: .clean),

        // Lone modifiers.
        Case(name: "⌥ alone", shortcut: chord(.init(.option)), action: .pushToTalk, expected: .warning(.loneModifier)),
        Case(name: "Left ⌘ alone", shortcut: chord(.init(.command, .left)), action: .pushToTalk,
             expected: .warning(.loneModifier)),
        Case(name: "⌃ alone", shortcut: chord(.init(.control)), action: .pushToTalk, expected: .warning(.loneModifier)),
        Case(name: "Right ⌥ alone", shortcut: .rightOption, action: .pushToTalk, expected: .clean),
        Case(name: "⌃⌥ chord", shortcut: chord(.init(.control), .init(.option)), action: .pushToTalk, expected: .clean),

        // The 🌐 key on its own.
        Case(name: "fn, 🌐 switches input sources", shortcut: .fn, action: .pushToTalk,
             system: SystemKeyboardState(hotKeys: [], fnUsage: .changeInputSource),
             expected: .warning(.globeKey)),
        Case(name: "fn, 🌐 never set", shortcut: .fn, action: .pushToTalk,
             system: SystemKeyboardState(hotKeys: [], fnUsage: nil),
             expected: .warning(.globeKey)),
        Case(name: "fn, 🌐 does nothing", shortcut: .fn, action: .pushToTalk, expected: .clean),
        Case(name: "fn Space, 🌐 switches input sources", shortcut: .fnSpace, action: .handsFree,
             system: SystemKeyboardState(hotKeys: [], fnUsage: .changeInputSource),
             expected: .clean),
    ]

    @Test(arguments: cases)
    func policy(_ c: Case) {
        let validation = ShortcutValidator.validate(c.shortcut, for: c.action, bindings: c.bindings, system: c.system)
        switch c.expected {
        case .clean:
            #expect(validation.errors.isEmpty)
            #expect(validation.warnings.isEmpty, "\(validation.warnings.map(\.text))")
        case .warning(let kind):
            #expect(validation.errors.isEmpty, "\(validation.errors)")
            #expect(validation.warnings.first?.kind == kind, "\(validation.warnings.map(\.text))")
        case .error:
            #expect(!validation.errors.isEmpty)
        }
    }

    /// A warning never stops the recorder from saving.
    @Test(arguments: cases.filter { if case .warning = $0.expected { true } else { false } })
    func warningsAreSaved(_ c: Case) {
        // Recording what is already bound changes nothing, so start from an unbound action.
        var bindings = c.bindings
        if bindings[c.action] == c.shortcut { bindings[c.action] = nil }
        let outcome = ShortcutEdit.evaluate(c.shortcut, for: c.action, bindings: bindings, swapAllowed: true,
                                            system: c.system)
        guard case .apply(let warning?) = outcome else {
            Issue.record("expected a save with a warning, got \(outcome)")
            return
        }
        #expect(!warning.text.isEmpty)
    }

    @Test func copyIsShortAndNamesTheCombination() {
        let stock = Self.stock()
        let inputSources = ShortcutValidator.validate(combo(kVK_Space, .control, .option), for: .handsFree, system: stock)
        #expect(inputSources.warnings.first?.text == "macOS also uses ⌃⌥Space for input sources.")
        #expect(inputSources.warnings.first?.detail?.contains("Keyboard Settings") == true)
        let typing = ShortcutValidator.validate(combo(kVK_ANSI_V), for: .pasteLast, system: Self.quiet)
        #expect(typing.warnings.first?.text == "This will fire while you type.")
        #expect(typing.warnings.first?.detail == "Apps won’t get V while it’s bound here.")
        let quit = ShortcutValidator.validate(combo(kVK_ANSI_Q, .command), for: .pasteLast, system: Self.quiet)
        #expect(quit.warnings.first?.text == "Apps use ⌘Q for Quit.")
        let tab = ShortcutValidator.validate(combo(kVK_Tab, .command), for: .handsFree, system: Self.quiet)
        #expect(tab.warnings.first?.text == "macOS also uses ⌘⇥ for the app switcher.")
        #expect(tab.warnings.first?.detail == nil)
    }
}

// MARK: - Keyboard Settings › Keyboard Shortcuts

@Suite struct SystemSymbolicHotKeysTests {
    private static func entry(_ enabled: Any, _ parameters: [Int]? = nil) -> [String: Any] {
        var entry: [String: Any] = ["enabled": enabled]
        if let parameters { entry["value"] = ["parameters": parameters, "type": "standard"] }
        return entry
    }

    /// This Mac as probed: Spotlight (64) off, "select previous input source" (60) moved to ⌘Space and off,
    /// "select next source" (61) on, screenshots rearranged, Spaces (79) on with no value, 164 unset.
    private static var probed: [String: Any] {
        [
            "28": entry(true, [52, 21, 655360]),     // ⌥⇧4
            "29": entry(true, [52, 21, 1179648]),    // ⇧⌘4
            "30": entry(true, [51, 20, 655360]),     // ⌥⇧3
            "31": entry(true, [51, 20, 1179648]),    // ⇧⌘3
            "60": entry(false, [32, 49, 1048576]),   // ⌘Space, off
            "61": entry(true, [32, 49, 786432]),     // ⌃⌥Space
            "64": entry(false, [32, 49, 1048576]),   // ⌘Space, off
            "65": entry(false, [32, 49, 1572864]),   // ⌥⌘Space, off
            "79": entry(true),
            "164": entry(true, [65535, 65535, 0]),
            "184": entry(false, [53, 23, 1179648]),  // ⇧⌘5, off
        ]
    }

    private func hit(_ s: Shortcut, in preferences: [String: Any]?) -> SystemSymbolicHotKeys.HotKey? {
        SystemSymbolicHotKeys.active(in: preferences).first { $0.matches(s) }
    }

    @Test func switchedOffShortcutsDontWarn() {
        #expect(hit(combo(kVK_Space, .control), in: Self.probed) == nil)
        #expect(hit(combo(kVK_Space, .command), in: Self.probed) == nil)
        #expect(hit(combo(kVK_Space, .option, .command), in: Self.probed) == nil)
        #expect(hit(combo(kVK_ANSI_5, .shift, .command), in: Self.probed) == nil)
        let system = SystemKeyboardState(hotKeys: SystemSymbolicHotKeys.active(in: Self.probed), fnUsage: .doNothing)
        #expect(ShortcutValidator.validate(combo(kVK_Space, .control), for: .handsFree, system: system).warnings.isEmpty)
        #expect(ShortcutValidator.validate(combo(kVK_Space, .command), for: .pushToTalk, system: system).warnings.isEmpty)
    }

    @Test func switchedOnShortcutsWarnWithTheirPurpose() {
        let next = hit(combo(kVK_Space, .control, .option), in: Self.probed)
        #expect(next?.id == 61)
        #expect(next?.purpose == "input sources")
    }

    @Test func remappedShortcutsWarnOnTheirNewCombination() {
        #expect(hit(combo(kVK_ANSI_4, .option, .shift), in: Self.probed)?.id == 28)
        #expect(hit(combo(kVK_ANSI_4, .shift, .command), in: Self.probed)?.purpose == "screenshots")
        // ⌃⇧⌘4 is 31's default, but 31 now lives on ⇧⌘3.
        #expect(hit(combo(kVK_ANSI_4, .control, .shift, .command), in: Self.probed) == nil)
        // An input-source shortcut moved to ⌘Space and left on.
        let moved: [String: Any] = ["60": Self.entry(true, [32, 49, 1048576]), "64": Self.entry(false)]
        #expect(hit(combo(kVK_Space, .command), in: moved)?.purpose == "input sources")
        #expect(hit(combo(kVK_Space, .control), in: moved) == nil)
    }

    @Test func onWithoutAValueOrNotListedMeansTheMacOSDefault() {
        // 79 is listed as on without parameters: ⌃← (arrows carry the function bit).
        #expect(hit(combo(kVK_LeftArrow, .control), in: Self.probed)?.id == 79)
        // 32 isn't listed at all: Mission Control keeps ⌃↑.
        #expect(hit(combo(kVK_UpArrow, .control), in: Self.probed)?.id == 32)
        // Unreadable preferences: every default is on.
        #expect(SystemSymbolicHotKeys.active(in: nil) == SystemSymbolicHotKeys.defaults)
    }

    @Test func unsetEntriesAndNumericFlagsAreHandled() {
        #expect(!SystemSymbolicHotKeys.active(in: Self.probed).contains { $0.id == 164 })
        let numeric: [String: Any] = ["61": Self.entry(NSNumber(value: 0)), "60": Self.entry(NSNumber(value: 1))]
        #expect(hit(combo(kVK_Space, .control, .option), in: numeric) == nil)
        #expect(hit(combo(kVK_Space, .control), in: numeric)?.id == 60)
    }

    @Test func fnCombinationsNeedTheFunctionBit() {
        let custom: [String: Any] = ["300": Self.entry(true, [101, 14, 8388608])]   // fn E
        #expect(hit(combo(kVK_ANSI_E, .function), in: custom)?.id == 300)
        #expect(hit(combo(kVK_ANSI_E), in: custom) == nil)
        #expect(hit(combo(kVK_ANSI_E, .function), in: custom)?.purpose == nil)
    }
}

// MARK: - Errors and notices

@Suite struct NoticeCopyTests {
    static let allErrors: [AppError] = [
        .microphonePermissionDenied, .noMicrophone, .microphoneNotResponding("AVAudioEngine start failed"),
        .microphoneDisconnected, .microphoneSilent, .accessibilityMissing,
        .modelNotDownloaded(.gigaam), .modelDownloading(.gigaam, 0.64), .modelPreparing(.gigaam),
        .modelLoadFailed(.gigaam, "Corrupt weights"), .downloadFailed(.gigaam, "Connection lost"),
        .modelNotPublished(.gigaam, file: "gigaam-v3-ctc.zip"),
        .notEnoughDisk(needed: 2_000_000_000, available: 1_200_000_000),
        .openRouterMissingKey, .openRouterInvalidKey("No auth credentials found"),
        .openRouterNoCredits("Insufficient credits"), .openRouterRateLimited(retryAfter: 4),
        .openRouterRateLimited(retryAfter: nil), .openRouterNoRoute("No endpoints found"),
        .openRouterProviderUnavailable("Provider returned error"), .openRouterRefused("Content blocked by the provider"),
        .openRouterBadRequest("Invalid audio format"), .openRouterServer("Internal server error"),
        .timeout(.geminiFlash), .timeout(.gigaam), .offline, .noSpeech,
        .engineFailed(.gigaam, "CoreML error"), .recordingTooLarge,
        .openRouterKeyUnreadable, .openRouterKeyLimit("Key limit exceeded"),
        .openRouterTruncated("So the plan is so the plan is so the plan is"), .openRouterTruncated(""),
    ]

    static let fallbacks: [EngineID?] = [nil, .gigaam, .geminiFlash]

    @Test(arguments: allErrors)
    func copyIsPoliteAndCompact(_ error: AppError) {
        for recordingID in [nil, UUID()] as [UUID?] {
            for fallback in Self.fallbacks {
                let notice = error.notice(recordingID: recordingID, fallbackEngine: fallback)
                let texts = [notice.title, notice.body ?? ""] + notice.actions.map(\.title)
                #expect(texts.allSatisfy { !$0.contains("!") }, "\(error) has an exclamation mark")
                #expect(texts.allSatisfy { !$0.contains("transcribe-thing") }, "\(error): use Brand.name so the name never wraps at its hyphen")
                #expect(notice.actions.count <= 2)
                #expect(notice.actions.filter(\.isPrimary).count == (notice.actions.isEmpty ? 0 : 1))
                #expect(notice.actions.first?.isPrimary ?? true)
                #expect(!notice.title.isEmpty && !notice.title.hasSuffix("."))
                // Sentence case, except that the brand is always written lowercase, even first.
                #expect(notice.title.first?.isUppercase == true || notice.title.hasPrefix("\(Brand.name) "))
                #expect(notice.recordingID == recordingID)
                #expect(notice.dedupeKey.hasPrefix("error."))

                for action in notice.actions {
                    switch action.kind {
                    case .retry:
                        #expect(recordingID != nil, "\(error): Retry without retained audio")
                    case .retryWith(let engine):
                        // Only beside Retry, where the same model would likely fail again (Gemini's refusal).
                        if case .openRouterRefused = error {
                            #expect(recordingID != nil && fallback == engine)
                        } else {
                            Issue.record("\(error): a failure's Retry is always the same model")
                        }
                    case .selectEngine(let engine):
                        #expect(recordingID == nil && fallback == engine)
                    default:
                        break
                    }
                }
                if notice.actions.contains(where: { if case .retry = $0.kind { true } else { false } }) {
                    #expect(notice.body?.contains("Your recording is saved.") == true)
                }
            }
        }
    }

    @Test(arguments: allErrors)
    @MainActor func symbolsExist(_ error: AppError) {
        let symbol = error.notice(recordingID: nil, fallbackEngine: nil).symbol
        #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "Missing SF Symbol \(symbol)")
    }

    /// Retry is the same model, never another one ("Retry with GigaAM v3"): that's the user's call, from History.
    @Test func aCloudFailureOffersRetryWithTheSameModel() {
        let notice = AppError.timeout(.geminiFlash).notice(recordingID: UUID(), fallbackEngine: .gigaam)
        #expect(notice.actions.map(\.title) == ["Retry"])
        #expect(notice.actions.map(\.kind) == [.retry])
        for error in [AppError.regionBlocked, .connectionBlocked, .offline] {
            #expect(error.notice(recordingID: UUID(), fallbackEngine: .gigaam).actions.map(\.kind) == [.retry],
                    "\(error.code)")
        }
        #expect(notice.style == .error)
        #expect(notice.sound == .error)
        #expect(notice.lifetime == .seconds(10))
    }

    /// Gemini's refusal would likely come again: beside Retry, the recording can go to GigaAM v3, once it's
    /// downloaded (the controller passes it as the fallback only then).
    @Test func aRefusalOffersGigaAMBesideRetry() {
        let refused = AppError.openRouterRefused("Gemini refused to complete this request")
        let notice = refused.notice(recordingID: UUID(), fallbackEngine: .gigaam, engine: .geminiFlash)
        #expect(notice.actions.map(\.title) == ["Retry", "Use GigaAM v3 Instead"])
        #expect(notice.actions.map(\.kind) == [.retry, .retryWith(.gigaam)])
        #expect(notice.actions.first?.isPrimary == true)
        #expect(refused.notice(recordingID: UUID(), fallbackEngine: nil).actions.map(\.kind) == [.retry],
                "no GigaAM on this Mac: Retry alone")
        #expect(refused.notice(recordingID: nil, fallbackEngine: .gigaam).actions.isEmpty, "nothing saved to send")
    }

    /// No speech is news, not a failure: the quiet info notice, nothing to retry.
    @Test func noSpeechIsAQuietInfoNotice() {
        let notice = AppError.noSpeech.notice(recordingID: nil, fallbackEngine: .geminiFlash, engine: .gigaam)
        #expect(notice.style == .info)
        #expect(notice.title == "No speech detected")
        #expect(notice.sound == nil)
        #expect(notice.lifetime == .seconds(4))
        #expect(notice.actions.isEmpty)
        #expect(!AppError.noSpeech.isRetryable)
    }

    /// Gemini's reasoning used every output token before any text: a real failure, retryable, never silence.
    @Test func runningOutOfTokensBeforeAnyTextIsAFailure() {
        let notice = AppError.openRouterTruncated("").notice(recordingID: UUID(), fallbackEngine: .gigaam)
        #expect(notice.title == "Gemini stopped before finishing")
        #expect(notice.body == "It ran out of room before writing any text. Your recording is saved.")
        #expect(notice.transcript == nil)
        #expect(notice.actions.map(\.kind) == [.retry])
        #expect(notice.sound == .alert)
    }

    @Test func truncatedTranscriptIsShownNotPasted() {
        let notice = AppError.openRouterTruncated("Let's move the review to").notice(recordingID: UUID(), fallbackEngine: nil)
        #expect(notice.transcript == "Let's move the review to")
        #expect(notice.actions.map(\.title) == ["Retry", "Copy"])
        #expect(notice.actions.last?.kind == .copyText("Let's move the review to"))
        #expect(AppError.openRouterTruncated("x").isRetryable)
    }

    @Test func keyLimitPointsAtTheKeysPage() {
        let notice = AppError.openRouterKeyLimit("limit").notice(recordingID: nil, fallbackEngine: .gigaam)
        #expect(notice.actions.map(\.kind) == [.openURL(OpenRouterLinks.keys), .selectEngine(.gigaam)])
    }

    @Test func keyProblemsLeadWithTheFix() {
        let invalid = AppError.openRouterInvalidKey("401").notice(recordingID: UUID(), fallbackEngine: .gigaam)
        #expect(invalid.actions.map(\.title) == ["Update Key", "Retry"])
        let missing = AppError.openRouterMissingKey.notice(recordingID: nil, fallbackEngine: .gigaam)
        #expect(missing.actions.map(\.kind) == [.openHub(.apiKeys), .selectEngine(.gigaam)])
    }

    @Test func noRetryWithoutAudioOrForUnusableRecordings() {
        let noAudio = AppError.engineFailed(.gigaam, "x").notice(recordingID: nil, fallbackEngine: .geminiFlash)
        #expect(!noAudio.actions.contains { $0.kind == .retry })
        let silent = AppError.microphoneSilent.notice(recordingID: UUID(), fallbackEngine: .gigaam)
        #expect(!silent.actions.contains { $0.kind == .retry })
        #expect(AppError.noSpeech.notice(recordingID: UUID(), fallbackEngine: .gigaam).actions.isEmpty)
    }

    @Test func missingModelOffersDownloadThenSwitch() {
        let withFallback = AppError.modelNotDownloaded(.gigaam).notice(recordingID: nil, fallbackEngine: .geminiFlash)
        #expect(withFallback.actions.map(\.title) == ["Download", "Use Gemini 3.8 Flash"])
        let alone = AppError.modelNotDownloaded(.gigaam).notice(recordingID: nil, fallbackEngine: nil)
        #expect(alone.actions.map(\.kind) == [.download(.gigaam), .openHub(.models)])
        #expect(alone.body == "Download it (about 409 MB) or pick another model.")
    }

    @Test func onlyTheLocalModelHelpsWhenTheKeyOrConnectionFails() {
        for error in [AppError.openRouterMissingKey, .openRouterKeyUnreadable, .openRouterInvalidKey("401"),
                      .openRouterNoCredits(""), .openRouterKeyLimit(""), .offline] {
            #expect(error.stopsEveryCloudModel, "\(error.code)")
        }
        for error in [AppError.openRouterRateLimited(retryAfter: nil), .openRouterNoRoute(""), .timeout(.geminiFlash),
                      .openRouterProviderUnavailable(""), .recordingTooLarge, .modelNotDownloaded(.gigaam)] {
            #expect(!error.stopsEveryCloudModel, "\(error.code)")
        }
    }

    @Test func micDisconnectKeepsTheAudioAndPointsAtTheMic() {
        let notice = AppError.microphoneDisconnected.notice(recordingID: UUID(), fallbackEngine: .geminiFlash)
        #expect(notice.actions.map(\.title) == ["Transcribe It", "Choose Mic"])
    }

    @Test func fallbackEqualToTheFailingEngineIsIgnored() {
        let notice = AppError.engineFailed(.gigaam, "x").notice(recordingID: nil, fallbackEngine: .gigaam)
        #expect(!notice.actions.contains { if case .selectEngine = $0.kind { true } else { false } })
    }

    @Test func criticalNoticesAreSticky() {
        #expect(AppError.microphonePermissionDenied.notice(recordingID: nil, fallbackEngine: nil).lifetime == .sticky)
    }

    @Test func errorDescriptionCombinesTitleAndBody() {
        #expect(AppError.offline.localizedDescription == "No connection. Couldn’t reach OpenRouter. Check your internet or VPN.")
    }
}

// MARK: - Sounds

@Suite @MainActor struct SoundFileTests {
    /// scripts/build-app.sh copies every Resources/Sounds/*.wav into the app: exactly one file per effect.
    @Test func theSoundsFolderHoldsOneFilePerEffect() throws {
        let folder = try #require(AppResources.developmentRoot).appendingPathComponent("Sounds", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".wav") }
        #expect(Set(files) == Set(SoundEffect.allCases.map { "\($0.fileName).\(SoundEffect.fileExtension)" }))
    }

    /// SoundPlayer ducks the mic for a cue's length before the players load; that length must be the file's.
    @Test(arguments: SoundEffect.allCases)
    func nominalDurationMatchesTheFile(_ effect: SoundEffect) throws {
        let url = try #require(AppResources.url(effect.fileName, ext: SoundEffect.fileExtension, subdirectory: "Sounds"))
        let file = try AVAudioFile(forReading: url)
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        let nominal = try #require(SoundPlayer.nominalDurations[effect])
        #expect(abs(seconds - nominal) < 0.002, "\(effect.rawValue).wav is \(seconds) s")
    }
}

// MARK: - Formatters

@Suite struct FormatterTests {
    @Test func bytes() {
        #expect(Fmt.bytes(632_321_326) == "632 MB")
        #expect(Fmt.bytes(629_700_000) == "630 MB")
        #expect(Fmt.bytes(48_500_000) == "48.5 MB")
        #expect(Fmt.bytes(1_234_567_890) == "1.2 GB")
        #expect(Fmt.bytes(2_000_000_000) == "2 GB")
        #expect(Fmt.bytes(12_000) == "12 KB")
        #expect(Fmt.bytes(999) == "999 bytes")
        #expect(Fmt.bytes(1) == "1 byte")
    }

    @Test func durations() {
        #expect(Fmt.duration(14) == "0:14")
        #expect(Fmt.duration(62.9) == "1:02")
        #expect(Fmt.duration(3723) == "1:02:03")
        #expect(Fmt.duration(-3) == "0:00")
    }

    @Test func eta() {
        #expect(Fmt.eta(4) == "a few seconds left")
        #expect(Fmt.eta(30) == "about 30 s left")
        #expect(Fmt.eta(64) == "about 1 min left")
        #expect(Fmt.eta(600) == "about 10 min left")
        #expect(Fmt.eta(4800) == "about 1 h 20 min left")
        #expect(Fmt.eta(7200) == "about 2 h left")
    }

    @Test func words() {
        #expect(Fmt.words(0) == "0 words")
        #expect(Fmt.words(1) == "1 word")
        #expect(Fmt.words(1234) == "1,234 words")
    }

    @Test func relativeDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 25, hour: 12)))
        func daysAgo(_ n: Int) -> Date { calendar.date(byAdding: .day, value: -n, to: now)! }
        #expect(Fmt.relativeDay(now.addingTimeInterval(-3600), now: now, calendar: calendar) == "Today")
        #expect(Fmt.relativeDay(daysAgo(1), now: now, calendar: calendar) == "Yesterday")
        #expect(Fmt.relativeDay(daysAgo(3), now: now, calendar: calendar) == "Tuesday")
        #expect(Fmt.relativeDay(daysAgo(13), now: now, calendar: calendar) == "Sep 12")
        let lastYear = try #require(calendar.date(from: DateComponents(year: 2025, month: 9, day: 12, hour: 9)))
        #expect(Fmt.relativeDay(lastYear, now: now, calendar: calendar) == "Sep 12, 2025")
    }

    @Test func money() {
        #expect(Fmt.usd(12.4) == "$12.40")
        #expect(Fmt.usd(0) == "$0.00")
        #expect(Fmt.usd(0.0031) == "$0.0031")
        #expect(Fmt.percent(0.428) == "42%")
    }
}

// MARK: - Settings and small models

@Suite @MainActor struct CoreModelTests {
    @Test func settingsPersistEveryPropertyOnSet() throws {
        // An absolute-path suite keeps the plist in the temporary folder instead of ~/Library/Preferences.
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.lineup == .default)
        #expect(settings.reasoningEfforts == .default && settings.callModel == .default)
        #expect(settings.pillMode == .whileDictating)
        #expect(settings.modelColors == .default)
        #expect(settings.shortcuts == .defaults)
        #expect(settings.handsFreeModel == nil, "hands-free stays on the main model unless asked")

        settings.reasoningEfforts[.geminiFlash] = .low
        settings.lineup.main = .gemini
        settings.lineup.move(.gemini, to: 0)
        settings.handsFreeModel = .gigaam
        settings.modelColors[.gemini] = .blue
        settings.modelColors[.gigaam] = .teal
        settings.switchHintShownCount = 2
        settings.pillMode = .always
        settings.microphoneUID = "usb-mic"
        #expect(settings.callMicrophoneUID == nil, "calls follow macOS, whatever dictation is on")
        settings.callMicrophoneUID = "airpods"
        settings.soundsEnabled = false
        settings.autoDeleteHistoryDays = 30
        settings.modelsAddingSpace = [.gemini]
        settings.modelsRemovingFinalPeriod = [.gigaam]
        var bindings = ShortcutBindings.defaults
        bindings[.pushToTalk] = .rightOption
        settings.shortcuts = bindings

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.reasoningEffort(for: .geminiFlash) == .low)
        #expect(reloaded.handsFreeModel == .gigaam)
        #expect(reloaded.lineup == settings.lineup)
        #expect(reloaded.lineup.order == [.gemini, .gigaam, .neon] && reloaded.lineup.main == .gemini)
        #expect(reloaded.lineup.cycle == [.gemini, .gigaam])
        #expect(reloaded.modelColors[.gemini] == .blue && reloaded.modelColors[.gigaam] == .teal)
        #expect(reloaded.switchHintShownCount == 2)
        #expect(reloaded.pillMode == .always)
        #expect(reloaded.microphoneUID == "usb-mic" && reloaded.callMicrophoneUID == "airpods")
        #expect(!reloaded.soundsEnabled)
        #expect(reloaded.autoDeleteHistoryDays == 30)
        #expect(reloaded.modelsAddingSpace == [.gemini])
        #expect(reloaded.modelsRemovingFinalPeriod == [.gigaam])
        #expect(reloaded.shortcuts[.pushToTalk] == .rightOption)

        settings.microphoneUID = nil
        #expect(AppSettings(defaults: defaults).microphoneUID == nil)
    }

    /// The removed capsule color (General › Pill color): a color left by an older build is dropped; color means the
    /// model now.
    @Test func theRemovedPillColorIsDropped() throws {
        try withSuite { defaults in
            defaults.set("sapphire", forKey: SettingsKey.pillColor.defaultsKey)
            #expect(AppSettings(defaults: defaults).modelColors == .default)
            #expect(defaults.object(forKey: "tt.pillColor") == nil)
            #expect(SettingsKey.pillColor.defaultsKey == "tt.pillColor")
        }
    }

    /// A stored value outlives builds: a color this build doesn't offer, a value of the wrong kind or an unknown model
    /// leaves the defaults. As with the lineup, a load stores what this build reads.
    @Test func storedModelColorsDecodeLeniently() throws {
        let json = #"{"gemini":"blue","cleanup":"chartreuse","whisper":"pink","parakeet":7}"#
        let decoded = try JSONDecoder().decode(ModelColors.self, from: Data(json.utf8))
        #expect(decoded[.gemini] == .blue && decoded.parakeet == .graphite, "the retired Parakeet's, of the wrong kind")
        #expect(try JSONDecoder().decode(ModelColors.self, from: Data("{}".utf8)) == .default)
        #expect(SettingsKey.modelColors.defaultsKey == "tt.modelColors")

        try withSuite { defaults in
            defaults.set(Data(json.utf8), forKey: SettingsKey.modelColors.defaultsKey)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.modelColors[.gemini] == .blue && settings.modelColors.parakeet == .graphite)
            let stored = defaults.data(forKey: SettingsKey.modelColors.defaultsKey).map { String(decoding: $0, as: UTF8.self) }
            #expect(stored == #"{"carbon":"blue","gemini":"blue","gigaam":"green","helium":"teal","hydrogen":"pink","neon":"orange","parakeet":"graphite"}"#,
                    "the removed clean-up's color goes")
            #expect(AppSettings(defaults: defaults).modelColors == settings.modelColors, "a reload changes nothing")
            // Not an object at all: the defaults.
            defaults.set(Data("[]".utf8), forKey: SettingsKey.modelColors.defaultsKey)
            #expect(AppSettings(defaults: defaults).modelColors == .default)
        }
    }

    @Test func modelColorsEncodeStably() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(ModelColors.default), as: UTF8.self)
        #expect(json == #"{"carbon":"blue","gemini":"violet","gigaam":"green","helium":"teal","hydrogen":"pink","neon":"orange","parakeet":"graphite"}"#)
        var colors = ModelColors.default
        colors[.gigaam] = .violet
        #expect(try JSONDecoder().decode(ModelColors.self, from: encoder.encode(colors)) == colors)
        #expect(colors[.gigaam] == colors[.gemini], "two may share one")
    }

    /// Bindings as a build before Send saved them: no "send" key at all.
    static func savedBeforeSend(_ bindings: ShortcutBindings) throws -> Data {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bindings))
        var object = try #require(json as? [String: Any])
        object["send"] = nil
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Polish moved from fn ↩ to fn P: a build that had it on fn ↩ moves it once; bound to fn ↩ again, it stays.
    @Test func polishMovesFromFnReturnToFnPOnce() throws {
        try withSuite { defaults in
            var old = ShortcutBindings.defaults
            old[.polish] = .fnReturn
            defaults.set(try Self.savedBeforeSend(old), forKey: "tt.shortcuts")
            let settings = AppSettings(defaults: defaults)
            #expect(settings.shortcuts[.polish] == .fnP)
            settings.shortcuts[.polish] = .fnReturn
            #expect(AppSettings(defaults: defaults).shortcuts[.polish] == .fnReturn, "chosen again, it stays")
        }
    }

    /// fn P taken by something else: Polish stays where it was.
    @Test func polishStaysOnFnReturnWhenFnPIsTaken() throws {
        try withSuite { defaults in
            var old = ShortcutBindings.defaults
            old[.polish] = .fnReturn
            old[.pasteLast] = .fnP
            defaults.set(try Self.savedBeforeSend(old), forKey: "tt.shortcuts")
            #expect(AppSettings(defaults: defaults).shortcuts[.polish] == .fnReturn)
        }
    }

    /// The pasting rules hold for no model and Auto-delete is off (Never) out of the box.
    @Test func pastingAndAutoDeleteAreOffByDefault() {
        let settings = AppSettings.inMemory()
        #expect(settings.modelsAddingSpace.isEmpty && settings.modelsRemovingFinalPeriod.isEmpty)
        #expect(settings.autoDeleteHistoryDays == 0)
    }

    /// Pasting's switches from when each held for every model: one that was on holds for all of them, once, and the
    /// old keys go. One that was off leaves no model picked.
    @Test func thePastingSwitchesBecomePerModel() throws {
        try withSuite { defaults in
            defaults.set(true, forKey: "tt.addSpaceAfterText")
            defaults.set(false, forKey: "tt.removeFinalPeriod")
            let settings = AppSettings(defaults: defaults)
            #expect(settings.modelsAddingSpace == Set(ModelChoice.allCases))
            #expect(settings.modelsRemovingFinalPeriod.isEmpty)
            #expect(defaults.object(forKey: "tt.addSpaceAfterText") == nil)
            #expect(defaults.object(forKey: "tt.removeFinalPeriod") == nil)
            // The old keys are gone, so this reload reads what the migration stored.
            #expect(AppSettings(defaults: defaults).modelsAddingSpace == Set(ModelChoice.allCases))

            settings.modelsAddingSpace.remove(.gigaam)
            let stored = defaults.data(forKey: "tt.modelsAddingSpace").map { String(decoding: $0, as: UTF8.self) }
            #expect(stored == #"["gemini","hydrogen","helium","neon","carbon"]"#)
            #expect(AppSettings(defaults: defaults).modelsAddingSpace == [.gemini, .hydrogen, .helium, .neon, .carbon],
                    "migrated only once")
        }
    }

    @Test func anOldFinalPeriodSwitchThatWasOnHoldsForEveryModel() throws {
        try withSuite { defaults in
            defaults.set(true, forKey: "tt.removeFinalPeriod")
            let settings = AppSettings(defaults: defaults)
            #expect(settings.modelsRemovingFinalPeriod == Set(ModelChoice.allCases))
            #expect(settings.modelsAddingSpace.isEmpty)
            #expect(AppSettings(defaults: defaults).modelsRemovingFinalPeriod == Set(ModelChoice.allCases))
        }
    }

    /// A stored set outlives builds: a model this build doesn't know is dropped, the retired Parakeet too. (GigaAM, new
    /// since, starts with Parakeet's check.)
    @Test func storedPastingModelsDecodeLeniently() throws {
        try withSuite { defaults in
            defaults.set(Data(#"["parakeet","whisper"]"#.utf8), forKey: "tt.modelsRemovingFinalPeriod")
            // A newer set wins over an old switch an older build may have left.
            defaults.set(true, forKey: "tt.removeFinalPeriod")
            #expect(AppSettings(defaults: defaults).modelsRemovingFinalPeriod == [.gigaam])
        }
    }

    /// Pasting's rules go by the model alone, held or hands-free alike; the ways of dictating they once had too are
    /// dropped at load.
    @Test func pastingRulesHoldPerModel() throws {
        try withSuite { defaults in
            defaults.set(Data(#"["handsFree"]"#.utf8), forKey: "tt.modesAddingSpace")
            let settings = AppSettings(defaults: defaults)
            settings.modelsAddingSpace = [.gemini]
            settings.modelsRemovingFinalPeriod = [.gigaam]
            #expect(settings.addsSpace(by: .gemini) && !settings.addsSpace(by: .gigaam))
            #expect(settings.removesFinalPeriod(by: .gigaam) && !settings.removesFinalPeriod(by: .gemini))
            #expect(defaults.object(forKey: "tt.modesAddingSpace") == nil)
        }
    }

    /// The removed "Double-press to go hands-free" and "Return finishes a hands-free dictation" leave nothing
    /// behind: whatever an older build stored for them goes at load.
    @Test func theRemovedHandsFreeSwitchesAreRemovedAtLoad() throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defaults.set(true, forKey: "tt.doublePressForHandsFree")
        defaults.set(false, forKey: "tt.returnSendsHandsFree")
        #expect(SettingsKey.doublePressForHandsFree.defaultsKey == "tt.doublePressForHandsFree")
        #expect(SettingsKey.returnFinishesHandsFree.defaultsKey == "tt.returnSendsHandsFree")
        _ = AppSettings(defaults: defaults)
        #expect(defaults.object(forKey: "tt.doublePressForHandsFree") == nil)
        #expect(defaults.object(forKey: "tt.returnSendsHandsFree") == nil)
    }

    /// Shortcuts saved by a build that still had Copy last transcript load as they were, minus that one.
    @Test func storedShortcutsWithCopyLastStillLoad() throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        let stored = ShortcutBindingsTests.storedBindings(copyLast: ShortcutBindingsTests.storedCopyLast)
        defaults.set(Data(stored.utf8), forKey: "tt.shortcuts")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.shortcuts == ShortcutBindingsTests.customized)
        #expect(settings.shortcuts != .defaults)
    }

    /// Where Parakeet ran: read once and gone, GigaAM v3 the main model, as on a fresh install.
    @Test(arguments: ["whisper", "whisperCloud", "someFutureEngine", "parakeet", "parakeetCloud"])
    func whereParakeetRanIsReadOnceAndGoes(_ raw: String) throws {
        try withSuite { defaults in
            defaults.set(raw, forKey: SettingsKey.selectedEngine.defaultsKey)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.lineup == .default)
            #expect(settings.mainEngine == .gigaam)
            #expect(defaults.object(forKey: SettingsKey.selectedEngine.defaultsKey) == nil)
        }
    }

    /// Gemini was the main model in builds before 0.2.0 (Gemini 3.1 Pro too): it is again, with GigaAM in the place
    /// Parakeet had under the old key.
    @Test(arguments: [EngineID.geminiFlash, .geminiPro])
    func aStoredGeminiMainModelIsTheMainAgain(_ engine: EngineID) throws {
        try withSuite { defaults in
            defaults.set(engine.rawValue, forKey: SettingsKey.selectedEngine.defaultsKey)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.lineup.main == .gemini)
            #expect(settings.lineup.cycle == [.gemini, .gigaam])
            #expect(defaults.object(forKey: SettingsKey.selectedEngine.defaultsKey) == nil)
            #expect(AppSettings(defaults: defaults).lineup == settings.lineup, "once")
        }
    }

    @Test func eachChoiceHasItsEngine() {
        #expect(ModelChoice.allCases.map(\.engine)
                == [.gigaam, .geminiFlash, .geminiHydrogen, .geminiHelium, .geminiNeon, .geminiCarbon])
        #expect(ModelChoice.allCases.map(\.rawValue) == ["gigaam", "gemini", "hydrogen", "helium", "neon", "carbon"])
        for engine in EngineID.offered { #expect(ModelChoice(engine: engine).engine == engine) }
        #expect(ModelChoice(engine: .parakeet) == .gigaam && ModelChoice(engine: .parakeetCloud) == .gigaam,
                "an old Parakeet job reads as GigaAM, which took its place")
        #expect(ModelChoice(engine: .geminiPro) == .gemini && ModelChoice(engine: .geminiArgon) == .gemini)
        #expect(ModelChoice.allCases.filter(\.isGemini) == [.gemini, .hydrogen, .helium, .neon, .carbon])
        #expect(ModelChoice.allCases.map(\.shortName) == ["GigaAM", "Flash", "Hydrogen", "Helium", "Neon", "Carbon"])
    }

    /// The user's settings from 0.2.0 (clean-up off, Gemini on) become the lineup once; the old keys go. Clean-up's
    /// flag has nothing left to say.
    @Test func theOldSwitchSettingsBecomeTheLineupOnce() throws {
        try withSuite { defaults in
            defaults.set("parakeet", forKey: SettingsKey.selectedEngine.defaultsKey)
            defaults.set(false, forKey: SettingsKey.switchCleanup.defaultsKey)
            defaults.set(try JSONEncoder().encode(["geminiFlash"]), forKey: SettingsKey.switchEngines.defaultsKey)
            let settings = AppSettings(defaults: defaults)
            #expect(settings.lineup.switchable == [.gemini])
            #expect(settings.lineup.cycle == [.gigaam, .gemini])
            #expect(defaults.object(forKey: SettingsKey.switchCleanup.defaultsKey) == nil)
            #expect(defaults.object(forKey: SettingsKey.switchEngines.defaultsKey) == nil)
            #expect(defaults.data(forKey: SettingsKey.lineup.defaultsKey) != nil, "written once, explicitly")
            #expect(AppSettings(defaults: defaults).lineup == settings.lineup, "a reload changes nothing")
        }
        // Today's defaults stored explicitly: the carousel stays as it was.
        try withSuite { defaults in
            defaults.set(true, forKey: SettingsKey.switchCleanup.defaultsKey)
            defaults.set(try JSONEncoder().encode(["geminiFlash"]), forKey: SettingsKey.switchEngines.defaultsKey)
            #expect(AppSettings(defaults: defaults).lineup == .default)
        }
    }

    @Test func legacyGeminiOffIsNotSwitchable() throws {
        try withSuite { defaults in
            defaults.set(try JSONEncoder().encode([String]()), forKey: SettingsKey.switchEngines.defaultsKey)
            let settings = AppSettings(defaults: defaults)
            #expect(!settings.lineup.isSwitchable(.gemini))
            #expect(settings.lineup.cycle == [.gigaam])
        }
        #expect(AppSettings.migratedLineup(storedEngine: nil, switchCleanup: nil, switchEngines: ["geminiPro"])?
            .isSwitchable(.gemini) == false, "the retired Pro isn’t Flash")
    }

    @Test func withNoOldSettingsNothingIsWritten() throws {
        #expect(AppSettings.migratedLineup(storedEngine: nil, switchCleanup: nil, switchEngines: nil) == nil)
        #expect(AppSettings.migratedLineup(storedEngine: .parakeetCloud, switchCleanup: nil, switchEngines: nil) == nil)
        try withSuite { defaults in
            let settings = AppSettings(defaults: defaults)
            #expect(settings.lineup == .default)
            #expect(defaults.object(forKey: SettingsKey.lineup.defaultsKey) == nil)
            #expect(defaults.object(forKey: SettingsKey.selectedEngine.defaultsKey) == nil)
        }
    }

    /// The removed volume slider: left at zero it meant no sounds; any other level now plays at full volume.
    @Test(arguments: [(0.0, false), (0.4, true)])
    func anOldVolumeSettingIsReadOnceThenRemoved(_ volume: Double, soundsOn: Bool) throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defaults.set(volume, forKey: SettingsKey.soundVolume.defaultsKey)
        #expect(AppSettings(defaults: defaults).soundsEnabled == soundsOn)
        #expect(defaults.object(forKey: SettingsKey.soundVolume.defaultsKey) == nil)
        #expect(AppSettings(defaults: defaults).soundsEnabled == soundsOn)
    }

    /// The removed "Hide Pill for 1 Hour": a deadline left by an older build is dropped, the pill mode kept.
    @Test func anOldPillHiddenUntilIsRemoved() throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        defaults.set(Date().addingTimeInterval(3600), forKey: SettingsKey.pillHiddenUntil.defaultsKey)
        defaults.set(PillMode.always.rawValue, forKey: SettingsKey.pillMode.defaultsKey)
        #expect(AppSettings(defaults: defaults).pillMode == .always)
        #expect(defaults.object(forKey: SettingsKey.pillHiddenUntil.defaultsKey) == nil)
    }

    // MARK: The removed "Use the built-in mic even when AirPods are connected"

    private func withSuite(_ body: (UserDefaults) throws -> Void) throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        try body(defaults)
    }

    private static let airPodsDefault = MicrophoneMigrationProbe(defaultInput: .bluetooth,
                                                                 availableBuiltInUID: "BuiltInMicrophoneDevice")

    /// (stored switch, onboarding done, stored mic) -> mic after the migration, with AirPods as the default input.
    @Test(arguments: [
        (true as Bool?, true, nil as String?, "BuiltInMicrophoneDevice" as String?),
        (true, false, nil, "BuiltInMicrophoneDevice"),
        (nil, true, nil, "BuiltInMicrophoneDevice"),   // on by default for an existing install
        (nil, false, nil, nil),                         // a fresh install stays Automatic
        (false, true, nil, nil),                        // turned off: Automatic, as it behaved
        (true, true, "usb-mic", "usb-mic"),             // an explicit pick is kept
    ])
    func theOldBuiltInSwitchBecomesAMicChoiceOnce(_ stored: Bool?, onboarded: Bool, mic: String?, expected: String?) throws {
        try withSuite { defaults in
            if let stored { defaults.set(stored, forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey) }
            defaults.set(onboarded, forKey: SettingsKey.onboardingCompleted.defaultsKey)
            if let mic { defaults.set(mic, forKey: SettingsKey.microphoneUID.defaultsKey) }
            var lookups = 0
            let settings = AppSettings(defaults: defaults, microphoneProbe: {
                lookups += 1
                return Self.airPodsDefault
            })
            #expect(settings.microphoneUID == expected)
            #expect(lookups == (expected == "BuiltInMicrophoneDevice" ? 1 : 0), "the HAL is asked only when needed")
            #expect(defaults.string(forKey: SettingsKey.microphoneUID.defaultsKey) == expected)
            #expect(defaults.object(forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey) == nil)

            // Once: going back to Automatic afterwards sticks.
            settings.microphoneUID = nil
            let reloaded = AppSettings(defaults: defaults, microphoneProbe: {
                lookups += 100
                return Self.airPodsDefault
            })
            #expect(reloaded.microphoneUID == nil)
            #expect(lookups < 100)
        }
    }

    /// The switch only ever acted on a Bluetooth default: where it wasn't acting, Automatic stays, and a closed
    /// lid never pins a mic that can't record (which would warn about a fallback on every launch).
    /// (stored switch, default input, built-in mic available) -> mic after the migration.
    @Test(arguments: [
        (nil as Bool?, MicrophoneMigrationProbe.DefaultInput.other as MicrophoneMigrationProbe.DefaultInput?,
         true, nil as String?),                                 // USB default, never touched: keeps the USB mic
        (true, .other, true, nil),                              // USB default, turned on: the USB mic, as before
        (nil, .bluetooth, false, nil),                          // lid closed, AirPods default
        (true, .bluetooth, false, nil),
        (nil, .other, false, nil),                              // clamshell with a USB mic
        (nil, .builtInMicrophone, true, nil),                   // untouched, built-in default: stays Automatic
        (true, .builtInMicrophone, true, "BuiltInMicrophoneDevice"), // turned on: AirPods later still don't win
        (nil, nil, true, nil),                                  // no default input at all
    ])
    func theOldSwitchMigratesOnlyWhereItActed(_ stored: Bool?, defaultInput: MicrophoneMigrationProbe.DefaultInput?,
                                              builtInAvailable: Bool, expected: String?) throws {
        try withSuite { defaults in
            if let stored { defaults.set(stored, forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey) }
            defaults.set(true, forKey: SettingsKey.onboardingCompleted.defaultsKey)
            let probe = MicrophoneMigrationProbe(defaultInput: defaultInput,
                                                 availableBuiltInUID: builtInAvailable ? "BuiltInMicrophoneDevice" : nil)
            let settings = AppSettings(defaults: defaults, microphoneProbe: { probe })
            #expect(settings.microphoneUID == expected)
            #expect(defaults.string(forKey: SettingsKey.microphoneUID.defaultsKey) == expected)
            #expect(defaults.object(forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey) == nil)
        }
    }

    @Test func noBuiltInMicLeavesAutomatic() throws {
        try withSuite { defaults in
            defaults.set(true, forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey)
            let probe = MicrophoneMigrationProbe(defaultInput: .bluetooth, availableBuiltInUID: nil)
            #expect(AppSettings(defaults: defaults, microphoneProbe: { probe }).microphoneUID == nil)
            #expect(defaults.object(forKey: SettingsKey.preferBuiltInMicOverBluetooth.defaultsKey) == nil)
        }
    }

    @Test func inMemorySettingsAreIndependent() {
        let a = AppSettings.inMemory()
        let b = AppSettings.inMemory()
        a.reasoningEfforts[.geminiFlash] = .high
        a.lineup.main = .gemini
        #expect(b.reasoningEfforts == .default && b.lineup == .default)
    }


    @Test func inMemoryKeyStore() throws {
        let keyStore = KeyFileStore.inMemory()
        #expect(try keyStore.lookup() == nil)
        try keyStore.write("secret")
        #expect(try keyStore.lookup() == "secret")
        keyStore.delete()
        #expect(try keyStore.lookup() == nil)
    }

    @Test func engineFacts() {
        #expect(EngineID.default == .gigaam)
        #expect(EngineID.localEngines == [.gigaam])
        #expect(EngineID.geminiPro.openRouterModelID == "google/gemini-3.1-pro-preview")
        #expect(EngineID.gigaam.approxDownloadBytes == 409_369_862)
        #expect(EngineID.parakeet.approxDownloadBytes == nil, "nothing downloads it any more")
        #expect(EngineID.geminiFlash.approxDownloadBytes == nil)
    }

    @Test func temporaryPathsAreUnique() {
        let a = AppPaths.temporary(), b = AppPaths.temporary()
        #expect(a.root != b.root)
        #expect(a.historyFile.lastPathComponent == "history.json")
        #expect(a.freeDiskBytes() > 0)
    }

    @Test func recordingDuration() {
        let recording = Recording(samples: Array(repeating: 0, count: 24_000))
        #expect(recording.duration == 1.5)
    }
}

// MARK: - The lineup

@Suite struct ModelLineupTests {
    @Test func theDefaultLineupStepsGigaAMThenGemini() {
        let lineup = ModelLineup.default
        #expect(lineup.order == [.gigaam, .gemini, .neon] && lineup.main == .gigaam)
        #expect(lineup.cycle == [.gigaam, .gemini], "Neon is listed, switched off")
        #expect(lineup.steps == [.gemini])
        #expect(lineup.available == [.hydrogen, .helium, .carbon], "Hydrogen, Helium and Carbon wait in Add Model")
        #expect(ModelChoice.allCases == [.gigaam, .gemini, .hydrogen, .helium, .neon, .carbon],
                "declaration order is Add Model's order")
    }

    @Test func theCycleStartsAtTheMainModelAndWrapsInOrder() {
        var lineup = ModelLineup.default
        lineup.main = .gemini
        #expect(lineup.cycle == [.gemini, .gigaam])
        #expect(lineup.cycle.first == lineup.main)
    }

    @Test func aModelSwitchedOffIsLeftOutButTheMainModelNeverIs() {
        var lineup = ModelLineup.default
        lineup.setSwitchable(.gigaam, false)
        #expect(lineup.isSwitchable(.gigaam) && lineup.cycle.first == .gigaam, "the main model's flag is ignored")
        lineup.setSwitchable(.gemini, false)
        #expect(lineup.cycle == [.gigaam] && lineup.steps.isEmpty)
        // The main model it replaces stays in the cycle.
        lineup.main = .gemini
        #expect(lineup.cycle == [.gemini, .gigaam])
    }

    /// A model switched off, then main for a while, is in the cycle after: it was in it all the while it was main.
    @Test func aModelThatStopsBeingMainIsSwitchedOn() {
        var lineup = ModelLineup.default
        lineup.setSwitchable(.gemini, false)
        lineup.main = .gemini
        lineup.main = .gigaam
        #expect(lineup.isSwitchable(.gemini))
        #expect(lineup.cycle == [.gigaam, .gemini])
    }

    @Test func aSentenceListsModelsByShortName() {
        #expect(ModelChoice.sentenceList([]) == ("", false))
        #expect(ModelChoice.sentenceList([.gemini]) == ("Flash", false))
        #expect(ModelChoice.sentenceList([.gigaam, .gemini]) == ("GigaAM and Flash", true))
    }

    @Test func movingAModelReordersTheCycle() {
        var lineup = ModelLineup.default
        lineup.move(.gemini, to: 0)
        #expect(lineup.order == [.gemini, .gigaam, .neon])
        #expect(lineup.cycle == [.gigaam, .gemini], "from the main model, wrapping around")
        lineup.move(.gemini, to: 99)
        #expect(lineup.order == [.gigaam, .neon, .gemini], "clamped to the end")
        lineup.move(.gemini, to: -3)
        #expect(lineup.order == [.gemini, .gigaam, .neon], "clamped to the start")
        lineup.move(.gemini, to: 1)
        #expect(lineup.order == [.gigaam, .gemini, .neon])
    }

    @Test func aStoredLineupDecodesLeniently() throws {
        let json = #"{"main":"whisper","order":["gemini","whisper","gemini","gigaam"],"switchable":["gemini","x"]}"#
        let lineup = try JSONDecoder().decode(ModelLineup.self, from: Data(json.utf8))
        #expect(lineup.order == [.gemini, .gigaam], "unknown and duplicate dropped, nothing added")
        #expect(lineup.main == .gigaam)
        #expect(lineup.switchable == [.gemini])
        let missing = try JSONDecoder().decode(ModelLineup.self, from: Data(#"{"main":"gemini","order":["gemini"],"switchable":[]}"#.utf8))
        #expect(missing.order == [.gemini] && missing.switchable.isEmpty, "the models it leaves out wait in Add Model")
        #expect(missing.available == [.gigaam, .hydrogen, .helium, .neon, .carbon])
        let mainLeftOut = try JSONDecoder().decode(ModelLineup.self, from: Data(#"{"main":"neon","order":["gemini"]}"#.utf8))
        #expect(mainLeftOut.order == [.gemini, .neon], "the main model is always among them, at the end")
        let empty = try JSONDecoder().decode(ModelLineup.self, from: Data("{}".utf8))
        #expect(empty.order == [.gigaam] && empty.main == .gigaam, "just the main model")
    }

    /// 0.6.0 and 0.6.1 stored GigaAM, Flash and Neon, without Hydrogen and Carbon: those two wait in Add Model, as
    /// does Helium, which came later, and nothing else changes.
    @Test func aLineupFrom061LeavesHydrogenAndCarbonInAddModel() throws {
        let json = #"{"main":"gemini","order":["gigaam","gemini","neon"],"switchable":["gigaam","neon"]}"#
        let lineup = try JSONDecoder().decode(ModelLineup.self, from: Data(json.utf8))
        #expect(lineup.order == [.gigaam, .gemini, .neon] && lineup.main == .gemini)
        #expect(lineup.cycle == [.gemini, .neon, .gigaam])
        #expect(lineup.available == [.hydrogen, .helium, .carbon])
    }

    /// Add Model lists the models not in Your models, in declaration order; one added goes to the end, switched off,
    /// and leaves Add Model. Adding one already there changes nothing.
    @Test func addingAModelAppendsItSwitchedOff() throws {
        var lineup = ModelLineup.default
        lineup.add(.carbon)
        #expect(lineup.order == [.gigaam, .gemini, .neon, .carbon] && lineup.available == [.hydrogen, .helium])
        #expect(!lineup.isSwitchable(.carbon) && lineup.cycle == [.gigaam, .gemini], "fn ⇥ doesn't reach it yet")
        lineup.add(.hydrogen)
        #expect(lineup.order == [.gigaam, .gemini, .neon, .carbon, .hydrogen] && lineup.available == [.helium])
        lineup.setSwitchable(.hydrogen, true)
        lineup.add(.hydrogen)
        #expect(lineup.order == [.gigaam, .gemini, .neon, .carbon, .hydrogen] && lineup.isSwitchable(.hydrogen),
                "already there: nothing changes")
        #expect(lineup.cycle == [.gigaam, .gemini, .hydrogen])
        // A switch stored for a model the order left out says nothing once it's added.
        var stored = try JSONDecoder().decode(ModelLineup.self, from: Data(
            #"{"main":"gigaam","order":["gigaam"],"switchable":["carbon"]}"#.utf8))
        stored.add(.carbon)
        #expect(stored.order == [.gigaam, .carbon] && !stored.isSwitchable(.carbon))
    }

    /// A model removed leaves the order and the cycle and goes back to Add Model, its switch off: added again, it's
    /// switched off. The main model is never removed.
    @Test func removingAModelSendsItBackToAddModel() {
        var lineup = ModelLineup.default
        lineup.remove(.gemini)
        #expect(lineup.order == [.gigaam, .neon] && lineup.cycle == [.gigaam] && lineup.steps.isEmpty)
        #expect(lineup.available == [.gemini, .hydrogen, .helium, .carbon])
        lineup.add(.gemini)
        #expect(lineup.order == [.gigaam, .neon, .gemini] && !lineup.isSwitchable(.gemini), "back at the end, off")
        lineup.remove(.gigaam)
        #expect(lineup.order == [.gigaam, .neon, .gemini] && lineup.main == .gigaam, "the main model stays")
        lineup.remove(.carbon)
        #expect(lineup.order == [.gigaam, .neon, .gemini], "not in Your models: nothing changes")
        lineup.main = .neon
        lineup.remove(.gigaam)
        #expect(lineup.order == [.neon, .gemini] && lineup.cycle == [.neon], "no longer main, it can go")
    }

    @Test func theLineupEncodesStably() throws {
        var lineup = ModelLineup.default
        lineup.move(.gemini, to: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(lineup), as: UTF8.self)
        #expect(json == #"{"main":"gigaam","order":["gemini","gigaam","neon"],"switchable":["gemini"]}"#)
        #expect(try JSONDecoder().decode(ModelLineup.self, from: Data(json.utf8)) == lineup)
    }

    /// A job's engine gives its model back, and the model its engine.
    @Test func modelChoiceFromAJob() {
        for choice in ModelChoice.allCases {
            #expect(ModelChoice(engine: choice.engine) == choice)
        }
        #expect(ModelChoice(engine: .geminiPro) == .gemini && ModelChoice(engine: .geminiArgon) == .gemini)
        #expect(ModelChoice(engine: .parakeet) == .gigaam && ModelChoice(engine: .parakeetCloud) == .gigaam)
    }

    @Test func modelChoiceNames() {
        #expect(ModelChoice.allCases.map(\.modelName)
                == ["GigaAM v3", "Gemini 3.8 Flash", "Gemini 4 Hydrogen", "Gemini Helium", "Gemini 4 Neon",
                    "Gemini 4 Carbon"])
        #expect(ModelChoice.allCases.map(\.title) == ModelChoice.allCases.map(\.modelName))
        #expect(ModelChoice.allCases.map(\.shortName) == ["GigaAM", "Flash", "Hydrogen", "Helium", "Neon", "Carbon"])
        #expect(ModelChoice.allCases.map { $0.compactName }
                == ["GigaAM v3", "Gemini 3.8 Flash", "Gemini 4 Hydrogen", "Gemini Helium", "Gemini 4 Neon",
                    "Gemini 4 Carbon"])
        #expect(ModelChoice.allCases.map { $0.chipName }
                == ["GigaAM v3", "Gemini 3.8 Flash", "Gemini 4 Hydrogen", "Gemini Helium", "Gemini 4 Neon",
                    "Gemini 4 Carbon"])
        #expect(ModelChoice.allCases.map { $0.symbolName }
                == ["character.bubble.fill", "sparkles", "drop.fill", "balloon.fill", "lightbulb.fill", "atom"])
        #expect(ModelChoice.allCases.map { $0.isLocal } == [true, false, false, false, false, false])
        #expect(ModelChoice.allCases.map { $0.isGemini } == [false, true, true, true, true, true])
    }
}

// MARK: - Your models and Add Model

@Suite @MainActor struct YourModelsTests {
    private func withSuite(_ body: (UserDefaults) throws -> Void) throws {
        let suite = NSTemporaryDirectory() + "transcribe-thing-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(atPath: suite + ".plist")
        }
        try body(defaults)
    }

    /// A main model picked from outside Your models (a failure's "Use GigaAM v3" after GigaAM was removed) comes back
    /// into the list, at its end, and Switch model starts from it.
    @Test func aMainModelFromOutsideTheListJoinsIt() {
        var lineup = ModelLineup.default
        lineup.main = .gemini
        lineup.remove(.gigaam)
        lineup.main = .gigaam
        #expect(lineup.order == [.gemini, .neon, .gigaam])
        #expect(lineup.cycle.first == .gigaam && !lineup.available.contains(.gigaam))
    }

    /// A model added or removed stays so after a relaunch.
    @Test func addedAndRemovedModelsPersist() throws {
        try withSuite { defaults in
            let settings = AppSettings(defaults: defaults)
            #expect(settings.lineup.available == [.hydrogen, .helium, .carbon])
            settings.lineup.add(.hydrogen)
            settings.lineup.remove(.gemini)
            let reloaded = AppSettings(defaults: defaults)
            #expect(reloaded.lineup.order == [.gigaam, .neon, .hydrogen])
            #expect(reloaded.lineup.available == [.gemini, .helium, .carbon] && reloaded.lineup.cycle == [.gigaam])
        }
    }

    /// The hands-free model can be removed: hands-free goes back to the main model, as when it's switched off, and
    /// stays there after a relaunch. Added back, it isn't hands-free's again until picked.
    @Test func removingTheHandsFreeModelPutsHandsFreeOnTheMainModel() throws {
        try withSuite { defaults in
            let settings = AppSettings(defaults: defaults)
            settings.handsFreeModel = .gemini
            #expect(settings.handsFreeChoice == .gemini && settings.removalBlock(.gemini) == nil)
            settings.lineup.remove(.gemini)
            #expect(settings.handsFreeModel == nil && settings.handsFreeChoice == nil)
            #expect(AppSettings(defaults: defaults).handsFreeModel == nil)
            settings.lineup.add(.gemini)
            settings.lineup.setSwitchable(.gemini, true)
            #expect(settings.handsFreeChoice == nil)
        }
    }

    /// The main model and the model calls go to can't leave Your models, each saying why; any other can, and so can
    /// one that isn't there.
    @Test func theMainModelAndTheCallModelStay() {
        let settings = AppSettings.inMemory()
        #expect(settings.lineup.main == .gigaam && settings.callEngine == .geminiNeon)
        #expect(settings.removalBlock(.gigaam) == "GigaAM v3 is the main model. Pick another one first.")
        #expect(settings.removalBlock(.neon)
                == "Calls use Gemini 4 Neon. Pick another model for them in General → Calls first.")
        #expect(settings.removalBlock(.gemini) == nil)
        #expect(settings.removalBlock(.carbon) == nil, "not in Your models")

        settings.lineup.main = .gemini
        settings.callEngine = .geminiFlash
        #expect(settings.removalBlock(.gigaam) == nil && settings.removalBlock(.neon) == nil)
        #expect(settings.removalBlock(.gemini) == "Gemini 3.8 Flash is the main model. Pick another one first.",
                "the main model says so first")
        settings.lineup.remove(.neon)
        #expect(settings.lineup.order == [.gigaam, .gemini])
    }

    /// General → Calls → Model offers the Gemini models in Your models, in display order, and the one calls go to now
    /// even if it isn't there: a call model is never lost from its own menu.
    @Test func callsOfferTheGeminisInYourModels() {
        let settings = AppSettings.inMemory()
        #expect(settings.callModelOptions == [.geminiFlash, .geminiNeon], "GigaAM takes no calls")
        settings.lineup.add(.carbon)
        #expect(settings.callModelOptions == [.geminiFlash, .geminiNeon, .geminiCarbon])
        settings.callEngine = .geminiHydrogen
        #expect(settings.callModelOptions == [.geminiFlash, .geminiHydrogen, .geminiNeon, .geminiCarbon],
                "Hydrogen, which calls go to, though it waits in Add Model")
        settings.lineup.remove(.gemini)
        settings.lineup.remove(.neon)
        #expect(settings.callModelOptions == [.geminiHydrogen, .geminiCarbon])
    }
}
