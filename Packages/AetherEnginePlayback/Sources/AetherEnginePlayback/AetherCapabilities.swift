import CoreMedia
import Features
import JellyfinKit
import VideoToolbox

/// What the experimental engine tells the server it plays: the default
/// engine's declaration, widened to what this engine demuxes itself, so the
/// server answers direct play for sources AVFoundation would need remuxed.
enum AetherCapabilities {
    /// The codecs the engine plays on its AVPlayer route (HEVC, H.264,
    /// hardware AV1; its docs/formats.md).
    static let videoCodecs: [(name: String, type: CMVideoCodecType)] = [
        ("hevc", kCMVideoCodecType_HEVC),
        ("h264", kCMVideoCodecType_H264),
        ("av1", kCMVideoCodecType_AV1),
    ]

    /// The subtitle formats the engine decodes from the file.
    static let embeddedSubtitleFormats = [
        "pgssub", "dvdsub", "dvbsub", "subrip", "srt", "ass", "ssa", "vtt", "webvtt", "mov_text",
    ]

    /// The declaration for this device.
    static let current = declaration(
        hardwareDecodes: { VTIsHardwareDecodeSupported($0) },
        drawsSubtitlesInApp: drawsSubtitlesInApp,
    )

    /// The overlay that draws the engine's cues exists on tvOS only. On
    /// visionOS nothing may be added to AVKit's player (#309), so AVKit
    /// draws what its own menu lists and the server handles the rest.
    static var drawsSubtitlesInApp: Bool {
        #if os(tvOS)
            true
        #else
            false
        #endif
    }

    /// - Parameters:
    ///   - hardwareDecodes: whether this device decodes a codec in hardware
    ///   - drawsSubtitlesInApp: whether the app draws the engine's cues
    static func declaration(
        hardwareDecodes: (CMVideoCodecType) -> Bool,
        drawsSubtitlesInApp: Bool,
    ) -> PlaybackCapabilities {
        var capabilities = PlaybackCapabilities.avFoundationDefault
        // Each codec only where this device decodes it in hardware. Anything
        // else would take the engine's software route, which could not keep
        // real time on Apple TV (E15); undeclared, the server transcodes it
        // as it does today.
        let declared = videoCodecs.filter { hardwareDecodes($0.type) }.map(\.name)
        capabilities.directPlay = declared.isEmpty ? [] : [
            PlaybackCapabilities.DirectPlayRule(
                containers: ["mkv", "mp4", "m4v", "mov", "webm", "ts", "avi"],
                videoCodecs: declared,
                audioCodecs: ["aac", "ac3", "eac3", "flac", "alac", "dts", "truehd", "opus", "mp3", "vorbis"],
            ),
        ]
        // The default H.264 rule stays: 10-bit, 4:2:2 and 4:4:4 H.264 have no
        // hardware decoder, so the engine would decode them in software. No
        // HEVC sample-entry condition: the engine demuxes the file itself.
        // The HEVC range rule stays, widened, because a client that declares
        // none is treated as SDR-only and gets a tone-map.
        capabilities.videoCodecRules = capabilities.videoCodecRules.filter { $0.codec == "h264" } + [
            PlaybackCapabilities.VideoCodecRule(
                codec: "hevc",
                conditions: [
                    PlaybackCapabilities.VideoCodecCondition(
                        property: .videoRangeType,
                        comparison: .equalsAny,
                        value: "SDR|HDR10|HDR10Plus|HLG|DOVI|DOVIWithHDR10|DOVIWithHLG|DOVIWithSDR|DOVIWithEL|DOVIWithHDR10Plus|DOVIWithELHDR10Plus",
                        isRequired: false,
                    ),
                ],
            ),
        ]
        // Declared as embedded so a subtitle the server picks by default does
        // not cost the session direct play for a burn-in (E16). Only where
        // the app draws them: elsewhere the server still has to.
        if drawsSubtitlesInApp {
            capabilities.subtitles = embeddedSubtitleFormats
                .map { PlaybackCapabilities.SubtitleRule(format: $0, delivery: .embed) }
                + capabilities.subtitles
        }
        return capabilities
    }
}
