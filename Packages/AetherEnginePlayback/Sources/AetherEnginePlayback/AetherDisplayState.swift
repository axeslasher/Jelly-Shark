#if os(tvOS)
    import AVKit
    import UIKit
#endif

/// What the engine is told about the television before a load (its tvOS
/// host setup).
///
/// Dolby Vision is not here: on tvOS the engine reads the display's Dolby
/// Vision support itself, and its `panelPresentsDolbyVision` assertion is
/// for the platforms where it cannot.
struct AetherDisplayState: Equatable {
    /// tvOS's Match Content switch. Off, the television stays in the format
    /// chosen in Settings and the engine must not expect a switch.
    var matchContentEnabled: Bool

    /// The panel is presenting HDR right now. An assertion the engine
    /// cannot make for itself; a wrong one costs it a single in-place
    /// fallback, not the title.
    var panelIsInHDRMode: Bool

    /// - Parameters:
    ///   - matchContentEnabled: the system's switch, nil when no window
    ///     could be asked, which reads as the engine's default (on)
    ///   - potentialEDRHeadroom: the screen's headroom, 1 for an SDR panel
    init(matchContentEnabled: Bool?, potentialEDRHeadroom: Double) {
        let matches = matchContentEnabled ?? true
        self.matchContentEnabled = matches
        // With matching on, the engine switches the panel and reads the
        // result itself. With it off the panel never changes, so an HDR
        // panel is one that is in HDR already, and the engine's own reading
        // (a headroom that only answers around a switch) never sees it.
        panelIsInHDRMode = !matches && potentialEDRHeadroom > 1
    }

    #if os(tvOS)
        /// Read from the attached display.
        @MainActor
        static func current() -> AetherDisplayState {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
            return AetherDisplayState(
                matchContentEnabled: window?.avDisplayManager.isDisplayCriteriaMatchingEnabled,
                potentialEDRHeadroom: scenes.first.map { Double($0.screen.potentialEDRHeadroom) } ?? 1,
            )
        }
    #endif
}
