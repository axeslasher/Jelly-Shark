import Foundation
import JellyfinKit

enum MockError: Error { case boom }

/// The shared `JellyfinClientProtocol` stub for the Features test suites —
/// Search, Home, Library, MediaDetail, PersonDetail, GenreShelves, GenreCard,
/// ServerConnection and Playback. Every protocol method is stubbed here, with
/// per-suite response hooks and recorded-call arrays for assertions.
final class MockJellyfinClient: JellyfinClientProtocol, @unchecked Sendable {
    /// Guards the recording arrays: the view model fans narrowing scans out
    /// concurrently, so unsynchronized appends would race
    private let lock = NSLock()

    /// Tests parked in `recorded(_:)`, each with the condition it waits for
    private var recordWaiters: [Int: (condition: @Sendable (MockJellyfinClient) -> Bool, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var nextRecordWaiterID = 0
    /// Waiters cancelled before they parked, so parking returns at once
    private var cancelledRecordWaiters: Set<Int> = []

    /// Suspends until `condition` holds. Rechecked each time the mock records
    /// a playback report, a stopped encode or a closed live stream, so a
    /// test waits on the call itself and not on a clock.
    ///
    /// Cancellation returns early, so a call that never comes ends the test
    /// at its time limit instead of leaving its task parked here.
    func recorded(_ condition: @escaping @Sendable (MockJellyfinClient) -> Bool) async {
        let id = lock.withLock {
            nextRecordWaiterID += 1
            return nextRecordWaiterID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock {
                    if cancelledRecordWaiters.remove(id) != nil || condition(self) {
                        return true
                    }
                    recordWaiters[id] = (condition, continuation)
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let parked = lock.withLock {
                let parked = recordWaiters.removeValue(forKey: id)
                if parked == nil {
                    cancelledRecordWaiters.insert(id)
                }
                return parked
            }
            parked?.continuation.resume()
        }
    }

    private func signalRecorded() {
        let ready = lock.withLock {
            let ids = recordWaiters.filter { $0.value.condition(self) }.map(\.key)
            return ids.compactMap { recordWaiters.removeValue(forKey: $0) }
        }
        ready.forEach { $0.continuation.resume() }
    }

    let serverURL = URL(string: "https://example.com")!
    var currentUser: User?
    var isAuthenticated: Bool {
        currentUser != nil
    }

    var accessToken: String?

    /// Recorded calls
    var playbackInfoRequests: [(itemId: String, startTimeTicks: Int64?, audioStreamIndex: Int?, subtitleStreamIndex: Int?)] = []

    /// The `mediaSourceId` pin of each `getPlaybackInfo` call, in order
    /// (parallel to `playbackInfoRequests`)
    var playbackInfoMediaSourceIds: [String?] = []
    var streamResolutions: [(sourceId: String, parameters: StreamParameters, playMethod: PlayMethod)] = []
    var startReports: [(itemId: String, positionTicks: Int64, playMethod: PlayMethod)] = []
    var progressReports: [(itemId: String, positionTicks: Int64, isPaused: Bool, playMethod: PlayMethod, audioStreamIndex: Int?, subtitleStreamIndex: Int?)] = []
    var stopReports: [(itemId: String, positionTicks: Int64)] = []
    var nextEpisodeRequests: [String] = []
    var fetchCurrentUserCallCount = 0

    /// Stubbed responses
    var playbackInfoResult: Result<PlaybackSessionInfo, Error> = .success(
        PlaybackSessionInfo(
            playSessionId: "session-1",
            mediaSources: [MediaSource(id: "source-1")],
        ),
    )
    var nextEpisodeResult: MediaItem?
    var fetchCurrentUserResult: Result<User, Error> = .success(User(id: "user-1", name: "demo"))
    var librariesResult: Result<[Library], Error> = .success([])
    /// Per-library counts served to `getLibraryItemCount`; a missing id
    /// reports no count
    var libraryCountResults: [String: Result<Int?, Error>] = [:]
    var libraryCountRequests: [String] = []
    /// Search calls in arrival order. Each search now fans out one query per
    /// item type, so the types are recorded alongside the term.
    var searchQueries: [(query: String, itemTypes: [MediaType])] = []
    /// Served (filtered to the requested types) when `searchHandler` is nil
    var searchResult: Result<[MediaItem], Error> = .success([])
    var personResult: Result<Person, Error> = .success(Person(id: "person-id", name: "Person"))
    var itemsFeaturingPersonRequests: [(personId: String, itemTypes: [MediaType])] = []
    var libraryItemsRequests: [(
        libraryId: String?,
        itemTypes: [MediaType]?,
        query: LibraryQuery,
        limit: Int,
        startIndex: Int,
    )] = []
    /// Pages served in request order; the last page repeats once exhausted
    var libraryItemsPages: [Result<MediaItemPage, Error>] = [
        .success(MediaItemPage(items: [], startIndex: 0, totalRecordCount: 0)),
    ]
    /// Optional gate awaited before serving a library page, for in-flight tests
    var libraryItemsDelay: (() async -> Void)?
    /// Per-library pages, keyed by the requested scope (nil is the unscoped
    /// request) rather than by request order — for suites where several
    /// callers each fetch their own library and an order-indexed stub would
    /// only assert that they asked in the order the test happened to write
    /// (the visionOS library cards, #138: one view model per card). Falls back
    /// to `libraryItemsPages` when nil.
    ///
    /// `@Sendable` on purpose: this is called from a nonisolated async method,
    /// so a stub that reached back into a `@MainActor` suite would trap at
    /// runtime and take the whole test host down. The annotation turns that
    /// into a compile error at the call site that wrote it.
    var libraryItemsHandler: (@Sendable (String?) -> Result<MediaItemPage, Error>)?
    var filterOptionsResult: Result<LibraryFilterOptions, Error> = .success(.empty)
    /// Per-library filter options (the genre builds fan out per library);
    /// falls back to `filterOptionsResult` when nil
    var filterOptionsHandler: ((String) -> Result<LibraryFilterOptions, Error>)?
    /// Library scopes the full-options endpoint was asked about, in order;
    /// nil is the unscoped (every library) request
    var filterOptionsRequests: [String?] = []
    var narrowedOptionsRequests: [LibraryQuery] = []
    var narrowedOptionsResult: Result<LibraryFilterOptions?, Error> = .success(nil)
    /// Per-scan-query results; falls back to narrowedOptionsResult when nil
    var narrowedOptionsHandler: ((LibraryQuery) -> Result<LibraryFilterOptions?, Error>)?

    /// Served to `fetchPublicServerInfo`; defaults to the minimum supported
    /// version so connect tests that don't care about it pass the check
    var serverInfoResult: Result<ServerInfo, Error> = .success(
        ServerInfo(serverName: "Mock", version: ServerInfo.minimumVersion, id: "server-1"),
    )
    /// Optional gate awaited before serving the server info, so restore tests
    /// can show the instant connect doesn't wait on the version check
    var serverInfoDelay: (() async -> Void)?
    var authenticateCallCount = 0
    /// The user and token a sign-in issues, so profile tests can sign in as
    /// a second user
    var authenticatedUserID = "user-1"
    var issuedAccessToken = "token-1"
    /// Thrown by `authenticate` when set, as wrong credentials would
    var authenticateError: (any Error)?
    var signOutCallCount = 0
    /// Optional gate awaited before signing out, so a test can hold a
    /// sign-out on the network while it tries something else
    var signOutDelay: (() async -> Void)?

    func fetchPublicServerInfo() async throws -> ServerInfo {
        await serverInfoDelay?()
        return try serverInfoResult.get()
    }

    func authenticate(username: String, password _: String) async throws -> User {
        authenticateCallCount += 1
        if let authenticateError {
            throw authenticateError
        }
        let user = User(id: authenticatedUserID, name: username)
        currentUser = user
        accessToken = issuedAccessToken
        return user
    }

    func signOut() async {
        signOutCallCount += 1
        await signOutDelay?()
        currentUser = nil
        accessToken = nil
    }

    /// Optional gate awaited before serving the current user, so restore
    /// tests can hold background validation in flight
    var fetchCurrentUserDelay: (() async -> Void)?

    func fetchCurrentUser() async throws -> User {
        fetchCurrentUserCallCount += 1
        await fetchCurrentUserDelay?()
        let user = try fetchCurrentUserResult.get()
        currentUser = user
        return user
    }

    /// Optional gate awaited before serving the library list
    var librariesDelay: (() async -> Void)?

    func getLibraries() async throws -> [Library] {
        await librariesDelay?()
        return try librariesResult.get()
    }

    func getLibraryItemCount(libraryId: String) async throws -> Int? {
        let result = lock.withLock {
            libraryCountRequests.append(libraryId)
            return libraryCountResults[libraryId] ?? .success(nil)
        }
        return try result.get()
    }

    func getLibraryItems(
        libraryId: String?,
        itemTypes: [MediaType]?,
        query: LibraryQuery,
        limit: Int,
        startIndex: Int,
    ) async throws -> MediaItemPage {
        let result: Result<MediaItemPage, Error> = lock.withLock {
            libraryItemsRequests.append((libraryId, itemTypes, query, limit, startIndex))
            if let libraryItemsHandler {
                return libraryItemsHandler(libraryId)
            }
            let index = min(libraryItemsRequests.count - 1, libraryItemsPages.count - 1)
            return libraryItemsPages[index]
        }
        await libraryItemsDelay?()
        return try result.get()
    }

    var filterOptionsDelay: (() async -> Void)?

    func getLibraryFilterOptions(libraryId: String?, itemTypes _: [MediaType]?) async throws -> LibraryFilterOptions {
        let result: Result<LibraryFilterOptions, Error> = lock.withLock {
            filterOptionsRequests.append(libraryId)
            return libraryId.flatMap { filterOptionsHandler?($0) } ?? filterOptionsResult
        }
        await filterOptionsDelay?()
        return try result.get()
    }

    func getLibraryFilterOptions(
        libraryId _: String?,
        itemTypes _: [MediaType]?,
        matching query: LibraryQuery,
    ) async throws -> LibraryFilterOptions? {
        let result: Result<LibraryFilterOptions?, Error> = lock.withLock {
            narrowedOptionsRequests.append(query)
            return narrowedOptionsHandler?(query) ?? narrowedOptionsResult
        }
        return try result.get()
    }

    var mediaItemsById: [String: MediaItem] = [:]
    var mediaItemFailureIds: Set<String> = []
    var mediaItemRequests: [String] = []

    /// Optional gate awaited before serving an item detail, for in-flight tests
    var mediaItemDelay: (() async -> Void)?

    /// Overrides `mediaItemsById` when set — for tests that need to observe
    /// *when* the fetch ran (relative to some other signal) rather than pin
    /// its content.
    var mediaItemHandler: ((String) -> MediaItem)?

    func getMediaItem(itemId: String) async throws -> MediaItem {
        let result: Result<MediaItem, Error> = lock.withLock {
            mediaItemRequests.append(itemId)
            if mediaItemFailureIds.contains(itemId) {
                return .failure(APIError.generic("Item fetch failed"))
            }
            if let mediaItemHandler {
                return .success(mediaItemHandler(itemId))
            }
            return .success(mediaItemsById[itemId] ?? MediaItem(id: itemId, name: "Item", type: .movie))
        }
        await mediaItemDelay?()
        return try result.get()
    }

    var similarItemsResult: Result<[MediaItem], Error> = .success([])

    func getSimilarItems(itemId _: String, limit _: Int?) async throws -> [MediaItem] {
        try similarItemsResult.get()
    }

    /// Per-shelf results keyed by the requested item types (search fans its
    /// three shelves out concurrently, so one type can be made to fail on its
    /// own); nil handler filters `searchResult` by the requested types
    var searchHandler: (([MediaType]) -> Result<[MediaItem], Error>)?

    func searchItems(query: String, itemTypes: [MediaType], limit _: Int?) async throws -> [MediaItem] {
        // Takes the lock: three concurrent calls per search would race the
        // recording array otherwise.
        let result: Result<[MediaItem], Error> = lock.withLock {
            searchQueries.append((query, itemTypes))
            if let searchHandler {
                return searchHandler(itemTypes)
            }
            return searchResult.map { items in
                items.filter { itemTypes.contains($0.type) }
            }
        }
        return try result.get()
    }

    /// Counted, not just recorded: the search empty state must seed itself
    /// exactly once per view-model lifetime, however many times it attaches
    var searchSuggestionsCallCount = 0
    var searchSuggestionsResult: Result<[MediaItem], Error> = .success([])
    /// Optional gate awaited before answering, so a test can hold a request
    /// open across a session change
    var searchSuggestionsDelay: (() async -> Void)?

    func getSearchSuggestions(limit _: Int?) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            searchSuggestionsCallCount += 1
            return searchSuggestionsResult
        }
        await searchSuggestionsDelay?()
        return try result.get()
    }

    func getImageURL(itemId: String, imageType: ImageType, tag: String?, maxWidth _: Int?, maxHeight _: Int?) -> URL {
        // Real-shaped path so tests can assert WHICH image a view model chose,
        // and the tag so they can assert it rides along
        let url = serverURL
            .appendingPathComponent("Items")
            .appendingPathComponent(itemId)
            .appendingPathComponent("Images")
            .appendingPathComponent(imageType.rawValue)
        guard let tag else { return url }
        return url.appending(queryItems: [URLQueryItem(name: "tag", value: tag)])
    }

    /// Image-info responses by item id; ids absent from the map serve []
    var imageInfosById: [String: [ItemImageInfo]] = [:]
    var imageInfoFailureIds: Set<String> = []
    var imageInfoRequests: [String] = []

    func getImageInfo(itemId: String) async throws -> [ItemImageInfo] {
        try lock.withLock {
            imageInfoRequests.append(itemId)
            if imageInfoFailureIds.contains(itemId) {
                throw APIError.generic("Image info fetch failed")
            }
            return imageInfosById[itemId] ?? []
        }
    }

    func getPerson(personId _: String) async throws -> Person {
        try personResult.get()
    }

    /// Per-shelf results keyed by the requested item types (the person page
    /// fans its three shelves out concurrently); nil handler serves []
    var itemsFeaturingPersonHandler: (([MediaType]) -> Result<[MediaItem], Error>)?

    func getItemsFeaturingPerson(
        personId: String,
        itemTypes: [MediaType],
        personTypes _: [String]?,
        limit _: Int?,
    ) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            itemsFeaturingPersonRequests.append((personId, itemTypes))
            return itemsFeaturingPersonHandler?(itemTypes) ?? .success([])
        }
        return try result.get()
    }

    var collectionItemsRequests: [String] = []
    var collectionItemsResult: Result<[MediaItem], Error> = .success([])

    func getCollectionItems(collectionId: String) async throws -> [MediaItem] {
        collectionItemsRequests.append(collectionId)
        return try collectionItemsResult.get()
    }

    var resumeItemsResult: Result<[MediaItem], Error> = .success([])
    /// Optional handler for getResumeItems; nil falls back to resumeItemsResult
    var resumeItemsHandler: (@Sendable (Int?) -> Result<[MediaItem], Error>)?
    /// Optional gate awaited before serving resume items, for in-flight tests
    var resumeItemsDelay: (() async -> Void)?
    /// Resume fetches by requested limit, in arrival order; lock-guarded
    /// because a refresh fans this out alongside the other lane loaders
    var resumeItemsRequests: [Int?] = []

    func getResumeItems(limit: Int?) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            resumeItemsRequests.append(limit)
            return resumeItemsHandler?(limit) ?? resumeItemsResult
        }
        await resumeItemsDelay?()
        return try result.get()
    }

    /// Latest requests by libraryId (nil = the global hero-source fetch);
    /// lock-guarded because the per-library fetches fan out in a task group
    var latestItemsRequests: [String?] = []
    /// Per-library results, keyed the same way; nil handler serves []
    var latestItemsHandler: ((String?) -> Result<[MediaItem], Error>)?

    /// Optional gate awaited before serving latest items, for in-flight tests
    var latestItemsDelay: (() async -> Void)?

    func getLatestItems(libraryId: String?, limit _: Int?) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            latestItemsRequests.append(libraryId)
            return latestItemsHandler?(libraryId) ?? .success([])
        }
        await latestItemsDelay?()
        return try result.get()
    }

    /// What the new-content check sees; a failure makes it throw
    var newestAddedResult: Result<String?, Error> = .success(nil)
    var newestAddedRequestCount = 0

    func newestAddedItemID() async throws -> String? {
        let result = lock.withLock {
            newestAddedRequestCount += 1
            return newestAddedResult
        }
        return try result.get()
    }

    /// id batches requested by media-sources second passes, in arrival order
    var mediaItemsRequests: [[String]] = []
    /// nil handler serves [] — items keep whatever sources they came with
    var mediaItemsHandler: (([String]) -> Result<[MediaItem], Error>)?

    func getMediaItems(ids: [String]) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            mediaItemsRequests.append(ids)
            return mediaItemsHandler?(ids) ?? .success([])
        }
        return try result.get()
    }

    /// Capability declarations received by `getPlaybackInfo`, in arrival order
    var receivedCapabilities: [PlaybackCapabilities] = []

    /// Capability declarations received by `resolveStream`, in arrival
    /// order. Separate from `receivedCapabilities` so each call site can be
    /// asserted on its own — the two are the pair #168's ceiling has to
    /// reach, and a shared array could not tell them apart.
    var resolveStreamCapabilities: [PlaybackCapabilities] = []

    /// Play session ids released with `stopEncoding`, in arrival order
    var stopEncodingCalls: [String] = []

    /// Suspension point inside `getPlaybackInfo`, awaited after the request
    /// is recorded and before the stub answers, keyed by the request's
    /// 1-based ordinal so a test can park any build — including the one
    /// *superseding* a parked one. This is the only window in which the
    /// #212 race exists.
    ///
    /// Deliberately no `Task.checkCancellation()` after the await: the hook
    /// decides what a cancelled build's request did. A gate parked with
    /// `try await` models a request the cancel killed mid-flight; one parked
    /// with `try? await` models a request that completed despite the cancel,
    /// which is the only way to exercise the cleanup for a build that lost
    /// the race but still opened a play session.
    var playbackInfoGate: (@Sendable (Int) async throws -> Void)?

    func getPlaybackInfo(
        itemId: String,
        mediaSourceId: String?,
        startTimeTicks: Int64?,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
        capabilities: PlaybackCapabilities,
    ) async throws -> PlaybackSessionInfo {
        let ordinal = lock.withLock {
            playbackInfoRequests.append((itemId, startTimeTicks, audioStreamIndex, subtitleStreamIndex))
            playbackInfoMediaSourceIds.append(mediaSourceId)
            receivedCapabilities.append(capabilities)
            return playbackInfoRequests.count
        }
        try await playbackInfoGate?(ordinal)
        return try playbackInfoResult.get()
    }

    func stopEncoding(playSessionId: String) async {
        lock.withLock { stopEncodingCalls.append(playSessionId) }
        signalRecorded()
    }

    func resolveStream(
        for source: MediaSource,
        parameters: StreamParameters,
        capabilities: PlaybackCapabilities,
        assumeInterposer _: Bool,
    ) throws -> StreamResolution {
        resolveStreamCapabilities.append(capabilities)
        // Route through the real decision rule so tests exercise it end to end
        let method = source.playMethod(
            audioStreamIndex: parameters.audioStreamIndex,
            subtitleStreamIndex: parameters.subtitleStreamIndex,
        )
        streamResolutions.append((source.id, parameters, method))
        return StreamResolution(
            url: URL(string: "https://example.com/Videos/\(parameters.itemId)/stream")!,
            playMethod: method,
        )
    }

    /// Whether the server delivers text subtitle streams as files (#391).
    /// Off by default, like the protocol's own default.
    var servesSubtitleFiles = false

    func subtitleFile(itemId: String, mediaSourceId: String, streamIndex: Int) -> SubtitleFile? {
        guard servesSubtitleFiles else { return nil }
        return SubtitleFile(
            url: URL(string: "https://example.com/Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(streamIndex)/Stream.srt")!,
            headers: ["Authorization": "MediaBrowser Token=\"test\""],
            format: "srt",
        )
    }

    func staticStreamURL(for _: MediaSource, parameters: StreamParameters) throws -> URL {
        URL(string: "https://example.com/Videos/\(parameters.itemId)/stream.mkv?static=true")!
    }

    func audioHLSStream(
        parameters: StreamParameters,
        audioStreamIndex _: Int?,
        streamingBitrateCap _: Int?,
    ) throws -> AudioHLSStream {
        AudioHLSStream(
            playlistURL: URL(string: "https://example.com/Audio/\(parameters.itemId)/main.m3u8")!,
            segmentBase: URL(string: "https://example.com/Audio/\(parameters.itemId)/hls1/main")!,
            queryItems: [],
        )
    }

    func reportPlaybackStart(
        itemId: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        audioStreamIndex _: Int?,
        subtitleStreamIndex _: Int?,
    ) async throws {
        lock.withLock { startReports.append((itemId, positionTicks, playMethod)) }
        signalRecorded()
    }

    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks: Int64,
        playMethod: PlayMethod,
        isPaused: Bool,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
    ) async throws {
        // Recorded as an attempt before the throw, so a test can count
        // heartbeats whether or not they land
        progressReports.append((itemId, positionTicks, isPaused, playMethod, audioStreamIndex, subtitleStreamIndex))
        if let progressReportError {
            throw progressReportError
        }
    }

    /// When set, every progress report throws it (after being recorded) —
    /// the dead-server shape the outage monitor reads (#188)
    var progressReportError: Error?

    func reportPlaybackStopped(
        itemId: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks: Int64,
    ) async throws {
        lock.withLock { stopReports.append((itemId, positionTicks)) }
        signalRecorded()
        await stopReportGate?()
    }

    /// Suspension point inside `reportPlaybackStopped`, after it is recorded
    var stopReportGate: (@Sendable () async -> Void)?

    // MARK: Live TV

    var liveChannelsResult: Result<[LiveChannel], Error> = .success([])
    var liveChannelsRequestCount = 0
    /// Suspension point inside `getLiveChannels`
    var liveChannelsGate: (@Sendable () async -> Void)?

    func getLiveChannels() async throws -> [LiveChannel] {
        let result = lock.withLock {
            liveChannelsRequestCount += 1
            return liveChannelsResult
        }
        await liveChannelsGate?()
        return try result.get()
    }

    var liveProgramsResult: Result<[LiveProgram], Error> = .success([])
    /// Programme fetches as (channel ids, window start, window end)
    var liveProgramsRequests: [([String], Date, Date)] = []

    func getLivePrograms(channelIds: [String], from start: Date, to end: Date) async throws -> [LiveProgram] {
        let result = lock.withLock {
            liveProgramsRequests.append((channelIds, start, end))
            return liveProgramsResult
        }
        return try result.get()
    }

    /// Channel ids a live stream was opened for, in arrival order
    var openLiveStreamRequests: [String] = []
    /// Nil serves a distinct session per open, named after its ordinal
    var openLiveStreamResult: Result<LiveStreamSession, Error>?
    /// Suspension point inside `openLiveStream`, keyed by the 1-based ordinal
    var openLiveStreamGate: (@Sendable (Int) async -> Void)?
    var closedLiveStreams: [LiveStreamSession] = []

    func openLiveStream(channelId: String, capabilities _: PlaybackCapabilities) async throws -> LiveStreamSession {
        let (ordinal, result) = lock.withLock {
            openLiveStreamRequests.append(channelId)
            return (openLiveStreamRequests.count, openLiveStreamResult)
        }
        await openLiveStreamGate?(ordinal)
        if let result {
            return try result.get()
        }
        return LiveStreamSession(
            url: URL(string: "https://example.com/videos/\(channelId)/master.m3u8?n=\(ordinal)")!,
            playSessionId: "play\(ordinal)",
            mediaSourceId: "source\(ordinal)",
            liveStreamId: "live\(ordinal)",
        )
    }

    func closeLiveStream(_ session: LiveStreamSession) async {
        lock.withLock { closedLiveStreams.append(session) }
        signalRecorded()
    }

    var playbackExtrasRequests: [String] = []
    var playbackExtrasResult: Result<PlaybackExtras, Error> = .success(PlaybackExtras())

    /// Suspension point inside `getPlaybackExtras`, keyed like
    /// `playbackInfoGate`. This is the window between the playback-info
    /// response and the engine load: a selection landing here finds
    /// `engine.isLoaded` still false. A throw is absorbed by the view
    /// model's `try?` around the extras fetch — safe by construction.
    var playbackExtrasGate: (@Sendable (Int) async throws -> Void)?

    func getPlaybackExtras(itemId: String) async throws -> PlaybackExtras {
        let ordinal = lock.withLock {
            playbackExtrasRequests.append(itemId)
            return playbackExtrasRequests.count
        }
        try await playbackExtrasGate?(ordinal)
        return try playbackExtrasResult.get()
    }

    func chapterImageURL(itemId: String, chapterIndex: Int, tag: String, maxWidth: Int?) -> URL {
        var url = serverURL
            .appendingPathComponent("Items")
            .appendingPathComponent(itemId)
            .appendingPathComponent("Images")
            .appendingPathComponent("Chapter")
            .appendingPathComponent(String(chapterIndex))
        var queryItems = [URLQueryItem(name: "tag", value: tag)]
        if let maxWidth {
            queryItems.append(URLQueryItem(name: "maxWidth", value: String(maxWidth)))
        }
        url.append(queryItems: queryItems)
        return url
    }

    func trickplayTileURL(itemId: String, width: Int, tileIndex: Int, mediaSourceId: String?) -> URL? {
        var url = serverURL
            .appendingPathComponent("Videos")
            .appendingPathComponent(itemId)
            .appendingPathComponent("Trickplay")
            .appendingPathComponent(String(width))
            .appendingPathComponent("\(tileIndex).jpg")
        if let mediaSourceId {
            url.append(queryItems: [URLQueryItem(name: "MediaSourceId", value: mediaSourceId)])
        }
        return url
    }

    func getNextEpisode(after episode: MediaItem) async throws -> MediaItem? {
        nextEpisodeRequests.append(episode.id)
        return nextEpisodeResult
    }

    var seasonsResult: Result<[MediaItem], Error> = .success([])

    func getSeasons(seriesId _: String) async throws -> [MediaItem] {
        try seasonsResult.get()
    }

    var episodesResult: Result<[MediaItem], Error> = .success([])
    var episodesRequests: [String] = []

    func getEpisodes(seriesId: String, seasonId _: String?) async throws -> [MediaItem] {
        let result: Result<[MediaItem], Error> = lock.withLock {
            episodesRequests.append(seriesId)
            return episodesResult
        }
        return try result.get()
    }

    var nextUpEpisodesBySeries: [String: MediaItem] = [:]
    var nextUpEpisodeRequests: [String] = []
    /// When set, `getNextUpEpisode` throws — for proving next-up failures
    /// are enrichment (they must not fail a page)
    var nextUpEpisodeError: Error?

    func getNextUpEpisode(seriesId: String) async throws -> MediaItem? {
        lock.withLock { nextUpEpisodeRequests.append(seriesId) }
        if let nextUpEpisodeError {
            throw nextUpEpisodeError
        }
        return nextUpEpisodesBySeries[seriesId]
    }

    var nextUpItemsResult: Result<[MediaItem], Error> = .success([])
    /// Optional gate awaited before serving next-up items, for in-flight tests
    var nextUpItemsDelay: (() async -> Void)?

    func getNextUpItems(limit _: Int?) async throws -> [MediaItem] {
        await nextUpItemsDelay?()
        return try nextUpItemsResult.get()
    }

    var recentlyPlayedEpisodesResult: Result<[MediaItem], Error> = .success([])

    func getRecentlyPlayedEpisodes(limit _: Int?) async throws -> [MediaItem] {
        try recentlyPlayedEpisodesResult.get()
    }

    /// Recorded user-data mutations, as ("played"/"unplayed"/"favorite"/
    /// "unfavorite", itemId); `userDataError` makes them all throw
    var userDataCalls: [(action: String, itemId: String)] = []
    var userDataError: Error?
    /// Optional gate awaited before a mutation resolves, so tests can hold
    /// a toggle in flight while something else refreshes
    var userDataDelay: (() async -> Void)?

    private func recordUserData(_ action: String, _ itemId: String) async throws {
        lock.withLock {
            userDataCalls.append((action, itemId))
        }
        await userDataDelay?()
        if let userDataError {
            throw userDataError
        }
    }

    func markPlayed(itemId: String) async throws {
        try await recordUserData("played", itemId)
    }

    func markUnplayed(itemId: String) async throws {
        try await recordUserData("unplayed", itemId)
    }

    func markFavorite(itemId: String) async throws {
        try await recordUserData("favorite", itemId)
    }

    func unmarkFavorite(itemId: String) async throws {
        try await recordUserData("unfavorite", itemId)
    }

    // MARK: - Affinity

    /// Recorded affinity calls
    var affinityCountRequests: [(genres: Set<String>, decades: Set<Int>, personID: String?)] = []
    var affinityMovieLimits: [Int] = []
    var affinityEpisodeLimits: [Int] = []
    var affinityItemsRequests: [[String]] = []

    /// Stubbed affinity responses
    var affinityMoviesResult: [MediaItem] = []
    var affinityEpisodesResult: [MediaItem] = []
    var affinityItemsResult: [MediaItem] = []
    var affinityFavoritesResult: [MediaItem] = []
    var favoritedPeopleResult: [Person] = []

    /// The unfiltered probe — `librarySize` and the library stamp.
    var affinityLibrarySizeResult: Int? = 1000

    /// Every filtered probe — a bucket's `libraryCount`. Separate from the
    /// unfiltered one on purpose: one shared value makes every ratio exactly
    /// 1.0, so nothing ever qualifies and a test asserting on real shelves
    /// silently asserts on none.
    var affinityBucketCountResult: Int? = 20

    /// When set, every affinity fetch throws it.
    var affinityFailure: Error?

    /// When set, `recentlyPlayedMoviesForAffinity` parks on it, so a test
    /// can hold a pass in flight and cancel it there.
    var affinityGate: AsyncGate?

    func recentlyPlayedMoviesForAffinity(limit: Int) async throws -> [MediaItem] {
        lock.withLock { affinityMovieLimits.append(limit) }
        if let affinityFailure {
            throw affinityFailure
        }
        // `try await`, not `try?`: the cancel must kill the request
        // mid-flight and unwind, which is what the cancellation test asserts.
        try await affinityGate?.wait()
        return affinityMoviesResult
    }

    func recentlyPlayedEpisodesForAffinity(limit: Int) async throws -> [MediaItem] {
        lock.withLock { affinityEpisodeLimits.append(limit) }
        if let affinityFailure {
            throw affinityFailure
        }
        return affinityEpisodesResult
    }

    func itemsForAffinity(ids: [String]) async throws -> [MediaItem] {
        lock.withLock { affinityItemsRequests.append(ids) }
        if let affinityFailure {
            throw affinityFailure
        }
        return affinityItemsResult
    }

    func favoritedItemsForAffinity(limit _: Int) async throws -> [MediaItem] {
        if let affinityFailure {
            throw affinityFailure
        }
        return affinityFavoritesResult
    }

    func favoritedPeople() async throws -> [Person] {
        if let affinityFailure {
            throw affinityFailure
        }
        return favoritedPeopleResult
    }

    func affinityItemCount(genres: Set<String>, decades: Set<Int>, personID: String?) async throws -> Int? {
        lock.withLock { affinityCountRequests.append((genres, decades, personID)) }
        if let affinityFailure {
            throw affinityFailure
        }
        let isUnfiltered = genres.isEmpty && decades.isEmpty && personID == nil
        return isUnfiltered ? affinityLibrarySizeResult : affinityBucketCountResult
    }

    /// Genre shelf fetches, and what they return.
    var unplayedAffinityRequests: [(genres: Set<String>, decades: Set<Int>)] = []
    var unplayedAffinityItemsResult: [MediaItem] = []

    func unplayedItemsForAffinity(genres: Set<String>, decades: Set<Int>, limit _: Int) async throws -> [MediaItem] {
        lock.withLock { unplayedAffinityRequests.append((genres, decades)) }
        if let affinityFailure {
            throw affinityFailure
        }
        return unplayedAffinityItemsResult
    }
}
