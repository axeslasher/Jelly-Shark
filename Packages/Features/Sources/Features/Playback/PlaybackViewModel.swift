import Foundation
import JellyfinKit
import Observation
import OSLog

/// View model for video playback: the session half of the player (#85).
///
/// Owns what is playing and why — stream resolution, track selection,
/// progress reporting to the Jellyfin server, delivery-failure policy, and
/// next-episode autoplay. Rendering and transport live behind
/// `PlayerEngine`; delivery (how the resolved URL reaches the engine)
/// behind `StreamDelivery`. All state is MainActor-confined.
@Observable
@MainActor
public final class PlaybackViewModel {
    /// Playback lifecycle state
    public enum State: Equatable {
        case idle
        case loading
        case playing

        /// A replacement stream is building under a player that is still
        /// mounted, holding its last frame.
        ///
        /// Distinct from `.loading` because the presentation is distinct: a
        /// cold start has no player surface to keep, a rebuild does, and
        /// tearing that surface down mid-rebuild is what wedges visionOS
        /// (#183). The engine stays `isLoaded` throughout.
        case rebuilding
        case failed(String)
        case finished
    }

    // MARK: - Observable State

    /// Current playback state
    public private(set) var state: State = .idle

    /// The media source being played
    public private(set) var mediaSource: MediaSource?

    /// The item being played (updates when autoplay advances to the next episode)
    public private(set) var item: MediaItem

    /// The next episode, set at end of playback to drive the Up Next overlay
    public private(set) var nextEpisode: MediaItem?

    /// Cast and crew for the player's info tab (resolved during `start()` —
    /// the launching item often lacks the People field)
    public private(set) var castMembers: [CastMember] = []

    /// Currently selected audio stream index
    public private(set) var selectedAudioStreamIndex: Int?

    /// Currently selected subtitle stream index (nil = off)
    public private(set) var selectedSubtitleStreamIndex: Int?

    /// Why the playing session is cut off from the server, while it is
    /// (#188). Orthogonal to `state` on purpose: an outage changes nothing
    /// about what is mounted or playing — AVKit keeps retrying underneath
    /// and both measured outages healed on their own — so it is a condition
    /// the player view presents over the frozen frame, never a state the
    /// session moves into. Nil while healthy, and cleared with the reporting
    /// loop that feeds it (stop, rebuild).
    public private(set) var outage: ServerOutage?

    /// Favorite state the transport bar shows, read through the user-state
    /// overlay — the same authority the detail pages read, so a heart
    /// pressed anywhere agrees everywhere (#193).
    public var isFavorite: Bool {
        userState.resolve(item).userData?.isFavorite ?? false
    }

    // MARK: - Private

    private static let logger = Logger(subsystem: "com.justinlascelle.jellyshark", category: "Playback")

    private let client: any JellyfinClientProtocol
    private let engine: any PlayerEngine
    private let progressInterval: Duration

    /// What the attached display can render, read per build rather than
    /// captured at init: the scene may not have a screen yet when the player
    /// cover is constructed.
    private let displaySupportsHDR: @MainActor () -> Bool

    /// Injected so a test can drive the remux population without a real
    /// remux session — and observe the display value this model passed.
    private let makeDelivery: StreamDeliveryFactory

    /// The shared user-state overlay. A private fallback keeps the toggle
    /// and resolve semantics identical when the container constructs the
    /// model without one (previews, tests) — one code path, not two.
    private let userState: UserStateStore

    /// The version the launch surface pinned this session to (#147). Used in
    /// place of the server's default source on every build, and cleared when
    /// autoplay advances — a version choice belongs to one item and must not
    /// leak into the next episode.
    private var preferredMediaSourceId: String?

    private var playSessionId: String?
    private var playMethod: PlayMethod = .transcode
    private var progressTask: Task<Void, Never>?
    private var hasStopped = false

    /// The detector behind `outage`, fed one sample per progress report.
    /// Readable so a test can wait for a sample to be folded in rather
    /// than for the report to be sent — they are one actor hop apart.
    private(set) var outageMonitor: ServerOutageMonitor

    /// What the last heartbeat reported, so a heartbeat that finds no
    /// mirror yet repeats it rather than reading the player live
    private var lastReportedPositionTicks: Int64 = 0

    /// First-frame deadline for the current session (#151). The engine's
    /// failure events and this watchdog are the only routes a post-`play()`
    /// failure has into `state`; they are armed and torn down together.
    private var firstFrameWatchdog: Task<Void, Never>?

    /// Gate for the engine's `.deliveryFailed` events. The engine arms its
    /// observers inside `load`, but historically the view model attached
    /// them only after `play()` — this flag preserves that timing, and
    /// `armDeliveryFailureDetection` re-checks the engine's error so a
    /// failure from the gap still surfaces (the `.initial` KVO behavior).
    private var deliveryFailureEventsArmed = false

    /// Gate for transport/end/media-selection events, which historically
    /// attached only after the start report's network round trip — without
    /// it the play() ramp would emit progress heartbeats before the start
    /// report reaches the server.
    private var steadyStateEventsArmed = false

    /// Where the current build told the engine to resume, kept for a rebuild
    /// that finds no playhead to read — a selection landing during the resume
    /// seek supersedes the build before the engine has a position, and
    /// restarting the item from the beginning is the wrong answer.
    private var sessionResumeTicks: Int64 = 0

    /// Bumped per `engine.load`; async completions capture it and are
    /// dropped when a rebuild or autoplay has moved the session on
    private var sessionEpoch = 0

    /// The stream build currently in flight — a `start()` or a
    /// `rebuildStream()`. Held so a newer build can supersede it (#212).
    private var loadTask: Task<Void, Never>?

    /// Bumped per stream build. A build whose generation has moved on has
    /// been superseded and must write no session state — the same shape
    /// `AVFoundationPlayerEngine` uses for its async completions, one level
    /// up, where the two entry points that build a stream actually live.
    private var loadGeneration = 0

    /// Whether the viewer has chosen a subtitle track this session.
    ///
    /// The server's burn-in default is seeded only until they do. A
    /// selection made during the initial load restarts that load carrying
    /// it, so `selectedSubtitleStreamIndex == nil` can no longer stand in
    /// for "nobody has chosen yet" — an explicit "off" and a fresh session
    /// look identical, and the seed would turn subtitles back on under the
    /// viewer (#212).
    private var hasExplicitSubtitleSelection = false

    /// Whether the current stream has the selected subtitle burned into the
    /// video, in which case no legible rendition exists to toggle
    private var sessionUsesBurnIn = false

    /// Whether the committed subtitle came from AVKit's menu on an engine
    /// that maps that menu to the file's tracks. The engine shows such a
    /// pick itself, so the server is never told about it, whether or not
    /// the engine also takes the app's own menu in place (#392).
    private var subtitlePickedInSystemMenu = false

    /// The playhead when the current build called `play()`, nil until it
    /// has. The playhead moving past it is the first-frame signal.
    private var playStartTicks: Int64?

    /// Whether this player has shown a frame since it was last started cold.
    ///
    /// A session can be handed to the default engine only while this is
    /// false. It is a latch, not a reading: a rebuild keeps the player
    /// mounted on its last frame, and a skip back puts the playhead behind
    /// where it started, and neither makes it safe to swap the player out
    /// from under the view (#183). Only a cold start, which has no player
    /// on screen, clears it.
    private var hasShownFrame = false

    /// Set by `failDelivery` when it hands the session to the default
    /// engine, and read in the same synchronous run by the build that
    /// failed, so that build stops where it is. Any new build clears it.
    private var isHandingOffEngine = false

    /// Whether the player's own menus may offer this session's burn-in
    /// subtitle tracks (#218).
    ///
    /// False for the HDR-on-SDR MKV population. `RemuxHLSDelivery` serves
    /// video and audio only, and for that population it is permanent rather
    /// than a gap waiting to be filled — #226 measured that AVFoundation
    /// refuses PQ under every master playlist shape, and `EXT-X-MEDIA`
    /// renditions need a master. A burn-in pick there is negotiated,
    /// delivered past, and discarded with nothing on screen.
    ///
    /// The gate is the POPULATION, deliberately not this session's current
    /// play method. Direct play short-circuits delivery selection, so an
    /// eligible source can be direct-playing right now and still send every
    /// burn-in pick down the remux ladder the moment the pick turns it into
    /// an HLS request. Narrowing this to "the current resolution is not
    /// direct play" re-opens exactly the case #218 was filed for.
    ///
    /// Accepted over-suppression: a session that descends to rung 3 (the
    /// interposed fallback) does carry burn-in, and its menu stays hidden
    /// anyway. Rung 3 is the degraded last resort, and making a menu appear
    /// mid-session is its own churn.
    private var canOfferSubtitleStreams = true

    /// Whether native-picker reconciliation may run. Disarmed on every new
    /// stream until the engine reports its selection options loaded — a
    /// change notification arriving before then could not be mapped to a
    /// Jellyfin stream index.
    private var mediaSelectionReconcileArmed = false

    // MARK: - Initialization

    /// - Parameters:
    ///   - client: The authenticated Jellyfin client
    ///   - item: The item to play
    ///   - engine: The rendering/transport engine to drive
    ///   - progressInterval: How often to report progress (injectable for tests)
    ///   - mediaSourceId: The version the launch surface chose; nil plays the
    ///     server default
    ///   - outageMonitor: The stall detector behind `outage` (#188); tests
    ///     inject one with no sample spacing so they can drive heartbeats
    ///     back to back
    ///   - displaySupportsHDR: What the attached display can render. Read
    ///     once per build and used for both decisions it drives — which
    ///     delivery serves the session, and whether its subtitle menu can
    ///     offer anything (#218) — so the two can never disagree.
    ///   - makeDelivery: How a resolved stream becomes a delivery
    init(
        client: any JellyfinClientProtocol,
        item: MediaItem,
        engine: any PlayerEngine,
        progressInterval: Duration = .seconds(10),
        userState: UserStateStore? = nil,
        mediaSourceId: String? = nil,
        outageMonitor: ServerOutageMonitor = ServerOutageMonitor(),
        displaySupportsHDR: @escaping @MainActor () -> Bool = { StreamDeliverySelector.displaySupportsHDR },
        makeDelivery: @escaping StreamDeliveryFactory = {
            StreamDeliverySelector.delivery(for: $0, context: $1, client: $2, displaySupportsHDR: $3)
        },
    ) {
        self.client = client
        self.item = item
        self.engine = engine
        self.progressInterval = progressInterval
        self.outageMonitor = outageMonitor
        self.displaySupportsHDR = displaySupportsHDR
        self.makeDelivery = makeDelivery
        self.userState = userState ?? UserStateStore()
        preferredMediaSourceId = mediaSourceId
        engine.onEvent = { [weak self] event in
            self?.handleEngineEvent(event)
        }
    }

    // MARK: - Lifecycle

    /// Load the stream and begin playback (resuming from a saved position if any)
    public func start() async {
        await runLoad { generation in
            await self.performStart(generation: generation)
        }
    }

    private func performStart(generation: Int) async {
        state = .loading
        hasStopped = false
        // A cold start: no player is on screen, so nothing is mounted for a
        // hand-off to pull away.
        hasShownFrame = false

        // A restart-shaped supersede — a selection during load routed here by
        // `applySelection` because no engine session exists yet — replaces a
        // build that may have already adopted its play session (it got past
        // its post-info guard before losing the race). The successor owns the
        // session slot, so it releases what its predecessor adopted. Every
        // other arrival (fresh start, retry, autoplay) finds this already
        // released and nil: stop() and the rebuild path funnel through the
        // same helper.
        await releaseAdoptedSession()

        let resumeTicks = item.userData?.playbackPositionTicks ?? 0

        do {
            let session = try await client.getPlaybackInfo(
                itemId: item.id,
                mediaSourceId: preferredMediaSourceId,
                startTimeTicks: resumeTicks > 0 ? resumeTicks : nil,
                audioStreamIndex: selectedAudioStreamIndex,
                subtitleStreamIndex: serverSubtitleStreamIndex,
                capabilities: engine.capabilities,
            )
            guard isCurrentLoad(generation) else {
                await releaseSupersededSession(session)
                return
            }

            guard let source = chosenMediaSource(in: session) else {
                state = .failed(APIError.noPlayableMediaSources.localizedDescription)
                return
            }

            playSessionId = session.playSessionId
            mediaSource = source
            if selectedAudioStreamIndex == nil {
                selectedAudioStreamIndex = source.defaultAudioStreamIndex
            }
            // Seed the server default only when it is a burn-in track — the
            // app is the only thing that can honor those (the server must
            // composite them). A text default is deliberately NOT seeded:
            // AVKit owns text subtitles, and the master playlist's
            // DEFAULT=YES flag plus the viewer's system caption preference
            // decide auto-on natively. Seeding only until the viewer chooses
            // keeps an explicit mid-session "off" alive across rebuilds and
            // across a load this very selection restarted (#212); autoplay
            // resets the selection so each episode reseeds.
            //
            // An engine that draws subtitles itself takes the default in place
            // when it direct plays, so the seed is skipped only for a source
            // that can: one that cannot will transcode, where the server
            // burns the default in as it does on the default engine.
            seedBurnInDefault(from: source)

            // Read once, before `playMethod` moves: the stream request, the
            // burn-in flag and the delivery must all name the subtitle the
            // server was actually asked for.
            let serverSubtitle = serverSubtitleStreamIndex
            let resolution = try client.resolveStream(
                for: source,
                parameters: StreamParameters(
                    itemId: item.id,
                    mediaSourceId: source.id,
                    playSessionId: playSessionId,
                    audioStreamIndex: selectedAudioStreamIndex,
                    subtitleStreamIndex: serverSubtitle,
                ),
                capabilities: engine.capabilities,
            )
            playMethod = resolution.playMethod
            dropSubtitleWithheldFromServer(serverSubtitle)
            sessionUsesBurnIn = source.subtitleRequiresBurnIn(at: serverSubtitle)
            logResolution(resolution, source: source, context: "start")

            // Playback extras: resolve trickplay and chapters up front so
            // beginPlayback can interpose the I-frame rendition and attach
            // navigation markers. Trickplay is fetched even for direct play —
            // a mid-session track switch can rebuild onto HLS. Absent data or
            // a failed fetch just means scrubbing stays blind and the
            // chapter panel stays empty, exactly as before.
            let extras = await (try? client.getPlaybackExtras(itemId: item.id)) ?? nil
            guard isCurrentLoad(generation) else { return }
            trickplayInfo = extras?.trickplay?.info(forMediaSourceId: source.id)
            chapters = extras?.chapters ?? []
            // The launching item is the fallback: shelf items rarely carry
            // People, but a detail-page item does even when the fetch fails
            let extrasPeople = extras?.people ?? []
            castMembers = extrasPeople.isEmpty ? (item.people ?? []) : extrasPeople

            // Feed the server's fresh user data into the shared overlay
            // (the extras fetch isn't a MediaItem fetch, so the caching
            // client's ingestion never sees it). `item` itself stays the
            // launch site's copy: `retry()` re-reads the resume position
            // from it, and taking the server's would make Try Again resume
            // somewhere the first press did not. Display state — the
            // transport bar's heart included (#189) — reads through the
            // overlay, so the stale copy misleads nothing.
            if let freshUserData = extras?.userData {
                var fresh = item
                fresh.userData = freshUserData
                userState.ingest(serverItems: [fresh])
            }

            await beginPlayback(
                resolution: resolution,
                serverSubtitleStreamIndex: serverSubtitle,
                resumeTicks: resumeTicks,
                generation: generation,
            )
        } catch {
            // A superseded build's error is not the session's error: the
            // cancellation that superseded it would otherwise flash an error
            // screen between two healthy loads
            guard isCurrentLoad(generation) else { return }
            state = .failed(error.localizedDescription)
        }
    }

    /// Take the server's default subtitle as the session's, when it is a
    /// burn-in track and the viewer has not chosen. See the call in
    /// `performStart` for why only then.
    private func seedBurnInDefault(from source: MediaSource) {
        if !(engine.drawsSubtitlesInApp && source.supportsDirectPlay),
           !hasExplicitSubtitleSelection,
           selectedSubtitleStreamIndex == nil,
           source.subtitleRequiresBurnIn(at: source.defaultSubtitleStreamIndex)
        {
            selectedSubtitleStreamIndex = source.defaultSubtitleStreamIndex
        }
    }

    // MARK: - Load Serialization

    /// Run one stream build, superseding any build already in flight.
    ///
    /// `start()` and `rebuildStream()` are the only two async entry points
    /// that build a stream, and nothing serialized them before #212. A track
    /// selection made during the initial load therefore either bailed at
    /// `rebuildStream`'s `isLoaded` guard — committing the index and never
    /// asking the server for it — or ran `disarmSessionEvents()` and
    /// `engine.teardown()` underneath the in-flight `start()`, leaving two
    /// `getPlaybackInfo` flights racing to write `state`, `playSessionId` and
    /// `mediaSource`. When the superseded flight resumed last the session sat
    /// at `.loading` with the first-frame watchdog cancelled, so nothing timed
    /// out — and since a state-driven dismissal happens only on `.finished`,
    /// that is an unresponsive player rather than an error screen (#183).
    ///
    /// The superseded build is cancelled *and awaited* before this one begins,
    /// so exactly one build is ever live. Awaiting it cannot wedge the new
    /// one, but only because every point a build can park on honors
    /// cancellation: `URLSession` natively, `PlaybackLocalServer.start()`
    /// via its cancellation handler, and the test suite's `AsyncGate` by
    /// construction. Anyone adding an `await` to a build body inherits that
    /// obligation — an uncancellable suspension here recreates the deadlock
    /// that sank the first attempt at this fix. Past the cancel, every state
    /// write in a build body sits behind `isCurrentLoad`, so a superseded
    /// build does no further work — it only has to unwind the single request
    /// it is already suspended on.
    private func runLoad(_ body: @escaping (Int) async -> Void) async {
        loadGeneration += 1
        let generation = loadGeneration
        // Here, not in a build body: a body can be skipped when a newer
        // build supersedes it before it starts, and a flag left set would
        // stop that newer build from reporting its start.
        isHandingOffEngine = false
        let superseded = loadTask
        superseded?.cancel()

        let task = Task { @MainActor in
            await superseded?.value
            // A third build may have arrived while the first was unwinding —
            // the newest one owns the session and this one never starts. The
            // cancellation check is `stop()`'s: it cancels a build that has
            // not begun, and without the check that build would still run its
            // body, whose first line un-stops the torn-down session (#212).
            // `retry()` survives this — its `stop(); start()` spawns a fresh,
            // never-cancelled task.
            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            await body(generation)
        }
        loadTask = task
        await task.value

        if loadGeneration == generation {
            loadTask = nil
        }
    }

    /// The source this session should play: the pinned version when the
    /// response carries it, else the server default. The request already pins
    /// `mediaSourceId`, so a well-behaved server returns only the chosen
    /// source and the lookup is belt-and-suspenders — but a server that
    /// ignores the pin must not silently play a different version than the
    /// menu claimed.
    private func chosenMediaSource(in session: PlaybackSessionInfo) -> MediaSource? {
        session.mediaSources.first { $0.id == preferredMediaSourceId } ?? session.defaultMediaSource
    }

    /// Whether the build holding `generation` still owns session state.
    ///
    /// Checked after every suspension point inside a build body: false means
    /// a newer build has superseded this one, or `stop()` has ended the
    /// session underneath it, and either way it must write nothing.
    private func isCurrentLoad(_ generation: Int) -> Bool {
        loadGeneration == generation && !hasStopped
    }

    /// Release the server-side session a superseded build opened.
    ///
    /// `getPlaybackInfo` allocates a play session — and on a transcode an
    /// ffmpeg — before this build learned it had lost the race. Nothing will
    /// ever report it stopped, so without this each selection made during a
    /// load leaves one behind until the server's idle timeout, exactly the
    /// orphan `rebuildStream` already avoids for the session it replaces.
    ///
    /// This covers the *unadopted* case only — the build lost the race at
    /// the post-info guard, before writing `playSessionId`. A build
    /// superseded later has adopted its session, and its releaser is
    /// whatever replaced it: `releaseAdoptedSession()`.
    private func releaseSupersededSession(_ session: PlaybackSessionInfo) async {
        guard let playSessionId = session.playSessionId else { return }
        Self.logger.info("[load] superseded build releasing session \(playSessionId, privacy: .public)")
        await client.stopEncoding(playSessionId: playSessionId)
    }

    /// Release the adopted session's server-side encode, exactly once.
    ///
    /// The invariant: `playSessionId` non-nil means the session it names has
    /// not been released. Every path that ends or replaces an adopted
    /// session funnels through here — `stop()`, a rebuild's teardown of its
    /// predecessor, and a restart-shaped supersede (#212's `applySelection`
    /// while no engine session exists) — so the loser of a race releases
    /// nothing itself and stays write-free, the successor releases what it
    /// replaces, and nothing is released twice or left for the server's
    /// idle timeout. The nil-out happens before the suspension, so two
    /// callers cannot both see the same id. Direct play opens no encode, so
    /// there is nothing to stop.
    private func releaseAdoptedSession() async {
        guard let playSessionId else { return }
        self.playSessionId = nil
        if playMethod != .directPlay {
            await client.stopEncoding(playSessionId: playSessionId)
        }
    }

    // MARK: - Lifecycle

    /// Abandon a failed session and start the same item over, in place.
    ///
    /// Which arm depends on whether a player survived the failure, the same
    /// discriminator `applySelection` routes on:
    ///
    /// - **Still loaded** — the failure arrived from `.playing` or a rebuild,
    ///   so a player is mounted and holding a frame. Rebuilding keeps it
    ///   mounted, which is the whole point on visionOS (#183), and
    ///   `performRebuild` releases the outgoing session's encode itself.
    /// - **Not loaded** — a cold start failed and there is nothing to keep. A
    ///   full `stop()` first, not a bare `start()`: `failDelivery` leaves the
    ///   paused engine and — on a transcode — the server-side ffmpeg alive on
    ///   purpose, so the failed session stays diagnosable while the error
    ///   screen is up. Retrying without tearing that down would orphan the
    ///   encode and stack a second one on top of it. `stop()` is idempotent
    ///   and `failDelivery` does not set `hasStopped`, so this runs the real
    ///   teardown, and `start()` clears the flag again.
    public func retry() async {
        if engine.isLoaded {
            await rebuildStream()
        } else {
            await stop()
            await start()
        }
    }

    /// Stop playback, report the final position, and tear down. Idempotent.
    public func stop() async {
        guard !hasStopped else { return }
        hasStopped = true

        // A build still in flight would otherwise arm a watchdog and reach
        // `.playing` on a session that has already been torn down. Cancelled,
        // not awaited: `hasStopped` closes `isCurrentLoad` for it either way,
        // and waiting here would block teardown on a network round trip.
        loadTask?.cancel()

        let positionTicks = currentPositionTicks()

        progressTask?.cancel()
        progressTask = nil
        disarmSessionEvents()
        engine.teardown()
        delivery?.stop()
        delivery = nil
        metadataArtworkTask?.cancel()
        metadataArtworkTask = nil
        upNextProposalTask?.cancel()
        upNextProposalTask = nil

        // The final playhead lands in the overlay immediately, so a shelf
        // behind the dismissing player shows the right resume bar on its
        // first frame (#193) — the server learns it via the report below.
        // Only when playback actually advanced: a session that never
        // rendered (delivery failure → Close, a retry's teardown) reads 0,
        // and recording that would wipe a real resume position.
        if positionTicks > 0 {
            userState.recordPosition(itemID: item.id, ticks: positionTicks)
        }

        // Telemetry must never block teardown
        do {
            try await client.reportPlaybackStopped(
                itemId: item.id,
                mediaSourceId: mediaSource?.id,
                playSessionId: playSessionId,
                positionTicks: positionTicks,
            )
            Self.logger.info("[report] stopped ok \"\(self.item.name, privacy: .public)\" pos=\(positionTicks)")
        } catch {
            Self.logger.error("[report] stopped FAILED \"\(self.item.name, privacy: .public)\" pos=\(positionTicks): \(PlaybackLog.error(error), privacy: .public)")
        }

        // Belt to the stopped report's suspenders: release the transcode
        // explicitly (Swiftfin does the same on teardown)
        await releaseAdoptedSession()
    }

    /// Headshot URL for the player's cast tab (the view has no client access)
    public func headshotURL(for member: CastMember) -> URL? {
        client.headshotURL(for: member)
    }

    // MARK: - Track Selection

    /// Switch to a different audio stream. On a direct-played source the
    /// track flips in place on the player (#187); every other shape rebuilds
    /// the stream, preserving position.
    public func selectAudioStream(index: Int) async {
        // Post-stop nothing can honor a selection, so refuse the commit too:
        // an index committed here would silently leak into a later retry()
        guard !hasStopped else { return }
        guard index != selectedAudioStreamIndex else { return }
        selectedAudioStreamIndex = index
        await applySelection(.audio)
    }

    /// The subtitle streams the player's own menus may offer. Empty when
    /// this session's delivery would discard a burn-in pick (#218), which
    /// drops the tvOS "Image Subtitles" transport menu and the visionOS tab
    /// through the same empty-array path a source with no image tracks
    /// already takes. This does not reach AVKit's native captions picker,
    /// which nothing here touches: on a remux delivery it has no legible
    /// group to show, while a session still direct-playing the file may
    /// expose the file's own embedded text tracks through it. The app must
    /// never reach into that picker either way (#91).
    public var offeredSubtitleStreams: [MediaStreamInfo] {
        if drawsSubtitlesInApp {
            // AVKit's menu already lists some embedded tracks; the app's
            // menu carries what that menu cannot, sidecar files included.
            let listed = Set(engine.systemMenuSubtitlePositions)
            var embeddedPosition = 0
            return (mediaSource?.subtitleStreams ?? []).filter { stream in
                if stream.isExternal {
                    return serverFile(for: stream) != nil
                }
                defer { embeddedPosition += 1 }
                return !listed.contains(embeddedPosition)
            }
        }
        return canOfferSubtitleStreams ? (mediaSource?.subtitleStreams ?? []) : []
    }

    /// Whether this session's subtitles are decoded by the engine and drawn
    /// by the app. Only while direct playing: when the server transcodes,
    /// the engine never sees the file's subtitle tracks, and a pick has to go
    /// to the server as it does on the default engine (#60, E16).
    public var drawsSubtitlesInApp: Bool {
        engine.drawsSubtitlesInApp && playMethod == .directPlay
    }

    /// The subtitle streams inside the file, in Jellyfin's order: the
    /// positions `InPlaceSubtitle.embeddedPosition` counts in.
    private var embeddedSubtitleStreams: [MediaStreamInfo] {
        (mediaSource?.subtitleStreams ?? []).filter { !$0.isExternal }
    }

    /// Whether the engine, not the server, shows the committed subtitle:
    /// every pick on an engine that draws subtitles itself, and a pick from
    /// AVKit's menu on one that only maps that menu.
    private var showsSubtitleInPlace: Bool {
        playMethod == .directPlay && (engine.drawsSubtitlesInApp || subtitlePickedInSystemMenu)
    }

    /// The subtitle index the server is told about. Nil when the engine
    /// shows the subtitle itself: an index sent there would make the server
    /// burn an image track in, or drop direct play for it (#60, E15).
    private var serverSubtitleStreamIndex: Int? {
        showsSubtitleInPlace ? nil : selectedSubtitleStreamIndex
    }

    /// The stream as a text file from the server, when it is text and the
    /// client can ask for it. How a sidecar is read at all, and the fallback
    /// for an embedded track the engine finds no cues in (#391).
    private func serverFile(for stream: MediaStreamInfo) -> SubtitleFile? {
        guard stream.isTextSubtitleStream, let source = mediaSource else { return nil }
        return client.subtitleFile(itemId: item.id, mediaSourceId: source.id, streamIndex: stream.index)
    }

    /// The stream at `index` in the engine's terms, or nil when the engine
    /// has no way to reach it: an unknown index, or a sidecar the server
    /// cannot deliver as text.
    private func inPlaceSubtitle(forStreamIndex index: Int) -> InPlaceSubtitle? {
        guard let stream = mediaSource?.subtitleStreams.first(where: { $0.index == index }) else { return nil }
        let file = serverFile(for: stream)
        let position = embeddedSubtitleStreams.firstIndex { $0.index == index }
        guard position != nil || file != nil else { return nil }
        return InPlaceSubtitle(
            embeddedPosition: position,
            serverFile: file,
            displayName: stream.displayTitle,
            languageTag: stream.language,
        )
    }

    /// Whether a subtitle pick changes anything. An engine that draws
    /// subtitles shows the file's own default until the viewer picks, while
    /// the stored index stays nil, so the first explicit Off is a change: it
    /// is how the viewer turns that default (forced subtitles included) off.
    /// Repeated Offs after it are not.
    private func isSubtitleChange(_ index: Int?) -> Bool {
        if index == nil, drawsSubtitlesInApp, !hasExplicitSubtitleSelection {
            return true
        }
        return index != selectedSubtitleStreamIndex
    }

    /// Drop an engine-drawn pick the server was never told about, once a
    /// build has left direct play. The build asked the server for no
    /// subtitle, and without direct play the engine can't draw one, so
    /// keeping the index would show a ticked track that never renders, and
    /// picking it again would be ignored as unchanged. Cleared, the menu
    /// tells the truth and a new pick rebuilds with the track burned in.
    private func dropSubtitleWithheldFromServer(_ serverSubtitle: Int?) {
        guard engine.drawsSubtitlesInApp || subtitlePickedInSystemMenu, playMethod != .directPlay,
              serverSubtitle == nil, let held = selectedSubtitleStreamIndex
        else { return }
        Self.logger.info(
            "[subtitle] engine-drawn pick \(held, privacy: .public) dropped: the build left direct play without it",
        )
        selectedSubtitleStreamIndex = nil
        subtitlePickedInSystemMenu = false
    }

    /// Follow a choice the viewer made in AVKit's subtitle menu, on an
    /// engine that maps that menu to the file's tracks. Only while direct
    /// playing: on a transcode the menu lists the server's renditions, which
    /// `reconcileMediaSelection` follows.
    private func applySystemMenuSubtitlePick() async {
        guard playMethod == .directPlay else { return }
        let index: Int?
        switch engine.systemMenuSubtitlePick {
        case .none:
            return
        case .off:
            index = nil
        case let .embedded(position):
            guard embeddedSubtitleStreams.indices.contains(position) else { return }
            index = embeddedSubtitleStreams[position].index
        }
        guard isSubtitleChange(index) else { return }
        selectedSubtitleStreamIndex = index
        hasExplicitSubtitleSelection = true
        subtitlePickedInSystemMenu = index != nil
        // Unconditional: an Off has just cleared the flag the usual guard
        // reads, and the engine still has to hear it.
        applyInPlaceSubtitle()
        await reportProgress()
    }

    /// Put the committed subtitle selection onto an engine that shows it
    /// itself. Run on a pick and again after every load, since a fresh
    /// engine session starts with subtitles off.
    private func applyInPlaceSubtitle() {
        guard playMethod == .directPlay, engine.isLoaded else { return }
        let subtitle = selectedSubtitleStreamIndex.flatMap(inPlaceSubtitle(forStreamIndex:))
        let shown = engine.selectSubtitleInPlace(subtitle)
        let position = subtitle?.embeddedPosition.map(String.init) ?? (subtitle == nil ? "-" : "sidecar")
        Self.logger.info(
            "[subtitle] in place → index \(self.selectedSubtitleStreamIndex.map(String.init) ?? "off", privacy: .public) position \(position, privacy: .public) ok=\(shown)",
        )
    }

    /// Switch subtitles to the given stream index, or nil to turn them off.
    ///
    /// This is the app-menu path. On AVKit's rules (post-#90) the app's menu
    /// carries only burn-in (image) tracks — AVKit's native picker owns text
    /// subtitles, selecting renditions directly on the player item, and the
    /// view model merely observes it (`reconcileMediaSelection`). A change
    /// there is a stream-shape change (a track burned in or out of the video
    /// by the server), so it rebuilds. An engine that draws subtitles itself
    /// takes the pick in place instead (`drawsSubtitlesInApp`).
    ///
    /// Critically, no path ever clears the legible selection in place
    /// anymore — and `PlayerEngine` deliberately offers no API to do so:
    /// AVKit latches its subtitle display off when it observes that clear,
    /// and the latch is process-global — it survives full recreation of the
    /// item, player, and player view controller (#91).
    public func selectSubtitleStream(index: Int?) async {
        guard !hasStopped else { return }
        // Before either mutation: a refused pick must leave no trace. An
        // index committed here would reach the next progress report and the
        // next rebuild for a track this session cannot deliver, and setting
        // the explicit flag would suppress the server default's seed for the
        // rest of the session (#212's shape, #218's cause).
        guard canOfferSubtitleStreams || drawsSubtitlesInApp else {
            Self.logger.info(
                "[subtitle] refusing a selection this session's delivery would discard (index=\(index.map(String.init) ?? "off", privacy: .public))",
            )
            return
        }
        guard isSubtitleChange(index) else { return }
        // An Off undoes a pick the engine is showing from AVKit's menu
        // without a rebuild; any other pick here is the app menu's, which
        // only an engine that draws subtitles itself takes in place.
        let turnsOffSystemMenuPick = index == nil && subtitlePickedInSystemMenu && playMethod == .directPlay
        selectedSubtitleStreamIndex = index
        hasExplicitSubtitleSelection = true
        subtitlePickedInSystemMenu = false
        if turnsOffSystemMenuPick {
            applyInPlaceSubtitle()
            await reportProgress()
            return
        }
        await applySelection(.subtitle)
    }

    /// Which track type a selection changed. The router below treats them
    /// differently — only audio has an in-place arm.
    private enum TrackSelection {
        case audio
        case subtitle
    }

    /// Put the committed selection onto the stream.
    ///
    /// The in-place arm (#187): an audio switch on a direct-played source
    /// flips the embedded track on the player — the same flip AVKit's
    /// native picker performs — so the session keeps direct play instead of
    /// dropping to a server remux for the rest of it.
    /// `switchAudibleInPlace` steers confidently or not at all; when it
    /// declines, the selection falls through to the rebuild, which always
    /// honors it. On AVKit's rules subtitles never take this arm: the app's
    /// menu carries only burn-in tracks, and burn-in is a stream-shape
    /// change. An engine that draws subtitles itself is the exception, and
    /// its picks go to `selectSubtitleInPlace` without a rebuild.
    ///
    /// A loaded engine means there is a session to rebuild. No loaded engine
    /// means the initial load is still in flight, and it has already sent its
    /// `getPlaybackInfo` with the *previous* selection — `start()` captures
    /// the indices before it suspends — so the only way to honor this one is
    /// to start that load over carrying it. Before #212 this case fell
    /// through `rebuildStream`'s `isLoaded` guard, which left the index
    /// committed to view-model state and never asked for: the menu claimed a
    /// track the server was never told about, silently and for the rest of
    /// the session.
    ///
    /// Reading `isLoaded` and bumping the generation inside `runLoad` happen
    /// in one synchronous run of the main actor, so no build can slip in
    /// between the decision and the supersede it is based on. The in-place
    /// arm suspends only after the engine call, so nothing can supersede
    /// the switch between deciding it and making it either.
    ///
    /// The stop-guard is this method's contract with every branch: a
    /// session that has stopped applies nothing, because the `start()` arm
    /// below would otherwise un-stop it — `performStart` clears
    /// `hasStopped` — and resurrect a player the container already
    /// dismissed.
    private func applySelection(_ change: TrackSelection) async {
        guard !hasStopped else { return }

        if change == .subtitle, drawsSubtitlesInApp {
            applyInPlaceSubtitle()
            await reportProgress()
            return
        }

        if change == .audio, switchAudibleInPlace() {
            // One heartbeat so the server's session view follows the
            // switch, exactly as the reconcile pass does for the native
            // picker's own flips
            await reportProgress()
            return
        }

        if engine.isLoaded {
            await rebuildStream()
        } else {
            await start()
        }
    }

    /// Flip the committed audio index on the engine without a rebuild, when
    /// that can be done confidently. Direct play only: the file streams
    /// as-is, so every embedded track is present and selectable in place.
    /// An HLS session's audio is muxed server-side — a different track is a
    /// different stream there, which is what the rebuild is for.
    ///
    /// Returns false — and the caller rebuilds instead — when the engine
    /// isn't loaded, the audible group has nothing to switch (a lone option
    /// is a muxed rendition), or no unambiguous stream→option mapping
    /// exists. The reconcile pass observes the selection's echo and lands
    /// on `.noChange` because the forward matcher is the reverse matcher
    /// inverted (`AudioOptionMatcher.position`).
    private func switchAudibleInPlace() -> Bool {
        guard playMethod == .directPlay, engine.isLoaded,
              engine.audibleOptions.count > 1,
              let index = selectedAudioStreamIndex,
              let source = mediaSource,
              let target = source.audioStreams.first(where: { $0.index == index }),
              let position = AudioOptionMatcher.position(
                  forTargetStream: target,
                  streams: source.audioStreams,
                  options: engine.audibleOptions,
              )
        else { return false }

        engine.selectAudible(position: position)
        Self.logger.info("[audio] in-place switch → index \(index) (option position \(position))")
        return true
    }

    // MARK: - User-Data Actions

    /// Flip the playing item's favorite state through the user-state
    /// overlay — the same store the detail pages toggle, so a heart pressed
    /// mid-playback and one pressed on the detail page agree.
    public func toggleFavorite() async {
        let target = !isFavorite
        let token = userState.beginFavoriteToggle(itemID: item.id, target: target)
        do {
            if target {
                try await client.markFavorite(itemId: item.id)
            } else {
                try await client.unmarkFavorite(itemId: item.id)
            }
            userState.confirm(token)
        } catch {
            userState.revert(token)
            Self.logger.error("[favorite] \(target ? "mark" : "unmark", privacy: .public) FAILED \"\(self.item.name, privacy: .public)\": \(PlaybackLog.error(error), privacy: .public)")
        }
    }

    // MARK: - Next Episode

    /// Seconds before an episode's end to present the tvOS Up Next proposal.
    ///
    /// There is no server credits-marker signal to key this off (Jellyfin
    /// MediaSegments/chapter markers for credits start aren't modelled in
    /// `JellyfinKit`), so it is a hardcoded convention — 30s is the industry
    /// norm — tunable here without any structural change (#186).
    private static let upNextLeadSeconds: Double = 30

    /// Seconds before the item's end to auto-accept the proposal if the
    /// viewer does nothing. Shorter than the lead window so the natural
    /// ending is on screen for a beat before cutting away.
    private static let upNextAutoAcceptSeconds: Double = 1

    /// The in-flight next-episode resolution for the current session (tvOS),
    /// dropped by generation when a rebuild or episode change moves on
    private var upNextProposalTask: Task<Void, Never>?

    /// Resolve the next episode and its artwork during playback, then hand
    /// the engine a pre-roll Up Next proposal (tvOS only).
    ///
    /// The fix for #186: the old path resolved the next episode only from
    /// `handlePlaybackEnded`, after `didPlayToEnd` — so the prompt could not
    /// appear until the file had already stopped, and it mounted a SwiftUI
    /// sibling AVKit's focus environment ignored. Resolving here and letting
    /// `AVContentProposal` present inside AVKit's own hierarchy fixes both
    /// the timing and the focus. visionOS keeps the post-roll overlay, driven
    /// from `handlePlaybackEnded`, pending #182.
    private func startUpNextPrefetch() {
        #if os(tvOS)
            guard item.type == .episode else { return }
            let epoch = sessionEpoch
            let item = item
            let client = client
            upNextProposalTask?.cancel()
            upNextProposalTask = Task { [weak self] in
                let next: MediaItem?
                do {
                    next = try await client.getNextEpisode(after: item)
                } catch {
                    // Best-effort, off the critical path — a failed lookup just
                    // means no Up Next this episode — but log it so a silently
                    // absent prompt is distinguishable from "genuinely the last
                    // episode" when reading device logs (#186).
                    Self.logger.warning("[upnext] next-episode prefetch failed for \"\(item.name, privacy: .public)\": \(PlaybackLog.error(error), privacy: .public)")
                    return
                }
                guard let next else {
                    Self.logger.info("[upnext] no next episode after \"\(item.name, privacy: .public)\"")
                    return
                }
                // Same off-critical-path async fetch-then-apply the chapter and
                // poster artwork uses; `AVContentProposal.previewImage` wants
                // decoded bytes, not a URL.
                let imageData = await ChapterArtworkLoader.imageData(from: client.posterURL(for: next))
                guard !Task.isCancelled, let self, self.sessionEpoch == epoch else { return }
                // Seeds `nextEpisode`, which `playNextEpisodeNow()` consumes
                // when AVKit reports the proposal accepted (or its countdown
                // elapses). This runs only on tvOS — the whole method is
                // `#if os(tvOS)`; visionOS resolves its next episode post-roll
                // in `handlePlaybackEnded`.
                self.nextEpisode = next
                Self.logger.info("[upnext] prefetched \"\(next.name, privacy: .public)\"; handing proposal to engine")
                self.engine.setUpNextProposal(UpNextProposal(
                    title: next.name,
                    episodeCode: next.episodeCode,
                    previewImageData: imageData,
                    leadSeconds: Self.upNextLeadSeconds,
                    autoAcceptSeconds: Self.upNextAutoAcceptSeconds,
                ))
            }
        #endif
    }

    /// Start the queued next episode immediately
    public func playNextEpisodeNow() async {
        guard let next = nextEpisode else { return }
        nextEpisode = nil

        // Close out the finished episode's session before starting the next
        await stop()

        item = next
        selectedAudioStreamIndex = nil
        selectedSubtitleStreamIndex = nil
        hasExplicitSubtitleSelection = false
        subtitlePickedInSystemMenu = false
        preferredMediaSourceId = nil
        avoidInAppRemuxDelivery = false
        await start()
    }

    /// Dismiss the Up Next overlay and end the session.
    ///
    /// The visionOS post-roll path: the overlay only appears *after* the item
    /// has finished, so cancelling there ends the session. The tvOS pre-roll
    /// path is `declineUpNext()`, which must not end a still-playing episode.
    public func cancelAutoplay() {
        nextEpisode = nil
        state = .finished
    }

    /// Decline the tvOS pre-roll Up Next proposal without ending the session.
    ///
    /// Reached only through the `didReject` delegate safety net — the card
    /// offers no decline control (back-button dismissal is `deferUpNext()`).
    /// Clears the queued next episode and the attached proposal; the current
    /// episode plays on to its natural end, where `handlePlaybackEnded`
    /// finishes the session (#186).
    public func declineUpNext() {
        nextEpisode = nil
        upNextProposalTask?.cancel()
        upNextProposalTask = nil
        engine.setUpNextProposal(nil)
    }

    /// The tvOS Up Next card was dismissed without a decision — the viewer
    /// pressed the back button, which AVKit handles itself as a `.defer`
    /// (resume the episode) with no delegate callback.
    ///
    /// A deferred proposal is still pending to AVKit: it stays attached to
    /// the item and is re-presented when the item ends — exactly when
    /// `handlePlaybackEnded` swaps in the next episode on the same player, so
    /// the stale card would land on top of the new episode (#186). Detaching
    /// the proposal here leaves AVKit nothing to re-present. The queued
    /// episode is deliberately kept: dismissing the card means "let the
    /// episode play out, then autoplay", which post-roll autoplay owns.
    public func deferUpNext() {
        engine.setUpNextProposal(nil)
    }

    // MARK: - Playback Internals

    /// The trickplay resolution for the current item's media source, when the
    /// server has seek-preview data (resolved during `start()`)
    private var trickplayInfo: TrickplayInfo?

    /// The current item's chapters (resolved during `start()`), empty when
    /// the server reports none
    private var chapters: [Chapter] = []

    /// The delivery serving the current stream to the engine; holds the
    /// loopback interposer on HLS sessions
    private var delivery: (any StreamDelivery)?

    /// Set when a remux HLS session fails permanently mid-file, so every
    /// later rebuild of this item starts from the copy variant instead of
    /// re-remuxing to fail on the same cluster. Cleared when the item
    /// changes (autoplay).
    private var avoidInAppRemuxDelivery = false

    /// In-flight artwork enrichment (chapter thumbnails + poster) for the
    /// current session
    private var metadataArtworkTask: Task<Void, Never>?

    /// - Parameter serverSubtitleStreamIndex: the subtitle this build asked
    ///   the server for, read before `playMethod` changed
    private func beginPlayback(
        resolution: StreamResolution,
        serverSubtitleStreamIndex: Int?,
        resumeTicks: Int64,
        generation: Int,
    ) async {
        // Where this session is anchored, for a rebuild that finds no
        // playhead to read. Recorded per build rather than taken from the
        // launching item, so it follows autoplay to the next episode and
        // survives successive rebuilds.
        sessionResumeTicks = resumeTicks

        // The heartbeat's fallback starts here too. A stall in the first
        // seconds of a resumed session — before the playhead mirror has its
        // first tick — would otherwise report position zero to the server
        // and overwrite the saved resume position with it.
        lastReportedPositionTicks = resumeTicks

        // The old session's delivery lives until its replacement is chosen,
        // exactly as the interposer did before the delivery seam existed
        delivery?.stop()
        delivery = nil

        let context = DeliveryContext(
            itemId: item.id,
            mediaSource: mediaSource,
            playSessionId: playSessionId,
            audioStreamIndex: selectedAudioStreamIndex,
            subtitleStreamIndex: serverSubtitleStreamIndex,
            trickplayInfo: trickplayInfo,
            capabilities: engine.capabilities,
            avoidInAppRemux: avoidInAppRemuxDelivery,
            userStreamingBitrateCap: engine.streamingBitrateCap,
        )
        // One read, both decisions. The menu gate and the delivery route
        // answer the same question about the same display, so they are
        // driven by the same value rather than two independent reads that a
        // test could pull apart (#218).
        let displayTakesHDR = displaySupportsHDR()
        canOfferSubtitleStreams = !RemuxHLSDelivery.isEligible(
            context: context,
            displaySupportsHDR: displayTakesHDR,
        )
        // Per build rather than per session: a rebuild can change the answer
        // — a version switch to a non-MKV source, a display that changed
        // under the session — and this line is how a device round reads
        // which way each build went.
        if !canOfferSubtitleStreams {
            let count = mediaSource?.subtitleStreams.count ?? 0
            Self.logger.info(
                "[subtitle] the remux ladder carries no subtitle tracks; hiding the app's burn-in menu (\(count, privacy: .public) stream(s) on the source)",
            )
        }
        let delivery = makeDelivery(resolution, context, client, displayTakesHDR)
        // Armed before `prepare`: the failure can only fire once the engine
        // is fetching segments, but the delivery that will fire it exists
        // now. A permanent mid-session failure (a remux that dies on the
        // same cluster every retry) rebuilds one rung down — the position
        // is preserved the same way every rebuild preserves it.
        delivery.onPermanentFailure = { [weak self] in
            guard let self, self.isCurrentLoad(generation), !self.hasStopped else { return }
            Self.logger.warning("[delivery] permanent mid-session failure; rebuilding without the in-app remux")
            self.avoidInAppRemuxDelivery = true
            Task { await self.rebuildStream() }
        }
        let delivered = await delivery.prepare()
        // Stopped, not abandoned: an HLS delivery has a loopback server
        // listening by now, and a superseded build is the one thing that
        // knows this one was never adopted
        guard isCurrentLoad(generation) else {
            delivery.stop()
            return
        }
        self.delivery = delivery
        // Delivery may correct the method (the degraded interposer fallback
        // does); the corrected value is what start reports must carry
        playMethod = delivered.playMethod

        sessionEpoch += 1
        engine.load(
            url: delivered.url,
            metadata: PlayerSessionMetadata(
                item: item,
                chapters: chapters,
                durationSeconds: itemDurationSeconds,
            ),
            // The legible group backs in-place text-rendition selection, so
            // it is skipped on direct play (no renditions; the embedded
            // defaults are left to the player). The audible group loads
            // everywhere — a direct-played file's embedded tracks are
            // exactly what the native audio picker switches behind the
            // app's back (#89).
            loadsLegibleOptions: playMethod != .directPlay,
        )
        startMetadataEnrichment()

        if resumeTicks > 0 {
            await engine.seekForResume(toSeconds: PlaybackTicks.seconds(fromTicks: resumeTicks))
            // The resume seek is the last suspension before the session goes
            // live; past this point a superseded build would be arming a
            // watchdog and reporting a start for a stream nobody is watching
            guard isCurrentLoad(generation) else { return }
        }

        engine.play()
        state = .playing

        // Resolve the next episode and its artwork *now*, mid-playback, so
        // AVKit can present the Up Next proposal ahead of this item's end
        // rather than after it (#186). Off the critical path, like the
        // metadata enrichment above.
        startUpNextPrefetch()

        // Arm the failure paths before anything that can await: until they
        // exist a delivery failure has no way to reach `state`, and the start
        // report below is a network round trip (#151)
        armDeliveryFailureDetection()
        // A failure found while arming may have handed the session to the
        // default engine. That rebuild reports its own start.
        guard !isHandingOffEngine else { return }

        do {
            try await client.reportPlaybackStart(
                itemId: item.id,
                mediaSourceId: mediaSource?.id,
                playSessionId: playSessionId,
                positionTicks: resumeTicks,
                playMethod: playMethod,
                audioStreamIndex: selectedAudioStreamIndex,
                subtitleStreamIndex: selectedSubtitleStreamIndex,
            )
            Self.logger.info("[report] start ok \"\(self.item.name, privacy: .public)\" pos=\(resumeTicks) method=\(String(describing: self.playMethod), privacy: .public)")
        } catch {
            Self.logger.error("[report] start FAILED \"\(self.item.name, privacy: .public)\" pos=\(resumeTicks): \(PlaybackLog.error(error), privacy: .public)")
        }

        // The build that supersedes this one disarms and re-arms both of
        // these itself; opening them here would leave a heartbeat loop
        // running against a session it is about to tear down
        guard isCurrentLoad(generation) else { return }
        startProgressReporting()
        steadyStateEventsArmed = true
        // A pick in AVKit's menu can land while the gate above is still
        // closed, and its event is dropped, not queued. The engine keeps the
        // pick, so take it now. Deferred like the event it stands in for.
        if engine.systemMenuSubtitlePick != .none {
            Task { @MainActor [weak self] in
                await self?.applySystemMenuSubtitlePick()
            }
        }
    }

    private var itemDurationSeconds: Double? {
        item.runTimeTicks.map { PlaybackTicks.seconds(fromTicks: $0) }
    }

    /// Fetch chapter thumbnails and the poster off the critical path, then
    /// hand them to the engine in one re-application when they arrive.
    ///
    /// Text metadata lands synchronously inside `engine.load` — chapters
    /// are usable as soon as the transport bar appears — and thumbnails
    /// upgrade the markers when their fetches finish.
    private func startMetadataEnrichment() {
        metadataArtworkTask?.cancel()
        metadataArtworkTask = nil

        let posterURL = client.posterURL(for: item)
        guard !chapters.isEmpty || posterURL != nil else { return }

        let chapters = chapters
        let info = trickplayInfo
        let itemId = item.id
        let mediaSourceId = mediaSource?.id
        let client = client
        let epoch = sessionEpoch

        metadataArtworkTask = Task { [weak self] in
            let chapterArtwork = await ChapterArtworkLoader.loadArtwork(
                for: chapters,
                chapterImageURL: { chapter in
                    chapter.imageTag.map {
                        client.chapterImageURL(
                            itemId: itemId,
                            chapterIndex: chapter.imageIndex,
                            tag: $0,
                            maxWidth: 320,
                        )
                    }
                },
                trickplayInfo: info,
                trickplayTileURL: { tileIndex in
                    guard let info else { return nil }
                    return client.trickplayTileURL(
                        itemId: itemId,
                        width: info.widthKey,
                        tileIndex: tileIndex,
                        mediaSourceId: mediaSourceId,
                    )
                },
            )
            let posterData = await ChapterArtworkLoader.imageData(from: posterURL)

            // A rebuild or episode change may have swapped the session
            // mid-fetch; stale artwork must not reach the new stream
            guard !Task.isCancelled, let self, self.sessionEpoch == epoch else { return }
            self.engine.applyEnrichedMetadata(chapterArtwork: chapterArtwork, posterData: posterData)
        }
    }

    /// - Parameter afterEngineHandOff: the session has just been handed to
    ///   the default engine, so there is no player holding a frame
    private func rebuildStream(afterEngineHandOff: Bool = false) async {
        await runLoad { generation in
            await self.performRebuild(generation: generation, afterEngineHandOff: afterEngineHandOff)
        }
    }

    /// Rebuild the stream for the current selection, preserving position.
    ///
    /// There is no `engine.isLoaded` guard here anymore: `applySelection` is
    /// what decides a rebuild is the right shape, and it decides that in the
    /// same synchronous run of the main actor that supersedes the build in
    /// flight. A guard here would only be re-reading state nothing could have
    /// changed — and it is exactly the guard that used to swallow selections
    /// made during the initial load (#212).
    private func performRebuild(generation: Int, afterEngineHandOff: Bool = false) async {
        guard !hasStopped else { return }

        // Where the viewer actually is. `currentPositionTicks()` reads zero
        // for two very different things — a playhead genuinely at the start
        // of the item, and no playhead at all (a selection landing during the
        // resume seek, before the engine has one) — and only the second
        // should fall back to this session's anchor. A viewer sitting at 0:00
        // who switches a track must not be thrown forward, so ask
        // `currentTimeSeconds` directly rather than reading the collapsed
        // zero as "not started".
        let positionTicks = engine.currentTimeSeconds == nil
            ? sessionResumeTicks
            : currentPositionTicks()

        // The old session gets no stopped report (the new one sends a fresh
        // start), so explicitly release its server-side transcode rather
        // than leaving an orphaned ffmpeg until the idle timeout
        await releaseAdoptedSession()

        progressTask?.cancel()
        disarmSessionEvents()
        metadataArtworkTask?.cancel()
        metadataArtworkTask = nil
        // The replaced player item drops its proposal; `beginPlayback` below
        // re-runs the prefetch and re-attaches one to the new item (#186).
        upNextProposalTask?.cancel()
        upNextProposalTask = nil

        // Suspend, don't tear down: the player stays assigned so the hosting
        // view keeps its last frame while the replacement builds. Dropping it
        // here unmounted the player view, and on visionOS that strands the
        // app behind AVKit's fullscreen window (#183).
        engine.suspendForRebuild()

        // After a hand-off the outgoing engine's player is gone, so this is
        // a cold start to look at: a spinner, not a held frame.
        state = afterEngineHandOff ? .loading : .rebuilding

        do {
            let session = try await client.getPlaybackInfo(
                itemId: item.id,
                mediaSourceId: preferredMediaSourceId,
                startTimeTicks: positionTicks > 0 ? positionTicks : nil,
                audioStreamIndex: selectedAudioStreamIndex,
                subtitleStreamIndex: serverSubtitleStreamIndex,
                capabilities: engine.capabilities,
            )
            guard isCurrentLoad(generation) else {
                await releaseSupersededSession(session)
                return
            }

            guard let source = chosenMediaSource(in: session) else {
                state = .failed(APIError.noPlayableMediaSources.localizedDescription)
                return
            }

            playSessionId = session.playSessionId
            mediaSource = source
            if afterEngineHandOff {
                // The failed build may have skipped the seed because its
                // engine drew subtitles itself. The default engine does not.
                seedBurnInDefault(from: source)
            }

            // Read once, before `playMethod` moves: the stream request, the
            // burn-in flag and the delivery must all name the subtitle the
            // server was actually asked for.
            let serverSubtitle = serverSubtitleStreamIndex
            let resolution = try client.resolveStream(
                for: source,
                parameters: StreamParameters(
                    itemId: item.id,
                    mediaSourceId: source.id,
                    playSessionId: playSessionId,
                    audioStreamIndex: selectedAudioStreamIndex,
                    subtitleStreamIndex: serverSubtitle,
                ),
                capabilities: engine.capabilities,
            )
            playMethod = resolution.playMethod
            dropSubtitleWithheldFromServer(serverSubtitle)
            sessionUsesBurnIn = source.subtitleRequiresBurnIn(at: serverSubtitle)
            logResolution(resolution, source: source, context: afterEngineHandOff ? "hand-off" : "rebuild")

            await beginPlayback(
                resolution: resolution,
                serverSubtitleStreamIndex: serverSubtitle,
                resumeTicks: positionTicks,
                generation: generation,
            )
        } catch {
            guard isCurrentLoad(generation) else { return }
            state = .failed(error.localizedDescription)
        }
    }

    /// Reset every per-session event gate and cancel the watchdog. Runs
    /// immediately before the engine leaves the session behind — a full
    /// teardown on stop, a suspend on rebuild.
    private func disarmSessionEvents() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        deliveryFailureEventsArmed = false
        steadyStateEventsArmed = false
        mediaSelectionReconcileArmed = false
        noteShownFrame()
        playStartTicks = nil
        // The heartbeat that feeds the monitor stops with the session, and
        // a rebuild against a dead server produces the real error screen
        // from its own `getPlaybackInfo` — the banner has nothing to add
        outageMonitor.reset()
        outage = nil
        lastReportedPositionTicks = 0
    }

    // MARK: - Engine Events

    private func handleEngineEvent(_ event: PlayerEngineEvent) {
        // Before anything else, and for dropped events too: a seek's first
        // event arrives while the mirror still holds where playback was.
        noteShownFrame()
        // The gate is read once and then both logged and applied, so the
        // console line can never disagree with what actually happened.
        let isOpen = gateIsOpen(for: event)
        Self.logger.info("""
        [engine] \(Self.description(of: event), privacy: .public) \
        \(isOpen ? "handled" : "DROPPED (gate closed)", privacy: .public)
        """)
        guard isOpen else { return }

        switch event {
        case .transportStatusChanged:
            Task { @MainActor [weak self] in
                await self?.reportProgress()
            }

        case .playedToEnd:
            Task { @MainActor [weak self] in
                await self?.handlePlaybackEnded()
            }

        case .mediaSelectionChanged:
            Task { @MainActor [weak self] in
                await self?.applySystemMenuSubtitlePick()
                await self?.reconcileMediaSelection()
            }

        case .mediaSelectionOptionsLoaded:
            mediaSelectionReconcileArmed = true
            // Only a pick the viewer made is re-applied. Before one, the
            // engine keeps the file's own default, which a nil here would
            // switch off (forced subtitles included).
            if hasExplicitSubtitleSelection, showsSubtitleInPlace {
                applyInPlaceSubtitle()
            }

        case .dismissRequested:
            // The same exit `cancelAutoplay` takes: `.finished` dismisses the
            // container, whose `onDisappear` stops the session and reports
            // the final position. Deferred like its siblings, off whatever
            // view update the engine's surface sent it from.
            Task { @MainActor [weak self] in
                guard let self, !hasStopped else { return }
                state = .finished
            }

        case let .deliveryFailed(reason, cause):
            // Deferred onto a fresh main-actor turn like every sibling case.
            // AVKit can fire this synchronously from inside a SwiftUI update
            // pass (e.g. while `updateUIViewController` is reconciling the
            // player), and mutating `state` there is "publishing changes from
            // within view updates" — undefined behaviour that lands right on
            // top of the failure teardown. Hopping off the current call stack
            // makes the `.failed` transition happen in its own well-defined
            // pass.
            Task { @MainActor [weak self] in
                guard let self else { return }
                failDelivery(message: Self.deliveryFailureMessage(reason: reason), cause: cause)
            }
        }
    }

    /// Whether this event class is open for business yet.
    ///
    /// Each gate reproduces the timing at which the pre-seam view model
    /// attached the corresponding observer, so no event acts earlier than it
    /// used to (#85). A closed gate drops the event outright — it is not
    /// queued — which is why `handleEngineEvent` logs the verdict.
    private func gateIsOpen(for event: PlayerEngineEvent) -> Bool {
        switch event {
        case .transportStatusChanged, .playedToEnd, .mediaSelectionChanged:
            steadyStateEventsArmed
        case .mediaSelectionOptionsLoaded:
            // Ungated: this only arms reconciliation, and it has to land
            // whenever the engine finishes loading its selection groups —
            // which on a fast stream can precede the start report.
            true
        case .dismissRequested:
            // Ungated: the viewer can leave at any moment, loading included.
            true
        case .deliveryFailed:
            deliveryFailureEventsArmed
        }
    }

    /// Console name for one engine event. The delivery-failure case carries
    /// the engine's own cause, so a device log names the signal that fired
    /// (item status vs. failed-to-play-to-end) rather than just the class.
    private static func description(of event: PlayerEngineEvent) -> String {
        switch event {
        case .transportStatusChanged: "transportStatusChanged"
        case .playedToEnd: "playedToEnd"
        case .mediaSelectionChanged: "mediaSelectionChanged"
        case .mediaSelectionOptionsLoaded: "mediaSelectionOptionsLoaded"
        case .dismissRequested: "dismissRequested"
        case let .deliveryFailed(_, cause): "deliveryFailed(\(cause))"
        }
    }

    // MARK: - Native-Picker Reconciliation

    /// What a reconcile pass should do with one track type's stored index
    enum ReconcileDecision: Equatable {
        case noChange
        case update(Int?)
        /// A selection exists but no stream can be confidently matched;
        /// state is left untouched and the miss is logged
        case unmatched
    }

    /// Adopt a native-picker track change into view-model state.
    ///
    /// AVKit's transport-bar pickers flip renditions directly on the player
    /// item, bypassing `selectAudioStream`/`selectSubtitleStream` — without
    /// this, the app's menu checkmarks and playback reporting go stale
    /// (#89). Reconciliation is write-only: it never selects and never
    /// rebuilds, so the app's own programmatic selection echoes back here,
    /// finds state already matching, and stops — no feedback cycle is
    /// possible by construction.
    private func reconcileMediaSelection() async {
        guard mediaSelectionReconcileArmed, engine.isLoaded else { return }
        var changed = false

        if !engine.legibleOptions.isEmpty {
            let position = engine.selectedLegiblePosition
            let decision = Self.subtitleReconcileDecision(
                selectedPosition: position,
                currentIndex: selectedSubtitleStreamIndex,
                sessionUsesBurnIn: sessionUsesBurnIn,
                streams: mediaSource?.subtitleStreams ?? [],
                options: engine.legibleOptions,
            )
            switch decision {
            case let .update(index):
                selectedSubtitleStreamIndex = index
                changed = true
                Self.logger.info("""
                [subtitle] reconciled native selection → \
                \(index.map(String.init) ?? "off", privacy: .public)
                """)
            case .unmatched:
                // Both refusal modes — several streams claiming the position,
                // and none claiming it — print identically without the inputs,
                // so the warning could not be acted on. Name what was compared.
                let optionSummary = engine.legibleOptions
                    .map { "\($0.position):\"\($0.displayName)\"" }
                    .joined(separator: ", ")
                let streamSummary = (mediaSource?.subtitleStreams ?? [])
                    .map { "\($0.index):\"\($0.displayTitle ?? "?")\"" }
                    .joined(separator: ", ")
                Self.logger.warning("""
                [subtitle] native selection at position \
                \(position.map(String.init) ?? "nil", privacy: .public) \
                matches no stream — menu and reporting may be stale \
                (options: [\(optionSummary, privacy: .public)] \
                streams: [\(streamSummary, privacy: .public)])
                """)
            case .noChange:
                break
            }
        }

        // A lone audible option is a muxed transcode rendition: the native
        // picker has nothing to offer, and its metadata (displayName
        // "Unknown", no language) matches no Jellyfin stream — reconciling
        // it would warn on every notification for a switch nobody can make
        if engine.audibleOptions.count > 1 {
            let option = engine.selectedAudiblePosition
                .flatMap { position in engine.audibleOptions.first { $0.position == position } }
            let decision = Self.audioReconcileDecision(
                selectedOption: option,
                currentIndex: selectedAudioStreamIndex,
                streams: mediaSource?.audioStreams ?? [],
                options: engine.audibleOptions,
            )
            switch decision {
            case let .update(index):
                // Direct write: reconcile must never route through
                // `selectAudioStream`, which would rebuild the stream the
                // native picker just switched in place
                selectedAudioStreamIndex = index
                changed = true
                Self.logger.info("""
                [audio] reconciled native selection → \
                \(index.map(String.init) ?? "default", privacy: .public)
                """)
            case .unmatched:
                Self.logger.warning("""
                [audio] native selection \
                "\(option?.displayName ?? "?", privacy: .public)" matches no \
                stream — menu and reporting may be stale
                """)
            case .noChange:
                break
            }
        }

        // One heartbeat so the server's session view follows the switch
        if changed {
            await reportProgress()
        }
    }

    /// Decide how a legible-selection change maps onto the stored subtitle
    /// index. Pure so the matrix is unit-testable without a player.
    static func subtitleReconcileDecision(
        selectedPosition: Int?,
        currentIndex: Int?,
        sessionUsesBurnIn: Bool,
        streams: [MediaStreamInfo],
        options: [LegibleOption],
    ) -> ReconcileDecision {
        // Burn-in renders inside the video; the legible selection carries
        // no user intent there
        guard !sessionUsesBurnIn else { return .noChange }

        guard let selectedPosition else {
            return currentIndex == nil ? .noChange : .update(nil)
        }

        // If the stored stream already explains the rendition on screen,
        // stop — the common echo of the app's own apply, and the safe
        // answer when the reverse match below would be ambiguous
        if let currentIndex,
           let current = streams.first(where: { $0.index == currentIndex }),
           SubtitleOptionMatcher.match(current, in: options) == selectedPosition
        {
            return .noChange
        }

        guard let index = SubtitleOptionMatcher.streamIndex(
            forSelectedPosition: selectedPosition,
            streams: streams,
            options: options,
        ) else { return .unmatched }
        return index == currentIndex ? .noChange : .update(index)
    }

    /// Decide how an audible-selection change maps onto the stored audio
    /// index. Pure so the matrix is unit-testable without a player.
    static func audioReconcileDecision(
        selectedOption: AudibleOption?,
        currentIndex: Int?,
        streams: [MediaStreamInfo],
        options: [AudibleOption],
    ) -> ReconcileDecision {
        // Audio is never legitimately deselected; a nil here is a loading
        // transient, not intent
        guard let selectedOption else { return .noChange }

        guard let index = AudioOptionMatcher.streamIndex(
            forSelectedOption: selectedOption,
            streams: streams,
            options: options,
        ) else { return .unmatched }
        return index == currentIndex ? .noChange : .update(index)
    }

    /// One line per stream resolution so a play session's delivery decisions
    /// can be read back from the console (filter the Xcode console or
    /// `log stream` on the "Playback" category).
    ///
    /// `serverSubtitle` is the server's own pick for this source, which it
    /// makes from per-item state any client can write — so a track chosen on
    /// Jellyfin web shows up here even though this app never asked for it
    /// (#218). When it differs from `subtitle`, the delivery decision above
    /// was not the app's alone.
    private func logResolution(_ resolution: StreamResolution, source: MediaSource, context: String) {
        Self.logger.info("""
        [\(context, privacy: .public)] "\(self.item.name, privacy: .public)" → \
        \(String(describing: resolution.playMethod), privacy: .public) \
        (container=\(source.container ?? "?", privacy: .public) \
        directPlay=\(source.supportsDirectPlay) directStream=\(source.supportsDirectStream) \
        audio=\(self.selectedAudioStreamIndex.map(String.init) ?? "default", privacy: .public) \
        subtitle=\(self.selectedSubtitleStreamIndex.map(String.init) ?? "off", privacy: .public) \
        serverSubtitle=\(source.defaultSubtitleStreamIndex.map(String.init) ?? "none", privacy: .public)) \
        url=\(PlaybackLog.url(resolution.url), privacy: .public)
        """)
    }

    private func startProgressReporting() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.progressInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.reportProgress()
            }
        }
    }

    // MARK: - Delivery Failures

    /// How long the app waits for evidence of delivery before it looks again.
    ///
    /// This deadline is the app's only defence against an indefinite hang
    /// (#151): AVFoundation has no "the video never arrived" callback, so a
    /// stream that simply never produces bytes leaves the player sitting
    /// there forever.
    ///
    /// It is an *interval*, not a budget. The watchdog re-arms it for as long
    /// as the buffer keeps growing, so a slow start is bounded by how long the
    /// media takes to arrive rather than by this number. What the value sets
    /// is how coarsely delivery is sampled: how long a genuinely dead stream
    /// sits before the viewer is told, and how long a link slow enough to move
    /// less than a rounding error in one interval has to prove itself.
    ///
    /// **30s was chosen by reasoning, not measured.** Cold transcode starts
    /// are commonly in the 10–20s range. Nothing in this repo can measure it —
    /// playback behaviour is invisible to every test suite here (see
    /// CLAUDE.md) — so if it ever needs revisiting, bisect it against a real
    /// Apple TV and the local Jellyfin server. Note the failure mode that
    /// motivated the re-arming loop: at a fixed 30s, a file that direct-played
    /// fine on a healthy network raised an error screen under tvOS's network
    /// conditioner, because the playhead was the only progress signal and it
    /// does not move while the buffer fills.
    static let firstFrameTimeout: Duration = .seconds(30)

    /// What an elapsed first-frame deadline means for the current session
    enum FirstFrameVerdict: Equatable {
        /// Frames are flowing, or the viewer paused before they could arrive.
        /// Neither is a delivery failure, so the session is left alone and the
        /// deadline retires.
        case noFailure
        /// Nothing has played yet, but media is still arriving — a link too
        /// narrow for the stream, not a server that stopped answering. Give it
        /// another deadline rather than an error screen.
        case keepWaiting
        /// Nothing arrived and nothing is on its way; show this message.
        case failed(String)
    }

    /// Decide whether an elapsed first-frame deadline is a delivery failure.
    ///
    /// Pure so the matrix is unit-testable without an engine — no suite in
    /// this repo can drive a real one.
    ///
    /// - Parameters:
    ///   - transportStatus: the engine's transport state at the deadline
    ///   - positionAdvanced: whether the playhead moved past where the
    ///     watchdog was armed (i.e. after any resume seek had landed)
    ///   - errorDescription: the engine's error, non-nil only once playback
    ///     has failed outright
    ///   - progress: buffered duration and bytes transferred, sampled now
    ///   - previousProgress: the same pair at the previous deadline, or nil
    ///     at the first — where there is nothing yet to compare against
    static func firstFrameVerdict(
        transportStatus: PlaybackTransportStatus,
        positionAdvanced: Bool,
        errorDescription: String?,
        progress: DeliveryProgress,
        previousProgress: DeliveryProgress?,
    ) -> FirstFrameVerdict {
        // An error is only published once playback has failed outright, and
        // no amount of further waiting recovers from that. Checked first
        // because a failed item drops the rate to zero, which would otherwise
        // look identical to the viewer having paused.
        if let errorDescription {
            return .failed(deliveryFailureMessage(reason: errorDescription))
        }
        // The playhead moving is the closest thing to a rendered-frame signal
        // AVFoundation offers without a render callback
        if positionAdvanced {
            return .noFailure
        }

        switch transportStatus {
        case .playing:
            // Frames are flowing; the clock just has not crossed a whole tick
            return .noFailure
        case .paused:
            // The viewer stopped waiting themselves. Failing here would
            // replace a deliberate pause with an error screen, so a session
            // paused before its first frame is left alone — a genuine failure
            // on resume still reaches the app via the engine's failure
            // events.
            return .noFailure
        case .waitingToPlay:
            // A rate was requested and nothing has played. Whether that is a
            // failure depends on whether media is still arriving.
            //
            // Advancing progress means the link is merely too narrow for the
            // stream — a conditioned link, a distant server, a bitrate the
            // connection cannot carry. That is slow, not broken, and it
            // produced this classifier's first false positives: a file that
            // direct-played fine on a healthy network raised an error screen
            // under a throttled one, because the playhead was the only
            // progress signal and it does not move while media buffers.
            //
            // The first deadline has nothing to compare against, so it can
            // conclude nothing: a session that has delivered zero bytes may
            // be a dead server, or a server still starting an encoder. #168
            // made the second case reachable — a quality cap turns a session
            // the server would have stream-copied into a full re-encode, and
            // a 44 Mbps 1080p source capped to 1.6 Mbps took longer than one
            // deadline to produce its first segment on a real Apple TV. It
            // failed with `bytes=0` against a synthetic zero, then played on
            // the retry with the encoder warm. Costing a genuinely dead
            // server one more deadline buys that session the second sample
            // this comparison has always needed.
            guard let previousProgress else { return .keepWaiting }

            // Progress that has not moved since the last deadline is the
            // failure this whole mechanism exists for: a rate was requested,
            // the deadline is up, and nothing at all is arriving.
            return progress.advanced(since: previousProgress)
                ? .keepWaiting
                : .failed(firstFrameTimeoutMessage)
        }
    }

    /// Message for a failure the engine reported, with its own reason
    /// appended when it has one. Deliberately says what the viewer can do,
    /// because the only control on the error screen is Close.
    static func deliveryFailureMessage(reason: String?) -> String {
        let advice = """
        The server stopped delivering this video. It may have run out of \
        resources, or the connection may have dropped. Try playing it again.
        """
        guard let reason, !reason.isEmpty else { return advice }
        return "\(advice)\n\n\(reason)"
    }

    /// Message for a deadline that elapsed with nothing delivered at all.
    ///
    /// Names no duration on purpose: the deadline extends itself while the
    /// buffer grows, so by the time this is shown the wait may have been far
    /// longer than `firstFrameTimeout` and any figure here would be a lie.
    static var firstFrameTimeoutMessage: String {
        """
        Playback never started. The server may not be delivering this file, \
        or the connection may be too slow to carry it.
        """
    }

    /// Arm delivery-failure detection for the session that just called
    /// `play()`: open the gate for the engine's `.deliveryFailed` events,
    /// surface any failure that happened before the gate opened, and start
    /// the first-frame deadline.
    private func armDeliveryFailureDetection() {
        deliveryFailureEventsArmed = true
        playStartTicks = currentPositionTicks()
        // The engine's `.initial` status check may have fired into a closed
        // gate (its event hops the main actor, so it can land during the
        // resume seek); reading the error here restores the original
        // attach-time check
        if let reason = engine.currentErrorDescription {
            failDelivery(
                message: Self.deliveryFailureMessage(reason: reason),
                cause: "player item status failed",
            )
            // Handed to the default engine: no first frame to wait for here.
            guard !isHandingOffEngine else { return }
        }
        startFirstFrameWatchdog()
    }

    /// Arm the first-frame deadline for the session that just called `play()`.
    ///
    /// The baseline is the position *after* any resume seek, not the
    /// requested resume tick: seeking with a forward tolerance can land well
    /// past what was asked for, and comparing against the request would read
    /// that jump as playback progress.
    ///
    /// The baseline is the one live read. Each deadline compares the
    /// playhead *mirror* against it, so a watchdog re-armed by a rebuild
    /// never polls the player through the very stall it is measuring
    /// (#188); the mirror fires on the seek, so it holds the same landing
    /// position the baseline read.
    private func startFirstFrameWatchdog() {
        firstFrameWatchdog?.cancel()
        let baseline = playStartTicks ?? currentPositionTicks()
        firstFrameWatchdog = Task { [weak self] in
            // A loop, not a single deadline: as long as media keeps arriving
            // the session earns another one. Delivery is not a failure however
            // slow it is, and the loop ends itself the moment it stops — so a
            // narrow link waits, while a silent server still fails on
            // schedule.
            var previous: DeliveryProgress?
            while true {
                try? await Task.sleep(for: Self.firstFrameTimeout)
                guard !Task.isCancelled, let self else { return }
                let progress = self.engine.deliveryProgress()
                guard self.firstFrameDeadlineElapsed(
                    baseline: baseline,
                    progress: progress,
                    previousProgress: previous,
                ) else { return }
                previous = progress
            }
        }
    }

    /// Apply the verdict for one elapsed deadline. Returns whether the
    /// watchdog should arm another.
    private func firstFrameDeadlineElapsed(
        baseline: Int64,
        progress: DeliveryProgress,
        previousProgress: DeliveryProgress?,
    ) -> Bool {
        guard engine.isLoaded, !hasStopped else { return false }

        // Both measures on every deadline, including the failing one. Which of
        // them moved is the whole diagnosis when this misfires — a run that
        // fails with bytes climbing means something other than delivery is
        // wrong, and a run that fails with both flat is the real thing.
        // `String(format:)`, not os_log's `format: .fixed(precision:)`: that
        // spelling is `OSLogMessage` interpolation and does not exist on
        // `String`, and the compiler rejects it there.
        let previousSample = previousProgress.map {
            String(format: "%.1fs / %lld", $0.bufferedSeconds, $0.bytesTransferred)
        } ?? "no prior sample"
        let sample = String(
            format: "buffered=%.1fs bytes=%lld",
            progress.bufferedSeconds,
            progress.bytesTransferred,
        ) + " (was \(previousSample))"

        switch Self.firstFrameVerdict(
            transportStatus: engine.transportStatus,
            positionAdvanced: Self.ticks(fromPlayhead: engine.observedPlayheadSeconds) > baseline,
            errorDescription: engine.currentErrorDescription,
            progress: progress,
            previousProgress: previousProgress,
        ) {
        case .noFailure:
            Self.logger.debug("[delivery] deadline passed with playback under way — \(sample, privacy: .public)")
            return false
        case .keepWaiting:
            Self.logger.debug("[delivery] deadline extended, media still arriving — \(sample, privacy: .public)")
            return true
        case let .failed(message):
            Self.logger.error("[delivery] deadline elapsed with nothing arriving — \(sample, privacy: .public)")
            failDelivery(message: message, cause: "first-frame timeout")
            return false
        }
    }

    /// Move a live session to `.failed`.
    ///
    /// Guarded on state and stop so a late signal — from a session that
    /// already ended — cannot throw an error screen over a healthy player;
    /// stale engine callbacks from a replaced stream never get this far
    /// (the engine drops them by generation).
    ///
    /// The engine is paused rather than torn down here. Full teardown (the
    /// stopped report and `stopEncoding`) belongs to `stop()`, which
    /// `PlaybackContainerView.onDisappear` always runs when the viewer
    /// presses Close — the only exit from the error screen. Keeping the
    /// session addressable until then also keeps it diagnosable.
    private func failDelivery(message: String, cause: String) {
        guard !hasStopped, engine.isLoaded else { return }
        switch state {
        case .playing, .loading, .rebuilding: break
        case .idle, .failed, .finished: return
        }

        Self.logger.error("""
        [delivery] FAILED (\(cause, privacy: .public)) \
        "\(self.item.name, privacy: .public)" \
        method=\(String(describing: self.playMethod), privacy: .public)
        """)

        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil

        // A registered engine that refuses a title, or fails before its
        // first frame, gives the session to the default engine, and the
        // server takes over what it could not play. Once this player has
        // shown a frame the failure stands: swapping the player under a
        // mounted view is what strands visionOS (#183), and Try Again is on
        // the screen.
        noteShownFrame()
        if !hasShownFrame, engine.handOffToDefaultEngine() {
            Self.logger.notice("[delivery] no first frame (\(cause, privacy: .public)); starting over on the default engine")
            isHandingOffEngine = true
            state = .loading
            Task { await self.rebuildStream(afterEngineHandOff: true) }
            return
        }

        engine.pause()
        state = .failed(message)
    }

    /// Latch `hasShownFrame` once the playhead has moved since the current
    /// build called `play()`: the same first-frame signal the watchdog
    /// reads. Called wherever the session layer already looks at the engine,
    /// so the latch is set close to the frame and long before a failure.
    private func noteShownFrame() {
        guard !hasShownFrame, let playStartTicks,
              Self.ticks(fromPlayhead: engine.observedPlayheadSeconds) > playStartTicks
        else { return }
        hasShownFrame = true
    }

    func handlePlaybackEnded() async {
        #if os(tvOS)
            // Post-roll autoplay: the next episode was prefetched during
            // playback (`startUpNextPrefetch`) and is still queued unless the
            // viewer declined it on the pre-roll card (`declineUpNext` clears
            // it). So a queued episode at end-of-item means "let it roll" —
            // autoplay it, exactly as before #186; a cleared queue (declined,
            // a finale, or a movie) ends the session. The AVKit card is a
            // pre-roll convenience on top of this, not the autoplay mechanism —
            // autoplay happens even if the card is never shown (#186).
            if nextEpisode != nil {
                await playNextEpisodeNow()
            } else {
                await stop()
                state = .finished
            }
        #else
            // visionOS keeps the post-roll SwiftUI overlay pending #182: the
            // next episode is resolved here, at end-of-item, and the overlay's
            // own countdown drives autoplay.
            if item.type == .episode,
               let next = try? await client.getNextEpisode(after: item)
            {
                nextEpisode = next
            } else {
                await stop()
                state = .finished
            }
        #endif
    }

    private func reportProgress() async {
        guard engine.isLoaded, !hasStopped else { return }
        noteShownFrame()

        let positionTicks = reportedPositionTicks()
        lastReportedPositionTicks = positionTicks
        // Tracked locally regardless of whether the report lands — the
        // viewer's position is a fact about the viewer, not the network
        userState.recordPosition(itemID: item.id, ticks: positionTicks)
        let generation = loadGeneration
        let outcome: ServerOutageMonitor.ReportOutcome
        do {
            try await client.reportPlaybackProgress(
                itemId: item.id,
                mediaSourceId: mediaSource?.id,
                playSessionId: playSessionId,
                positionTicks: positionTicks,
                playMethod: playMethod,
                isPaused: engine.transportStatus == .paused,
                audioStreamIndex: selectedAudioStreamIndex,
                subtitleStreamIndex: selectedSubtitleStreamIndex,
            )
            // Success at debug level — one line every heartbeat is only
            // interesting when actively diagnosing
            Self.logger.debug("[report] progress ok \"\(self.item.name, privacy: .public)\" pos=\(positionTicks)")
            outcome = .ok
        } catch {
            Self.logger.error("[report] progress FAILED \"\(self.item.name, privacy: .public)\" pos=\(positionTicks): \(PlaybackLog.error(error), privacy: .public)")
            outcome = .failed(error)
        }
        // Under a frozen server the request only comes back when the
        // transport times out, and by then a rebuild or a stop may have
        // moved the session on; a sample of the old session says nothing
        // about the new one
        guard isCurrentLoad(generation) else { return }
        recordReportOutcome(outcome)
    }

    /// Fold one report attempt into the outage monitor and publish the
    /// verdict when it changes. One log line per transition — the lines a
    /// device run is read for — and none per heartbeat.
    private func recordReportOutcome(_ outcome: ServerOutageMonitor.ReportOutcome) {
        let failuresBefore = outageMonitor.consecutiveFailures
        let playhead = engine.observedPlayheadSeconds
        let verdict = outageMonitor.record(
            outcome,
            playhead: playhead,
            transportStatus: engine.transportStatus,
        )
        guard verdict != outage else { return }
        outage = verdict

        let playheadDescription = playhead.map { String(format: "%.1fs", $0) } ?? "none"
        switch verdict {
        case .none:
            Self.logger.info("[stall] recovered after \(failuresBefore) failed reports; playhead \(playheadDescription, privacy: .public)")
        case .stalled:
            // Distinct from the reconnecting line: the server is answering,
            // so a device run reading these can tell "no server" from
            // "server fine, player parked" without correlating timestamps.
            Self.logger.warning("[stall] server answering again but playhead still frozen at \(playheadDescription, privacy: .public)")
        case let .some(verdict):
            Self.logger.warning("""
            [stall] reconnecting (\(String(describing: verdict), privacy: .public)) \
            after \(self.outageMonitor.consecutiveFailures) failed reports; \
            playhead frozen at \(playheadDescription, privacy: .public)
            """)
        }
    }

    /// The position a heartbeat reports: the engine's playhead mirror,
    /// so the one read that runs periodically through a stall never blocks
    /// on the media pipeline it is measuring (#188). Before the mirror has
    /// its first tick the heartbeat repeats what it last reported — zero
    /// on a fresh session — rather than reach for the live read: this is
    /// the periodic path, and it must never take the blocking call.
    private func reportedPositionTicks() -> Int64 {
        guard let seconds = engine.observedPlayheadSeconds else { return lastReportedPositionTicks }
        return Self.ticks(fromPlayhead: seconds)
    }

    /// The exact playhead, read live — for the one-off reads that must
    /// not be a second stale: a stop's final position, a rebuild's anchor,
    /// the first-frame watchdog's baseline.
    private func currentPositionTicks() -> Int64 {
        Self.ticks(fromPlayhead: engine.currentTimeSeconds)
    }

    private static func ticks(fromPlayhead seconds: Double?) -> Int64 {
        guard let seconds, seconds.isFinite, seconds > 0 else { return 0 }
        return PlaybackTicks.ticks(fromSeconds: seconds)
    }
}
