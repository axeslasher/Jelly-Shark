import Foundation
import JellyfinKit
import Observation
import OSLog
#if canImport(UIKit)
    import AVKit
#endif

/// A registered engine with the default engine behind it.
///
/// `PlayerEngineRegistry` wraps every engine a factory supplies in one of
/// these. It answers as the registered engine until the session layer calls
/// `handOffToDefaultEngine()`, which it does when that engine refuses a
/// title or fails before its first frame. From then on it answers as the
/// default AVFoundation engine, so the rebuilt stream is negotiated against
/// what AVFoundation plays and the server handles the rest.
///
/// The hand-off lasts for the rest of the player's life, autoplayed episodes
/// included. Going back would swap the `AVPlayer` under a mounted player
/// view, which is the unmount visionOS cannot recover from (#183).
///
/// `@Observable` for the reason the engines are: the container reads
/// `renderRoute` in its body, and the hand-off has to reach it.
@Observable
@MainActor
final class FallbackPlayerEngine: PlayerEngine, PlayerEngineHosting {
    typealias Engine = any PlayerEngine & PlayerEngineHosting

    private static let logger = Logger(subsystem: "com.justinlascelle.jellyshark", category: "Playback")

    private let primary: Engine
    @ObservationIgnored private let makeFallback: @MainActor () -> Engine

    /// The default engine, once the session has been handed to it.
    private var fallback: Engine?

    private var active: Engine {
        fallback ?? primary
    }

    @ObservationIgnored var onEvent: ((PlayerEngineEvent) -> Void)?

    #if canImport(UIKit)
        /// Which engine each mounted controller was handed to, so its
        /// dismantle reaches the same one. The registered engine's controller
        /// outlives the hand-off by a view update.
        @ObservationIgnored private var mounts: [ObjectIdentifier: Engine] = [:]
    #endif

    init(primary: Engine, makeFallback: @escaping @MainActor () -> Engine) {
        self.primary = primary
        self.makeFallback = makeFallback
        primary.onEvent = { [weak self] event in
            // After the hand-off the registered engine is torn down, and
            // anything it still sends belongs to a session that is over.
            guard let self, fallback == nil else { return }
            onEvent?(event)
        }
    }

    func handOffToDefaultEngine() -> Bool {
        guard fallback == nil else { return false }
        primary.teardown()
        let engine = makeFallback()
        engine.onEvent = { [weak self] event in
            self?.onEvent?(event)
        }
        fallback = engine
        Self.logger.info("[engine] session handed to the default engine")
        return true
    }

    // MARK: - PlayerEngine

    var capabilities: PlaybackCapabilities {
        active.capabilities
    }

    var streamingBitrateCap: Int? {
        active.streamingBitrateCap
    }

    func load(url: URL, metadata: PlayerSessionMetadata, loadsLegibleOptions: Bool) {
        active.load(url: url, metadata: metadata, loadsLegibleOptions: loadsLegibleOptions)
    }

    func play() {
        active.play()
    }

    func pause() {
        active.pause()
    }

    func seekForResume(toSeconds seconds: Double) async {
        await active.seekForResume(toSeconds: seconds)
    }

    func teardown() {
        active.teardown()
    }

    func suspendForRebuild() {
        active.suspendForRebuild()
    }

    var isLoaded: Bool {
        active.isLoaded
    }

    var currentTimeSeconds: Double? {
        active.currentTimeSeconds
    }

    var observedPlayheadSeconds: Double? {
        active.observedPlayheadSeconds
    }

    var transportStatus: PlaybackTransportStatus {
        active.transportStatus
    }

    var currentErrorDescription: String? {
        active.currentErrorDescription
    }

    func deliveryProgress() -> DeliveryProgress {
        active.deliveryProgress()
    }

    var audibleOptions: [AudibleOption] {
        active.audibleOptions
    }

    var legibleOptions: [LegibleOption] {
        active.legibleOptions
    }

    var selectedAudiblePosition: Int? {
        active.selectedAudiblePosition
    }

    var selectedLegiblePosition: Int? {
        active.selectedLegiblePosition
    }

    func selectAudible(position: Int) {
        active.selectAudible(position: position)
    }

    // The four below have protocol defaults. Forwarded by hand, because the
    // defaults would silently answer for the wrapper and switch the
    // registered engine's subtitles off.

    var drawsSubtitlesInApp: Bool {
        active.drawsSubtitlesInApp
    }

    func selectSubtitleInPlace(_ subtitle: InPlaceSubtitle?) -> Bool {
        active.selectSubtitleInPlace(subtitle)
    }

    var systemMenuSubtitlePositions: [Int] {
        active.systemMenuSubtitlePositions
    }

    var systemMenuSubtitlePick: SystemSubtitlePick {
        active.systemMenuSubtitlePick
    }

    func applyEnrichedMetadata(chapterArtwork: [Int: Data], posterData: Data?) {
        active.applyEnrichedMetadata(chapterArtwork: chapterArtwork, posterData: posterData)
    }

    func setUpNextProposal(_ proposal: UpNextProposal?) {
        active.setUpNextProposal(proposal)
    }

    // MARK: - PlayerEngineHosting

    var renderRoute: PlayerRenderRoute? {
        active.renderRoute
    }

    #if canImport(UIKit)
        func playerViewControllerDidMount(_ controller: AVPlayerViewController) {
            let engine = active
            mounts[ObjectIdentifier(controller)] = engine
            engine.playerViewControllerDidMount(controller)
        }

        func playerViewControllerWillDismantle(_ controller: AVPlayerViewController) {
            let engine = mounts.removeValue(forKey: ObjectIdentifier(controller)) ?? active
            engine.playerViewControllerWillDismantle(controller)
        }
    #endif
}
