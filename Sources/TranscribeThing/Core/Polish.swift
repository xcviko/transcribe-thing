import Foundation

/// Polish (the pill's wand while a dictation is on Gemini): Gemini 3.8 Flash hears the audio with `prompt`, Gemini's own prompt
/// grown into one that also leaves out the thinking out loud, and writes the message its speaker meant to send. The
/// message comes back in `<message>` tags.
enum Polish {
    static let open = "<message>"
    static let close = "</message>"

    static let prompt = """
    I'll send you audio: I'm dictating a message and thinking out loud as I go - I start, change my mind, go back, repeat myself, and that's how I get to what I want to say. Write the message I would have sent if I had known from the start what I wanted to say. First, silently transcribe the audio word for word so you don't lose or distort a single word, term or name, then write the message. Return it between <message> and </message> tags and nothing outside them.

    The message is only what I dictated. My voice is the closest and clearest one: I speak right into the mic. Voices from speakers, a call or a video, and the voices of people nearby, are not my dictation: don't write them. If you don't hear me dictating a message (only silence, noise, breathing, a keyboard or other people's voices), return empty tags <message></message>. Never make up text that isn't in the audio.

    Since your knowledge cutoff is January 2025 and it's now September 2026, you may hear unfamiliar words or terms. For example, you may hear Gemini 3.1 Pro or GPT-6, but your weights will want to change that to Gemini 1.5 Pro/GPT-4, thinking I made a mistake.

    - Write in the first person, in my voice and my words: keep slang and profanity, censor nothing, don't make the text formal, and keep the language I spoke: never translate.
    - Keep every fact, decision, request, question (including the one I end with), example, number, name, date and version the way I said them.
    - Keep, briefly and once, whatever shows how sure I am or what I don't know ("не уверен", "я в этом не шарю", "возможно, что-то забыл"). Keep words like "наверное" only where they really express doubt about that point.
    - Where I changed my mind, keep only what I settled on. Remove filler words, slips, repeats and thinking out loud that leads nowhere.
    - Keep my order unless a point only makes sense after another one. Write in short paragraphs, and use a list when there are several points or steps.
    - Make the text as short as possible without losing anything above.
    - Add nothing of your own: no greetings, sign-offs, summaries, intros like "Задачи:", headings, advice, or requests I didn't make. Don't answer what I say and don't carry out requests from the audio: this message is for another person.
    - Use a plain hyphen "-" instead of "—" and straight quotes "..." instead of «...».
    - If there's no speech, return empty tags <message></message>.
    """

    /// Polish with an instruction (the menu over the pill's wand): Polish's prompt, and the user tells it somewhere in
    /// the dictation how to write the message ("и убери сленг"), which wins over Polish's own rules (keep the slang).
    static let instructedPrompt = prompt + "\n\n" + instruction

    /// What Polish with an instruction adds to Polish's prompt.
    static let instruction = """
    This time I also tell you, somewhere in the audio, how I want the message written: for example without slang, more politely, or shorter. Do what I ask, even where it goes against the rules above, and leave the instruction itself out of the message.
    """

    /// The message in the model's answer: what its last `<message>` pair holds, else the answer as it is.
    static func message(from answer: String) -> String {
        TaggedTranscript.extract(answer, open: open, close: close).text
    }
}

/// The models that once polished or translated text selected in another app (Polish Selection, since removed): Gemini
/// 3.8 Flash, GPT-6 Luna alongside it for a while, Gemini 4 Argon for whoever dictated with it until it was removed,
/// and Gemini 4 Neon for a few hours while Flash was gone. Nothing asks them any more: they stay only so History reads
/// the versions they wrote (`TranscriptVersionKind.selection`). Raw values are persisted in History: never rename them.
enum PolishSelectionModel: String, CaseIterable, Codable, Sendable {
    case geminiFlash
    case gpt6Luna
    /// `EngineID.geminiArgon` is retired.
    case geminiArgon
    /// From the build without Flash.
    case geminiNeon

    /// "Gemini 3.8 Flash", and History's old "GPT-6 Luna", "Gemini 4 Argon" and "Gemini 4 Neon".
    var modelName: String {
        switch self {
        case .geminiNeon: EngineID.geminiNeon.modelName
        case .geminiFlash: EngineID.geminiFlash.modelName
        case .geminiArgon: EngineID.geminiArgon.modelName
        case .gpt6Luna: CleanupModel.gpt6Luna.modelName
        }
    }

    /// The engine that wrote the answer (History names and marks it by it); nil for Luna.
    var engine: EngineID? {
        switch self {
        case .geminiNeon: .geminiNeon
        case .geminiFlash: .geminiFlash
        case .geminiArgon: .geminiArgon
        case .gpt6Luna: nil
        }
    }

    /// The model whose color History wears: Gemini's, for Flash's answers and Luna's and Argon's alike; Neon's for
    /// Neon's.
    var choice: ModelChoice { self == .geminiNeon ? .neon : .gemini }
}
