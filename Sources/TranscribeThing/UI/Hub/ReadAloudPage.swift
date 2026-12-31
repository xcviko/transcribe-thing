import SwiftUI

/// Read Aloud: its shortcut over selected text has a Fish Audio voice read it; held, a Gemini summary of it. The voice
/// (heard here before picking), the speed, and the summary's model and level. Locked, blurred under a card that leads
/// to API Keys, until there's a Fish Audio key.
struct ReadAloudPage: View {
    @Environment(HubContext.self) private var hub
    @Environment(AppSettings.self) private var settings
    @Environment(FishAudioAccount.self) private var fish
    @Environment(WindowCoordinator.self) private var windows
    @State private var preview = VoicePreview()

    private var locked: Bool { fish.maskedKey == nil }

    /// What it does and with which keys; without a shortcut there are none to name.
    static func subtitle(_ shortcut: Shortcut?) -> String {
        guard let keys = shortcut?.compactDescription else {
            return "A voice reads the text you select in any app, or a summary of it."
        }
        return "Select text in any app and press \(keys): a voice reads it. Hold it to hear a summary instead. "
            + "\(keys) again pauses, Esc stops."
    }

    var body: some View {
        HubPage("Read Aloud", subtitle: Self.subtitle(settings.shortcuts[.readAloud])) {
            if settings.shortcuts[.readAloud] == nil {
                Button("Read aloud has no shortcut. Set one in Shortcuts.") { hub.show(.shortcuts) }
                    .buttonStyle(.plain)
                    .typeface(.callout)
                    .foregroundStyle(.accent)
            }
            HubGroup("Voice") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ForEach(ReadAloudVoice.allCases, id: \.self) { voice in
                            VoiceCard(voice: voice, isSelected: settings.readAloudVoice == voice,
                                      state: preview.state(of: voice),
                                      pick: { settings.readAloudVoice = voice },
                                      play: { preview.toggle(voice, key: fish.apiKey()) })
                        }
                    }
                    if let problem = preview.problem {
                        Text("Couldn’t play the voice. \(problem)")
                            .typeface(.callout)
                            .foregroundStyle(.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
                .animation(Theme.Motion.fade, value: preview.problem)
            }
            HubGroup("Speed") {
                SettingsRow(title: "Speed", subtitle: "The player’s speed button steps through 1× to 2×.",
                            systemImage: "gauge.with.dots.needle.67percent", iconTint: .inkSecondary) {
                    HStack(spacing: 10) {
                        Slider(value: speed, in: ReadAloudSpeed.range)
                            .frame(width: 180)
                            .accessibilityLabel("Speed")
                            .accessibilityValue(ReadAloudSpeed.label(settings.readAloudSpeed))
                        Text(ReadAloudSpeed.label(settings.readAloudSpeed))
                            .monospacedDigit()
                            .foregroundStyle(.ink)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }
            HubGroup("Summary", footer: "The text you select goes to Fish Audio; for a summary, to Gemini first, "
                + "through your Gemini provider in API Keys.") {
                SettingsGroup {
                    SettingsRow(title: "Model", subtitle: "Sums the text up before it’s read, when you hold the shortcut.",
                                systemImage: "sparkles", iconTint: .inkSecondary) {
                        HubMenuPicker(title: "Model", options: EngineID.geminiEngines,
                                      selection: summaryEngine, label: Self.modelLabel)
                    }
                    SettingsRow(title: "Reasoning", subtitle: "Higher thinks longer before the voice starts.",
                                systemImage: "brain", iconTint: .inkSecondary) {
                        HubSegmentedPicker(title: "Reasoning", options: settings.readAloudSummaryEngine.reasoningEfforts,
                                           selection: settings.readAloudSummaryEffort, label: \.title) {
                            settings.readAloudSummaryEffort = $0
                        }
                    }
                }
            }
        }
        .disabled(locked)
        .blur(radius: locked ? 3 : 0)
        .opacity(locked ? 0.45 : 1)
        .overlay {
            if locked { lockCard }
        }
        .onDisappear { preview.stop() }
    }

    private var lockCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.inkSecondary)
            Text("Read Aloud needs a Fish Audio key")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.ink)
            Text("The voices are Fish Audio’s. Add a key and this page opens.")
                .typeface(.callout)
                .foregroundStyle(.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add Key") { windows.showKey(.fishAudio) }
                .buttonStyle(PrimaryButtonStyle(size: .small))
                .padding(.top, 6)
        }
        .padding(28)
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.stroke, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
    }

    static func modelLabel(_ engine: EngineID) -> String {
        engine == .geminiNeon ? "\(engine.modelName) (Recommended)" : engine.modelName
    }

    private var speed: Binding<Double> {
        Binding(get: { settings.readAloudSpeed }, set: { settings.readAloudSpeed = ReadAloudSpeed.clamped($0) })
    }

    private var summaryEngine: Binding<EngineID> {
        Binding(get: { settings.readAloudSummaryEngine }, set: { engine in
            settings.readAloudSummaryEngine = engine
            if !engine.reasoningEfforts.contains(settings.readAloudSummaryEffort) {
                settings.readAloudSummaryEffort = .medium
            }
        })
    }
}

/// A voice to pick, with a button to hear it.
private struct VoiceCard: View {
    let voice: ReadAloudVoice
    let isSelected: Bool
    let state: VoicePreview.State
    let pick: () -> Void
    let play: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: pick) {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(isSelected ? Color.accent : Color.inkTertiary)
                    Text(voice.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.ink)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: play) {
                Group {
                    switch state {
                    case .loading: ProgressView().controlSize(.small)
                    case .playing: Image(systemName: "stop.fill")
                    case .idle: Image(systemName: "play.fill")
                    }
                }
                .font(.system(size: 11, weight: .bold))
                .frame(width: 30, height: 30)
                .background(Color.inkSecondary.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Hear the \(voice.title.lowercased()) voice")
            .accessibilityLabel(state == .playing ? "Stop" : "Hear the \(voice.title.lowercased()) voice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(HubPalette.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected ? Color.accentRing : Color.stroke, lineWidth: isSelected ? 1.5 : 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A voice heard on Read Aloud's page: a short sentence spoken by it, played as it comes in, fetched once and kept while
/// the app runs.
@MainActor @Observable
final class VoicePreview {
    enum State: Equatable { case idle, loading, playing }

    static let sample = "Привет! Так я читаю выделенный текст вслух. Hello, this is how I sound in English, too."

    private(set) var current: ReadAloudVoice?
    private(set) var loading = false
    /// Why the last sample didn't play, until something else is played or the page is left.
    private(set) var problem: String?
    /// Tests: what speaks, in place of Fish Audio.
    @ObservationIgnored var speechOverride: ((String, ReadAloudVoice, String) -> AsyncThrowingStream<Data, Error>)?
    @ObservationIgnored private var player: ReadAloudPlayer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private static var cache: [ReadAloudVoice: Data] = [:]

    func state(of voice: ReadAloudVoice) -> State {
        guard current == voice else { return .idle }
        return loading ? .loading : .playing
    }

    func toggle(_ voice: ReadAloudVoice, key: String?) {
        if current == voice {
            stop()
            return
        }
        stop()
        guard let key else { return }
        current = voice
        let player = ReadAloudPlayer()
        player.onEnded = { [weak self] in self?.stop() }
        self.player = player
        if let audio = Self.cache[voice] {
            player.append(audio)
            player.finishInput()
            player.play()
            return
        }
        loading = true
        let speech = speechOverride?(Self.sample, voice, key)
            ?? FishAudioClient().speech(text: Self.sample, voice: voice, apiKey: key)
        task = Task { [weak self] in
            var audio = Data()
            do {
                for try await piece in speech {
                    // Stopped, or the other voice picked: `player` isn't the one that plays now.
                    guard !Task.isCancelled, let self else { return }
                    audio.append(piece)
                    player.append(piece)
                    if self.loading {
                        self.loading = false
                        player.play()
                    }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.stop()
                if !(error is CancellationError) {
                    self.problem = (error as? FishAudioError)?.message ?? error.localizedDescription
                }
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard !audio.isEmpty else {
                self.stop()
                self.problem = "Fish Audio sent no sound."
                return
            }
            // Only a whole sample is kept.
            Self.cache[voice] = audio
            player.finishInput()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        current = nil
        loading = false
        problem = nil
    }
}
