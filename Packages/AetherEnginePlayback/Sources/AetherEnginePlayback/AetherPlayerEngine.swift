import AetherEngine
import AVFoundation
import AVKit
import Combine
import Features
import Foundation
import JellyfinKit
import OSLog
import VideoToolbox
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
/// declared, so the server keeps every other source, and a session that lands
/// there anyway fails onto the error screen.
@MainActor
@Observable
public final class AetherPlayerEngine: PlayerEngine, PlayerEngineHosting {
    private static let logger = Logger(subsystem: "com.justinlascelle.jellyshark", category: "Playback")

    /// The default engine's declaration, widened to what this engine demuxes
    /// itself, so the server answers direct play for sources AVFoundation
    /// would need remuxed.
    nonisolated static let capabilities: PlaybackCapabilities = {
        var capabilities = PlaybackCapabilities.avFoundationDefault
        // Only the codecs the engine plays on its AVPlayer route (HEVC, H.264,
        // hardware AV1; its docs/formats.md), and each only where this device
        // decodes it in hardware. Anything else would take the engine's
        // software route, which could not keep real time on Apple TV (E15);
        // undeclared, the server transcodes it as it does today. The simulator
        // has no hardware decoders, so there every source goes to the server.
        let videoCodecs = [
            ("hevc", kCMVideoCodecType_HEVC),
            ("h264", kCMVideoCodecType_H264),
            ("av1", kCMVideoCodecType_AV1),
        ]
        .filter { VTIsHardwareDecodeSupported($0.1) }
        .map(\.0)
        capabilities.directPlay = videoCodecs.isEmpty ? [] : [
            PlaybackCapabilities.DirectPlayRule(
                containers: ["mkv", "mp4", "m4v", "mov", "webm", "ts", "avi"],
                videoCodecs: videoCodecs,
                audioCodecs: ["aac", "ac3", "eac3", "flac", "alac", "dts", "truehd", "opus", "mp3", "vorbis"],
            ),
        ]
        // The default H.264 rule stays: 10-bit, 4:2:2 and 4:4:4 H.264 have no
        // hardware decoder, so the engine would decode them in software. No
        // HEVC sample-entry condition: the engine demuxes the file itself.
        // The HEVC range rule stays, widened, because a client that declares
        // none is treated as SDR-only and gets a tone-map.
        capabilities.videoCodecRules = capabilities.videoCodecRules.filter { $0.codec == "h264" } + [
            PlaybackCapabilities.VideoCodecRule(
                codec: "hevc",
                conditions: [
                    PlaybackCapabilities.VideoCodecCondition(
                        property: .videoRangeType,
                        comparison: .equalsAny,
                        value: "SDR|HDR10|HDR10Plus|HLG|DOVI|DOVIWithHDR10|DOVIWithHLG|DOVIWithSDR|DOVIWithEL|DOVIWithHDR10Plus|DOVIWithELHDR10Plus",
                        isRequired: false,
                    ),
                ],
            ),
        ]
        // The engine decodes embedded subtitles and the app draws them, on
        // tvOS only. Declared as embedded so a subtitle the server picks by
        // default does not cost the session direct play for a burn-in (E16).
        #if os(tvOS)
            capabilities.subtitles = ["pgssub", "dvdsub", "dvbsub", "subrip", "srt", "ass", "ssa", "vtt", "webvtt", "mov_text"]
                .map { PlaybackCapabilities.SubtitleRule(format: $0, delivery: .embed) }
                + capabilities.subtitles
        #endif
        return capabilities
    }()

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

    public func load(url: URL, metadata _: PlayerSessionMetadata, loadsLegibleOptions _: Bool) {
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
            fail(error.localizedDescription, cause: "aether init")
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

        Self.logger.info("[aether] load \(AetherEngine.version, privacy: .public) gen=\(generation)")
        pendingResumeSeconds = nil
        appliedStartSeconds = nil
        resetSystemSubtitleMenu()
        loadTask = Task { [weak self] in
            do {
                // Let the view model's `seekForResume`, issued right after
                // `load`, register first: the engine rejects a seek before
                // its own load has begun (E10), so a resume point has to
                // ride in as the load's start position.
                await Task.yield()
                let start = self?.pendingResumeSeconds
                self?.appliedStartSeconds = start
                // The view model calls `play()` itself once it has seeked
                // to the resume point, as it does on the default engine.
                var options = LoadOptions(autoplay: false)
                // Every subtitle track becomes an entry in AVKit's own
                // subtitle menu.
                options.prepareNativeSubtitles = true
                // The app has its own fallback, the server, so a refused
                // item should fail rather than move to software decode.
                options.escalatesToSoftwarePath = false
                #if os(visionOS)
                    // Vision Pro always presents Dolby Vision and HDR, and the
                    // engine cannot observe that on visionOS (E21).
                    options.panelPresentsDolbyVision = true
                    options.panelIsInHDRMode = true
                #endif
                try await engine.load(url: url, startPosition: start, options: options)
                guard let self, self.generation == generation else { return }
                Self.logger.info("[aether] loaded route=\(engine.videoRoute.rawValue, privacy: .public) tracks=\(engine.audioTracks.count)")
                guard engine.videoRoute != .software else {
                    fail(String(localized: "aether.error.softwareRoute", bundle: .module), cause: "aether software route")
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
                fail(error.localizedDescription, cause: "aether load threw")
            }
        }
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
        resetSystemSubtitleMenu()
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

    /// The overlay that draws the engine's cues exists on tvOS only. On
    /// visionOS a pick in AVKit's menu is handed back to AVKit to draw.
    public var drawsSubtitlesInApp: Bool {
        #if os(tvOS)
            true
        #else
            false
        #endif
    }

    public func selectSubtitleInPlace(_ subtitle: InPlaceSubtitle?) -> Bool {
        // The session layer reads the AVKit pick before calling this, so it is
        // acted on: clear it, or the next audio switch's selection event
        // re-applies a pick the viewer has since replaced.
        systemMenuSubtitlePick = .none
        guard let engine else { return false }
        guard let subtitle else {
            engine.clearSubtitle()
            if avKitDrawsActiveSubtitle {
                // The rendition was the display; take the request back.
                avKitDrawsActiveSubtitle = false
                engine.setNativeSubtitleRendering(false)
                markerPosition = nil
            } else if markerPosition != nil {
                markerPosition = nil
                engine.setNativeSubtitleSelected(track: nil)
            }
            Self.logger.info("[aether] subtitle off")
            return true
        }
        // Sidecar files are not read yet; the next commit adds them.
        guard let embeddedPosition = subtitle.embeddedPosition else { return false }
        let embedded = engine.subtitleTracks.filter { !$0.isExternal }
        guard embedded.indices.contains(embeddedPosition) else {
            Self.logger.warning("[aether] subtitle position \(embeddedPosition) out of range (\(embedded.count) embedded track(s))")
            return false
        }
        let track = embedded[embeddedPosition]
        Self.logger.info("[aether] subtitle position=\(embeddedPosition) id=\(track.id) codec=\(track.codec, privacy: .public)")
        let menuPosition = systemMenuSubtitlePositions.firstIndex(of: embeddedPosition)
        // AVKit draws text tracks it lists; the app draws image tracks and
        // text AVKit's menu does not list (E22).
        let drawnByAVKit = menuPosition != nil && !Self.isBitmapSubtitle(track.codec)
        if avKitDrawsActiveSubtitle, !drawnByAVKit {
            // Leaving a track AVKit was drawing for one the app draws.
            engine.setNativeSubtitleRendering(false)
        }
        avKitDrawsActiveSubtitle = drawnByAVKit
        engine.selectSubtitleTrack(index: track.id)
        guard let menuPosition else { return true }
        // Remembered either way, so the engine's own select, which echoes
        // through the selection notification, is not read as a new pick.
        markerPosition = menuPosition
        if drawnByAVKit {
            // The rendition is the display: selected for real, drawn by
            // AVKit in the system caption style.
            engine.setNativeSubtitleRendering(true)
        } else {
            // Tick the track in AVKit's menu without having AVKit draw it.
            engine.setNativeSubtitleSelected(track: menuPosition, markerOnly: true)
        }
        return true
    }

    // MARK: - Hosting

    public func playerViewControllerDidMount(_ controller: AVPlayerViewController) {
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

    private func resetSystemSubtitleMenu() {
        if let legibleObserver {
            NotificationCenter.default.removeObserver(legibleObserver)
        }
        legibleObserver = nil
        legibleGroup = nil
        observedItem = nil
        markerPosition = nil
        avKitDrawsActiveSubtitle = false
        systemMenuSubtitlePick = .none
        systemMenuSubtitlePositions = []
    }

    private static func isBitmapSubtitle(_ codec: String) -> Bool {
        ["pgs", "dvd", "dvb", "xsub"].contains { codec.contains($0) }
    }

    private static func isClosedCaption(_ codec: String) -> Bool {
        ["eia", "608", "708"].contains { codec.contains($0) }
    }

    /// Watch the current item's subtitle selection. The engine lists its
    /// text renditions first and its image renditions after them, each in
    /// file order, which is what the mapping below relies on. A menu that
    /// does not have exactly that many entries is left unmapped, and the
    /// app's menu stays.
    private func observeSystemSubtitleMenu() {
        guard let engine, let item = engine.currentAVPlayerItem, item !== observedItem else { return }
        if let legibleObserver {
            NotificationCenter.default.removeObserver(legibleObserver)
        }
        legibleObserver = nil
        legibleGroup = nil
        observedItem = item
        let generation = generation
        Task { [weak self] in
            let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            guard let self, self.generation == generation, observedItem === item else { return }

            let embedded = engine.subtitleTracks.filter { !$0.isExternal }.enumerated()
            let text = embedded.filter { !Self.isBitmapSubtitle($0.element.codec) && !Self.isClosedCaption($0.element.codec) }
            let image = embedded.filter { Self.isBitmapSubtitle($0.element.codec) }
            let expected = (text.prefix(engine.nativeSubtitleTracks.count) + image).map(\.offset)
            Self.logger.info("[aether] subtitle menu: \(group?.options.count ?? 0) entries, \(expected.count) expected, served=\(engine.nativeSubtitleRenditionsServed)")

            guard let group, !expected.isEmpty, group.options.count == expected.count else {
                systemMenuSubtitlePositions = []
                return
            }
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
            // The engine deselects and reselects around its own marker
            // work, so "nothing selected" only means Off if it holds.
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

    private func reportSystemMenuPick(_ pick: SystemSubtitlePick, cause: String) {
        Self.logger.info("[aether] subtitle menu pick: \(String(describing: pick), privacy: .public) (\(cause, privacy: .public))")
        systemMenuSubtitlePick = pick
        #if os(visionOS)
            drawPickWithAVKit(pick)
        #else
            onEvent?(.mediaSelectionChanged)
        #endif
    }

    #if os(visionOS)
        /// No overlay can live in AVKit's player on visionOS (#309), so the
        /// pick is handed back to AVKit to draw: the engine's rendition is
        /// selected for real and the engine is told it is the display. The
        /// session layer is not told yet, so its subtitle index goes stale
        /// (#392).
        private func drawPickWithAVKit(_ pick: SystemSubtitlePick) {
            guard let engine else { return }
            switch pick {
            case .none:
                return
            case .off:
                markerPosition = nil
                engine.clearSubtitle()
            case let .embedded(position):
                let embedded = engine.subtitleTracks.filter { !$0.isExternal }
                guard embedded.indices.contains(position),
                      let menuPosition = systemMenuSubtitlePositions.firstIndex(of: position)
                else { return }
                // Remembered so the engine's own select, which echoes
                // through the same notification, is not read as a new pick.
                markerPosition = menuPosition
                engine.selectSubtitleTrack(index: embedded[position].id)
                engine.setNativeSubtitleRendering(true)
            }
        }
    #endif

    /// The engine clears a pick it did not make and forwards only its
    /// language (its `systemCaptionRequest` contract). Answer with the first
    /// menu entry in that language, unless the pick was already seen directly.
    private func answerSystemCaptionRequest(language: String?) {
        guard let engine, let language, markerPosition == nil else { return }
        let embedded = engine.subtitleTracks.filter { !$0.isExternal }
        let wanted = Self.baseLanguage(language)
        // The request follows the direct pick within a millisecond, before
        // the session layer has set the marker. A language alone cannot tell
        // two tracks in it apart (a forced English before a full one), so a
        // direct pick in that language stands.
        if case let .embedded(picked) = systemMenuSubtitlePick, embedded.indices.contains(picked),
           Self.baseLanguage(embedded[picked].language) == wanted
        {
            return
        }
        guard let menuPosition = systemMenuSubtitlePositions.firstIndex(where: { position in
            embedded.indices.contains(position) && Self.baseLanguage(embedded[position].language) == wanted
        }) else {
            Self.logger.info("[aether] caption request for \(language, privacy: .public): no matching track")
            return
        }
        let pick = SystemSubtitlePick.embedded(systemMenuSubtitlePositions[menuPosition])
        guard pick != systemMenuSubtitlePick else { return }
        reportSystemMenuPick(pick, cause: "caption request \(language)")
    }

    private static func baseLanguage(_ tag: String?) -> String? {
        guard let tag, !tag.isEmpty else { return nil }
        return Locale.Language(identifier: tag).languageCode?.identifier(.alpha3) ?? tag.lowercased()
    }

    // MARK: - Metadata

    public func applyEnrichedMetadata(chapterArtwork _: [Int: Data], posterData _: Data?) {}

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
            fail(message, cause: "aether phase error")
        default:
            break
        }
        let status = Self.transportStatus(for: phase)
        if status != lastTransportStatus {
            lastTransportStatus = status
            onEvent?(.transportStatusChanged)
        }
    }

    private func fail(_ reason: String, cause: String) {
        guard failureDescription == nil else { return }
        failureDescription = reason
        // Private: an engine error can quote the stream URL, which carries the
        // access token.
        Self.logger.error("[aether] failed (\(cause, privacy: .public)): \(reason, privacy: .private)")
        onEvent?(.deliveryFailed(reason: reason, cause: cause))
    }

    private static func transportStatus(for phase: PlaybackPhase) -> PlaybackTransportStatus {
        switch phase {
        case .playing: .playing
        case .paused, .idle, .ended, .error: .paused
        case .loading, .seeking, .rebuffering, .stalled: .waitingToPlay
        }
    }
}
