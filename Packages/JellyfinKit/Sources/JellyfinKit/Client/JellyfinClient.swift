import Foundation
import Get
import JellyfinAPI

/// Protocol defining the Jellyfin API client interface
/// This provides a clean, app-focused API that wraps the official Jellyfin SDK
public protocol JellyfinClientProtocol: Sendable {
    /// The base URL of the Jellyfin server
    var serverURL: URL { get }

    /// The authenticated user, if any
    var currentUser: User? { get }

    /// Whether the client is currently authenticated
    var isAuthenticated: Bool { get }

    /// The current access token, if authenticated
    var accessToken: String? { get }

    // MARK: - Authentication

    /// Fetch the server's public system info (GET /System/Info/Public),
    /// which needs no authentication — read before sign-in to check the
    /// server version
    func fetchPublicServerInfo() async throws -> ServerInfo

    /// Authenticate with the Jellyfin server
    /// - Parameters:
    ///   - username: The username
    ///   - password: The password
    /// - Returns: The authenticated user
    func authenticate(username: String, password: String) async throws -> User

    /// Sign out and clear credentials
    func signOut() async

    /// Fetch the current user's profile from the server (GET /Users/{userId})
    ///
    /// Used to validate a restored session before treating it as authenticated.
    /// - Returns: The current user
    /// - Throws: `APIError.unauthorized` if the token is no longer valid
    func fetchCurrentUser() async throws -> User

    // MARK: - Libraries

    /// Fetch all libraries available to the current user
    /// - Returns: Array of libraries
    func getLibraries() async throws -> [Library]

    /// Count the items directly inside a library — its natural top-level
    /// number (movies for a movie library, series for a TV one).
    ///
    /// This exists because the `ChildCount` the Views endpoint reports is
    /// noise on Jellyfin 10.11 (a different small number on every fetch), so
    /// library sizes come from a real `/Items` query: `limit=0` returns no
    /// items, just `TotalRecordCount`.
    /// - Parameter libraryId: The library ID
    /// - Returns: The count, or nil when the server does not report one
    func getLibraryItemCount(libraryId: String) async throws -> Int?

    /// Fetch one page of items from a library
    /// - Parameters:
    ///   - libraryId: The request's `parentId` — a library ID, or nil to
    ///     fetch across every library. Stays a parameter rather than being
    ///     read off `query.library` because not every parent is a library:
    ///     `getCollectionItems` passes a BoxSet id through here.
    ///   - itemTypes: Which item kinds to return (e.g., `[.movie]`)
    ///   - query: Sort and filter selections
    ///   - limit: Page size
    ///   - startIndex: Starting index for pagination
    /// - Returns: The page of media items plus the total record count
    func getLibraryItems(
        libraryId: String?,
        itemTypes: [MediaType]?,
        query: LibraryQuery,
        limit: Int,
        startIndex: Int,
    ) async throws -> MediaItemPage

    /// Fetch the filter values actually present in a library (genres,
    /// official ratings, years), for building filter menus. A nil
    /// `libraryId` reports the values present across every library.
    func getLibraryFilterOptions(libraryId: String?, itemTypes: [MediaType]?) async throws -> LibraryFilterOptions

    /// Compute the filter values still available under the given query by
    /// scanning the matching items, so menus can hide dead-end options
    /// - Returns: The narrowed options, or nil when the result set is too
    ///   large to scan (callers should fall back to the full options)
    func getLibraryFilterOptions(
        libraryId: String?,
        itemTypes: [MediaType]?,
        matching query: LibraryQuery,
    ) async throws -> LibraryFilterOptions?

    /// Fetch the items inside a collection (BoxSet), in release order.
    /// Collections are folder items, so their children come from the same
    /// items endpoint as library grids (the id maps to `parentId`).
    /// - Parameter collectionId: The BoxSet item ID
    /// - Returns: The collection's items, sorted by premiere date
    func getCollectionItems(collectionId: String) async throws -> [MediaItem]

    // MARK: - Media

    /// Fetch details for a specific media item
    /// - Parameter itemId: The item ID
    /// - Returns: The media item details
    func getMediaItem(itemId: String) async throws -> MediaItem

    /// Fetch items similar to the given item ("More Like This")
    /// - Parameters:
    ///   - itemId: The item ID to find similar items for
    ///   - limit: Maximum number of items to return
    /// - Returns: Similar media items
    func getSimilarItems(itemId: String, limit: Int?) async throws -> [MediaItem]

    /// Search the user's libraries by name, best match first.
    ///
    /// Ordering is relevance, not alphabet: exact title, then whole-title
    /// prefix, then word prefix, then substring, alphabetical within each
    /// tier. Jellyfin has no relevance sort to ask for, so the ranking happens
    /// client-side over a wider fetch window — see `SearchRelevance` for the
    /// policy and why the server cannot supply it.
    /// - Parameters:
    ///   - query: The search term
    ///   - itemTypes: Which item kinds to return (e.g., `[.movie]`)
    ///   - limit: Maximum number of items to return, applied after ranking
    /// - Returns: Matching media items of the requested types, best match first
    func searchItems(query: String, itemTypes: [MediaType], limit: Int?) async throws -> [MediaItem]

    /// Fetch library titles to seed a cold search field with.
    ///
    /// Jellyfin has no endpoint returning suggested search *terms* —
    /// `/Search/Hints` needs a term already and `/Items/Suggestions` is an
    /// unpersonalised random sample despite its name. This is the plain
    /// `/Items` query `jellyfin-web` builds its own search Suggestions section
    /// from: favourite-weighted, then randomised. Callers use the names; the
    /// ids ride along for free.
    /// - Parameter limit: Maximum number of items to return
    /// - Returns: Movies and series, favourites first, otherwise in random order
    func getSearchSuggestions(limit: Int?) async throws -> [MediaItem]

    // MARK: - People

    /// Fetch a person's details. Persons are items on the server, so the ID
    /// is a regular item ID (headshots use the standard image endpoint).
    /// - Parameter personId: The person's item ID
    /// - Returns: The person's details
    func getPerson(personId: String) async throws -> Person

    /// Fetch items featuring a person, newest first
    /// - Parameters:
    ///   - personId: The person's item ID
    ///   - itemTypes: Which item kinds to return (e.g., `[.movie]`)
    ///   - personTypes: Credit-kind filter (e.g., `["Actor"]`); nil for any credit
    ///   - limit: Maximum number of items to return
    /// - Returns: Media items the person is credited on
    func getItemsFeaturingPerson(
        personId: String,
        itemTypes: [MediaType],
        personTypes: [String]?,
        limit: Int?,
    ) async throws -> [MediaItem]

    /// Get the image URL for a media item
    /// - Parameters:
    ///   - itemId: The item ID
    ///   - imageType: The type of image (primary, backdrop, etc.)
    ///   - tag: The image's tag (`ImageTags`, `ParentArtwork`, …). Pass it
    ///     whenever it's known: a tagged request is served with a one-year
    ///     `max-age`. An untagged one gets no explicit lifetime, so it is
    ///     cached only by a `Last-Modified` heuristic and often revalidates
    ///     (#117). The tag changes when the image does, so once the item's
    ///     metadata is fresh, the long lifetime can't serve replaced artwork.
    ///   - maxWidth: Optional maximum width for the image
    ///   - maxHeight: Optional maximum height for the image
    /// - Returns: The image URL
    func getImageURL(itemId: String, imageType: ImageType, tag: String?, maxWidth: Int?, maxHeight: Int?) -> URL

    /// Fetch metadata for the images an item carries — type and pixel
    /// dimensions (GET /Items/{itemId}/Images), so callers can judge whether
    /// an image can fill a large slot before requesting it
    /// - Parameter itemId: The item ID
    /// - Returns: One entry per stored image; types the facade doesn't model
    ///   are omitted
    func getImageInfo(itemId: String) async throws -> [ItemImageInfo]

    // MARK: - Resume

    /// Fetch items the user is currently watching (resume playback)
    /// - Parameter limit: Maximum number of items to return
    /// - Returns: Array of media items with playback progress
    func getResumeItems(limit: Int?) async throws -> [MediaItem]

    // MARK: - Latest

    /// Fetch latest items added to a library
    /// - Parameters:
    ///   - libraryId: The library ID (optional, nil for all libraries)
    ///   - limit: Maximum number of items to return
    /// - Returns: Array of recently added media items
    func getLatestItems(libraryId: String?, limit: Int?) async throws -> [MediaItem]

    /// The id of the movie or episode most recently added to the server, or
    /// nil for an empty server. One tiny request, so Home can ask "is
    /// anything new?" often without re-fetching what it shows (#323).
    func newestAddedItemID() async throws -> String?

    /// Fetch full items — MediaSources included — by id, in one batch
    /// request. The dependable way to get sources for a known small set:
    /// bulk list fields are unreliable for MediaSources (#220), and the
    /// hero's over-fetched `/Latest` window deliberately omits them (#279).
    /// - Parameter ids: Item ids to fetch; order of the result is the
    ///   server's, not the request's
    /// - Returns: The items the server still knows among `ids`
    func getMediaItems(ids: [String]) async throws -> [MediaItem]

    // MARK: - Playback

    /// Fetch playback information for an item (media sources and play session)
    /// - Parameters:
    ///   - itemId: The item ID
    ///   - mediaSourceId: Pin the session to one of the item's media sources
    ///     (a version the viewer picked); nil lets the server lead with its
    ///     default ordering
    ///   - startTimeTicks: Intended start position in ticks
    ///   - audioStreamIndex: Preferred audio stream index
    ///   - subtitleStreamIndex: Preferred subtitle stream index
    ///   - capabilities: What the session's playback engine decodes; the
    ///     DeviceProfile the server negotiates against is derived from it,
    ///     so a different engine sends a different profile (#85)
    /// - Returns: Playback session info with available media sources
    func getPlaybackInfo(
        itemId: String,
        mediaSourceId: String?,
        startTimeTicks: Int64?,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
        capabilities: PlaybackCapabilities,
    ) async throws -> PlaybackSessionInfo

    /// Resolve the stream URL and play method for a media source: the
    /// original file when the source (and requested tracks) allow direct
    /// play, the HLS universal endpoint otherwise
    /// - Parameters:
    ///   - source: The media source chosen from PlaybackInfo
    ///   - parameters: Item and stream selection parameters
    ///   - capabilities: The engine declaration this session negotiated
    ///     with; the hand-built URL's bitrate budget and range declaration
    ///     come from it, so URL and profile can never disagree
    ///   - assumeInterposer: Whether the loopback server will carry this
    ///     session's playlists (the normal case); pass false only on the
    ///     degraded path after the listener failed to start, which restores
    ///     the app-owned TS/H.264 subtitle delivery
    /// - Returns: The stream URL paired with the play method to report
    /// - Throws: `APIError.notAuthenticated` if there is no access token
    func resolveStream(
        for source: MediaSource,
        parameters: StreamParameters,
        capabilities: PlaybackCapabilities,
        assumeInterposer: Bool,
    ) throws -> StreamResolution

    /// Build the `static=true` original-file URL for a media source,
    /// regardless of the negotiated play method. The remux HLS delivery
    /// (#172) reads the original container over HTTP `Range` through this
    /// URL even when the session would otherwise be server HLS.
    /// - Throws: `APIError.notAuthenticated` if there is no access token
    func staticStreamURL(for source: MediaSource, parameters: StreamParameters) throws -> URL

    /// Where the server delivers one text subtitle stream as a file: a
    /// sidecar, or its extraction of a text track embedded in the video. For
    /// a player that draws subtitles itself (#391).
    /// - Returns: The request, or nil when not authenticated
    func subtitleFile(itemId: String, mediaSourceId: String, streamIndex: Int) -> SubtitleFile?

    /// Build the audio-only HLS endpoints for an external-audio remux
    /// session (#249): the server transcodes just the named audio stream to
    /// AAC in segment-addressable form, which the remux delivery muxes into
    /// its own fragments when the session's committed audio stream —
    /// default or selected (#252) — can be neither carried nor decoded
    /// on-device.
    /// - Throws: `APIError.notAuthenticated` if there is no access token
    func audioHLSStream(
        parameters: StreamParameters,
        audioStreamIndex: Int?,
        streamingBitrateCap: Int?,
    ) throws -> AudioHLSStream

    /// Report that playback has started
    func reportPlaybackStart(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
    ) async throws

    /// Report playback progress, including the current track selection so
    /// in-place subtitle switches (no new start report) stay visible server-side
    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        isPaused: Bool,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
    ) async throws

    /// Report that playback has stopped
    func reportPlaybackStopped(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
    ) async throws

    // MARK: - Live TV

    /// Every Live TV channel the user can watch, in channel-number order
    func getLiveChannels() async throws -> [LiveChannel]

    /// Guide programmes that overlap the window, for the given channels,
    /// ordered by start time. A programme already under way at `start` is
    /// included.
    func getLivePrograms(channelIds: [String], from start: Date, to end: Date) async throws -> [LiveProgram]

    /// Open the server's stream for a channel. The server starts reading the
    /// tuner here, so every session opened must end in a stopped report or
    /// in `closeLiveStream`.
    func openLiveStream(channelId: String, capabilities: PlaybackCapabilities) async throws -> LiveStreamSession

    /// Release a live stream that was opened but never reported as started.
    /// A session that did report its start is released by its stopped
    /// report instead; closing it as well would drop the tuner for anyone
    /// else sharing it.
    func closeLiveStream(_ session: LiveStreamSession) async

    // MARK: - Playback Extras

    /// Fetch the ancillary playback data for an item: the trickplay
    /// (seek preview) manifest and chapters
    ///
    /// Both live on the item DTO, not in PlaybackInfo, so this is a single
    /// fields-scoped item fetch shared by everything playback resolves up
    /// front.
    /// - Parameter itemId: The item ID
    /// - Returns: The extras; trickplay is nil and chapters empty when the
    ///   server has no data
    func getPlaybackExtras(itemId: String) async throws -> PlaybackExtras

    /// Build the URL for one chapter image
    /// (`/Items/{itemId}/Images/Chapter/{chapterIndex}`)
    /// - Parameters:
    ///   - itemId: The item the chapter belongs to
    ///   - chapterIndex: The chapter's position in the server's chapter
    ///     array (`Chapter.imageIndex`)
    ///   - tag: The chapter's image tag (`Chapter.imageTag`)
    ///   - maxWidth: Optional maximum width in pixels
    /// - Returns: The chapter image URL
    func chapterImageURL(itemId: String, chapterIndex: Int, tag: String, maxWidth: Int?) -> URL

    /// Build the authenticated URL for one trickplay tile sheet
    /// (`/Videos/{itemId}/Trickplay/{width}/{index}.jpg`)
    ///
    /// Called per scrub movement, so it returns nil instead of throwing
    /// when there is no access token.
    /// - Parameters:
    ///   - itemId: The item the trickplay data belongs to
    ///   - width: The resolution key (`TrickplayInfo.widthKey`)
    ///   - tileIndex: The tile sheet index (`TrickplayTileLocation.tileIndex`)
    ///   - mediaSourceId: The media source the manifest entry is keyed by
    /// - Returns: The tile sheet URL, or nil when not authenticated
    func trickplayTileURL(itemId: String, width: Int, tileIndex: Int, mediaSourceId: String?) -> URL?

    // MARK: - Episodes

    /// Fetch the episode immediately following the given episode
    /// - Parameter episode: The current episode
    /// - Returns: The next episode, or nil if this is the last one (or not an episode)
    func getNextEpisode(after episode: MediaItem) async throws -> MediaItem?

    /// Fetch a series' seasons, in order (Specials come back as season 0)
    func getSeasons(seriesId: String) async throws -> [MediaItem]

    /// Fetch a series' episodes in series order, with user data (watched
    /// state, progress) for the current user. Pass a season id to limit the
    /// fetch to one season; nil returns every episode of the series.
    func getEpisodes(seriesId: String, seasonId: String?) async throws -> [MediaItem]

    /// The episode the user should watch next for a series: the in-progress or
    /// first-unwatched episode per the server's Next Up logic, or nil when the
    /// server has no suggestion (e.g., fully watched, or never started —
    /// callers can fall back to the first episode)
    func getNextUpEpisode(seriesId: String) async throws -> MediaItem?

    /// The user's cross-series Next Up queue: the next episode to watch for
    /// each in-progress series, per the server's Next Up logic. Excludes
    /// never-started series and resumable episodes (those belong to Continue
    /// Watching).
    /// - Parameter limit: Maximum number of episodes to return
    func getNextUpItems(limit: Int?) async throws -> [MediaItem]

    /// The user's most recently played episodes across all libraries, newest
    /// first — the recency signal for ordering Next Up entries by when their
    /// series was last watched (a next-up episode is unwatched, so it carries
    /// no `lastPlayedDate` of its own).
    /// - Parameter limit: Maximum number of episodes to return
    func getRecentlyPlayedEpisodes(limit: Int?) async throws -> [MediaItem]

    // MARK: - Affinity

    /// Recently played movies, with the fields affinity derivation needs.
    ///
    /// Separate from the episode window on purpose: the server applies its
    /// limit to the raw response, so one mixed window filled by a binge
    /// would exclude every film before the client could collapse anything.
    func recentlyPlayedMoviesForAffinity(limit: Int) async throws -> [MediaItem]

    /// Recently played episodes, ids and play dates only. Their own genres
    /// and people are discarded — per-episode credits name that episode's
    /// director, not the show's — so asking for them would fetch a cast list
    /// per episode and throw it away.
    func recentlyPlayedEpisodesForAffinity(limit: Int) async throws -> [MediaItem]

    /// Series metadata for the ids an episode run collapsed to.
    func itemsForAffinity(ids: [String]) async throws -> [MediaItem]

    /// Favorited items, alphabetically. Jellyfin exposes no "date favorited"
    /// field, so alphabetical is the only deterministic truncation available
    /// — and the fingerprint needs a stable window, not an arbitrary one.
    func favoritedItemsForAffinity(limit: Int) async throws -> [MediaItem]

    /// Favorited people, as the existing `Person` model. Not `CastMember`:
    /// `/Persons` returns standalone people with no credit kind, and
    /// `CastMember` requires one.
    func favoritedPeople() async throws -> [Person]

    /// Count-only probe over the affinity universe: every `.movie` and
    /// `.series` on the server, unscoped and recursive.
    ///
    /// Unscoped rather than per-library because `GetItemsParameters.parentID`
    /// is singular, and because summing per-library counts would double-count
    /// a film that also sits in a collection library.
    func affinityItemCount(genres: Set<String>, decades: Set<Int>, personID: String?) async throws -> Int?

    /// A genre shelf's contents: unwatched `.movie` and `.series` in random
    /// order. Random because a sorted window shows the same head of the
    /// alphabet on every rebuild (#324); unwatched because a shelf is for
    /// what to watch next.
    func unplayedItemsForAffinity(genres: Set<String>, decades: Set<Int>, limit: Int) async throws -> [MediaItem]

    // MARK: - User Data

    /// Mark an item as played for the current user
    func markPlayed(itemId: String) async throws

    /// Mark an item as unplayed for the current user
    func markUnplayed(itemId: String) async throws

    /// Add an item to the current user's favorites
    func markFavorite(itemId: String) async throws

    /// Remove an item from the current user's favorites
    func unmarkFavorite(itemId: String) async throws

    /// Tear down the server-side transcode for a play session.
    ///
    /// A protocol requirement (with a no-op default below) rather than an
    /// extension-only method, deliberately: extension-only methods are
    /// statically dispatched, so a call through `any JellyfinClientProtocol`
    /// — which is how every view model and decorator holds the client —
    /// would always hit the no-op and never the real client's
    /// `DELETE /Videos/ActiveEncodings`, silently leaking an ffmpeg per
    /// teardown.
    func stopEncoding(playSessionId: String) async
}

public extension JellyfinClientProtocol {
    /// The normal path: assume the loopback interposer carries the session
    func resolveStream(
        for source: MediaSource,
        parameters: StreamParameters,
        capabilities: PlaybackCapabilities,
    ) throws -> StreamResolution {
        try resolveStream(
            for: source,
            parameters: parameters,
            capabilities: capabilities,
            assumeInterposer: true,
        )
    }

    /// Default no-op so conformances that never transcode need not care;
    /// the real client sends `DELETE /Videos/ActiveEncodings`.
    func stopEncoding(playSessionId _: String) async {}

    /// Default nil so conformances with no server behind them need not care.
    func subtitleFile(itemId _: String, mediaSourceId _: String, streamIndex _: Int) -> SubtitleFile? {
        nil
    }
}

/// Image types available from Jellyfin
public enum ImageType: String, Sendable {
    case primary = "Primary"
    case backdrop = "Backdrop"
    case banner = "Banner"
    case thumb = "Thumb"
    case logo = "Logo"
    case art = "Art"
    case screenshot = "Screenshot"
    case chapter = "Chapter"
}

// MARK: - Configuration

/// Configuration for creating a JellyfinClient
public struct JellyfinClientConfiguration: Sendable {
    /// The server URL
    public let serverURL: URL

    /// Client name reported to the server
    public let clientName: String

    /// Client version reported to the server
    public let clientVersion: String

    /// Device name reported to the server
    public let deviceName: String

    /// Unique device identifier
    public let deviceID: String

    public init(
        serverURL: URL,
        clientName: String = "Jelly Shark",
        clientVersion: String = "0.0.1",
        deviceName: String = "Apple TV",
        deviceID: String = UUID().uuidString,
    ) {
        self.serverURL = serverURL
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.deviceName = deviceName
        self.deviceID = deviceID
    }
}

// MARK: - Default Implementation

/// Default Jellyfin client implementation that wraps the official SDK
///
/// This class provides a clean, app-focused API while leveraging the official
/// Jellyfin SDK (jellyfin-sdk-swift) for all network operations. The SDK handles:
/// - Authentication and session management
/// - Automatic authorization header injection
/// - Date encoding/decoding
/// - Type-safe API requests
///
/// Our wrapper adds:
/// - Clean, domain-specific types (User, MediaItem, Library)
/// - Simplified API surface for common operations
/// - Error translation to app-specific error types
public final class JellyfinClient: JellyfinClientProtocol, @unchecked Sendable {
    // MARK: - Properties

    public let serverURL: URL

    /// The client configuration (kept for device identity in stream URLs)
    private let configuration: JellyfinClientConfiguration

    /// The underlying SDK client
    private let sdkClient: JellyfinAPI.JellyfinClient

    /// Cached current user
    private var _currentUser: User?

    /// Cached user ID for API calls
    private var _userId: String?

    /// Cached access token for URLs that authenticate via query parameter
    private var _accessToken: String?

    /// Open live streams by play session, so reports can name their stream
    /// Not private, so a test can seed it without a server to open a stream on
    let liveStreams = LiveStreamRegistry()

    public var currentUser: User? {
        _currentUser
    }

    public var isAuthenticated: Bool {
        _currentUser != nil
    }

    public var accessToken: String? {
        _accessToken
    }

    // MARK: - Initialization

    /// Create a new JellyfinClient, optionally restoring a previously saved session
    ///
    /// When a saved token and user ID are provided the client can make
    /// authenticated requests immediately, but `isAuthenticated` stays false
    /// until `fetchCurrentUser()` validates the token against the server.
    /// - Parameters:
    ///   - configuration: The client configuration
    ///   - accessToken: A saved access token to restore, if any
    ///   - userID: The saved user ID belonging to the token, if any
    public init(
        configuration: JellyfinClientConfiguration,
        accessToken: String? = nil,
        userID: String? = nil,
    ) {
        self.serverURL = configuration.serverURL
        self.configuration = configuration

        let sdkConfiguration = JellyfinAPI.JellyfinClient.Configuration(
            url: configuration.serverURL,
            accessToken: accessToken,
            client: configuration.clientName,
            deviceName: configuration.deviceName,
            deviceID: configuration.deviceID,
            version: configuration.clientVersion,
        )

        self.sdkClient = JellyfinAPI.JellyfinClient(configuration: sdkConfiguration)
        self._accessToken = accessToken
        self._userId = userID
    }

    // MARK: - Authentication

    public func fetchPublicServerInfo() async throws -> ServerInfo {
        do {
            let response = try await sdkClient.send(Paths.getPublicSystemInfo)
            return ServerInfo(from: response.value)
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func authenticate(username: String, password: String) async throws -> User {
        do {
            let response = try await sdkClient.signIn(username: username, password: password)

            guard let userDto = response.user else {
                throw APIError.unauthorized
            }

            let user = User(from: userDto)
            _currentUser = user
            _userId = userDto.id
            _accessToken = response.accessToken

            return user
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func signOut() async {
        // Ending the session is what revokes the token and drops the device;
        // `DELETE /Auth/Keys/{token}` answers 204 on 10.11.11 and 12.4 yet
        // leaves a session token valid. The SDK's own `signOut()` sends the
        // same request but throws, and sign-out has to finish locally even
        // when the server is gone, so this sends it and ignores failure. The
        // SDK client keeps its now-dead copy (it has no public setter); this
        // client is discarded on sign-out.
        _ = try? await sdkClient.send(Paths.reportSessionEnded)
        _currentUser = nil
        _userId = nil
        _accessToken = nil
    }

    public func fetchCurrentUser() async throws -> User {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let response = try await sdkClient.send(Paths.getUserByID(userID: userId))

            let user = User(from: response.value)
            _currentUser = user

            return user
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    /// Map SDK/transport errors to APIError, surfacing HTTP status codes.
    /// Cancellations pass through unchanged so callers can tell them from
    /// failures (#300).
    static func mapTransportError(_ error: Error) -> any Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return error
        }

        if let apiError = error as? Get.APIError,
           case let .unacceptableStatusCode(statusCode) = apiError
        {
            switch statusCode {
            case 401:
                return APIError.unauthorized
            case 403:
                return APIError.forbidden
            case 404:
                return APIError.notFound
            case 500...:
                return APIError.serverError(statusCode: statusCode)
            default:
                return APIError.httpError(statusCode: statusCode)
            }
        }

        return APIError.networkError(error.localizedDescription)
    }

    // MARK: - Libraries

    public func getLibraries() async throws -> [Library] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetUserViewsParameters()
            parameters.userID = userId

            let response = try await sdkClient.send(
                Paths.getUserViews(parameters: parameters),
            )

            return response.value.items?.compactMap { Library(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getLibraryItemCount(libraryId: String) async throws -> Int? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.parentID = libraryId
            parameters.limit = 0
            parameters.isRecursive = false
            parameters.enableImages = false
            parameters.enableUserData = false
            parameters.enableTotalRecordCount = true

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.totalRecordCount
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getLibraryItems(
        libraryId: String?,
        itemTypes: [MediaType]?,
        query: LibraryQuery,
        limit: Int,
        startIndex: Int,
    ) async throws -> MediaItemPage {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.parentID = libraryId
            parameters.limit = limit
            parameters.startIndex = startIndex
            parameters.isRecursive = true
            // Recursive fetches return a library's entire tree (a TV library
            // yields series + seasons + episodes); the type filter keeps the
            // grid to top-level titles.
            parameters.includeItemTypes = itemTypes.map { $0.compactMap(\.baseItemKind) }
            parameters.fields = [.overview, .genres, .dateCreated, .mediaSources, .recursiveItemCount]
            parameters.sortBy = query.sort.sdkSortBy
            parameters.sortOrder = [query.direction.sdkSortOrder]
            parameters.enableTotalRecordCount = true
            Self.apply(query, to: &parameters)

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            let value = response.value
            return MediaItemPage(
                items: value.items?.compactMap { MediaItem(from: $0) } ?? [],
                startIndex: value.startIndex ?? startIndex,
                totalRecordCount: value.totalRecordCount,
            )
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    /// Translate a query's filter selections onto an items request
    private static func apply(_ query: LibraryQuery, to parameters: inout Paths.GetItemsParameters) {
        parameters.genres = query.genres.isEmpty ? nil : query.genres.sorted()
        parameters.years = query.expandedYears
        parameters.officialRatings = query.officialRatings.isEmpty ? nil : query.officialRatings.sorted()
        parameters.filters = query.sdkFilters
    }

    /// Largest result set the narrowing scan will fetch in one request;
    /// beyond this the scan reports nil and menus fall back to full options.
    /// An unscoped scan (nil `libraryId`) covers every library at once, so it
    /// crosses this line sooner — the menus then simply offer the full
    /// unscoped option lists.
    private static let narrowingScanLimit = 2000

    public func getLibraryFilterOptions(
        libraryId: String?,
        itemTypes: [MediaType]?,
        matching query: LibraryQuery,
    ) async throws -> LibraryFilterOptions? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.parentID = libraryId
            parameters.isRecursive = true
            parameters.includeItemTypes = itemTypes.map { $0.compactMap(\.baseItemKind) }
            // A slim scan: just enough of each matching item to aggregate
            // the filter values still in play
            parameters.fields = [.genres]
            parameters.enableImages = false
            parameters.enableUserData = false
            parameters.limit = Self.narrowingScanLimit
            parameters.enableTotalRecordCount = true
            Self.apply(query, to: &parameters)

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            let value = response.value
            let items = value.items ?? []
            if let total = value.totalRecordCount, total > items.count {
                return nil
            }
            return LibraryFilterOptions(aggregating: items)
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getLibraryFilterOptions(
        libraryId: String?,
        itemTypes: [MediaType]?,
    ) async throws -> LibraryFilterOptions {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let parameters = Paths.GetQueryFiltersLegacyParameters(
                userID: userId,
                parentID: libraryId,
                includeItemTypes: itemTypes.map { $0.compactMap(\.baseItemKind) },
            )

            let response = try await sdkClient.send(
                Paths.getQueryFiltersLegacy(parameters: parameters),
            )

            let value = response.value
            return LibraryFilterOptions(
                genres: value.genres ?? [],
                officialRatings: value.officialRatings ?? [],
                years: value.years ?? [],
            )
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Media

    public func getCollectionItems(collectionId: String) async throws -> [MediaItem] {
        // A BoxSet's id is a valid `parentId`, so its children come from the
        // same paged items endpoint as library grids. Collections are small
        // (a franchise, not a library), so one generously-sized page is
        // plenty — pagination would be over-engineering here.
        try await getLibraryItems(
            libraryId: collectionId,
            itemTypes: nil,
            query: LibraryQuery(sort: .releaseDate, direction: .ascending),
            limit: 200,
            startIndex: 0,
        ).items
    }

    public func getMediaItem(itemId: String) async throws -> MediaItem {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let response = try await sdkClient.send(
                Paths.getItem(itemID: itemId, userID: userId),
            )

            return MediaItem(from: response.value)
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getSimilarItems(itemId: String, limit: Int? = 12) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetSimilarItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.fields = [.overview, .genres, .dateCreated, .recursiveItemCount]

            let response = try await sdkClient.send(
                Paths.getSimilarItems(itemID: itemId, parameters: parameters),
            )

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func searchItems(
        query: String,
        itemTypes: [MediaType] = [.movie, .series, .episode],
        limit: Int? = 40,
    ) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.searchTerm = query
            // Wider than `limit` on purpose: the server can only truncate
            // alphabetically, so a window the size of the caller's cap would
            // let the alphabet decide which matches ranking ever sees.
            parameters.limit = SearchRelevance.fetchWindow(for: limit)
            parameters.isRecursive = true
            parameters.includeItemTypes = itemTypes.compactMap(\.baseItemKind)
            parameters.fields = [.overview, .genres, .dateCreated, .recursiveItemCount]
            // Alphabetical is the *fetch* order, not the order anyone sees:
            // Jellyfin has no relevance sort, and unsorted means undefined, so
            // this is the only deterministic window on offer. It survives as
            // the tie-break inside each relevance tier — see `SearchRelevance`.
            parameters.sortBy = [.sortName]
            parameters.sortOrder = [JellyfinAPI.SortOrder.ascending]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            let items = response.value.items?.compactMap { MediaItem(from: $0) } ?? []
            let ranked = SearchRelevance.ranked(items, matching: query)

            guard let limit else { return ranked }
            return Array(ranked.prefix(limit))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getSearchSuggestions(limit: Int? = 12) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            // Episodes make poor search prompts, and there is no music support
            // to justify `jellyfin-web`'s MusicArtist.
            parameters.includeItemTypes = [.movie, .series]
            // The whole point of the query: the viewer's favourites float to
            // the top, everything else is shuffled.
            parameters.sortBy = [.isFavoriteOrLiked, .random]
            // Titles only — no `fields`, no artwork, no count to page against.
            parameters.imageTypeLimit = 0
            parameters.enableImages = false
            parameters.enableTotalRecordCount = false

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - People

    public func getPerson(personId: String) async throws -> Person {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let response = try await sdkClient.send(
                Paths.getItem(itemID: personId, userID: userId),
            )

            return Person(from: response.value)
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getItemsFeaturingPerson(
        personId: String,
        itemTypes: [MediaType],
        personTypes: [String]?,
        limit: Int?,
    ) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            parameters.personIDs = [personId]
            parameters.personTypes = personTypes
            parameters.includeItemTypes = itemTypes.compactMap(\.baseItemKind)
            parameters.fields = [.overview, .genres, .dateCreated, .recursiveItemCount]
            // Newest work first: recency is the natural read of a filmography.
            parameters.sortBy = [.premiereDate, .productionYear, .sortName]
            parameters.sortOrder = [JellyfinAPI.SortOrder.descending]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getImageURL(
        itemId: String,
        imageType: ImageType,
        tag: String?,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
    ) -> URL {
        // Append to the server URL rather than overwriting the path,
        // so servers hosted under a path prefix (e.g. /jellyfin) keep working
        let endpoint = serverURL
            .appendingPathComponent("Items")
            .appendingPathComponent(itemId)
            .appendingPathComponent("Images")
            .appendingPathComponent(imageType.rawValue)

        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return serverURL
        }

        var queryItems: [URLQueryItem] = []
        if let maxWidth {
            queryItems.append(URLQueryItem(name: "maxWidth", value: String(maxWidth)))
        }
        if let maxHeight {
            queryItems.append(URLQueryItem(name: "maxHeight", value: String(maxHeight)))
        }
        if let tag {
            queryItems.append(URLQueryItem(name: "tag", value: tag))
        }

        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        return components.url ?? serverURL
    }

    public func getImageInfo(itemId: String) async throws -> [ItemImageInfo] {
        do {
            let response = try await sdkClient.send(
                Paths.getItemImageInfos(itemID: itemId),
            )
            return response.value.compactMap { ItemImageInfo(from: $0) }
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Resume

    public func getResumeItems(limit: Int? = 10) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetResumeItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.fields = [.overview, .genres, .dateCreated]
            parameters.mediaTypes = [.video]

            let response = try await sdkClient.send(
                Paths.getResumeItems(parameters: parameters),
            )

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Latest

    public func getLatestItems(libraryId: String? = nil, limit: Int? = 16) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetLatestMediaParameters()
            parameters.userID = userId
            parameters.parentID = libraryId
            parameters.limit = limit
            // No `.mediaSources` here: the hero over-fetches this endpoint
            // (the server applies `limit` before grouping, #279), and a
            // 100+-item window of full source/stream lists is real payload
            // on every cold Home load. The hero fills sources for just its
            // curated few via `getMediaItems(ids:)` instead (#147's picker
            // still gets them).
            // `.recursiveItemCount` is two ints per item and the only
            // source of a series' watched fraction — a container carries no
            // playback position. (`.childCount` comes back as 0 here.)
            parameters.fields = [.overview, .genres, .dateCreated, .recursiveItemCount]

            let response = try await sdkClient.send(
                Paths.getLatestMedia(parameters: parameters),
            )

            return response.value.compactMap { MediaItem(from: $0) }
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func newestAddedItemID() async throws -> String? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = 1
            parameters.isRecursive = true
            // `/Latest` groups episodes under their series, so a new episode
            // of a show already at the top would not change its answer.
            parameters.includeItemTypes = [.movie, .episode]
            // The name breaks ties: a bulk copy can stamp many files with one
            // date, and an unstable top row would read as new on every check.
            parameters.sortBy = [.dateCreated, .sortName]
            parameters.sortOrder = [JellyfinAPI.SortOrder.descending, JellyfinAPI.SortOrder.descending]
            parameters.enableImages = false
            parameters.enableUserData = false

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.items?.first?.id
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getMediaItems(ids: [String]) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }
        guard !ids.isEmpty else {
            return []
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.ids = ids
            // Same fields as the list fetches whose items these enrich,
            // plus the MediaSources the ids-filtered endpoint serves
            // dependably (#220).
            parameters.fields = [.overview, .genres, .dateCreated, .mediaSources, .recursiveItemCount]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Playback

    public func getPlaybackInfo(
        itemId: String,
        mediaSourceId: String?,
        startTimeTicks: Int64?,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
        capabilities: PlaybackCapabilities,
    ) async throws -> PlaybackSessionInfo {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let body = JellyfinAPI.PlaybackInfoDto(
                audioStreamIndex: audioStreamIndex,
                deviceProfile: JellyfinAPI.DeviceProfile(capabilities: capabilities),
                enableDirectPlay: true,
                enableDirectStream: true,
                enableTranscoding: true,
                isAutoOpenLiveStream: true,
                // Without an explicit budget the server applies a low default
                // bitrate cap and refuses direct play for most real files
                // (observed: ~2.5 Mbps cutoff). Apple TV is a wired/strong-
                // wifi LAN device; the engine declares a generous ceiling.
                maxStreamingBitrate: capabilities.maxStreamingBitrate,
                mediaSourceID: mediaSourceId,
                startTimeTicks: startTimeTicks.map(Int.init),
                subtitleStreamIndex: subtitleStreamIndex,
                userID: userId,
            )

            let response = try await sdkClient.send(
                Paths.getPostedPlaybackInfo(itemID: itemId, body),
            )

            if let errorCode = response.value.errorCode {
                throw APIError.playbackNotPossible(errorCode.rawValue)
            }

            let sessionInfo = PlaybackSessionInfo(from: response.value)

            guard !sessionInfo.mediaSources.isEmpty else {
                throw APIError.noPlayableMediaSources
            }

            return sessionInfo
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func resolveStream(
        for source: MediaSource,
        parameters: StreamParameters,
        capabilities: PlaybackCapabilities,
        assumeInterposer: Bool,
    ) throws -> StreamResolution {
        guard let accessToken = _accessToken else {
            throw APIError.notAuthenticated
        }

        let method = source.playMethod(
            audioStreamIndex: parameters.audioStreamIndex,
            subtitleStreamIndex: parameters.subtitleStreamIndex,
        )

        let url: URL? = switch method {
        case .directPlay:
            StreamURLBuilder.directPlayURL(
                serverURL: serverURL,
                accessToken: accessToken,
                deviceId: configuration.deviceID,
                parameters: parameters,
                container: source.container,
                eTag: source.eTag,
            )
        case .directStream, .transcode:
            StreamURLBuilder.hlsURL(
                serverURL: serverURL,
                accessToken: accessToken,
                deviceId: configuration.deviceID,
                parameters: parameters,
                subtitleMethod: source.subtitleRequiresBurnIn(at: parameters.subtitleStreamIndex) ? .encode : .hls,
                assumeInterposer: assumeInterposer,
                sourceVideoCodec: source.videoCodec,
                hevcRangeTypes: capabilities.hevcRangeTypesParameter,
                maxStreamingBitrate: capabilities.maxStreamingBitrate,
                eTag: source.eTag,
            )
        }

        guard let url else {
            throw APIError.invalidURL
        }

        return StreamResolution(url: url, playMethod: method)
    }

    public func staticStreamURL(for source: MediaSource, parameters: StreamParameters) throws -> URL {
        guard let accessToken = _accessToken else {
            throw APIError.notAuthenticated
        }
        guard let url = StreamURLBuilder.directPlayURL(
            serverURL: serverURL,
            accessToken: accessToken,
            deviceId: configuration.deviceID,
            parameters: parameters,
            container: source.container,
            eTag: source.eTag,
        ) else {
            throw APIError.invalidURL
        }
        return url
    }

    public func subtitleFile(itemId: String, mediaSourceId: String, streamIndex: Int) -> SubtitleFile? {
        guard let accessToken = _accessToken else {
            return nil
        }
        return StreamURLBuilder.subtitleFile(
            serverURL: serverURL,
            accessToken: accessToken,
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            streamIndex: streamIndex,
        )
    }

    public func audioHLSStream(
        parameters: StreamParameters,
        audioStreamIndex: Int?,
        streamingBitrateCap: Int?,
    ) throws -> AudioHLSStream {
        guard let accessToken = _accessToken else {
            throw APIError.notAuthenticated
        }
        guard let stream = StreamURLBuilder.audioHLSStream(
            serverURL: serverURL,
            accessToken: accessToken,
            deviceId: configuration.deviceID,
            parameters: parameters,
            audioStreamIndex: audioStreamIndex,
            audioBitrate: StreamURLBuilder.remuxAudioBitrate(cappedTo: streamingBitrateCap),
        ) else {
            throw APIError.invalidURL
        }
        return stream
    }

    /// Ask the server to stop the transcode backing a play session. A
    /// rebuild abandons its old PlaySessionId without a stopped report, so
    /// without this the orphaned ffmpeg runs until the server's idle
    /// timeout. Fire-and-forget: failure only delays that cleanup.
    ///
    /// Hand-built because Jellyfin 12 dropped this endpoint from its API
    /// document, so the generated SDK has no `Paths` call for it. Both 10.11.11
    /// and 12.4 still stop the transcode when it arrives (#291). The request
    /// matches the one SDK 0.6.0 generated: same path, method and query names.
    public func stopEncoding(playSessionId: String) async {
        _ = try? await sdkClient.send(Request<Void>(
            path: "/Videos/ActiveEncodings",
            method: "DELETE",
            query: [("deviceId", configuration.deviceID), ("playSessionId", playSessionId)],
            id: "StopEncodingProcess",
        ))
    }

    public func reportPlaybackStart(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
    ) async throws {
        do {
            let info = JellyfinAPI.PlaybackStateInfo(
                audioStreamIndex: audioStreamIndex,
                canSeek: true,
                isPaused: false,
                itemID: itemId,
                liveStreamID: liveStreams.liveStreamId(forPlaySession: playSessionId),
                mediaSourceID: mediaSourceId,
                playMethod: JellyfinAPI.PlayMethod(from: playMethod),
                playSessionID: playSessionId,
                positionTicks: Int(positionTicks),
                subtitleStreamIndex: subtitleStreamIndex,
            )

            _ = try await sdkClient.send(Paths.reportPlaybackStart(info))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        isPaused: Bool,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
    ) async throws {
        do {
            let info = JellyfinAPI.PlaybackStateInfo(
                audioStreamIndex: audioStreamIndex,
                canSeek: true,
                isPaused: isPaused,
                itemID: itemId,
                liveStreamID: liveStreams.liveStreamId(forPlaySession: playSessionId),
                mediaSourceID: mediaSourceId,
                playMethod: JellyfinAPI.PlayMethod(from: playMethod),
                playSessionID: playSessionId,
                positionTicks: Int(positionTicks),
                subtitleStreamIndex: subtitleStreamIndex,
            )

            _ = try await sdkClient.send(Paths.reportPlaybackProgress(info))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func reportPlaybackStopped(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
    ) async throws {
        do {
            let info = JellyfinAPI.PlaybackStopInfo(
                itemID: itemId,
                liveStreamID: liveStreams.liveStreamId(forPlaySession: playSessionId),
                mediaSourceID: mediaSourceId,
                playSessionID: playSessionId,
                positionTicks: Int(positionTicks),
            )

            // The session is over whether or not the report lands, so the
            // entry goes either way.
            defer { liveStreams.forget(playSession: playSessionId) }
            _ = try await sdkClient.send(Paths.reportPlaybackStopped(info))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Live TV

    public func getLiveChannels() async throws -> [LiveChannel] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetLiveTvChannelsParameters()
            parameters.userID = userId
            parameters.enableUserData = false
            // Favourites-first is the server default; the guide wants plain
            // channel order.
            parameters.enableFavoriteSorting = false

            let response = try await sdkClient.send(Paths.getLiveTvChannels(parameters: parameters))
            return response.value.items?.compactMap { LiveChannel(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getLivePrograms(channelIds: [String], from start: Date, to end: Date) async throws -> [LiveProgram] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }
        guard !channelIds.isEmpty else {
            return []
        }

        do {
            // The POST form: the channel ids ride in the body. In a GET's
            // query, a few hundred channels pass the server's limit on the
            // request line. Both forms returned the same programmes on
            // Jellyfin 10.11.11 (checked 2026-11-12).
            let body = JellyfinAPI.GetProgramsDto(
                channelIDs: channelIds,
                enableTotalRecordCount: false,
                enableUserData: false,
                fields: [.overview, .genres],
                // Overlap, not containment: ends after the window opens and
                // starts before it closes, so a programme already under way
                // is returned.
                maxStartDate: end,
                minEndDate: start,
                sortBy: [.startDate],
                userID: userId,
            )

            let response = try await sdkClient.send(Paths.getPrograms(body))
            return response.value.items?.compactMap { LiveProgram(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func openLiveStream(channelId: String, capabilities: PlaybackCapabilities) async throws -> LiveStreamSession {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            let body = JellyfinAPI.PlaybackInfoDto(
                deviceProfile: JellyfinAPI.DeviceProfile(liveCapabilities: capabilities),
                enableDirectPlay: false,
                enableDirectStream: true,
                enableTranscoding: true,
                isAutoOpenLiveStream: true,
                maxStreamingBitrate: capabilities.maxStreamingBitrate,
                userID: userId,
            )

            let response = try await sdkClient.send(Paths.getPostedPlaybackInfo(itemID: channelId, body))

            if let errorCode = response.value.errorCode {
                throw APIError.playbackNotPossible(errorCode.rawValue)
            }
            guard let source = response.value.mediaSources?.first, let sourceId = source.id else {
                // The request asked the server to open the tuner, so an
                // answer this code cannot use may still have one running.
                for liveStreamId in (response.value.mediaSources ?? []).compactMap(\.liveStreamID) {
                    _ = try? await sdkClient.send(Paths.closeLiveStream(liveStreamID: liveStreamId))
                }
                throw APIError.noPlayableMediaSources
            }

            let opened = { (url: URL) in
                LiveStreamSession(
                    url: url,
                    playSessionId: response.value.playSessionID,
                    mediaSourceId: sourceId,
                    liveStreamId: source.liveStreamID,
                )
            }
            guard let path = source.transcodingURL,
                  let url = LiveStreamURL.resolve(serverURL: serverURL, path: path)
            else {
                // The server opened the tuner but gave nothing playable:
                // release it rather than leave it running.
                if let liveStreamId = source.liveStreamID {
                    _ = try? await sdkClient.send(Paths.closeLiveStream(liveStreamID: liveStreamId))
                }
                throw APIError.noLiveStream
            }

            let session = opened(url)
            liveStreams.register(session)
            return session
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    /// Fire-and-forget: failure only delays the server's own cleanup.
    public func closeLiveStream(_ session: LiveStreamSession) async {
        liveStreams.forget(playSession: session.playSessionId)
        guard let liveStreamId = session.liveStreamId else { return }
        _ = try? await sdkClient.send(Paths.closeLiveStream(liveStreamID: liveStreamId))
    }

    // MARK: - Playback Extras

    public func getPlaybackExtras(itemId: String) async throws -> PlaybackExtras {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            // Trickplay, chapters, and people are not part of
            // Paths.getItem's fixed response shape; the ids-filtered items
            // endpoint is the way to request those fields explicitly.
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.ids = [itemId]
            parameters.fields = [.trickplay, .chapters, .people]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            guard let dto = response.value.items?.first else {
                return PlaybackExtras()
            }
            return PlaybackExtras(
                trickplay: dto.trickplay.flatMap { TrickplayManifest(from: $0) },
                chapters: Chapter.chapters(from: dto.chapters ?? []),
                people: CastMember.members(from: dto.people ?? []),
                // Not a requested field: this endpoint is user-scoped, so
                // user data comes back regardless. Reading it costs nothing
                // and is the only fresh copy the player gets (#189).
                userData: dto.userData.map { UserData(from: $0) },
            )
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func chapterImageURL(itemId: String, chapterIndex: Int, tag: String, maxWidth: Int?) -> URL {
        let endpoint = serverURL
            .appendingPathComponent("Items")
            .appendingPathComponent(itemId)
            .appendingPathComponent("Images")
            .appendingPathComponent(ImageType.chapter.rawValue)
            .appendingPathComponent(String(chapterIndex))

        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return endpoint
        }

        var queryItems = [URLQueryItem(name: "tag", value: tag)]
        if let maxWidth {
            queryItems.append(URLQueryItem(name: "maxWidth", value: String(maxWidth)))
        }
        components.queryItems = queryItems
        return components.url ?? endpoint
    }

    public func trickplayTileURL(itemId: String, width: Int, tileIndex: Int, mediaSourceId: String?) -> URL? {
        guard let accessToken = _accessToken else {
            return nil
        }

        return StreamURLBuilder.trickplayTileURL(
            serverURL: serverURL,
            accessToken: accessToken,
            deviceId: configuration.deviceID,
            itemId: itemId,
            width: width,
            tileIndex: tileIndex,
            mediaSourceId: mediaSourceId,
        )
    }

    // MARK: - Episodes

    public func getNextEpisode(after episode: MediaItem) async throws -> MediaItem? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        guard episode.type == .episode, let seriesId = episode.seriesId else {
            return nil
        }

        do {
            let parameters = Paths.GetEpisodesParameters(
                userID: userId,
                fields: [.overview, .mediaSources],
                startItemID: episode.id,
                limit: 2,
            )

            let response = try await sdkClient.send(
                Paths.getEpisodes(seriesID: seriesId, parameters: parameters),
            )

            let items = response.value.items ?? []

            // The first item is the current episode; the next one follows it
            guard items.count >= 2, items[0].id == episode.id else {
                return nil
            }

            return MediaItem(from: items[1])
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getSeasons(seriesId: String) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetSeasonsParameters()
            parameters.userID = userId

            let response = try await sdkClient.send(
                Paths.getSeasons(seriesID: seriesId, parameters: parameters),
            )

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getEpisodes(seriesId: String, seasonId: String?) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetEpisodesParameters()
            parameters.userID = userId
            parameters.seasonID = seasonId
            // Overview feeds a future synopsis treatment on the cards; user
            // data (watched/progress) rides along by default.
            parameters.fields = [.overview]

            let response = try await sdkClient.send(
                Paths.getEpisodes(seriesID: seriesId, parameters: parameters),
            )

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getNextUpEpisode(seriesId: String) async throws -> MediaItem? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetNextUpParameters()
            parameters.userID = userId
            parameters.seriesID = seriesId
            parameters.limit = 1
            // A never-started series still answers with its first episode, so
            // the hero Play button always has a target. The server does that
            // for a per-series query on its own; the old disableFirstEpisode
            // switch was ignored by 10.11 and is gone from 12 (#291).
            parameters.enableResumable = true

            let response = try await sdkClient.send(
                Paths.getNextUp(parameters: parameters),
            )

            return response.value.items?.first.map { MediaItem(from: $0) }
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getNextUpItems(limit: Int?) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetNextUpParameters()
            parameters.userID = userId
            parameters.limit = limit
            // Unlike the per-series variant: exclude resumable episodes (those
            // already surface in Continue Watching). Never-started series stay
            // out of this list on the server's own rule, not a parameter.
            parameters.enableResumable = false
            // `dateCreated` lets the merged Continue Watching lane rank a
            // just-added episode of an actively watched show by its arrival.
            parameters.fields = [.overview, .dateCreated]

            let response = try await sdkClient.send(
                Paths.getNextUp(parameters: parameters),
            )

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func getRecentlyPlayedEpisodes(limit: Int?) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            parameters.includeItemTypes = [.episode]
            parameters.filters = [.isPlayed]
            parameters.sortBy = [.datePlayed]
            parameters.sortOrder = [JellyfinAPI.SortOrder.descending]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))

            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - Affinity

    /// Fields every affinity fetch whose values reach a bucket must request.
    /// One constant so they cannot drift apart — a ratio computed from two
    /// differently-shaped fetches is nonsense. The episode window is
    /// deliberately outside this: it only produces ids.
    ///
    /// Computed, not stored: the SDK's `ItemFields` is not `Sendable`, so a
    /// stored static would be flagged as shared mutable state.
    private static var affinityFields: [ItemFields] {
        [.genres, .people]
    }

    public func recentlyPlayedMoviesForAffinity(limit: Int) async throws -> [MediaItem] {
        try await playedItems(types: [.movie], limit: limit, fields: Self.affinityFields)
    }

    public func recentlyPlayedEpisodesForAffinity(limit: Int) async throws -> [MediaItem] {
        try await playedItems(types: [.episode], limit: limit, fields: [])
    }

    private func playedItems(
        types: [JellyfinAPI.BaseItemKind],
        limit: Int,
        fields: [ItemFields],
    ) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            parameters.includeItemTypes = types
            parameters.filters = [.isPlayed]
            parameters.sortBy = [.datePlayed]
            parameters.sortOrder = [JellyfinAPI.SortOrder.descending]
            parameters.fields = fields.isEmpty ? nil : fields
            parameters.enableImages = false

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func itemsForAffinity(ids: [String]) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }
        guard !ids.isEmpty else { return [] }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.ids = ids
            parameters.fields = Self.affinityFields
            parameters.enableImages = false

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func favoritedItemsForAffinity(limit: Int) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            parameters.includeItemTypes = [.movie, .series]
            parameters.filters = [.isFavorite]
            // No "date favorited" exists on the server, so the window is
            // alphabetical: stable truncation beats arbitrary truncation.
            parameters.sortBy = [.sortName]
            parameters.sortOrder = [JellyfinAPI.SortOrder.ascending]
            parameters.fields = Self.affinityFields
            parameters.enableImages = false

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func favoritedPeople() async throws -> [Person] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetPersonsParameters()
            parameters.userID = userId
            parameters.isFavorite = true

            let response = try await sdkClient.send(Paths.getPersons(parameters: parameters))
            return response.value.items?.compactMap { person in
                guard let id = person.id, let name = person.name else { return nil }
                return Person(id: id, name: name)
            } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func affinityItemCount(
        genres: Set<String>,
        decades: Set<Int>,
        personID: String?,
    ) async throws -> Int? {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = 0
            parameters.isRecursive = true
            parameters.includeItemTypes = [.movie, .series]
            parameters.enableImages = false
            parameters.enableUserData = false
            parameters.enableTotalRecordCount = true
            if !genres.isEmpty {
                parameters.genres = Array(genres).sorted()
            }
            if !decades.isEmpty {
                parameters.years = decades.sorted().flatMap { decade in (decade ..< decade + 10).map(\.self) }
            }
            if let personID {
                parameters.personIDs = [personID]
            }

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.totalRecordCount
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func unplayedItemsForAffinity(
        genres: Set<String>,
        decades: Set<Int>,
        limit: Int,
    ) async throws -> [MediaItem] {
        guard let userId = _userId else {
            throw APIError.notAuthenticated
        }

        do {
            var parameters = Paths.GetItemsParameters()
            parameters.userID = userId
            parameters.limit = limit
            parameters.isRecursive = true
            parameters.includeItemTypes = [.movie, .series]
            // The card fields `getLibraryItems` asks for, so a shelf card
            // renders the same as it did from that fetch.
            parameters.fields = [.overview, .genres, .dateCreated, .mediaSources, .recursiveItemCount]
            // Filters go through the grid's own translation so a shelf's
            // contents match the population its ratio was measured against.
            Self.apply(LibraryQuery(genres: genres, decades: decades, watched: .unplayed), to: &parameters)
            parameters.sortBy = [.random]

            let response = try await sdkClient.send(Paths.getItems(parameters: parameters))
            return response.value.items?.compactMap { MediaItem(from: $0) } ?? []
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    // MARK: - User Data

    public func markPlayed(itemId: String) async throws {
        do {
            _ = try await sdkClient.send(Paths.markPlayedItem(itemID: itemId, userID: _userId))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func markUnplayed(itemId: String) async throws {
        do {
            _ = try await sdkClient.send(Paths.markUnplayedItem(itemID: itemId, userID: _userId))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func markFavorite(itemId: String) async throws {
        do {
            _ = try await sdkClient.send(Paths.markFavoriteItem(itemID: itemId, userID: _userId))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }

    public func unmarkFavorite(itemId: String) async throws {
        do {
            _ = try await sdkClient.send(Paths.unmarkFavoriteItem(itemID: itemId, userID: _userId))
        } catch let error as APIError {
            throw error
        } catch {
            throw Self.mapTransportError(error)
        }
    }
}

// MARK: - Convenience Extensions

public extension JellyfinClientProtocol {
    /// Get the image URL with default parameters
    func getImageURL(itemId: String, imageType: ImageType) -> URL {
        getImageURL(itemId: itemId, imageType: imageType, tag: nil, maxWidth: nil, maxHeight: nil)
    }

    /// An untagged image URL, for callers that hold no tag — it is cached only
    /// heuristically and often revalidates (see the protocol requirement)
    func getImageURL(itemId: String, imageType: ImageType, maxWidth: Int?, maxHeight: Int?) -> URL {
        getImageURL(itemId: itemId, imageType: imageType, tag: nil, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    /// Get the URL for a user's profile image: `/Users/{userId}/Images/Primary`
    /// - Parameters:
    ///   - userId: The user ID
    ///   - maxWidth: Optional maximum width for the image
    /// - Returns: The user image URL
    func getUserImageURL(userId: String, maxWidth: Int? = nil) -> URL {
        let endpoint = serverURL
            .appendingPathComponent("Users")
            .appendingPathComponent(userId)
            .appendingPathComponent("Images")
            .appendingPathComponent("Primary")

        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            return serverURL
        }

        if let maxWidth {
            components.queryItems = [URLQueryItem(name: "maxWidth", value: String(maxWidth))]
        }

        return components.url ?? serverURL
    }
}
