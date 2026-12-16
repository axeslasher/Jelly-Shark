@testable import AetherEnginePlayback
import Features
import Foundation
import JellyfinKit
import Testing

/// The adapter before any load: the registry builds one per player
/// presentation and discards all but the first, so construction has to be
/// inert, and every call the session layer can make early has to be safe.
@MainActor
@Suite("Aether player engine")
struct AetherPlayerEngineTests {
    @Test("A new engine has loaded nothing and shows nothing")
    func startsInert() {
        let engine = AetherPlayerEngine()

        #expect(!engine.isLoaded)
        #expect(engine.renderRoute == nil)
        #expect(engine.currentTimeSeconds == nil)
        #expect(engine.observedPlayheadSeconds == nil)
        #expect(engine.currentErrorDescription == nil)
        #expect(engine.transportStatus == .paused)
        #expect(engine.audibleOptions.isEmpty)
        #expect(engine.legibleOptions.isEmpty)
        #expect(engine.systemMenuSubtitlePositions.isEmpty)
        #expect(engine.systemMenuSubtitlePick == .none)
        #expect(engine.deliveryProgress() == DeliveryProgress())
    }

    @Test("Calls that arrive before a load are refused or ignored, not crashed on")
    func earlyCallsAreSafe() {
        let engine = AetherPlayerEngine()

        engine.play()
        engine.pause()
        engine.selectAudible(position: 0)
        engine.setUpNextProposal(nil)
        engine.applyEnrichedMetadata(chapterArtwork: [1: Data()], posterData: Data())
        engine.suspendForRebuild()
        engine.teardown()

        #expect(!engine.selectSubtitleInPlace(InPlaceSubtitle(embeddedPosition: 0)))
        #expect(!engine.selectSubtitleInPlace(nil))
        #expect(!engine.isLoaded)
    }

    @Test("It has no engine behind it: the hand-off belongs to the registry's wrapper")
    func doesNotHandOffItself() {
        #expect(!AetherPlayerEngine().handOffToDefaultEngine())
    }

    @Test("The viewer's streaming cap narrows the declaration and is reported back")
    func streamingCapNarrowsCapabilities() {
        let capped = AetherPlayerEngine(streamingBitrateCap: 4_000_000)
        let open = AetherPlayerEngine()

        #expect(capped.streamingBitrateCap == 4_000_000)
        #expect(capped.capabilities.maxStreamingBitrate == 4_000_000)
        #expect(open.streamingBitrateCap == nil)
        #expect(open.capabilities == AetherCapabilities.current)
    }

    @Test("The app draws subtitles on Apple TV only")
    func drawsSubtitlesOnTVOnly() {
        #if os(tvOS)
            #expect(AetherPlayerEngine().drawsSubtitlesInApp)
        #else
            #expect(!AetherPlayerEngine().drawsSubtitlesInApp)
        #endif
    }

    @Test("The access token is found in a stream URL, whatever the case of its name")
    func findsTheCredential() throws {
        let direct = try #require(URL(string: "https://example.com/Videos/1/stream.mkv?static=true&ApiKey=token-123&DeviceId=d"))
        let lower = try #require(URL(string: "https://example.com/Videos/1/stream.mkv?apikey=token-456"))
        let loopback = try #require(URL(string: "http://127.0.0.1:8123/master.m3u8"))

        #expect(AetherPlayerEngine.credential(in: direct) == "token-123")
        #expect(AetherPlayerEngine.credential(in: lower) == "token-456")
        #expect(AetherPlayerEngine.credential(in: loopback) == nil)
    }
}
