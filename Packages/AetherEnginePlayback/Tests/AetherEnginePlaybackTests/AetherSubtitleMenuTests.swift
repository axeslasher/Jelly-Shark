@testable import AetherEnginePlayback
import Testing

/// How AVKit's subtitle menu is lined up with the file's tracks. A wrong
/// mapping shows a different track from the one the viewer picked.
@Suite("Aether subtitle menu")
struct AetherSubtitleMenuTests {
    @Test("Text renditions come first and image renditions after, each in file order")
    func textThenImage() {
        let positions = AetherSubtitleMenu.expectedPositions(
            embeddedCodecs: ["hdmv_pgs_subtitle", "subrip", "ass", "dvd_subtitle"],
            renditionCount: 2,
        )

        #expect(positions == [1, 2, 0, 3])
    }

    @Test("Text tracks past the engine's rendition count are left to the app's menu")
    func textBeyondRenditionCountIsLeftOut() {
        let positions = AetherSubtitleMenu.expectedPositions(
            embeddedCodecs: ["subrip", "subrip", "subrip"],
            renditionCount: 2,
        )

        #expect(positions == [0, 1])
    }

    @Test("A closed-caption track is in neither list")
    func closedCaptionsAreNotMapped() {
        let positions = AetherSubtitleMenu.expectedPositions(
            embeddedCodecs: ["eia_608", "subrip"],
            renditionCount: 1,
        )

        #expect(positions == [1])
    }

    @Test("No renditions and no image tracks maps nothing")
    func nothingToMap() {
        #expect(AetherSubtitleMenu.expectedPositions(embeddedCodecs: ["subrip"], renditionCount: 0).isEmpty)
        #expect(AetherSubtitleMenu.expectedPositions(embeddedCodecs: [], renditionCount: 3).isEmpty)
    }

    @Test("Image codecs are told from text codecs")
    func classifiesCodecs() {
        #expect(AetherSubtitleMenu.isBitmap("hdmv_pgs_subtitle"))
        #expect(AetherSubtitleMenu.isBitmap("dvd_subtitle"))
        #expect(AetherSubtitleMenu.isBitmap("dvb_subtitle"))
        #expect(!AetherSubtitleMenu.isBitmap("subrip"))
        #expect(!AetherSubtitleMenu.isBitmap("ass"))
        #expect(AetherSubtitleMenu.isClosedCaption("eia_608"))
        #expect(!AetherSubtitleMenu.isClosedCaption("webvtt"))
    }

    @Test("Two- and three-letter tags and regions name the same language")
    func comparesLanguagesByBase() {
        #expect(AetherSubtitleMenu.baseLanguage("en") == AetherSubtitleMenu.baseLanguage("eng"))
        #expect(AetherSubtitleMenu.baseLanguage("en-US") == AetherSubtitleMenu.baseLanguage("eng"))
        #expect(AetherSubtitleMenu.baseLanguage("fr") != AetherSubtitleMenu.baseLanguage("eng"))
        #expect(AetherSubtitleMenu.baseLanguage(nil) == nil)
        #expect(AetherSubtitleMenu.baseLanguage("") == nil)
    }

    @Test("A caption request is answered with the first menu entry in its language")
    func answersCaptionRequestByLanguage() {
        // Menu: text tracks at positions 1 (French) and 2 (English), then
        // the image track at position 0 (English)
        let position = AetherSubtitleMenu.menuPosition(
            forLanguage: "en",
            positions: [1, 2, 0],
            languages: ["eng", "fre", "eng"],
        )

        #expect(position == 1)
    }

    @Test("A caption request in a language no track has is not answered")
    func leavesUnknownLanguageUnanswered() {
        let position = AetherSubtitleMenu.menuPosition(
            forLanguage: "de",
            positions: [0, 1],
            languages: ["eng", nil],
        )

        #expect(position == nil)
    }
}
