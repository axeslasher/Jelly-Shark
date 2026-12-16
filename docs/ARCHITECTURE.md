# Architecture

## Overview

Jelly Shark is a multi-platform Jellyfin client for tvOS and visionOS, built with a modular architecture that prioritizes shared code while respecting platform-specific interaction paradigms.

## Core Principles

- **Modular from day one**: Clear separation of concerns via Swift Package Manager
- **Platform-aware, not platform-specific**: Shared business logic with platform-specific UI adaptations
- **Design system driven**: Components and theming as first-class architectural concerns
- **Server as source of truth**: Jellyfin server is the canonical data source; local storage is for caching and performance

## Module Structure

### JellyfinKit
**Purpose**: API client, networking, and data models

**Responsibilities**:
- Jellyfin API integration and authentication
- Network request handling
- Response parsing and error handling
- Data model definitions (Media, User, Library, etc.)
- Media streaming coordination
- Persistence: Keychain session storage and the SwiftData metadata/user-state cache (`Persistence/`)

**Dependencies**: Foundation, [jellyfin-sdk-swift](https://github.com/jellyfin/jellyfin-sdk-swift) (3.4.0, generated from the Jellyfin 12 API; 10.11 servers stay supported), [Get](https://github.com/kean/Get) (declared `from: 2.1.6`, resolves to 2.2.1; used to inspect HTTP status codes for error mapping)

**Platform support**: Fully shared (tvOS, visionOS)

**Structure** (as implemented):
```
JellyfinKit/
├── JellyfinKit.swift   (module stub)
├── Adapters/           (SDK response → app model mapping, incl. playback/chapter/trickplay)
├── Affinity/           (taste-signal extraction, scoring, and selection behind the affinity shelves)
├── Client/             (JellyfinClient facade, caching wrapper, device profile, stream URL builder)
├── Discovery/          (UDP-broadcast discovery of servers on the local network)
├── Models/             (MediaItem, Library, Person, PlaybackSession, trickplay and subtitle types)
├── Networking/         (APIError — HTTP status → error mapping)
├── Persistence/        (KeychainStore and SessionStore; the SwiftData cache under Cache/)
└── Remux/              (Matroska demux → fMP4 mux, HLS segment planning, audio selection)
```

#### SDK Integration Architecture

JellyfinKit wraps the official `jellyfin-sdk-swift` package using a **Facade/Wrapper pattern**. This provides a clean, app-specific API while leveraging the official SDK for network requests and API compatibility.

```
┌─────────────────────────────────────────────────────────┐
│                  App (Features module)                   │
├─────────────────────────────────────────────────────────┤
│                   JellyfinKit (ours)                     │
│  ┌───────────────────────────────────────────────────┐  │
│  │  JellyfinClientProtocol                           │  │
│  │  - Clean, app-focused async API                   │  │
│  │  - Our domain types: User, MediaItem, Library     │  │
│  └──────────────────────┬────────────────────────────┘  │
│                         │ wraps                          │
│  ┌──────────────────────▼────────────────────────────┐  │
│  │           jellyfin-sdk-swift (official)           │  │
│  │  - JellyfinAPI.JellyfinClient                     │  │
│  │  - SDK types: BaseItemDto, UserDto, etc.          │  │
│  │  - Auto-generated from OpenAPI spec               │  │
│  └───────────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────────┘
```

#### Why This Pattern?

**Benefits of wrapping the SDK:**
1. **Clean API surface**: App code works with simple `User`, `MediaItem`, `Library` types instead of verbose SDK DTOs
2. **Isolation from SDK changes**: SDK updates don't ripple through the entire app
3. **Testability**: `JellyfinClientProtocol` enables easy mocking for unit tests
4. **Curated functionality**: Only expose methods the app actually needs
5. **Computed conveniences**: Add `formattedRuntime`, `progressPercentage`, etc. on our types

**What the SDK provides:**
- Auto-generated API coverage matching Jellyfin server OpenAPI spec
- Proper authentication header handling
- Type-safe request/response handling
- Maintained by the Jellyfin team

#### Adapter Layer

The `Adapters/` folder maps SDK types to our domain types. `SDKAdapters.swift` holds most of the mappings — not just the three shown below but also `Person`, `CastMember` (via `people`), `ImageTags`, `UserData`, `MediaTechnicalInfo`, `ParentArtwork`, `MediaType`, and `CollectionType`; `PlaybackAdapters.swift` maps the playback-info/media-source DTOs. Representative example:

```swift
// SDK type → Our type
extension User {
    init(from dto: JellyfinAPI.UserDto) { ... }
}

extension MediaItem {
    init(from dto: JellyfinAPI.BaseItemDto) { ... }
}

extension Library {
    init(from dto: JellyfinAPI.BaseItemDto) { ... }
}
```

This adapter pattern keeps mapping logic centralized and testable.

---

### DesignSystem
**Purpose**: Theming engine, design tokens, and base UI components

**Responsibilities**:
- Design token definitions (color, typography, spacing, motion)
- Theme management and switching
- Base SwiftUI components with variant support
- Platform-specific adaptations (focus states, spatial layout)
- Accessibility support

**Dependencies**: SwiftUI (no external dependencies)

**Platform support**: Shared with platform-specific variants

**Key concepts**:
- Themes as data via a `Theme` protocol, switched at runtime by `ThemeManager` (`@Observable` singleton, persisted to `UserDefaults`)
- Design tokens: `BaseColors` (the Tailwind CSS v4 palette, oklch → extended linear sRGB via `Color(oklch:)`), `TypographyTokens`, `SpacingTokens`, `MotionTokens`
- Base components: `ArtworkImage` (backed by `ArtworkLoader`, a bounded decoded-image cache — not `AsyncImage`), `ContentShelf`, `ArtworkShelfItem`, `CastCard`, `CircleActionButton`, `MetadataLabelStyle`, `GenreShelfItem`, `ShelfCaption`, `Skeleton`, `FailedShelfNotice`, `CardButtonStyle`, `ShelfFocusID`, a `glassButtonStyle()` modifier, a `BlurHash` decoder, and `ComponentPlaceholder`. (A reusable component library exists; the configurable *variant* system in DESIGN_SYSTEM.md does not yet.)

**Current state**: All five themes are implemented (`StandardTheme`, `HorrorTheme`, `ActionTheme`, `VideoStoreTheme`, `SciFiTheme`) with per-theme fonts and motion; the four genre palettes are hand-curated `BaseColors` selections, guarded by WCAG contrast tests. Further refinement is design work, not cleanup. The component-variant system (poster-dominant, landscape, etc.) is documented in DESIGN_SYSTEM.md but not yet built.

---

### Features
**Purpose**: Application features, screens, and user flows

**Responsibilities**:
- View implementations (library browsing, media detail, playback)
- View models and state management
- Navigation coordination
- Feature-specific business logic

**Dependencies**: JellyfinKit, DesignSystem, SwiftUI

**Platform support**: Some shared, some platform-specific (`#if os(tvOS)` guards for button styles, keyboard types, and the player view)

**Structure** (as implemented):
```
Features/
├── RootView.swift          (.sidebarAdaptable TabView: Home, a tab per library, Live TV on tvOS when the server has it, Search, Settings)
├── AppSession.swift        (app-level session/client state)
├── ContentRefreshCoordinator.swift (fans a single refresh out to the screens that need it)
├── HomePreferences.swift   (persisted home-screen preferences)
├── PlaybackPreferences.swift (persisted audio/subtitle preferences)
├── Features.swift          (module stub — imports only)
├── Affinity/               (AffinityShelvesView + AffinityShelvesViewModel)
├── Artwork/                (MediaArtwork image-URL helpers, TrimmedLogoImage)
├── Genre/                  (GenreShelvesView + GenreShelvesViewModel, GenreCardView + GenreCardViewModel, GenreBackdropStore)
├── Home/                   (HomeView + HomeViewModel, hero backdrop/motion/section, shelves section, placeholders)
├── LiveTV/                 (experimental, tvOS: LiveGuideView + LiveGuideModel, GuideLayout, LivePlaybackView + LivePlaybackViewModel, LiveChannelCard, OnAirNowShelf)
├── Library/                (LibraryItemsView + LibraryItemsViewModel, LibraryFilterBar, GenreFilter, LibraryQueryDisplay, PosterGridLayout)
├── MediaDetail/            (MediaDetailView + MediaDetailViewModel, hero/episodes/shelves/credits sections)
├── PersonDetail/           (PersonDetailView + PersonDetailViewModel, PersonDetailHeader, PersonDetailShelves)
├── Playback/               (the public PlayerEngine seam and its registry, PlaybackContainerView, PlayerViewController, PlaybackViewModel, PlaybackLocalServer, UpNextOverlayView, audio/subtitle option matchers)
├── Search/                 (SearchView + SearchViewModel — debounced search UI)
├── Settings/               (SettingsView, ServerConnectionView, ServerConnectionViewModel)
└── PreviewSupport/         (FeaturesPreview trait, PreviewData fixtures)
```
Authentication is not a separate folder — server connection lives under `Settings/`.

---

### AetherEnginePlayback
**Purpose**: The experimental AetherEngine playback engine (#389), off by default

A `PlayerEngine` and `PlayerEngineHosting` conformer, `AetherPlayerEngine`, and the tvOS
overlay that draws the subtitle cues AVKit does not, in the viewer's system caption
style. Its own package because the engine ships binary frameworks (see
[Binary dependency policy](#binary-dependency-policy)). It depends on `Features` and
`JellyfinKit`; nothing in either depends on it.

What the adapter decides without a player is in files of its own, as pure functions:
the capability declaration, the AVKit menu mapping, the failure wording and the display
state. `AetherEnginePlaybackTests` covers them and runs on the simulator, through the
`Jelly Shark` scheme, because the engine's binaries have no Mac slice.

**Dependencies**: [AetherEngine](https://github.com/superuser404notfound/AetherEngine)
7.78.0, pinned exactly, which brings FFmpegBuild, LibDovi and SMBClient.

**Platform support**: tvOS and visionOS, arm64 only in the simulator. What works and what
does not is in [experimental/aether-engine.md](experimental/aether-engine.md).

---

### App Target
**Purpose**: Shared SwiftUI entry point and configuration

`Jelly Shark` is a **single app target** (`Jelly_SharkApp.swift`) that builds for both tvOS and visionOS. It does four things: creates the persistent `MediaCacheStore` (as a `let` on the `App` struct, because `App` is instantiated once per process while `RootView.init` re-runs on every body evaluation and each `makePersistent()` opens the store files), configures `URLCache.shared` (16MB memory / 256MB disk) for artwork in `init()`, registers the `PlayerEngineRegistry` factory that picks `AetherPlayerEngine` when the Settings switch is on, and presents `RootView(cache:)` in a `WindowGroup` under `.preferredColorScheme(.dark)`. The template `Item` model and `ContentView` have been removed; the only `ModelContainer` in the project is the one `MediaCacheStore` owns.

**Current state**:
- tvOS: focus-driven `TabView` navigation, remote-friendly controls, AVPlayer transport-bar menus for audio/subtitle selection
- visionOS: runs via the shared SwiftUI views; no spatial/immersive-specific code yet (`#if os(visionOS)` only appears for a device-name string)

**Planned**: Top Shelf extension, Siri integration, visionOS spatial layouts and immersive playback.

---

## Data Flow

```
User Interaction
    ↓
Feature Views (SwiftUI)
    ↓
View Models (@Observable @MainActor)
    ↓
JellyfinKit (JellyfinClientProtocol)
    ↓
jellyfin-sdk-swift
    ↓
Jellyfin Server
```

**Every screen has a view model.** The `@Observable @MainActor` layer above is applied throughout — `ServerConnectionViewModel`, `HomeViewModel`, `LibraryItemsViewModel`, `MediaDetailViewModel`, `PersonDetailViewModel`, `SearchViewModel`, and `PlaybackViewModel`, plus `GenreShelvesViewModel` / `GenreCardViewModel` behind the genre shelves. Each has a Swift Testing suite in `FeaturesTests`; the server-backed ones drive it through `MockJellyfinClient`. Views keep only presentation state — server fetches and the optimistic played/favorite toggles live in the view models. The app-level `AppSession` and `HomePreferences` use the same `@Observable @MainActor` shape. Extracting the last three (Home, MediaDetail, PersonDetail) was tracked as test debt in issue #26, now closed by PR #103.

### Persistence Strategy

Four mechanisms, all implemented:

- **Keychain** (`SessionStore` / `KeychainStore`): the access token, server URL, and user ID as a `SavedSession`, plus a stable per-install device ID. Sessions are restored and re-validated on launch. Tokens live here and nowhere else.
- **UserDefaults**: the selected theme identifier (via `ThemeManager`) and the cache's schema-version marker.
- **URLCache**: artwork images (configured on `URLCache.shared` in the app's `init()`).
- **SwiftData** (`Persistence/Cache/`): the cold-start metadata and user-state cache, added 2026-07-30 for issue #24.

#### The SwiftData cache

`MediaCacheStore` is a `@ModelActor` — an actor, not `@MainActor`, so the write fan-out after a load (a multi-hundred-KB blob plus user-state upserts for ~100 items) never competes with the focus engine on the main thread. Two `@Model` types back it: `CachedSnapshot` (a Codable blob keyed by scope + entry) and `CachedUserState` (played / favorite / resume position as the server last reported them).

**Scoping is a privacy boundary, not an optimization.** Every row is keyed by a `CacheScope` — one Jellyfin user on one server, with the server URL normalized (host case, default ports, trailing slashes) so cosmetic address variants share a scope instead of fragmenting it. Sign-out purges exactly one scope; saved profiles (#192) get one scope each. Two users can never read each other's rows.

**Writes go through one choke point.** `CachingJellyfinClient` is a write-through decorator over any `JellyfinClientProtocol`, so persistence lives in one file instead of a dozen forgettable call sites in view models. It persists `.currentUser`, `.libraries`, `.mediaDetail`, `.genreBackdrops`, and `.libraryFirstPage` (page 0 of the *default* query only — filtered, re-sorted, and follow-up pages are never cached), plus server-acknowledged user state after a mark-played or favorite toggle. Playback URLs, transcoding decisions, and auth tokens pass straight through untouched, per CLAUDE.md.

**No migrations, by design.** `MediaCacheStore.schemaVersion` covers the `@Model` shapes, the Codable payload encodings, *and* the key formats; any mismatch — or any store the current code cannot open — deletes the store files and starts empty. The server rebuilds the contents, so migration machinery would be preserving data that is free to re-fetch. The store lives under `Caches/` on purpose: tvOS treats bulk local storage as evictable, and eviction is semantically fine here.

**Every failure degrades to a cache miss.** Reads, writes, saves, and store-file deletion all swallow errors; an undecodable row is deleted so it cannot fail twice; an unusable directory drops the store to in-memory rather than taking the app down. A cache that can break media browsing is worse than no cache. The cost of that posture is diagnostic silence — a persistently broken store disables caching indefinitely with no signal.

**CloudKit**: Not currently planned. Server is source of truth. May add for cross-device preference sync later.

---

## Platform Adaptations

### What Shares (90%+)
- API client and networking
- Data models
- Business logic
- Design tokens
- Base component implementations
- Authentication flows

### What Diverges
- Navigation patterns (TabView vs WindowGroup/Ornaments)
- Input handling (remote vs hands/eyes)
- Focus management (tvOS focus engine vs visionOS spatial)
- Layout for depth/immersion (visionOS)
- Top Shelf vs Home View experiences

### Adaptation Strategy
Platform differences handled through:
1. Compiler directives (`#if os(tvOS)`)
2. Protocol-based abstractions
3. Theme system variants
4. Dependency injection where beneficial

Preference: Keep components platform-agnostic when possible, use injection over conditionals.

---

## Tech Stack

**Language**: Swift 6.2+  
**UI Framework**: SwiftUI  
**Networking**: jellyfin-sdk-swift (3.4.0), built on Get/URLSession  
**Playback**: AVKit / AVPlayer (HLS transcode streaming)  
**Persistence**: Keychain (session) + SwiftData (metadata/user-state cache) + URLCache (artwork) + UserDefaults (theme)  
**Testing**: Swift Testing  
**Dependency Management**: Swift Package Manager  
**Minimum Deployments**: 
- tvOS 26.0+
- visionOS 26.2+

---

## Testing Strategy

Two venues, both run by `.github/workflows/tests.yml` on every PR. `make test-host` runs JellyfinKit alone via `swift test` (~5s, no simulator — the inner-loop tier); `make test-sim` runs the DesignSystem, Features, app, and UI suites on a tvOS simulator, because those targets reference tvOS/visionOS-only SwiftUI APIs and no longer compile for the Mac host. See CLAUDE.md § Building & Running for the full tier table.

**Unit tests (implemented)**: ~291 in JellyfinKit, ~416 in Features, ~47 in DesignSystem. Coverage is deep on cancellation races, stale async responses, cache corruption and scope isolation, remux edge cases, playback serialization, and optimistic user-state reconciliation. Server-backed paths run through `MockJellyfinClient`.

**UI tests (thin, deliberately)**: one tvOS launch smoke test asserting the tab navigation renders. The app target's unit suite is still an Xcode template stub. This is the known gap — authentication through the UI, tab/navigation-path behavior, filtering, and playback presentation have no automated coverage.

**What no suite here can verify**: visual appearance and tvOS focus behavior. CLAUDE.md § "What tests cannot verify" documents why probe tests, print-based harnesses, and simulator UI automation have each been tried and abandoned for these. Verification is a device check.

**Manual testing**: focus navigation, spatial interactions, playback — on real hardware, against a live server.

---

## Build & Release

**Development**: Xcode 27.0+  
**CI**: GitHub Actions on every push and PR — `tests.yml` (`host`: JellyfinKit via `swift test`; `simulator`: tvOS build + DesignSystem/Features/app/UI suites; `visionos`: build only) and `swiftformat.yml` (`lint`: `swiftformat --lint`, SwiftFormat pinned to 0.62.1). The macOS jobs run on the `xcode-27` runner image, the same Xcode major version used locally.  
**CD**: `release.yml` archives both platforms from a pushed `v*` tag on the `xcode-27` runner and uploads them to TestFlight; see docs/RELEASING.md.  
**Distribution**: TestFlight, then App Store  
**Open Source**: MIT license

---

## Future Considerations

**Potential modules to extract**:
- Analytics/Telemetry (if added)
- Offline downloads management
- Custom video player controls
- Top Shelf/Home View extensions

**Performance considerations**:
- Image caching strategy
- List virtualization for large libraries
- Background fetch for metadata updates
- Memory management during media playback

**Accessibility**:
- VoiceOver support
- Dynamic type
- Reduce motion
- High contrast themes

---

## Open Questions

1. ~~**Networking layer**: Native URLSession vs Alamofire?~~ → Resolved: Using official `jellyfin-sdk-swift` SDK
2. ~~**Navigation architecture**: Coordinator pattern or SwiftUI native?~~ → Resolved: SwiftUI-native `.sidebarAdaptable` `TabView` with a dynamic tab per library; `RootView` owns one value-based `NavigationPath` per tab and registers `MediaItem`/`CastMember` destinations at each root
3. ~~**State management**: Observable macros vs manual publishers?~~ → Resolved: `@Observable` macro (`AppSession`, `ServerConnectionViewModel`, `PlaybackViewModel`, `ThemeManager`)
4. ~~**Video player**: stick with AVPlayer or add VLCKit for broader codec support?~~ → Resolved 2026-11-27 (#60): AVPlayer stays the default; AetherEngine is adopted as an experimental, opt-in engine. See the decision log.
5. ~~**Persistence**: when to adopt SwiftData, and what to cache first (metadata vs. user state)?~~ → Resolved 2026-07-30 (#24): both, behind one write-through decorator. See Persistence Strategy above.
6. **Accessibility**: what is the release bar? VoiceOver labels are sparse (5 explicit modifiers across Features + DesignSystem) and typography is fixed-size by design. Fixed type is defensible for a 10-foot tvOS UI; it is a weaker argument on visionOS.
7. **Orchestration size**: `PlaybackViewModel` (~1,650 lines) and `JellyfinClient` (~1,530) own a lot. Decomposition is deferred rather than rejected — the playback path is device-verified and the automated suites cannot see the behavior a refactor would risk.

---

## Decision Log

| Date | Decision | Rationale |
|------|----------|-----------|
| 2025-01-06 | Multi-platform from start | UI paradigms overlap significantly between tvOS/visionOS |
| 2025-01-06 | Modular architecture via SPM | Clear boundaries, reusable design system |
| 2025-01-06 | SwiftData for persistence | Modern, type-safe, integrates well with SwiftUI |
| 2025-01-06 | Design system as first-class module | Core differentiator of the app |
| 2025-01-07 | Min deployment tvOS/visionOS 26.0 | Target latest features, smaller user base acceptable for v1 — *superseded 2026-07-25 for visionOS, see below* |
| 2025-01-07 | Start with established video player libs | Don't reinvent playback; focus on UI/UX differentiation |
| 2025-01-07 | Runtime theme switching | User control is core to customization philosophy |
| 2025-01-08 | Adopt jellyfin-sdk-swift with wrapper | Official SDK provides API coverage; wrapper pattern gives clean app-facing types |
| 2025-01 | SwiftUI-native navigation (`.sidebarAdaptable` `TabView` + per-tab `NavigationPath`) | Avoid coordinator overhead for a small, tab-based app |
| 2025-01 | `@Observable` for all view models and session state | Modern Observation framework integrates cleanly with SwiftUI |
| 2025-01 | AVPlayer + HLS transcode for playback | Native, no third-party player dependency; server handles transcoding |
| 2025-01 | Keychain-only persistence for now | Ship the core loop first; defer SwiftData metadata caching — *superseded 2026-07-30, see below* |
| 2025-01 | Single shared app target for tvOS + visionOS | Maximize shared SwiftUI; add platform-specific code via `#if os(...)` as needed |
| 2026-07-25 | Min deployment visionOS **26.2** (tvOS stays 26.0) | `XROS_DEPLOYMENT_TARGET = 26.2` has been in the pbxproj since the initial commit, arriving as an Xcode default at project creation rather than as a choice anyone made, while every document and manifest said 26.0. Ratified at 26.2 rather than lowered: no shipping code uses a 26.1/26.2-only API, so this is not a technical requirement — it is a deliberate call that Vision Pro is a secondary platform with no spatial-specific work built yet, and that carrying a floor nobody has validated at 26.0 is not worth the compatibility surface. **This narrows the installable base: visionOS 26.0 and 26.1 devices are excluded.** Revisit if visionOS becomes a primary target. Manifests express it as `.visionOS("26.2")` — the string form — because `SupportedPlatform.VisionOSVersion` only offers major-version granularity (`.v26`). |
| 2026-07-25 | **MIT license**, not Apache 2.0 | The repo asserted Apache 2.0 in four documents while carrying no `LICENSE` file at all, which meant the work was under exclusive copyright regardless of what the README said. Resolved toward MIT rather than the Apache the docs named. The goals are wide reuse — the packages are intended for SPM once they mature — with attribution as the only ask, and that ask is loosely held. MIT delivers exactly that in twenty lines. Apache 2.0's additions are an explicit patent grant, §4(b) change notices, and `NOTICE` propagation: real features, but they impose obligations on forkers in exchange for protections a solo project with no patent portfolio does not need. MIT also dominates the Swift ecosystem (including two of this project's own dependencies), so it is the lowest-friction choice for downstream adoption. Noted for the record: no permissive license compels *visible* credit — both MIT and Apache only require the notice ship with the source, so a fork may rebrand freely. Visible attribution is a README request, not a license term. |
| 2026-07-25 | No per-file license headers | Apache projects conventionally carry them; MIT projects conventionally do not. Skipped deliberately rather than by omission — a header on all 150 Swift files is a large permanent diff and a standing chore for every new file, buying nothing MIT's root `LICENSE` does not already establish. Third-party terms live in `THIRD-PARTY-NOTICES.md`; the one file-level obligation this repo actually carries is OFL 1.1's requirement that the license travel with the bundled Atkinson fonts, satisfied by `Resources/Fonts/OFL.txt`. |
| 2026-07-30 | **Binary dependencies live in their own `Packages/` sibling. `JellyfinKit` and `Features` may never declare a `binaryTarget`.** | SwiftPM fetches `binaryTarget` artifacts at resolve time, before it knows which products will be built, so an "optional product" inside `Features` cannot spare a consumer the download. Verified 2026-07-30. See [Binary dependency policy](#binary-dependency-policy). |
| 2026-07-30 | License bar: permissive **plus LGPL with static linking permitted**. GPL and FFmpeg `--enable-nonfree` are excluded outright. | A permissive-only bar was considered and rejected as *stricter than the tree already is* — `jellyfin-sdk-swift` is MPL 2.0, a file-level copyleft this repo already reasons about correctly in `THIRD-PARTY-NOTICES.md`. Permissive-only would also exclude fribidi (LGPL-2.1+), which in practice excludes libass, deciding #177 by side effect rather than on merit. The usual reason projects refuse static LGPL is §6(a): you must supply whatever a user needs to relink the app against a modified library, which for a closed-source app means publishing object files. **Jelly Shark is MIT and public, so that obligation is already discharged by the repository existing** — anyone can clone, swap the library and rebuild. Static linking is therefore legally cheaper here than for almost any other App Store app, and avoids the launch-time cost of embedded dynamic frameworks on tvOS. Residual risk is not Apple's review but the historical VLC-on-the-App-Store dispute, where a *copyright holder* argued Apple's usage rules impose restrictions LGPL forbids; VideoLAN relicensed the core to LGPL to end exactly that, and Swiftfin ships VLCKit on the App Store today. GPL is excluded because it would relicense the whole application; `--enable-nonfree` FFmpeg builds are excluded because they are not redistributable at all. **Per-candidate terms are verified against the source at the pinned version, never assumed from convention** — the claims to check are libass (ISC), harfbuzz (Old MIT), freetype (dual FTL/GPLv2 — elect FTL, which adds a documentation-credit obligation), fribidi (LGPL-2.1+), FFmpeg (LGPL-2.1+ only while `--enable-gpl` stays off). |
| 2026-07-30 | Binaries arrive as `.binaryTarget(url:checksum:)`. In-repo builds are permitted only where the configure flags *are* the license claim. An `.xcframework` is never committed to git. | A checksummed upstream artifact is reproducible, pinned in the manifest, verified by CI for free, and leaves nothing in git history. The exception exists because for FFmpeg the license is a build-time property: a demux/mux-only configuration with `--disable-gpl` is LGPL, and an off-the-shelf artifact built by someone else may not be. Where that is the case, the build script lives in-repo, the artifact is published to this project's own Releases, and **the configure flags are recorded in `THIRD-PARTY-NOTICES.md`, because they are what makes the license claim true**. #60 already flagged hand-built binaries as a standing maintenance burden, so this stays the exception rather than the default. Committing an xcframework is refused in all cases: tens of MB in history forever, no provenance trail, and it is the only one of the three that cannot be undone. |
| 2026-07-30 | Soft ceiling of **15 MB added arm64 binary weight**; exceeding it requires an exception logged here. | Turns #176's prose contrast — "a few MB" for a demux-only FFmpeg versus "tens of MB" for MPVKit's full stack — into a check rather than an argument. tvOS's 4 GB bundle cap is not the binding constraint; install time and the premium-client positioning are. The line is drawn where it admits a demux-only FFmpeg (~3–6 MB) and the libass stack (~2–4 MB) while excluding VLCKit and MPVKit. **This does not pre-decide #60.** An alternate playback engine is explicitly exception-eligible: the spike is expected to argue its weight against what it buys, and if adopted, the exception is recorded as a row here rather than treated as a policy violation. A ceiling set low enough to reject #60 silently would defeat the purpose of running the spike. |
| 2026-07-30 | A binary may **feed** AVFoundation freely; a binary that **replaces** its decode/render/output path requires an exception on capability grounds, independent of size. | The size ceiling above is a proxy for this rule, and proxies drift. VLCKit and MPVKit are large *because* they carry a render path, so today the two rules catch the same cases — but a lean alternate engine would clear the ceiling on a technicality while still costing the thing the app exists to deliver. On tvOS, **Dolby Vision output and object audio are reachable only through AVFoundation**: DV metadata reaches the display only from an AVPlayer-fed asset — the same stream decoded via VideoToolbox and drawn into a Metal layer does not carry it — and Atmos survives only as an encoded bitstream handed to the system audio path, so an engine that decodes to PCM has already lost it. (Frame-rate and dynamic-range matching are *not* exclusive: `AVDisplayManager.preferredDisplayCriteria` is public, so any engine can do Match Content. Worth stating, because it is the piece usually assumed exclusive.) The same asymmetry covers the compatibility half of the product goal: an Apple TV 4K feeding an SDR 1080p panel gets HDR→SDR tone mapping from the system for free, and a replacement engine must rebuild it — which is what libplacebo and MoltenVK *are*, and where MPVKit's tens of MB actually go. So binaries that **feed** the path are additive and bounded only by the license, sourcing and size rules above: demux (#176), remux, subtitle rasterization (#177). Both of those also *reduce* server-side work, which serves the weak/unaccelerated-server case as a side effect. A **replacement** engine (#60) is subtractive by construction and must state explicitly what it forfeits. This does not close #60 — it reframes it from "should we switch engines" to "is long-tail codec coverage worth carrying a second, capability-degraded output path", which is both more answerable and likely to land on a per-format fallback with AVPlayer keeping everything it can handle. |
| 2026-07-30 | Attribution has two surfaces: `THIRD-PARTY-NOTICES.md` stays hand-written; a structured list feeds the in-app credits. | Mechanical generation was considered and rejected for the notices file. Its value is precisely the part no generator produces — prose reasoning about why MPL 2.0 §3.3 does not reach this app's files, or which FFmpeg configure flags keep a build LGPL. At five entries, hand-maintenance is not the cost. The in-app surface has the opposite requirement: #29's About destination is scoped as a themed credits roll, which wants uniform structured rows (name, copyright, license, URL) at a steady cadence. So a small structured list feeds that, and the two coexist. Adding a binary dependency therefore has exactly two defined touch points. File-level obligations are satisfied the way OFL 1.1 already is for the Atkinson fonts — the license text ships *beside the binary it covers*, not merely referenced from the notices file, which is what FTL and LGPL both require. |
| 2026-07-30 | **SwiftData cache adopted (#24), scoped per user-on-server, with no migrations and every failure degrading to a miss.** Supersedes the 2025-01 "Keychain-only for now" row. | Three sub-decisions worth recording, because each had a plausible alternative. **(1) Scope is a privacy boundary, not a cache key.** Rows are keyed by normalized-server + user id, so sign-out purges exactly one scope and two profiles (#192) can never read each other's rows. Normalizing the URL (host case, default ports, trailing slash) prevents cosmetic address variants from fragmenting one user's cache into several. The alternative — a flat cache with a user column filtered at read time — makes correct purging a property of every call site instead of the storage layer. **(2) No migrations, ever.** `schemaVersion` covers `@Model` shapes, Codable payload encodings *and* key formats; any mismatch wipes the store. Migration machinery would be preserving data the server hands back for free, and a partial migration is a class of bug the wipe cannot have. The store lives under `Caches/` for the same reason: tvOS may evict it and that is semantically fine. **(3) Writes go through `CachingJellyfinClient`, a write-through decorator, not through view models.** One choke point means the "what is cached" list is a file you can read rather than a survey of a dozen call sites — and it is what keeps playback URLs, transcoding decisions and auth tokens out of the cache, which CLAUDE.md forbids. **Known cost, accepted:** every failure path degrades to a cache miss with no logging, so a persistently broken store disables caching silently. Correct user-facing posture, poor diagnostics. |
| 2026-08-02 | **#176's Matroska demuxer is written in Swift, in-repo. No `binaryTarget`, so the binary-dependency policy above does not engage and #199 is not a prerequisite for it.** | The 2026-07-30 rows settled *how* a binary dependency would be structured; this settles that #176 does not need one. Spiked against real sources before choosing (`docs/spikes/176-mkv-demux/`, deleted when the real demuxer lands): a read-only EBML/Matroska parser covering VINT primitives, SeekHead, Info, Tracks, Cues, Clusters, SimpleBlock and BlockGroup is **~380 lines of dependency-free Swift**, and the muxing half already exists in-repo as `TrickplayIFrameMuxer`. Three measurements made the choice rather than taste. **(1) `CodecPrivate` for `V_MPEGH/ISO/HEVC` *is* the `hvcC` payload** — byte-identical to what an fMP4 `hvc1` sample entry needs, so the sample-entry tag Jellyfin's progressive path gets wrong (`hev1`, see docs/PLAYBACK_MATRIX.md) is a copy, not a synthesis. **(2) Matroska stores HEVC as length-prefixed NALUs, not Annex B**, verified on two real sources — so video remux is a byte copy with no bitstream conversion, no decode and no re-encode. **(3) The `dvcC` ffmpeg refuses to write** (`Not writing 'dvcC'/'dvvC' box. Requires -strict unofficial.`) **arrives in the file** as a 24-byte `DOVIDecoderConfigurationRecord` under a `BlockAdditionMapping`. Validated over HTTP `Range` against both extremes of a real library — a 25 GB / 6-track DV profile 8.1 source and a 65 GB / 37-track profile 7 one — indexing each in **five requests and under 4 MB**, with cue offsets landing exactly on Cluster elements at 12.9 GB and 29 GB depth. This is the same `static=true` endpoint verified to serve `206` + `Content-Range`. Choosing Swift removes an M-sized blocker (#199), the LGPL configure-flag obligation, the `THIRD-PARTY-NOTICES.md` touch point, and the 15 MB weight question from #176's critical path, and puts the demuxer in `make test-host`'s ~5s tier because it is pure logic. Cost is ~800–1200 lines once lacing (all three modes occur in the wild — `none`, `fixed` *and* `EBML`), per-track keyframe determination (subtitles arrive as `BlockGroup` and must not be counted as video keyframes), and a refusal path for `Cues`-less files are added. **The policy above is unchanged and still governs #177 (libass) and #60 (VLCKit/mpv)** — this row narrows what it applies to, it does not amend it. |
| 2026-11-12 | **Live TV plays through its own small player (`LivePlaybackViewModel` + `LivePlaybackView`), not a branch in `PlaybackViewModel`.** Experimental, tvOS only. | A live stream has no resume position, duration, chapters, track rebuilds or next episode, which is most of what `PlaybackViewModel` manages; sharing it would put a live branch in every one of those paths. Both players still use `AVPlayerViewController` and the same metadata factory, so the transport bar reads alike. Accepted cost: two places know how to report playback. Revisit when the library player is refactored into modules, which is planned separately. Evidence and the rejected alternatives: `docs/spikes/live-tv.md`. |
| 2026-11-13 | **The visionOS window is locked to 16:9 and scales uniformly only, opening at 1920×1080 points (#142).** Matches Apple's TV app. | Artwork grids reflow by width, shelves are horizontal, the detail hero is a wide composition and playback is 16:9 or wider, so freeform resizing makes every screen survive every shape. Locking the ratio leaves one shape to design and verify. SwiftUI has no uniform mode: `WindowResizability` offers only `.automatic`, `.contentSize` and `.contentMinSize` (checked in the visionOS 27 SDK interface). So `uniformWindowResizing()` asks the UIKit scene for `UIWindowScene.GeometryPreferences.Vision(resizingRestrictions: .uniform)`, available since visionOS 1.0, and `defaultSize` sets the opening size. On the Vision Pro simulator the window opened at 1920×1080 from a fresh install, and again after a session that left it at 1600×1200 (verified 2026-11-13). On a Vision Pro the window opened at 1920×1080, scaled uniformly at 16:9, and came back 16:9 after resize, quit and relaunch (verified 2026-11-17). The system's own minimum was too small for the library grid and Home shelves, so the same request sets a 1280×720 minimum; a restored window is corrected to no less than that. Accepted cost: the viewer can't pick a shape. The maximum size is the system's. tvOS has no windows and is unaffected. |
| 2026-11-27 | **AetherEngine is adopted as an experimental, opt-in playback engine (#60). AVFoundation stays the default, and nothing changes for a viewer who does not switch it on.** | #60 was written for VLCKit and mpv; the spike trialled AetherEngine instead, because it keeps `AVPlayer` and AVKit on its main route. Device-verified on Apple TV and Vision Pro (`docs/spikes/60.md`, E1 to E22): MKV direct play with no server remux, a mid-file resume in about a second where `main` never starts (#387), Atmos confirmed at the receiver, app memory no higher than the default engine, and subtitles through AVKit's own menu. Opt-in, not a replacement, because no display was seen applying Dolby Vision, one MKV shape shows no subtitles, and the spike's adapter is prior art, not merge material. It ships under `docs/experimental/` rules. |
| 2026-11-27 | **Two exceptions to the binary dependency policy, for AetherEngine only: it may exceed the 15 MB ceiling, and it may replace AVFoundation's demux path.** They take effect when the dependency lands, in its own `Packages/` sibling. | Measured at about 23 MB added on arm64 tvOS, stripped (E2, E4). Granted on capability grounds, as the 2026-07-30 rule requires: the engine does what a feed-only binary cannot, and still hands a standard `AVPlayer` to AVKit on its native route. The licence bar is met: LGPL-3.0 with an App Store exception, FFmpeg as LGPL dynamic frameworks. The placement rule is not waived, so #199 is now a prerequisite with a consumer waiting. |
| 2026-11-27 | **The `PlayerEngine` seam is public and stays in `Features` (#199). An engine from another package registers through `PlayerEngineRegistry`; AVFoundation stays the default.** | The binary dependency policy already points packages at `Features`, so a separate `PlaybackKit` would add a module without removing a dependency. The hosting contract covers both routes the #60 spike needed: an engine ending in an `AVPlayer`, and one that draws its own frames. The subtitle write side is inert unless an engine opts in, so the default engine behaves as before. See § The published playback seam. |
| 2026-12-15 | **A registered engine that cannot start a title hands the session to the default engine (#389). After the first frame a failure stands.** | The app already has a path that plays anything the server can transcode, so an engine's refusal should cost a restart, not an error screen. The hand-off stops at the first frame because swapping the `AVPlayer` under a mounted player view is the unmount visionOS cannot recover from (#183), and Try Again is on the screen by then. It lasts until the player closes for the same reason. See § The published playback seam. |

---

## Binary dependency policy

Settled 2026-07-30, ahead of the three issues that would each drag a binary in: #176
(FFmpeg), #177 (libass), #60 (VLCKit/mpv). There are zero `binaryTarget` declarations
today — this is cheap to hold now and expensive to retrofit.

**The rule:** a binary dependency gets its own package under `Packages/`. `JellyfinKit`
and `Features` may never declare a `binaryTarget`.

### Why not an optional product inside `Features`

#177 proposed a second `.library` that the app opts into and other clients decline. That
works at link time but not at resolve time: SwiftPM reads the whole manifest and fetches
`binaryTarget` `url:` artifacts before it knows which products will be built. Whether it
prunes artifacts belonging to unselected products has varied across SwiftPM releases, so a
manifest cannot assert it.

The consequence is concrete. A client wanting nothing to do with libass would still pay the
download on every clean checkout, and could not tell from reading the manifest that it
would. Package-level separation is the only isolation SPM guarantees — a consumer who never
writes `.package(path: "../PlaybackASS")` never resolves it — and it keeps
`grep binaryTarget Packages/*/Package.swift` an authoritative answer to "what am I
obligated to?"

### Two reasons specific to this repo

1. **It would break the 5-second test tier.** `JellyfinKit` declares `.macOS(.v13)` so its
   Keychain/session suites run host-side under `make test-host`. An xcframework with no
   macOS slice kills that tier outright.
2. **It would tax an unrelated suite.** A binary inside `Features` makes an artifact
   download a precondition of the `FeaturesTests` simulator run, which has nothing to do
   with playback.

### Dependency direction

`Features` declares the protocol (`SubtitleRenderer`, `RemuxEngine`, …). The binary-backed
package depends on `Features` and conforms to it. The app target is the only place the two
meet.

Precedent for the shape: `DesignSystem` already bundles git-ignored Fontshare `.ttf` files
and degrades honestly to the system font when they are absent.

### Verification

Measured, not assumed. A throwaway package built outside the repo — its own manifest, a
two-slice (`tvos-arm64`, `tvos-arm64-simulator`) `binaryTarget` xcframework,
`.package(path:)` on `Features`, and a target calling into both — built clean for
`generic/platform=tvOS` with zero errors under Xcode 26.6 (AppleTVOS26.5, matching CI) and
Xcode 27 beta (AppleTVOS27.0). The scaffold was deleted rather than committed; the value
was the measurement.

### The published playback seam (#199)

An engine in its own package conforms to `PlayerEngine` and registers with
`PlayerEngineRegistry`. The seam stays in `Features`, following the dependency direction
above; no `PlaybackKit` package was split out.

| Public in `Features` | What it is for |
|---|---|
| `PlayerEngine` | Transport, state, media selection, metadata and Up Next. The obligations a signature cannot show (timing, rebuilds, the #91 rule) are in its doc comments |
| `PlayerEngineHosting`, `PlayerRenderRoute` | How the container mounts the engine: an `AVPlayer` in the app's `AVPlayerViewController`, or a view controller the engine supplies. Mount and dismantle hooks let an engine add views to the player |
| `PlayerEngineRegistry` | A factory the app target sets at launch. Returning nil, or setting none, keeps `AVFoundationPlayerEngine` |
| `PlayerEngineEvent`, `PlayerSessionMetadata`, `UpNextProposal`, `DeliveryProgress`, `PlaybackTransportStatus`, `AudibleOption`, `LegibleOption`, `SystemSubtitlePick`, `InPlaceSubtitle` | The values the protocol passes, each with a public initialiser where an engine builds one. `PlayerSessionMetadata` also gives its AVKit form, for an engine whose player item carries none of Jellyfin's data |

A registered engine never plays alone. The registry wraps it in `FallbackPlayerEngine`
(internal), which answers as that engine until the session layer calls
`handOffToDefaultEngine()`, and as `AVFoundationPlayerEngine` after. The session layer
calls it once, when the engine refuses a title or fails before its first frame, and
builds the stream again against the default engine's capabilities.

`AVFoundationPlayerEngine` stays `internal`. `PlaybackCapabilities` was already public in
`JellyfinKit`.

The registry is a static, not an environment value, because `PlaybackContainerView.init`
builds the engine and its view model before any environment can be read.

Verified 2026-11-27 under Xcode 27.2 (AppleTVOS 27.2): a scratch package outside the repo,
with `.package(path:)` on `Features`, conformed once per route, registered a factory, and
built clean for `generic/platform=tvOS` and `generic/platform=visionOS`. As with the
policy's own check, the scaffold was not committed.
