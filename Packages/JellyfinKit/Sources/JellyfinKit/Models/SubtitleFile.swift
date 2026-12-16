import Foundation

/// A text subtitle stream as the server delivers it on its own: a sidecar
/// file, or the server's extraction of a text track embedded in the video.
///
/// For a player that draws subtitles itself and so needs the cues as a file
/// (#391). The access token travels in `headers`, never in `url`, so a log
/// line that prints the URL cannot leak it.
public struct SubtitleFile: Sendable, Equatable {
    public let url: URL

    /// Request headers that authenticate the fetch.
    public let headers: [String: String]

    /// The format `url` answers in, as a file extension ("srt").
    public let format: String

    public init(url: URL, headers: [String: String], format: String) {
        self.url = url
        self.headers = headers
        self.format = format
    }
}
