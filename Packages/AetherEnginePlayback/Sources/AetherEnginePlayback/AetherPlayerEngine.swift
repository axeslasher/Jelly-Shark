import AetherEngine
import AVFoundation
import AVKit
import Combine
import Features
import Foundation
import JellyfinKit
import OSLog
#if os(tvOS)
    import UIKit
#endif

/// Holds the one engine instance the upstream guide asks for ("one engine
/// per app"), created on first `load` so a session on the default engine
/// never pays for it.
@MainActor
enum AetherEngineHost {
    private static var instance: AetherEngine?

    static func shared() throws -> AetherEngine {
        if let instance {
            return instance
        }
        let engine = try AetherEngine()
        instance = engine
        return engine
    }
}

/// AetherEngine behind the `PlayerEngine` seam: the experimental engine a
/// Settings switch picks (#389). It direct plays files AVFoundation cannot,
/// MKV first among them, and still hands AVKit an `AVPlayer`.
///
/// The session layer's obligations this adapter meets on purpose, each one
/// found on device in the #60 spike (`docs/spikes/60.md`):
/// - A `play()` that lands mid-load is replayed when the load returns (E3).
/// - A resume seek issued with `load` rides in as the start position (E10).
/// - Up Next is re-attached whenever the engine publishes a new item, since an
///   audio switch is a reload (E11).
/// - A still view is bound on tvOS so an audio switch holds its picture (E14).
///
/// Not supported: the engine's software route, which draws into a surface of
/// its own and publishes no `AVPlayer`. Only hardware-decoded codecs are
/// declared, so the server keeps every other source. A session that lands
/// there anyway reports a failure, and the session layer hands a title that
/// has shown no frame to the default engine.
@MainActor
@Observable
public final class AetherPlayerEngine: PlayerEngine, PlayerEngineHosting {
    private static let logger = Logger(subsystem: "com.justinlascelle.jellyshark", category: "Playback")

    nonisolated static let capabilities = AetherCapabilities.current

    public nonisolated let streamingBitrateCap: Int?

    public nonisolated var capabilities: PlaybackCapabilities {
        Self.capabilities.cappedStreamingBitrate(to: streamingBitrateCap)
    }

    /// Mirrors the engine's `currentAVPlayer`. Observed, so the container
    /// mounts the player once the first load publishes one.
    private var player: AVPlayer?

    public var renderRoute: PlayerRenderRoute? {
        player.map { .avPlayer($0) }
    }

    /// The transport the session layer last asked for. The view model calls
    /// `play()` right after `load`, as AVPlayer allows. The spike's engine
    /// dropped a `play()` that landed mid-load (E3); 7.78.0 holds it
    /// (AE#1117), and the replay once the load returns is kept as a backstop.
    @ObservationIgnored private var wantsPlayback = false

    @ObservationIgnored private var pendingUpNextProposal: UpNextProposal?

    /// The resume point the session layer asked for while a load was still
    /// starting, and the start position that load actually used.
    @ObservationIgnored private var pendingResumeSeconds: Double?
    @ObservationIgnored private var appliedStartSeconds: Double?

    @ObservationIgnored public var onEvent: ((PlayerEngineEvent) -> Void)?

    @ObservationIgnored private var engine: AetherEngine?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    /// Stale-callback fence, as in the default engine.
    @ObservationIgnored private var generation = 0

    @ObservationIgnored private var sessionRequested = false
    @ObservationIgnored private var lastTransportStatus: PlaybackTransportStatus?

    /// What the player's title view, Info tab and Chapters panel show. The
    /// engine's item carries none of Jellyfin's data, so it is put there.
    @ObservationIgnored private var sessionMetadata: PlayerSessionMetadata?
    @ObservationIgnored private var chapterArtwork: [Int: Data] = [:]
    @ObservationIgnored private weak var chaptersItem: AVPlayerItem?

    /// The access token the engine's log has been told never to print.
    @ObservationIgnored private var protectedCredential: String?
    @ObservationIgnored private var failureDescription: String?
    @ObservationIgnored private var hasReportedEnd = false

    /// Counts published changes from the engine. Stands in for a byte
    /// counter in `deliveryProgress`: the engine exposes none, and the
    /// first-frame watchdog only needs "something is still moving".
    @ObservationIgnored private var activityTicks: Int64 = 0

    @ObservationIgnored public private(set) var observedPlayheadSeconds: Double?

    public private(set) var audibleOptions: [AudibleOption] = []

    /// AVKit's menu carries the subtitle tracks here, through the engine's
    /// renditions. The adapter never touches AVKit's legible group itself, but
    /// the engine clears it (`select(nil)`) on some Off paths, which is the
    /// #91 latch: listed as a known limit in docs/experimental.
    public let legibleOptions: [LegibleOption] = []

    /// For each entry in AVKit's subtitle menu, the embedded subtitle
    /// position it stands for. Empty when the engine serves no renditions
    /// for this session, or when the menu did not match what was expected.
    public private(set) var systemMenuSubtitlePositions: [Int] = []
    @ObservationIgnored public private(set) var systemMenuSubtitlePick: SystemSubtitlePick = .none

    /// True while AVKit is drawing the active subtitle, so the app's overlay
    /// leaves text cues alone and no line is drawn twice (E22).
    @ObservationIgnored private var avKitDrawsActiveSubtitle = false

    /// The subtitle the session layer last asked for and got.
    @ObservationIgnored private var activeSubtitle: InPlaceSubtitle?

    /// A subtitle asked for before AVKit's menu had been mapped for the
    /// current item, applied again once it has. Until then nobody knows
    /// whether AVKit lists the track.
    @ObservationIgnored private var subtitleAwaitingMenu: InPlaceSubtitle?
    @ObservationIgnored private var isSystemMenuResolved = false

    /// The engine's track for each server subtitle file already handed to
    /// it this load, so a file is registered, and fetched, once.
    @ObservationIgnored private var serverFileTracks: [URL: Int] = [:]

    /// The menu entry the engine was last told to tick (AE#1052's marker).
    @ObservationIgnored private var markerPosition: Int? {
        didSet {
            markerSeenSelected = false
        }
    }

    /// Whether AVKit's selection has been seen sitting on `markerPosition`
    /// since it was set. Before that, an empty selection is the engine's own
    /// clear while it prepares the track, not the viewer's Off (E22).
    @ObservationIgnored private var markerSeenSelected = false

    /// Whether an empty selection is the viewer's Off rather than the
    /// engine's own clear while it prepares a track (AE#1141).
    private var emptySelectionMeansOff: Bool {
        engine?.nativeSubtitleSelectionState.emptySelectionMeansOff ?? true
    }

    @ObservationIgnored private weak var observedItem: AVPlayerItem?
    @ObservationIgnored private var legibleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var legibleObserver: (any NSObjectProtocol)?

    #if os(tvOS)
        @ObservationIgnored private weak var stillView: AetherStillView?
        @ObservationIgnored private weak var subtitleOverlay: AetherSubtitleOverlayView?
    #endif

    public init(streamingBitrateCap: Int? = nil) {
        self.streamingBitrateCap = streamingBitrateCap
    }

    // MARK: - Lifecycle

    public func load(url: URL, metadata: PlayerSessionMetadata, loadsLegibleOptions _: Bool) {
        generation += 1
        let generation = generation
        loadTask?.cancel()
        sessionRequested = true
        failureDescription = nil
        hasReportedEnd = false
        observedPlayheadSeconds = nil
        // The session layer calls `play()` after every load, rebuilds
        // included, so a request from the previous load must not start this
        // one before its resume seek lands.
        wantsPlayback = false

        let engine: AetherEngine
        do {
            engine = try AetherEngineHost.shared()
        } catch {
            fail(AetherFailure(kind: nil), detail: error.localizedDescription)
            return
        }
        if self.engine == nil {
            self.engine = engine
            // The app plays no audio of its own, so let the engine release
            // the session on a final stop, as its tvOS host setup advises.
            engine.deactivatesAudioSessionOnStop = true
            // No subtitle offset control in this app. Without this the
            // engine reads the file a second time to keep cues ready for
            // one: on a 20 GB title that reader pulled 765 MB in 30 s (E17).
            engine.maximumSubtitleOffsetSeconds = 0
            subscribe(to: engine)
        }

        protectCredential(in: url)
        sessionMetadata = metadata
        chapterArtwork = [:]
        chaptersItem = nil
        // Staged before the item exists; the engine replays it onto every
        // item it builds, an audio switch's included.
        engine.setExternalMetadata(metadata.externalMetadata())

        Self.logger.info("[aether] load \(AetherEngine.version, privacy: .public) gen=\(generation)")
        pendingResumeSeconds = nil
        appliedStartSeconds = nil
        resetSubtitles()
        let options = loadOptions()
        loadTask = Task { [weak self] in
            do {
                // Let the view model's `seekForResume`, issued right after
                // `load`, register first: the engine rejects a seek before
                // its own load has begun (E10), so a resume point has to
                // ride in as the load's start position.
                await Task.yield()
                let start = self?.pendingResumeSeconds
                self?.appliedStartSeconds = start
                try await engine.load(url: url, startPosition: start, options: options)
                guard let self, self.generation == generation else { return }
                Self.logger.info("[aether] loaded route=\(engine.videoRoute.rawValue, privacy: .public) tracks=\(engine.audioTracks.count)")
                guard engine.videoRoute != .software else {
                    fail(.softwareRoute, detail: "the load ended on the software route")
                    return
                }
                onEvent?(.mediaSelectionOptionsLoaded)
                if wantsPlayback {
                    engine.play()
                }
            } catch is CancellationError {
                // A newer load or a stop took over; not a failure.
            } catch {
                guard let self, self.generation == generation else { return }
                // The engine reports a failed load twice, here and through
                // its phase. `fail` keeps whichever arrives first.
                fail(engine.errorInfo, detail: error.localizedDescription)
            }
        }
    }

    private func loadOptions() -> LoadOptions {
        // The view model calls `play()` itself once it has seeked to the
        // resume point, as it does on the default engine.
        var options = LoadOptions(autoplay: false)
        // Every subtitle track becomes an entry in AVKit's own subtitle
        // menu.
        options.prepareNativeSubtitles = true
        // The app has its own fallback, the default engine and the server,
        // so a refused item should fail rather than move to software decode.
        options.escalatesToSoftwarePath = false
        #if os(visionOS)
            // Vision Pro always presents Dolby Vision and HDR, and the
            // engine cannot observe that on visionOS (E21).
            options.panelPresentsDolbyVision = true
            options.panelIsInHDRMode = true
        #else
            let display = AetherDisplayState.current()
            options.matchContentEnabled = display.matchContentEnabled
            options.panelIsInHDRMode = display.panelIsInHDRMode
            Self.logger.info("[aether] display matchContent=\(display.matchContentEnabled) hdrNow=\(display.panelIsInHDRMode)")
        #endif
        return options
    }

    /// Tell the engine's log never to print the access token. The stream
    /// URL carries it, and so does the header on a subtitle file request.
    private func protectCredential(in url: URL) {
        guard let token = Self.credential(in: url), token != protectedCredential else { return }
        if let protectedCredential {
            EngineLog.unregisterSecret(protectedCredential)
        }
        protectedCredential = EngineLog.registerSecret(token) ? token : nil
    }

    static func credential(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name.caseInsensitiveCompare("ApiKey") == .orderedSame }?
            .value
    }

    public func play() {
        wantsPlayback = true
        engine?.play()
    }

    public func pause() {
        wantsPlayback = false
        engine?.pause()
    }

    public func seekForResume(toSeconds seconds: Double) async {
        guard let loadTask else {
            await engine?.seek(to: seconds)
            return
        }
        // Hand the position to the load in flight, wait for it, and seek
        // only if the load had already started without it.
        pendingResumeSeconds = seconds
        let generation = generation
        await loadTask.value
        guard self.generation == generation, appliedStartSeconds != seconds else { return }
        await engine?.seek(to: seconds)
    }

    public func teardown() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        sessionRequested = false
        wantsPlayback = false
        engine?.stop()
        player = nil
        audibleOptions = []
        lastTransportStatus = nil
        sessionMetadata = nil
        chapterArtwork = [:]
        resetSubtitles()
    }

    public func suspendForRebuild() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        engine?.pause()
    }

    // MARK: - State

    public var isLoaded: Bool {
        sessionRequested
    }

    public var currentTimeSeconds: Double? {
        guard sessionRequested, let engine else { return nil }
        return engine.currentTime
    }

    public var transportStatus: PlaybackTransportStatus {
        guard let engine else { return .paused }
        return Self.transportStatus(for: engine.playbackPhase)
    }

    public var currentErrorDescription: String? {
        failureDescription
    }

    public func deliveryProgress() -> DeliveryProgress {
        guard let engine else { return DeliveryProgress() }
        return DeliveryProgress(
            bufferedSeconds: max(0, engine.bufferedPosition - engine.currentTime),
            bytesTransferred: activityTicks,
        )
    }

    // MARK: - Media Selection

    public var selectedAudiblePosition: Int? {
        guard let engine, let active = engine.activeAudioTrackIndex else { return nil }
        return engine.audioTracks.firstIndex { $0.id == active }
    }

    public var selectedLegiblePosition: Int? {
        nil
    }

    /// Not the in-place flip the protocol describes: on this engine an audio
    /// switch is a session-preserving reload, covered on tvOS by the still
    /// view (E14).
    public func selectAudible(position: Int) {
        guard let engine, engine.audioTracks.indices.contains(position) else {
            Self.logger.warning("[aether] selectAudible(\(position)) out of range")
            return
        }
        let track = engine.audioTracks[position]
        Self.logger.info("[aether] selectAudible position=\(position) id=\(track.id) codec=\(track.codec, privacy: .public)")
        engine.selectAudioTrack(index: track.id)
    }

    public var drawsSubtitlesInApp: Bool {
        AetherCapabilities.drawsSubtitlesInApp
    }

    public func selectSubtitleInPlace(_ subtitle: InPlaceSubtitle?) -> Bool {
        // The session layer reads the AVKit pick before calling this, so it is
        // acted on: clear it, or the next audio switch's selection event
        // re-applies a pick the viewer has since replaced.
        systemMenuSubtitlePick = .none
        subtitleAwaitingMenu = nil
        guard let engine else { return false }
        guard let subtitle else {
            activeSubtitle = nil
            turnSubtitlesOff(on: engine)
            Self.logger.info("[aether] subtitle off")
            return true
        }
        let shown = if let position = subtitle.embeddedPosition {
            showEmbedded(position, of: subtitle, on: engine)
        } else {
            showServerFile(of: subtitle, on: engine)
        }
        if shown {
            activeSubtitle = subtitle
        }
        return shown
    }

    private func turnSubtitlesOff(on engine: AetherEngine) {
        engine.clearSubtitle()
        #if os(tvOS)
            releaseSystemMenuEntry(on: engine)
        #else
            // AVKit drew the track, and `clearSubtitle` took it back.
            avKitDrawsActiveSubtitle = false
            markerPosition = nil
        #endif
    }

    #if os(tvOS)
        /// Take back what the outgoing track held in AVKit's menu: the
        /// rendition if AVKit was drawing it, or the tick if the app was.
        private func releaseSystemMenuEntry(on engine: AetherEngine) {
            if avKitDrawsActiveSubtitle {
                // The rendition was the display; take the request back.
                avKitDrawsActiveSubtitle = false
                engine.setNativeSubtitleRendering(false)
                markerPosition = nil
            } else if markerPosition != nil {
                markerPosition = nil
                engine.setNativeSubtitleSelected(track: nil)
            }
        }
    #endif

    private func showEmbedded(_ position: Int, of subtitle: InPlaceSubtitle, on engine: AetherEngine) -> Bool {
        let embedded = engine.subtitleTracks.filter { !$0.isExternal }
        guard embedded.indices.contains(position) else {
            Self.logger.warning("[aether] subtitle position \(position) out of range (\(embedded.count) embedded track(s))")
            return false
        }
        let track = embedded[position]
        Self.logger.info("[aether] subtitle position=\(position) id=\(track.id) codec=\(track.codec, privacy: .public)")
        let menuPosition = systemMenuSubtitlePositions.firstIndex(of: position)
        if menuPosition == nil, !isSystemMenuResolved {
            // Shown again once the menu is mapped, when it is known whether
            // AVKit lists the track.
            subtitleAwaitingMenu = subtitle
        }
        #if os(tvOS)
            // AVKit draws text tracks it lists; the app draws image tracks
            // and text AVKit's menu does not list (E22).
            guard let menuPosition else {
                // Nothing of this track's is in AVKit's menu, so the outgoing
                // track gives up its rendition or its tick there.
                releaseSystemMenuEntry(on: engine)
                engine.selectSubtitleTrack(index: track.id)
                return true
            }
            let drawnByAVKit = !AetherSubtitleMenu.isBitmap(track.codec)
            if avKitDrawsActiveSubtitle, !drawnByAVKit {
                // Leaving a track AVKit was drawing for one the app draws.
                engine.setNativeSubtitleRendering(false)
            }
            avKitDrawsActiveSubtitle = drawnByAVKit
            engine.selectSubtitleTrack(index: track.id)
            // Remembered either way, so the engine's own select, which
            // echoes through the selection notification, is not read as a
            // new pick.
            markerPosition = menuPosition
            if drawnByAVKit {
                // The rendition is the display: selected for real, drawn by
                // AVKit in the system caption style.
                engine.setNativeSubtitleRendering(true)
            } else {
                // Tick the track in AVKit's menu without having AVKit draw
                // it.
                engine.setNativeSubtitleSelected(track: menuPosition, markerOnly: true)
            }
            return true
        #else
            // No overlay can live in AVKit's player on visionOS (#309), so
            // only a track AVKit lists can be shown: the engine's rendition
            // is selected for real and the engine is told it is the display.
            guard let menuPosition else {
                return subtitleAwaitingMenu != nil
            }
            markerPosition = menuPosition
            avKitDrawsActiveSubtitle = true
            engine.selectSubtitleTrack(index: track.id)
            engine.setNativeSubtitleRendering(true)
            return true
        #endif
    }

    /// Show a subtitle the server delivers as a file: a sidecar, which is
    /// in no rendition, so the app draws it.
    private func showServerFile(of subtitle: InPlaceSubtitle, on engine: AetherEngine) -> Bool {
        #if os(tvOS)
            guard let id = serverFileTrack(for: subtitle, on: engine) else { return false }
            releaseSystemMenuEntry(on: engine)
            engine.selectSubtitleTrack(index: id)
            Self.logger.info("[aether] subtitle sidecar id=\(id)")
            return true
        #else
            return false
        #endif
    }

    #if os(tvOS)
        /// The engine's track for `subtitle`'s server file, registered on
        /// first use. The engine fetches the file when the track is selected.
        private func serverFileTrack(for subtitle: InPlaceSubtitle, on engine: AetherEngine) -> Int? {
            guard let file = subtitle.serverFile else { return nil }
            if let id = serverFileTracks[file.url] {
                return id
            }
            let id = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(
                url: file.url,
                name: subtitle.displayName,
                language: subtitle.languageTag,
                httpHeaders: file.headers,
                formatHint: file.format,
            )).id
            serverFileTracks[file.url] = id
            return id
        }

        /// The engine refuses to hand AVKit a rendition it found no cues
        /// for, and AVKit then shows nothing for that track. Draw the track
        /// in the app instead, from the server's own extraction when there
        /// is one (#391) and from the engine's cues when there is not. The
        /// tick stays in AVKit's menu.
        ///
        /// Only a refusal comes here, so a track the engine does read costs
        /// no second fetch.
        private func drawRefusedRenditionInApp(_ ordinal: Int) {
            guard let engine, avKitDrawsActiveSubtitle, ordinal == markerPosition,
                  engine.nativeSubtitleSelectionState == .refused(ordinal: ordinal),
                  let subtitle = activeSubtitle
            else { return }
            avKitDrawsActiveSubtitle = false
            engine.setNativeSubtitleRendering(false)
            let serverTrack = serverFileTrack(for: subtitle, on: engine)
            if let serverTrack {
                engine.selectSubtitleTrack(index: serverTrack)
            }
            engine.setNativeSubtitleSelected(track: ordinal, markerOnly: true)
            Self.logger.info(
                "[aether] subtitle rendition \(ordinal) refused; drawn in the app from \(serverTrack == nil ? "the file" : "the server's copy", privacy: .public)",
            )
        }
    #endif

    // MARK: - Hosting

    public func playerViewControllerDidMount(_ controller: AVPlayerViewController) {
        // Off on this engine (#393). The app's overlay does not follow the
        // picture into Picture in Picture, and the engine's own route for
        // subtitles there has never been run.
        controller.allowsPictureInPicturePlayback = false
        #if os(tvOS)
            guard stillView == nil, let overlay = controller.contentOverlayView,
                  let engine = try? AetherEngineHost.shared()
            else { return }
            // The engine writes the display criteria itself, before the item
            // exists; its tvOS host setup says AVKit's automatic write must
            // be off for HDR to play.
            controller.appliesPreferredDisplayCriteriaAutomatically = false

            // At the bottom of AVKit's overlay: above the video, below the
            // reconnecting card and the controls. Holds the last picture
            // across an audio switch's reload (E14).
            let still = AetherStillView(frame: overlay.bounds)
            still.videoGravity = controller.videoGravity
            still.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.insertSubview(still, at: 0)
            engine.bindStillView(still)
            stillView = still

            // Above the held frame. Takes no input and is never focusable.
            let subtitles = AetherSubtitleOverlayView(frame: overlay.bounds)
            subtitles.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // tvOS has no `videoBounds`, so fit the item's picture size into
            // the overlay the way the player does.
            subtitles.videoRect = { [weak controller, weak overlay] in
                guard let overlay, let size = controller?.player?.currentItem?.presentationSize,
                      size.width > 0, size.height > 0
                else { return .zero }
                return AVMakeRect(aspectRatio: size, insideRect: overlay.bounds)
            }
            subtitles.drawsText = { [weak self] in
                !(self?.avKitDrawsActiveSubtitle ?? false)
            }
            overlay.insertSubview(subtitles, aboveSubview: still)
            subtitles.bind(to: engine)
            subtitleOverlay = subtitles
        #endif
    }

    public func playerViewControllerWillDismantle(_: AVPlayerViewController) {
        #if os(tvOS)
            if let stillView {
                try? AetherEngineHost.shared().unbindStillView(stillView)
                stillView.removeFromSuperview()
            }
            subtitleOverlay?.removeFromSuperview()
        #endif
    }

    // MARK: - AVKit's subtitle menu

    private func resetSubtitles() {
        if let legibleObserver {
            NotificationCenter.default.removeObserver(legibleObserver)
        }
        legibleObserver = nil
        legibleGroup = nil
        observedItem = nil
        markerPosition = nil
        avKitDrawsActiveSubtitle = false
        activeSubtitle = nil
        subtitleAwaitingMenu = nil
        isSystemMenuResolved = false
        serverFileTracks = [:]
        systemMenuSubtitlePick = .none
        systemMenuSubtitlePositions = []
    }

    /// Watch the current item's subtitle selection. A menu that does not
    /// have exactly the entries `AetherSubtitleMenu` expects is left
    /// unmapped, and the app's menu stays.
    private func observeSystemSubtitleMenu() {
        guard let engine, let item = engine.currentAVPlayerItem, item !== observedItem else { return }
        if let legibleObserver {
            NotificationCenter.default.removeObserver(legibleObserver)
        }
        legibleObserver = nil
        legibleGroup = nil
        observedItem = item
        isSystemMenuResolved = false
        let generation = generation
        Task { [weak self] in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            guard let self, self.generation == generation, observedItem === item else { return }

            let expected = AetherSubtitleMenu.expectedPositions(
                embeddedCodecs: engine.subtitleTracks.filter { !$0.isExternal }.map(\.codec),
                renditionCount: engine.nativeSubtitleTracks.count,
            )
            Self.logger.info("[aether] subtitle menu: \(group?.options.count ?? 0) entries, \(expected.count) expected, served=\(engine.nativeSubtitleRenditionsServed)")

            if let group, !expected.isEmpty, group.options.count == expected.count {
                legibleGroup = group
                systemMenuSubtitlePositions = expected
                legibleObserver = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.mediaSelectionDidChangeNotification,
                    object: item,
                    queue: .main,
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.systemSubtitleSelectionChanged()
                    }
                }
            } else {
                systemMenuSubtitlePositions = []
            }
            systemMenuResolved()
        }
    }

    private func systemMenuResolved() {
        isSystemMenuResolved = true
        guard let subtitle = subtitleAwaitingMenu else { return }
        subtitleAwaitingMenu = nil
        #if os(tvOS)
            // The app is already drawing it. Only a track AVKit turns out to
            // list changes hands; selecting any other again would just blink
            // its cues.
            guard let position = subtitle.embeddedPosition, systemMenuSubtitlePositions.contains(position) else { return }
        #endif
        if !selectSubtitleInPlace(subtitle) {
            Self.logger.warning("[aether] subtitle asked for before the menu was mapped cannot be shown")
        }
    }

    private var selectedMenuPosition: Int? {
        guard let item = observedItem, let group = legibleGroup,
              let option = item.currentMediaSelection.selectedMediaOption(in: group)
        else { return nil }
        return group.options.firstIndex(of: option)
    }

    private func systemSubtitleSelectionChanged() {
        if let selected = selectedMenuPosition {
            // The engine's own select echoes here too.
            if selected == markerPosition {
                markerSeenSelected = true
                return
            }
            guard systemMenuSubtitlePositions.indices.contains(selected) else { return }
            reportSystemMenuPick(.embedded(systemMenuSubtitlePositions[selected]), cause: "menu position \(selected)")
        } else if markerPosition != nil, markerSeenSelected, emptySelectionMeansOff {
            // The engine's selection state says this empty selection is the
            // viewer's (AE#1141). It is still held for a moment before it
            // counts: the engine deselects and reselects around its own
            // marker work.
            let generation = generation
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, self.generation == generation,
                      markerPosition != nil, markerSeenSelected, selectedMenuPosition == nil,
                      emptySelectionMeansOff
                else { return }
                reportSystemMenuPick(.off, cause: "menu Off")
            }
        }
    }

    /// Hand a pick to the session layer, which records it and calls
    /// `selectSubtitleInPlace` to have it shown.
    private func reportSystemMenuPick(_ pick: SystemSubtitlePick, cause: String) {
        Self.logger.info("[aether] subtitle menu pick: \(String(describing: pick), privacy: .public) (\(cause, privacy: .public))")
        systemMenuSubtitlePick = pick
        onEvent?(.mediaSelectionChanged)
    }

    /// The engine clears a pick it did not make and forwards only its
    /// language (its `systemCaptionRequest` contract). Answer with the first
    /// menu entry in that language, unless the pick was already seen directly.
    private func answerSystemCaptionRequest(language: String?) {
        guard let engine, let language, markerPosition == nil else { return }
        let languages = engine.subtitleTracks.filter { !$0.isExternal }.map(\.language)
        // The request follows the direct pick within a millisecond, before
        // the session layer has set the marker. A language alone cannot tell
        // two tracks in it apart (a forced English before a full one), so a
        // direct pick in that language stands.
        if case let .embedded(picked) = systemMenuSubtitlePick, languages.indices.contains(picked),
           AetherSubtitleMenu.baseLanguage(languages[picked]) == AetherSubtitleMenu.baseLanguage(language)
        {
            return
        }
        guard let menuPosition = AetherSubtitleMenu.menuPosition(
            forLanguage: language,
            positions: systemMenuSubtitlePositions,
            languages: languages,
        ) else {
            Self.logger.info("[aether] caption request for \(language, privacy: .public): no matching track")
            return
        }
        let pick = SystemSubtitlePick.embedded(systemMenuSubtitlePositions[menuPosition])
        guard pick != systemMenuSubtitlePick else { return }
        reportSystemMenuPick(pick, cause: "caption request \(language)")
    }

    // MARK: - Metadata

    public func applyEnrichedMetadata(chapterArtwork: [Int: Data], posterData: Data?) {
        guard let metadata = sessionMetadata, !chapterArtwork.isEmpty || posterData != nil else { return }
        engine?.setExternalMetadata(metadata.externalMetadata(posterData: posterData))
        if !chapterArtwork.isEmpty {
            self.chapterArtwork = chapterArtwork
            chaptersItem = nil
            attachChaptersIfNeeded()
        }
    }

    /// Chapters live on the item, and the engine builds a new item for an
    /// audio switch, so they are put on each one once.
    private func attachChaptersIfNeeded() {
        #if os(tvOS)
            guard let item = engine?.currentAVPlayerItem, item !== chaptersItem, let metadata = sessionMetadata else { return }
            chaptersItem = item
            let groups = metadata.navigationMarkerGroups(chapterArtwork: chapterArtwork)
            if !groups.isEmpty {
                item.navigationMarkerGroups = groups
            }
        #endif
    }

    public func setUpNextProposal(_ proposal: UpNextProposal?) {
        pendingUpNextProposal = proposal
        attachUpNextProposalIfPossible()
    }

    /// Re-run whenever the engine publishes a new item or duration: an audio
    /// switch replaces the item, and the proposal lives on the item.
    private func attachUpNextProposalIfPossible() {
        #if os(tvOS)
            guard let item = engine?.currentAVPlayerItem else { return }
            guard let proposal = pendingUpNextProposal else {
                item.nextContentProposal = nil
                return
            }
            let endSeconds = item.duration.seconds
            guard item.duration.isNumeric, endSeconds.isFinite, endSeconds > proposal.leadSeconds else { return }
            let content = UpNextContentProposal(
                contentTimeForTransition: CMTime(seconds: endSeconds - proposal.leadSeconds, preferredTimescale: 600),
                title: proposal.title,
                previewImage: proposal.previewImageData.flatMap(UIImage.init(data:)),
                episodeCode: proposal.episodeCode,
            )
            content.automaticAcceptanceInterval = -proposal.autoAcceptSeconds
            item.nextContentProposal = content
        #endif
    }

    // MARK: - Engine subscriptions

    /// Subscribed once for the engine's lifetime, as its guide asks; no
    /// generation fence is needed because every sink reads the engine's
    /// current state rather than a captured session.
    private func subscribe(to engine: AetherEngine) {
        engine.$currentAVPlayer
            .sink { [weak self] player in
                guard let self, sessionRequested, self.player !== player else { return }
                self.player = player
            }
            .store(in: &subscriptions)

        // `@Published` emits in willSet, so hop a turn before reading the
        // engine's current item back.
        engine.$currentAVPlayerItem.map { _ in () }
            .merge(with: engine.$duration.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self, sessionRequested else { return }
                attachUpNextProposalIfPossible()
                attachChaptersIfNeeded()
                observeSystemSubtitleMenu()
            }
            .store(in: &subscriptions)

        // Subscribed before the first load, as the engine's host contract
        // asks; nothing is replayed.
        engine.systemCaptionRequest
            .receive(on: RunLoop.main)
            .sink { [weak self] request in
                guard let self, sessionRequested else { return }
                answerSystemCaptionRequest(language: request.language)
            }
            .store(in: &subscriptions)

        engine.$playbackPhase
            .sink { [weak self] phase in
                self?.handle(phase: phase)
            }
            .store(in: &subscriptions)

        // Declined in `loadOptions`, so this should stay silent. If the
        // engine moves a session to its software route anyway, there is no
        // `AVPlayer` left to host.
        engine.softwarePathEscalations
            .receive(on: RunLoop.main)
            .sink { [weak self] escalation in
                guard let self, sessionRequested else { return }
                fail(.softwareRoute, detail: "escalated at \(escalation.positionSeconds)s: \(escalation.absorbedFailure.message)")
            }
            .store(in: &subscriptions)

        #if os(tvOS)
            // Hopped a turn: the engine publishes this from inside its own
            // select, and the answer calls back into it.
            engine.$nativeSubtitleSelectionState
                .receive(on: RunLoop.main)
                .sink { [weak self] state in
                    guard let self, sessionRequested, case let .refused(ordinal) = state else { return }
                    drawRefusedRenditionInApp(ordinal)
                }
                .store(in: &subscriptions)
        #endif

        engine.$audioTracks
            .sink { [weak self] tracks in
                self?.audibleOptions = tracks.enumerated().map { position, track in
                    AudibleOption(position: position, displayName: track.name, languageTag: track.language)
                }
            }
            .store(in: &subscriptions)

        engine.$activeAudioTrackIndex
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, sessionRequested else { return }
                onEvent?(.mediaSelectionChanged)
            }
            .store(in: &subscriptions)

        engine.clock.$currentTime
            .sink { [weak self] time in
                guard let self, sessionRequested else { return }
                observedPlayheadSeconds = time
                activityTicks &+= 1
            }
            .store(in: &subscriptions)

        engine.clock.$bufferedPosition
            .sink { [weak self] _ in
                self?.activityTicks &+= 1
            }
            .store(in: &subscriptions)

        engine.$startupProgress
            .sink { [weak self] _ in
                self?.activityTicks &+= 1
            }
            .store(in: &subscriptions)
    }

    private func handle(phase: PlaybackPhase) {
        guard sessionRequested else { return }
        switch phase {
        case .ended:
            if !hasReportedEnd {
                hasReportedEnd = true
                onEvent?(.playedToEnd)
            }
        case let .error(message):
            // The engine assigns its classification before the state.
            fail(engine?.errorInfo, detail: message)
        default:
            break
        }
        let status = Self.transportStatus(for: phase)
        if status != lastTransportStatus {
            lastTransportStatus = status
            onEvent?(.transportStatusChanged)
        }
    }

    private func fail(_ info: PlaybackErrorInfo?, detail: String) {
        if let info, failureDescription == nil {
            Self.logger.error(
                "[aether] error kind=\(info.kind.rawValue, privacy: .public) domain=\(info.underlyingDomain ?? "-", privacy: .public) code=\(info.underlyingCode.map(String.init) ?? "-", privacy: .public) ffmpeg=\(info.ffmpegErrorCode.map(String.init) ?? "-", privacy: .public)",
            )
        }
        fail(AetherFailure(info), detail: detail)
    }

    private func fail(_ failure: AetherFailure, detail: String) {
        guard failureDescription == nil else { return }
        failureDescription = failure.message
        // Private: an engine error can quote the stream URL, which carries the
        // access token. What the viewer and the public log see is the app's
        // own wording, picked by the engine's classification.
        Self.logger.error("[aether] failed (\(failure.cause, privacy: .public)): \(detail, privacy: .private)")
        onEvent?(.deliveryFailed(reason: failure.message, cause: failure.cause))
    }

    private static func transportStatus(for phase: PlaybackPhase) -> PlaybackTransportStatus {
        switch phase {
        case .playing: .playing
        case .paused, .idle, .ended, .error: .paused
        case .loading, .seeking, .rebuffering, .stalled: .waitingToPlay
        }
    }
}
