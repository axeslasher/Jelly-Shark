@testable import Features
import Foundation
import JellyfinKit
import Testing

/// The time limit (the trait's floor) is a tripwire, not a budget: these tests
/// exercise builds that cancel-and-await each other (#212), and a regression in
/// any park point's cancellation-awareness would otherwise present as a wedged
/// runner with no named test. Sixty seconds turns that into a red test.
@Suite("PlaybackViewModel", .timeLimit(.minutes(1)))
@MainActor
struct PlaybackViewModelTests {
    private func makeMovie(resumeTicks: Int64? = nil) -> MediaItem {
        MediaItem(
            id: "movie-1",
            name: "Test Movie",
            type: .movie,
            runTimeTicks: 72_000_000_000,
            userData: resumeTicks.map { UserData(playbackPositionTicks: $0) },
        )
    }

    /// Every suite member drives the view model through a mock engine; the
    /// engine comes back alongside so tests can assert on what reached it
    private func makePlayback(
        client: MockJellyfinClient,
        item: MediaItem,
        progressInterval: Duration = .seconds(10),
        mediaSourceId: String? = nil,
        displaySupportsHDR: Bool? = nil,
        deliveries: DeliveryRecorder? = nil,
    ) -> (viewModel: PlaybackViewModel, engine: MockPlayerEngine) {
        let engine = MockPlayerEngine()
        let defaultDelivery: StreamDeliveryFactory = { resolution, context, client, displaySupportsHDR in
            StreamDeliverySelector.delivery(
                for: resolution,
                context: context,
                client: client,
                displaySupportsHDR: displaySupportsHDR,
            )
        }
        let viewModel = PlaybackViewModel(
            client: client,
            item: item,
            engine: engine,
            progressInterval: progressInterval,
            mediaSourceId: mediaSourceId,
            // No sample spacing: these tests drive heartbeats back to back,
            // and the spacing rule has its own suite (ServerOutageMonitorTests)
            outageMonitor: ServerOutageMonitor(minimumSampleSpacing: .zero),
            // Unset means the real display, which is what every test that
            // predates #218 exercised — their sources are outside the remux
            // population either way.
            displaySupportsHDR: { displaySupportsHDR ?? StreamDeliverySelector.displaySupportsHDR },
            makeDelivery: deliveries?.factory ?? defaultDelivery,
        )
        return (viewModel, engine)
    }

    /// Stands in for a real delivery so a test can drive the remux
    /// population without an in-app remux session reaching for the network,
    /// and can read back the display value the view model passed — the one
    /// value that must drive both the delivery route and the subtitle menu.
    @MainActor
    final class DeliveryRecorder {
        private(set) var displayValues: [Bool] = []
        private(set) var contexts: [DeliveryContext] = []

        var factory: StreamDeliveryFactory {
            { [self] resolution, context, _, displaySupportsHDR in
                contexts.append(context)
                displayValues.append(displaySupportsHDR)
                return PassthroughDelivery(resolution: resolution)
            }
        }
    }

    @MainActor
    final class PassthroughDelivery: StreamDelivery {
        var onPermanentFailure: (() -> Void)?
        private let resolution: StreamResolution

        init(resolution: StreamResolution) {
            self.resolution = resolution
        }

        func prepare() async -> DeliveredStream {
            DeliveredStream(url: resolution.url, playMethod: resolution.playMethod)
        }

        func stop() {}
    }

    @Test("start() transitions to playing and reports start")
    func startReachesPlaying() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        #expect(viewModel.state == .idle)
        await viewModel.start()

        #expect(viewModel.state == .playing)
        #expect(engine.isLoaded)
        #expect(engine.playCount == 1)
        #expect(viewModel.mediaSource?.id == "source-1")
        #expect(client.startReports.count == 1)
        #expect(client.startReports[0].itemId == "movie-1")
        #expect(client.startReports[0].positionTicks == 0)
    }

    @Test("The viewer's quality cap reaches both server-facing calls")
    func qualityCapReachesBothServerCalls() async {
        // #168: a tier is only real if it survives the whole path — the
        // PlaybackInfo request, which is what decides SupportsDirectPlay,
        // and the stream URL, which carries VideoBitrate. Asserting on the
        // engine's declaration alone would still pass if the session layer
        // dropped it between the two.
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.streamingBitrateCap = 2_000_000
        engine.capabilities = AVFoundationPlayerEngine.capabilities
            .cappedStreamingBitrate(to: 2_000_000)

        await viewModel.start()

        #expect(client.receivedCapabilities.last?.maxStreamingBitrate == 2_000_000)
        #expect(client.resolveStreamCapabilities.last?.maxStreamingBitrate == 2_000_000)
    }

    @Test("The default tier sends the engine's declared ceiling to both calls")
    func defaultTierSendsTheDeclaredCeiling() async {
        // The other half of the same claim: an untouched install must still
        // negotiate at 120 Mbps, or direct play stops being offered for
        // files it is offered for today.
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(client.receivedCapabilities.last?.maxStreamingBitrate == 120_000_000)
        #expect(client.resolveStreamCapabilities.last?.maxStreamingBitrate == 120_000_000)
    }

    @Test("start() requests playback info with the resume position")
    func startWithResumePosition() async {
        let client = MockJellyfinClient()
        let resumeTicks: Int64 = 6_000_000_000 // 10 minutes
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: resumeTicks))

        await viewModel.start()

        #expect(client.playbackInfoRequests.count == 1)
        #expect(client.playbackInfoRequests[0].startTimeTicks == resumeTicks)
        #expect(client.startReports[0].positionTicks == resumeTicks)
        #expect(engine.resumeSeeks == [600])
    }

    @Test("start() failure surfaces as failed state")
    func startFailure() async {
        let client = MockJellyfinClient()
        client.playbackInfoResult = .failure(APIError.generic("Playback not possible"))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .failed("Playback not possible"))
        #expect(engine.loadRequests.isEmpty)
        #expect(client.startReports.isEmpty)
    }

    @Test("Empty media sources surface as failed state")
    func emptyMediaSources() async {
        let client = MockJellyfinClient()
        client.playbackInfoResult = .success(PlaybackSessionInfo(playSessionId: "s", mediaSources: []))
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .failed("No playable media sources for this item"))
        // The same catalog text live playback shows for the same failure
        #expect(viewModel.state == .failed(APIError.noPlayableMediaSources.localizedDescription))
    }

    @Test("stop() reports stopped, tears the engine down, and is idempotent")
    func stopReportsAndIsIdempotent() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.stop()
        await viewModel.stop()

        #expect(client.stopReports.count == 1)
        #expect(client.stopReports[0].itemId == "movie-1")
        #expect(engine.teardownCount == 1)
        #expect(!engine.isLoaded)
    }

    /// Poll until the condition holds (bounded), so timer-driven assertions stay
    /// fast when healthy and tolerant when the machine is loaded. A fixed sleep
    /// would measure wall-clock the test does not control, which flakes on CI.
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Progress is reported periodically")
    func progressReporting() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            progressInterval: .milliseconds(50),
        )

        await viewModel.start()
        await waitUntil { client.progressReports.count >= 2 }
        await viewModel.stop()

        #expect(client.progressReports.count >= 2)
        #expect(client.progressReports.allSatisfy { $0.itemId == "movie-1" })
    }

    // MARK: - Server outage (#188)

    /// Drive one heartbeat through the transport-status event — the same
    /// `reportProgress` the interval timer calls, without the timer — and
    /// wait for its verdict. Waiting on the monitor rather than the mock:
    /// the mock records the attempt before it throws, one actor hop before
    /// the view model folds the outcome in, and an assertion in that gap
    /// reads the previous verdict.
    private func heartbeat(_ viewModel: PlaybackViewModel, _ engine: MockPlayerEngine) async {
        let expected = viewModel.outageMonitor.sampleCount + 1
        engine.send(.transportStatusChanged)
        await waitUntil { viewModel.outageMonitor.sampleCount >= expected }
    }

    @Test("Consecutive failed heartbeats on a frozen playhead raise the outage without failing the session")
    func outageSurfacesWithoutFailing() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")

        await heartbeat(viewModel, engine)
        #expect(viewModel.outage == nil)

        await heartbeat(viewModel, engine)

        #expect(viewModel.outage == .unreachable)
        // Non-fatal: the player keeps running exactly as it was
        #expect(viewModel.state == .playing)
        #expect(engine.pauseCount == 0)
        #expect(engine.teardownCount == 0)
    }

    @Test("The heartbeat reports the playhead mirror, and repeats its last report when there is none — never the live read")
    func heartbeatReportsTheMirror() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.currentTimeSeconds = 999

        // No mirror yet and nothing reported: zero, not the live 999
        await heartbeat(viewModel, engine)
        #expect(client.progressReports.last?.positionTicks == 0)

        engine.observedPlayheadSeconds = 120
        await heartbeat(viewModel, engine)
        #expect(client.progressReports.last?.positionTicks == 1_200_000_000)

        // Mirror gone again: the last report stands in, still not the live read
        engine.observedPlayheadSeconds = nil
        await heartbeat(viewModel, engine)
        #expect(client.progressReports.last?.positionTicks == 1_200_000_000)
    }

    @Test("The first heartbeat that lands clears the outage")
    func outageClearsOnRecovery() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")
        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)
        #expect(viewModel.outage == .unreachable)

        // The picture has to move with the server for this to be a
        // recovery — see `outageBecomesAStallWhenOnlyTheServerComesBack`
        client.progressReportError = nil
        engine.observedPlayheadSeconds = 135.4
        await heartbeat(viewModel, engine)

        #expect(viewModel.outage == nil)
        #expect(viewModel.state == .playing)
    }

    @Test("A server that comes back over a frozen picture reads as a stall")
    func outageBecomesAStallWhenOnlyTheServerComesBack() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")
        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)
        #expect(viewModel.outage == .unreachable)

        // Device-verified on directPlay: every report lands again and the
        // playhead never moves, because AVPlayer never re-requests
        client.progressReportError = nil
        await heartbeat(viewModel, engine)

        #expect(viewModel.outage == .stalled)
        #expect(viewModel.state == .playing)
    }

    @Test("A heartbeat before the playhead mirror ticks reports the resume position, not zero")
    func heartbeatBeforeTheMirrorTicksReportsTheResumePosition() async {
        // A stall in the first seconds of a resumed session: the mirror has
        // no value yet, and a report of zero would overwrite the saved
        // resume position on the server with the start of the item.
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 600_000_000))
        await viewModel.start()
        engine.observedPlayheadSeconds = nil

        await heartbeat(viewModel, engine)

        #expect(client.progressReports.last?.positionTicks == 600_000_000)
    }

    @Test("A 503 while the server boots reads as starting")
    func outageReadsBootingServer() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")
        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)

        client.progressReportError = APIError.serverError(statusCode: 503)
        await heartbeat(viewModel, engine)

        #expect(viewModel.outage == .starting)
    }

    @Test("A paused viewer sees no outage")
    func outageHiddenWhilePaused() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        engine.pause()
        client.progressReportError = APIError.networkError("Could not connect to the server.")

        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)

        #expect(viewModel.outage == nil)
        // Both samples were folded — the feature is exercised, not absent —
        // and neither accrued: a paused viewer's failures are not evidence
        #expect(viewModel.outageMonitor.sampleCount == 2)
        #expect(viewModel.outageMonitor.consecutiveFailures == 0)
    }

    @Test("A rebuild during an outage clears it; the dead server fails the rebuild itself")
    func outageClearsOnRebuild() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")
        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)
        #expect(viewModel.outage == .unreachable)

        client.playbackInfoResult = .failure(APIError.networkError("Could not connect to the server."))
        await viewModel.selectSubtitleStream(index: 5)

        #expect(viewModel.outage == nil)
        #expect(viewModel.state == .failed(APIError.networkError("Could not connect to the server.").localizedDescription))
    }

    @Test("stop() clears the outage")
    func outageClearsOnStop() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        engine.observedPlayheadSeconds = 124.2
        client.progressReportError = APIError.networkError("Could not connect to the server.")
        await heartbeat(viewModel, engine)
        await heartbeat(viewModel, engine)
        #expect(viewModel.outage == .unreachable)

        await viewModel.stop()

        #expect(viewModel.outage == nil)
    }

    @Test("Track selection rebuilds the stream with the selected index")
    func trackSelectionRebuildsStream() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 3)

        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].subtitleStreamIndex == 3)
        #expect(viewModel.selectedSubtitleStreamIndex == 3)
        #expect(viewModel.state == .playing)
        #expect(client.startReports.count == 2)
    }

    @Test("Selecting the already-selected track is a no-op")
    func selectingSameTrackIsNoOp() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: nil)

        #expect(client.playbackInfoRequests.count == 1)
    }

    @Test("playNextEpisodeNow() closes the session and starts the next episode")
    func playNextEpisode() async {
        let client = MockJellyfinClient()
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let next = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = next

        let (viewModel, _) = makePlayback(client: client, item: episode)
        await viewModel.start()

        // The next episode is prefetched during playback (#186), then the
        // viewer (or the proposal countdown) advances
        await waitUntil { viewModel.nextEpisode == next }
        await viewModel.playNextEpisodeNow()

        #expect(viewModel.item.id == "ep-2")
        #expect(viewModel.state == .playing)
        #expect(viewModel.nextEpisode == nil)
        #expect(client.stopReports.count == 1)
        #expect(client.stopReports[0].itemId == "ep-1")
        #expect(client.startReports.count == 2)
    }

    @Test("The next episode is prefetched and handed to the engine as a proposal")
    func upNextPrefetchQueuesProposal() async {
        let client = MockJellyfinClient()
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let next = MediaItem(
            id: "ep-2", name: "Episode 2", type: .episode,
            seriesId: "series-1", indexNumber: 4, parentIndexNumber: 2,
        )
        client.nextEpisodeResult = next

        let (viewModel, engine) = makePlayback(client: client, item: episode)
        await viewModel.start()

        // Resolved mid-playback, not at end-of-item, and handed to the engine
        // so AVKit can present it pre-roll (#186)
        await waitUntil { engine.lastUpNextProposal != nil }
        #expect(viewModel.nextEpisode == next)
        // The name and the code travel as separate fields — the card styles
        // the code as its own eyebrow line, never baked into the title
        #expect(engine.lastUpNextProposal?.title == "Episode 2")
        #expect(engine.lastUpNextProposal?.episodeCode == "S2E4")
        // Auto-accept sits inside the lead window so the ending stays visible
        let proposal = engine.lastUpNextProposal
        #expect((proposal?.autoAcceptSeconds ?? 0) < (proposal?.leadSeconds ?? 0))
    }

    @Test("Movies do not prefetch an Up Next proposal")
    func moviesDoNotPrefetchUpNext() async {
        let client = MockJellyfinClient()
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        // The prefetch is gated synchronously on item type, so a movie never
        // launches the resolution task in the first place — nothing to await
        #expect(client.nextEpisodeRequests.isEmpty)
        #expect(engine.upNextProposals.isEmpty)
        #expect(viewModel.nextEpisode == nil)
    }

    @Test("A pinned version is requested, played, and resolved")
    func pinnedVersionPlays() async {
        let client = MockJellyfinClient()
        client.playbackInfoResult = .success(PlaybackSessionInfo(
            playSessionId: "s",
            mediaSources: [MediaSource(id: "source-1"), MediaSource(id: "source-2")],
        ))
        let (viewModel, _) = makePlayback(client: client, item: makeMovie(), mediaSourceId: "source-2")

        await viewModel.start()

        #expect(viewModel.state == .playing)
        #expect(client.playbackInfoMediaSourceIds == ["source-2"])
        #expect(viewModel.mediaSource?.id == "source-2")
        // The chosen id reaches the stream URL builder's parameters too.
        #expect(client.streamResolutions.last?.1.mediaSourceId == "source-2")
    }

    @Test("Autoplay does not carry the previous item's version choice")
    func autoplayDropsVersionChoice() async {
        let client = MockJellyfinClient()
        client.playbackInfoResult = .success(PlaybackSessionInfo(
            playSessionId: "s",
            mediaSources: [MediaSource(id: "source-1"), MediaSource(id: "source-2")],
        ))
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")

        let (viewModel, _) = makePlayback(client: client, item: episode, mediaSourceId: "source-2")
        await viewModel.start()
        #expect(viewModel.mediaSource?.id == "source-2")

        await waitUntil { viewModel.nextEpisode != nil }
        await viewModel.playNextEpisodeNow()

        #expect(viewModel.item.id == "ep-2")
        #expect(client.playbackInfoMediaSourceIds == ["source-2", nil])
        #expect(viewModel.mediaSource?.id == "source-1")
    }

    @Test("Movies finish without consulting next episode")
    func moviesDoNotAutoplay() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.handlePlaybackEnded()

        #expect(client.nextEpisodeRequests.isEmpty)
        #expect(viewModel.nextEpisode == nil)
        #expect(viewModel.state == .finished)
    }

    @Test("A finale prefetches nothing to queue, and finishes at end-of-item")
    func lastEpisodeFinishes() async {
        let client = MockJellyfinClient()
        client.nextEpisodeResult = nil
        let episode = MediaItem(id: "ep-9", name: "Finale", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        await viewModel.start()
        // The prefetch runs (it is an episode) but the server has no next
        // episode, so nothing is queued and no proposal reaches the engine
        await waitUntil { client.nextEpisodeRequests == ["ep-9"] }
        #expect(viewModel.nextEpisode == nil)
        #expect(engine.upNextProposals.isEmpty)

        // Reaching the literal end finishes the session on tvOS
        await viewModel.handlePlaybackEnded()
        #expect(viewModel.state == .finished)
    }

    @Test("cancelAutoplay() finishes the session (visionOS post-roll path)")
    func cancelAutoplay() async {
        let client = MockJellyfinClient()
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let (viewModel, _) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await waitUntil { viewModel.nextEpisode != nil }
        viewModel.cancelAutoplay()

        #expect(viewModel.nextEpisode == nil)
        #expect(viewModel.state == .finished)
    }

    @Test("declineUpNext() clears the proposal but keeps the episode playing (tvOS pre-roll)")
    func declineUpNextKeepsPlaying() async {
        let client = MockJellyfinClient()
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await waitUntil { engine.lastUpNextProposal != nil }
        viewModel.declineUpNext()

        // The queued episode and the attached proposal are cleared, but the
        // current episode plays on — the session is not ended (#186)
        #expect(viewModel.nextEpisode == nil)
        #expect(viewModel.state == .playing)
        #expect(engine.lastUpNextProposal == nil)
    }

    @Test("deferUpNext() detaches the proposal but keeps autoplay queued (tvOS back-button dismiss)")
    func deferUpNextKeepsAutoplayQueued() async {
        let client = MockJellyfinClient()
        let next = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = next
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await waitUntil { engine.lastUpNextProposal != nil }
        viewModel.deferUpNext()

        // Back-button dismissal: the proposal is detached — AVKit must have
        // nothing to re-present at the item boundary — but the queued episode
        // survives, so the episode plays out and autoplay still advances (#186)
        #expect(engine.lastUpNextProposal == nil)
        #expect(viewModel.nextEpisode == next)
        #expect(viewModel.state == .playing)

        engine.send(.playedToEnd)
        // `playNextEpisodeNow` swaps `item` before its `start()` finishes, so
        // the wait must cover the state too or the assertion races the start
        await waitUntil { viewModel.item.id == "ep-2" && viewModel.state == .playing }
        #expect(viewModel.state == .playing)
    }

    // MARK: - Engine Events

    @Test("A delivery-failure event fails the session but keeps it addressable")
    func deliveryFailureEventFailsSession() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.send(.deliveryFailed(reason: "Cannot Open", cause: "player item status failed"))

        // The delivery-failure event is applied on its own main-actor turn
        // like every other engine event (it must not mutate state inside a
        // SwiftUI update pass), so wait for the transition rather than reading
        // state synchronously — same as `playedToEndEventQueuesNextEpisode`.
        await waitUntil {
            viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "Cannot Open"))
        }

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "Cannot Open")))
        // failDelivery pauses rather than tears down: the session stays
        // diagnosable until Close runs stop()
        #expect(engine.pauseCount == 1)
        #expect(engine.teardownCount == 0)
        #expect(engine.isLoaded)
    }

    @Test("A played-to-end event autoplays the queued next episode on tvOS")
    func playedToEndEventAutoplaysNextEpisode() async {
        let client = MockJellyfinClient()
        let next = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = next
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        await viewModel.start()
        // The next episode is prefetched during playback and stays queued
        // unless declined, so reaching the end autoplays it — post-roll, like
        // before #186. The AVKit pre-roll card is a convenience on top of this.
        await waitUntil { viewModel.nextEpisode == next }
        engine.send(.playedToEnd)
        // `playNextEpisodeNow` swaps `item` before its `start()` finishes, so
        // the wait must cover the state too or the assertion races the start
        await waitUntil { viewModel.item.id == "ep-2" && viewModel.state == .playing }

        #expect(viewModel.item.id == "ep-2")
        #expect(viewModel.state == .playing)
    }

    @Test("A native-picker subtitle change reconciles into app state")
    func mediaSelectionChangeReconciles() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(viewModel.selectedSubtitleStreamIndex == nil)

        // The engine's legible options come in, then the viewer picks the
        // Spanish rendition in the native picker. (Spanish, not English:
        // the source also carries an English PGS stream, which makes the
        // English reverse-match ambiguous — the matcher refuses to guess.)
        engine.legibleOptions = [
            LegibleOption(position: 0, displayName: "English - Default - SUBRIP", languageTag: "en"),
            LegibleOption(position: 1, displayName: "Spanish - SUBRIP", languageTag: "es"),
        ]
        engine.send(.mediaSelectionOptionsLoaded)
        engine.selectedLegiblePosition = 1
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }

        #expect(viewModel.selectedSubtitleStreamIndex == 3)
        // Reconciliation is write-only: adopting the picker's choice must
        // never rebuild the stream it just switched in place
        #expect(engine.loadRequests.count == 1)
    }

    @Test("Selection-change events before options load are not reconciled")
    func mediaSelectionChangeBeforeOptionsLoadIsIgnored() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.legibleOptions = [
            LegibleOption(position: 0, displayName: "English - Default - SUBRIP", languageTag: "en"),
        ]
        engine.selectedLegiblePosition = 0
        // No .mediaSelectionOptionsLoaded — reconcile must stay disarmed
        engine.send(.mediaSelectionChanged)
        // Drain the event handler's task; there is no state change to wait on
        for _ in 0 ..< 10 {
            await Task.yield()
        }

        #expect(viewModel.selectedSubtitleStreamIndex == nil)
    }

    // MARK: - Event Gates

    // The gates reproduce the timing at which the pre-seam view model
    // attached each observer, so no event class acts earlier than it used
    // to (#85). `MockPlayerEngine.onPlay` fires inside the window where
    // both are still closed.

    /// Drain the event handler's spawned tasks when there is no state
    /// change to wait on — a gate working means nothing happens
    private func drainEvents() async {
        for _ in 0 ..< 10 {
            await Task.yield()
        }
    }

    @Test("A delivery-failure event before the gate opens cannot half-fail the session")
    func deliveryFailureBeforeGateIsDropped() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        // No engine error, so the arm-time re-check finds nothing either
        engine.onPlay = { [weak engine] in
            engine?.send(.deliveryFailed(reason: nil, cause: "player item status failed"))
        }
        await viewModel.start()

        // Ungated, failDelivery would run here and pause the engine — and
        // then `state = .playing`, the very next line of beginPlayback,
        // would overwrite `.failed`. The session would be left with a
        // paused engine while its state claimed to be playing.
        #expect(viewModel.state == .playing)
        #expect(engine.pauseCount == 0)
    }

    @Test("The arm-time re-check surfaces a failure that landed while the gate was closed")
    func deliveryFailureInGapSurfacesViaErrorRecheck() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        engine.onPlay = { [weak engine] in
            // The engine's own error is what `armDeliveryFailureDetection`
            // reads back, standing in for the `.initial` KVO fire the
            // pre-seam view model got when it attached its observer here.
            // Note the residual gap: a failure with no error description
            // has nothing for the re-check to find, and only the
            // first-frame watchdog would catch it.
            engine?.currentErrorDescription = "Cannot Open"
            engine?.send(.deliveryFailed(reason: "Cannot Open", cause: "player item status failed"))
        }
        await viewModel.start()

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "Cannot Open")))
        #expect(engine.pauseCount == 1)
    }

    @Test("A transport event before the gate opens emits no heartbeat")
    func transportChangeBeforeGateEmitsNoProgress() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        engine.onPlay = { [weak engine] in
            engine?.send(.transportStatusChanged)
        }
        await viewModel.start()
        await drainEvents()

        // The gate exists so the play() ramp cannot race a progress report
        // ahead of the start report the server needs first
        #expect(client.startReports.count == 1)
        #expect(client.progressReports.isEmpty)
    }

    @Test("A played-to-end event before the gate opens does not finish the session")
    func playedToEndBeforeGateIsDropped() async {
        let client = MockJellyfinClient()
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        engine.onPlay = { [weak engine] in
            engine?.send(.playedToEnd)
        }
        await viewModel.start()
        await drainEvents()

        // The event fired in the closed-gate window is dropped, so
        // handlePlaybackEnded never runs and the session stays live. (The
        // mid-playback prefetch legitimately queues the next episode; the
        // gate governs end-of-item handling, not the prefetch.)
        #expect(viewModel.state == .playing)
    }

    @Test("Options-loaded is ungated, so reconciliation arms across the same window")
    func optionsLoadedIsNotGated() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        // Deliberately asymmetric: this event only arms reconciliation, and
        // on a fast stream the engine can finish loading its groups before
        // the start report returns. Gating it would strand the session with
        // reconciliation permanently disarmed.
        engine.onPlay = { [weak engine] in
            engine?.send(.mediaSelectionOptionsLoaded)
        }
        await viewModel.start()

        engine.legibleOptions = [
            LegibleOption(position: 0, displayName: "English - Default - SUBRIP", languageTag: "en"),
            LegibleOption(position: 1, displayName: "Spanish - SUBRIP", languageTag: "es"),
        ]
        engine.selectedLegiblePosition = 1
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }

        #expect(viewModel.selectedSubtitleStreamIndex == 3)
    }

    // MARK: - Favorite Toggle

    @Test("toggleFavorite favorites, then unfavorites")
    func favoriteToggles() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        #expect(viewModel.isFavorite == false)

        await viewModel.toggleFavorite()
        #expect(viewModel.isFavorite == true)

        await viewModel.toggleFavorite()
        #expect(viewModel.isFavorite == false)
        #expect(client.userDataCalls.map(\.action) == ["favorite", "unfavorite"])
        #expect(client.userDataCalls.allSatisfy { $0.itemId == "movie-1" })
    }

    @Test("An already-favorited item's toggle starts from its fetched state")
    func favoriteStartsFromFetchedState() async {
        let client = MockJellyfinClient()
        let item = MediaItem(
            id: "movie-1",
            name: "Test Movie",
            type: .movie,
            userData: UserData(isFavorite: true),
        )
        let (viewModel, _) = makePlayback(client: client, item: item)

        #expect(viewModel.isFavorite == true)

        await viewModel.toggleFavorite()
        #expect(viewModel.isFavorite == false)
        #expect(client.userDataCalls.map(\.action) == ["unfavorite"])
    }

    @Test("toggleFavorite reverts the optimistic flip when the server call fails")
    func favoriteRevertsOnFailure() async {
        let client = MockJellyfinClient()
        client.userDataError = URLError(.notConnectedToInternet)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.toggleFavorite()

        #expect(client.userDataCalls.map(\.action) == ["favorite"])
        #expect(viewModel.isFavorite == false)
    }

    @Test("start() corrects a launching item whose favorite state went stale")
    func startCorrectsStaleFavoriteState() async {
        let client = MockJellyfinClient()
        // The state #189 reproduces: the detail page unfavorited the item and
        // flipped only its own optimistic override, so the item handed to the
        // player still claims favorite while the server disagrees.
        client.playbackExtrasResult = .success(PlaybackExtras(userData: UserData(isFavorite: false)))
        let staleItem = MediaItem(
            id: "movie-1",
            name: "Test Movie",
            type: .movie,
            userData: UserData(isFavorite: true),
        )
        let (viewModel, _) = makePlayback(client: client, item: staleItem)

        #expect(viewModel.isFavorite == true)

        await viewModel.start()

        #expect(viewModel.isFavorite == false)
        // Corrected from the extras fetch alone — no separate request
        #expect(client.playbackExtrasRequests == ["movie-1"])
        #expect(client.userDataCalls.isEmpty)
        await viewModel.stop()
    }

    @Test("start() keeps the fetched state when the extras carry no user data")
    func startKeepsFetchedStateWithoutExtrasUserData() async {
        let client = MockJellyfinClient()
        // Default stub: no user data in the response. The launching item is
        // then the only copy there is, so it must survive untouched.
        let item = MediaItem(
            id: "movie-1",
            name: "Test Movie",
            type: .movie,
            userData: UserData(isFavorite: true),
        )
        let (viewModel, _) = makePlayback(client: client, item: item)

        await viewModel.start()

        #expect(viewModel.isFavorite == true)
        await viewModel.stop()
    }

    @Test("A fresh position from the extras cannot move this session's resume seek")
    func startIgnoresExtrasPositionForResume() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(
            userData: UserData(playbackPositionTicks: 600_000_000, isFavorite: true),
        ))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 300_000_000))

        await viewModel.start()

        // Resume follows the launching item's 30s, not the extras' 60s: the
        // seek is committed before the extras land, and reporting a position
        // the player never sought to would be worse than a stale one.
        #expect(engine.resumeSeeks == [30])
        #expect(viewModel.isFavorite == true)
        await viewModel.stop()
    }

    @Test("A retry repeats the launch position rather than the extras' position")
    func retryKeepsLaunchResumePosition() async {
        let client = MockJellyfinClient()
        // The server's copy disagrees with the launching item — watched
        // further along on another client, say.
        client.playbackExtrasResult = .success(PlaybackExtras(
            userData: UserData(playbackPositionTicks: 600_000_000, isFavorite: true),
        ))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 300_000_000))

        await viewModel.start()
        await viewModel.retry()

        // Both attempts seek to the launching item's 30s. `item` outlives a
        // single attempt, so taking the server's position when correcting the
        // favorite state would make Try Again land 60s in — somewhere the
        // first press did not go, and stale by then anyway.
        #expect(engine.resumeSeeks == [30, 30])
        // The state the correction is actually for still comes through
        #expect(viewModel.isFavorite == true)
        // Which arm ran, stated rather than assumed: `start()` succeeded, so
        // a player survived and `retry()` rebuilds under it. Without this the
        // test would keep passing if the routing changed, because both arms
        // happen to land on the same 30s here.
        #expect(engine.suspendCount == 1)
        #expect(engine.teardownCount == 0)
        await viewModel.stop()
    }

    @Test("A cold-start retry repeats the launch position through the restart arm")
    func coldStartRetryKeepsLaunchResumePosition() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(
            userData: UserData(playbackPositionTicks: 600_000_000, isFavorite: true),
        ))
        client.playbackInfoResult = .failure(APIError.networkError("offline"))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 300_000_000))

        await viewModel.start()
        guard case .failed = viewModel.state else {
            Issue.record("Expected .failed, got \(viewModel.state)")
            return
        }

        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-2",
                mediaSources: [MediaSource(id: "source-1")],
            ),
        )
        await viewModel.retry()

        // Nothing loaded to keep, so this is the stop-and-restart arm, and
        // `performStart` reads the launching item's 30s — the pin #194 added,
        // which now needs its own test since the loaded case rebuilds instead
        #expect(engine.teardownCount == 1)
        #expect(engine.suspendCount == 0)
        #expect(engine.resumeSeeks == [30])
        await viewModel.stop()
    }

    @Test("Autoplay's next episode shows its own state, not the last one's")
    func favoriteOverrideClearsOnAutoplay() async {
        let client = MockJellyfinClient()
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let (viewModel, _) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await viewModel.toggleFavorite()
        #expect(viewModel.isFavorite == true)

        await waitUntil { viewModel.nextEpisode != nil }
        await viewModel.playNextEpisodeNow()

        // The overlay keys by item id, so ep-1's confirmed favorite cannot
        // bleed onto ep-2's transport bar
        #expect(viewModel.isFavorite == false)
        #expect(client.userDataCalls.map(\.itemId) == ["ep-1"])
    }

    // MARK: - Direct Play

    private func stubDirectPlaySource(on client: MockJellyfinClient) {
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mp4",
                        supportsDirectPlay: true,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                    ),
                ],
            ),
        )
    }

    @Test("Direct-play-capable sources start and report direct play")
    func directPlayCapableSourceDirectPlays() async {
        let client = MockJellyfinClient()
        stubDirectPlaySource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .playing)
        #expect(client.streamResolutions.count == 1)
        #expect(client.streamResolutions[0].playMethod == .directPlay)
        #expect(client.startReports.count == 1)
        #expect(client.startReports[0].playMethod == .directPlay)
        // Direct play has no renditions; the legible group is left alone
        #expect(engine.loadRequests[0].loadsLegibleOptions == false)
    }

    // MARK: - Trickplay

    private func makeTrickplayInfo() -> TrickplayInfo {
        TrickplayInfo(
            widthKey: 320, thumbnailWidth: 320, thumbnailHeight: 180,
            columns: 10, rows: 10, intervalMilliseconds: 10000, thumbnailCount: 60,
        )
    }

    @Test("start() requests the playback extras for the item")
    func startRequestsPlaybackExtras() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(client.playbackExtrasRequests == ["movie-1"])
        // No extras (the default stub) → the loopback server still
        // interposes: subtitle-playlist rewriting needs it on every HLS
        // session, trickplay or not
        #expect(engine.lastLoadedURL?.host() == "127.0.0.1")
        await viewModel.stop()
    }

    @Test("HLS playback with trickplay data interposes the loopback master")
    func trickplayInterposesMaster() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(
            trickplay: TrickplayManifest(sources: ["source-1": [makeTrickplayInfo()]]),
        ))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .playing)
        let url = engine.lastLoadedURL
        #expect(url?.host() == "127.0.0.1")
        #expect(url?.lastPathComponent == "master.m3u8")
        await viewModel.stop()
    }

    @Test("A playback-extras fetch failure still interposes, minus thumbnails")
    func playbackExtrasFailureDegrades() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .failure(APIError.generic("boom"))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .playing)
        #expect(engine.lastLoadedURL?.host() == "127.0.0.1")
        await viewModel.stop()
    }

    @Test("Direct play never interposes, even with trickplay data")
    func directPlaySkipsTrickplay() async {
        let client = MockJellyfinClient()
        stubDirectPlaySource(on: client)
        client.playbackExtrasResult = .success(PlaybackExtras(
            trickplay: TrickplayManifest(sources: ["source-1": [makeTrickplayInfo()]]),
        ))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(client.streamResolutions[0].playMethod == .directPlay)
        #expect(engine.lastLoadedURL?.host() == "example.com")
    }

    @Test("A manifest keyed to other media sources interposes without thumbnails")
    func mismatchedManifestSourceDegrades() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(
            trickplay: TrickplayManifest(sources: [
                "other-source": [makeTrickplayInfo()],
                "another-source": [makeTrickplayInfo()],
            ]),
        ))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.state == .playing)
        #expect(engine.lastLoadedURL?.host() == "127.0.0.1")
        await viewModel.stop()
    }

    // MARK: - Chapters & metadata

    private func makeChapters() -> [Chapter] {
        [
            Chapter(name: "One", startTicks: 0, imageIndex: 0),
            // 3600s into makeMovie()'s 7200s runtime
            Chapter(name: "Two", startTicks: 36_000_000_000, imageIndex: 1),
        ]
    }

    @Test("Chapters and runtime reach the engine as session metadata")
    func chaptersAttachMarkers() async throws {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(chapters: makeChapters()))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        // How the metadata becomes AVKit markers is the engine's business,
        // covered by AVFoundationPlayerEngineTests + PlayerMetadataFactoryTests
        let metadata = try #require(engine.lastMetadata)
        #expect(metadata.item.id == "movie-1")
        #expect(metadata.chapters.count == 2)
        #expect(metadata.durationSeconds == 7200)
    }

    @Test("A stream rebuild re-attaches metadata without refetching extras")
    func rebuildReattachesMarkers() async throws {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(chapters: makeChapters()))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(engine.loadRequests.count == 1)

        await viewModel.selectAudioStream(index: 2)

        #expect(engine.loadRequests.count == 2)
        #expect(engine.suspendCount == 1)
        #expect(engine.teardownCount == 0)
        #expect(client.playbackExtrasRequests == ["movie-1"])
        let metadata = try #require(engine.lastMetadata)
        #expect(metadata.chapters.count == 2)
    }

    @Test("Autoplaying the next episode refetches extras for the new item")
    func autoplayRefetchesExtras() async {
        let client = MockJellyfinClient()
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let (viewModel, _) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await waitUntil { viewModel.nextEpisode != nil }
        await viewModel.playNextEpisodeNow()

        #expect(client.playbackExtrasRequests == ["ep-1", "ep-2"])
    }

    @Test("Cast members are published from the extras fetch")
    func castMembersFromExtras() async {
        let client = MockJellyfinClient()
        let member = CastMember(id: "p1", name: "Actor", role: "Lead", kind: "Actor", primaryImageTag: nil)
        client.playbackExtrasResult = .success(PlaybackExtras(people: [member]))
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.castMembers == [member])
    }

    @Test("A failed extras fetch falls back to the launching item's people")
    func castMembersFallBackToItem() async {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .failure(APIError.generic("boom"))
        let member = CastMember(id: "p2", name: "Actor", role: nil, kind: "Director", primaryImageTag: nil)
        let item = MediaItem(id: "movie-1", name: "Test Movie", type: .movie, people: [member])
        let (viewModel, _) = makePlayback(client: client, item: item)

        await viewModel.start()

        #expect(viewModel.castMembers == [member])
    }

    @Test("An item without runtime still plays, just without a duration")
    func missingRuntimeSkipsMarkers() async throws {
        let client = MockJellyfinClient()
        client.playbackExtrasResult = .success(PlaybackExtras(chapters: makeChapters()))
        let item = MediaItem(id: "movie-1", name: "No Runtime", type: .movie)
        let (viewModel, engine) = makePlayback(client: client, item: item)

        await viewModel.start()

        #expect(viewModel.state == .playing)
        let metadata = try #require(engine.lastMetadata)
        #expect(metadata.durationSeconds == nil)
    }

    @Test("The default mock source still transcodes (existing behavior preserved)")
    func incompatibleSourceTranscodes() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(client.streamResolutions.count == 1)
        #expect(client.streamResolutions[0].playMethod == .transcode)
        #expect(client.startReports[0].playMethod == .transcode)
    }

    @Test("Selecting a subtitle on a direct session falls back to HLS; clearing returns to it")
    func subtitleSelectionLeavesDirectPlay() async {
        let client = MockJellyfinClient()
        stubDirectPlaySource(on: client)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(client.startReports[0].playMethod == .directPlay)

        await viewModel.selectSubtitleStream(index: 3)
        #expect(viewModel.state == .playing)
        #expect(client.streamResolutions.count == 2)
        #expect(client.streamResolutions[1].playMethod == .directStream)
        #expect(client.streamResolutions[1].parameters.subtitleStreamIndex == 3)
        #expect(client.startReports[1].playMethod == .directStream)

        // Turning subtitles off rebuilds rather than deselecting in place:
        // staying put strands the session on the subtitle-shaped stream
        // (TS/H.264), and rebuilding wins back direct play of the original
        // file, which HLS was only ever a detour from.
        await viewModel.selectSubtitleStream(index: nil)
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(client.streamResolutions.count == 3)
        #expect(client.streamResolutions[2].playMethod == .directPlay)
        #expect(client.streamResolutions[2].parameters.subtitleStreamIndex == Int??.some(nil))
        #expect(client.startReports.count == 3)
        #expect(client.startReports[2].playMethod == .directPlay)
    }

    @Test("Resume works on a direct-play source")
    func resumeOnDirectPlay() async {
        let client = MockJellyfinClient()
        stubDirectPlaySource(on: client)
        let resumeTicks: Int64 = 6_000_000_000
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: resumeTicks))

        await viewModel.start()

        #expect(client.streamResolutions[0].playMethod == .directPlay)
        #expect(client.startReports[0].positionTicks == resumeTicks)
        #expect(client.startReports[0].playMethod == .directPlay)
        #expect(engine.resumeSeeks == [600])
    }

    // MARK: - Subtitle Selection

    private static let englishSrt = MediaStreamInfo(
        index: 2,
        type: .subtitle,
        displayTitle: "English - Default - SUBRIP",
        language: "eng",
        codec: "subrip",
        isDefault: true,
        isTextSubtitleStream: true,
    )
    private static let spanishSrt = MediaStreamInfo(
        index: 3,
        type: .subtitle,
        displayTitle: "Spanish - SUBRIP",
        language: "spa",
        codec: "subrip",
        isTextSubtitleStream: true,
    )
    private static let englishPgs = MediaStreamInfo(
        index: 4,
        type: .subtitle,
        displayTitle: "English - PGSSUB",
        language: "eng",
        codec: "pgssub",
        isTextSubtitleStream: false,
    )

    private func stubSubtitledSource(
        on client: MockJellyfinClient,
        directPlay: Bool = true,
        defaultSubtitleStreamIndex: Int? = nil,
    ) {
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mp4",
                        supportsDirectPlay: directPlay,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                        defaultSubtitleStreamIndex: defaultSubtitleStreamIndex,
                        subtitleStreams: [Self.englishSrt, Self.spanishSrt, Self.englishPgs],
                    ),
                ],
            ),
        )
    }

    private static let frenchSidecar = MediaStreamInfo(
        index: 7,
        type: .subtitle,
        displayTitle: "French - SUBRIP - External",
        language: "fre",
        codec: "subrip",
        isExternal: true,
        isTextSubtitleStream: true,
    )

    /// A source with a sidecar file listed first, as Jellyfin lists them
    private func stubSidecarSource(on client: MockJellyfinClient) {
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mp4",
                        supportsDirectPlay: true,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                        subtitleStreams: [Self.frenchSidecar, Self.englishSrt, Self.englishPgs],
                    ),
                ],
            ),
        )
    }

    @Test("A text default is not seeded — AVKit owns text subtitles")
    func startLeavesTextDefaultToAVKit() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 2)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        // The master advertises the rendition DEFAULT=YES; AVKit plus the
        // viewer's system caption preference decide auto-on natively, and
        // reconciliation adopts whatever it picks
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(client.streamResolutions[0].parameters.subtitleStreamIndex == Int??.some(nil))
        #expect(client.streamResolutions[0].playMethod == .directPlay)
    }

    @Test("A burn-in default is seeded — only the app can honor it")
    func startSeedsBurnInDefault() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.streamResolutions[0].parameters.subtitleStreamIndex == 4)
        // Burn-in composites server-side, which is always a transcode
        #expect(client.streamResolutions[0].playMethod == .transcode)
    }

    @Test("An explicit off is not re-seeded by rebuilds")
    func explicitOffSurvivesRebuild() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: nil)
        #expect(viewModel.selectedSubtitleStreamIndex == nil)

        // An audio change forces a rebuild; the explicit off must stick
        await viewModel.selectAudioStream(index: 9)

        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        let lastResolution = client.streamResolutions.last
        #expect(lastResolution?.parameters.subtitleStreamIndex == Int??.some(nil))
    }

    @Test("Autoplay resets the selection so the next episode reseeds")
    func autoplayReseedsDefaultSubtitle() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        let (viewModel, _) = makePlayback(client: client, item: episode)

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: nil)
        await waitUntil { viewModel.nextEpisode != nil }
        await viewModel.playNextEpisodeNow()

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
    }

    @Test("Selecting an image subtitle transcodes for burn-in and rebuilds out of it")
    func imageSubtitleBurnInTransitions() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(client.startReports[0].playMethod == .directPlay)

        await viewModel.selectSubtitleStream(index: 4)
        #expect(client.streamResolutions.count == 2)
        #expect(client.streamResolutions[1].playMethod == .transcode)
        #expect(client.startReports[1].playMethod == .transcode)

        // Removing a burned-in track requires another rebuild — the video
        // itself has the subtitles composited in
        await viewModel.selectSubtitleStream(index: nil)
        #expect(client.streamResolutions.count == 3)
        #expect(client.streamResolutions[2].playMethod == .directPlay)
        #expect(client.startReports[2].playMethod == .directPlay)
    }

    @Test("Every app-menu subtitle change rebuilds the stream")
    func appMenuSubtitleChangesRebuild() async {
        // Post-#90 the app's menu carries only burn-in tracks, and burning
        // a track in or out of the video is always a server-side re-encode.
        // There is no in-place path left — and none may be added that calls
        // select(nil) on the legible group, which latches AVKit's subtitle
        // display off process-wide (#91).
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false, defaultSubtitleStreamIndex: nil)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(engine.loadRequests.count == 1)

        await viewModel.selectSubtitleStream(index: 4)

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.streamResolutions.count == 2)
        #expect(client.streamResolutions[1].parameters.subtitleStreamIndex == 4)
        #expect(client.startReports.count == 2)
        // The rebuild is a fresh load on a suspended session, not an in-place
        // swap — and never a teardown, which would unmount the player view
        // out from under AVKit's fullscreen window (#183)
        #expect(engine.loadRequests.count == 2)
        #expect(engine.suspendCount == 1)
        #expect(engine.teardownCount == 0)
    }

    // MARK: - Engine-Drawn Subtitles (#199)

    @Test("An engine that draws subtitles takes a pick in place and the server never hears of it")
    func engineDrawnPickStaysInPlace() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        #expect(viewModel.drawsSubtitlesInApp)

        // The PGS track, which on AVKit's rules would force a burn-in reload
        await viewModel.selectSubtitleStream(index: 4)

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(engine.subtitleInPlaceSelections.last == .some(2))
        #expect(client.playbackInfoRequests.count == 1)
        #expect(engine.loadRequests.count == 1)
    }

    @Test("An engine-drawn engine gets the committed pick again once a load's options arrive")
    func engineDrawnPickReappliedAfterLoad() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 3)
        engine.send(.mediaSelectionOptionsLoaded)

        // Once for the pick, once more for the fresh load's options
        #expect(engine.subtitleInPlaceSelections == [1, 1])
    }

    @Test("A burn-in default is not seeded when the engine draws subtitles itself")
    func engineDrawnSkipsBurnInSeed() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()

        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(client.streamResolutions[0].playMethod == .directPlay)
    }

    @Test("The app's menu leaves out what AVKit's menu lists")
    func engineDrawnMenuSkipsSystemMenuTracks() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true
        engine.systemMenuSubtitlePositions = [0, 1]

        await viewModel.start()

        #expect(viewModel.offeredSubtitleStreams.map(\.index) == [4])
    }

    @Test("A pick in AVKit's menu maps back to the Jellyfin stream")
    func engineDrawnSystemMenuPickAdopted() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(1)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }

        #expect(viewModel.selectedSubtitleStreamIndex == 3)
        #expect(engine.subtitleInPlaceSelections.last == .some(1))
        #expect(engine.loadRequests.count == 1)
    }

    @Test("On a transcode the engine-drawn path stays off and the server gets the pick")
    func engineDrawnOffWhenTranscoding() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 4)

        #expect(!viewModel.drawsSubtitlesInApp)
        #expect(engine.subtitleInPlaceSelections.isEmpty)
        #expect(client.playbackInfoRequests.last?.subtitleStreamIndex == 4)
    }

    @Test("A rebuild after an in-place pick never asks the server for the subtitle")
    func engineDrawnRebuildSendsNoSubtitle() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 4)
        // No audible options are loaded, so the audio switch declines the
        // in-place arm and rebuilds the stream
        await viewModel.selectAudioStream(index: 9)

        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests.last?.subtitleStreamIndex == nil)
        #expect(client.streamResolutions.last?.parameters.subtitleStreamIndex == Int??.some(nil))
        // The explicit audio pick lands on a server remux, where the engine
        // can no longer draw the track the server was never asked for: the
        // pick is dropped rather than left ticked with nothing rendering
        #expect(client.streamResolutions.last?.playMethod != .directPlay)
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(!viewModel.drawsSubtitlesInApp)
    }

    @Test("A rebuild that stays on direct play keeps the engine-drawn pick")
    func engineDrawnPickSurvivesDirectPlayRebuild() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 4)
        await viewModel.retry()

        #expect(client.streamResolutions.last?.playMethod == .directPlay)
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
    }

    @Test("Before the viewer picks, a load leaves the engine's own default subtitle alone")
    func engineDrawnNoPickLeavesDefault() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 2)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        engine.send(.mediaSelectionOptionsLoaded)

        #expect(engine.subtitleInPlaceSelections.isEmpty)
    }

    @Test("The first Off turns the engine's own default subtitle off; a repeat is a no-op")
    func engineDrawnFirstOffReachesEngine() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 2)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: nil)
        await viewModel.selectSubtitleStream(index: nil)

        #expect(engine.subtitleInPlaceSelections == [nil])
        #expect(client.playbackInfoRequests.count == 1)
    }

    @Test("An Off in AVKit's menu reaches the engine before any pick")
    func engineDrawnSystemMenuOffReachesEngine() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 2)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        engine.systemMenuSubtitlePick = .off
        engine.send(.mediaSelectionChanged)
        await waitUntil { !engine.subtitleInPlaceSelections.isEmpty }

        #expect(engine.subtitleInPlaceSelections == [nil])
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
    }

    @Test("A source that cannot direct play seeds its burn-in default even when the engine draws subtitles")
    func engineDrawnSeedsBurnInWhenTranscoding() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false, defaultSubtitleStreamIndex: 4)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.streamResolutions[0].parameters.subtitleStreamIndex == 4)
    }

    @Test("Engine-drawn positions count embedded streams only, skipping sidecar files")
    func engineDrawnPositionsSkipSidecars() async {
        let client = MockJellyfinClient()
        let sidecar = MediaStreamInfo(
            index: 7,
            type: .subtitle,
            displayTitle: "French - SUBRIP - External",
            language: "fre",
            codec: "subrip",
            isExternal: true,
            isTextSubtitleStream: true,
        )
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mp4",
                        supportsDirectPlay: true,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                        subtitleStreams: [sidecar, Self.englishSrt, Self.englishPgs],
                    ),
                ],
            ),
        )
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 4)

        #expect(engine.subtitleInPlaceSelections.last == .some(1))
        #expect(viewModel.offeredSubtitleStreams.map(\.index) == [2, 4])
    }

    @Test("A sidecar text subtitle is offered and handed to the engine as a server file")
    func engineDrawnSidecarIsOfferedAndShown() async throws {
        let client = MockJellyfinClient()
        client.servesSubtitleFiles = true
        stubSidecarSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        #expect(viewModel.offeredSubtitleStreams.map(\.index) == [7, 2, 4])

        await viewModel.selectSubtitleStream(index: 7)

        let shown = try #require(engine.inPlaceSubtitles.last ?? nil)
        #expect(shown.embeddedPosition == nil)
        #expect(shown.serverFile?.url.path == "/Videos/movie-1/source-1/Subtitles/7/Stream.srt")
        #expect(shown.languageTag == "fre")
        #expect(viewModel.selectedSubtitleStreamIndex == 7)
        // In place: the server is never asked to deliver or burn it in
        #expect(client.playbackInfoRequests.count == 1)
    }

    @Test("An embedded text pick carries the server's extraction as its fallback; an image pick carries none")
    func engineDrawnPickCarriesServerFallback() async throws {
        let client = MockJellyfinClient()
        client.servesSubtitleFiles = true
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true

        await viewModel.start()
        await viewModel.selectSubtitleStream(index: 3)
        let text = try #require(engine.inPlaceSubtitles.last ?? nil)
        #expect(text.embeddedPosition == 1)
        #expect(text.serverFile?.url.path == "/Videos/movie-1/source-1/Subtitles/3/Stream.srt")

        await viewModel.selectSubtitleStream(index: 4)
        let image = try #require(engine.inPlaceSubtitles.last ?? nil)
        #expect(image.embeddedPosition == 2)
        #expect(image.serverFile == nil)
    }

    // MARK: - AVKit's menu on an engine that does not draw (#392)

    @Test("A pick in AVKit's menu sets the session's index even when the engine draws nothing itself")
    func systemMenuPickAdoptedWithoutEngineDrawing() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(!viewModel.drawsSubtitlesInApp)
        engine.systemMenuSubtitlePick = .embedded(1)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }

        #expect(viewModel.selectedSubtitleStreamIndex == 3)
        #expect(engine.subtitleInPlaceSelections == [1])
        #expect(client.progressReports.last?.subtitleStreamIndex == 3)
        #expect(engine.loadRequests.count == 1)
    }

    @Test("A rebuild after a pick in AVKit's menu keeps the subtitle away from the server and shows it again")
    func systemMenuPickSurvivesRebuildInPlace() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(2)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }
        await viewModel.retry()
        engine.send(.mediaSelectionOptionsLoaded)

        // The image track would cost direct play for a burn-in if it went
        #expect(client.playbackInfoRequests.last?.subtitleStreamIndex == nil)
        #expect(client.streamResolutions.last?.playMethod == .directPlay)
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(engine.subtitleInPlaceSelections == [2, 2])
    }

    @Test("Off in AVKit's menu clears the session's index")
    func systemMenuOffClearsIndex() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(0)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }
        engine.systemMenuSubtitlePick = .off
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex == nil }

        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(engine.subtitleInPlaceSelections == [0, nil])
        #expect(engine.loadRequests.count == 1)
    }

    @Test("Off in the app's menu undoes a pick from AVKit's menu without a rebuild")
    func appMenuOffUndoesSystemMenuPick() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(0)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }
        await viewModel.selectSubtitleStream(index: nil)

        #expect(engine.subtitleInPlaceSelections == [0, nil])
        #expect(engine.loadRequests.count == 1)
        #expect(client.playbackInfoRequests.count == 1)
    }

    @Test("A pick in the app's menu still goes to the server when the engine draws nothing itself")
    func appMenuPickStaysOnServerWithoutEngineDrawing() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(0)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }
        await viewModel.selectSubtitleStream(index: 4)

        #expect(client.playbackInfoRequests.last?.subtitleStreamIndex == 4)
        #expect(engine.loadRequests.count == 2)
    }

    // MARK: - Hand-off to the default engine

    @Test("A failure before the first frame hands the session to the default engine and starts over")
    func failureBeforeFirstFrameHandsOff() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 5_000_000_000))
        var narrowed = AVFoundationPlayerEngine.capabilities
        narrowed.maxStreamingBitrate = 1_234_567
        engine.capabilitiesAfterHandOff = narrowed

        await viewModel.start()
        engine.send(.deliveryFailed(reason: "refused", cause: "aether sourceOpenFailed"))
        await waitUntil { engine.loadRequests.count == 2 && viewModel.state == .playing }

        #expect(engine.handOffCount == 1)
        #expect(viewModel.state == .playing)
        // Negotiated again, against what the default engine plays
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.receivedCapabilities.last?.maxStreamingBitrate == 1_234_567)
        // From where the failed build was told to resume, not from zero
        #expect(engine.resumeSeeks.last == 500)
    }

    @Test("A failure found while arming hands off without reporting a start for the dead session")
    func failureWhileArmingHandsOff() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities
        engine.onPlay = { [weak engine] in
            // Only the first play: the hand-off's own load must come up clean
            guard engine?.playCount == 1 else { return }
            engine?.currentErrorDescription = "software route"
        }

        await viewModel.start()
        await waitUntil { engine.loadRequests.count == 2 && viewModel.state == .playing }

        #expect(engine.handOffCount == 1)
        #expect(viewModel.state == .playing)
        #expect(client.startReports.count == 1)
    }

    @Test("Once frames have played a failure stands, with Try Again on the screen")
    func failureAfterFirstFrameDoesNotHandOff() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities

        await viewModel.start()
        engine.observedPlayheadSeconds = 12
        engine.send(.deliveryFailed(reason: "dropped", cause: "aether vodSourceFailed"))
        await waitUntil { viewModel.state != .playing }

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "dropped")))
        #expect(engine.handOffCount == 0)
        #expect(engine.loadRequests.count == 1)
    }

    @Test("A failure on the default engine itself stands: there is nothing behind it")
    func failureAfterHandOffStands() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities

        await viewModel.start()
        engine.send(.deliveryFailed(reason: "refused", cause: "aether sourceOpenFailed"))
        await waitUntil { engine.loadRequests.count == 2 && viewModel.state == .playing }
        engine.send(.deliveryFailed(reason: "Cannot Open", cause: "player item status failed"))
        await waitUntil { viewModel.state != .playing }

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "Cannot Open")))
        #expect(engine.handOffCount == 1)
    }

    @Test("A session that showed frames is not handed off when a rebuild of it fails before its own first frame")
    func failureAfterRebuildOfPlayedSessionDoesNotHandOff() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities

        await viewModel.start()
        // The first build plays, then the stream is rebuilt under the
        // mounted player, which holds its last frame
        engine.observedPlayheadSeconds = 40
        engine.currentTimeSeconds = 40
        await viewModel.selectAudioStream(index: 9)
        #expect(engine.loadRequests.count == 2)
        // The rebuilt stream fails with its playhead where it was put
        engine.send(.deliveryFailed(reason: "refused", cause: "aether sourceOpenFailed"))
        await waitUntil { viewModel.state != .playing }

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "refused")))
        #expect(engine.handOffCount == 0)
    }

    @Test("A skip back below the starting point does not make a played session look unstarted")
    func failureAfterSkipBackDoesNotHandOff() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 5_000_000_000))
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities
        engine.currentTimeSeconds = 500
        engine.observedPlayheadSeconds = 500

        await viewModel.start()
        // It plays on from the resume point, and a transport event sees it
        engine.observedPlayheadSeconds = 520
        engine.send(.transportStatusChanged)
        // Then the viewer skips back to before where the session started
        engine.observedPlayheadSeconds = 480
        engine.send(.deliveryFailed(reason: "dropped", cause: "aether vodSourceFailed"))
        await waitUntil { viewModel.state != .playing }

        #expect(viewModel.state == .failed(PlaybackViewModel.deliveryFailureMessage(reason: "dropped")))
        #expect(engine.handOffCount == 0)
    }

    @Test("A track picked in the instant of a hand-off still gets a session that reports its start")
    func selectionDuringHandOffStillReportsStart() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities
        engine.onPlay = { [weak engine] in
            guard engine?.playCount == 1 else { return }
            engine?.currentErrorDescription = "software route"
        }

        // The failure is found while arming, so the hand-off's rebuild is
        // queued when `start()` returns. The pick supersedes it before it
        // runs, and its own build must not inherit the hand-off's flag.
        await viewModel.start()
        await viewModel.selectAudioStream(index: 9)
        await waitUntil { viewModel.state == .playing && !client.startReports.isEmpty }

        #expect(engine.handOffCount == 1)
        #expect(viewModel.state == .playing)
        #expect(client.startReports.count == 1)
        #expect(client.playbackInfoRequests.last?.audioStreamIndex == 9)
    }

    @Test("A pick in AVKit's menu that lands before the session is live is taken once it is")
    func systemMenuPickBeforeGateOpensIsNotLost() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.onPlay = { [weak engine] in
            // Both event gates are closed here, so this event is dropped
            engine?.systemMenuSubtitlePick = .embedded(1)
            engine?.send(.mediaSelectionChanged)
        }

        await viewModel.start()
        await waitUntil { viewModel.selectedSubtitleStreamIndex != nil }

        #expect(viewModel.selectedSubtitleStreamIndex == 3)
        #expect(engine.subtitleInPlaceSelections == [1])
    }

    @Test("Autoplay forgets a pick from AVKit's menu, so the next episode's burn-in default reaches the server")
    func autoplayForgetsSystemMenuPick() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client)
        let episode = MediaItem(id: "ep-1", name: "Episode 1", type: .episode, seriesId: "series-1")
        let next = MediaItem(id: "ep-2", name: "Episode 2", type: .episode, seriesId: "series-1")
        client.nextEpisodeResult = next
        let (viewModel, engine) = makePlayback(client: client, item: episode)

        await viewModel.start()
        engine.systemMenuSubtitlePick = .embedded(0)
        engine.send(.mediaSelectionChanged)
        await waitUntil { viewModel.selectedSubtitleStreamIndex == 2 }
        // Episode 2 carries a burn-in default, which only the server can show
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        await waitUntil { viewModel.nextEpisode == next }
        await viewModel.playNextEpisodeNow()

        #expect(viewModel.item.id == "ep-2")
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.streamResolutions.last?.parameters.subtitleStreamIndex == 4)
    }

    @Test("The hand-off seeds the server's burn-in default the first engine left to itself")
    func handOffSeedsBurnInDefault() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, defaultSubtitleStreamIndex: 4)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())
        engine.drawsSubtitlesInApp = true
        engine.capabilitiesAfterHandOff = AVFoundationPlayerEngine.capabilities

        await viewModel.start()
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        engine.send(.deliveryFailed(reason: "refused", cause: "aether sourceOpenFailed"))
        await waitUntil { engine.loadRequests.count == 2 && viewModel.state == .playing }

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.streamResolutions.last?.parameters.subtitleStreamIndex == 4)
    }

    @Test("An engine's dismiss request finishes the session")
    func dismissRequestedFinishes() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        engine.send(.dismissRequested)
        await waitUntil { viewModel.state == .finished }

        #expect(viewModel.state == .finished)
    }

    // MARK: - Subtitles the delivery cannot carry (#218)

    /// The #218 population: an HDR MKV with image-based subtitle tracks, the
    /// one shape the remux ladder exists for. `directPlay` decides whether
    /// the session STARTS in that ladder or would only land there once a
    /// burn-in pick turned it into an HLS request.
    private func stubHDRMKVSource(
        on client: MockJellyfinClient,
        directPlay: Bool = true,
        defaultSubtitleStreamIndex: Int? = nil,
    ) {
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mkv",
                        videoCodec: "hevc",
                        supportsDirectPlay: directPlay,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                        defaultSubtitleStreamIndex: defaultSubtitleStreamIndex,
                        videoStream: MediaStreamInfo(index: 0, type: .video, codec: "hevc", videoRange: "HDR"),
                        subtitleStreams: [Self.englishSrt, Self.spanishSrt, Self.englishPgs],
                    ),
                ],
            ),
        )
    }

    @Test("A remux session offers no subtitle streams at all")
    func remuxSessionOffersNoSubtitles() async throws {
        let client = MockJellyfinClient()
        stubHDRMKVSource(on: client, directPlay: false, defaultSubtitleStreamIndex: 4)
        let deliveries = DeliveryRecorder()
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: false,
            deliveries: deliveries,
        )

        await viewModel.start()

        // The source has them; the session cannot deliver them. Text and
        // image alike — the remux carries neither, so the app offers neither.
        #expect(viewModel.mediaSource?.subtitleStreams.count == 3)
        #expect(viewModel.offeredSubtitleStreams.isEmpty)
        // One display read drove both: the same value that hid the menu is
        // the one that routed the delivery
        #expect(deliveries.displayValues == [false])
        let context = try #require(deliveries.contexts.first)
        #expect(RemuxHLSDelivery.isEligible(context: context, displaySupportsHDR: false))
    }

    @Test("A direct-played source in the remux population offers no subtitles either")
    func directPlayedRemuxPopulationOffersNoSubtitles() async {
        // The gate is the population, not the current play method. This
        // session direct-plays right now, but a burn-in pick would turn it
        // into an HLS request and the remux ladder would discard the track —
        // which is the exact shape #218 was filed for. Narrowing the gate to
        // "the current resolution is not direct play" re-opens it.
        let client = MockJellyfinClient()
        stubHDRMKVSource(on: client, directPlay: true)
        let deliveries = DeliveryRecorder()
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: false,
            deliveries: deliveries,
        )

        await viewModel.start()

        #expect(client.startReports[0].playMethod == .directPlay)
        #expect(viewModel.offeredSubtitleStreams.isEmpty)
    }

    @Test("A refused subtitle pick commits nothing, rebuilds nothing, and reports nothing new")
    func refusedSubtitlePickLeavesNoTrace() async {
        let client = MockJellyfinClient()
        stubHDRMKVSource(on: client, directPlay: false, defaultSubtitleStreamIndex: 4)
        let (viewModel, engine) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: false,
            deliveries: DeliveryRecorder(),
        )

        await viewModel.start()

        await viewModel.selectSubtitleStream(index: 5)

        // The seeded index stands; the pick left no trace on it
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.playbackInfoRequests.count == 1)
        #expect(client.streamResolutions.count == 1)
        #expect(client.startReports.count == 1)
        #expect(engine.loadRequests.count == 1)
        #expect(engine.suspendCount == 0)

        // The heartbeat carries the committed index — the server's own
        // remembered choice, which this session declines to act on but must
        // not overwrite for the clients that can honor it
        await heartbeat(viewModel, engine)
        #expect(client.progressReports.last?.subtitleStreamIndex == 4)
    }

    @Test("A refused pick does not count as the viewer choosing — the server default still seeds")
    func refusedPickDoesNotSuppressTheServerDefaultSeed() async {
        // Behavioural proof that the refusal lands before BOTH mutations.
        // `hasExplicitSubtitleSelection` is private and stays that way; its
        // one observable effect is that an explicit choice suppresses the
        // server default's seed for the rest of the session (#212). Had the
        // refused "off" below set it, the second load would start with
        // subtitles off instead of re-seeding the server's 4.
        let client = MockJellyfinClient()
        stubHDRMKVSource(on: client, directPlay: false, defaultSubtitleStreamIndex: 4)
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: false,
            deliveries: DeliveryRecorder(),
        )

        await viewModel.start()
        #expect(viewModel.selectedSubtitleStreamIndex == 4)

        await viewModel.selectSubtitleStream(index: nil)
        await viewModel.start()

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
    }

    @Test("An HDR display keeps the same source's subtitles offered and selectable")
    func hdrDisplayKeepsSubtitlesOffered() async {
        let client = MockJellyfinClient()
        stubHDRMKVSource(on: client, directPlay: false)
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: true,
            deliveries: DeliveryRecorder(),
        )

        await viewModel.start()
        #expect(viewModel.offeredSubtitleStreams.count == 3)

        await viewModel.selectSubtitleStream(index: 4)

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.streamResolutions[1].parameters.subtitleStreamIndex == 4)
    }

    @Test("An SDR display leaves a non-MKV source untouched")
    func sdrDisplayLeavesNonMKVSourceUntouched() async {
        let client = MockJellyfinClient()
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, _) = makePlayback(
            client: client,
            item: makeMovie(),
            displaySupportsHDR: false,
            deliveries: DeliveryRecorder(),
        )

        await viewModel.start()
        #expect(viewModel.offeredSubtitleStreams.count == 3)

        await viewModel.selectSubtitleStream(index: 4)

        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.playbackInfoRequests.count == 2)
    }

    // MARK: - In-Place Audio Switching (#187)

    /// The #187 shape: a direct-playable file carrying several embedded
    /// audio variants of one language — only the ordinal tells them apart
    private static let multiAudioStreams = [
        MediaStreamInfo(index: 1, type: .audio, displayTitle: "Mono - English - AAC", language: "eng", codec: "aac"),
        MediaStreamInfo(index: 2, type: .audio, displayTitle: "Stereo - English - AAC", language: "eng", codec: "aac"),
        MediaStreamInfo(index: 3, type: .audio, displayTitle: "Surround 5.1 - English - AC3", language: "eng", codec: "ac3"),
    ]

    /// What AVFoundation surfaces for the same file's audible group: same
    /// order, names that don't equal Jellyfin's titles
    private static let multiAudioOptions = [
        AudibleOption(position: 0, displayName: "Mono - English", languageTag: "en"),
        AudibleOption(position: 1, displayName: "Stereo - English", languageTag: "en"),
        AudibleOption(position: 2, displayName: "Surround 5.1 - English", languageTag: "en"),
    ]

    private func stubMultiAudioSource(on client: MockJellyfinClient, directPlay: Bool = true) {
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-1",
                mediaSources: [
                    MediaSource(
                        id: "source-1",
                        container: "mov",
                        supportsDirectPlay: directPlay,
                        supportsDirectStream: true,
                        supportsTranscoding: true,
                        defaultAudioStreamIndex: 1,
                        audioStreams: Self.multiAudioStreams,
                    ),
                ],
            ),
        )
    }

    @Test("A direct-play audio switch flips the track in place — no rebuild")
    func directPlayAudioSwitchesInPlace() async {
        let client = MockJellyfinClient()
        stubMultiAudioSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(client.startReports[0].playMethod == .directPlay)
        engine.audibleOptions = Self.multiAudioOptions

        await viewModel.selectAudioStream(index: 3)

        // The switch happened on the player, the way the native picker's
        // does — same session, same stream, no interruption
        #expect(engine.audibleSelections == [2])
        #expect(viewModel.selectedAudioStreamIndex == 3)
        #expect(viewModel.state == .playing)
        #expect(engine.loadRequests.count == 1)
        #expect(engine.teardownCount == 0)
        #expect(client.playbackInfoRequests.count == 1)
        #expect(client.streamResolutions.count == 1)
        // One heartbeat so the server's session view follows the switch —
        // and what it reports is still a direct-play session
        #expect(client.progressReports.last?.audioStreamIndex == 3)
        #expect(client.progressReports.last?.playMethod == .directPlay)
    }

    @Test("An HLS session's audio switch still rebuilds — the server muxes the track")
    func hlsAudioSwitchStillRebuilds() async {
        let client = MockJellyfinClient()
        stubMultiAudioSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(client.startReports[0].playMethod == .directStream)
        // Even if a remux surfaced a switchable-looking group, the track
        // that plays is the one the server muxed — only a rebuild changes it
        engine.audibleOptions = Self.multiAudioOptions

        await viewModel.selectAudioStream(index: 3)

        #expect(engine.audibleSelections.isEmpty)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].audioStreamIndex == 3)
        #expect(client.streamResolutions.count == 2)
        #expect(engine.loadRequests.count == 2)
    }

    @Test("Direct play falls back to a rebuild when no option matches confidently")
    func directPlayAudioFallsBackWithoutConfidentMatch() async {
        let client = MockJellyfinClient()
        stubMultiAudioSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        // AVFoundation surfaced fewer options than Jellyfin lists streams:
        // no matcher tier can place index 3, and guessing would flip the
        // wrong track silently. The rebuild always honors the selection.
        engine.audibleOptions = [
            AudibleOption(position: 0, displayName: "Stereo", languageTag: "en"),
            AudibleOption(position: 1, displayName: "Surround", languageTag: "en"),
        ]

        await viewModel.selectAudioStream(index: 3)

        #expect(engine.audibleSelections.isEmpty)
        #expect(client.streamResolutions.count == 2)
        #expect(viewModel.selectedAudioStreamIndex == 3)
    }

    @Test("A lone audible option leaves nothing to switch in place")
    func loneAudibleOptionRebuilds() async {
        let client = MockJellyfinClient()
        stubMultiAudioSource(on: client)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        // The muxed-rendition shape: one anonymous option (#187's evidence
        // logs it as "Unknown"), which is a fact about the stream, not a
        // switchable group
        engine.audibleOptions = [AudibleOption(position: 0, displayName: "Unknown", languageTag: nil)]

        await viewModel.selectAudioStream(index: 2)

        #expect(engine.audibleSelections.isEmpty)
        #expect(client.streamResolutions.count == 2)
    }

    @Test("The in-place switch's reconcile echo lands on noChange")
    func inPlaceSwitchEchoReconcilesToNoChange() {
        // The property the in-place path leans on: the selection it makes
        // posts a mediaSelectionDidChange like any other, and the reconcile
        // pass must map it back to the index already committed — anything
        // else would rewrite the selection out from under the viewer.
        // Guaranteed because the forward matcher is the reverse matcher
        // inverted; pinned here with the exact fixture the routing tests use.
        let selected = Self.multiAudioOptions[2]
        let decision = PlaybackViewModel.audioReconcileDecision(
            selectedOption: selected,
            currentIndex: 3,
            streams: Self.multiAudioStreams,
            options: Self.multiAudioOptions,
        )
        #expect(decision == .noChange)
    }

    // MARK: - Selection During the Initial Load (#212)

    // These tests park a build inside a mock and act while it is genuinely
    // in flight. The gate is cancellation-aware, so the selection that
    // supersedes a parked build can be awaited *directly* — the parked
    // build unwinds through its own cancellation, and no test ever has to
    // open the gate to avoid a deadlock. A `try await` park models a
    // request the cancel kills; a `try? await` park models one that
    // completes despite it.

    @Test("A subtitle selection during the initial load reaches the stream that plays")
    func subtitleSelectedDuringInitialLoad() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                try await gate.wait()
            }
        }
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }
        // The window the bug lives in: asked for, not yet loaded
        #expect(!engine.isLoaded)

        // Awaited directly, gate never opened: the parked build must unwind
        // through its own cancellation or this test times out — the old
        // harness's deadlock is now the assertion
        await viewModel.selectSubtitleStream(index: 4)
        await start.value

        // Shape A was: the index committed, `rebuildStream` bailed on
        // `isLoaded`, and the stream that loaded carried the *old* selection
        // forever with no error anywhere
        #expect(viewModel.state == .playing)
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].subtitleStreamIndex == 4)
        // Only the surviving build reaches the engine — the superseded one
        // unwound before `engine.load`
        #expect(engine.loadRequests.count == 1)
        #expect(client.startReports.count == 1)
    }

    @Test("An audio selection during the initial load reaches the stream that plays")
    func audioSelectedDuringInitialLoad() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                try await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        await viewModel.selectAudioStream(index: 2)
        await start.value

        #expect(viewModel.state == .playing)
        #expect(viewModel.selectedAudioStreamIndex == 2)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].audioStreamIndex == 2)
        #expect(engine.loadRequests.count == 1)
    }

    @Test("A superseded build writes no state and releases the session it opened")
    func supersededBuildWritesNothingAndReleasesItsSession() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        // `try?`: the losing build's request completes *despite* the cancel,
        // so it reaches its post-info guard holding a live play session —
        // the one thing that must then release it
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                try? await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        await viewModel.selectAudioStream(index: 2)
        await start.value

        // Shape B was: two flights racing, the loser resuming last, and the
        // session left at `.loading` with the watchdog cancelled — an
        // indefinite spinner, and an unresponsive player (#183), since no
        // playback state other than `.finished` dismisses the container
        #expect(viewModel.state == .playing)
        // The loser never touched the engine on its way out
        #expect(engine.teardownCount == 0)
        #expect(engine.playCount == 1)
        // Its server-side session is released rather than left to the
        // server's idle timeout
        #expect(client.stopEncodingCalls == ["session-1"])
    }

    @Test("A superseded build's error is never published over the load that replaced it")
    func supersededBuildErrorNeverPublished() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        // The losing build's request fails with a real error — not
        // cancellation — after it has already lost the race
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                do { try await gate.wait() } catch { throw APIError.networkError("torn down") }
            }
        }
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        await viewModel.selectAudioStream(index: 2)
        await start.value

        // The loser's catch writes nothing: no error screen flashes over a
        // healthy load
        #expect(viewModel.state == .playing)
    }

    @Test("Rapid selections during the initial load leave one surviving build")
    func rapidSelectionsDuringInitialLoad() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackInfoGate = { ordinal in
            if ordinal < 4 {
                try await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        // Three selections stacked on the parked load, each superseding the
        // last. The waits are on the *requests*, not the committed indices:
        // a request proves the build got past the pending-cancellation
        // guard, which keeps the final count deterministic.
        let first = Task { await viewModel.selectAudioStream(index: 2) }
        await waitUntil { client.playbackInfoRequests.count == 2 }
        let second = Task { await viewModel.selectAudioStream(index: 3) }
        await waitUntil { client.playbackInfoRequests.count == 3 }
        await viewModel.selectAudioStream(index: 5)
        await first.value
        await second.value
        await start.value

        #expect(viewModel.state == .playing)
        #expect(viewModel.selectedAudioStreamIndex == 5)
        // Whatever else ran, the stream that is playing is the last one
        // asked for, and it is the only one that reached the engine
        #expect(client.playbackInfoRequests.count == 4)
        #expect(client.playbackInfoRequests.last?.audioStreamIndex == 5)
        #expect(engine.loadRequests.count == 1)
        #expect(client.startReports.count == 1)
    }

    @Test("A selection during the extras fetch restarts the load carrying it")
    func selectionDuringExtrasRestartsCarryingIt() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackExtrasGate = { ordinal in
            if ordinal == 1 {
                try await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackExtrasRequests.count == 1 }
        // Past playback info, before the engine load — `applySelection`
        // must restart, not rebuild
        #expect(!engine.isLoaded)

        await viewModel.selectAudioStream(index: 2)
        await start.value

        #expect(viewModel.state == .playing)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].audioStreamIndex == 2)
        #expect(engine.loadRequests.count == 1)
        #expect(engine.teardownCount == 0)
    }

    @Test("A restart-shaped supersede releases the session its predecessor adopted")
    func restartSupersedeReleasesAdoptedSession() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackExtrasGate = { ordinal in
            if ordinal == 1 {
                try await gate.wait()
            }
        }
        // Non-direct-play, so the adopted session holds a server-side
        // encode worth releasing
        stubSubtitledSource(on: client, directPlay: false)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackExtrasRequests.count == 1 }

        // The parked build got past its post-info guard: it has adopted
        // "session-1". Its own unwind writes nothing — the successor is
        // what releases the session it replaces.
        await viewModel.selectAudioStream(index: 2)
        await start.value

        #expect(viewModel.state == .playing)
        #expect(client.stopEncodingCalls == ["session-1"])
        #expect(client.startReports.count == 1)
    }

    @Test("A selection during the resume seek rebuilds once")
    func selectionDuringResumeSeekRebuildsOnce() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        let (viewModel, engine) = makePlayback(
            client: client,
            item: makeMovie(resumeTicks: 36_000_000_000),
        )
        // Shape B's exact window: the engine is loaded but `start()` has not
        // finished. Only the first seek parks — the rebuild resumes to the
        // same position now that it falls back to the launch resume point
        // instead of restarting at zero (#183), so an unconditional gate
        // would park the successor against a gate nothing will open.
        engine.seekGate = {
            if engine.resumeSeeks.count == 1 {
                try? await gate.wait()
            }
        }

        let start = Task { await viewModel.start() }
        await waitUntil { engine.resumeSeeks.count == 1 }
        #expect(engine.isLoaded)

        await viewModel.selectAudioStream(index: 2)
        await start.value

        #expect(viewModel.state == .playing)
        // `applySelection` found a loaded engine and rebuilt: one suspend —
        // never a teardown, which would drop the player out from under the
        // hosting view (#183) — a second load, and only the rebuild's stream
        // ever played
        #expect(engine.suspendCount == 1)
        #expect(engine.teardownCount == 0)
        #expect(engine.loadRequests.count == 2)
        #expect(engine.playCount == 1)
        #expect(client.playbackInfoRequests.count == 2)
        #expect(client.playbackInfoRequests[1].audioStreamIndex == 2)
        #expect(client.startReports.count == 1)
    }

    @Test("stop() during the initial load leaves the session stopped")
    func stopDuringInitialLoad() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                try await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        // What `PlaybackContainerView.onDisappear` does to a load still in
        // flight: stop() cancels the build rather than waiting on it, and
        // the build must not come back and arm a watchdog behind the
        // teardown
        await viewModel.stop()
        await start.value

        #expect(viewModel.state != .playing)
        #expect(!engine.isLoaded)
        #expect(engine.playCount == 0)
        #expect(client.startReports.isEmpty)
    }

    @Test("A selection after stop() is refused, not committed")
    func selectionAfterStopIsRefused() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())
        await viewModel.start()
        await viewModel.stop()

        await viewModel.selectAudioStream(index: 2)

        // Nothing can honor it, so nothing may remember it either — a
        // committed index would leak into a later retry()
        #expect(viewModel.selectedAudioStreamIndex != 2)
        #expect(client.playbackInfoRequests.count == 1)
    }

    @Test("A pending build cancelled by stop() never starts")
    func pendingBuildCancelledByStopNeverStarts() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        // Cancel-immune on purpose: the parked build must stay in flight
        // while stop() lands, so the selection's build is still *pending*
        // behind it — the one window where only the spawned task's own
        // cancellation check can stop the body from running
        client.playbackInfoGate = { ordinal in
            if ordinal == 1 {
                await gate.waitIgnoringCancellation()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        let start = Task { await viewModel.start() }
        await waitUntil { client.playbackInfoRequests.count == 1 }

        let selection = Task { await viewModel.selectAudioStream(index: 2) }
        await waitUntil { viewModel.selectedAudioStreamIndex == 2 }

        // The selection's build is pending behind the parked one; stop()
        // cancels it before its body ever runs
        await viewModel.stop()
        await gate.open()
        await selection.value
        await start.value

        // Had the pending body run, it would have un-stopped the session
        // and sent a second request
        #expect(client.playbackInfoRequests.count == 1)
        #expect(!engine.isLoaded)
        #expect(engine.playCount == 0)
        #expect(client.startReports.isEmpty)
    }

    @Test("An explicit subtitle off survives a load restarted by a later selection")
    func explicitSubtitleOffSurvivesRestart() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        // The server nominates a burn-in default, which a fresh start seeds
        // because only the app can honor it
        stubSubtitledSource(on: client, directPlay: false, defaultSubtitleStreamIndex: 4)
        let (viewModel, _) = makePlayback(client: client, item: makeMovie())

        // Ungated: this session has to reach `.playing` before there is a
        // rebuild to park
        await viewModel.start()
        #expect(viewModel.selectedSubtitleStreamIndex == 4)
        client.playbackInfoGate = { ordinal in
            if ordinal == 2 {
                try await gate.wait()
            }
        }

        // Turn it off, and park the rebuild that follows. A rebuild tears
        // the engine down first, so a selection landing here restarts the
        // load rather than rebuilding again — which runs the seeding path a
        // second time, on a session whose `nil` now means "the viewer said
        // off".
        let turnOff = Task { await viewModel.selectSubtitleStream(index: nil) }
        await waitUntil { client.playbackInfoRequests.count == 2 }

        await viewModel.selectAudioStream(index: 2)
        await turnOff.value

        #expect(viewModel.state == .playing)
        #expect(viewModel.selectedSubtitleStreamIndex == nil)
        #expect(client.playbackInfoRequests.last?.subtitleStreamIndex == Int??.some(nil))
        #expect(client.playbackInfoRequests.last?.audioStreamIndex == 2)
    }

    @Test("A failed start still reaches .playing through retry()")
    func failedStartRetryReachesPlaying() async {
        let client = MockJellyfinClient()
        client.playbackInfoResult = .failure(APIError.networkError("offline"))
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        guard case .failed = viewModel.state else {
            Issue.record("Expected .failed, got \(viewModel.state)")
            return
        }

        // retry()'s stop(); start() spawns a fresh, never-cancelled build —
        // the pending-build cancellation guard must not swallow it
        client.playbackInfoResult = .success(
            PlaybackSessionInfo(
                playSessionId: "session-2",
                mediaSources: [MediaSource(id: "source-1")],
            ),
        )
        await viewModel.retry()

        #expect(viewModel.state == .playing)
        // A cold start left no player to keep, so retry() takes the
        // stop-and-restart arm rather than the in-place rebuild (#183)
        #expect(engine.teardownCount == 1)
        #expect(engine.suspendCount == 0)
    }

    // MARK: - A Rebuild Keeps the Player Mounted (#183)

    @Test("A rebuild with no playhead yet resumes where the session was anchored")
    func rebuildBeforeAnyPlayheadResumesAtAnchor() async {
        let client = MockJellyfinClient()
        let (viewModel, _) = makePlayback(client: client, item: makeMovie(resumeTicks: 300_000_000))

        // The mock's playhead stays nil, which is the engine's state when a
        // selection lands during the resume seek — no position to read yet
        await viewModel.start()
        await viewModel.selectAudioStream(index: 2)

        #expect(viewModel.state == .playing)
        #expect(client.playbackInfoRequests.last?.startTimeTicks == 300_000_000)
    }

    @Test("A rebuild at the very start of the item stays there")
    func rebuildAtZeroStaysAtZero() async {
        let client = MockJellyfinClient()
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie(resumeTicks: 300_000_000))

        await viewModel.start()
        // The viewer scrubbed back to the beginning. This is a real playhead
        // reading zero, not the absence of one — falling back to the anchor
        // here would throw them 30s forward from where they are.
        engine.currentTimeSeconds = 0

        await viewModel.selectAudioStream(index: 2)

        #expect(viewModel.state == .playing)
        #expect(client.playbackInfoRequests.last?.startTimeTicks == nil)
    }

    @Test("A rebuild holds the player while the replacement stream builds")
    func rebuildHoldsPlayerWhileBuilding() async {
        let client = MockJellyfinClient()
        let gate = AsyncGate()
        // Park the *rebuild's* request, not the initial load's, so the
        // assertions below land inside the window that used to unmount the
        // player view
        client.playbackInfoGate = { ordinal in
            if ordinal == 2 {
                try? await gate.wait()
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        #expect(viewModel.state == .playing)

        let selection = Task { await viewModel.selectAudioStream(index: 2) }
        await waitUntil { client.playbackInfoRequests.count == 2 }

        // The frozen frame, expressed where a suite can see it: a state
        // distinct from a cold start, and a player still there to render.
        // `PlaybackContainerView` puts `.rebuilding` and `.playing` through
        // the same branch, so together these two are the whole invariant.
        #expect(viewModel.state == .rebuilding)
        #expect(engine.isLoaded)
        #expect(engine.suspendCount == 1)
        #expect(engine.teardownCount == 0)

        await gate.open()
        await selection.value

        #expect(viewModel.state == .playing)
        #expect(engine.loadRequests.count == 2)
        #expect(engine.teardownCount == 0)
    }

    @Test("A failed rebuild leaves the player mounted behind the error")
    func failedRebuildKeepsPlayerMounted() async {
        let client = MockJellyfinClient()
        client.playbackInfoGate = { ordinal in
            if ordinal == 2 {
                throw APIError.networkError("rebuild failed")
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.selectAudioStream(index: 2)

        guard case .failed = viewModel.state else {
            Issue.record("Expected .failed, got \(viewModel.state)")
            return
        }
        // The precondition the visionOS error screen depends on: it is
        // presented from a player that is still mounted, over the frame that
        // player is still holding
        #expect(engine.isLoaded)
        #expect(engine.teardownCount == 0)
    }

    @Test("retry() after a failed rebuild rebuilds in place")
    func retryAfterFailedRebuildStaysMounted() async {
        let client = MockJellyfinClient()
        client.playbackInfoGate = { ordinal in
            if ordinal == 2 {
                throw APIError.networkError("rebuild failed")
            }
        }
        let (viewModel, engine) = makePlayback(client: client, item: makeMovie())

        await viewModel.start()
        await viewModel.selectAudioStream(index: 2)
        guard case .failed = viewModel.state else {
            Issue.record("Expected .failed, got \(viewModel.state)")
            return
        }

        await viewModel.retry()

        // The loaded arm: a third build, never a teardown, and the selection
        // that failed carried into it
        #expect(viewModel.state == .playing)
        #expect(engine.teardownCount == 0)
        #expect(client.playbackInfoRequests.count == 3)
        #expect(client.playbackInfoRequests[2].audioStreamIndex == 2)
    }
}
