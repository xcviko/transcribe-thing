import SwiftUI

/// Rebindable shortcuts and a Secure Input note.
struct ShortcutsPage: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        HubPage("Shortcuts") {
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
            HubGroup("Selected text") {
                SettingsGroup {
                    row(.readAloud)
                }
            }
        }
    }

    private func row(_ action: ShortcutAction) -> some View {
        SettingsRow(title: action.title, subtitle: action.hint, systemImage: action.symbolName,
                    iconTint: .inkSecondary) {
            ShortcutRecorderView(shortcut: binding(for: action), action: action)
        }
    }

    private func binding(for action: ShortcutAction) -> Binding<Shortcut?> {
        Binding(get: { settings.shortcuts[action] }, set: { settings.shortcuts[action] = $0 })
    }
}
