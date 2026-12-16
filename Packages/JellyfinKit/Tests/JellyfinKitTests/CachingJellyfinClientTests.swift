import Foundation
@testable import JellyfinKit
import Testing

@Suite("CachingJellyfinClient")
struct CachingJellyfinClientTests {
    let store = MediaCacheStore.makeInMemory()
    let stub: StubJellyfinClient
    let client: CachingJellyfinClient
    let scope: CacheScope
    let user = User(id: "user-1", name: "Justin")

    init() {
        stub = StubJellyfinClient()
        stub.currentUser = user
        client = CachingJellyfinClient(wrapping: stub, cache: store)
        scope = CacheScope(serverURL: stub.serverURL, userID: user.id)
    }

    private func item(_ id: String, userData: UserData? = nil) -> MediaItem {
        MediaItem(id: id, name: "Item \(id)", type: .movie, userData: userData)
    }

    // MARK: - Blob writes

    @Test func fetchCurrentUserPersistsTheUser() async throws {
        stub.currentUser = nil
        stub.userResult = user
        _ = try await client.fetchCurrentUser()
        #expect(await store.read(User.self, scope: scope, key: .currentUser) == user)
    }

    @Test func authenticatePersistsTheUser() async throws {
        stub.currentUser = nil
        stub.userResult = user
        _ = try await client.authenticate(username: "justin", password: "pw")
        #expect(await store.read(User.self, scope: scope, key: .currentUser) == user)
    }

    @Test func getLibrariesPersistsTheList() async throws {
        let libraries = [Library(id: "lib-1", name: "Films", collectionType: .movies)]
        stub.librariesResult = libraries
        _ = try await client.getLibraries()
        #expect(await store.read([Library].self, scope: scope, key: .libraries) == libraries)
    }

    @Test func unauthenticatedFetchesWriteNothing() async throws {
        stub.currentUser = nil
        stub.librariesResult = [Library(id: "lib-1", name: "Films")]
        _ = try await client.getLibraries()
        #expect(await store.read([Library].self, scope: scope, key: .libraries) == nil)
    }

    @Test func fallbackScopeCoversTheValidationWindow() async throws {
        // A restored client knows its user id from the Keychain but its
        // `currentUser` stays nil until validation returns — the fallback
        // scope keeps writes flowing through that window
        stub.currentUser = nil
        stub.librariesResult = [Library(id: "lib-1", name: "Films")]
        let restored = CachingJellyfinClient(wrapping: stub, cache: store, scope: scope)
        _ = try await restored.getLibraries()
        #expect(await store.read([Library].self, scope: scope, key: .libraries) != nil)
    }

    /// A session ends and purges its scope while one of its requests is in
    /// flight. That response must not write the ended session's rows back;
    /// a client made for the next sign-in still caches.
    @Test func aClientFromBeforeAPurgeWritesNothing() async throws {
        let detail = item("m-1", userData: UserData(isFavorite: true))
        stub.mediaItemResult = detail
        stub.librariesResult = [Library(id: "lib-1", name: "Films")]
        await store.purge(scope: scope)

        _ = try await client.getMediaItem(itemId: "m-1")
        _ = try await client.getLibraries()
        #expect(await store.read(MediaItem.self, scope: scope, key: .mediaDetail(itemID: "m-1")) == nil)
        #expect(await store.read([Library].self, scope: scope, key: .libraries) == nil)
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"]).isEmpty)

        let next = CachingJellyfinClient(wrapping: stub, cache: store)
        _ = try await next.getLibraries()
        #expect(await store.read([Library].self, scope: scope, key: .libraries) != nil)
    }

    @Test func getMediaItemPersistsDetailAndIngestsUserData() async throws {
        let detail = item("m-1", userData: UserData(isFavorite: true))
        stub.mediaItemResult = detail
        _ = try await client.getMediaItem(itemId: "m-1")
        #expect(await store.read(MediaItem.self, scope: scope, key: .mediaDetail(itemID: "m-1")) == detail)
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.isFavorite == true)
    }

    // MARK: - Library first page

    @Test func defaultQueryFirstPageIsCached() async throws {
        let page = MediaItemPage(
            items: [item("m-1", userData: UserData(played: true))],
            startIndex: 0,
            totalRecordCount: 120,
        )
        stub.libraryItemsResult = page
        _ = try await client.getLibraryItems(
            libraryId: "lib-1",
            itemTypes: [.movie],
            query: LibraryQuery(),
            limit: 100,
            startIndex: 0,
        )
        let cached = await store.read(MediaItemPage.self, scope: scope, key: .libraryFirstPage(libraryID: "lib-1"))
        #expect(cached?.items == page.items)
        #expect(cached?.totalRecordCount == 120)
        // The page's user data was ingested too
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.played == true)
    }

    @Test func filteredSortedAndLaterPagesAreNotCached() async throws {
        stub.libraryItemsResult = MediaItemPage(
            items: [item("m-1", userData: UserData(played: true))],
            startIndex: 0,
            totalRecordCount: 1,
        )
        let key = CacheSnapshotKey.libraryFirstPage(libraryID: "lib-1")

        _ = try await client.getLibraryItems(
            libraryId: "lib-1",
            itemTypes: [.movie],
            query: LibraryQuery(favoritesOnly: true),
            limit: 100,
            startIndex: 0,
        )
        #expect(await store.read(MediaItemPage.self, scope: scope, key: key) == nil)

        _ = try await client.getLibraryItems(
            libraryId: "lib-1",
            itemTypes: [.movie],
            query: LibraryQuery(sort: .dateAdded, direction: .descending),
            limit: 100,
            startIndex: 0,
        )
        #expect(await store.read(MediaItemPage.self, scope: scope, key: key) == nil)

        _ = try await client.getLibraryItems(
            libraryId: "lib-1",
            itemTypes: [.movie],
            query: LibraryQuery(),
            limit: 100,
            startIndex: 100,
        )
        #expect(await store.read(MediaItemPage.self, scope: scope, key: key) == nil)

        // Every one of those responses still fed the user-state table
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.played == true)
    }

    // MARK: - User-data ingestion from list fetches

    @Test func listFetchesIngestUserData() async throws {
        stub.resumeItemsResult = [item("r-1", userData: UserData(playbackPositionTicks: 900))]
        stub.episodesResult = [item("e-1", userData: UserData(played: true)), item("e-2")]
        _ = try await client.getResumeItems(limit: 10)
        _ = try await client.getEpisodes(seriesId: "series-1", seasonId: nil)

        let states = await store.userStates(scope: scope, itemIDs: ["r-1", "e-1", "e-2"])
        #expect(states["r-1"]?.playbackPositionTicks == 900)
        #expect(states["e-1"]?.played == true)
        // No userData on the response means no row, not a zeroed row
        #expect(states["e-2"] == nil)
    }

    // MARK: - Acknowledged mutations

    @Test func markPlayedUpdatesStateAndClearsPosition() async throws {
        await store.ingestServerUserData(
            scope: scope,
            items: [item("m-1", userData: UserData(playbackPositionTicks: 900, isFavorite: true))],
        )
        try await client.markPlayed(itemId: "m-1")
        let state = await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]
        #expect(state == CachedUserStateValue(played: true, isFavorite: true))
        #expect(stub.markPlayedCalls == ["m-1"])
    }

    @Test func markUnplayedClearsPlayedAndPosition() async throws {
        await store.ingestServerUserData(
            scope: scope,
            items: [item("m-1", userData: UserData(playbackPositionTicks: 900, played: true))],
        )
        try await client.markUnplayed(itemId: "m-1")
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"] == CachedUserStateValue())
    }

    @Test func favoriteTogglesUpdateState() async throws {
        try await client.markFavorite(itemId: "m-1")
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.isFavorite == true)
        try await client.unmarkFavorite(itemId: "m-1")
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.isFavorite == false)
    }

    // MARK: - Pass-through dispatch

    @Test func stopEncodingReachesTheWrappedClient() async {
        // Pins the witness-table dispatch: were stopEncoding extension-only,
        // this forward would statically hit the protocol's no-op default and
        // the server-side transcode teardown would be silently swallowed
        await client.stopEncoding(playSessionId: "session-1")
        #expect(stub.stopEncodingCalls == ["session-1"])
    }

    @Test func subtitleFileReachesTheWrappedClient() {
        // The same pin as stopEncoding: the protocol's default answers nil,
        // which would hide every subtitle file behind the caching client
        let file = client.subtitleFile(itemId: "m-1", mediaSourceId: "s-1", streamIndex: 3)
        #expect(file != nil)
        #expect(stub.subtitleFileCalls == ["m-1/s-1/3"])
    }

    @Test func playbackExtrasUserDataIsIngested() async throws {
        stub.playbackExtrasResult = PlaybackExtras(
            userData: UserData(playbackPositionTicks: 700, isFavorite: true),
        )
        _ = try await client.getPlaybackExtras(itemId: "m-1")
        let state = await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]
        #expect(state == CachedUserStateValue(isFavorite: true, playbackPositionTicks: 700))
    }

    @Test func failedMutationLeavesStateUntouched() async {
        await store.ingestServerUserData(scope: scope, items: [item("m-1", userData: UserData(played: false))])
        stub.markError = StubError()
        await #expect(throws: StubError.self) {
            try await client.markPlayed(itemId: "m-1")
        }
        #expect(await store.userStates(scope: scope, itemIDs: ["m-1"])["m-1"]?.played == false)
    }

    // MARK: - Affinity pass-through

    @Test func affinityItemFetchesIngestUserData() async throws {
        let played = item("m1", userData: UserData(isFavorite: true))
        stub.affinityMoviesResult = [played]
        _ = try await client.recentlyPlayedMoviesForAffinity(limit: 60)
        #expect(await store.userStates(scope: scope, itemIDs: ["m1"])["m1"]?.isFavorite == true)
    }

    @Test func affinityFetchesAreNeverPersistedAsSnapshots() async throws {
        stub.affinityMoviesResult = [item("m1")]
        _ = try await client.recentlyPlayedMoviesForAffinity(limit: 60)
        #expect(await store.read(CachedHomeSnapshot.self, scope: scope, key: .homeSnapshot) == nil)
    }

    @Test func favoritedPeoplePassesStraightThrough() async throws {
        stub.favoritedPeopleResult = [Person(id: "p1", name: "Ada")]
        let people = try await client.favoritedPeople()
        #expect(people == [Person(id: "p1", name: "Ada")])
    }

    @Test func affinityItemCountPassesStraightThrough() async throws {
        stub.affinityCountResult = 42
        #expect(try await client.affinityItemCount(genres: ["Horror"], decades: [], personID: nil) == 42)
    }
}
