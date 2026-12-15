import Foundation

/// A write-through decorator over any `JellyfinClientProtocol`: responses
/// worth rendering on the next cold start are persisted to a
/// `MediaCacheStore`, and the user data riding on *every* item-returning
/// fetch is ingested into the user-state table. One choke point instead of a
/// dozen forgettable call sites in view models.
///
/// What it persists — and only this:
/// - `.currentUser` on authenticate / fetchCurrentUser
/// - `.libraries` on getLibraries
/// - `.mediaDetail` on getMediaItem
/// - `.libraryFirstPage` on getLibraryItems, page 0 of the default query
///   (name ascending, unfiltered) — filtered, re-sorted, and follow-up
///   pages are never cached
/// - user-state rows after a successful mark(Un)Played / (un)markFavorite —
///   server-acknowledged state, never a local guess
///
/// Playback (streams, transcoding decisions, reporting) and auth tokens
/// pass straight through untouched: CLAUDE.md forbids caching them.
///
/// The scope is derived per call from the wrapped client's identity, so an
/// unauthenticated client simply never writes. Cache writes are awaited
/// before returning — a few milliseconds against the network call that just
/// completed — so a caller that re-fetches immediately reads its own write.
public final class CachingJellyfinClient: JellyfinClientProtocol, Sendable {
    private let inner: any JellyfinClientProtocol
    private let cache: MediaCacheStore

    /// The scope a restored session already knows at construction. The
    /// wrapped client's `currentUser` stays nil until `fetchCurrentUser`
    /// returns, and an instant-connect launch fetches *during* that window —
    /// without this, every cache write in it would silently no-op.
    private let fallbackScope: CacheScope?

    /// When present, user-data ingestion and mutation acknowledgments route
    /// through the live overlay (which persists) instead of writing the
    /// table directly, so screens see server truth the moment it arrives
    private let userState: UserStateStore?

    /// The purges seen when this client was made. A session that ends
    /// purges its scope; a request still in flight then must not write the
    /// ended session's rows back. A client made for a new sign-in takes a
    /// fresh mark and writes normally.
    private let mark: CacheWriteMark

    public init(
        wrapping inner: any JellyfinClientProtocol,
        cache: MediaCacheStore,
        scope: CacheScope? = nil,
        userState: UserStateStore? = nil,
    ) {
        self.inner = inner
        self.cache = cache
        fallbackScope = scope
        self.userState = userState
        mark = cache.writeMark()
    }

    // MARK: - Identity (pass-through)

    public var serverURL: URL {
        inner.serverURL
    }

    public var currentUser: User? {
        inner.currentUser
    }

    public var isAuthenticated: Bool {
        inner.isAuthenticated
    }

    public var accessToken: String? {
        inner.accessToken
    }

    /// Whose cache the wrapped client's responses belong to: the live
    /// client's user when known (authoritative), else the restored
    /// session's identity, else nil — an unauthenticated fresh client
    /// never writes
    private var scope: CacheScope? {
        guard let user = inner.currentUser else { return fallbackScope }
        return CacheScope(serverURL: inner.serverURL, userID: user.id)
    }

    /// Record the user data carried by a batch of fetched items
    @discardableResult
    private func ingesting(_ items: [MediaItem]) async -> [MediaItem] {
        guard !items.isEmpty else { return items }
        if let userState {
            await userState.ingest(serverItems: items)
        } else if let scope {
            await cache.ingestServerUserData(scope: scope, items: items, since: mark)
        }
        return items
    }

    @discardableResult
    private func ingesting(_ item: MediaItem?) async -> MediaItem? {
        if let item {
            await ingesting([item])
        }
        return item
    }

    // MARK: - Authentication

    public func fetchPublicServerInfo() async throws -> ServerInfo {
        try await inner.fetchPublicServerInfo()
    }

    public func authenticate(username: String, password: String) async throws -> User {
        let user = try await inner.authenticate(username: username, password: password)
        await cache.write(user, scope: CacheScope(serverURL: inner.serverURL, userID: user.id), key: .currentUser, since: mark)
        return user
    }

    public func signOut() async {
        await inner.signOut()
    }

    public func fetchCurrentUser() async throws -> User {
        let user = try await inner.fetchCurrentUser()
        await cache.write(user, scope: CacheScope(serverURL: inner.serverURL, userID: user.id), key: .currentUser, since: mark)
        return user
    }

    // MARK: - Libraries

    public func getLibraries() async throws -> [Library] {
        let libraries = try await inner.getLibraries()
        if let scope {
            await cache.write(libraries, scope: scope, key: .libraries, since: mark)
        }
        return libraries
    }

    public func getLibraryItemCount(libraryId: String) async throws -> Int? {
        try await inner.getLibraryItemCount(libraryId: libraryId)
    }

    public func getLibraryItems(
        libraryId: String?,
        itemTypes: [MediaType]?,
        query: LibraryQuery,
        limit: Int,
        startIndex: Int,
    ) async throws -> MediaItemPage {
        let page = try await inner.getLibraryItems(
            libraryId: libraryId,
            itemTypes: itemTypes,
            query: query,
            limit: limit,
            startIndex: startIndex,
        )
        await ingesting(page.items)
        if let scope, startIndex == 0, query.isDefaultBrowse {
            await cache.write(page, scope: scope, key: .libraryFirstPage(libraryID: libraryId), since: mark)
        }
        return page
    }

    public func getLibraryFilterOptions(
        libraryId: String?,
        itemTypes: [MediaType]?,
    ) async throws -> LibraryFilterOptions {
        try await inner.getLibraryFilterOptions(libraryId: libraryId, itemTypes: itemTypes)
    }

    public func getLibraryFilterOptions(
        libraryId: String?,
        itemTypes: [MediaType]?,
        matching query: LibraryQuery,
    ) async throws -> LibraryFilterOptions? {
        try await inner.getLibraryFilterOptions(libraryId: libraryId, itemTypes: itemTypes, matching: query)
    }

    public func getCollectionItems(collectionId: String) async throws -> [MediaItem] {
        try await ingesting(inner.getCollectionItems(collectionId: collectionId))
    }

    // MARK: - Media

    public func getMediaItem(itemId: String) async throws -> MediaItem {
        let item = try await inner.getMediaItem(itemId: itemId)
        await ingesting([item])
        if let scope {
            await cache.write(item, scope: scope, key: .mediaDetail(itemID: itemId), since: mark)
        }
        return item
    }

    public func getSimilarItems(itemId: String, limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getSimilarItems(itemId: itemId, limit: limit))
    }

    public func searchItems(query: String, itemTypes: [MediaType], limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.searchItems(query: query, itemTypes: itemTypes, limit: limit))
    }

    public func getSearchSuggestions(limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getSearchSuggestions(limit: limit))
    }

    // MARK: - People

    public func getPerson(personId: String) async throws -> Person {
        try await inner.getPerson(personId: personId)
    }

    public func getItemsFeaturingPerson(
        personId: String,
        itemTypes: [MediaType],
        personTypes: [String]?,
        limit: Int?,
    ) async throws -> [MediaItem] {
        try await ingesting(inner.getItemsFeaturingPerson(
            personId: personId,
            itemTypes: itemTypes,
            personTypes: personTypes,
            limit: limit,
        ))
    }

    // MARK: - Images

    public func getImageURL(itemId: String, imageType: ImageType, tag: String?, maxWidth: Int?, maxHeight: Int?) -> URL {
        inner.getImageURL(itemId: itemId, imageType: imageType, tag: tag, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    public func getImageInfo(itemId: String) async throws -> [ItemImageInfo] {
        try await inner.getImageInfo(itemId: itemId)
    }

    // MARK: - Home sections

    public func getResumeItems(limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getResumeItems(limit: limit))
    }

    public func getLatestItems(libraryId: String?, limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getLatestItems(libraryId: libraryId, limit: limit))
    }

    /// Never cached: a stale answer is exactly what this call exists to rule out.
    public func newestAddedItemID() async throws -> String? {
        try await inner.newestAddedItemID()
    }

    public func getMediaItems(ids: [String]) async throws -> [MediaItem] {
        try await ingesting(inner.getMediaItems(ids: ids))
    }

    // MARK: - Playback (never cached)

    public func getPlaybackInfo(
        itemId: String,
        mediaSourceId: String?,
        startTimeTicks: Int64?,
        audioStreamIndex: Int?,
        subtitleStreamIndex: Int?,
        capabilities: PlaybackCapabilities,
    ) async throws -> PlaybackSessionInfo {
        try await inner.getPlaybackInfo(
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            startTimeTicks: startTimeTicks,
            audioStreamIndex: audioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex,
            capabilities: capabilities,
        )
    }

    public func resolveStream(
        for source: MediaSource,
        parameters: StreamParameters,
        capabilities: PlaybackCapabilities,
        assumeInterposer: Bool,
    ) throws -> StreamResolution {
        try inner.resolveStream(
            for: source,
            parameters: parameters,
            capabilities: capabilities,
            assumeInterposer: assumeInterposer,
        )
    }

    public func audioHLSStream(
        parameters: StreamParameters,
        audioStreamIndex: Int?,
        streamingBitrateCap: Int?,
    ) throws -> AudioHLSStream {
        try inner.audioHLSStream(
            parameters: parameters,
            audioStreamIndex: audioStreamIndex,
            streamingBitrateCap: streamingBitrateCap,
        )
    }

    public func staticStreamURL(for source: MediaSource, parameters: StreamParameters) throws -> URL {
        try inner.staticStreamURL(for: source, parameters: parameters)
    }

    /// Explicitly forwarded, like `stopEncoding` below: the protocol's
    /// default answers nil, which would hide every subtitle file.
    public func subtitleFile(itemId: String, mediaSourceId: String, streamIndex: Int) -> SubtitleFile? {
        inner.subtitleFile(itemId: itemId, mediaSourceId: mediaSourceId, streamIndex: streamIndex)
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
        try await inner.reportPlaybackStart(
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            positionTicks: positionTicks,
            playMethod: playMethod,
            audioStreamIndex: audioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex,
        )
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
        try await inner.reportPlaybackProgress(
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            positionTicks: positionTicks,
            playMethod: playMethod,
            isPaused: isPaused,
            audioStreamIndex: audioStreamIndex,
            subtitleStreamIndex: subtitleStreamIndex,
        )
    }

    public func reportPlaybackStopped(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
    ) async throws {
        try await inner.reportPlaybackStopped(
            itemId: itemId,
            mediaSourceId: mediaSourceId,
            playSessionId: playSessionId,
            positionTicks: positionTicks,
        )
    }

    // MARK: - Live TV (never cached: a guide goes stale by the minute)

    public func getLiveChannels() async throws -> [LiveChannel] {
        try await inner.getLiveChannels()
    }

    public func getLivePrograms(channelIds: [String], from start: Date, to end: Date) async throws -> [LiveProgram] {
        try await inner.getLivePrograms(channelIds: channelIds, from: start, to: end)
    }

    public func openLiveStream(channelId: String, capabilities: PlaybackCapabilities) async throws -> LiveStreamSession {
        try await inner.openLiveStream(channelId: channelId, capabilities: capabilities)
    }

    public func closeLiveStream(_ session: LiveStreamSession) async {
        await inner.closeLiveStream(session)
    }

    public func getPlaybackExtras(itemId: String) async throws -> PlaybackExtras {
        let extras = try await inner.getPlaybackExtras(itemId: itemId)
        // Not an item-returning fetch, but it carries the freshest user data
        // the app ever sees for an item (user-scoped, fetched at playback
        // launch) — skipping it would leave the state stale for exactly the
        // items being watched. The trickplay/chapter payload itself is
        // playback data and stays uncached.
        if let data = extras.userData {
            await ingesting([MediaItem(id: itemId, name: "", type: .unknown, userData: data)])
        }
        return extras
    }

    public func chapterImageURL(itemId: String, chapterIndex: Int, tag: String, maxWidth: Int?) -> URL {
        inner.chapterImageURL(itemId: itemId, chapterIndex: chapterIndex, tag: tag, maxWidth: maxWidth)
    }

    public func trickplayTileURL(itemId: String, width: Int, tileIndex: Int, mediaSourceId: String?) -> URL? {
        inner.trickplayTileURL(itemId: itemId, width: width, tileIndex: tileIndex, mediaSourceId: mediaSourceId)
    }

    /// Explicitly forwarded: without this the decorator's witness would be
    /// the protocol's no-op default, and the real client's
    /// `DELETE /Videos/ActiveEncodings` would be silently swallowed,
    /// leaking server-side transcodes
    public func stopEncoding(playSessionId: String) async {
        await inner.stopEncoding(playSessionId: playSessionId)
    }

    // MARK: - Episodes

    public func getNextEpisode(after episode: MediaItem) async throws -> MediaItem? {
        try await ingesting(inner.getNextEpisode(after: episode))
    }

    public func getSeasons(seriesId: String) async throws -> [MediaItem] {
        try await ingesting(inner.getSeasons(seriesId: seriesId))
    }

    public func getEpisodes(seriesId: String, seasonId: String?) async throws -> [MediaItem] {
        try await ingesting(inner.getEpisodes(seriesId: seriesId, seasonId: seasonId))
    }

    public func getNextUpEpisode(seriesId: String) async throws -> MediaItem? {
        try await ingesting(inner.getNextUpEpisode(seriesId: seriesId))
    }

    public func getNextUpItems(limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getNextUpItems(limit: limit))
    }

    public func getRecentlyPlayedEpisodes(limit: Int?) async throws -> [MediaItem] {
        try await ingesting(inner.getRecentlyPlayedEpisodes(limit: limit))
    }

    // MARK: - Affinity

    // Four item-returning fetches ingest user data like every other list
    // fetch; none is persisted as a snapshot, because affinity owns its own
    // cache key. `favoritedPeople` and `affinityItemCount` return no
    // `MediaItem`, so there is nothing to ingest.

    public func recentlyPlayedMoviesForAffinity(limit: Int) async throws -> [MediaItem] {
        try await ingesting(inner.recentlyPlayedMoviesForAffinity(limit: limit))
    }

    public func recentlyPlayedEpisodesForAffinity(limit: Int) async throws -> [MediaItem] {
        try await ingesting(inner.recentlyPlayedEpisodesForAffinity(limit: limit))
    }

    public func itemsForAffinity(ids: [String]) async throws -> [MediaItem] {
        try await ingesting(inner.itemsForAffinity(ids: ids))
    }

    public func favoritedItemsForAffinity(limit: Int) async throws -> [MediaItem] {
        try await ingesting(inner.favoritedItemsForAffinity(limit: limit))
    }

    public func favoritedPeople() async throws -> [Person] {
        try await inner.favoritedPeople()
    }

    public func affinityItemCount(
        genres: Set<String>,
        decades: Set<Int>,
        personID: String?,
    ) async throws -> Int? {
        try await inner.affinityItemCount(genres: genres, decades: decades, personID: personID)
    }

    public func unplayedItemsForAffinity(
        genres: Set<String>,
        decades: Set<Int>,
        limit: Int,
    ) async throws -> [MediaItem] {
        try await ingesting(inner.unplayedItemsForAffinity(genres: genres, decades: decades, limit: limit))
    }

    // MARK: - User data

    // With a live overlay, mark* acknowledgments are committed (and
    // persisted) by the caller's pending-token confirm — the overlay owns
    // the field while the toggle is in flight, so a direct table write here
    // would be a blind duplicate. The direct writes below serve only the
    // overlay-less configuration.

    public func markPlayed(itemId: String) async throws {
        try await inner.markPlayed(itemId: itemId)
        guard userState == nil, let scope else { return }
        await cache.setUserState(scope: scope, itemID: itemId, since: mark) { state in
            // Mirrors MediaItem.settingPlayed: the server clears resume
            // progress on both transitions
            state.played = true
            state.playbackPositionTicks = nil
        }
    }

    public func markUnplayed(itemId: String) async throws {
        try await inner.markUnplayed(itemId: itemId)
        guard userState == nil, let scope else { return }
        await cache.setUserState(scope: scope, itemID: itemId, since: mark) { state in
            state.played = false
            state.playbackPositionTicks = nil
        }
    }

    public func markFavorite(itemId: String) async throws {
        try await inner.markFavorite(itemId: itemId)
        guard userState == nil, let scope else { return }
        await cache.setUserState(scope: scope, itemID: itemId, since: mark) { state in
            state.isFavorite = true
        }
    }

    public func unmarkFavorite(itemId: String) async throws {
        try await inner.unmarkFavorite(itemId: itemId)
        guard userState == nil, let scope else { return }
        await cache.setUserState(scope: scope, itemID: itemId, since: mark) { state in
            state.isFavorite = false
        }
    }
}
