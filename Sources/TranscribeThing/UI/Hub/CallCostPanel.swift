import SwiftUI

/// What a call's transcript cost, request by request (`CallRun`): what each was for, the model and its level, how
/// long it took, the tokens it read, thought and wrote, and its price; the total under them. A call transcribed before
/// requests were kept has only its total.
struct CallCostPanel: View {
    var call: CallRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("What it cost")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.ink)
                Spacer(minLength: 16)
                if let total = CallCostFormat.total(call) {
                    Text(Fmt.usd(total))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.ink)
                }
            }
            if call.runs.isEmpty {
                Text("This call was transcribed before each request was kept: only its total is known.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(CallCostFormat.labeled(call.runs).enumerated()), id: \.offset) { _, item in
                        row(item.title, item.run)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    Text(CallCostFormat.totals(call.runs))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.inkSecondary)
                    if let note = CallCostFormat.note(call.runs) {
                        Text(note)
                            .font(.system(size: 11))
                            .foregroundStyle(.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .monospacedDigit()
        .padding(14)
        .frame(width: 380, alignment: .leading)
    }

    private func row(_ title: String, _ run: CallRun) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.ink)
                Text(CallCostFormat.model(run))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.inkSecondary)
                Spacer(minLength: 12)
                Text(run.costUSD.map(Fmt.usd) ?? "–")
                    .font(.system(size: 12))
                    .foregroundStyle(.ink)
            }
            Text(CallCostFormat.details(run))
                .font(.system(size: 11))
                .foregroundStyle(.inkTertiary)
        }
    }
}

/// How the cost panel says a call's requests.
enum CallCostFormat {
    /// The call page's link to the panel, after its length: its price, else the model it went to ("Neon · Medium");
    /// nil before any request answered.
    static func headerLabel(_ call: CallRecord) -> String? {
        if let total = total(call), total > 0 { return Fmt.usd(total) }
        guard let run = call.runs.first(where: { $0.engine != nil }) else { return nil }
        return [run.engine?.shortName, run.effort?.title].compactMap { $0 }.joined(separator: " · ")
    }

    /// What the call cost: its requests' prices added up, else the total it kept from before requests were.
    static func total(_ call: CallRecord) -> Double? {
        call.runs.costUSD ?? call.costUSD
    }

    /// Each request with what it was for: "Transcript", "Transcript, part 2 of 3", "More of part 2", "Summary",
    /// "Names from the video".
    static func labeled(_ runs: [CallRun]) -> [(title: String, run: CallRun)] {
        let parts = runs.filter { $0.kind == .transcript }.count
        var part = 0
        return runs.map { run in
            switch run.kind {
            case .transcript:
                part += 1
                return (parts > 1 ? "Transcript, part \(part) of \(parts)" : "Transcript", run)
            case .more:
                return (parts > 1 ? "More of part \(max(1, part))" : "More of the transcript", run)
            case .summary:
                return ("Summary", run)
            case .names:
                return ("Names from the video", run)
            }
        }
    }

    /// "Gemini 4 Neon · Medium".
    static func model(_ run: CallRun) -> String {
        [run.engine?.modelName, run.effort?.title].compactMap { $0 }.joined(separator: " · ")
    }

    /// "44 s · 38:12 of audio · in 53.1k (audio 52.8k) · thinking 6.2k · answer 9.8k".
    static func details(_ run: CallRun) -> String {
        var parts = [seconds(run.seconds)]
        if let audio = run.audioSeconds { parts.append("\(Fmt.duration(audio)) of audio") }
        parts += tokens(input: run.usage?.promptTokens, audio: run.usage?.audioTokens,
                        reasoning: run.usage?.reasoningTokens, answer: run.usage?.outputTokens)
        return parts.joined(separator: " · ")
    }

    /// "1 min 4 s in all · in 63.4k · thinking 7.3k · answer 10.7k".
    static func totals(_ runs: [CallRun]) -> String {
        ([seconds(runs.seconds) + " in all"]
            + tokens(input: runs.inputTokens, audio: nil, reasoning: runs.reasoningTokens, answer: runs.answerTokens))
            .joined(separator: " · ")
    }

    /// Where the prices come from.
    static func note(_ runs: [CallRun]) -> String? {
        let providers = Set(runs.compactMap(\.provider))
        if providers == [CallRun.endpoint] { return "Prices as your endpoint reported them." }
        if !providers.isEmpty, !providers.contains(CallRun.endpoint) { return "Prices as OpenRouter charged them." }
        return nil
    }

    private static func tokens(input: Int?, audio: Int?, reasoning: Int?, answer: Int?) -> [String] {
        var parts: [String] = []
        if let input {
            parts.append(audio.map { "in \(count(input)) (audio \(count($0)))" } ?? "in \(count(input))")
        }
        if let reasoning { parts.append("thinking \(count(reasoning))") }
        if let answer { parts.append("answer \(count(answer))") }
        return parts
    }

    /// "812", "1.2k", "53.1k", "1.4M".
    static func count(_ value: Int) -> String {
        switch value {
        case ..<1000: "\(value)"
        case ..<1_000_000: String(format: "%.1fk", Double(value) / 1000)
        default: String(format: "%.1fM", Double(value) / 1_000_000)
        }
    }

    /// "44 s", "1 min 4 s".
    static func seconds(_ value: TimeInterval) -> String {
        let whole = Int(value.rounded())
        return whole < 60 ? "\(whole) s" : "\(whole / 60) min \(whole % 60) s"
    }
}
