import Foundation

// Which apps and browser tabs are calls (`CallMonitor`): only what's on the list (`CallSources`, General → Calls).
// An app on it is a call once its processes hold the mic and play sound together for
// `CallDetector.Settings.confirmAfter`; a browser is one only while the extension says a tab of a site on the list
// is in a call or holds the mic. Known services (`CallAppKind`, `CallService`) only add what they can: mute followed,
// a nicer title. The apps below are never calls, even when listed.

/// Apps that record and play sound at once for work, and processes that aren't anybody's call: never followed.
enum CallDenylist {
    enum Reason: Equatable, Sendable {
        /// Records and plays at once for work: music, screen recording, audio routing, video editing.
        case work
        /// A system daemon (alert sounds, Core Audio itself); they usually report no bundle id at all.
        case system
        /// This app.
        case ownApp
    }

    struct Entry: Equatable, Sendable {
        var name: String
        var bundleID: String
        /// Also every bundle id that starts with `bundleID` and a dot or more: Ableton names each edition its own.
        var matchesPrefix = false
        var reason: Reason
    }

    /// The whole table, matched case-insensitively against the main app's bundle id (`CallApp.mainBundleID`, so
    /// helpers count as their app).
    static let entries: [Entry] = [
        Entry(name: "GarageBand", bundleID: "com.apple.garageband10", reason: .work),
        Entry(name: "Logic Pro", bundleID: "com.apple.logic10", reason: .work),
        Entry(name: "Ableton Live", bundleID: "com.ableton.live", matchesPrefix: true, reason: .work),
        Entry(name: "OBS", bundleID: "com.obsproject.obs-studio", reason: .work),
        Entry(name: "QuickTime Player", bundleID: "com.apple.QuickTimePlayerX", reason: .work),
        Entry(name: "Voice Memos", bundleID: "com.apple.VoiceMemos", reason: .work),
        Entry(name: "Simulator", bundleID: "com.apple.iphonesimulator", reason: .work),
        Entry(name: "Audio Hijack", bundleID: "com.rogueamoeba.audiohijack", reason: .work),
        Entry(name: "Loopback", bundleID: "com.rogueamoeba.Loopback", reason: .work),
        Entry(name: "Final Cut Pro", bundleID: "com.apple.FinalCut", reason: .work),
        Entry(name: "DaVinci Resolve", bundleID: "com.blackmagic-design.DaVinciResolve", matchesPrefix: true,
              reason: .work),
        Entry(name: "Audacity", bundleID: "org.audacityteam.audacity", reason: .work),
        Entry(name: Brand.name, bundleID: SingleInstance.bundleIdentifier, reason: .ownApp),
        Entry(name: "System sounds", bundleID: "com.apple.systemsoundserverd", reason: .system),
        Entry(name: "Core Audio", bundleID: "com.apple.audio.coreaudiod", reason: .system),
        Entry(name: "Core Audio", bundleID: "com.apple.coreaudiod", reason: .system),
        Entry(name: "System sounds", bundleID: "com.apple.audio.systemsoundserver-osx", reason: .system),
        Entry(name: "Speech", bundleID: "com.apple.CoreSpeech", reason: .system),
    ]

    /// The entry `bundleID` (a main app's) falls under, if any.
    static func entry(for bundleID: String) -> Entry? {
        let id = bundleID.lowercased()
        return entries.first { entry in
            let listed = entry.bundleID.lowercased()
            return id == listed || (entry.matchesPrefix && id.hasPrefix(listed + "."))
        }
    }

    /// Whether `app`'s mic and sound are never a call.
    static func denies(_ app: CallApp) -> Bool { entry(for: app.id) != nil }

    /// Whether `bundleID` is a system daemon's: not an app's call at all (`CallApp` leaves it out).
    static func isSystemProcess(_ bundleID: String) -> Bool { entry(for: bundleID)?.reason == .system }
}

/// What's recorded as a call (General → Calls): the apps on the list, and in a browser with the extension, the sites
/// on it. Nothing else is noticed, however it uses the mic and sound. Start Call Recording records whatever plays.
struct CallSources: Codable, Equatable, Sendable {
    struct App: Codable, Equatable, Hashable, Sendable, Identifiable {
        var bundleID: String
        /// "Discord", "Telegram".
        var name: String

        var id: String { bundleID }
    }

    /// Oldest first.
    var apps: [App]
    /// Host names as `site(of:)` writes them, oldest first: "meet.google.com". Each also covers its subdomains.
    var sites: [String]

    static let discord = App(bundleID: "com.hnc.Discord", name: "Discord")
    static let telegram = App(bundleID: "ru.keepcoder.Telegram", name: "Telegram")
    /// Discord and Telegram; sites are added from the extension.
    static let defaults = CallSources(apps: [discord, telegram], sites: [])

    init(apps: [App] = [], sites: [String] = []) {
        self.apps = apps
        self.sites = sites
    }

    /// Whether `app`'s calls are recorded: it's on the list, or is another edition of an app on it (Discord PTB for
    /// Discord, Telegram Desktop for Telegram). Never a browser: its calls go by site.
    func records(_ app: CallApp) -> Bool {
        CallAppKind.of(app.id) != .browser && apps.contains { Self.sameApp($0.bundleID, app.id) }
    }

    /// Whether a tab on `host` is a call to record: the host is on the list, or is a subdomain of a site on it.
    func records(host: String) -> Bool {
        let host = Self.site(of: host)
        guard !host.isEmpty else { return false }
        return sites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// The same app, or two editions of one known app.
    static func sameApp(_ a: String, _ b: String) -> Bool {
        if a.caseInsensitiveCompare(b) == .orderedSame { return true }
        let kind = CallAppKind.of(a)
        switch kind {
        case .browser, .other: return false
        default: return kind == CallAppKind.of(b)
        }
    }

    /// A host as the list keeps it: lowercased, without "www." and a trailing dot; "" for one that isn't a web host.
    static func site(of host: String) -> String {
        var site = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while site.hasSuffix(".") { site.removeLast() }
        if site.hasPrefix("www.") { site.removeFirst(4) }
        guard site.contains("."), !site.contains("/"), !site.contains(" ") else { return "" }
        return site
    }

    /// Adds `app`, once (an edition of one on the list is already on it). A browser is never added: its calls go by
    /// site. Returns whether it was added.
    @discardableResult
    mutating func add(_ app: App) -> Bool {
        guard CallAppKind.of(app.bundleID) != .browser, !apps.contains(where: { Self.sameApp($0.bundleID, app.bundleID) })
        else { return false }
        apps.append(app)
        return true
    }

    mutating func removeApp(_ bundleID: String) {
        apps.removeAll { $0.bundleID == bundleID }
    }

    /// Adds `host`'s site, once. Returns whether it was added.
    @discardableResult
    mutating func add(site host: String) -> Bool {
        let site = Self.site(of: host)
        guard !site.isEmpty, !sites.contains(site) else { return false }
        sites.append(site)
        return true
    }

    /// Takes off every site that covers `host`: its tabs aren't recorded anymore.
    mutating func remove(site host: String) {
        let site = Self.site(of: host)
        sites.removeAll { $0 == site || site.hasSuffix("." + $0) }
    }
}
