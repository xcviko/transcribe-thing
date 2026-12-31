import Foundation

/// Instruct (the pill's pencil, fn I; Write until 0.8.0): what the user says is an instruction, not the text. Without a
/// selection it's their notes for a text, or a request for one, and Gemini writes it: facts checked, what's missing
/// filled in, the thinking out loud left out. With text selected when it came on, it's what to do with that text: change
/// it, answer it, sum it up, turn it into something else. The text
/// comes back in Polish's `<message>` tags, and what Gemini changed in `<notes>` (`Note`), which the pill shows on a card
/// once the text is in.
enum Write {
    static let open = Polish.open
    static let close = Polish.close
    static let notesOpen = "<notes>"
    static let notesClose = "</notes>"

    static let prompt = """
    I'll send you audio: my notes for a text, or a request for one, spoken as they come to me. Treat what I say as a brief, not as the text itself: write the text I'm after, or do what I ask and return what I asked for. Return it between <message> and </message> tags, then what you changed between <notes> and </notes> tags, and nothing outside them.

    First, silently transcribe the audio word for word so you don't lose a single point, term or name, then write.

    Since your knowledge cutoff is January 2025 and it's now late 2026, you'll hear names, versions and events you don't know, such as Gemini 3.8 Flash or GPT-6. They aren't mistakes: keep them as I say them.

    - Write in my voice and in the language I speak: never translate. Keep my tone and slang unless I ask otherwise.
    - Check the facts I state: dates, numbers, names, places, how things work. Where I got one wrong and you're sure, write it right. Where you aren't sure, or it's about something newer than what you know, keep what I said.
    - Fill in what the text needs to make my point: the date of an event I mention, the number I was reaching for, a step I skipped. Add nothing beside my point.
    - Restructure and rewrite as freely as the text needs: it's fine if none of my words are left. Keep every point I make, and leave out the thinking out loud.
    - If I tell you how to write it (the tone, the length, what to add or leave out), do that, even where it goes against the rules above, and leave the instruction out of the text.
    - Use a plain hyphen "-" instead of "—" and straight quotes "..." instead of «...».
    - In <notes>, one line for each change I'd want to know about, in my language, short: "fixed: what - why" for a fact of mine you corrected, "added: what - why" for something you added, "changed: what" for what you changed because I asked. Nothing about wording or style. If you corrected nothing and added nothing, leave the notes empty.
    - If you don't hear me (only silence, noise, or other people's voices), return empty tags <message></message><notes></notes>.
    """

    /// Where the prompt keeps the speaker's language; translated (Translate on too), it asks for the other one.
    static let keepsLanguage = "in the language I speak: never translate."

    /// The prompt for a dictation: with Translate on (`translation`), the text is written in the pair's other language;
    /// with text selected, the text goes after the prompt, between `<selection>` tags, and what's said is how to change
    /// it.
    static func prompt(selection: String?, translation: TranslationPair? = nil) -> String {
        var prompt = Self.prompt
        if let translation {
            prompt = prompt.replacingOccurrences(
                of: keepsLanguage, with: "translated: \(Translate.rule(translation)).")
        }
        guard let selection, !selection.isEmpty else { return prompt }
        return prompt + """


        I also send you a text I selected, between <selection> and </selection> tags. What I say is what to do with it.

        - If I say how to change it (what to add, remove or rewrite), write the whole text again with my changes: put what I add where it fits, and change the rest so it agrees with it (names, who did what, how many, the tense). Keep everything I didn't ask to change, in the text's own language and style, and check its facts as above. It replaces the selection as it is.
        - If I ask for something else with it (an answer to it, a summary, an explanation, a list, a reply, code changed or explained), do that and return only what I asked for, not the text again. Write it in the language I speak, unless I ask otherwise or it's a reply to the text's author: then in the text's language.

        Either way, return it between <message> and </message> tags, with nothing about how you did it.

        <selection>
        \(selection)
        </selection>
        """
    }

    /// One line of the notes.
    struct Note: Equatable, Codable, Sendable {
        enum Kind: String, Codable, Sendable { case fixed, added, changed }
        var kind: Kind
        /// What changed: "Не 50 млн лет, а последние 6-7".
        var what: String
        /// Why, if it says: "столько назад наши предки отделились от шимпанзе".
        var why: String?
    }

    /// The notes in an answer: each line that starts with a kind ("fixed:", "added:", "changed:"), its what and why split
    /// at the first " - ". Lines without a kind are left out; an answer without notes has none.
    static func notes(from answer: String) -> [Note] {
        guard let start = answer.range(of: notesOpen, options: .backwards),
              let end = answer.range(of: notesClose, range: start.upperBound..<answer.endIndex) else { return [] }
        return answer[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline).compactMap { line in
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("- ") || text.hasPrefix("* ") { text.removeFirst(2) }
            guard let colon = text.firstIndex(of: ":"),
                  let kind = Note.Kind(rawValue: text[..<colon].trimmingCharacters(in: .whitespaces).lowercased())
            else { return nil }
            let rest = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return nil }
            if let dash = rest.range(of: " - ") {
                let what = rest[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
                let why = rest[dash.upperBound...].trimmingCharacters(in: .whitespaces)
                return Note(kind: kind, what: what, why: why.isEmpty ? nil : why)
            }
            return Note(kind: kind, what: rest, why: nil)
        }
    }
}
