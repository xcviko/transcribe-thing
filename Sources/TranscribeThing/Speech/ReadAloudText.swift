import Foundation

/// How fast Read Aloud reads: 0.5× to 2× in Read Aloud's settings, and the steps the player's speed button goes
/// through.
enum ReadAloudSpeed {
    static let range: ClosedRange<Double> = 0.5...2
    /// The player's button: each click the next one up, after 2× back to 1×.
    static let steps: [Double] = [1, 1.25, 1.5, 1.75, 2]

    static func clamped(_ speed: Double) -> Double {
        guard speed.isFinite else { return 1 }
        return min(range.upperBound, max(range.lowerBound, (speed * 20).rounded() / 20))
    }

    /// The step after `speed`: the next one above it, or 1× from the top.
    static func next(after speed: Double) -> Double {
        steps.first { $0 > speed + 0.001 } ?? steps[0]
    }

    /// "1×", "1.25×", "0.8×"
    static func label(_ speed: Double) -> String {
        var text = String(format: "%.2f", speed)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }
}

/// The text Read Aloud speaks: cleaned of what's only for the eye, and cut into parts at sentence ends, each its own
/// request to Fish Audio. The first part is short, so the voice starts soon; the rest come one after another while
/// it reads.
enum ReadAloudText {
    static let firstPartLimit = 280
    static let partLimit = 900

    /// Markdown's marks and links' addresses out, whitespace evened: what a voice would otherwise read out.
    static func cleaned(_ text: String) -> String {
        var lines: [String] = []
        var inCode = false
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // Code isn't read: a voice spelling out symbols helps nobody.
            if line.hasPrefix("```") {
                inCode.toggle()
                continue
            }
            if inCode { continue }
            // Headings and quotes lose their marks; list bullets too.
            while let first = line.first, first == "#" || first == ">" {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if let first = line.first, "-*•".contains(first), line.dropFirst().first == " " {
                line = String(line.dropFirst(2))
            }
            lines.append(line)
        }
        var text = lines.joined(separator: "\n")
        // [label](url) → label; bare URLs out.
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        // Emphasis and code marks.
        text = text.replacingOccurrences(of: #"(\*\*|__|\*|`|~~)"#, with: "", options: .regularExpression)
        // Paragraphs stay apart (a pause), lines within one join.
        let paragraphs = text.components(separatedBy: "\n\n").map {
            $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
        }.filter { !$0.isEmpty }
        return paragraphs.joined(separator: "\n\n")
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text` in parts, each ending where a sentence (or failing that a clause, or a word) does: the first at most
    /// `firstPartLimit` characters, the rest at most `partLimit`.
    static func parts(_ text: String) -> [String] {
        var parts: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty {
            let limit = parts.isEmpty ? firstPartLimit : partLimit
            if rest.count <= limit {
                parts.append(String(rest).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }
            let window = rest.prefix(limit)
            let cut = lastBreak(in: window, after: limit / 3) ?? window.endIndex
            parts.append(String(rest[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[cut...].drop { $0.isWhitespace }
        }
        return parts.filter { !$0.isEmpty }
    }

    /// The end of the last sentence in `window` (past its first `minimum` characters), else of the last clause, else
    /// of the last word.
    private static func lastBreak(in window: Substring, after minimum: Int) -> Substring.Index? {
        let floor = window.index(window.startIndex, offsetBy: minimum)
        for marks in [".!?…\n", ";:,—–", " "] {
            var index = window.endIndex
            while index > floor {
                let previous = window.index(before: index)
                if marks.contains(window[previous]) {
                    // After the mark (and a closing quote or bracket right after it).
                    var end = index
                    while end < window.endIndex, "\"»)”'".contains(window[end]) { end = window.index(after: end) }
                    return end
                }
                index = previous
            }
        }
        return nil
    }

    /// About how long `text` takes to read at 1×: Fish Audio's voices say about 14 characters a second.
    static func estimatedSeconds(_ text: String) -> Double {
        Double(text.count) / 14
    }
}
