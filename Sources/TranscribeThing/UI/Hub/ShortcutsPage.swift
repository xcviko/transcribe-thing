import SwiftUI

/// Rebindable shortcuts and a Secure Input note.
struct ShortcutsPage: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        HubPage("Shortcuts") {
            // Offered only when there is something to restore; a dimmed label here read as stray text.
            if settings.shortcuts != .defaults {
                Button("Restore Defaults") {
                    withAnimation(Theme.Motion.snappy) { settings.shortcuts = .defaults }
                }
                .buttonStyle(QuietButtonStyle())
                .padding(.trailing, -8)
                .transition(.opacity)
            }
        } content: {
            HubGroup("Dictation") {
                SettingsGroup {
                    row(.pushToTalk)
                    row(.handsFree)
                    row(.switchModel)
                    row(.polish)
                    row(.write)
                    row(.translate)
                    row(.send)
                    row(.addToDictionary)
                }
            }
            HubGroup("Transcripts") {
                SettingsGroup {
                    row(.pasteLast)
                }
            }
        }
    }

    private func row(_ action: ShortcutAction) -> some View {
        SettingsRow(title: action.title, subtitle: action.hint, systemImage: action.symbolName) {
            ShortcutRecorderView(shortcut: binding(for: action), action: action)
        }
    }

    private func binding(for action: ShortcutAction) -> Binding<Shortcut?> {
        Binding(get: { settings.shortcuts[action] }, set: { settings.shortcuts[action] = $0 })
    }
}
