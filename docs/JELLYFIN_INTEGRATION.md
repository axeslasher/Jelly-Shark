# Jellyfin Integration

## Overview

Jelly Shark integrates with Jellyfin servers through the official [`jellyfin-sdk-swift`](https://github.com/jellyfin/jellyfin-sdk-swift) SDK (3.4.0), wrapped behind a `JellyfinClientProtocol` facade in JellyfinKit. The server is the source of truth for all media content, metadata, and user state. Local storage is exclusively for caching and performance optimization.

> **Implementation status note**: This document describes both what is built and what is planned. Sections marked _(planned)_ are not yet implemented. As of now, the client supports authentication, paged library/item browsing with sort/filter, search, image URLs, resume/latest discovery, seasons/episodes + next-up, similar items, people (person detail + filmography), playback info + streaming (direct play with HLS remux/transcode fallback), and playback reporting. **"Mark played/unplayed" and "favorites" are implemented** — read via item `UserData` and written back through optimistic toggles on media and person detail. **SwiftData caching is implemented** (#24, 2026-07-30): a per-user-per-server metadata and user-state cache behind `CachingJellyfinClient`, alongside session tokens (Keychain) and artwork (`URLCache`). See Caching Strategy below.

---

## Server Requirements

**Minimum Jellyfin Version**: 10.11.11+, the release the app was built and measured against. Sign-in rejects older servers with the `unsupportedServerVersion` error.  
**Recommended**: latest stable

**Required Server Features**:
- User authentication
- Media libraries (movies, TV, music)
- Metadata providers configured
- Transcoding capability (optional but recommended)

**Optional Server Features** (enhance experience):
- Hardware transcoding
- Custom artwork/themes
- External subtitle providers

---

## Authentication Flow

### Initial Connection (as implemented)
1. User enters server URL, username, and password in `ServerConnectionView`
2. `ServerConnectionViewModel` constructs a `JellyfinClient` and calls the SDK's `signIn(username:password:)`
3. The SDK authenticates (authenticate-by-name) and returns an access token + user
4. The client fetches the user's libraries to confirm the connection
5. The access token, server URL, and user ID are saved as a `SavedSession` in the Keychain
6. On next launch, `restoreSession()` reloads the session and validates the token via `fetchCurrentUser()`, and the server version via `fetchPublicServerInfo()` alongside it

_(planned)_ Auto-detect via mDNS/Bonjour on the local network.

### Session Management
- **Persistence**: `SavedSession` (server URL + user ID + token) in Keychain; restored and re-validated on launch
- **Token refresh**: Not required (Jellyfin tokens don't expire by default)
- **Re-authentication**: On explicit logout, or automatically cleared during restore if the saved token returns 401 or the server reports a version below the minimum (kept on transient network errors, including a version that can't be read)
- **Authorization**: The token travels in the `Authorization: MediaBrowser …, Token="…"` header, which Jellyfin 12 accepts with its default `EnableLegacyAuthorization=false`. Stream URLs carry it as `ApiKey`, also accepted on 12.4; the legacy `api_key` query parameter is refused on API endpoints
- **Device ID**: A stable per-install UUID is generated and stored in the Keychain, surviving logout
- **Multiple servers**: Support for multiple server profiles _(future)_
- **Quick user switching**: Multiple users on same server _(future)_

### Security
- Tokens stored in iOS/tvOS Keychain (never in UserDefaults or plaintext)
- HTTPS enforcement option (warn on HTTP)
- Server certificate validation
- Biometric authentication for app access (optional, future)

---

## Core API Endpoints

All endpoints but one are accessed through `jellyfin-sdk-swift` (`Paths.*`) rather than hand-rolled requests. The exception is `DELETE /Videos/ActiveEncodings`, which the Jellyfin 12 API document no longer lists but both 10.11 and 12 servers still honour. The list below marks current implementation status.

### Authentication — ✅ implemented
```
GET /System/Info/Public         (fetchPublicServerInfo)
- No auth; read before sign-in to check the server version

authenticate(username:password:) — facade method; wraps the SDK's
  signIn(username:password:) (authenticate-by-name)
- Returns: AccessToken, User object

GET /Users/{userId}              (fetchCurrentUser)
- Retrieve user profile; used to validate a restored token

signOut()                        — facade method; clears the session
```

### Libraries & Media — ✅ implemented
```
GET /Users/{userId}/Views        (getLibraries)
- Returns: user's media libraries

GET /Users/{userId}/Items        (getLibraryItems)
- Takes a LibraryQuery (sort field + direction, genres, decades,
  watched status, favorites-only, official ratings); paginated via
  Limit/StartIndex; Fields=overview,genres,dateCreated,mediaSources
- Returns: a MediaItemPage (items + startIndex + totalRecordCount)

GET /Items/Filters               (getLibraryFilterOptions, unfiltered overload)
GET /Users/{userId}/Items        (getLibraryFilterOptions, matching: overload)
- Derives the available genres / decades / official ratings for a
  library. The unfiltered overload uses the server's Filters endpoint;
  the `matching query:` overload scans items and returns nil when the
  result set is too large to scan

GET /Items/{itemId}              (getMediaItem)
- Returns: full metadata for one item

GET /Users/{userId}/Items/Resume (getResumeItems)  — Continue Watching
GET /Users/{userId}/Items/Latest (getLatestItems)  — Recently Added
```

### Episodes, Seasons & Next-Up — ✅ implemented
```
GET /Shows/{seriesId}/Seasons    (getSeasons)
GET /Shows/{seriesId}/Episodes   (getEpisodes)      — all episodes, optionally by season
GET /Shows/NextUp                (getNextUpEpisode) — server Next-Up logic for a series
GET /Shows/{seriesId}/Episodes   (getNextEpisode)   — strict next-in-order after an episode
```

### Similar Items — ✅ implemented
```
GET /Items/{itemId}/Similar      (getSimilarItems)  — "More Like This"
```

### People — ✅ implemented
```
GET /Users/{userId}/Items/{personId}  (getPerson)  — person detail (bio, life facts)
GET /Users/{userId}/Items with PersonIds (getItemsFeaturingPerson) — filmography
- Filmography is split into Movies, TV Series, and Episodes on PersonDetailView
```

### Images & Artwork — ✅ implemented (URL building)
```
GET /Items/{itemId}/Images/{imageType}
- Types: Primary, Backdrop, Logo, Thumb, Banner
- Params: MaxWidth, MaxHeight
- JellyfinKit builds these URLs; SwiftUI's AsyncImage (via ArtworkImage) loads them
GET /Users/{userId}/Images/Primary   — user avatar
```

### Playback — ✅ implemented
```
GET /Items/{itemId}/PlaybackInfo (getPlaybackInfo)
- Returns: media sources + play session ID

GET /Videos/{itemId}/stream?static=true   (resolveStream — direct play)
- Original file streamed as-is when the source supports direct play and the
  requested tracks are the defaults; container appended as path extension

GET /Videos/{itemId}/master.m3u8 (resolveStream — HLS fallback, built by StreamURLBuilder)
- HLS remux/transcode stream; codecs hevc,h264 / aac,ac3,eac3; SegmentContainer=mp4

POST /Sessions/Playing           (reportPlaybackStart)
POST /Sessions/Playing/Progress  (reportPlaybackProgress — heartbeat every 10s)
POST /Sessions/Playing/Stopped   (reportPlaybackStopped)
- PlayMethod reports the resolved delivery: DirectPlay / DirectStream / Transcode

GET /Items?ids={itemId}&fields=Trickplay,Chapters,People (getPlaybackExtras)
GET /Videos/{itemId}/Trickplay/{width}/{index}.jpg (trickplayTileURL)
- Seek-preview tile sheets; see "Trickplay Seek Previews" under Playback Integration

GET /Videos/{itemId}/{mediaSourceId}/Subtitles/{index}/Stream.srt (subtitleFile)
- One text subtitle stream as a file: a sidecar, or the server's extraction of an
  embedded track. For the experimental engine, which draws subtitles itself. The token
  goes in an Authorization header, not the URL, so no log line that prints the URL
  carries it.

GET /Items/{itemId}/Images/Chapter/{index}?tag=…   (chapterImageURL)
- Chapter thumbnails for the player's Chapters panel; see "Chapters, Info
  Tab & Cast Panel" under Playback Integration
```

### User Data — ✅ implemented
```
POST   /Users/{userId}/PlayedItems/{itemId}     (markPlayed)
DELETE /Users/{userId}/PlayedItems/{itemId}     (markUnplayed)
POST   /Users/{userId}/FavoriteItems/{itemId}   (markFavorite)
DELETE /Users/{userId}/FavoriteItems/{itemId}   (unmarkFavorite)
```
Played/favorite state is both read (via item `UserData`) and written from the app. `MediaDetailHeroSection` exposes watched + favorite toggles; `PersonDetailHeader` exposes a favorite toggle. Both apply the change optimistically and revert on failure.

### Search — ✅ implemented
```
GET /Users/{userId}/Items with SearchTerm
```
Exposed as `searchItems(query:itemTypes:limit:)` on `JellyfinClientProtocol`. It sends a recursive `GetItems` request with `searchTerm`, restricted to the requested `includeItemTypes`. `SearchView` drives it through `SearchViewModel`, which debounces input (~300ms), cancels in-flight requests, issues one query per item type (movies / series / episodes, one shelf each), and derives term-completion suggestions from the result titles.

**Result ordering is relevance, ranked client-side.** Exact title match first, then whole-title prefix, then word prefix, then substring; within a tier, alphabetical. The server cannot supply this: `ItemSortBy` has no relevance case, an unsorted `/Items` query returns an undefined order, and `/Search/Hints` is alphabetical too on every version this app supports (through 10.10.x, `SearchEngine` sets `OrderBy = [(SortName, Ascending)]`) while yielding a `SearchHint` with fewer fields than a `BaseItemDto`. So the request keeps `sortBy = [SortName]` purely as a deterministic fetch window and tie-breaker, over-fetches (4× the caller's limit, capped at 200) so the alphabet cannot cut the best match before ranking sees it, and `SearchRelevance` sorts and truncates. The tiers mirror the scoring provider Jellyfin added after 10.10 (`SqlSearchProvider`: exact 100 / prefix 80 / word-prefix 75 / contains 50), so the client will not disagree with the server once that ships in a release the app can rely on.

### Live TV — 🧪 experimental, tvOS only
```
GET    /LiveTv/Channels                  (getLiveChannels)
POST   /LiveTv/Programs                  (getLivePrograms — MinEndDate / MaxStartDate window; POST so channel ids ride in the body)
POST   /Items/{channelId}/PlaybackInfo   (openLiveStream — AutoOpenLiveStream)
POST   /LiveStreams/Close                (closeLiveStream)
```
Channels and programmes map onto `LiveChannel` and `LiveProgram`, not `MediaItem`. Neither is cached: a schedule goes stale by the minute. Limits and open items are in [experimental/live-tv.md](experimental/live-tv.md).

Four rules, each verified against Jellyfin 10.11.11 with an M3U tuner (evidence in [spikes/live-tv.md](spikes/live-tv.md)):

1. **"On now" is computed in the app.** The pinned SDK's `BaseItemDto` has no `currentProgram`, so the guide fetches programmes overlapping its window and finds the one airing.
2. **The live device profile offers no direct play.** Offered direct play, the server answers with the tuner's own address, which the device often cannot reach.
3. **The live profile asks for HLS in MPEG-TS segments, H.264 only.** Offered MP4 segments, a tuner with its default settings gets one endless progressive file, and AVPlayer stops on it within seconds.
4. **Every playback report for a live session carries its `LiveStreamId`.** The server releases the tuner on the stopped report only when it does. `JellyfinClient` remembers the id per play session, so report callers did not change. A stream opened but never reported is released with `/LiveStreams/Close`.

---

## Data Models

These are the domain types defined in `JellyfinKit/Models/`. They are plain `struct`s (`Sendable`, `Equatable`, `Hashable`) mapped from SDK DTOs in `Adapters/SDKAdapters.swift`. The access token is never a model field — it lives only in the Keychain.

For which item fields are mapped, which the detail page shows, and which are still unmapped, see [MEDIA_DETAIL_DATA.md](MEDIA_DETAIL_DATA.md).

**User** (`Models/User.swift`)
```swift
struct User: Identifiable {
    let id: String
    let name: String
    let serverId: String?
    let isAdministrator: Bool
    let primaryImageTag: String?
}
```

**MediaItem** (`Models/MediaItem.swift`)
```swift
struct MediaItem: Identifiable {
    let id: String
    let name: String
    let originalTitle: String?
    let type: MediaType            // movie, series, season, episode, boxSet, audio, ...
    let overview: String?
    let productionYear: Int?
    let runTimeTicks: Int64?       // Jellyfin ticks (10,000,000 per second)
    let communityRating: Double?
    let criticRating: Double?
    let officialRating: String?    // MPAA-style rating
    let tagline: String?           // marketing tagline (movies)
    let genres: [String]?
    let studios: [String]?
    let premiereDate, endDate: Date?
    let status: String?            // e.g. "Continuing", "Ended" (series)
    let childCount, recursiveItemCount: Int?
    let imageTags: ImageTags?      // tags, not URLs — URLs are built on demand
    let userData: UserData?
    let technicalInfo: MediaTechnicalInfo?   // resolution/HDR/codec/audio badges
    let people: [CastMember]?      // cast & crew credits
    let parentArtwork: ParentArtwork?        // fallback art from series/season
    let seriesId, seriesName, seasonId, seasonName: String?
    let indexNumber, parentIndexNumber: Int?
    // Computed (sample): formattedRuntime, progressPercentage, hasProgress,
    //   episodeDisplayTitle, seasonCountText, episodeCode, *BlurHash
}
```
Note: artwork is referenced by **image tags** (`ImageTags`), not pre-built URLs. URLs are constructed via `getImageURL(...)` / the `MediaArtwork` helpers. Cast/crew are modeled both as lightweight `CastMember` credits embedded on the item (`people`) and as a full `Person` for the person-detail screen; `studios` are modeled. Two supporting types live in the same file: `MediaTechnicalInfo` (backs the resolution/HDR/audio/codec badges) and `ParentArtwork` (series/season art used when an item has none of its own).

**ImageTags** (in `MediaItem.swift`)
```swift
struct ImageTags {
    let primary, backdrop, banner, thumb, logo: String?
    let primaryBlurHash, backdropBlurHash, thumbBlurHash: String?  // placeholder hashes
}
```

**UserData** (in `MediaItem.swift`)
```swift
struct UserData {
    var playbackPositionTicks: Int64?
    var playCount: Int?
    var isFavorite: Bool
    var played: Bool
    var lastPlayedDate: Date?
}
```

**Library** (`Models/Library.swift`)
```swift
struct Library: Identifiable {
    let id: String
    let name: String
    let collectionType: CollectionType?   // movies, tvshows, music, ...
    let primaryImageTag: String?
    let childCount: Int?
    // Computed: systemImageName (SF Symbol per collection type)
}
```

**Person** (`Models/Person.swift`)
```swift
struct Person: Identifiable {
    let id: String
    let name: String
    let biography: String?
    let birthDate, deathDate: Date?
    let birthPlace: String?
    let primaryImageTag, primaryBlurHash: String?
    let isFavorite: Bool
    // Computed: formattedBirthDate, formattedDeathDate, age
}
```

**CastMember** (`Models/CastMember.swift`) — a lightweight credit entry embedded on a `MediaItem`, distinct from `Person`
```swift
struct CastMember: Identifiable {
    let id: String
    let name: String
    let role: String?
    let kind: ...              // actor, director, writer, ...
    let primaryImageTag: String?
    // Computed: hasServerId (false for "person-N" fallback IDs, which don't navigate)
}
```

**Library query & filter types** (`Models/LibraryQuery.swift`)
```swift
struct LibraryQuery {                 // drives getLibraryItems
    var sort: LibrarySort             // name, releaseDate, dateAdded, communityRating, criticRating
    var direction: LibrarySortDirection
    var genres: Set<String>
    var decades: Set<Int>
    var watched: WatchedFilter        // any, unplayed, played
    var favoritesOnly: Bool
    var officialRatings: Set<String>
    // Computed: isFiltering, expandedYears, withFiltersCleared
}
struct MediaItemPage { let items: [MediaItem]; let startIndex: Int; let totalRecordCount: Int?; /* hasMore */ }
struct LibraryFilterOptions { let genres: [String]; let officialRatings: [String]; let years: [Int]; /* decades */ }
```

**ServerInfo** (`Models/ServerInfo.swift`) — `Codable`
```swift
struct ServerInfo {
    let serverName, version, id: String
    let startupWizardCompleted: Bool?
    static let minimumVersion = "10.11.11"   // computed isSupported
}
```
`connect()` reads it from `fetchPublicServerInfo()` before sending credentials and refuses a server below the minimum. A restored session is re-checked alongside its token: a version below the minimum ends it with the same message, and a fetch that fails keeps it. A cache-restored session runs the check in its background validation, so the instant connect stays instant.

**PlaybackSessionInfo / MediaSource / MediaStreamInfo** (`Models/PlaybackSession.swift`)
Describe the playable media sources returned by `PlaybackInfo`, including audio/subtitle stream lists (`MediaStreamInfo`) used for in-player track switching. `PlaybackTicks` provides ticks↔seconds conversion helpers.

---

## Caching Strategy

### Storage tiers (all implemented)
- **Keychain**: `SavedSession` (server URL, user ID, access token) + a stable device ID
- **SwiftData** (`Persistence/Cache/`): metadata snapshots + user state, added 2026-07-30 for #24
- **URLCache**: artwork images, via `URLCache.shared` configured at app launch (16MB memory / 256MB disk)
- **UserDefaults**: selected theme identifier, plus the cache's schema-version marker

### What the SwiftData cache holds

Display acceleration only. Every cached render is followed by a network refresh — the server stays authoritative, and the cache exists so a cold start paints something real instead of skeletons.

`CachingJellyfinClient` is the sole writer, a write-through decorator over any `JellyfinClientProtocol`. It persists exactly this list:

| Key | Written on |
|-----|-----------|
| `.currentUser` | `authenticate` / `fetchCurrentUser` |
| `.libraries` | `getLibraries` |
| `.homeSnapshot` | Home's composed shelves |
| `.mediaDetail(itemID:)` | `getMediaItem` |
| `.libraryFirstPage(libraryID:)` | `getLibraryItems`, **page 0 of the default query only** (name ascending, unfiltered) |
| `.genreBackdrops` | genre shelf backdrop picks |
| user-state rows | after a server-acknowledged `markPlayed` / `markFavorite` and friends |

Filtered queries, re-sorted queries, and follow-up pages are deliberately never cached — they multiply the key space without helping a cold start.

Cache writes are awaited before the client returns, so a caller that re-fetches immediately reads its own write. The cost is a few milliseconds against a network call that just completed.

### Scoping (a privacy boundary)

Every row is keyed by a `CacheScope` — one Jellyfin user on one server. The server URL is normalized first (scheme and host lowercased, default `:443`/`:80` dropped, trailing slashes stripped), so `https://Media.Home/` and `https://media.home:443` land in one scope instead of two. The two halves are joined with U+001F, which cannot appear in either, so scopes cannot collide.

An unauthenticated client has no scope and therefore never writes.

### Invalidation
- **Schema version mismatch**: `MediaCacheStore.schemaVersion` covers `@Model` shapes, payload encodings, *and* key formats. Any mismatch deletes the store files and starts empty. There are **no SwiftData migrations** — the server rebuilds everything for free.
- **Unopenable store**: destroyed and retried once; if the directory itself is unusable the store falls back to in-memory and the cache goes inert.
- **Undecodable row**: deleted on read so it cannot fail twice.
- **Sign-out / forget profile**: `purge(scope:)` — the privacy boundary. Sign-out also empties `URLCache.shared` (memory and disk) and `ArtworkLoader`'s decoded images, because artwork is not scoped per user.
- **Unbounded growth**: `purgeStaleDetails(scope:keepingNewest:)` keeps the newest 500 `.mediaDetail` rows. Every other key family is a fixed, small set.
- **Everything else**: refresh-on-read. There is no TTL, no background refresh, and no pull-to-refresh.

### Failure posture
Reads, writes, saves, and store-file deletion all swallow errors — a cache failure becomes a cache miss, never a user-visible error. **Known gap**: none of it is logged, so a persistently broken store disables caching indefinitely with no signal.

### What is NOT cached
- Authentication tokens (Keychain only)
- Video streams (always streamed, never stored)
- Playback URLs and transcoding decisions (server-side; `CachingJellyfinClient` passes these straight through)

---

## Playback Integration

### Video Player Strategy
**Decision (implemented)**: `AVPlayer` + `AVPlayerViewController`, bridged into SwiftUI via a `UIViewControllerRepresentable` (`PlayerViewController`, guarded by `#if canImport(UIKit)`). No third-party player (VLCKit was considered but not adopted). Playback lifecycle is owned by `PlaybackViewModel` (`@Observable @MainActor`).

**Implemented capabilities**:
- Direct play of the original file when the server says the source is compatible (`MediaSource.supportsDirectPlay`) and the requested tracks are the defaults; HLS otherwise
- Resume from saved position (client-side seek — works on both paths)
- Audio + subtitle track switching (rebuilds the stream with the chosen indices; an explicit selection on a direct-play session falls back to HLS, and clearing back to defaults returns to direct play. On tvOS, surfaced via `AVPlayerViewController` transport-bar menus)
- Episode autoplay with an "Up Next" countdown overlay (`UpNextOverlayView`)
- Trickplay seek previews on HLS sessions — native scrub thumbnails in the system transport bar (see below)
- Chapter markers in the tvOS Chapters panel, a populated Info tab, and a "Cast & Crew" info tab (see below)

**Planned**: playback speed control, Picture-in-Picture, broader codec support.

### Trickplay Seek Previews (implemented)

Jellyfin 10.9+ generates trickplay data server-side: JPEG tile sheets (a grid
of thumbnails per image) plus a manifest of tile geometry, keyed by media
source id and thumbnail width.

**Endpoints used**:
```
GET /Items?ids={itemId}&userId={userId}&fields=Trickplay,Chapters,People  (getPlaybackExtras)
- Trickplay manifest, chapters, and cast live on the item DTO, not
  PlaybackInfo; one fields-scoped fetch covers all three, adapted to
  PlaybackExtras (TrickplayManifest / TrickplayInfo / Chapter / CastMember,
  malformed entries dropped)

GET /Videos/{itemId}/Trickplay/{width}/{index}.jpg          (trickplayTileURL)
- One tile sheet; authenticated with api_key like stream URLs. Cached via the
  shared URLCache with .returnCacheDataElseLoad (the server sends no
  Cache-Control headers, so heuristic freshness would be ~zero)
```

**How presentation works** — the system scrubber renders previews only from
HLS I-frame renditions, which Jellyfin's HLS does not provide (it advertises
trickplay as a Roku-style `EXT-X-IMAGE-STREAM-INF`, which AVFoundation
ignores), and AVKit has no API for injecting scrub thumbnails. The app
bridges the gap by synthesizing the I-frame rendition client-side:

1. For an HLS session whose item has trickplay data, `PlaybackViewModel`
   starts a `TrickplayLocalServer` — a loopback-only HTTP listener on an
   ephemeral port — and plays `http://127.0.0.1:{port}/master.m3u8`
2. The server fetches Jellyfin's real master playlist, absolutizes every URI
   (video/audio/subtitle playlists keep streaming directly from Jellyfin),
   drops the Roku image tag, and appends an `mjpg` I-frame rendition
   (`TrickplayHLSPlaylist`) — image-based trick play per HLS authoring spec
   6.17
3. Segment requests are served on demand: fetch the tile sheet covering the
   thumbnail, crop the cell (`TrickplayResolver`), re-encode as JPEG, and
   wrap it in a single-sample fMP4 fragment (`TrickplayIFrameMuxer`)

The system transport bar then shows position-accurate previews while
scrubbing, fetching segments as the cursor moves. A local HTTP server is
required — AVFoundation's preview pipeline probes an
`AVAssetResourceLoader`-served rendition once and silently abandons it, so a
custom-scheme loader cannot deliver I-frame media (verified empirically).

**Degradation**: items without trickplay data (or a failed manifest fetch)
play the plain stream URL — scrubbing behaves exactly as before. If the
interposed master fetch fails mid-session, the server 302-redirects the
player to the origin master. A failed segment costs one preview frame.
Direct play never interposes: tvOS already generates scrub thumbnails for
progressive files natively.

**Rejected alternatives** (full analysis on issue #59): a scrub-tracking
overlay (AVKit issues no live seeks during paused scrubbing — the player
learns the target only at commit, so no signal exists to drive one);
`EnableTrickplay` on the master (emits the Roku tag AVFoundation ignores);
the iOS 27 `AVInterface*`/casting protocol family (unavailable on tvOS).

### Chapters, Info Tab & Cast Panel (implemented)

HLS remux/transcode streams carry none of the source file's embedded
metadata, so the player reconstructs three AVKit surfaces from Jellyfin data
(`PlayerMetadataFactory`, applied by `PlaybackViewModel.beginPlayback`):

- **Chapter markers** (tvOS only — `AVPlayerItem.navigationMarkerGroups` does
  not exist in the visionOS SDK): Jellyfin `ChapterInfo` → one
  `AVNavigationMarkersGroup` (nil title = chapter list; each marker's range
  runs to the next chapter's start, the last to the item's runtime). Attached
  for every play method, so direct play and HLS share one chapter source.
- **Info tab / title view**: `AVPlayerItem.externalMetadata` built from the
  item — title, subtitle (series · S#E# for episodes, tagline otherwise),
  overview, genres, official rating, poster artwork.
- **Cast & Crew tab** (tvOS + visionOS): cast from the extras fetch
  (shelf-launched items never carry the People field; the launching item is
  only a fallback) rendered as a horizontal row of `CastCard`s in a
  `UIHostingController`
  (`CastInfoViewController`), attached via
  `AVPlayerViewController.customInfoViewControllers`. Display-only — the
  player is presented outside the tab's `NavigationStack`, so cards don't
  navigate to `PersonDetailView`.

Text metadata lands synchronously at playback start; artwork upgrades it in
one re-set once fetches finish (`ChapterArtworkLoader`). Chapter thumbnails
prefer the server's extracted chapter image
(`GET /Items/{itemId}/Images/Chapter/{index}?tag=…`) and fall back to
cropping the trickplay thumbnail at the chapter's timestamp — chapter-image
extraction is off by default on many servers, while trickplay usually exists.
Chapters with neither source stay title-only. All of it degrades silently:
no chapters, no runtime, or failed fetches simply leave the panel/tab empty.

**Deferred candidates** (written decisions, issue #58): playback speed —
`AVPlayerViewController.speeds` is native, but rate > 1.0 over the universal
HLS endpoint risks outrunning server-side transcode pacing; needs an
empirical test before shipping. Picture-in-Picture — interacts with the
trickplay loopback server lifecycle when backgrounded. "Skip Intro"
contextual actions — needs the MediaSegments API surface (Jellyfin 10.10+),
which the client doesn't fetch yet.

### Streaming (as implemented)
- **Two delivery paths**, chosen per source by `MediaSource.playMethod(audioStreamIndex:subtitleStreamIndex:)` and resolved by `JellyfinClient.resolveStream(for:parameters:)`:
  - **Direct play**: `GET /Videos/{itemId}/stream?static=true` — the original file, no server processing
  - **HLS universal endpoint**: `GET /Videos/{itemId}/master.m3u8` — the server remuxes when codecs are compatible (reported as DirectStream) and transcodes otherwise. It must be the *master* playlist, not `main.m3u8`: only the master advertises WebVTT subtitle renditions and can carry the synthesized I-frame rendition `PlaybackLocalServer` appends (see `StreamURLBuilder.hlsURL`)
- `PlaybackInfo` is requested first to obtain media sources and a play session ID
- Offline downloads NOT supported in v1.0

### HDR, Video Range & the Display (implemented)

How an HDR source is delivered depends on three parties: what the app
declares, what the server decides, and which variant AVFoundation selects
for the attached display. All three had to be aligned (#146):

**What the app declares.** The device profile and the hand-built HLS URL
both carry the ranges Apple hardware displays natively:
`SDR, HDR10, HLG, DOVIWithHDR10` (profile: a `VideoRangeType` condition;
URL: the codec-scoped `hevc-rangetype` stream option — the two are
asserted equal by `DeviceProfileTests`). **A client that declares no range
is assumed SDR-only**, and the resulting tone-map forces a full-resolution
software re-encode that weak servers deliver far below realtime — the
root cause of "4K hangs" (observed: 0.13× for a 4K HEVC re-encode while
the same-resolution SDR file stream-copied instantly).

Deliberately not declared:

- `DOVIWithEL` (Dolby Vision profile 7, dual-layer): no Apple hardware
  decodes the enhancement layer. Its omission — with HDR10 present —
  selects the server's strip-on-copy path (Jellyfin 10.11+ removes the
  EL/RPU with a bitstream filter, `hevc_metadata=remove_dovi=1`, during a
  stream copy; the HDR10-compatible base layer passes through untouched).
- `DOVI` (profile 5): no HDR10-compatible base layer, so an unsignaled
  copy displays with broken color. Declare only after DV playlist
  signaling is verified on device.

**What the server offers.** When the video stream can be copied, the
master playlist contains the copy (`VIDEO-RANGE=PQ`) *plus* injected
"backward-compatibility" SDR re-encode variants (HEVC and H.264, marked
`AllowVideoStreamCopy=false`) at the same advertised bandwidth, so
clients choose by color range.

**What the interposer rewrites.** `TrickplayHLSPlaylist.rewriteMaster`
drops the HEVC-SDR variant (an unsustainable software x265 encode) and
clamps the H.264-SDR variant to `MaxWidth=1920, VideoBitrate=15M` with
honest `BANDWIDTH`/`RESOLUTION` attributes. The fallback cannot be
removed entirely: **HLS HDR eligibility follows the attached display,
not decode capability** — a PQ-only master is refused outright
(`CoreMediaErrorDomain -12927`) on any SDR display, identically on the
tvOS simulator and an Apple TV 4K on a 1080p panel, and the gate cannot
be bypassed by stripping the `VIDEO-RANGE` attribute.

**Resulting behavior per display:**

| Display | HDR source | Result |
| --- | --- | --- |
| HDR (Vision Pro, HDR TV) | HDR10 / HLG / DV 8 | Stream-copy, true HDR |
| HDR | DV 7 (dual-layer) | Stream-copy with server-side strip to HDR10 |
| SDR (incl. simulator) | any HDR | Clamped 720p H.264 tone-map fallback |
| any | SDR | Stream-copy (range declaration changes nothing) |

The clamp values are measured against the reference weak server (a
Synology DS1522+, no video engine, software-transcoding a ~60 Mbps 4K
HDR10 HEVC source): unthrottled, 1080p/15M sustains 1.14× realtime and
720p/8M sustains 1.45×. Beware the dashboard's fps gauge during live
sessions — Jellyfin throttles ffmpeg once it runs ahead of the playback
position, so a mid-session reading reflects the throttle duty cycle, not
capacity; measure with a paced segment fetch instead. Only a full 4K
tone-map re-encode is genuinely beyond such servers (0.13×). A
progressive-remux path that would let SDR displays take the copy
outright (the eligibility gate is HLS-specific) is tracked in #172.

**Display resolution** is deliberately not constrained: the profile sends
no `Width`/`Height` conditions. An Apple TV 4K decodes 4K regardless of
the attached panel and the compositor scales; requesting a downscale
would convert a free stream-copy into exactly the re-encode described
above.

### Playback State Sync (implemented)
- Report play start immediately on stream start
- Progress updates every 10 seconds while playing (interval is injectable for tests), plus on pause/play transitions
- Stop report on exit/finish with current position
- Resume from saved position (`userData.playbackPositionTicks`) on next play

---

## API Client Architecture

### Networking Layer
**Library**: `jellyfin-sdk-swift` (built on [Get](https://github.com/kean/Get)/URLSession). JellyfinKit calls SDK `Paths.*` and adapts the DTOs to domain models. Its one hand-built request is `stopEncoding(playSessionId:)`: Jellyfin 12 dropped `DELETE /Videos/ActiveEncodings` from its API document, so the generated SDK has no `Paths` call for it, yet 10.11.11 and 12.4 both stop the transcode when it arrives.

**Structure (as implemented)**:
```
JellyfinKit/Sources/JellyfinKit/
├── Client/
│   ├── JellyfinClient.swift          (JellyfinClientProtocol + concrete client)
│   ├── StreamURLBuilder.swift        (direct-play + HLS URL construction)
│   └── DeviceProfile+JellyShark.swift (codec/container capabilities)
├── Models/
│   ├── User.swift, MediaItem.swift, Library.swift
│   ├── Person.swift, CastMember.swift, LibraryQuery.swift
│   ├── ServerInfo.swift, PlaybackSession.swift
├── Adapters/
│   ├── SDKAdapters.swift             (DTO → domain mapping)
│   └── PlaybackAdapters.swift
├── Persistence/
│   ├── KeychainStore.swift
│   ├── SessionStore.swift            (SessionStoring protocol + SavedSession)
│   └── Cache/
│       ├── MediaCacheStore.swift     (@ModelActor + the two @Model types)
│       ├── CacheScope.swift          (normalized server + user id = one scope)
│       ├── CacheSnapshotKey.swift    (which payload a row holds)
│       ├── CachedHomeSnapshot.swift  (the Home cold-start blob)
│       ├── ScopedCache.swift         (scope-bound facade over the store)
│       └── UserStateStore.swift      (live played/favorite/resume overlay)
├── Networking/
│   └── APIError.swift
└── JellyfinKit.swift
```
`Client/CachingJellyfinClient.swift` is the write-through decorator that feeds the cache; it is the only writer.

### Error Handling (implemented)
- `APIError` enum covers invalidURL, httpError, unauthorized, forbidden, notFound, serverError, networkError, decodingError, unsupportedServerVersion, notAuthenticated, generic
- `JellyfinClient.mapTransportError(_:)` maps `Get.APIError` HTTP status codes (401→unauthorized, 403→forbidden, 404→notFound, 500+→serverError) to `APIError`
- Views degrade gracefully (e.g. Home shows empty sections rather than blocking on errors)

### Request Patterns
- Async/await for all API calls
- Pagination params supported (`Limit`/`StartIndex`); `LibraryItemsView` pages a library in fixed-size batches and loads more on infinite scroll, tracking `MediaItemPage.totalRecordCount` to know when to stop
- Image loading via `ArtworkImage` → `ArtworkLoader`, not `AsyncImage`: encoded bytes ride the shared `URLCache` through the loader's own connection-bounded session (#109), decoded bitmaps live in two cost-bounded `NSCache` tiers split by size class (#105), and decodes downsample through ImageIO to the slot's pixel size
- Search input is debounced (~300ms) with in-flight cancellation in `SearchViewModel`
- _(planned)_ Retry logic for transient failures, predictive prefetching

---

## Performance Considerations

### Optimization Strategies
- **Lazy loading**: Fetch metadata on-demand, not upfront
- **Pagination**: Never load entire library at once
- **Image resolution**: Request appropriate sizes for device/context
- **Prefetching**: Predictive loading for likely-next content
- **Background tasks**: Metadata updates during idle time

### Bandwidth Management
- Respect user's network conditions
- Streaming quality cap, user-set in Settings (#168): Maximum / 40 / 20 / 8 / 4 / 2 Mbps, persisted in `PlaybackPreferences`. The chosen ceiling narrows the engine's declared `maxStreamingBitrate`, so it reaches both the PlaybackInfo request (which decides `SupportsDirectPlay`) and the HLS `VideoBitrate`/`AudioBitrate` pair. Maximum is the default and leaves the declared 120 Mbps ceiling in place. A measured "Auto" tier is not built.
- Cellular data warnings/restrictions (iOS)
- Download size estimates before transcoding

---

## Platform-Specific Considerations

### tvOS
- **Focus-driven loading**: Prefetch on focus, load on selection
- **Top Shelf**: Quick actions to resume watching
- **Siri integration**: "Play [movie name] in Jelly Shark"
- **Remote control**: Play/pause/skip mappings

### visionOS  
- **Spatial data**: Window management for detail views
- **Immersive playback**: Full environment video player
- **Hand gestures**: Natural playback controls
- **Eye tracking**: Attention-aware pause/resume

---

## Testing Strategy

### API Testing
- Mock Jellyfin server for unit tests
- Integration tests against real test server
- API version compatibility matrix
- Network failure simulation

### Test Server Setup
- Docker container with Jellyfin test instance
- Seeded with sample content
- Consistent test data for CI/CD

---

## Future Enhancements

### v1.x Candidates
- Multiple server support (switch between home/remote)
- Offline downloads for travel
- Live TV recording and timers (viewing is experimental, see above)
- Plugin support (intro skipper, theme music, etc.)
- Cast/AirPlay support

### v2.x Possibilities
- Social features (watch parties, shared playlists)
- Advanced filtering/sorting
- Custom collections
- Parental controls beyond server settings

---

## Jellyfin API Resources

**Official Documentation**: https://api.jellyfin.org  
**API Spec (OpenAPI)**: https://api.jellyfin.org/openapi/api-docs  
**GitHub**: https://github.com/jellyfin/jellyfin  
**Community Forum**: https://forum.jellyfin.org

---

## Open Questions

1. Transcode quality defaults - let users configure or auto-detect?
2. Local metadata editing (update server) or read-only?
3. Background playback (audio) on iOS?
4. Plugin detection and integration strategy?
5. Server-side user preferences vs app-side preferences?
