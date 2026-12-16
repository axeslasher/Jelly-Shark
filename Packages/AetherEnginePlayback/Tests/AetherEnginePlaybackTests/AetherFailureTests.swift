import AetherEngine
@testable import AetherEnginePlayback
import Foundation
import Testing

/// How an engine failure reaches the log and the error screen. The engine's
/// own message can quote the stream URL and its token, so nothing here may
/// pass it through.
@Suite("Aether failure")
struct AetherFailureTests {
    @Test("The log names the engine's classification")
    func causeNamesTheKind() {
        #expect(AetherFailure(kind: .storageExhausted).cause == "aether storageExhausted")
        #expect(AetherFailure(kind: nil).cause == "aether unclassified")
    }

    @Test("The engine's message never reaches the viewer or the public log")
    func engineMessageIsNotPassedOn() {
        let secret = "https://example.com/Videos/1/stream.mkv?ApiKey=abc123secret"
        let info = PlaybackErrorInfo(
            kind: .sourceOpenFailed,
            message: "Could not open \(secret)",
            underlyingDomain: NSURLErrorDomain,
            underlyingCode: -1004,
        )
        let failure = AetherFailure(info)

        #expect(!failure.message.contains("abc123secret"))
        #expect(!failure.message.contains("example.com"))
        #expect(!failure.cause.contains("abc123secret"))
    }

    @Test("A refused request shows its HTTP status")
    func refusedShowsTheStatus() {
        #expect(AetherFailure(kind: .sourceRefused, underlyingCode: 403).message.contains("403"))
        // Without a status it reads as any other source failure
        #expect(AetherFailure(kind: .sourceRefused).message == AetherFailure(kind: .sourceOpenFailed).message)
    }

    @Test("Storage, certificate, rate limit and audio failures each have their own wording")
    func distinctKindsHaveDistinctMessages() {
        let messages = [
            AetherFailure(kind: .storageExhausted).message,
            AetherFailure(kind: .sourceCertificateRejected).message,
            AetherFailure(kind: .sourceRateLimited).message,
            AetherFailure(kind: .audioTrackSwitchFailed).message,
            AetherFailure(kind: .sourceOpenFailed).message,
            AetherFailure(kind: .nativeItemFailed).message,
            AetherFailure.softwareRoute.message,
        ]

        #expect(Set(messages).count == messages.count)
    }

    @Test("A kind this app has never heard of still gets a message")
    func unknownKindFallsBack() {
        let later = PlaybackErrorKind(rawValue: "addedInALaterRelease")

        #expect(AetherFailure(kind: later).message == AetherFailure(kind: .nativeItemFailed).message)
        #expect(AetherFailure(kind: later).cause == "aether addedInALaterRelease")
    }

    @Test("Every message is a catalog string, not a missing key")
    func messagesAreLocalized() {
        let kinds: [PlaybackErrorKind?] = [
            .storageExhausted, .sourceCertificateRejected, .sourceRateLimited, .sourceOpenFailed,
            .audioSessionFailed, .nativeItemFailed, nil,
        ]
        for kind in kinds {
            #expect(!AetherFailure(kind: kind).message.hasPrefix("aether."))
        }
        #expect(!AetherFailure(kind: .sourceRefused, underlyingCode: 500).message.hasPrefix("aether."))
        #expect(!AetherFailure.softwareRoute.message.hasPrefix("aether."))
    }
}
