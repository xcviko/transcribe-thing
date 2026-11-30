import Foundation
import SafariServices

/// Safari's copy of the browser extension: an app extension inside this app (Contents/PlugIns, BrowserExtension/safari)
/// with the chromium extension's files, which Safari lists in its Extensions settings once the app is in
/// /Applications. scripts/build-app.sh builds it only when the app is signed with a certificate that has a team
/// (Apple Development): Safari ignores unsigned extensions, and the extension's sandbox reaches the app only through
/// an app group of that team, whose name both find in their Info.plist (`TTSafariAppGroup`). A build without it
/// shows Safari as coming later.
enum SafariExtension {
    /// The app extension's bundle id: the app's, and ".safari".
    static let bundleID = "dev.transcribe-thing.app.safari"

    /// The app group the extension and the app share; nil in a build without the extension.
    static var appGroup: String? {
        Bundle.main.object(forInfoDictionaryKey: "TTSafariAppGroup") as? String
    }

    /// Whether this copy of the app carries the extension.
    static var isBundled: Bool {
        guard appGroup != nil, let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        let appex = plugIns.appendingPathComponent("transcribe-thing Safari.appex", isDirectory: true)
        return FileManager.default.fileExists(atPath: appex.appendingPathComponent("Contents/Info.plist").path)
    }

    /// Where the extension reaches the app (`BrowserBridge`): in the app group's container, the one place its sandbox
    /// lets it connect to a socket. nil without the extension, or when the path is too long for a socket.
    static var socketPath: String? {
        guard isBundled, let group = appGroup,
              let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        let path = folder.appendingPathComponent("browser.sock").path
        return UnixSocket.fits(path) ? path : nil
    }

    /// Opens Safari's Extensions settings on this extension, to turn it on.
    static func openSettings(_ done: @escaping @Sendable (Error?) -> Void = { _ in }) {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: bundleID, completionHandler: done)
    }
}
