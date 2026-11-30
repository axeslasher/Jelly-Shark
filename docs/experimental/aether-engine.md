# Experimental: AetherEngine playback

Turn it on in Settings, under Playback, with **Experimental Playback Engine**. Titles
then play through AetherEngine instead of AVFoundation. It direct plays files the
default engine needs the server to remux, MKV first among them.

**Status**: experimental, off by default, Apple TV and Vision Pro.
**Applies**: from the next title played. A title already playing keeps its engine.
**Engine**: AetherEngine 7.78.0, pinned exactly in `Packages/AetherEnginePlayback`.
**Why it is opt-in**: the [ARCHITECTURE.md](../ARCHITECTURE.md#decision-log) decision
log, 2026-11-27.

## What it does

| Where | What |
| --- | --- |
| Direct play | MKV, MP4, MOV, WebM, TS and AVI, with AAC, AC-3, E-AC-3, FLAC, ALAC, DTS, TrueHD, Opus, MP3 and Vorbis audio. TrueHD has never been played on this engine. |
| Video codecs | HEVC, H.264 and AV1, the codecs the engine plays through AVPlayer, each only where this device has a hardware decoder for it. H.264 keeps the default engine's rule: 8-bit, mainstream profiles. The server transcodes everything else, as it does today. |
| Resume | Starts at the resume point as part of the load, so a mid-file resume does not stall. |
| Audio switch | A reload inside the engine. On Apple TV the last picture is held across it. |
| Up Next | The same pre-roll card as the default engine, on Apple TV. |
| Subtitles, Apple TV | AVKit draws text tracks from the engine's renditions. The app draws image tracks, and text tracks AVKit's menu does not list, in plain outlined text. |
| Subtitles, Vision Pro | A pick in AVKit's menu is handed back to AVKit to draw. |

## What has been checked

| Claim | Venue |
| --- | --- |
| Builds for tvOS and visionOS, device and simulator. | `xcodebuild`, 2026-11-30 |
| With the switch off, the Features suite passes. | Simulator suite, 2026-11-30 |
| The switch is in Settings, off by default and focusable, and turning it on picks this engine for the next title. | Simulator check and app log, 2026-11-30 |
| With the switch off, a title plays on the default engine, with no engine log lines. | Simulator check and app log, 2026-11-30 |
| The playback rows above, behind the same adapter shape. | Device, in the #60 spike (`docs/spikes/60.md`, E1 to E22), on an older engine |
| The playback rows above, on this branch and 7.78.0. | Not yet: device check pending (#389) |

## Known limits

**Will bite a real user**

1. **One MKV shape shows no subtitles.** A file whose text tracks the engine cannot read,
   such as one with 32 SubRip tracks, shows nothing. The server-extracted fallback is
   #391.
2. **The session's subtitle index goes stale on Vision Pro**, so the server's view of the
   session and the next launch's default can be wrong (#392).
3. **The engine's host contract is incomplete (#393).** Dolby Vision on a television is
   unverified, as the tvOS display flags are not set from the real display. Engine
   errors reach the error screen as plain text. Picture in Picture is untried.
4. **Turning subtitles off can latch AVKit's subtitles off (#91).** The engine clears
   AVKit's subtitle selection on some Off paths. The latch did not trip in the spike
   (E22, tvOS 27.2.1, an older engine), but if it does, subtitles stay off until the
   app is relaunched, even after switching the engine off.
5. **Interlaced H.264 fails onto the error screen.** The engine decodes it in software,
   which this app does not support, and the server profile has no interlace rule to keep
   it on the server. Any other title that reaches the software route fails the same way.

**Rough edges**

1. App-drawn text subtitles are plain outlined lines, not AVKit's caption style (#390).
2. "Off" in AVKit's menu is read with a short timing rule, and each menu pick may be
   reported twice (#390).
3. Vision Pro: image subtitles show only as recognised text, and an audio switch may
   show one flash (#392).
4. A file with in-band CEA-608 captions gets an extra subtitle entry, so the app cannot
   map AVKit's menu. AVKit's menu still lists the tracks, but picks there do nothing; the
   app's menu lists them all and works.
5. Simulator builds are arm64 only, as the engine's binaries are. An Intel Mac cannot run
   the simulator build.

## Graduating

The engine can become the default when the first list above is closed or consciously
accepted, the device rows above are checked on this branch, and a long session has been
measured for memory. Each follow-up issue (#390 to #393) updates this page as it lands.

The experiments behind every spike claim, with raw output, are in
[spikes/60.md](../spikes/60.md).
