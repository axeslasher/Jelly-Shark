@testable import AetherEnginePlayback
import CoreMedia
import Features
import JellyfinKit
import Testing

/// What the experimental engine tells the server it plays. The rule the
/// declaration exists to keep: a source the engine would decode in software
/// is never declared, so the server keeps it.
@Suite("Aether capabilities")
struct AetherCapabilitiesTests {
    private func declaration(
        hardware: Set<CMVideoCodecType>,
        drawsSubtitlesInApp: Bool = true,
    ) -> PlaybackCapabilities {
        AetherCapabilities.declaration(
            hardwareDecodes: { hardware.contains($0) },
            drawsSubtitlesInApp: drawsSubtitlesInApp,
        )
    }

    @Test("Only codecs this device decodes in hardware are declared for direct play")
    func declaresHardwareCodecsOnly() {
        let capabilities = declaration(hardware: [kCMVideoCodecType_HEVC, kCMVideoCodecType_H264])

        #expect(capabilities.directPlay.count == 1)
        #expect(capabilities.directPlay.first?.videoCodecs == ["hevc", "h264"])
        #expect(capabilities.directPlay.first?.containers.contains("mkv") == true)
    }

    @Test("A device with a hardware AV1 decoder declares AV1 too")
    func declaresAV1WithHardware() {
        let capabilities = declaration(
            hardware: [kCMVideoCodecType_HEVC, kCMVideoCodecType_H264, kCMVideoCodecType_AV1],
        )

        #expect(capabilities.directPlay.first?.videoCodecs == ["hevc", "h264", "av1"])
    }

    @Test("With no hardware decoder nothing direct plays, so the server transcodes every source")
    func declaresNothingWithoutHardware() {
        #expect(declaration(hardware: []).directPlay.isEmpty)
    }

    @Test("The default engine's H.264 rule survives, keeping 10-bit H.264 on the server")
    func keepsTheDefaultH264Rule() {
        let defaults = PlaybackCapabilities.avFoundationDefault.videoCodecRules.filter { $0.codec == "h264" }
        let rules = declaration(hardware: [kCMVideoCodecType_H264]).videoCodecRules

        #expect(!defaults.isEmpty)
        #expect(rules.filter { $0.codec == "h264" } == defaults)
    }

    @Test("HEVC declares every range, Dolby Vision included, so the server does not tone-map")
    func declaresHEVCRanges() throws {
        let rules = declaration(hardware: [kCMVideoCodecType_HEVC]).videoCodecRules.filter { $0.codec == "hevc" }
        let condition = try #require(rules.first?.conditions.first)

        #expect(rules.count == 1)
        #expect(condition.property == .videoRangeType)
        #expect(condition.value.split(separator: "|").contains("DOVI"))
        #expect(condition.value.split(separator: "|").contains("HDR10"))
    }

    @Test("Embedded subtitles are declared only where the app draws them")
    func declaresEmbeddedSubtitlesOnlyWhenDrawn() {
        let drawn = declaration(hardware: [], drawsSubtitlesInApp: true).subtitles
        let notDrawn = declaration(hardware: [], drawsSubtitlesInApp: false).subtitles

        #expect(drawn.contains(PlaybackCapabilities.SubtitleRule(format: "pgssub", delivery: .embed)))
        #expect(drawn.contains(PlaybackCapabilities.SubtitleRule(format: "subrip", delivery: .embed)))
        // Where nothing draws them, the server still has to
        #expect(notDrawn == PlaybackCapabilities.avFoundationDefault.subtitles)
    }
}
