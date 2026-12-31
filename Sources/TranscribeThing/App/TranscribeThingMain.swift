import AppKit

/// Entry point, called from the executable's main.swift.
public enum TranscribeThingMain {
    /// NSApplication.delegate is weak: keep the delegate in a static, not a local.
    @MainActor private static var delegate: AppDelegate?

    /// `nonisolated` + `assumeIsolated` so a Swift 5 mode main.swift can call it (top-level code there
    /// isn't main-actor isolated). main.swift always runs on the main thread.
    public nonisolated static func run() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // A browser starting the extension's native messaging host: a relay to the running app, before anything of
        // the app's own (no settings, no hotkeys, no windows).
        if NativeHostCLI.handles(arguments) {
            NativeHostCLI.run(arguments)
        }
        MainActor.assumeIsolated {
            if arguments.contains("--snapshots") {
                exit(SnapshotRunner.run(arguments: arguments))
            }
            if arguments.contains("--pill-film") {
                exit(PillFilm.run(arguments: arguments))
            }
            if EngineCLI.handles(arguments) {
                EngineCLI.run(arguments)
            }
            if AudioWatchCLI.handles(arguments) {
                AudioWatchCLI.run(arguments)
            }
            if CallsEchoCLI.handles(arguments) {
                CallsEchoCLI.run(arguments)
            }
            if CallsCLI.handles(arguments) {
                CallsCLI.run(arguments)
            }
            if UpdateCLI.handles(arguments) {
                UpdateCLI.run(arguments)
            }
            if let refusal = SingleInstance.refusal(bundleIdentifier: Bundle.main.bundleIdentifier,
                                                    arguments: arguments) {
                FileHandle.standardError.write(Data((refusal + "\n").utf8))
                exit(EX_USAGE)
            }
            let app = NSApplication.shared
            let appDelegate = AppDelegate()
            delegate = appDelegate
            app.delegate = appDelegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }
}
