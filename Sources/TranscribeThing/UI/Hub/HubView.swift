import AppKit
import Observation
import SwiftUI

/// The services the Hub reads, gathered once from the composition root. Snapshots swap single services
/// (a model mid-download, a rejected key, an empty history) without assembling a whole environment.
/// Observable only as an environment carrier; its references never change after the view is built.
@MainActor
final class HubContext: Observable {
    var settings: AppSettings
    var models: ModelStore
    var account: OpenRouterAccount
    /// The custom endpoint, which takes Gemini's requests while it's set up and on.
    var proxy: VertexProxyAccount
    /// The Fish Audio key Read Aloud's voices need (API Keys), and Read Aloud itself (its page's voice previews).
    var fishAudio: FishAudioAccount
    let readAloud: ReadAloud
    /// Words suggested for the dictionary (Dictionary, and the count on its sidebar item).
    var suggestions: DictionarySuggestions
    var history: HistoryStore
    /// Recorded calls (the Calls tab), and what records and transcribes them.
    var calls: CallStore
    let callMonitor: CallMonitor
    let callTranscriber: CallTranscriber
    /// The browser extension for calls in web pages: which browsers can take it, which profiles have it.
    var browserExtension: BrowserExtension
    var permissions: PermissionsCenter
    var devices: AudioDeviceCatalog
    var launchAtLogin: LaunchAtLogin
    var updates: UpdateCenter
    var levelMeter: LevelMeter
    let windows: WindowCoordinator
    let hotkeys: HotkeyMonitor
    let sounds: SoundPlayer
    let dictation: DictationController
    let toasts: ToastCenter
    let paths: AppPaths
    /// General → Troubleshooting's Export Logs….
    let diagnostics: DiagnosticsCenter
    /// Files dropped on Home, read and asked about whichever page is showing, and after the Hub closed and opened again.
    let imports: FileImport
    /// Files dropped on Calls, read and made calls whichever page is showing.
    let callImports = CallImport()
    /// Save Recording…: the ones being written.
    let recordingSaves = RecordingSaves()
    /// What the toolbar's field searches Home and Calls for.
    let search = HubSearch()
    /// Which page is up (`HubDeck`).
    let presence = HubPresence()
    let isPreview: Bool
    /// Stand-in traffic lights so snapshots read like the real window.
    var drawsWindowControls = false
    var firstName: String?
    /// Fixed "now" for deterministic snapshots; nil = the real clock.
    var fixedNow: Date?
    /// Pre-filled history search (snapshots of the "no matches" state).
    var initialSearch = "" {
        didSet {
            search.home = initialSearch
            search.calls = initialSearch
        }
    }
    /// History rows shown as being transcribed or cleaned up from Home, in place of the dictation controller's
    /// (snapshots).
    var previewRunning: [UUID: TranscriptVersionKind]?
    /// History rows shown with why their last Home work failed, in place of the dictation controller's (snapshots).
    var previewFailures: [UUID: HomeFailure]?
    /// A History row drawn as hovered, its actions showing (snapshots).
    var previewHoveredEntry: UUID?
    /// The History row drawn as being recorded on (Continue), in place of the dictation controller's (snapshots).
    var previewRecordingOn: UUID?
    /// Drawn as if a dictation were being recorded, in place of the dictation controller's state (snapshots).
    var previewDictating: Bool?
    /// Home, or Calls, drawn with files dragged over it (snapshots).
    var previewDropTarget = false
    /// The live call as the Calls tab shows it, in place of the monitor's (snapshots).
    var previewCallState: CallMonitor.State?
    /// A Calls row drawn as hovered, its actions showing (snapshots).
    var previewHoveredCall: UUID?
    /// The call's transcript row whose speaker is being renamed, its field open (snapshots).
    var previewRenaming: String?
    /// Where the open call's player stands (snapshots).
    var previewCallPosition: TimeInterval?
    /// The open call's waveform drawn before its loudness is read: flat bars (snapshots).
    var previewWaveformFlat = false
    /// How far the open call's summary and transcript are scrolled under its card (snapshots).
    var previewCallScroll: CGFloat?
    /// General → Browser Extension drawn after Install was clicked for this browser: its steps open (snapshots).
    var previewInstallingBrowser: String?

    init(env: AppEnvironment) {
        settings = env.settings
        models = env.models
        account = env.account
        proxy = env.proxy
        fishAudio = env.fishAudio
        readAloud = env.readAloud
        suggestions = env.suggestions
        history = env.history
        calls = env.calls
        callMonitor = env.callMonitor
        callTranscriber = env.callTranscriber
        browserExtension = env.browserExtension
        permissions = env.permissions
        devices = env.devices
        launchAtLogin = env.launchAtLogin
        updates = env.updates
        levelMeter = env.levelMeter
        windows = env.windows
        hotkeys = env.hotkeys
        sounds = env.sounds
        dictation = env.dictation
        toasts = env.toasts
        paths = env.paths
        diagnostics = env.diagnostics
        isPreview = env.isPreview
        firstName = HubGreeting.firstName(fullName: NSFullUserName(), accountName: NSUserName())
        imports = env.imports
        // Reading a file outlives the Hub window, and with it this context: only what lives as long as the app.
        imports.choices = { [settings, models, account, proxy] seconds in
            ImportChoices.make(lineup: settings.lineup, seconds: seconds) { kind in
                Self.readiness(of: kind, models: models,
                               keyStatus: CloudRoute.keyStatus(for: kind.engine, account: account, proxy: proxy),
                               provider: CloudRoute.provider(for: kind.engine, proxy: proxy))
            }
        }
        imports.start = { [dictation] file, kind in dictation.transcribe(file, as: kind) }
        callImports.start = { [callTranscriber] file in await callTranscriber.importFile(file)?.id }
        callImports.onImported = { [weak self] ids in
            // The calls are made all the same when the window closed meanwhile; there's just no page to open.
            guard let self else { return }
            self.callsImported(ids)
        }
    }

    /// Now, for "Today" and "5 minutes ago". Read in a page's body, the page follows the moment it was last shown.
    var now: Date {
        _ = presence.moment
        return fixedNow ?? Date()
    }

    /// Picks a page: it's there at once, as a pane in System Settings is.
    func show(_ section: HubSection) {
        windows.hubSection = section
    }

    /// Opens a call's page, over the Calls tab.
    func showCall(_ id: UUID) {
        windows.openCallID = id
        windows.hubSection = .callDetail
    }

    /// The call whose page is open: the store's, brought up to date while it's live.
    var openCall: CallRecord? {
        guard let id = windows.openCallID else { return nil }
        return CallsList.calls(calls.calls, live: callState).first { $0.id == id }
    }

    /// The live call: the monitor's, or the snapshot's.
    var callState: CallMonitor.State {
        previewCallState ?? callMonitor.state
    }

    /// A batch of files made calls: their dates (the files') can put them far down the list, so the first one opens
    /// on its page, transcribing, as long as Calls is still showing; the others are in the list, each on its
    /// file’s day.
    func callsImported(_ ids: [UUID]) {
        guard let id = ids.first, windows.hubSection == .calls, presence.isShowing(.calls) else { return }
        showCall(id)
    }

    /// Shows a call in Finder: the file it was made from while that's still where it was, otherwise the folder its
    /// audio is kept in.
    func revealCall(_ id: UUID) {
        guard !isPreview else { return }
        if let file = calls.call(id: id)?.file, !file.path.isEmpty, FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([calls.folder(for: id)])
    }

    func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// The call's summary as images on the clipboard, drawn in `colorScheme` (`CallSummaryImages`), all of them at once
    /// for one paste in a chat: how many, or nil when they couldn't be made, said in a toast.
    @discardableResult
    func copySummaryImages(_ call: CallRecord, colorScheme: ColorScheme) -> Int? {
        do {
            let images = CallSummaryImages.pngs(call, colorScheme: colorScheme)
            try CallSummaryClipboard.copy(images, title: CallFormat.title(call), to: .general)
            return images.count
        } catch {
            toasts.post(Notice(dedupeKey: "call.summaryImages", style: .error, symbol: "exclamationmark.triangle",
                               title: "Couldn’t copy the summary as images", body: error.localizedDescription))
            return nil
        }
    }

    func open(_ url: URL) {
        guard !isPreview else { return }
        NSWorkspace.shared.open(url)
    }

    func readiness(of engine: EngineID) -> EngineReadiness {
        EngineReadiness.of(engine, localState: models.state(of: engine), keyStatus: keyStatus(for: engine),
                           localError: models.lastErrors[engine], provider: provider(for: engine))
    }

    /// A model's readiness: its engine's.
    func readiness(of choice: ModelChoice) -> EngineReadiness {
        readiness(of: choice.engine)
    }

    /// What can make `kind` now: its engine's readiness.
    func readiness(ofKind kind: TranscriptVersionKind) -> EngineReadiness {
        Self.readiness(of: kind, models: models, keyStatus: keyStatus(for: kind.engine),
                       provider: provider(for: kind.engine))
    }

    static func readiness(of kind: TranscriptVersionKind, models: ModelStore, keyStatus: KeyStatus,
                          provider: CloudProvider?) -> EngineReadiness {
        let model = models.model(for: kind.engine)
        return EngineReadiness.of(kind.engine, localState: model.map { models.state(model: $0) } ?? .notInstalled,
                                  keyStatus: keyStatus, localError: model.flatMap { models.modelErrors[$0] },
                                  provider: provider)
    }

    /// The status of the key `engine`'s requests go with: the custom endpoint's for Gemini while it routes Gemini,
    /// else OpenRouter's.
    func keyStatus(for engine: EngineID) -> KeyStatus {
        CloudRoute.keyStatus(for: engine, account: account, proxy: proxy)
    }

    /// Where `engine`'s requests go; nil for the local model.
    func provider(for engine: EngineID) -> CloudProvider? {
        CloudRoute.provider(for: engine, proxy: proxy)
    }

    /// What is being made for a History row's recording right now (a transcription or a polish), if anything.
    func runningVersion(for id: UUID) -> TranscriptVersionKind? {
        (previewRunning ?? dictation.runningVersions)[id]
    }

    /// What runs for the row was started from Home, so the row can cancel it (a dictation's has Esc).
    func runsHomeWork(for id: UUID) -> Bool {
        (previewRunning ?? dictation.homeWork)[id] != nil
    }

    /// Why the last version Home asked for the row didn't come, until it's dismissed or new work starts.
    func homeFailure(for id: UUID) -> HomeFailure? {
        (previewFailures ?? dictation.homeFailures)[id]
    }

    func versionsMenu(for entry: TranscriptEntry) -> VersionsMenu {
        VersionsMenu.make(for: entry, running: runningVersion(for: entry.id), models: settings.lineup.order,
                          readiness: readiness(ofKind:))
    }

    /// The row's dictation is being recorded on right now (its Continue, or Undo).
    func isRecordingOn(_ id: UUID) -> Bool {
        (previewRecordingOn ?? dictation.recordingOnID) == id
    }

    /// Why an interrupted row's Continue can't run now, said on the button: another dictation is being recorded
    /// (when it would record on), or what keeps the row's model from transcribing it. nil when it can.
    func continueBlocker(for entry: TranscriptEntry) -> String? {
        if entry.interruption == .whileRecording, previewDictating ?? (dictation.activity == .recording) {
            return "Finish the dictation you’re recording first"
        }
        // The row's model, as its Retry With menu says: "Needs key", "Not downloaded". A retired one's is the model that
        // took its place, which its Continue goes on with (`EngineID.replacement`).
        let kind = TranscriptVersionKind.transcript(by: entry.engine.replacement)
        return versionsMenu(for: entry).actions.first { $0.kind == kind }?.blocker?.label
    }

    /// "transcribe-thing 0.1.0 (build 42)", or without the build when running the bare binary.
    var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = updates.currentVersion?.description ?? info?["CFBundleShortVersionString"] as? String ?? "0.1"
        if let build = info?["CFBundleVersion"] as? String, !build.isEmpty, build != version {
            return "\(Brand.name) \(version) (build \(build))"
        }
        return "\(Brand.name) \(version)"
    }
}

/// The main window: sidebar of sections + the selected page. `env.windows.hubSection` drives the selection,
/// so toasts and menus can deep-link (e.g. a key error → Models).
struct HubView: View {
    private let context: HubContext
    /// The pages, kept from one showing to the next; nil builds the page in place (snapshots).
    private let deck: HubDeck?

    init(context: HubContext, deck: HubDeck? = nil) {
        self.context = context
        self.deck = deck
    }

    var body: some View {
        HubRoot(deck: deck)
            .hubServices(context)
    }
}

extension View {
    /// What the Hub's pages read from the environment.
    func hubServices(_ context: HubContext) -> some View {
        environment(context)
            .environment(context.settings)
            .environment(context.models)
            .environment(context.account)
            .environment(context.proxy)
            .environment(context.history)
            .environment(context.calls)
            .environment(context.callMonitor)
            .environment(context.permissions)
            .environment(context.devices)
            .environment(context.launchAtLogin)
            .environment(context.updates)
            .environment(context.windows)
            .environment(context.toasts)
            .environment(context.fishAudio)
            .environment(context.readAloud)
            .environment(context.suggestions)
    }
}

private struct HubRoot: View {
    var deck: HubDeck?
    @Environment(HubContext.self) private var hub
    @Environment(WindowCoordinator.self) private var windows

    /// The window as macOS draws its own (Finder, System Settings): a sidebar of Liquid Glass with the pages, and the
    /// page's title and tools in the toolbar. A page shows at once when picked, as theirs do: no fade between pages.
    var body: some View {
        NavigationSplitView {
            HubSidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: HubLayout.sidebarWidth, max: 280)
        } detail: {
            page
                .background { HubToolbar(section: hub.presence.toolbar ?? windows.hubSection) }
                .navigationTitle(title)
                // Every page keeps a toolbar, tools or none: a page without one lost the window's toolbar, and the
                // sidebar then started under a separate title bar instead of reaching up around the window buttons.
                .toolbar { ToolbarSpacer(.flexible) }
        }
        .frame(minWidth: 820, minHeight: 560)
        .overlay(alignment: .topLeading) {
            if hub.drawsWindowControls { PreviewTrafficLights() }
        }
    }

    /// The page's name; a call's page is named by the call.
    private var title: String {
        guard windows.hubSection == .callDetail, let id = windows.openCallID,
              let call = hub.calls.call(id: id) else { return windows.hubSection.title }
        return CallFormat.windowTitle(call)
    }

    @ViewBuilder private var page: some View {
        if let deck {
            // Up under the toolbar: each page's scroll view keeps its content clear of it by itself.
            HubDeckView(deck: deck)
                .ignoresSafeArea(edges: .top)
        } else {
            HubPageContent(section: windows.hubSection)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// `section`'s page itself.
struct HubPageContent: View {
    var section: HubSection

    var body: some View {
        switch section {
        case .home: HomePage()
        case .calls: CallsPage()
        case .callDetail: CallDetailPage()
        case .models: ModelsPage()
        case .apiKeys: APIKeysPage()
        case .readAloud: ReadAloudPage()
        case .shortcuts: ShortcutsPage()
        case .dictionary: DictionaryPage()
        case .microphone: MicrophonePage()
        case .general: GeneralPage()
        case .softwareUpdate: SoftwareUpdatePage()
        }
    }
}

// MARK: - Sidebar

/// Calls `action` as the mouse button goes down on the list row it's in. It only listens: the list still gets the
/// click, and with it the keyboard, the selection and a drag to another row.
private struct RowPress: NSViewRepresentable {
    var action: () -> Void

    func makeNSView(context: Context) -> Listener { Listener() }
    func updateNSView(_ view: Listener, context: Context) { view.action = action }

    final class Listener: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated { self?.pressed(event) }
                return event
            }
        }

        private func pressed(_ event: NSEvent) {
            guard event.window === window, window?.attachedSheet == nil, event.modifierFlags.isDisjoint(with: [.control, .command]),
                  let row = enclosingRow, row.bounds.contains(row.convert(event.locationInWindow, from: nil)),
                  // Not under something else: the version at the bottom, the toolbar.
                  let content = window?.contentView?.superview,
                  content.hitTest(content.convert(event.locationInWindow, from: nil))?.isDescendant(of: row) == true
            else { return }
            action()
        }

        private var enclosingRow: NSView? {
            sequence(first: self as NSView, next: \.superview).first { $0 is NSTableRowView }
        }
    }
}

/// The pages, as a source list: Home and Calls, then Settings. Software Update keeps General selected, and an update
/// waiting (with reminders on) puts a count on General, as System Settings does; calls waiting for an answer or a
/// Retry put theirs on Calls. ⌘1…⌘N follow `HubSection.sidebar`.
private struct HubSidebar: View {
    @Environment(HubContext.self) private var hub
    @Environment(WindowCoordinator.self) private var windows
    @Environment(UpdateCenter.self) private var updates
    @Environment(CallStore.self) private var calls

    var body: some View {
        List(selection: selection) {
            ForEach(HubSection.sidebarTop) { section in
                row(section)
            }
            Section("Settings") {
                ForEach(HubSection.sidebar.filter { !HubSection.sidebarTop.contains($0) }) { section in
                    row(section)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Just the version: the main model and how it's doing are in Models, and a problem with it is on Home.
            Text(hub.versionLine)
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .background { shortcuts }
    }

    private var selection: Binding<HubSection?> {
        let hub = hub, windows = windows
        return Binding(get: { windows.hubSection.sidebarItem }, set: { section in
            if let page = section.flatMap(windows.hubSection.pageOpened(byClicking:)) { hub.show(page) }
        })
    }

    private func row(_ section: HubSection) -> some View {
        Label(section.title, systemImage: section.symbolName)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            // The page opens as the button goes down, as in System Settings: waiting for it to come up cost another
            // 100 ms. It also takes a click on a row already selected, which changes no selection: Software Update keeps
            // General selected, and the click goes back to General.
            .background {
                RowPress {
                    if let page = windows.hubSection.pageOpened(byClicking: section) { hub.show(page) }
                }
            }
            .badge(badge(section))
            .overlay(alignment: .trailing) {
                // Read Aloud is locked until there's a Fish Audio key.
                if section == .readAloud, hub.fishAudio.maskedKey == nil {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .tag(section)
            .accessibilityLabel(accessibilityLabel(section))
    }

    private func badge(_ section: HubSection) -> Int {
        switch section {
        case .general: updates.showsBadge ? 1 : 0
        case .calls: CallsList.badgeCount(calls.calls, live: hub.callState)
        case .dictionary: hub.suggestions.pending.count
        default: 0
        }
    }

    private func accessibilityLabel(_ section: HubSection) -> String {
        let count = badge(section)
        if section == .readAloud, hub.fishAudio.maskedKey == nil { return "\(section.title), locked" }
        guard count > 0 else { return section.title }
        return section == .general ? "\(section.title), update available"
            : "\(section.title), \(count) waiting"
    }

    /// ⌘1…⌘N: a page each, as the sidebar lists them.
    private var shortcuts: some View {
        ZStack {
            ForEach(HubSection.sidebar) { section in
                if let digit = section.shortcutDigit {
                    Button(section.title) { hub.show(section) }
                        .keyboardShortcut(KeyEquivalent(digit), modifiers: .command)
                }
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

/// Snapshot-only stand-in for the close/minimize/zoom buttons.
private struct PreviewTrafficLights: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { rgb in
                Circle()
                    .fill(Color(nsColor: .hex(UInt32(rgb))))
                    .overlay { Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5) }
                    .frame(width: 12, height: 12)
            }
        }
        .padding(.leading, 14)
        .padding(.top, 14)
        .accessibilityHidden(true)
    }
}
