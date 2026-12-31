import AppKit
import Observation

/// Pure update decisions: what counts as an update, when the pill announces it, when badges show, when to check.
struct UpdatePolicy: Equatable, Sendable {
    /// The first background check waits for launch to settle.
    static let launchDelay: TimeInterval = 18
    static let interval: TimeInterval = 6 * 3600
    /// Opening Software Update checks again when the last check is older than this.
    static let pageRefreshAge: TimeInterval = 60
    /// After the paste's own feedback (its sound) has played and the pill has settled.
    static let announceDelay: TimeInterval = 0.9
    /// Lets the network come back after a wake before checking.
    static let wakeDelay: TimeInterval = 10
    static let announceLifetime: TimeInterval = 15
    /// An automatic install waits until nothing has needed the app for this long: no dictation, no call, no window
    /// in use.
    static let autoInstallQuiet: TimeInterval = 120

    var checksAutomatically: Bool
    var current: AppVersion?
    /// The newest published release, if any.
    var latest: Release?
    /// `AppSettings.announcedUpdateVersion`.
    var announcedVersion: String?

    /// The latest release when it is strictly newer than the running version (never for the bare binary).
    var available: Release? {
        guard let latest, let current, latest.version > current else { return nil }
        return latest
    }

    /// Red "1" on General, the Software Update row and the menu item, until it's installed. Turning automatic
    /// checks off means ignoring updates: no badges anywhere.
    var showsBadge: Bool { checksAutomatically && available != nil }

    /// Once per version: closing the toast, or letting it time out, skips that version; a newer one announces again.
    var shouldAnnounce: Bool {
        guard checksAutomatically, let available else { return false }
        guard let announced = announcedVersion.flatMap(AppVersion.init) else { return true }
        return announced < available.version
    }

    static func isDue(lastCheck: Date?, now: Date, maxAge: TimeInterval) -> Bool {
        guard let lastCheck else { return true }
        // A clock set backwards counts as due too.
        return now.timeIntervalSince(lastCheck) >= maxAge || now < lastCheck
    }

    /// How long the background loop sleeps before the next scheduled check.
    static func delayUntilNextCheck(lastCheck: Date?, now: Date) -> TimeInterval {
        guard let lastCheck, now >= lastCheck else { return interval }
        return min(interval, max(60, lastCheck.addingTimeInterval(interval).timeIntervalSince(now)))
    }

    /// The first launch of a newer version than last time ("Updated to …"); never on a fresh install.
    static func isFirstLaunchAfterUpdate(lastLaunched: String?, current: AppVersion) -> Bool {
        guard let previous = lastLaunched.flatMap(AppVersion.init) else { return false }
        return previous < current
    }
}

/// Checks GitHub Releases for new versions, announces them once in the pill, feeds the badges and the Software
/// Update page, and installs them in place.
@MainActor @Observable
final class UpdateCenter {
    enum InstallPhase: Equatable, Sendable {
        case idle
        case downloading(AppVersion, received: Int64, total: Int64?)
        case verifying(AppVersion)
        /// Ready to install; waits while a dictation is recording or being transcribed, or a call is recorded or
        /// transcribed.
        case waitingForDictation(AppVersion)
        /// Downloaded by itself (Install updates automatically): installs and restarts at a quiet moment
        /// (`UpdatePolicy.autoInstallQuiet`), or at once when asked to.
        case waitingForQuiet(AppVersion)
        case installing(AppVersion)
        case restarting(AppVersion)
        /// Installed, but the relaunch didn't start: quitting and reopening finishes it. Installing again would
        /// only replace the app a second time.
        case needsRestart(AppVersion)
        case failed(AppVersion, UpdateInstallError)

        /// Downloading through needing a restart: another install can't start.
        var isBusy: Bool {
            switch self {
            case .idle, .failed: false
            case .downloading, .verifying, .waitingForDictation, .waitingForQuiet, .installing, .restarting,
                 .needsRestart:
                true
            }
        }

        var version: AppVersion? {
            switch self {
            case .idle: nil
            case .downloading(let v, _, _), .verifying(let v), .waitingForDictation(let v), .waitingForQuiet(let v),
                 .installing(let v), .restarting(let v), .needsRestart(let v), .failed(let v, _):
                v
            }
        }
    }

    nonisolated static let availableKey = "update.available"
    nonisolated static let installedKey = "update.installed"

    /// Newest first; drafts and prereleases never get here.
    private(set) var releases: [Release] = []
    /// The last successful check (also restored from disk).
    private(set) var lastChecked: Date?
    /// A check to show: a quiet one (`refresh`) leaves what the last check found up until its answer is in.
    private(set) var isChecking = false
    /// Why the last check failed; cleared by the next success.
    private(set) var checkError: UpdateCheckError?
    private(set) var install: InstallPhase = .idle
    /// The running version; nil for the bare binary.
    let currentVersion: AppVersion?

    // Wiring the composition root adds after init.
    /// A dictation is recording or being transcribed: the announcement and the restart wait for it.
    @ObservationIgnored var isDictationActive: @MainActor () -> Bool = { false }
    /// Anything else a restart would cut short or get in the way of: dictations on their way, Home's work, a call
    /// being recorded or transcribed, a window the user is working in. The restart waits for it too.
    @ObservationIgnored var blocksRestart: @MainActor () -> Bool = { false }
    /// How long nothing has to need the app before an automatic install goes ahead (`UpdatePolicy.autoInstallQuiet`),
    /// and how often a wait looks again.
    @ObservationIgnored var quietPeriod: TimeInterval = UpdatePolicy.autoInstallQuiet
    @ObservationIgnored var waitPoll: Duration = .milliseconds(300)
    @ObservationIgnored var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    @ObservationIgnored var relaunch: @MainActor (URL) throws -> Void = { try Relauncher.spawn(opening: $0) }
    @ObservationIgnored var terminate: @MainActor () -> Void = { NSApp.terminate(nil) }
    @ObservationIgnored var clock: @MainActor () -> Date = { Date() }

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let toasts: ToastCenter
    @ObservationIgnored private let client: UpdateFeedClient?
    @ObservationIgnored private let cacheFile: URL?
    @ObservationIgnored private let makeInstaller: (@MainActor () -> UpdateInstaller?)?
    /// A real .app bundle: background checks, announcements and the post-update notice run only then.
    @ObservationIgnored private let runsInBackground: Bool
    @ObservationIgnored private var etag: String?
    /// The last check attempt, successful or not: it paces background checks.
    @ObservationIgnored private var lastAttempt: Date?
    /// A check is on its way, shown or quiet: another doesn't start.
    @ObservationIgnored private var checkInFlight = false
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?
    @ObservationIgnored private var announceTask: Task<Void, Never>?
    @ObservationIgnored private var installTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: MainNotificationObserver?
    /// When a dictation last started or ended (`noteUse`): an automatic install waits `quietPeriod` after it.
    @ObservationIgnored private var lastUse: Date?
    /// Install Now on an automatic install waiting for its quiet moment: it waits only for what's under way.
    @ObservationIgnored private var installsAsSoonAsFree = false
    /// A version whose automatic install failed or was cancelled: not tried by itself again until the app restarts,
    /// and announced instead, for the Update button.
    @ObservationIgnored private var autoInstallSkipped: AppVersion?

    init(settings: AppSettings, toasts: ToastCenter, currentVersion: AppVersion?, client: UpdateFeedClient?,
         cacheFile: URL?, makeInstaller: (@MainActor () -> UpdateInstaller?)?, runsInBackground: Bool) {
        self.settings = settings
        self.toasts = toasts
        self.currentVersion = currentVersion
        self.client = client
        self.cacheFile = cacheFile
        self.makeInstaller = makeInstaller
        self.runsInBackground = runsInBackground
    }

    /// GitHub for real. Background checks only when running as an .app (not `swift run`, the CLI or tests).
    static func live(settings: AppSettings, toasts: ToastCenter, paths: AppPaths) -> UpdateCenter {
        let version = AppVersion.running
        let bundle = Bundle.main.bundleURL
        let isAppBundle = bundle.pathExtension == "app"
        let identifier = Bundle.main.bundleIdentifier ?? Log.subsystem
        var makeInstaller: (@MainActor () -> UpdateInstaller?)?
        if isAppBundle {
            makeInstaller = { UpdateInstaller.live(target: bundle, bundleIdentifier: identifier, requirement: .runningApp) }
        }
        return UpdateCenter(
            settings: settings, toasts: toasts, currentVersion: version, client: .live(version: version),
            cacheFile: paths.updateFeedFile, makeInstaller: makeInstaller, runsInBackground: isAppBundle)
    }

    /// Frozen state for snapshots and tests: never checks, downloads or installs.
    static func preview(settings: AppSettings, toasts: ToastCenter? = nil,
                        current: AppVersion? = PreviewFixtures.installedVersion,
                        releases: [Release] = PreviewFixtures.releases(upTo: PreviewFixtures.installedVersion),
                        lastChecked: Date? = Date().addingTimeInterval(-5 * 60), isChecking: Bool = false,
                        checkError: UpdateCheckError? = nil, install: InstallPhase = .idle) -> UpdateCenter {
        let center = UpdateCenter(settings: settings, toasts: toasts ?? .preview([]), currentVersion: current, client: nil,
                                  cacheFile: nil, makeInstaller: nil, runsInBackground: false)
        center.releases = releases
        center.lastChecked = lastChecked
        center.isChecking = isChecking
        center.checkError = checkError
        center.install = install
        return center
    }

    // MARK: State

    var policy: UpdatePolicy {
        UpdatePolicy(checksAutomatically: settings.checkForUpdatesAutomatically, current: currentVersion,
                     latest: releases.first, announcedVersion: settings.announcedUpdateVersion)
    }

    var availableUpdate: Release? { policy.available }
    var showsBadge: Bool { policy.showsBadge }

    // MARK: Lifecycle

    /// Restores the cached feed, notes an update that just happened, and starts background checks.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        loadCache()
        guard runsInBackground else { return }
        noteLaunch()
        scheduleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(UpdatePolicy.launchDelay))
            var isFirst = true
            while !Task.isCancelled {
                guard let delay = await self?.scheduledCheck(force: isFirst) else { return }
                isFirst = false
                try? await Task.sleep(for: .seconds(delay))
            }
        }
        wakeObserver = MainNotificationObserver(center: NSWorkspace.shared.notificationCenter,
                                                name: NSWorkspace.didWakeNotification) { [weak self] in
            self?.systemDidWake()
        }
    }

    func stop() {
        scheduleTask?.cancel()
        announceTask?.cancel()
        wakeObserver = nil
    }

    /// Checks when automatic checks are on and one is due (always right after launch); returns the next wait.
    private func scheduledCheck(force: Bool) async -> TimeInterval {
        if settings.checkForUpdatesAutomatically,
           force || UpdatePolicy.isDue(lastCheck: lastAttempt, now: clock(), maxAge: UpdatePolicy.interval) {
            await refresh()
        }
        return UpdatePolicy.delayUntilNextCheck(lastCheck: lastAttempt, now: clock())
    }

    private func systemDidWake() {
        guard settings.checkForUpdatesAutomatically,
              UpdatePolicy.isDue(lastCheck: lastAttempt, now: clock(), maxAge: UpdatePolicy.interval) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(UpdatePolicy.wakeDelay))
            await self?.refresh()
        }
    }

    // MARK: Checking

    /// "Check Now": always checks, whatever the setting.
    func checkNow() {
        Task { await check() }
    }

    /// Software Update on screen: a check older than a minute is refreshed, whatever the setting.
    func refreshIfStale() {
        guard UpdatePolicy.isDue(lastCheck: lastAttempt ?? lastChecked, now: clock(), maxAge: UpdatePolicy.pageRefreshAge)
        else { return }
        Task { await refresh() }
    }

    /// A check nobody pressed a button for: quiet when there's an answer on show already, so it isn't taken down and put
    /// back a moment later.
    private func refresh() async {
        await check(quietly: lastChecked != nil && checkError == nil)
    }

    /// Failures are logged and kept for the Software Update page; nothing else shows them. `quietly`: `isChecking` stays
    /// off, unless Check Now is pressed meanwhile.
    func check(quietly: Bool = false) async {
        guard let client else { return }
        guard !checkInFlight else {
            if !quietly { isChecking = true }
            return
        }
        checkInFlight = true
        isChecking = !quietly
        lastAttempt = clock()
        defer {
            checkInFlight = false
            isChecking = false
        }
        do {
            // Only a feed this copy has seen can be revalidated (an empty one included).
            switch try await client.fetch(etag: lastChecked == nil ? nil : etag) {
            case .releases(let list, let tag):
                releases = list
                etag = tag
            case .notModified:
                break
            }
            lastChecked = clock()
            checkError = nil
            saveCache(feedURL: client.feedURL)
            Log.app.info("Update check: latest \(self.releases.first?.version.description ?? "none", privacy: .public), running \(self.currentVersion?.description ?? "unknown", privacy: .public)")
            DiagnosticLog.shared.event(.updates, "update.checked", [
                "latest": releases.first?.version.description ?? "none", "running": currentVersion?.description])
            autoInstallIfDue()
        } catch {
            checkError = error
            Log.app.error("Update check failed: \(String(describing: error), privacy: .public)")
            DiagnosticLog.shared.event(.updates, "update.checkFailed", ["code": error])
        }
    }

    private func loadCache() {
        guard let cacheFile, let cache = UpdateFeedCache.load(from: cacheFile) else { return }
        releases = GitHubReleases.sorted(cache.releases)
        lastChecked = cache.lastChecked
        lastAttempt = cache.lastChecked
        // An ETag belongs to the feed it came from (TT_UPDATE_FEED_URL can point elsewhere).
        etag = cache.feedURL == client?.feedURL ? cache.etag : nil
    }

    private func saveCache(feedURL: URL) {
        guard let cacheFile, let lastChecked else { return }
        do {
            try UpdateFeedCache(feedURL: feedURL, releases: releases, etag: etag, lastChecked: lastChecked).save(to: cacheFile)
        } catch {
            Log.app.error("Couldn't save the update feed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Announcing

    /// A dictation was just pasted: the moment to say the app was updated, or to mention a new version once per
    /// version. The user is looking at the pill then, instead of at whatever else was on screen at launch.
    func dictationDelivered() {
        guard runsInBackground, !install.isBusy, settings.updatedVersionToAnnounce != nil || policy.shouldAnnounce
        else { return }
        announceTask?.cancel()
        announceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(UpdatePolicy.announceDelay))
            guard !Task.isCancelled else { return }
            self?.announceIfDue()
        }
    }

    /// A queued dictation failed right after one was pasted: its error toast has the pill to itself, and the
    /// announcement waits for the next paste.
    func dictationFailed() {
        announceTask?.cancel()
        announceTask = nil
    }

    /// Posts the toast and marks the version announced at once: Update, What's New, the close button and a
    /// timeout all end it for this version. Waits for the next dictation if a new one already started. "Updated to …"
    /// goes first, alone: a new version waits for the paste after.
    func announceIfDue() {
        guard !isDictationActive() else { return }
        if let updated = settings.updatedVersionToAnnounce {
            settings.updatedVersionToAnnounce = nil
            guard let current = currentVersion, updated == current.description else { return }
            let notes = releases.first { $0.version == current }?.notes
            toasts.post(Self.installedNotice(current, notes: notes))
            return
        }
        guard policy.shouldAnnounce, !install.isBusy, let release = availableUpdate else { return }
        // One that installs itself needs no Update button.
        guard !installsAutomatically(release) else { return }
        settings.announcedUpdateVersion = release.version.description
        toasts.post(Self.availableNotice(release))
        Log.app.info("Announced update \(release.version.description, privacy: .public)")
    }

    nonisolated static func availableNotice(_ release: Release) -> Notice {
        Notice(dedupeKey: availableKey, style: .info, symbol: "arrow.down.circle",
               title: "\(Brand.name) \(release.version) is available",
               body: ReleaseNotes.summary(release.notes) ?? "See what’s new and update in one click.",
               actions: [NoticeAction(title: "Update", kind: .installUpdate, isPrimary: true),
                         NoticeAction(title: "What’s New", kind: .openHub(.softwareUpdate))],
               lifetime: .seconds(UpdatePolicy.announceLifetime))
    }

    /// `notes`: the new version's release notes, when the cached feed has them.
    nonisolated static func installedNotice(_ version: AppVersion, notes: String? = nil) -> Notice {
        Notice(dedupeKey: installedKey, style: .success, symbol: "checkmark.circle.fill",
               title: "Updated to \(Brand.name) \(version)",
               body: notes.flatMap { ReleaseNotes.summary($0) } ?? "See what’s changed in this version.",
               actions: [NoticeAction(title: "What’s New", kind: .openHub(.softwareUpdate), isPrimary: true)],
               lifetime: .seconds(10))
    }

    /// Records this launch's version; the first launch after an update says so in the pill after the next dictation
    /// (`dictationDelivered`), when the user is looking, rather than now, when they may not be.
    private func noteLaunch() {
        guard let current = currentVersion else { return }
        let updated = UpdatePolicy.isFirstLaunchAfterUpdate(lastLaunched: settings.lastLaunchedVersion, current: current)
        settings.lastLaunchedVersion = current.description
        if updated { settings.updatedVersionToAnnounce = current.description }
    }

    // MARK: Installing

    /// "Update Now", the toast's Update: download, verify, install, relaunch, with progress on the page. On an
    /// automatic install waiting for its quiet moment, Install Now: it goes as soon as nothing is under way.
    func installUpdate() {
        if case .waitingForQuiet = install {
            installsAsSoonAsFree = true
            return
        }
        guard !install.isBusy, let release = availableUpdate else { return }
        toasts.dismiss(dedupeKey: Self.availableKey)
        guard let installer = makeInstaller?() else {
            install = .failed(release.version, .adHocSigned)
            return
        }
        installTask = Task { [weak self] in await self?.run(installer, release, automatic: false) }
    }

    /// Install updates automatically: a newer version found is downloaded and checked at once, and installed with a
    /// restart at a quiet moment (`waitForQuiet`). Once per version a launch: a failed or cancelled one waits for the
    /// toast's Update, or the next launch.
    func autoInstallIfDue() {
        guard !install.isBusy, let release = availableUpdate, installsAutomatically(release),
              let installer = makeInstaller?() else { return }
        installsAsSoonAsFree = false
        DiagnosticLog.shared.event(.updates, "update.autoStarted", ["version": release.version.description])
        installTask = Task { [weak self] in await self?.run(installer, release, automatic: true) }
    }

    /// `release` installs itself: automatic installs are on, this copy can update itself, and installing this version
    /// by itself hasn't failed or been cancelled since launch.
    private func installsAutomatically(_ release: Release) -> Bool {
        runsInBackground && makeInstaller != nil && settings.checkForUpdatesAutomatically
            && settings.installUpdatesAutomatically && autoInstallSkipped != release.version
    }

    /// A dictation started or ended: an automatic install waits `quietPeriod` from now.
    func noteUse() {
        lastUse = clock()
    }

    /// Something a restart would cut short or get in the way of is under way.
    private var restartIsBlocked: Bool { isDictationActive() || blocksRestart() }

    /// Until nothing has needed the app for `quietPeriod` (from the last dictation, or from now if something is
    /// under way), or Install Now.
    private func waitForQuiet() async throws {
        while !installsAsSoonAsFree {
            let now = clock()
            if restartIsBlocked { lastUse = now }
            if !restartIsBlocked, lastUse.map({ now.timeIntervalSince($0) >= quietPeriod || now < $0 }) ?? true {
                return
            }
            try await Task.sleep(for: waitPoll)
        }
    }

    /// Stops a download (or the wait for a dictation); nothing is installed.
    func cancelInstall() {
        installTask?.cancel()
    }

    /// "Quit" once the update is installed but the relaunch didn't start.
    func quitToFinishUpdate() {
        terminate()
    }

    func openReleasePage(_ release: Release? = nil) {
        openURL(release?.pageURL ?? Brand.releasesPage)
    }

    private func run(_ installer: UpdateInstaller, _ release: Release, automatic: Bool) async {
        let version = release.version
        install = .downloading(version, received: 0, total: release.installableAsset.map(\.size))
        var prepared: PreparedUpdate?
        do {
            let ready = try await installer.prepare(release) { [weak self] step in
                Task { @MainActor in self?.apply(step, version) }
            }
            prepared = ready
            if automatic {
                install = .waitingForQuiet(version)
                try await waitForQuiet()
            }
            if restartIsBlocked {
                install = .waitingForDictation(version)
                while restartIsBlocked {
                    try await Task.sleep(for: waitPoll)
                }
            }
            try Task.checkCancellation()
            install = .installing(version)
            prepared = nil
            try installer.install(ready)
            install = .restarting(version)
            Log.app.notice("Installed \(version.description, privacy: .public); relaunching")
            DiagnosticLog.shared.event(.updates, "update.installed", ["version": version.description])
            do {
                try relaunch(installer.target)
            } catch {
                Log.app.error("Couldn't relaunch after the update: \(error.localizedDescription, privacy: .public)")
                install = .needsRestart(version)
                return
            }
            terminate()
        } catch {
            if let prepared { installer.discard(prepared) }
            if automatic { autoInstallSkipped = version }
            let failure = (error as? UpdateInstallError)
                ?? (error is CancellationError ? .cancelled : .installFailed(error.localizedDescription))
            Log.app.error("Update to \(version.description, privacy: .public) failed: \(String(describing: failure), privacy: .public)")
            DiagnosticLog.shared.event(.updates, "update.failed", ["version": version.description, "code": failure])
            switch failure {
            case .cancelled:
                install = .idle
            case .noInstallableAsset:
                openReleasePage(release)
                install = .failed(version, failure)
            default:
                install = .failed(version, failure)
            }
        }
    }

    /// Progress hops here from the download's thread; a step that arrives after the flow moved on is dropped.
    private func apply(_ step: UpdateInstaller.Step, _ version: AppVersion) {
        switch (step, install) {
        case (.downloading(let received, let total), .downloading(let v, _, _)) where v == version:
            install = .downloading(version, received: received, total: total)
        case (.unpacking, .downloading(let v, _, _)) where v == version,
             (.verifying, .downloading(let v, _, _)) where v == version:
            install = .verifying(version)
        default:
            break
        }
    }
}

// MARK: - Formatting

/// Copy for the Software Update page and its General row.
enum UpdateFormat {
    private static let locale = Locale(identifier: "en_US")

    /// "Checked today at 14:05", "Checked yesterday at 9:12", "Checked on Monday at 9:12", "Checked on Sep 12 at 9:12".
    static func checkedLine(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let day = Fmt.relativeDay(date, now: now, calendar: calendar)
        let time = Fmt.time(date)
        switch day {
        case "Today": return "Checked today at \(time)"
        case "Yesterday": return "Checked yesterday at \(time)"
        default: return "Checked on \(day) at \(time)"
        }
    }

    /// "checked just now", "checked 5 min ago", "checked 3 h ago", "checked yesterday", "checked Sep 12".
    static func checkedAgo(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "checked just now" }
        if seconds < 3600 { return "checked \(Int(seconds / 60)) min ago" }
        if calendar.isDate(date, inSameDayAs: now) { return "checked \(Int(seconds / 3600)) h ago" }
        let day = Fmt.relativeDay(date, now: now, calendar: calendar)
        return day == "Yesterday" ? "checked yesterday" : "checked \(day)"
    }

    /// "Sep 20", or "Sep 20, 2025" in another year.
    static func date(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "MMMdyyyy")
        return formatter.string(from: date)
    }

    /// "4.2 of 12.4 MB" (the count drops a unit it shares with the total), "820 KB of 12.4 MB", or just "4.2 MB".
    static func progress(received: Int64, total: Int64?) -> String {
        guard let total, total > 0 else { return Fmt.bytes(received) }
        let whole = Fmt.bytes(total)
        var part = Fmt.bytes(min(received, total))
        if let unit = whole.split(separator: " ").last, part.hasSuffix(" \(unit)") {
            part.removeLast(unit.count + 1)
        }
        return "\(part) of \(whole)"
    }

    /// The Software Update row's subtitle in General.
    /// Same precedence as the Software Update page's status row.
    @MainActor static func summary(_ center: UpdateCenter, now: Date) -> String {
        if case .needsRestart(let version) = center.install { return "Reopen \(Brand.name) to finish updating to \(version)" }
        if case .waitingForQuiet(let version) = center.install { return "\(version) installs when you’re not using it" }
        if let version = center.install.version, center.install.isBusy {
            return "Updating to \(version)…"
        }
        if center.isChecking { return "Checking…" }
        if let available = center.availableUpdate { return "\(Brand.name) \(available.version) is available" }
        if center.checkError != nil { return "Couldn’t check for updates" }
        if let checked = center.lastChecked { return "Up to date · \(checkedAgo(checked, now: now))" }
        return center.currentVersion.map { "Version \($0)" } ?? "Check for new versions"
    }
}
