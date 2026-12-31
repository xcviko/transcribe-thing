import SwiftUI

/// Dictionary's suggestions from the last check: each word to add (its spelling can be changed first) or skip, and the
/// questions about words the model couldn't place (an option, or your own spelling). Add All takes every word and every
/// question's likeliest spelling.
struct DictionarySuggestionsGroup: View {
    @Environment(DictionarySuggestions.self) private var suggestions

    var body: some View {
        HubGroup("Suggestions · \(suggestions.pending.count)", footer: footer) {
            HStack(spacing: 8) {
                Button("Skip All") { withAnimation(Theme.Motion.snappy) { suggestions.skipAll() } }
                    .buttonStyle(SecondaryButtonStyle(size: .small))
                Button("Add All") { withAnimation(Theme.Motion.snappy) { suggestions.addAll() } }
                    .buttonStyle(PrimaryButtonStyle(size: .small))
            }
        } content: {
            SettingsGroup {
                ForEach(suggestions.pending) { suggestion in
                    SuggestionRow(suggestion: suggestion)
                }
            }
        }
    }

    private var footer: String {
        guard let check = suggestions.state.lastCheck else { return "Nothing goes in until you add it." }
        var text = "\(check.engine.modelName) read your Gemini dictations"
        if let since = check.since { text += " from \(since.formatted(.dateTime.month(.abbreviated).day()))" }
        if check.secondOpinions > 0 { text += ", and GigaAM listened again" }
        return text + ". Nothing goes in until you add it."
    }
}

private struct SuggestionRow: View {
    let suggestion: DictionarySuggestion

    @Environment(DictionarySuggestions.self) private var suggestions
    @Environment(\.inNativeForm) private var inNativeForm
    @State private var editing = false
    @State private var own = ""
    /// A question's pick: an option's index, or nil for the user's own spelling.
    @State private var pick: Int? = 0
    @State private var problem: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                switch suggestion.kind {
                case .word: word
                case .question: question
                }
                Text(suggestion.why)
                    .typeface(.callout)
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if suggestion.kind == .question { options }
                if let problem {
                    Text(problem).typeface(.callout).foregroundStyle(.warning)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if suggestion.kind == .word {
                    Button {
                        editing.toggle()
                        if editing {
                            own = suggestion.word
                            fieldFocused = true
                        }
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.appQuiet)
                    .help("Change the spelling")
                    .accessibilityLabel("Change the spelling")
                }
                Button("Skip") { withAnimation(Theme.Motion.snappy) { suggestions.skip(suggestion) } }
                    .buttonStyle(.appQuiet)
                Button("Add", action: add)
                    .buttonStyle(SecondaryButtonStyle(size: .small))
                    .disabled(spelling.isEmpty)
            }
        }
        .padding(.vertical, inNativeForm ? 4 : Theme.Spacing.sm)
        .padding(.horizontal, inNativeForm ? 0 : Theme.Spacing.md)
    }

    @ViewBuilder private var word: some View {
        if editing {
            TextField("", text: $own)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .focused($fieldFocused)
                .frame(width: 240)
                .onSubmit(add)
                .accessibilityLabel("Spelling")
        } else {
            DictionaryWordChip(text: suggestion.word)
        }
    }

    private var question: some View {
        Text("Gemini wrote “\(suggestion.heard ?? "")”. What did you mean?")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.ink)
    }

    private var options: some View {
        HStack(spacing: 8) {
            ForEach(Array(suggestion.options.enumerated()), id: \.offset) { index, option in
                Button(option) { pick = index }
                    .buttonStyle(SuggestionOptionStyle(isOn: pick == index))
            }
            TextField("", text: $own, prompt: Text("Your own…"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: own) { if !own.isEmpty { pick = nil } }
                .onSubmit(add)
                .accessibilityLabel("Your own spelling")
        }
    }

    /// What Add puts in.
    private var spelling: String {
        switch suggestion.kind {
        case .word: editing ? own.trimmingCharacters(in: .whitespaces) : suggestion.word
        case .question:
            pick.flatMap { suggestion.options.indices.contains($0) ? suggestion.options[$0] : nil }
                ?? own.trimmingCharacters(in: .whitespaces)
        }
    }

    private func add() {
        guard !spelling.isEmpty else { return }
        let result = withAnimation(Theme.Motion.snappy) { suggestions.add(suggestion, as: spelling) }
        if case .invalid(let reason) = result { problem = DictionaryPage.refusal(reason) }
    }
}

/// A word as the dictionary shows it.
private struct DictionaryWordChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.ink)
            .padding(.horizontal, 11)
            .padding(.vertical, 4)
            .background(Color.inkSecondary.opacity(0.14), in: Capsule(style: .continuous))
    }
}

private struct SuggestionOptionStyle: ButtonStyle {
    var isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: isOn ? .semibold : .regular))
            .foregroundStyle(isOn ? Color.bgCanvas : Color.ink)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(isOn ? Color.ink : Color.clear, in: Capsule(style: .continuous))
            .overlay {
                if !isOn { Capsule(style: .continuous).strokeBorder(Color.strokeStrong, lineWidth: 1) }
            }
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule(style: .continuous))
    }
}

/// Dictionary → Suggestions' settings: on or off, how often (never longer than History keeps dictations), the model and
/// its level, GigaAM as a second opinion, and the last check with Check Now.
struct DictionarySuggestionSettings: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DictionarySuggestions.self) private var suggestions

    var body: some View {
        @Bindable var settings = settings
        HubGroup("Suggestions") {
            SettingsGroup {
                SettingsRow(title: "Suggest names from your Gemini dictations",
                            subtitle: "A model reads them in the background and looks for names only you know: clients, "
                                + "projects, people. One comes up here after you’ve said it in "
                                + "\(DictionarySuggestions.minDictations) dictations and Gemini kept getting it wrong. "
                                + "Nothing goes in until you add it.",
                            systemImage: "sparkles.rectangle.stack", iconTint: .inkSecondary) {
                    Toggle("", isOn: $settings.suggestsDictionaryWords)
                        .toggleStyle(.appSwitch)
                        .labelsHidden()
                }
                if settings.suggestsDictionaryWords {
                    SettingsRow(title: "Check", subtitle: periodNote, systemImage: "calendar",
                                iconTint: .inkSecondary) {
                        HubSegmentedPicker(title: "Check", options: periods, selection: suggestions.periodDays,
                                           label: Self.periodLabel) { settings.dictionaryCheckDays = $0 }
                    }
                    SettingsRow(title: "Model", subtitle: "Any Gemini in Your models. Neon finds the most.",
                                systemImage: "sparkles", iconTint: .inkSecondary) {
                        HubMenuPicker(title: "Model", options: modelOptions, selection: engine,
                                      label: ReadAloudPage.modelLabel)
                    }
                    SettingsRow(title: "Reasoning",
                                subtitle: "It runs in the background, so a long think costs time nobody waits for.",
                                systemImage: "brain", iconTint: .inkSecondary) {
                        HubSegmentedPicker(title: "Reasoning",
                                           options: settings.dictionarySuggestionEngine.reasoningEfforts,
                                           selection: settings.dictionarySuggestionEffort, label: \.title) {
                            settings.dictionarySuggestionEffort = $0
                        }
                    }
                    SettingsRow(title: "GigaAM as a second opinion",
                                subtitle: "GigaAM listens to Gemini’s dictations again, on your Mac and free. It helps tell "
                                    + "what you said where Gemini guessed; a name only GigaAM got wrong isn’t "
                                    + "suggested. Dictations made on GigaAM aren’t checked.",
                                systemImage: "ear", iconTint: .inkSecondary) {
                        Toggle("", isOn: $settings.dictionarySecondOpinion)
                            .toggleStyle(.appSwitch)
                            .labelsHidden()
                    }
                    HStack(spacing: 12) {
                        Text(statusLine)
                            .typeface(.callout)
                            .foregroundStyle(suggestions.lastError == nil ? Color.inkSecondary : Color.warning)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if suggestions.isChecking {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Check Now") { suggestions.check() }
                                .buttonStyle(SecondaryButtonStyle(size: .small))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var periods: [Int] { DictionarySuggestions.periods(historyDays: settings.autoDeleteHistoryDays) }

    static func periodLabel(_ days: Int) -> String { days == 1 ? "Every day" : "Every week" }

    private var periodNote: String {
        let days = settings.autoDeleteHistoryDays
        guard days > 0 else { return "History keeps your dictations, so either works." }
        return "Never longer than History keeps dictations: \(days == 1 ? "1 day" : "\(days) days"), set in General."
    }

    private var modelOptions: [EngineID] {
        let current = settings.dictionarySuggestionEngine
        return EngineID.geminiEngines.filter {
            $0 == current || settings.lineup.order.contains(ModelChoice(engine: $0))
        }
    }

    private var engine: Binding<EngineID> {
        Binding(get: { settings.dictionarySuggestionEngine }, set: { engine in
            settings.dictionarySuggestionEngine = engine
            if !engine.reasoningEfforts.contains(settings.dictionarySuggestionEffort) {
                settings.dictionarySuggestionEffort = .high
            }
        })
    }

    private var statusLine: String {
        if suggestions.isChecking { return "Checking your dictations…" }
        if let error = suggestions.lastError { return "The last check didn’t finish. \(error)" }
        var parts: [String] = []
        if let check = suggestions.state.lastCheck {
            let date = check.date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            parts.append("Last check \(date)")
            parts.append(check.found == 1 ? "1 suggestion" : "\(check.found) suggestions")
            if let cost = check.costUSD { parts.append(Fmt.usd(cost)) }
        }
        if let next = suggestions.nextCheck {
            parts.append("next \(next.formatted(.dateTime.month(.abbreviated).day()))")
        }
        var line = parts.joined(separator: " · ")
        if suggestions.state.lastCheck == nil { line += ". What a check costs shows after the first one." }
        return line
    }
}
