import Foundation

/// How AVKit's subtitle menu lines up with the file's embedded subtitle
/// tracks, when the engine serves them as renditions. Pure, so the mapping
/// is testable without a player.
enum AetherSubtitleMenu {
    static func isBitmap(_ codec: String) -> Bool {
        ["pgs", "dvd", "dvb", "xsub"].contains { codec.contains($0) }
    }

    static func isClosedCaption(_ codec: String) -> Bool {
        ["eia", "608", "708"].contains { codec.contains($0) }
    }

    /// For each entry the menu should hold, the embedded position it stands
    /// for. The engine lists its text renditions first and its image
    /// renditions after them, each in file order.
    ///
    /// - Parameters:
    ///   - embeddedCodecs: the codec of each embedded subtitle track, in
    ///     file order
    ///   - renditionCount: how many renditions the engine declared
    static func expectedPositions(embeddedCodecs: [String], renditionCount: Int) -> [Int] {
        let tracks = embeddedCodecs.enumerated()
        let text = tracks.filter { !isBitmap($0.element) && !isClosedCaption($0.element) }
        let image = tracks.filter { isBitmap($0.element) }
        return (text.prefix(renditionCount) + image).map(\.offset)
    }

    /// The first menu entry in `language`, for a caption request, which
    /// names a language and not a track.
    ///
    /// - Parameters:
    ///   - positions: the embedded position behind each menu entry
    ///   - languages: the language of each embedded track
    static func menuPosition(forLanguage language: String, positions: [Int], languages: [String?]) -> Int? {
        let wanted = baseLanguage(language)
        return positions.firstIndex { position in
            languages.indices.contains(position) && baseLanguage(languages[position]) == wanted
        }
    }

    /// A language tag reduced to its three-letter code, so "en", "en-US"
    /// and "eng" compare equal.
    static func baseLanguage(_ tag: String?) -> String? {
        guard let tag, !tag.isEmpty else { return nil }
        return Locale.Language(identifier: tag).languageCode?.identifier(.alpha3) ?? tag.lowercased()
    }
}
