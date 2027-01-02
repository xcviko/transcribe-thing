import Foundation
import Testing
@testable import TranscribeThing

/// A Gemini model ignored short audio and made text up when the system prompt was Russian, so every dictation prompt
/// is written in English: Russian may appear only inside quoted examples ("или или" -> "или").
@Suite struct DictationPromptLanguageTests {
    /// `prompt` without its quoted spans ("...", on one line).
    static func instructions(_ prompt: String) -> String {
        prompt.replacingOccurrences(of: #""[^"\n]*""#, with: "", options: .regularExpression)
    }

    static func hasCyrillic(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    static var prompts: [(String, String)] {
        let prompts = [("transcription", EngineID.geminiSystemPrompt), ("Polish", Polish.prompt),
                       ("Polish with an instruction", Polish.instructedPrompt), ("Instruct", Write.prompt),
                       ("Instruct with a selection", Write.prompt(selection: "A selected text."))]
        return prompts.flatMap { name, prompt in
            [(name, prompt),
             (name + " with the dictionary", UserDictionary.prompt(prompt, with: ["Wispr Flow"], heard: true)),
             (name + " with the dictionary, read", UserDictionary.prompt(prompt, with: ["Wispr Flow"], heard: false))]
        }
    }

    @Test func noDictationPromptHasRussianOutsideItsQuotedExamples() {
        for (name, prompt) in Self.prompts {
            #expect(!Self.hasCyrillic(Self.instructions(prompt)), "\(name) has Russian instructions")
        }
        // The check sees Russian when it's there, and leaves quoted examples alone.
        #expect(Self.hasCyrillic(Self.instructions("Расшифруй это аудио.")))
        #expect(!Self.hasCyrillic(Self.instructions(#"Keep doubts ("наверное", "я хз") as said."#)))
        #expect(Self.hasCyrillic(EngineID.geminiSystemPrompt), "the Russian examples are still there")
    }
}
