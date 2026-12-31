import AppKit
import SwiftUI

/// Software Update, startup, the pill and sounds, how text is pasted, History's Auto-delete, permissions, About, and
/// the logs to send when something breaks.
struct GeneralPage: View {
    @Environment(HubContext.self) private var hub
    @Environment(AppSettings.self) private var settings
    @Environment(LaunchAtLogin.self) private var launchAtLogin
    @Environment(PermissionsCenter.self) private var permissions
    @Environment(HistoryStore.self) private var history

    @State private var loginError: String?
    @State private var confirmingClear = false
    /// What the recordings take on disk, once measured.
    @State private var recordingsBytes: Int64?
    /// An Auto-delete period that would delete entries at once, waiting for the user to confirm it.
    @State private var pendingAutoDelete: Int?

    var body: some View {
        @Bindable var settings = settings
        HubPage("General") {
            // As System Settings → General opens: what this app is, then Software Update.
            Section {
                AboutCard()
                SoftwareUpdateRow()
            }
            HubGroup("You", footer: "Home greets you by it, and call transcripts name you with it. Empty: "
                     + "your Mac account’s name.") {
                SettingsGroup {
                    SettingsRow(title: "Your name", systemImage: "person.crop.circle", iconTint: .inkSecondary) {
                        TextField("Your name", text: $settings.userName, prompt: Text(AppSettings.macFirstName ?? "Name"))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 220)
                    }
                }
            }
            HubGroup("Startup") {
                SettingsGroup {
                    SettingsRow(title: "Open \(Brand.name) at login", subtitle: loginSubtitle, systemImage: "power",
                                iconTint: .inkSecondary) {
                        HStack(spacing: 10) {
                            if launchAtLogin.requiresApproval {
                                Button("Open Login Items") { launchAtLogin.openLoginItemsSettings() }
                                    .buttonStyle(.appQuiet)
                            }
                            Toggle("", isOn: openAtLogin)
                                .toggleStyle(.appSwitch)
                                .labelsHidden()
                        }
                    }
                    SettingsRow(title: "Show \(Brand.name) in the Dock", systemImage: "dock.rectangle",
                                iconTint: .inkSecondary) {
                        Toggle("", isOn: showInDock)
                            .toggleStyle(.appSwitch)
                            .labelsHidden()
                    }
                }
            }
            HubGroup("Pill & Sounds") {
                SettingsGroup {
                    pillRow
                    SettingsRow(title: "Hints above the pill",
                                subtitle: "The model’s name when you switch, and tips about the keys.",
                                systemImage: "text.bubble", iconTint: .inkSecondary) {
                        Toggle("", isOn: $settings.showsPillHints)
                            .toggleStyle(.appSwitch)
                            .labelsHidden()
                    }
                    SettingsRow(title: "Play sounds", systemImage: settings.soundsEnabled ? "speaker.wave.2" : "speaker.slash",
                                iconTint: .inkSecondary) {
                        Toggle("", isOn: playSounds)
                            .toggleStyle(.appSwitch)
                            .labelsHidden()
                    }
                }
            }
            HubGroup("Pasting", footer: "A rule applies to text from the models checked, held or hands-free alike.") {
                HoldPasteRow()
                PasteWrittenRow()
                ModelRules(rules: [
                    .init(title: "Add a space after the text", symbol: "space", models: $settings.modelsAddingSpace),
                    .init(title: "Remove the final period", symbol: "delete.backward",
                          models: $settings.modelsRemovingFinalPeriod),
                ])
            }
            HubGroup("Translate", footer: "Translate writes your dictation in the other language, on Gemini. Any other "
                        + "language comes out in the second one.") {
                SettingsGroup {
                    SettingsRow(title: "Translate between", systemImage: "translate", iconTint: .inkSecondary) {
                        HStack(spacing: 8) {
                            HubMenuPicker(title: "First language", options: TranslationLanguage.allCases,
                                          selection: language(\.first), label: \.name)
                            Text("and")
                                .typeface(.callout)
                                .foregroundStyle(.inkSecondary)
                            HubMenuPicker(title: "Second language", options: TranslationLanguage.allCases,
                                          selection: language(\.second), label: \.name)
                        }
                    }
                }
            }
            CallsSettingsGroup()
            BrowserExtensionGroup()
            HubGroup("History") {
                SettingsGroup {
                    SettingsRow(title: "Auto-delete history", systemImage: "clock.arrow.circlepath",
                                iconTint: .inkSecondary) {
                        HubMenuPicker(title: "Auto-delete history", options: AutoDeleteChoice.days,
                                      selection: autoDeleteDays, label: AutoDeleteChoice.label)
                    }
                    CallsAutoDeleteRow()
                    SettingsRow(title: "Clear history", subtitle: clearSubtitle,
                                systemImage: "trash", iconTint: .danger) {
                        Button("Delete All…") { confirmingClear = true }
                            .buttonStyle(SecondaryButtonStyle(size: .small, isDestructive: true))
                            .disabled(history.entries.isEmpty)
                    }
                }
            }
            HubGroup("Permissions") {
                SettingsGroup {
                    PermissionRow(title: "Microphone", symbol: "mic.fill", state: permissions.microphone) {
                        if permissions.microphone == .notDetermined {
                            let permissions = permissions
                            Task { _ = await permissions.requestMicrophone() }
                        } else {
                            permissions.open(.microphone)
                        }
                    }
                    PermissionRow(title: "Accessibility", subtitle: accessibilitySubtitle,
                                  symbol: "accessibility", state: permissions.accessibility) {
                        if permissions.accessibility == .granted || permissions.accessibilityLikelyStale {
                            permissions.open(.accessibility)
                        } else {
                            permissions.requestAccessibility()
                        }
                    }
                }
            }
            HubGroup("Troubleshooting") {
                SettingsGroup {
                    LogsRow()
                }
            }
            HubGroup("Experimental") {
                SettingsGroup {
                    RaceRequestsRow()
                    ModelRules(rules: [.init(title: "Russian keyboard after pasting Russian", symbol: "keyboard",
                                             models: $settings.modelsTurningKeyboardRussian)])
                    if !settings.modelsTurningKeyboardRussian.isEmpty { KeyboardReturnRow() }
                }
            }
        }
        // Approval in Login Items (or removal there) happens outside transcribe-thing.
        .onAppear { launchAtLogin.refresh() }
        .onDisappear { loginError = nil }
        .task(id: [history.entries.count, history.compressedRecordings]) {
            recordingsBytes = await history.recordingsByteCount()
        }
        .confirmationDialog("Delete all transcripts and recordings?", isPresented: $confirmingClear) {
            Button("Delete Everything", role: .destructive) {
                withAnimation(Theme.Motion.collapse) { history.clearAll() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can’t be undone.")
        }
        .confirmationDialog(autoDeleteQuestion, isPresented: confirmingAutoDelete) {
            Button("Delete", role: .destructive) {
                guard let days = pendingAutoDelete else { return }
                pendingAutoDelete = nil
                withAnimation(Theme.Motion.collapse) { settings.autoDeleteHistoryDays = days }
            }
            Button("Cancel", role: .cancel) { pendingAutoDelete = nil }
        } message: {
            Text("Their recordings go too. This can’t be undone.")
        }
    }

    /// One language of Translate's pair. Picking the one the other side has swaps them, so the two always differ.
    private func language(_ side: WritableKeyPath<TranslationPair, TranslationLanguage>) -> Binding<TranslationLanguage> {
        let settings = settings
        return Binding(get: { settings.translationPair[keyPath: side] }, set: { language in
            var pair = settings.translationPair
            let other: WritableKeyPath<TranslationPair, TranslationLanguage> = side == \.first ? \.second : \.first
            if pair[keyPath: other] == language { pair[keyPath: other] = pair[keyPath: side] }
            pair[keyPath: side] = language
            settings.translationPair = pair
        })
    }

    /// Auto-delete's period. One that deletes transcripts right away asks first (as Delete All does); a longer one,
    /// or Never, takes effect at once.
    private var autoDeleteDays: Binding<Int> {
        let settings = settings, history = history
        return Binding(get: { settings.autoDeleteHistoryDays }, set: { days in
            let expired = history.expiredEntries(afterDays: days).count
            if AutoDeleteChoice.confirmation(count: expired, days: days) != nil {
                pendingAutoDelete = days
            } else {
                settings.autoDeleteHistoryDays = days
            }
        })
    }

    private var autoDeleteQuestion: String {
        pendingAutoDelete.flatMap { days in
            AutoDeleteChoice.confirmation(count: history.expiredEntries(afterDays: days).count, days: days)
        } ?? "Delete older transcripts?"
    }

    private var confirmingAutoDelete: Binding<Bool> {
        Binding(get: { pendingAutoDelete != nil }, set: { if !$0 { pendingAutoDelete = nil } })
    }

    /// "Deletes 1,204 transcripts and their recordings (2.3 GB).", the size once it's known.
    /// "10 transcripts · 12 MB".
    private var clearSubtitle: String {
        guard !history.entries.isEmpty else { return "Empty" }
        let size = recordingsBytes.flatMap { $0 > 0 ? " · \(Fmt.bytes($0))" : nil } ?? ""
        return "\(Fmt.number(history.entries.count)) transcripts\(size)"
    }

    private var pillRow: some View {
        SettingsRow(title: "Show the pill", systemImage: "capsule", iconTint: .inkSecondary) {
            HubSegmentedPicker(title: "Show the pill", options: PillMode.allCases, selection: settings.pillMode,
                               label: \.title) { mode in
                settings.pillMode = mode
            }
        }
    }

    private var playSounds: Binding<Bool> {
        Binding(get: { settings.soundsEnabled }, set: { on in
            settings.soundsEnabled = on
            // Turning sounds on plays one, so you hear what you chose.
            if on, !hub.isPreview { hub.sounds.play(.start) }
        })
    }

    private var openAtLogin: Binding<Bool> {
        Binding(get: { launchAtLogin.isEnabled }, set: { on in
            do {
                try launchAtLogin.set(on)
                loginError = nil
            } catch {
                loginError = error.localizedDescription
            }
        })
    }

    private var showInDock: Binding<Bool> {
        // The Hub itself keeps the Dock icon while it is open; the coordinator applies this when it closes.
        Binding(get: { settings.showDockIcon }, set: { settings.showDockIcon = $0 })
    }

    /// Only what needs doing: an error, or the approval macOS waits for.
    private var loginSubtitle: String? {
        if let loginError { return loginError }
        if launchAtLogin.requiresApproval { return "Waiting for your approval in Login Items." }
        return nil
    }

    private var accessibilitySubtitle: String? {
        if permissions.accessibility != .granted && permissions.accessibilityLikelyStale {
            return "\(Brand.name) was updated. Remove it from the list, then add it back."
        }
        return nil
    }
}

/// Opens General › Software Update, like the row in System Settings: what's new at a glance, a red badge while
/// an update waits (with reminders on), and a chevron.
private struct SoftwareUpdateRow: View {
    @Environment(HubContext.self) private var hub
    @Environment(UpdateCenter.self) private var updates

    /// A row that opens a pane, as System Settings' do: the whole row and its chevron. Not a Button around the row,
    /// which a form draws as a control of its own.
    var body: some View {
        SettingsRow(title: "Software Update", subtitle: UpdateFormat.summary(updates, now: hub.now),
                    systemImage: HubSection.softwareUpdate.symbolName,
                    iconTint: updates.showsBadge ? .accent : .inkSecondary) {
            HStack(spacing: 8) {
                if updates.showsBadge {
                    CountBadge(count: 1)
                }
                Button {
                    hub.show(.softwareUpdate)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open Software Update")
            }
        }
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { hub.show(.softwareUpdate) }
        }
    }
}

/// Export Logs…: what the app did over the last days (`DiagnosticLog`), in one file on the Desktop, shown in Finder,
/// for the user to send when something breaks. A failure says why in a notice.
private struct LogsRow: View {
    @Environment(HubContext.self) private var hub
    @State private var isExporting = false

    var body: some View {
        SettingsRow(title: "Logs", subtitle: "Your dictations, selected text and key are never in them.",
                    systemImage: "doc.text.magnifyingglass", iconTint: .inkSecondary) {
            Button("Export Logs…", action: export)
                .buttonStyle(SecondaryButtonStyle(size: .small))
                .disabled(isExporting)
        }
    }

    private func export() {
        guard !hub.isPreview, !isExporting else { return }
        isExporting = true
        let hub = hub
        Task {
            defer { isExporting = false }
            do {
                let url = try await hub.diagnostics.exportLogs()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                hub.toasts.post(Self.failureNotice(error))
            }
        }
    }

    /// The Desktop needs the user's yes the first time (Files & Folders); anything else says what went wrong.
    static func failureNotice(_ error: Error) -> Notice {
        let ns = error as NSError
        let denied = ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteNoPermissionError
        return Notice(dedupeKey: "logs.export", style: .error, symbol: "exclamationmark.triangle.fill",
                      title: "Couldn’t save the logs",
                      body: denied
                          ? "Allow \(Brand.name) to use your Desktop in System Settings › Privacy & Security › "
                              + "Files & Folders, then try again."
                          : error.localizedDescription,
                      lifetime: .seconds(10), sound: .error)
    }
}

private struct PermissionRow: View {
    var title: String
    var subtitle: String?
    var symbol: String
    var state: PermissionState
    var action: () -> Void

    /// Icon and status share one tone. Off is red, like Home's attention card for the same problem.
    private var tone: Color {
        switch state {
        case .granted: .success
        case .denied: .danger
        case .notDetermined: .warning
        }
    }

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle, systemImage: symbol,
                    iconTint: tone) {
            HStack(spacing: 10) {
                switch state {
                case .granted:
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Allowed")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.success)
                    Button("Open Settings", action: action)
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                case .denied:
                    Text("Off")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tone)
                    Button("Open Settings", action: action)
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                case .notDetermined:
                    Text("Not set up")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tone)
                    Button("Allow", action: action)
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                }
            }
        }
    }
}

private struct AboutCard: View {
    @Environment(HubContext.self) private var hub
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Card {
            HStack(alignment: .center, spacing: 14) {
                AppIconMark(size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(Brand.name)
                        .font(.system(size: 20, weight: .semibold, design: .serif))
                        .foregroundStyle(.ink)
                    Text(hub.versionLine.replacingOccurrences(of: "\(Brand.name) ", with: "Version "))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.inkSecondary)
                }
                Spacer(minLength: 8)
                Button {
                    settings.onboardingStep = OnboardingStepIndex.welcome
                    hub.windows.showOnboarding()
                } label: {
                    Label("Replay Onboarding", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(SecondaryButtonStyle(size: .small))
            }
        }
    }
}

/// General → Pasting → "Hold the paste after a click" (`AppSettings.holdsPasteAfterClick`): a click away while a
/// dictation is processed puts its text on a card instead of pasting it.
private struct HoldPasteRow: View {
    @Environment(AppSettings.self) private var settings

    static let help = "After you stop dictating and before the text is pasted, a click anywhere outside "
        + "\(Brand.name), left or right button, or a switch to another app means you’ve moved on. The pill’s outline "
        + "turns dashed, and the text comes up on a card to paste or copy instead; click the pill to paste it after all. "
        + "Send turns off for that dictation. Clicks while you’re still recording, and clicks on the pill, its cards or "
        + "the app’s windows, don’t count. Turned off, the text is pasted wherever you are, but Send still turns off."

    var body: some View {
        @Bindable var settings = settings
        SettingsRow(title: "Hold the paste after a click",
                    subtitle: "Click elsewhere or switch apps before it’s pasted, and the text waits on a card.",
                    systemImage: "cursorarrow.click", iconTint: .inkSecondary) {
            HStack(spacing: 10) {
                InfoHint(text: Self.help)
                Toggle("", isOn: $settings.holdsPasteAfterClick)
                    .toggleStyle(.appSwitch)
                    .labelsHidden()
            }
        }
    }
}

/// General → Pasting → "Paste Instruct's text right away" (`AppSettings.pastesWrittenText`): off, Instruct's text comes
/// up on a card to read first.
private struct PasteWrittenRow: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        SettingsRow(title: "Paste Instruct’s text right away",
                    subtitle: "Off, it comes up on a card with what Gemini changed, to paste or copy.",
                    systemImage: "pencil", iconTint: .inkSecondary) {
            Toggle("", isOn: $settings.pastesWrittenText)
                .toggleStyle(.appSwitch)
                .labelsHidden()
        }
    }
}

/// Rules picked for each model (General → Pasting, and Experimental's keyboard) as a table: a rule a row, a column for each
/// model, a checkbox where they cross. A rule applies to text from a checked model, held or hands-free alike.
private struct ModelRules: View {
    struct Rule {
        var title: String
        var symbol: String
        var models: Binding<Set<ModelChoice>>
    }

    let rules: [Rule]

    @Environment(AppSettings.self) private var settings

    var body: some View {
        // Many models don't fit a window of the default width with each symbol beside its name: there the symbol goes
        // above the name, which makes each column as narrow as its name. In the narrowest window even that is too
        // wide: the columns move closer, their names get a point smaller and the rules wrap sooner.
        ViewThatFits(in: .horizontal) {
            table(.wide)
            table(.stacked)
            table(.tight)
        }
        .padding(.vertical, 2)
    }

    /// How much room the table takes, from the most to the least.
    private enum Layout {
        /// Each symbol beside its name.
        case wide
        /// Each symbol above its name.
        case stacked
        /// Stacked, the columns closer together, their names a point smaller and the rules wrapping sooner: the
        /// narrowest window.
        case tight

        var stacksHeaders: Bool { self != .wide }
        var columnSpacing: CGFloat { self == .tight ? 8 : 14 }
        /// The columns' names and symbols.
        var headerFontSize: CGFloat { self == .tight ? 10 : 11 }
        /// A rule's title wraps to two lines rather than get narrower than this.
        var ruleMinWidth: CGFloat { self == .tight ? 92 : 110 }
    }

    private func table(_ layout: Layout) -> some View {
        let order = settings.lineup.order
        return Grid(alignment: .center, horizontalSpacing: layout.columnSpacing, verticalSpacing: 12) {
            GridRow(alignment: .bottom) {
                Color.clear
                    .gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(order) { choice in
                    columnHeader(choice.shortName, symbol: choice.symbolName, layout: layout)
                        .help(choice.title)
                }
            }
            ForEach(rules, id: \.title) { row in
                rule(row.title, symbol: row.symbol, order: order, layout: layout, models: row.models)
            }
        }
    }

    /// The symbol beside the name, or above it (`Layout.stacksHeaders`), at the layout's size.
    private func columnHeader(_ title: String, symbol: String, layout: Layout) -> some View {
        Group {
            if layout.stacksHeaders {
                VStack(spacing: 3) {
                    Image(systemName: symbol)
                    Text(title)
                }
            } else {
                Label(title, systemImage: symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
        .font(.system(size: layout.headerFontSize, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
    }

    private func rule(_ title: String, symbol: String, order: [ModelChoice], layout: Layout,
                      models: Binding<Set<ModelChoice>>) -> some View {
        GridRow {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.inkSecondary)
                    .frame(width: 28, height: 28)
                    .background(Color.inkSecondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                // Six models' columns leave a narrow window little room: the rule wraps rather than cut off.
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: layout.ruleMinWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
            .gridColumnAlignment(.leading)
            ForEach(order) { choice in
                check(models, choice, label: "\(choice.shortName): \(title)")
            }
        }
    }

    private func check<Value: Hashable>(_ set: Binding<Set<Value>>, _ value: Value, label: String) -> some View {
        Toggle(label, isOn: Binding(get: { set.wrappedValue.contains(value) }, set: { on in
            if on { set.wrappedValue.insert(value) } else { set.wrappedValue.remove(value) }
        }))
        .toggleStyle(.checkbox)
        .labelsHidden()
    }
}

/// General → Calls: whether calls are noticed (and asked about), where, the model their transcripts go to and how long
/// it thinks, the permission their other side needs, and the apps and sites calls are noticed in.
struct CallsSettingsGroup: View {
    @Environment(HubContext.self) private var hub
    @Environment(AppSettings.self) private var settings
    /// Why the last app picked under Add App… wasn't added.
    @State private var appNote: String?
    /// What macOS says about recording other apps' sound, read as the row comes up and each time the app is back in
    /// front: it's changed in System Settings, and nothing tells the app.
    @State private var systemAudio = SystemAudioPermission.Status.unknown

    var body: some View {
        @Bindable var settings = settings
        HubGroup("Calls", footer: CallsCopy.settingsFooter) {
            SettingsGroup {
                SettingsRow(title: "Record calls", subtitle: modeSubtitle, systemImage: "phone",
                            iconTint: .inkSecondary) {
                    HubMenuPicker(title: "Record calls", options: CallRecordingMode.pickerOrder,
                                  selection: $settings.callRecording, label: \.title)
                }
                SettingsRow(title: "Transcribe calls", subtitle: CallsCopy.transcriptionSubtitle(settings.callTranscription),
                            systemImage: "text.badge.checkmark", iconTint: .inkSecondary) {
                    HubMenuPicker(title: "Transcribe calls", options: CallTranscriptionMode.allCases,
                                  selection: $settings.callTranscription, label: \.title)
                }
                SettingsRow(title: "Show call notices",
                            subtitle: "A brief note above the pill when a call is noticed, when you mute or unmute, "
                                + "and when it ends.",
                            systemImage: "text.bubble", iconTint: .inkSecondary) {
                    Toggle("", isOn: $settings.showsCallNotices)
                        .toggleStyle(.appSwitch)
                        .labelsHidden()
                }
                SettingsRow(title: "Model", subtitle: CallsCopy.modelSubtitle(settings.callEngine),
                            systemImage: "sparkles", iconTint: .inkSecondary) {
                    HubMenuPicker(title: "Model", options: settings.callModelOptions,
                                  selection: $settings.callEngine, label: \.modelName)
                }
                SettingsRow(title: "Reasoning", subtitle: CallsCopy.reasoningSubtitle(settings.callModel),
                            systemImage: "brain", iconTint: .inkSecondary) {
                    HubMenuPicker(title: "Reasoning", options: settings.callEngine.reasoningEfforts,
                                  selection: callReasoning, label: \.title)
                }
                SettingsRow(title: "System Audio Recording",
                            subtitle: systemAudioSubtitle,
                            systemImage: "speaker.wave.2",
                            iconTint: systemAudio == .denied ? .danger : .inkSecondary) {
                    Button("Open Settings") { hub.openSettings(.systemAudio) }
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                }
                .onAppear { systemAudio = SystemAudioPermission.current() }
                .onDisappear { appNote = nil }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    systemAudio = SystemAudioPermission.current()
                }
                SettingsRow(title: "Apps", subtitle: appNote ?? CallsCopy.appsSubtitle, systemImage: "macwindow",
                            iconTint: .inkSecondary) {
                    Button("Add App…") { addApp() }
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                }
                ForEach(settings.callSources.apps) { app in
                    CallSourceRow(name: app.name, detail: "App", bundleID: app.bundleID) {
                        settings.stopRecordingCalls(in: app.bundleID)
                    }
                }
                SettingsRow(title: "Sites", subtitle: CallsCopy.sitesSubtitle(empty: settings.callSources.sites.isEmpty),
                            systemImage: "globe", iconTint: .inkSecondary)
                ForEach(settings.callSources.sites, id: \.self) { site in
                    CallSourceRow(name: site, detail: "Site, in Chrome", bundleID: nil) {
                        settings.stopRecordingCalls(onSite: site)
                    }
                }
            }
        }
    }

    /// The call model's own level for calls, the one calls go at. Each model keeps its own, apart from its dictation
    /// level in Models: switching models shows the other's.
    private var callReasoning: Binding<ReasoningEffort> {
        let settings = settings
        return Binding(get: { settings.callModel.effort },
                       set: { settings.callReasoningEfforts[settings.callEngine] = $0 })
    }

    /// Add App…: an app picked in Applications joins the list. A browser doesn't: its calls go by site.
    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        panel.message = "Calls in the app you choose are noticed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        guard let bundleID = Bundle(url: url)?.bundleIdentifier, CallDenylist.entry(for: bundleID) == nil else {
            appNote = CallsCopy.notAnApp(name)
            return
        }
        if CallAppKind.of(bundleID) == .browser {
            appNote = CallsCopy.browserPicked
        } else if settings.recordCalls(in: CallSources.App(bundleID: bundleID, name: name)) {
            appNote = nil
        } else {
            appNote = CallsCopy.alreadyListed(name)
        }
    }

    private var systemAudioSubtitle: String {
        switch systemAudio {
        case .authorized: "Allowed: the app records the other side of a call."
        case .denied: "Not allowed: the other side of a call comes out silent. Turn it on in Privacy & Security."
        case .unknown: "Lets the app record the other side of a call. macOS asks the first time a call is recorded."
        }
    }

    private var modeSubtitle: String {
        switch settings.callRecording {
        case .off: "Only Start Call Recording in the menu bar records."
        case .ask: settings.callTranscription == .onClick
            ? "A call is recorded, and you’re asked whether to keep it."
            : "A call is recorded, and you’re asked whether to transcribe it."
        case .automatic: settings.callTranscription == .onClick
            ? "Every call is recorded and kept."
            : "Every call is recorded and transcribed."
        }
    }
}

/// General → History → Auto-delete calls: how long calls stay, apart from History's dictations. A period that deletes
/// calls right away asks first; a longer one, or Never, takes effect at once.
private struct CallsAutoDeleteRow: View {
    @Environment(AppSettings.self) private var settings
    @Environment(CallStore.self) private var calls
    /// A period that would delete calls at once, waiting for the user to confirm it.
    @State private var pending: Int?

    var body: some View {
        SettingsRow(title: "Auto-delete calls", subtitle: CallsCopy.autoDeleteSubtitle,
                    systemImage: "phone.badge.waveform", iconTint: .inkSecondary) {
            HubMenuPicker(title: "Auto-delete calls", options: AutoDeleteChoice.days, selection: days,
                          label: AutoDeleteChoice.label)
        }
        .confirmationDialog(question, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button("Delete", role: .destructive) {
                guard let days = pending else { return }
                pending = nil
                withAnimation(Theme.Motion.collapse) { settings.autoDeleteCallsDays = days }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("Their audio, transcripts and summaries go too. This can’t be undone.")
        }
    }

    private var days: Binding<Int> {
        let settings = settings, calls = calls
        return Binding(get: { settings.autoDeleteCallsDays }, set: { days in
            if AutoDeleteChoice.confirmation(count: calls.expiredCalls(afterDays: days).count, days: days,
                                             noun: "call") != nil {
                pending = days
            } else {
                settings.autoDeleteCallsDays = days
            }
        })
    }

    private var question: String {
        pending.flatMap { days in
            AutoDeleteChoice.confirmation(count: calls.expiredCalls(afterDays: days).count, days: days, noun: "call")
        } ?? ""
    }
}

/// One app or site under General → Calls: its icon, its name, what it is, and − to stop noticing its calls.
private struct CallSourceRow: View {
    var name: String
    var detail: String
    /// The app's, for its icon; nil for a site.
    var bundleID: String?
    var onRemove: () -> Void
    @Environment(\.inNativeForm) private var inNativeForm

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            icon
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(detail)
                    .typeface(.callout)
                    .foregroundStyle(.inkSecondary)
            }
            Spacer(minLength: Theme.Spacing.md)
            Button(action: onRemove) {
                Image(systemName: "minus")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 22, height: 22)
                    .background(Color.inkSecondary.opacity(0.12), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.inkSecondary)
            .help("Stop noticing calls in \(name)")
            .accessibilityLabel("Remove \(name)")
        }
        .padding(.horizontal, inNativeForm ? 0 : Theme.Spacing.md)
        .padding(.vertical, inNativeForm ? 2 : Theme.Spacing.sm)
        .frame(minHeight: inNativeForm ? 0 : 48)
    }

    @ViewBuilder
    private var icon: some View {
        if let bundleID, let image = CallAppIcons.image(for: bundleID) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            IconTile(symbol: bundleID == nil ? "globe" : "app.dashed", tint: .inkSecondary)
        }
    }
}

/// General → Experimental → Race requests: each Gemini dictation sent once (Off), or 2 or 3 times at once with the
/// first answer pasted (`RaceRequests`).
private struct RaceRequestsRow: View {
    @Environment(AppSettings.self) private var settings

    static let help = "Sends each Gemini dictation 2 or 3 times at once and pastes whichever answer comes first, "
        + "stopping the rest. Helps when Gemini stalls thinking on one of them. A dictation can cost up to 2 or 3 "
        + "times as much. Only dictations on Gemini."

    var body: some View {
        SettingsRow(title: "Race requests", systemImage: "arrow.triangle.branch", iconTint: .inkSecondary) {
            HStack(spacing: 10) {
                InfoHint(text: Self.help)
                HubSegmentedPicker(title: "Race requests", options: RaceRequests.allCases,
                                   selection: settings.raceRequests, label: \.title) { settings.raceRequests = $0 }
            }
        }
    }
}

/// General → Experimental: when the layout "Russian keyboard after pasting Russian" replaced comes back. A preset, a number of
/// seconds of the user's own, or never.
private struct KeyboardReturnRow: View {
    @Environment(AppSettings.self) private var settings
    /// Custom… was picked and may still hold a preset's number.
    @State private var isCustom = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    /// The menu's choices: seconds, or `custom`.
    private static let custom = -1

    var body: some View {
        SettingsRow(title: "Switch back",
                    subtitle: "To the layout you had, after this long without typing. A layout you pick yourself stays.",
                    systemImage: "arrow.uturn.backward", iconTint: .inkSecondary) {
            HStack(spacing: 8) {
                if showsField {
                    TextField("", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .focused($fieldFocused)
                        .onSubmit(commit)
                        .onChange(of: fieldFocused) { _, focused in if !focused { commit() } }
                        .accessibilityLabel("Seconds without typing")
                    Text("sec").typeface(.callout).foregroundStyle(.inkSecondary)
                }
                HubMenuPicker(title: "Switch back", options: AppSettings.keyboardReturnPresets + [Self.custom, 0],
                              selection: choice, label: Self.label)
            }
        }
        .onAppear { draft = String(settings.keyboardReturnSeconds) }
    }

    private var showsField: Bool {
        let seconds = settings.keyboardReturnSeconds
        return isCustom || (seconds != 0 && !AppSettings.keyboardReturnPresets.contains(seconds))
    }

    private var choice: Binding<Int> {
        Binding(get: { showsField ? Self.custom : settings.keyboardReturnSeconds }, set: { picked in
            isCustom = picked == Self.custom
            if !isCustom {
                settings.keyboardReturnSeconds = picked
            } else {
                if settings.keyboardReturnSeconds == 0 { settings.keyboardReturnSeconds = 15 }
                draft = String(settings.keyboardReturnSeconds)
                fieldFocused = true
            }
        })
    }

    /// What was typed, if it's a number of seconds that works; else the field goes back to what's set.
    private func commit() {
        if let seconds = Int(draft.trimmingCharacters(in: .whitespaces)), AppSettings.keyboardReturnRange.contains(seconds) {
            settings.keyboardReturnSeconds = seconds
        }
        draft = String(settings.keyboardReturnSeconds)
    }

    private static func label(_ seconds: Int) -> String {
        switch seconds {
        case custom: "Custom…"
        case 0: "Never"
        default: "After \(seconds) seconds"
        }
    }
}
