import AetherEngine
import Foundation

/// An engine failure in the app's terms: a stable name for the log, and a
/// sentence for the error screen.
///
/// The engine's own message is neither. It can quote the stream URL, which
/// carries the access token, and on the AVPlayer route it is whatever
/// AVFoundation wrote in the device's language. So the engine's
/// classification (`PlaybackErrorInfo.kind`) picks both, and the message
/// only ever goes to the log as private.
struct AetherFailure: Equatable {
    /// Names the failure in the log: "aether " and the engine's kind.
    let cause: String

    /// What the error screen shows under its own advice.
    let message: String

    /// A session that ended on the engine's software route, which publishes
    /// no `AVPlayer` for the app to host.
    static var softwareRoute: AetherFailure {
        AetherFailure(
            cause: "aether software route",
            message: String(localized: "aether.error.softwareRoute", bundle: .module),
        )
    }

    init(cause: String, message: String) {
        self.cause = cause
        self.message = message
    }

    /// - Parameters:
    ///   - kind: the engine's classification, nil when it gave none
    ///   - underlyingCode: the HTTP status for a refused request
    init(kind: PlaybackErrorKind?, underlyingCode: Int? = nil) {
        cause = "aether \(kind?.rawValue ?? "unclassified")"
        message = Self.message(for: kind, underlyingCode: underlyingCode)
    }

    init(_ info: PlaybackErrorInfo?) {
        self.init(kind: info?.kind, underlyingCode: info?.underlyingCode)
    }

    private static func message(for kind: PlaybackErrorKind?, underlyingCode: Int?) -> String {
        switch kind {
        case .storageExhausted:
            String(localized: "aether.error.storage", bundle: .module)
        case .sourceCertificateRejected:
            String(localized: "aether.error.certificate", bundle: .module)
        case .sourceRateLimited:
            String(localized: "aether.error.rateLimited", bundle: .module)
        case .sourceRefused:
            if let underlyingCode {
                String(localized: "aether.error.refused \(underlyingCode)", bundle: .module)
            } else {
                String(localized: "aether.error.source", bundle: .module)
            }
        case .sourceOpenFailed, .vodSourceFailed, .sourceFabricatesRanges, .customSourceProbeFailed,
             .liveSourceUnavailable, .hlsIngestFailed, .hlsFormatUnsupported:
            String(localized: "aether.error.source", bundle: .module)
        case .audioSessionFailed, .audioTrackSwitchFailed, .audioBridgeProducedNoOutput:
            String(localized: "aether.error.audio", bundle: .module)
        default:
            String(localized: "aether.error.playback", bundle: .module)
        }
    }
}
