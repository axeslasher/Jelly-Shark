import Foundation
@testable import JellyfinKit
import Testing

/// `hlsURL` now takes the range declaration and bitrate budget from the
/// engine's `PlaybackCapabilities` at every call (#85). The suite's calls
/// go through this convenience so each test states only what it varies;
/// the forwarded values are the AVFoundation fixture's.
private extension StreamURLBuilder {
    static func hlsURL(
        serverURL: URL,
        accessToken: String,
        deviceId: String,
        parameters: StreamParameters,
        subtitleMethod: SubtitleDeliveryMethod = .hls,
        assumeInterposer: Bool = true,
        sourceVideoCodec: String? = nil,
        maxStreamingBitrate: Int = PlaybackCapabilities.jellySharkAVFoundationFixture.maxStreamingBitrate,
        eTag: String? = nil,
    ) -> URL? {
        hlsURL(
            serverURL: serverURL,
            accessToken: accessToken,
            deviceId: deviceId,
            parameters: parameters,
            subtitleMethod: subtitleMethod,
            assumeInterposer: assumeInterposer,
            sourceVideoCodec: sourceVideoCodec,
            hevcRangeTypes: PlaybackCapabilities.jellySharkAVFoundationFixture.hevcRangeTypesParameter,
            maxStreamingBitrate: maxStreamingBitrate,
            eTag: eTag,
        )
    }
}

@Suite("StreamURLBuilder")
struct StreamURLBuilderTests {
    private func queryItems(of url: URL) -> [String: String] {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var result: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            result[item.name] = item.value
        }
        return result
    }

    @Test("HLS URL always targets the master playlist")
    func hlsPath() throws {
        func path(subtitleStreamIndex: Int?, subtitleMethod: SubtitleDeliveryMethod = .hls) throws -> String {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token-123",
                deviceId: "device-abc",
                parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: subtitleStreamIndex),
                subtitleMethod: subtitleMethod,
            ))
            return url.path
        }

        // Unconditional, and deliberately so. main.m3u8 would suppress the
        // competing native subtitle picker, but trickplay interposes on the
        // master playlist to append an I-frame rendition, which only a master
        // playlist can carry. The native picker is left in place — suppressing
        // it latches AVKit's subtitles off (see #91).
        try #expect(path(subtitleStreamIndex: 2) == "/Videos/item-1/master.m3u8")
        try #expect(path(subtitleStreamIndex: nil) == "/Videos/item-1/master.m3u8")
        try #expect(path(subtitleStreamIndex: 2, subtitleMethod: .encode) == "/Videos/item-1/master.m3u8")
    }

    @Test("Video codec is H.264 except HEVC passthrough")
    func videoCodecFollowsSourceCodec() throws {
        func codec(
            sourceVideoCodec: String?,
            subtitleStreamIndex: Int? = nil,
            subtitleMethod: SubtitleDeliveryMethod = .hls,
            assumeInterposer: Bool = true,
        ) throws -> String? {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token",
                deviceId: "device",
                parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: subtitleStreamIndex),
                subtitleMethod: subtitleMethod,
                assumeInterposer: assumeInterposer,
                sourceVideoCodec: sourceVideoCodec,
            ))
            return queryItems(of: url)["VideoCodec"]
        }

        // HEVC passes through in fMP4 (Apple decodes HEVC only from fMP4);
        // both codec spellings the server may report are treated as HEVC
        try #expect(codec(sourceVideoCodec: "hevc") == "hevc,h264")
        try #expect(codec(sourceVideoCodec: "h265") == "hevc,h264")
        try #expect(codec(sourceVideoCodec: "hevc", subtitleStreamIndex: 2) == "hevc,h264")
        // H.264 and other/unknown codecs stream as H.264 in TS (a copy for
        // H.264), whose segments don't trigger the fMP4 copy skip
        try #expect(codec(sourceVideoCodec: "h264") == "h264")
        try #expect(codec(sourceVideoCodec: nil) == "h264")
        // Burn-in is always a re-encode to H.264, even for an HEVC source
        try #expect(codec(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, subtitleMethod: .encode) == "h264")
        // Degraded path (no interposer) + text subtitle on HEVC: pinned to
        // H.264/TS so the WebVTT map aligns without stripping
        try #expect(codec(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, assumeInterposer: false) == "h264")
        // ...but HEVC with no subtitle on the degraded path still passes through
        try #expect(codec(sourceVideoCodec: "hevc", assumeInterposer: false) == "hevc,h264")
    }

    @Test("HLS URL includes required query parameters")
    func requiredQueryParameters() throws {
        let url = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token-123",
            deviceId: "device-abc",
            parameters: StreamParameters(
                itemId: "item-1",
                mediaSourceId: "source-1",
                playSessionId: "session-1",
            ),
            sourceVideoCodec: "hevc",
        ))

        let query = queryItems(of: url)
        #expect(query["ApiKey"] == "token-123")
        #expect(query["api_key"] == nil)
        #expect(query["DeviceId"] == "device-abc")
        #expect(query["MediaSourceId"] == "source-1")
        #expect(query["PlaySessionId"] == "session-1")
        // An HEVC source passes through in fMP4 (Apple decodes HEVC only from
        // fMP4 segments, never MPEG-TS — audio-over-black otherwise)
        #expect(query["VideoCodec"] == "hevc,h264")
        #expect(query["AudioCodec"] == "aac,ac3,eac3")
        #expect(query["SegmentContainer"] == "mp4")
        #expect(query["SubtitleMethod"] == "Hls")
        let capabilities = PlaybackCapabilities.jellySharkAVFoundationFixture
        #expect(query["VideoBitrate"] == String(capabilities.maxStreamingBitrate - StreamURLBuilder.audioBitrate))
        #expect(query["AudioBitrate"] == String(StreamURLBuilder.audioBitrate))
        #expect(query["hevc-rangetype"] == capabilities.hevcRangeTypesParameter)
    }

    @Test("The audio ceiling leaves lossy multichannel tracks copyable")
    func audioCeilingPermitsPassthrough() {
        // AudioBitrate is a ceiling the server copies under and re-encodes over.
        // Dropping it below these rates silently re-encodes tracks that could
        // have passed through — which is how Dolby Atmos was being destroyed
        // before #222. These are the rates that actually have to fit.
        let dolbyAtmosEAC3 = 768_000
        let dolbyDigitalAC3 = 640_000
        #expect(StreamURLBuilder.audioBitrate >= dolbyAtmosEAC3)
        #expect(StreamURLBuilder.audioBitrate >= dolbyDigitalAC3)
    }

    /// Every ceiling the app can send: the engine's declared one (the
    /// `.maximum` tier) and each capped tier.
    private static let tierCeilings = StreamingQualityTier.allCases.map {
        $0.bitsPerSecond ?? PlaybackCapabilities.jellySharkAVFoundationFixture.maxStreamingBitrate
    }

    @Test(
        "Each shipped tier emits a fixed video/audio pair",
        arguments: [
            // Maximum is the default, and this pair is what the app has
            // always sent: 120 Mbps less the 1.5 Mbps audio ceiling #222
            // raised. (#168 quotes 119_808_000 — that observation predates
            // #222, when the reservation was still 192 kbps.) Pinning it is
            // what proves the quality cap left the default install alone.
            (StreamingQualityTier.maximum, 118_464_000, 1_536_000),
            // The server's table hands back at least this client's full
            // 1.5 Mbps ceiling for every budget above 5 Mbps, so down to the
            // 8 Mbps tier nothing about audio changes: AC-3 (640 kbps) and
            // E-AC-3 Atmos (384-768 kbps) still pass through untouched
            // (#222).
            (StreamingQualityTier.mbps40, 38_464_000, 1_536_000),
            (StreamingQualityTier.mbps20, 18_464_000, 1_536_000),
            (StreamingQualityTier.mbps8, 6_464_000, 1_536_000),
            // Below that the table bites. 640 kbps still carries an AC-3
            // track whole and the bottom of E-AC-3's range; 384 kbps carries
            // only the lowest-rate tracks, and the server re-encodes the
            // rest to AAC — the right trade when the link cannot carry both
            // streams at full rate.
            (StreamingQualityTier.mbps4, 3_360_000, 640_000),
            (StreamingQualityTier.mbps2, 1_616_000, 384_000),
        ],
    )
    func tierEmitsItsBudget(tier: StreamingQualityTier, video: Int, audio: Int) throws {
        let ceiling = tier.bitsPerSecond ?? PlaybackCapabilities.jellySharkAVFoundationFixture.maxStreamingBitrate
        let url = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
            maxStreamingBitrate: ceiling,
        ))

        let query = queryItems(of: url)
        #expect(query["VideoBitrate"] == String(video))
        #expect(query["AudioBitrate"] == String(audio))
    }

    @Test("What the URL asks for always fits inside the chosen ceiling")
    func emittedBudgetNeverExceedsTheCeiling() throws {
        // The whole point of the setting (#168). The old split reserved a
        // fixed 1.5 Mbps for audio and floored video at the same figure, so
        // a 2 Mbps ceiling emitted a 3 Mbps request — over the cap the
        // viewer had just asked for.
        for ceiling in Self.tierCeilings {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token",
                deviceId: "device",
                parameters: StreamParameters(itemId: "item-1"),
                maxStreamingBitrate: ceiling,
            ))

            let query = queryItems(of: url)
            let video = try #require(Int(query["VideoBitrate"] ?? ""))
            let audio = try #require(Int(query["AudioBitrate"] ?? ""))
            #expect(video + audio <= ceiling)
            #expect(video > 0)
            #expect(audio > 0)
        }
    }

    @Test("HDR range support is declared only on the HEVC passthrough path")
    func rangeTypeFollowsPassthrough() throws {
        func rangeType(
            sourceVideoCodec: String?,
            subtitleStreamIndex: Int? = nil,
            subtitleMethod: SubtitleDeliveryMethod = .hls,
            assumeInterposer: Bool = true,
        ) throws -> String? {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token",
                deviceId: "device",
                parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: subtitleStreamIndex),
                subtitleMethod: subtitleMethod,
                assumeInterposer: assumeInterposer,
                sourceVideoCodec: sourceVideoCodec,
            ))
            return queryItems(of: url)["hevc-rangetype"]
        }

        // The declaration unlocks an HDR stream-copy, which only the HEVC
        // passthrough path offers — without it the server assumes SDR-only
        // and tone-maps via a below-realtime 4K software re-encode (#146)
        try #expect(rangeType(sourceVideoCodec: "hevc") == "SDR,HDR10,HLG,DOVIWithHDR10")
        try #expect(rangeType(sourceVideoCodec: "h265") == "SDR,HDR10,HLG,DOVIWithHDR10")
        try #expect(rangeType(sourceVideoCodec: "hevc", subtitleStreamIndex: 2) == "SDR,HDR10,HLG,DOVIWithHDR10")
        // The TS path is an H.264 re-encode where tone-mapping to SDR is
        // the correct outcome, so nothing is declared there
        try #expect(rangeType(sourceVideoCodec: "h264") == nil)
        try #expect(rangeType(sourceVideoCodec: nil) == nil)
        try #expect(rangeType(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, subtitleMethod: .encode) == nil)
        try #expect(rangeType(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, assumeInterposer: false) == nil)
    }

    @Test("Subtitle delivery method is reflected in the query")
    func subtitleMethodVariants() throws {
        let encode = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: 2),
            subtitleMethod: .encode,
        ))
        #expect(queryItems(of: encode)["SubtitleMethod"] == "Encode")

        let hls = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: 2),
            subtitleMethod: .hls,
        ))
        #expect(queryItems(of: hls)["SubtitleMethod"] == "Hls")
    }

    @Test("A subtitle file request names the stream and keeps the token out of the URL")
    func subtitleFileRequest() {
        let file = StreamURLBuilder.subtitleFile(
            serverURL: URL(string: "https://example.com/jellyfin")!,
            accessToken: "token-123",
            itemId: "item-1",
            mediaSourceId: "source-1",
            streamIndex: 4,
        )

        #expect(file.url.path == "/jellyfin/Videos/item-1/source-1/Subtitles/4/Stream.srt")
        #expect(file.format == "srt")
        #expect(file.headers == ["Authorization": "MediaBrowser Token=\"token-123\""])
        // A player logs the URLs it opens, so the credential must not be in one
        #expect(!file.url.absoluteString.contains("token-123"))
        #expect(file.url.query == nil)
    }

    @Test("Trickplay tile URL targets the tile sheet with auth")
    func trickplayTileURL() throws {
        let url = try #require(StreamURLBuilder.trickplayTileURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token-123",
            deviceId: "device-abc",
            itemId: "item-1",
            width: 320,
            tileIndex: 2,
            mediaSourceId: "source-1",
        ))

        #expect(url.path == "/Videos/item-1/Trickplay/320/2.jpg")
        let query = queryItems(of: url)
        #expect(query["ApiKey"] == "token-123")
        #expect(query["api_key"] == nil)
        #expect(query["DeviceId"] == "device-abc")
        #expect(query["MediaSourceId"] == "source-1")
    }

    @Test("Trickplay tile URL omits the media source when nil")
    func trickplayTileURLWithoutMediaSource() throws {
        let url = try #require(StreamURLBuilder.trickplayTileURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            itemId: "item-1",
            width: 320,
            tileIndex: 0,
            mediaSourceId: nil,
        ))

        #expect(queryItems(of: url)["MediaSourceId"] == nil)
    }

    @Test("Trickplay tile URL preserves a server path prefix")
    func trickplayTileURLPathPrefix() throws {
        let url = try #require(StreamURLBuilder.trickplayTileURL(
            serverURL: URL(string: "https://example.com/jellyfin")!,
            accessToken: "token",
            deviceId: "device",
            itemId: "item-1",
            width: 320,
            tileIndex: 1,
            mediaSourceId: nil,
        ))

        #expect(url.path == "/jellyfin/Videos/item-1/Trickplay/320/1.jpg")
    }

    @Test("Segment container is TS except HEVC passthrough (fMP4)")
    func segmentContainerFollowsSourceCodec() throws {
        func container(
            sourceVideoCodec: String?,
            subtitleStreamIndex: Int? = nil,
            subtitleMethod: SubtitleDeliveryMethod = .hls,
            assumeInterposer: Bool = true,
        ) throws -> String? {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token",
                deviceId: "device",
                parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: subtitleStreamIndex),
                subtitleMethod: subtitleMethod,
                assumeInterposer: assumeInterposer,
                sourceVideoCodec: sourceVideoCodec,
            ))
            return queryItems(of: url)["SegmentContainer"]
        }

        // HEVC needs fMP4; that fMP4 stream-copy is what still skips (tracked
        // separately), but fMP4 is the only container Apple decodes HEVC from
        try #expect(container(sourceVideoCodec: "hevc") == "mp4")
        try #expect(container(sourceVideoCodec: "h265") == "mp4")
        try #expect(container(sourceVideoCodec: "hevc", subtitleStreamIndex: 2) == "mp4")
        // H.264 (and unknown) use TS, whose copy segments cleanly — fixes the skip
        try #expect(container(sourceVideoCodec: "h264") == "ts")
        try #expect(container(sourceVideoCodec: nil) == "ts")
        // Burn-in re-encodes to H.264, delivered in TS
        try #expect(container(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, subtitleMethod: .encode) == "ts")
        // Degraded HEVC + text subtitle: TS so the WebVTT map aligns untouched
        try #expect(container(sourceVideoCodec: "hevc", subtitleStreamIndex: 2, assumeInterposer: false) == "ts")
    }

    @Test("Stream indices are omitted when nil")
    func streamIndicesOmitted() throws {
        let url = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
        ))

        let query = queryItems(of: url)
        #expect(query["AudioStreamIndex"] == nil)
        #expect(query["SubtitleStreamIndex"] == nil)
        #expect(query["Tag"] == nil)
    }

    @Test("Stream indices and tag are included when set")
    func streamIndicesIncluded() throws {
        let url = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(
                itemId: "item-1",
                audioStreamIndex: 1,
                subtitleStreamIndex: 3,
            ),
            eTag: "etag-9",
        ))

        let query = queryItems(of: url)
        #expect(query["AudioStreamIndex"] == "1")
        // A text subtitle index is NOT sent on the normal path: AVKit owns
        // text selection, the master advertises every rendition regardless,
        // and omitting it keeps the stream shape independent of subtitles
        #expect(query["SubtitleStreamIndex"] == nil)
        #expect(query["Tag"] == "etag-9")
    }

    @Test("The subtitle index is sent for burn-in and on the degraded path")
    func subtitleIndexFollowsOwnership() throws {
        func index(subtitleMethod: SubtitleDeliveryMethod, assumeInterposer: Bool) throws -> String? {
            let url = try #require(StreamURLBuilder.hlsURL(
                serverURL: URL(string: "https://example.com")!,
                accessToken: "token",
                deviceId: "device",
                parameters: StreamParameters(itemId: "item-1", subtitleStreamIndex: 3),
                subtitleMethod: subtitleMethod,
                assumeInterposer: assumeInterposer,
            ))
            return queryItems(of: url)["SubtitleStreamIndex"]
        }

        // Burn-in: the server composites exactly this track
        try #expect(index(subtitleMethod: .encode, assumeInterposer: true) == "3")
        // Degraded text path: the app owns delivery, so the index rides along
        try #expect(index(subtitleMethod: .hls, assumeInterposer: false) == "3")
        // Normal text path: AVKit owns selection
        try #expect(index(subtitleMethod: .hls, assumeInterposer: true) == nil)
    }

    @Test("Server path prefix is preserved")
    func serverPathPrefixPreserved() throws {
        let url = try #require(StreamURLBuilder.hlsURL(
            serverURL: URL(string: "https://example.com/jellyfin")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
        ))

        #expect(url.path == "/jellyfin/Videos/item-1/master.m3u8")
    }

    // MARK: - Direct play

    @Test("Direct-play URL targets the static endpoint with the container extension")
    func directPlayPath() throws {
        let url = try #require(StreamURLBuilder.directPlayURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token-123",
            deviceId: "device-abc",
            parameters: StreamParameters(
                itemId: "item-1",
                mediaSourceId: "source-1",
                playSessionId: "session-1",
            ),
            container: "mp4",
            eTag: "etag-9",
        ))

        #expect(url.path == "/Videos/item-1/stream.mp4")
        let query = queryItems(of: url)
        #expect(query["static"] == "true")
        #expect(query["ApiKey"] == "token-123")
        #expect(query["api_key"] == nil)
        #expect(query["DeviceId"] == "device-abc")
        #expect(query["MediaSourceId"] == "source-1")
        #expect(query["PlaySessionId"] == "session-1")
        #expect(query["Tag"] == "etag-9")
    }

    @Test("Direct-play URL omits stream selection and transcode parameters")
    func directPlayOmitsStreamSelection() throws {
        let url = try #require(StreamURLBuilder.directPlayURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(
                itemId: "item-1",
                audioStreamIndex: 1,
                subtitleStreamIndex: 3,
            ),
        ))

        let query = queryItems(of: url)
        #expect(query["AudioStreamIndex"] == nil)
        #expect(query["SubtitleStreamIndex"] == nil)
        #expect(query["VideoCodec"] == nil)
        #expect(query["AudioCodec"] == nil)
        #expect(query["TranscodingProtocol"] == nil)
    }

    @Test("Container extension is skipped when unknown or a list")
    func directPlayContainerExtension() throws {
        let bare = try #require(StreamURLBuilder.directPlayURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
            container: nil,
        ))
        #expect(bare.path == "/Videos/item-1/stream")

        let list = try #require(StreamURLBuilder.directPlayURL(
            serverURL: URL(string: "https://example.com")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
            container: "mov,mp4,m4a",
        ))
        #expect(list.path == "/Videos/item-1/stream")
    }

    @Test("Direct-play URL preserves the server path prefix")
    func directPlayPathPrefixPreserved() throws {
        let url = try #require(StreamURLBuilder.directPlayURL(
            serverURL: URL(string: "https://example.com/jellyfin")!,
            accessToken: "token",
            deviceId: "device",
            parameters: StreamParameters(itemId: "item-1"),
            container: "mp4",
        ))

        #expect(url.path == "/jellyfin/Videos/item-1/stream.mp4")
    }

    // MARK: - Audio HLS

    private func audioStream() throws -> AudioHLSStream {
        try #require(StreamURLBuilder.audioHLSStream(
            serverURL: URL(string: "https://example.com/jellyfin")!,
            accessToken: "token-123",
            deviceId: "device-abc",
            parameters: StreamParameters(
                itemId: "item-1",
                mediaSourceId: "source-1",
                playSessionId: "session-1",
            ),
            audioStreamIndex: 2,
            audioBitrate: 256_000,
        ))
    }

    @Test("Audio HLS playlist URL targets main.m3u8 with auth")
    func audioHLSPlaylistURL() throws {
        let url = try audioStream().playlistURL

        #expect(url.path == "/jellyfin/Audio/item-1/main.m3u8")
        let query = queryItems(of: url)
        #expect(query["ApiKey"] == "token-123")
        #expect(query["api_key"] == nil)
        #expect(query["DeviceId"] == "device-abc")
        #expect(query["AudioStreamIndex"] == "2")
        #expect(query["MediaSourceId"] == "source-1")
        #expect(query["PlaySessionId"] == "session-1")
    }

    @Test("Audio HLS segment URL carries the playlist's auth and its seek position")
    func audioHLSSegmentURL() throws {
        let url = try #require(audioStream().segmentURL(
            index: 4,
            runtimeTicks: 120_000_000,
            segmentLengthTicks: 30_000_000,
        ))

        #expect(url.path == "/jellyfin/Audio/item-1/hls1/main/4.aac")
        let query = queryItems(of: url)
        #expect(query["ApiKey"] == "token-123")
        #expect(query["api_key"] == nil)
        #expect(query["DeviceId"] == "device-abc")
        #expect(query["runtimeTicks"] == "120000000")
        #expect(query["actualSegmentLengthTicks"] == "30000000")
    }
}

@Suite("PlayMethod Decision")
struct PlayMethodDecisionTests {
    private func source(
        directPlay: Bool,
        directStream: Bool,
        defaultAudioStreamIndex: Int? = 1,
        subtitleStreams: [MediaStreamInfo] = [],
    ) -> MediaSource {
        MediaSource(
            id: "source-1",
            container: "mp4",
            supportsDirectPlay: directPlay,
            supportsDirectStream: directStream,
            supportsTranscoding: true,
            defaultAudioStreamIndex: defaultAudioStreamIndex,
            subtitleStreams: subtitleStreams,
        )
    }

    @Test("Direct-play-capable source with default tracks direct plays")
    func directPlayWithDefaults() {
        let source = source(directPlay: true, directStream: true)
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: nil) == .directPlay)
        #expect(source.playMethod(audioStreamIndex: 1, subtitleStreamIndex: nil) == .directPlay)
    }

    @Test("Non-default audio routes through HLS")
    func nonDefaultAudioFallsBack() {
        let source = source(directPlay: true, directStream: true)
        #expect(source.playMethod(audioStreamIndex: 2, subtitleStreamIndex: nil) == .directStream)
    }

    @Test("Any subtitle selection routes through HLS")
    func subtitleSelectionFallsBack() {
        let source = source(directPlay: true, directStream: true)
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: 3) == .directStream)
        #expect(source.playMethod(audioStreamIndex: 1, subtitleStreamIndex: 3) == .directStream)
    }

    @Test("Direct-stream-only sources direct stream")
    func directStreamOnly() {
        let source = source(directPlay: false, directStream: true)
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: nil) == .directStream)
    }

    @Test("Sources supporting neither transcode")
    func neitherTranscodes() {
        let source = source(directPlay: false, directStream: false)
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: nil) == .transcode)
        #expect(source.playMethod(audioStreamIndex: 2, subtitleStreamIndex: 3) == .transcode)
    }

    @Test("Image subtitle selection forces a transcode for burn-in")
    func imageSubtitleBurnsIn() {
        let source = source(
            directPlay: true,
            directStream: true,
            subtitleStreams: [
                MediaStreamInfo(index: 2, type: .subtitle, codec: "pgssub", isTextSubtitleStream: false),
                MediaStreamInfo(index: 3, type: .subtitle, codec: "subrip", isTextSubtitleStream: true),
            ],
        )
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: 2) == .transcode)
        #expect(source.subtitleRequiresBurnIn(at: 2))
    }

    @Test("Text subtitle selection remuxes rather than transcodes")
    func textSubtitleRemuxes() {
        let source = source(
            directPlay: true,
            directStream: true,
            subtitleStreams: [
                MediaStreamInfo(index: 3, type: .subtitle, codec: "subrip", isTextSubtitleStream: true),
            ],
        )
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: 3) == .directStream)
        #expect(!source.subtitleRequiresBurnIn(at: 3))
    }

    @Test("Unknown subtitle index is treated as text")
    func unknownSubtitleIndexFallsBackToText() {
        let source = source(directPlay: true, directStream: true)
        #expect(source.playMethod(audioStreamIndex: nil, subtitleStreamIndex: 9) == .directStream)
        #expect(!source.subtitleRequiresBurnIn(at: 9))
        #expect(!source.subtitleRequiresBurnIn(at: nil))
    }
}

@Suite("PlaybackTicks")
struct PlaybackTicksTests {
    @Test("Ticks to seconds")
    func ticksToSeconds() {
        // 2 hours
        #expect(PlaybackTicks.seconds(fromTicks: 72_000_000_000) == 7200)
    }

    @Test("Seconds to ticks")
    func secondsToTicks() {
        #expect(PlaybackTicks.ticks(fromSeconds: 7200) == 72_000_000_000)
    }

    @Test("Round trip")
    func roundTrip() {
        let ticks: Int64 = 1_234_567_890
        #expect(PlaybackTicks.ticks(fromSeconds: PlaybackTicks.seconds(fromTicks: ticks)) == ticks)
    }

    @Test("Zero")
    func zero() {
        #expect(PlaybackTicks.seconds(fromTicks: 0) == 0)
        #expect(PlaybackTicks.ticks(fromSeconds: 0) == 0)
    }

    @Test("Sub-second precision")
    func subSecondPrecision() {
        // Half a second = 5,000,000 ticks
        #expect(PlaybackTicks.ticks(fromSeconds: 0.5) == 5_000_000)
        #expect(PlaybackTicks.seconds(fromTicks: 5_000_000) == 0.5)
    }
}
