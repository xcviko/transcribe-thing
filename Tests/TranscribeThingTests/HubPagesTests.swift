import Foundation
import Testing
@testable import TranscribeThing

@MainActor
@Suite struct ReadAloudPageTests {
    /// The page names the shortcut that's set, and none when there is none.
    @Test func namesTheShortcutThatIsSet() {
        #expect(ReadAloudPage.subtitle(.fnS).contains("press fn S:"))
        let moved = Shortcut(modifiers: [], keyCode: KeyCode.f5)
        #expect(ReadAloudPage.subtitle(moved).contains("press F5:"))
        #expect(!ReadAloudPage.subtitle(moved).contains("fn S"))
        #expect(!ReadAloudPage.subtitle(nil).contains("fn S"))
    }
}

/// A voice's sample on Read Aloud's page, with the speech made here instead of by Fish Audio.
@MainActor
@Suite(.serialized) struct VoicePreviewTests {
    private typealias Speech = AsyncThrowingStream<Data, Error>

    /// It's handed to the player as it comes in, not once all of it is there.
    @Test func aSamplePlaysBeforeAllOfItIsIn() async throws {
        let preview = VoicePreview()
        let (speech, continuation) = Speech.makeStream()
        preview.speechOverride = { _, _, _ in speech }
        preview.toggle(.male, key: "key")
        #expect(preview.state(of: .male) == .loading)
        // A tenth of a second of silence, and more to come.
        continuation.yield(Data(count: Int(ReadAloudPlayer.sampleRate / 10) * 2))
        try await waitUntil { preview.state(of: .male) == .playing }
        preview.stop()
        #expect(preview.state(of: .male) == .idle && preview.problem == nil)
    }

    @Test func aFailedSampleSaysWhyUntilTheNextPress() async throws {
        let preview = VoicePreview()
        preview.speechOverride = { _, _, _ in Speech { $0.finish(throwing: FishAudioError.offline) } }
        preview.toggle(.female, key: "key")
        try await waitUntil { preview.problem != nil }
        #expect(preview.problem == FishAudioError.offline.message)
        #expect(preview.state(of: .female) == .idle)

        let (speech, continuation) = Speech.makeStream()
        preview.speechOverride = { _, _, _ in speech }
        preview.toggle(.female, key: "key")
        #expect(preview.problem == nil)
        #expect(preview.state(of: .female) == .loading, "the failed one isn't kept")
        preview.stop()
        continuation.finish()
    }
}
