@testable import Features
import Foundation
import JellyfinKit

/// The `PlayerEngine` stub for the playback suites: records every call,
/// serves settable state, and lets tests drive the session layer by
/// sending engine events synchronously — which is the point of the seam
/// (#85): the view model's policy becomes testable without AVFoundation.
///
/// Not `final`: `FallbackPlayerEngineTests` subclasses it to add the hosting
/// half the wrapper needs.
@MainActor
class MockPlayerEngine: PlayerEngine {
    /// The real AVFoundation declaration by default, so resolution flows
    /// exercise the same negotiation values production does
    var capabilities: PlaybackCapabilities = AVFoundationPlayerEngine.capabilities

    /// The viewer's streaming ceiling (#168). Set alongside `capabilities`
    /// when a test needs a capped session; the real engine derives one from
    /// the other, but keeping them independent here lets a test prove the
    /// session layer forwards each to the right place.
    var streamingBitrateCap: Int?

    var onEvent: ((PlayerEngineEvent) -> Void)?

    // Recorded calls
    private(set) var loadRequests: [(url: URL, metadata: PlayerSessionMetadata, loadsLegibleOptions: Bool)] = []
    private(set) var playCount = 0
    private(set) var pauseCount = 0
    private(set) var teardownCount = 0
    private(set) var suspendCount = 0
    private(set) var resumeSeeks: [Double] = []
    private(set) var audibleSelections: [Int] = []
    private(set) var enrichedMetadataApplications: [(chapterArtwork: [Int: Data], posterData: Data?)] = []
    /// Every `setUpNextProposal` call, nil included, so a test can assert the
    /// session layer attached (or cleared) the pre-roll proposal (#186)
    private(set) var upNextProposals: [UpNextProposal?] = []

    var lastLoadedURL: URL? {
        loadRequests.last?.url
    }

    var lastMetadata: PlayerSessionMetadata? {
        loadRequests.last?.metadata
    }

    // Settable state
    private(set) var isLoaded = false
    var currentTimeSeconds: Double?
    /// The playhead mirror (#188). Set independently of
    /// `currentTimeSeconds` so a test can hold it still — a frozen mirror
    /// is the stall signal — while the exact read says whatever it likes
    var observedPlayheadSeconds: Double?
    /// Updated by `play()`/`pause()` for realism; no event is emitted — the
    /// real engine's events come from KVO, so tests send them explicitly
    var transportStatus: PlaybackTransportStatus = .paused
    var currentErrorDescription: String?
    var deliveryProgressValue = DeliveryProgress()
    var audibleOptions: [AudibleOption] = []
    var legibleOptions: [LegibleOption] = []
    var selectedAudiblePosition: Int?
    var selectedLegiblePosition: Int?

    func load(url: URL, metadata: PlayerSessionMetadata, loadsLegibleOptions: Bool) {
        loadRequests.append((url, metadata, loadsLegibleOptions))
        isLoaded = true
    }

    /// Fired inside `play()`, which lands in the window where both of the
    /// session layer's event gates are still closed — after `load` armed
    /// the real engine's observers, before `armDeliveryFailureDetection`
    /// and the start report open them. The only hook a test has on that
    /// window.
    var onPlay: (() -> Void)?

    func play() {
        playCount += 1
        transportStatus = .playing
        onPlay?()
    }

    func pause() {
        pauseCount += 1
        transportStatus = .paused
    }

    /// Suspension point inside `seekForResume` — the only async engine call,
    /// and it sits after `engine.load()` and before `engine.play()`: exactly
    /// the "engine loaded but `start()` unfinished" window that is Shape B
    /// in #212. Needs a fixture resuming from a nonzero position, since the
    /// seek is conditional on `resumeTicks > 0`.
    ///
    /// Non-throwing on purpose: the protocol's seek doesn't throw, and
    /// AVPlayer seeks complete rather than unwind — tests park with
    /// `try? await gate.wait()` and the view model's post-seek supersede
    /// guard does the discarding, exactly as on device.
    var seekGate: (() async -> Void)?

    func seekForResume(toSeconds seconds: Double) async {
        resumeSeeks.append(seconds)
        await seekGate?()
    }

    /// Engine-drawn subtitles (#199). Off by default, like the protocol's
    /// own defaults, so every suite that predates them sees AVKit's rules.
    var drawsSubtitlesInApp = false
    var systemMenuSubtitlePositions: [Int] = []
    var systemMenuSubtitlePick: SystemSubtitlePick = .none
    /// Every `selectSubtitleInPlace` call, nil (off) included
    private(set) var inPlaceSubtitles: [InPlaceSubtitle?] = []

    /// The same calls by embedded position alone, which is all most tests
    /// assert on. A sidecar reads nil here, as Off does.
    var subtitleInPlaceSelections: [Int?] {
        inPlaceSubtitles.map { $0?.embeddedPosition }
    }

    func selectSubtitleInPlace(_ subtitle: InPlaceSubtitle?) -> Bool {
        inPlaceSubtitles.append(subtitle)
        return true
    }

    /// What this engine answers as once a session is handed to the default
    /// engine, the way the registry's wrapper does. Nil means there is
    /// nothing behind it, like any engine on its own.
    var capabilitiesAfterHandOff: PlaybackCapabilities?
    private(set) var handOffCount = 0

    func handOffToDefaultEngine() -> Bool {
        guard let capabilitiesAfterHandOff else { return false }
        handOffCount += 1
        teardown()
        capabilities = capabilitiesAfterHandOff
        drawsSubtitlesInApp = false
        self.capabilitiesAfterHandOff = nil
        return true
    }

    func selectAudible(position: Int) {
        audibleSelections.append(position)
        selectedAudiblePosition = position
    }

    func teardown() {
        teardownCount += 1
        isLoaded = false
        currentTimeSeconds = nil
        observedPlayheadSeconds = nil
        transportStatus = .paused
        currentErrorDescription = nil
        audibleOptions = []
        legibleOptions = []
        selectedAudiblePosition = nil
        selectedLegiblePosition = nil
    }

    /// Mirrors the real engine: the player survives, so `isLoaded` and the
    /// position survive with it. The media-selection state goes because it
    /// lives on the observers `suspendForRebuild` drops — which is what makes
    /// a mid-rebuild audio selection decline the in-place arm (#187) and take
    /// the serialized rebuild instead.
    func suspendForRebuild() {
        suspendCount += 1
        transportStatus = .paused
        audibleOptions = []
        legibleOptions = []
        selectedAudiblePosition = nil
        selectedLegiblePosition = nil
    }

    func deliveryProgress() -> DeliveryProgress {
        deliveryProgressValue
    }

    func applyEnrichedMetadata(chapterArtwork: [Int: Data], posterData: Data?) {
        enrichedMetadataApplications.append((chapterArtwork, posterData))
    }

    var lastUpNextProposal: UpNextProposal? {
        upNextProposals.last ?? nil
    }

    func setUpNextProposal(_ proposal: UpNextProposal?) {
        upNextProposals.append(proposal)
    }

    /// Deliver an event to the session layer, synchronously, as the real
    /// engine would from the main actor
    func send(_ event: PlayerEngineEvent) {
        onEvent?(event)
    }
}
