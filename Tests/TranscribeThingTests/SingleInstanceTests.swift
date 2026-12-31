import Testing
@testable import TranscribeThing

@Suite struct SingleInstanceTests {
    @Test func theInstalledAppStarts() {
        #expect(SingleInstance.refusal(bundleIdentifier: SingleInstance.bundleIdentifier, arguments: []) == nil)
        #expect(SingleInstance.refusal(bundleIdentifier: SingleInstance.bundleIdentifier,
                                       arguments: ["-AppleLanguages", "(en)"]) == nil)
    }

    /// macOS opened the bare binary at login, next to the installed app: both took fn and both pasted.
    @Test func theBareBinaryNeverStartsAsTheApp() {
        #expect(SingleInstance.refusal(bundleIdentifier: nil, arguments: []) != nil)
        #expect(SingleInstance.refusal(bundleIdentifier: "com.apple.dt.xctest", arguments: []) != nil)
    }

    @Test func anUnknownFlagIsNamed() throws {
        let refusal = try #require(SingleInstance.refusal(bundleIdentifier: nil, arguments: ["--help"]))
        #expect(refusal.contains("--help"))
    }
}
