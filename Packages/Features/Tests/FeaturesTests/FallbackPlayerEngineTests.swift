@testable import Features
import Foundation
import JellyfinKit
import Testing

/// The wrapper the registry puts around a registered engine: it answers as
/// that engine until the session is handed off, and as the default engine
/// after. Two stubs stand in for the pair, so every forward is checkable
/// without a player.
@MainActor
@Suite("Fallback player engine")
struct FallbackPlayerEngineTests {
    /// An engine that is also hostable, which is what the wrapper holds.
    private final class HostedMockEngine: MockPlayerEngine, PlayerEngineHosting {
        var renderRoute: PlayerRenderRoute?
    }

    private func makeWrapper() -> (wrapper: FallbackPlayerEngine, primary: HostedMockEngine, fallback: HostedMockEngine) {
        let primary = HostedMockEngine()
        let fallback = HostedMockEngine()
        var narrowed = AVFoundationPlayerEngine.capabilities
        narrowed.name = "registered"
        primary.capabilities = narrowed
        let wrapper = FallbackPlayerEngine(primary: primary) { fallback }
        return (wrapper, primary, fallback)
    }

    private var metadata: PlayerSessionMetadata {
        PlayerSessionMetadata(
            item: MediaItem(id: "movie-1", name: "Test Movie", type: .movie),
            chapters: [],
            durationSeconds: nil,
        )
    }

    @Test("Before a hand-off every call reaches the registered engine")
    func forwardsToPrimary() {
        let (wrapper, primary, fallback) = makeWrapper()
        primary.drawsSubtitlesInApp = true
        primary.systemMenuSubtitlePositions = [0, 2]
        primary.systemMenuSubtitlePick = .embedded(2)

        wrapper.load(url: URL(string: "https://example.com/a.mkv")!, metadata: metadata, loadsLegibleOptions: false)
        wrapper.play()

        #expect(primary.loadRequests.count == 1)
        #expect(primary.playCount == 1)
        #expect(fallback.loadRequests.isEmpty)
        #expect(wrapper.capabilities.name == "registered")
        #expect(wrapper.isLoaded)
        // These four have protocol defaults, which would otherwise answer
        // for the wrapper and switch the registered engine's subtitles off
        #expect(wrapper.drawsSubtitlesInApp)
        #expect(wrapper.systemMenuSubtitlePositions == [0, 2])
        #expect(wrapper.systemMenuSubtitlePick == .embedded(2))
        #expect(wrapper.selectSubtitleInPlace(InPlaceSubtitle(embeddedPosition: 2)))
        #expect(primary.subtitleInPlaceSelections == [2])
    }

    @Test("A hand-off tears the registered engine down and answers as the default one")
    func handOffSwitchesEngines() {
        let (wrapper, primary, fallback) = makeWrapper()
        primary.drawsSubtitlesInApp = true
        wrapper.load(url: URL(string: "https://example.com/a.mkv")!, metadata: metadata, loadsLegibleOptions: false)

        #expect(wrapper.handOffToDefaultEngine())

        #expect(primary.teardownCount == 1)
        #expect(!wrapper.isLoaded)
        #expect(!wrapper.drawsSubtitlesInApp)
        #expect(wrapper.capabilities.name == AVFoundationPlayerEngine.capabilities.name)

        wrapper.load(url: URL(string: "https://example.com/master.m3u8")!, metadata: metadata, loadsLegibleOptions: true)
        #expect(fallback.loadRequests.count == 1)
        #expect(primary.loadRequests.count == 1)
    }

    @Test("There is one hand-off: the default engine has nothing behind it")
    func handOffHappensOnce() {
        let (wrapper, _, _) = makeWrapper()

        #expect(wrapper.handOffToDefaultEngine())
        #expect(!wrapper.handOffToDefaultEngine())
    }

    @Test("Events come from whichever engine is live, and a torn-down one is not heard")
    func eventsFollowTheLiveEngine() {
        let (wrapper, primary, fallback) = makeWrapper()
        var received: [String] = []
        wrapper.onEvent = { event in
            if case let .deliveryFailed(_, cause) = event {
                received.append(cause)
            }
        }

        primary.send(.deliveryFailed(reason: nil, cause: "primary"))
        _ = wrapper.handOffToDefaultEngine()
        primary.send(.deliveryFailed(reason: nil, cause: "late primary"))
        fallback.send(.deliveryFailed(reason: nil, cause: "fallback"))

        #expect(received == ["primary", "fallback"])
    }
}
