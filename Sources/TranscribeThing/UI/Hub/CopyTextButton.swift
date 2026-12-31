import SwiftUI

/// Copy beside a section's title (a call's summary and transcript): its icon turns into a checkmark for 1.2 s, as
/// `CopyButton`'s does, and the word stays, so nothing beside it moves.
struct CopyTextButton: View {
    /// What it copies, for the tooltip and VoiceOver: "Copy Transcript".
    var help: String
    /// Put together on the click: a long call's transcript is a lot of text.
    var text: () -> String
    @Environment(HubContext.self) private var hub
    @State private var copied = false

    var body: some View {
        Button {
            hub.copy(text())
            withAnimation(Theme.Motion.snappy) { copied = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                withAnimation(Theme.Motion.fade) { copied = false }
            }
        } label: {
            CopyLabel(title: "Copy", copied: copied)
        }
        .controlSize(.small)
        .help(help)
        .accessibilityLabel(copied ? "Copied" : help)
    }
}

/// A copy button's label. Its icon has the same room whatever the symbol, so buttons side by side are as tall as each
/// other.
struct CopyLabel: View {
    var title: String
    var symbol = "doc.on.doc"
    var copied = false

    var body: some View {
        Label {
            Text(title)
        } icon: {
            CopyIcon(symbol: symbol, copied: copied)
                .frame(width: 14, height: 14)
        }
    }
}

/// A copy button's icon, or a checkmark in its place once it has copied. The icon keeps its room under the checkmark, so
/// a toolbar button doesn't change size. It's drawn in the button's own color, which dims with the button.
struct CopyIcon: View {
    var symbol = "doc.on.doc"
    var copied: Bool

    var body: some View {
        Image(systemName: symbol)
            .opacity(copied ? 0 : 1)
            .overlay {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.success)
                    .opacity(copied ? 1 : 0)
            }
    }
}
