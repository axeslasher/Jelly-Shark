import Foundation
@testable import JellyfinKit

struct StubError: Error {}

/// Minimal `JellyfinClientProtocol` double for `CachingJellyfinClient`
/// tests. Only the methods the decorator adds behavior to are stubbed with
/// results; everything else traps, so an unexpected pass-through fails
/// loudly instead of silently succeeding.
final class StubJellyfinClient: JellyfinClientProtocol, @unchecked Sendable {
    let serverURL: URL
    var currentUser: User?
    var isAuthenticated: Bool {
        currentUser != nil
    }

    var accessToken: String? {
        currentUser == nil ? nil : "stub-token"
    }

    init(
        serverURL: URL = URL(string: "https://demo.example.org")!,
        currentUser: User? = nil,
    ) {
        self.serverURL = serverURL
        self.currentUser = currentUser
    }

    // MARK: - Stubbed results

    var userResult: User?
    var librariesResult: [Library] = []
    var libraryItemsResult = MediaItemPage(items: [], startIndex: 0, totalRecordCount: 0)
    var mediaItemResult: MediaItem?
    var resumeItemsResult: [MediaItem] = []
    var episodesResult: [MediaItem] = []
    /// Thrown by every mark* call when set, so failure paths can be tested
    var markError: Error?

    // MARK: - Recordings

    private(set) var stopEncodingCalls: [String] = []
    private(set) var subtitleFileCalls: [String] = []
    private(set) var markPlayedCalls: [String] = []
    private(set) var markUnplayedCalls: [String] = []
    private(set) var markFavoriteCalls: [String] = []
    private(set) var unmarkFavoriteCalls: [String] = []

    // MARK: - Stubbed methods

    func fetchPublicServerInfo() async throws -> ServerInfo {
        fatalError("unstubbed fetchPublicServerInfo")
    }

    func authenticate(username _: String, password _: String) async throws -> User {
        guard let userResult else { throw StubError() }
        currentUser = userResult
        return userResult
    }

    func signOut() async {
        currentUser = nil
    }

    func fetchCurrentUser() async throws -> User {
        guard let userResult else { throw StubError() }
        currentUser = userResult
        return userResult
    }

    func getLibraries() async throws -> [Library] {
        librariesResult
    }

    func getLibraryItemCount(libraryId _: String) async throws -> Int? {
        nil
    }

    func getLibraryItems(
        libraryId _: String?,
        itemTypes _: [MediaType]?,
        query _: LibraryQuery,
        limit _: Int,
        startIndex _: Int,
    ) async throws -> MediaItemPage {
        libraryItemsResult
    }

    func getMediaItem(itemId _: String) async throws -> MediaItem {
        guard let mediaItemResult else { throw StubError() }
        return mediaItemResult
    }

    func getResumeItems(limit _: Int?) async throws -> [MediaItem] {
        resumeItemsResult
    }

    func getEpisodes(seriesId _: String, seasonId _: String?) async throws -> [MediaItem] {
        episodesResult
    }

    var playbackExtrasResult: PlaybackExtras?

    func getPlaybackExtras(itemId _: String) async throws -> PlaybackExtras {
        guard let playbackExtrasResult else { throw StubError() }
        return playbackExtrasResult
    }

    func stopEncoding(playSessionId: String) async {
        stopEncodingCalls.append(playSessionId)
    }

    func subtitleFile(itemId: String, mediaSourceId: String, streamIndex: Int) -> SubtitleFile? {
        subtitleFileCalls.append("\(itemId)/\(mediaSourceId)/\(streamIndex)")
        return SubtitleFile(url: URL(string: "https://example.com/sub.srt")!, headers: [:], format: "srt")
    }

    func markPlayed(itemId: String) async throws {
        if let markError {
            throw markError
        }
        markPlayedCalls.append(itemId)
    }

    func markUnplayed(itemId: String) async throws {
        if let markError {
            throw markError
        }
        markUnplayedCalls.append(itemId)
    }

    func markFavorite(itemId: String) async throws {
        if let markError {
            throw markError
        }
        markFavoriteCalls.append(itemId)
    }

    func unmarkFavorite(itemId: String) async throws {
        if let markError {
            throw markError
        }
        unmarkFavoriteCalls.append(itemId)
    }

    // MARK: - Unstubbed (trap on use)

    func getLibraryFilterOptions(libraryId _: String?, itemTypes _: [MediaType]?) async throws -> LibraryFilterOptions {
        fatalError("unstubbed getLibraryFilterOptions")
    }

    func getLibraryFilterOptions(
        libraryId _: String?,
        itemTypes _: [MediaType]?,
        matching _: LibraryQuery,
    ) async throws -> LibraryFilterOptions? {
        fatalError("unstubbed getLibraryFilterOptions(matching:)")
    }

    func getCollectionItems(collectionId _: String) async throws -> [MediaItem] {
        fatalError("unstubbed getCollectionItems")
    }

    func getSimilarItems(itemId _: String, limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed getSimilarItems")
    }

    func searchItems(query _: String, itemTypes _: [MediaType], limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed searchItems")
    }

    func getSearchSuggestions(limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed getSearchSuggestions")
    }

    func getPerson(personId _: String) async throws -> Person {
        fatalError("unstubbed getPerson")
    }

    func getItemsFeaturingPerson(
        personId _: String,
        itemTypes _: [MediaType],
        personTypes _: [String]?,
        limit _: Int?,
    ) async throws -> [MediaItem] {
        fatalError("unstubbed getItemsFeaturingPerson")
    }

    func getImageURL(itemId _: String, imageType _: ImageType, tag _: String?, maxWidth _: Int?, maxHeight _: Int?) -> URL {
        fatalError("unstubbed getImageURL")
    }

    func getImageInfo(itemId _: String) async throws -> [ItemImageInfo] {
        fatalError("unstubbed getImageInfo")
    }

    func getLatestItems(libraryId _: String?, limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed getLatestItems")
    }

    func newestAddedItemID() async throws -> String? {
        fatalError("unstubbed newestAddedItemID")
    }

    func getMediaItems(ids _: [String]) async throws -> [MediaItem] {
        fatalError("unstubbed getMediaItems")
    }

    func getLiveChannels() async throws -> [LiveChannel] {
        fatalError("unstubbed getLiveChannels")
    }

    func getLivePrograms(channelIds _: [String], from _: Date, to _: Date) async throws -> [LiveProgram] {
        fatalError("unstubbed getLivePrograms")
    }

    func openLiveStream(channelId _: String, capabilities _: PlaybackCapabilities) async throws -> LiveStreamSession {
        fatalError("unstubbed openLiveStream")
    }

    func closeLiveStream(_: LiveStreamSession) async {
        fatalError("unstubbed closeLiveStream")
    }

    func getPlaybackInfo(
        itemId _: String,
        mediaSourceId _: String?,
        startTimeTicks _: Int64?,
        audioStreamIndex _: Int?,
        subtitleStreamIndex _: Int?,
        capabilities _: PlaybackCapabilities,
    ) async throws -> PlaybackSessionInfo {
        fatalError("unstubbed getPlaybackInfo")
    }

    func resolveStream(
        for _: MediaSource,
        parameters _: StreamParameters,
        capabilities _: PlaybackCapabilities,
        assumeInterposer _: Bool,
    ) throws -> StreamResolution {
        fatalError("unstubbed resolveStream")
    }

    func staticStreamURL(for _: MediaSource, parameters _: StreamParameters) throws -> URL {
        fatalError("unstubbed staticStreamURL")
    }

    func reportPlaybackStart(
        itemId _: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks _: Int64,
        playMethod _: PlayMethod,
        audioStreamIndex _: Int?,
        subtitleStreamIndex _: Int?,
    ) async throws {
        fatalError("unstubbed reportPlaybackStart")
    }

    func reportPlaybackProgress(
        itemId _: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks _: Int64,
        playMethod _: PlayMethod,
        isPaused _: Bool,
        audioStreamIndex _: Int?,
        subtitleStreamIndex _: Int?,
    ) async throws {
        fatalError("unstubbed reportPlaybackProgress")
    }

    func reportPlaybackStopped(
        itemId _: String,
        mediaSourceId _: String?,
        playSessionId _: String?,
        positionTicks _: Int64,
    ) async throws {
        fatalError("unstubbed reportPlaybackStopped")
    }

    func chapterImageURL(itemId _: String, chapterIndex _: Int, tag _: String, maxWidth _: Int?) -> URL {
        fatalError("unstubbed chapterImageURL")
    }

    func audioHLSStream(
        parameters _: StreamParameters,
        audioStreamIndex _: Int?,
        streamingBitrateCap _: Int?,
    ) throws -> AudioHLSStream {
        fatalError("unstubbed audioHLSStream")
    }

    func trickplayTileURL(itemId _: String, width _: Int, tileIndex _: Int, mediaSourceId _: String?) -> URL? {
        fatalError("unstubbed trickplayTileURL")
    }

    func getNextEpisode(after _: MediaItem) async throws -> MediaItem? {
        fatalError("unstubbed getNextEpisode")
    }

    func getSeasons(seriesId _: String) async throws -> [MediaItem] {
        fatalError("unstubbed getSeasons")
    }

    func getNextUpEpisode(seriesId _: String) async throws -> MediaItem? {
        fatalError("unstubbed getNextUpEpisode")
    }

    func getNextUpItems(limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed getNextUpItems")
    }

    func getRecentlyPlayedEpisodes(limit _: Int?) async throws -> [MediaItem] {
        fatalError("unstubbed getRecentlyPlayedEpisodes")
    }

    // MARK: - Affinity

    var affinityMoviesResult: [MediaItem] = []
    var affinityEpisodesResult: [MediaItem] = []
    var affinityItemsResult: [MediaItem] = []
    var affinityFavoritesResult: [MediaItem] = []
    var favoritedPeopleResult: [Person] = []
    var affinityCountResult: Int?

    func recentlyPlayedMoviesForAffinity(limit _: Int) async throws -> [MediaItem] {
        affinityMoviesResult
    }

    func recentlyPlayedEpisodesForAffinity(limit _: Int) async throws -> [MediaItem] {
        affinityEpisodesResult
    }

    func itemsForAffinity(ids _: [String]) async throws -> [MediaItem] {
        affinityItemsResult
    }

    func favoritedItemsForAffinity(limit _: Int) async throws -> [MediaItem] {
        affinityFavoritesResult
    }

    func favoritedPeople() async throws -> [Person] {
        favoritedPeopleResult
    }

    func affinityItemCount(genres _: Set<String>, decades _: Set<Int>, personID _: String?) async throws -> Int? {
        affinityCountResult
    }

    var unplayedAffinityItemsResult: [MediaItem] = []

    func unplayedItemsForAffinity(genres _: Set<String>, decades _: Set<Int>, limit _: Int) async throws -> [MediaItem] {
        unplayedAffinityItemsResult
    }
}
