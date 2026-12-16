@testable import AetherEnginePlayback
import Testing

/// What the engine is told about the television before a load.
@Suite("Aether display state")
struct AetherDisplayStateTests {
    @Test("With Match Content on, nothing is asserted: the engine switches the panel and reads it")
    func matchingOnAssertsNothing() {
        let state = AetherDisplayState(matchContentEnabled: true, potentialEDRHeadroom: 4)

        #expect(state.matchContentEnabled)
        #expect(!state.panelIsInHDRMode)
    }

    @Test("With Match Content off, an HDR panel is asserted to be in HDR already")
    func matchingOffOnHDRPanelAssertsHDR() {
        let state = AetherDisplayState(matchContentEnabled: false, potentialEDRHeadroom: 4)

        #expect(!state.matchContentEnabled)
        #expect(state.panelIsInHDRMode)
    }

    @Test("An SDR panel is never asserted to be in HDR")
    func sdrPanelIsNeverHDR() {
        #expect(!AetherDisplayState(matchContentEnabled: false, potentialEDRHeadroom: 1).panelIsInHDRMode)
        #expect(!AetherDisplayState(matchContentEnabled: true, potentialEDRHeadroom: 1).panelIsInHDRMode)
    }

    @Test("With no window to ask, Match Content reads as the engine's default, on")
    func missingWindowReadsAsMatchingOn() {
        let state = AetherDisplayState(matchContentEnabled: nil, potentialEDRHeadroom: 4)

        #expect(state.matchContentEnabled)
        #expect(!state.panelIsInHDRMode)
    }
}
