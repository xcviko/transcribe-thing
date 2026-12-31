import AppKit
import SwiftUI

/// The key a page asks API Keys to focus (`WindowCoordinator.showKey`).
enum KeyFocus: Hashable, Sendable {
    /// The OpenRouter key, or the endpoint's fields: Gemini's provider's.
    case openRouter, endpoint
    case fishAudio
}

/// Every key in one place: Gemini's provider (OpenRouter or the user's endpoint) and Fish Audio's, which Read Aloud
/// needs.
struct APIKeysPage: View {
    @Environment(HubContext.self) private var hub
    @Environment(WindowCoordinator.self) private var windows
    @Environment(FishAudioAccount.self) private var fish

    @State private var openRouterFocus = 0
    @State private var endpointFocus = 0
    @State private var fishFocus = 0

    var body: some View {
        ScrollViewReader { proxy in
            HubPage("API Keys") {
                APIKeysGroup(keyFocusRequest: openRouterFocus, endpointFocusRequest: endpointFocus)
                HubGroup("Fish Audio") {
                    SettingsGroup {
                        FishAudioKeyRow(focusRequest: fishFocus)
                            .id(KeyFocus.fishAudio)
                    }
                }
            }
            .onChange(of: windows.keyFocusRequest, initial: true) {
                guard let key = windows.keyFocus else { return }
                windows.keyFocus = nil
                Task { @MainActor in
                    // After the page is laid out, or there's nothing to scroll to yet.
                    try? await Task.sleep(for: .milliseconds(80))
                    withAnimation(Theme.Motion.expand) {
                        switch key {
                        case .openRouter: proxy.scrollTo(ModelsAnchor.key, anchor: .top)
                        case .endpoint: proxy.scrollTo(ModelsAnchor.proxy, anchor: .top)
                        case .fishAudio: proxy.scrollTo(KeyFocus.fishAudio, anchor: .top)
                        }
                    }
                    switch key {
                    case .openRouter: openRouterFocus += 1
                    case .endpoint: endpointFocus += 1
                    case .fishAudio: fishFocus += 1
                    }
                }
            }
        }
        .task {
            guard hub.presence.isShowing(.apiKeys) else { return }
            hub.account.refreshIfStale(maxAge: 300)
            hub.proxy.refreshIfStale(maxAge: 300)
            fish.refreshIfStale(maxAge: 300)
        }
    }
}

/// The Fish Audio key: masked with Replace and Remove, or a field to paste one, and what Fish Audio said about it.
struct FishAudioKeyRow: View {
    var focusRequest: Int

    @Environment(HubContext.self) private var hub
    @Environment(FishAudioAccount.self) private var account
    @Environment(\.inNativeForm) private var inNativeForm
    @State private var replacing = false
    @State private var draft = ""
    @State private var saving = false
    @State private var confirmingRemoval = false
    @FocusState private var fieldFocused: Bool

    static let keysURL = URL(string: "https://fish.audio/app/api-keys/")!

    private var showsField: Bool { account.maskedKey == nil || replacing }
    private var draftTrimmed: String { OpenRouterAccount.sanitize(draft) }
    private var draftLooksValid: Bool { draftTrimmed.count >= 16 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if showsField { field } else { storedKey }
            statusLine
        }
        .keysRowPadding(inNativeForm: inNativeForm)
        .keyRemovalAlert("Remove the Fish Audio key?", message: "Read Aloud stops working until you add one.",
                         isPresented: $confirmingRemoval) { account.removeKey() }
        .onChange(of: focusRequest) {
            if account.maskedKey != nil, account.status == .invalid { replacing = true }
            fieldFocused = true
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "speaker.wave.2.fill", tint: .inkSecondary, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Fish Audio")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.ink)
                Text("Read Aloud’s voices. Free within fair use, while Fish Audio offers it.")
                    .typeface(.callout)
                    .foregroundStyle(.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                hub.open(Self.keysURL)
            } label: {
                HStack(spacing: 3) {
                    Text("Get a Key")
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
                }
            }
            .buttonStyle(.appQuiet)
        }
    }

    private var storedKey: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.inkTertiary)
                Text(account.maskedKey ?? "")
                    .typeface(.mono)
                    .foregroundStyle(.ink)
                    .textSelection(.disabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(HubPalette.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.stroke, lineWidth: 1)
            }
            Button("Replace") {
                replacing = true
                fieldFocused = true
            }
            .buttonStyle(SecondaryButtonStyle(size: .small))
            Button("Remove") { confirmingRemoval = true }
            .buttonStyle(SecondaryButtonStyle(size: .small, isDestructive: true))
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            SecureField("", text: $draft)
                .textFieldStyle(.plain)
                .fieldPlaceholder("Paste your Fish Audio key", isShown: draft.isEmpty)
                .typeface(.mono)
                .foregroundStyle(.ink)
                .focused($fieldFocused)
                .onSubmit(save)
                .accessibilityLabel("Fish Audio API key")
                .padding(.horizontal, 11)
                .frame(height: 32)
                .background(HubPalette.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(fieldFocused ? Color.accentRing : Color.strokeStrong,
                                      lineWidth: fieldFocused ? 1.5 : 1)
                }
            Button("Paste", action: paste)
                .buttonStyle(SecondaryButtonStyle(size: .small))
            if saving {
                ProgressView().controlSize(.small).frame(width: 52)
            } else {
                Button("Save", action: save)
                    .buttonStyle(PrimaryButtonStyle(size: .small))
                    .disabled(!draftLooksValid)
            }
            if account.maskedKey != nil {
                Button("Cancel") {
                    replacing = false
                    draft = ""
                }
                .buttonStyle(.appQuiet)
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch account.status {
        case .missing:
            status("key.slash", .inkTertiary, "No key yet. Read Aloud is locked without one.")
        case .checking:
            HStack(spacing: 7) {
                ProgressView().controlSize(.mini)
                Text("Checking key…").typeface(.callout).foregroundStyle(.inkSecondary)
            }
        case .works(let info):
            status("checkmark.circle.fill", .success, worksText(info))
        case .invalid:
            HStack(spacing: 8) {
                status("xmark.octagon.fill", .danger, "Fish Audio didn’t accept this key. Copy it again from fish.audio.")
                checkAgain
            }
        case .cantSpeak:
            HStack(spacing: 8) {
                status("exclamationmark.triangle.fill", .warning,
                       "This key can’t make speech. Give it the Text to Speech scope, or make a new one.")
                checkAgain
            }
        case .offline:
            status("wifi.slash", .inkTertiary, "No connection. We’ll check the key when Read Aloud needs it.")
        case .failed(let message):
            HStack(spacing: 8) {
                status("exclamationmark.circle.fill", .warning, "Couldn’t check the key. \(message)")
                checkAgain
            }
        }
    }

    private func worksText(_ info: FishKeyInfo) -> String {
        guard let remaining = info.spendRemaining else { return "Works" }
        return "Works · \(Fmt.usd(remaining)) left this period"
    }

    private var checkAgain: some View {
        Button("Check Again") {
            let account = account
            Task { await account.validate() }
        }
        .buttonStyle(.appQuiet)
        .fixedSize()
    }

    private func status(_ symbol: String, _ tint: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .typeface(.callout)
                .foregroundStyle(tint == .danger ? Color.danger : Color.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func paste() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        draft = OpenRouterAccount.sanitize(text)
        if draftLooksValid { save() }
    }

    private func save() {
        guard draftLooksValid, !saving else { return }
        let key = draftTrimmed
        let account = account
        saving = true
        Task { @MainActor in
            await account.setKey(key)
            saving = false
            draft = ""
            if account.maskedKey != nil { replacing = false }
        }
    }
}
