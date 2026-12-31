import SwiftUI

/// Dictation's input device and the Bluetooth hint, and the calls' own input. The picked mic is the only one dictation
/// opens, so there is no separate built-in-over-AirPods switch, and nothing here opens a mic.
struct MicrophonePage: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AudioDeviceCatalog.self) private var devices
    @Environment(PermissionsCenter.self) private var permissions

    var body: some View {
        @Bindable var settings = settings
        HubPage("Microphone") {
            if permissions.microphone != .granted {
                Callout(.error, symbol: "mic.slash.fill",
                        text: "Microphone access is off, so \(Brand.name) can’t hear anything yet.") {
                    Button(permissions.microphone == .notDetermined ? "Allow" : "Open Settings") {
                        if permissions.microphone == .notDetermined {
                            let permissions = permissions
                            Task { _ = await permissions.requestMicrophone() }
                        } else {
                            permissions.open(.microphone)
                        }
                    }
                    .buttonStyle(SecondaryButtonStyle(size: .small))
                }
            }
            HubGroup("Dictation") {
                if devices.devices.isEmpty {
                    noDevices
                } else {
                    SettingsGroup {
                        automaticRow
                        ForEach(devices.devices) { device in
                            deviceRow(device)
                        }
                    }
                }
            }
            if effectiveDevice?.transport == .bluetooth {
                Callout(.warning, symbol: "airpods",
                        text: "Bluetooth mics start slower and can drop the first words. Wired or built-in mics are more accurate.") {
                    if let builtIn = builtInDevice {
                        Button("Use Built-in Mic") {
                            withAnimation(Theme.Motion.snappy) { settings.microphoneUID = builtIn.id }
                        }
                        .buttonStyle(SecondaryButtonStyle(size: .small))
                    }
                }
                .transition(.opacity)
            }
            HubGroup("Calls") {
                SettingsGroup {
                    SettingsRow(title: "Record your voice from", subtitle: callSubtitle, systemImage: "phone",
                                iconTint: .inkSecondary) {
                        HubMenuPicker(title: "Microphone for calls", options: callOptions,
                                      selection: $settings.callMicrophoneUID, label: callOptionTitle)
                    }
                }
            }
        }
        .animation(Theme.Motion.fade, value: effectiveDevice?.id)
    }

    // MARK: Calls

    /// Automatic, the Mac's inputs, and the picked one while it's away.
    private var callOptions: [String?] {
        let known = devices.devices.map(\.id)
        let away = settings.callMicrophoneUID.flatMap { known.contains($0) ? nil : $0 }
        return [nil] + known + (away.map { [$0] } ?? [])
    }

    private func callOptionTitle(_ uid: String?) -> String {
        guard let uid else { return "Automatic" }
        return devices.device(uid: uid)?.name ?? "Disconnected mic"
    }

    private var callSubtitle: String {
        let current = devices.device(uid: devices.defaultDeviceUID)?.name
        guard let uid = settings.callMicrophoneUID else {
            return (current.map { "Follows macOS, also during a call · now \($0)" } ?? "Follows macOS, also during a call")
        }
        guard devices.device(uid: uid)?.isAvailable == true else {
            return "Not connected, so calls use \(current ?? "the macOS input") for now."
        }
        return "Starting with the next call."
    }

    // MARK: Rows

    private var automaticRow: some View {
        let isSelected = settings.microphoneUID == nil
        let current = devices.device(uid: devices.defaultDeviceUID)?.name
        return MicrophoneRow(
            symbol: "arrow.triangle.branch",
            title: "Automatic",
            subtitle: current.map { "Follows macOS · now \($0)" } ?? "Follows macOS",
            isSelected: isSelected,
            isAvailable: true
        ) {
            withAnimation(Theme.Motion.snappy) { settings.microphoneUID = nil }
        }
    }

    private func deviceRow(_ device: AudioInputDevice) -> some View {
        let isSelected = settings.microphoneUID == device.id
        // Which device macOS picks is already on the Automatic row just above.
        let subtitle = device.isAvailable ? device.transportLabel : (device.unavailableReason ?? "Disconnected")
        return MicrophoneRow(
            symbol: device.symbolName,
            title: device.name,
            subtitle: subtitle,
            isSelected: isSelected,
            isAvailable: device.isAvailable
        ) {
            withAnimation(Theme.Motion.snappy) { settings.microphoneUID = device.id }
        }
    }

    private var noDevices: some View {
        Card {
            HStack(spacing: 12) {
                IconTile(symbol: "mic.slash", tint: .inkSecondary, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No microphone found")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.ink)
                    Text("Connect a mic or check Sound settings.")
                        .typeface(.callout)
                        .foregroundStyle(.inkSecondary)
                }
                Spacer()
                Button("Sound Settings") { permissions.open(.sound) }
                    .buttonStyle(SecondaryButtonStyle(size: .small))
            }
        }
    }

    // MARK: Resolution

    /// The device dictation will actually use: the saved one if present, else the system default.
    private var effectiveDevice: AudioInputDevice? {
        if let uid = settings.microphoneUID, let device = devices.device(uid: uid), device.isAvailable {
            return device
        }
        return devices.device(uid: devices.defaultDeviceUID)
    }

    private var builtInDevice: AudioInputDevice? {
        devices.devices.first { $0.transport == .builtIn && $0.isAvailable }
    }
}

private struct MicrophoneRow: View {
    var symbol: String
    var title: String
    var subtitle: String
    var isSelected: Bool
    var isAvailable: Bool
    var select: () -> Void
    @Environment(\.inNativeForm) private var inNativeForm
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            RadioDot(isOn: isSelected)
            IconTile(symbol: symbol, tint: isSelected ? .accent : .inkSecondary, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .typeface(.callout)
                    .foregroundStyle(isAvailable ? Color.inkSecondary : Color.inkTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
        }
        // In a form, the form's row insets, as the settings rows around it.
        .padding(.horizontal, inNativeForm ? 0 : Theme.Spacing.md)
        .padding(.vertical, inNativeForm ? 2 : 10)
        .frame(minHeight: inNativeForm ? 0 : 54)
        .background { RowHighlight(isSelected: isSelected, isHovering: hovering && isAvailable) }
        .opacity(isAvailable ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture { if isAvailable { select() } }
        .onHover { hovering = $0 }
        .animation(Theme.Motion.hover, value: hovering)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}
