import Carbon.HIToolbox
import Testing
@testable import TranscribeThing

/// While Secure Event Input is on, the keys the tap acts on are registered with macOS as hot keys
/// (`SecureInputHotkeys.hotKeys(for:)`): the same ones the router would take under that config, fn included.
@Suite struct SecureInputHotkeysTests {
    private let fn = SecureInputHotkeys.fnModifier

    private func key(_ code: Int, _ modifiers: UInt32 = 0) -> SecureInputHotkeys.HotKey {
        SecureInputHotkeys.HotKey(keyCode: UInt16(code), modifiers: modifiers)
    }

    private func config(_ edit: (inout HotkeyRouter.Config) -> Void = { _ in }) -> HotkeyRouter.Config {
        var config = HotkeyRouter.Config()
        edit(&config)
        return config
    }

    @Test func outsideADictationOnlyHandsFreeAndPasteLastAre() {
        // fn itself is modifier-only: its changes still reach the tap.
        #expect(SecureInputHotkeys.hotKeys(for: config()) == [key(kVK_Space, fn), key(kVK_ANSI_V, fn | UInt32(cmdKey))])
    }

    @Test func whileRecordingEscAndTheDictationKeysAre() {
        let keys = SecureInputHotkeys.hotKeys(for: config { $0.isBusy = true; $0.isRecording = true })
        // Esc alone, and with fn still held from push to talk.
        #expect(keys.isSuperset(of: [key(kVK_Escape), key(kVK_Escape, fn)]))
        #expect(keys.isSuperset(of: [key(kVK_ANSI_P, fn), key(kVK_ANSI_I, fn), key(kVK_Tab, fn), key(kVK_ANSI_D, fn)]))
        // fn ↩ arrives as Keypad Enter.
        #expect(keys.isSuperset(of: [key(kVK_Return, fn), key(kVK_ANSI_KeypadEnter, fn)]))
        // Never a key that types on its own.
        #expect(!keys.contains(key(kVK_ANSI_P)))
        #expect(!keys.contains(key(kVK_Space)))
    }

    @Test func whileTextsAreOnTheirWayOnlyPolishSendAndInstructAre() {
        let keys = SecureInputHotkeys.hotKeys(for: config { $0.isProcessing = true })
        #expect(keys.isSuperset(of: [key(kVK_ANSI_P, fn), key(kVK_ANSI_I, fn), key(kVK_Return, fn)]))
        #expect(!keys.contains(key(kVK_Tab, fn)))
        #expect(!keys.contains(key(kVK_ANSI_D, fn)))
        #expect(!keys.contains(key(kVK_ANSI_T, fn)), "Translate's, gone")
        #expect(!keys.contains(key(kVK_Escape)))
    }

    @Test func switchModelOnlyWithAnotherModelToStepTo() {
        let keys = SecureInputHotkeys.hotKeys(for: config { $0.isRecording = true; $0.switchesModels = false })
        #expect(!keys.contains(key(kVK_Tab, fn)))
    }

    /// "Dictation canceled · Undo" up: Esc closes it. Return is never taken: no card pastes with it.
    @Test func aCancelsNoticeTakesEscOnly() {
        let keys = SecureInputHotkeys.hotKeys(for: config { $0.cardClose = true })
        #expect(keys.contains(key(kVK_Escape)))
        #expect(!keys.contains(key(kVK_Return)) && !keys.contains(key(kVK_ANSI_KeypadEnter)))
    }

    @Test func nothingWhileTheRecorderCaptures() {
        #expect(SecureInputHotkeys.hotKeys(for: config { $0.isSuspended = true; $0.isBusy = true }).isEmpty)
    }

    @Test func aPushToTalkKeyIsRegisteredWithAndWithoutFn() {
        let keys = SecureInputHotkeys.hotKeys(for: config { $0.bindings[.pushToTalk] = .f13 })
        // On a laptop keyboard fn is what makes it an F-key.
        #expect(keys.isSuperset(of: [key(kVK_F13), key(kVK_F13, fn)]))
    }

    @Test func aChordOffAHeldKeyHasNoHotKey() {
        let keys = SecureInputHotkeys.hotKeys(for: config {
            $0.bindings[.handsFree] = Shortcut(heldKeyCode: KeyCode.f5, modifiers: [], keyCode: KeyCode.space)
        })
        #expect(!keys.contains { $0.keyCode == KeyCode.space })
    }

    @Test func modifierBits() {
        #expect(SecureInputHotkeys.carbonModifiers([.command, .function]) == UInt32(cmdKey) | fn)
        #expect(SecureInputHotkeys.carbonModifiers([.control, .option, .shift])
            == UInt32(controlKey) | UInt32(optionKey) | UInt32(shiftKey))
    }
}
