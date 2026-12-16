# Experimental: AetherEngine playback

Turn it on in Settings, under Playback, with **Experimental Playback Engine**. Titles
then play through AetherEngine instead of AVFoundation. It direct plays files the
default engine needs the server to remux, MKV first among them.

**Status**: experimental, off by default, Apple TV and Vision Pro. Live TV always uses
the default engine.
**Applies**: from the next title played. A title already playing keeps its engine.
**Engine**: AetherEngine 7.78.0, pinned exactly in `Packages/AetherEnginePlayback`.
**Why it is opt-in**: the [ARCHITECTURE.md](../ARCHITECTURE.md#decision-log) decision
log, 2026-11-27.

## What it does

| Where | What |
| --- | --- |
| Direct play | MKV, MP4, MOV, WebM, TS and AVI, with AAC, AC-3, E-AC-3, FLAC, ALAC, DTS, TrueHD, Opus, MP3 and Vorbis audio. TrueHD has never been played on this engine. |
| Video codecs | HEVC, H.264 and AV1, the codecs the engine plays through AVPlayer, each only where this device has a hardware decoder for it. H.264 keeps the default engine's rule: 8-bit, mainstream profiles. The server transcodes everything else, as it does today. |
| A title it cannot start | Handed to the default engine. If the engine refuses a title or fails before the first frame, the session starts over on AVFoundation and the server handles it. The hand-off lasts until the player closes. |
| Resume | Starts at the resume point as part of the load, so a mid-file resume does not stall. |
| Audio switch | A reload inside the engine. On Apple TV the last picture is held across it. |
| Up Next | The same pre-roll card as the default engine, on Apple TV. |
| Info and chapters | The title, description, artwork and chapter list from Jellyfin, in the player's own panels. |
| Subtitles, Apple TV | AVKit draws the text tracks its menu lists. The app draws the rest in the viewer's system caption style: image tracks, text tracks the menu does not list, and sidecar text files. |
| Subtitles the engine finds no cues for | Drawn by the app from the server's own extraction of the track. Apple TV only. |
| Subtitles, Vision Pro | AVKit draws a pick from its own menu, and the session's subtitle index follows it. A pick from the app's tab goes to the server, as on the default engine. |
| Errors | The error screen shows the app's wording for the engine's failure kind. The engine's own message goes to the log as private, because it can quote the stream URL. |
| Display, Apple TV | The engine is told whether Match Content is on, and that the panel is in HDR when matching is off on an HDR panel. |
| Picture in Picture | Off on this engine. |

## What has been checked

| Claim | Venue |
| --- | --- |
| Builds for tvOS and visionOS, simulator. | `make build`, `make build-visionos`, 2026-12-15 |
| The engine package's 52 tests pass: declaration, AVKit menu mapping, failure wording, display state, caption text and layout. | `make test-only ONLY=AetherEnginePlaybackTests`, 2026-12-15 |
| The session layer's hand-off, sidecar and menu-pick rules pass their tests. | `make test-only ONLY=FeaturesTests`, 2026-12-15 |
| A title the engine refuses is handed to the default engine and plays. | Simulator check and app log, 2026-12-15 |
| With the switch on, a title plays, with its title and description in the info panel. | Simulator check and app log, 2026-12-15 |
| With the switch off, a title plays on the default engine, with no engine log lines. | Simulator check and app log, 2026-12-15 |
| The server delivers an embedded text track as a file, with the token in a header only. | `curl` against Jellyfin 10.11.11, 2026-12-15 |
| Direct play, resume, audio switch, Up Next and AVKit-drawn subtitles, behind the same adapter shape. | Device, in the #60 spike (`docs/spikes/60.md`, E1 to E22), on an older engine |
| Everything in "What it does" that needs a hardware decoder, on this branch and 7.78.0. | Not yet: device check pending |
| App-drawn text looks like AVKit-drawn text on a television. | Not yet: device check pending |
| A Dolby Vision title switches a Dolby Vision television. | Not yet: untested on any build |

The simulator has no hardware decoders. A direct-played file lands on the engine's
software route there, which this app does not host, so direct play and everything that
depends on it can only be checked on a device.

## Known limits

**Will bite a real user**

1. **Turning subtitles off can latch AVKit's subtitles off (#91).** The engine clears
   AVKit's subtitle selection on some Off paths. The latch did not trip in the spike
   (E22, tvOS 27.2.1, an older engine), but if it does, subtitles stay off until the
   app is relaunched, even after switching the engine off.
2. **Vision Pro draws only what AVKit's menu lists.** Nothing may be added to AVKit's
   player there (#309), so there is no app-drawn layer. A sidecar text file is not
   offered, and a track the engine finds no cues for shows nothing. Image subtitles
   picked in AVKit's menu show as recognised text; picked from the app's tab they are
   burned in by the server, which costs the session direct play.
3. **No Picture in Picture.** The app's subtitle layer does not follow the picture
   there, and the engine's own route for it has never been run.
4. **Subtitles start off on a direct-played title.** The server's subtitle mode and the
   file's default and forced flags are not applied until the viewer picks a track. Read
   from the code, not run.

**Rough edges**

1. A refused title may start twice. When the engine refuses after the start report has
   gone out, the server sees that start, then the one that plays.
2. "Off" in AVKit's menu is read from the engine's selection state, then held for 0.4 s
   before it counts.
3. Vision Pro: an audio switch may show one flash, as no held picture can be bound.
4. A file with in-band CEA-608 captions gets an extra subtitle entry, so the app cannot
   map AVKit's menu. AVKit's menu still lists the tracks, but picks there do nothing; the
   app's menu lists them all and works.
5. Sidecar image subtitles (PGS or VobSub files beside the video) are not listed.
6. On a session the server transcodes, a text subtitle picked in AVKit's menu does not
   update the session's subtitle index. Read from the code, not run.
7. Simulator builds are arm64 only, as the engine's binaries are. An Intel Mac cannot run
   the simulator build.

## Graduating

The engine can become the default when the first list above is closed or consciously
accepted, the "not yet" rows above are checked on a device, and a long session has been
measured for memory.

The experiments behind every spike claim, with raw output, are in
[spikes/60.md](../spikes/60.md).
