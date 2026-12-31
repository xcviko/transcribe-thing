import SwiftUI

/// What the page on show has in the window's toolbar: the search and file buttons of Home and Calls, a call's tools, a
/// sub-page's Back. Beside the pages, not in them: a page of the deck (`HubDeck`) is a hosting view of its own, which
/// can't reach the window's toolbar.
struct HubToolbar: View {
    var section: HubSection

    var body: some View {
        switch section {
        case .home, .calls: ListToolbar(section: section)
        case .callDetail: CallToolbar()
        case .softwareUpdate: BackToolbar(to: .general)
        case .shortcuts: ShortcutsToolbar()
        case .models, .apiKeys, .readAloud, .dictionary, .microphone, .general: EmptyView()
        }
    }

    /// Where the toolbar's own modifiers hang: nothing to see or click.
    static var anchor: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Home's and Calls' toolbar is one: going from one to the other, the search field and Transcribe a File… stay where
/// they are instead of being made again, which took longer than the page itself.
private struct ListToolbar: View {
    var section: HubSection
    @Environment(HubContext.self) private var hub
    @FocusState private var searchFocused: Bool

    private var isCalls: Bool { section == .calls }

    var body: some View {
        @Bindable var search = hub.search
        HubToolbar.anchor
            .searchable(text: isCalls ? $search.calls : $search.home, placement: .toolbar, prompt: "Search")
            .searchFocused($searchFocused)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: pickFiles) {
                        Label("Transcribe a File…", systemImage: "arrow.down.doc")
                    }
                    .keyboardShortcut("o", modifiers: .command)
                    .help(isCalls ? "Transcribe a File… (⌘O): each file becomes a call, sent to \(hub.settings.callModel.engine.shortName) at once"
                                  : "Transcribe a File… (⌘O)")
                }
                if isCalls {
                    ToolbarItem(placement: .primaryAction) { RecordCallButton() }
                }
            }
            .background {
                Button("Search") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
            .onChange(of: section) { searchFocused = false }
    }

    /// Transcribe a File…: audio or video, one or more; on Calls each becomes a call of its own.
    private func pickFiles() {
        guard !hub.isPreview else { return }
        if isCalls {
            FileImport.choose(message: "Choose audio or video to transcribe as a call.") { [imports = hub.callImports] urls in
                imports.add(urls)
            }
        } else {
            FileImport.choose(message: "Choose audio or video to transcribe.") { [imports = hub.imports] urls in
                imports.add(urls)
            }
        }
    }
}

/// Start Call Recording, as the menu bar has it; Stop while one is kept.
private struct RecordCallButton: View {
    @Environment(HubContext.self) private var hub

    var body: some View {
        if case .recording = hub.callState {
            Button {
                hub.stopCall(keep: true)
            } label: {
                Label("Stop Call Recording", systemImage: "stop.circle")
            }
            .help("Stop Call Recording: it’s transcribed now")
        } else {
            Button {
                hub.startCallRecording()
            } label: {
                Label("Start Call Recording", systemImage: "record.circle")
            }
            .help("Start Call Recording: your mic and everything the Mac plays, until you stop it")
        }
    }
}

/// Restore Defaults, only when there is something to restore; a dimmed label here read as stray text.
private struct ShortcutsToolbar: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        HubToolbar.anchor
            .toolbar {
                if settings.shortcuts != .defaults {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Restore Defaults") {
                            withAnimation(Theme.Motion.snappy) { settings.shortcuts = .defaults }
                        }
                    }
                }
            }
    }
}

/// A sub-page's way back, ⌘[ too.
private struct BackToolbar: View {
    var to: HubSection
    @Environment(HubContext.self) private var hub

    var body: some View {
        HubToolbar.anchor
            .toolbar { ToolbarItem(placement: .navigation) { HubBackButton(to: to) } }
    }
}

struct HubBackButton: View {
    var to: HubSection
    @Environment(HubContext.self) private var hub

    var body: some View {
        Button {
            hub.show(to)
        } label: {
            Label("Back to \(to.title)", systemImage: "chevron.backward")
        }
        .keyboardShortcut("[", modifiers: .command)
        .help("Back to \(to.title)")
    }
}
