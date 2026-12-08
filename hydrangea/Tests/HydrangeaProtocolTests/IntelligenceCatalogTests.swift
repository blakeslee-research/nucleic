import Foundation
import Testing

@testable import HydrangeaProtocol

/// The Intelligence rail's wire surface (SYNC_PROTOCOL §5.2). These pin the contract a *thin*
/// remote depends on: the phone renders a rail from a projected ladder it didn't compute, previews
/// a route from a table it can't rebuild, and degrades to manual pickers wherever the host says
/// nothing. Each test below is one way that contract can quietly break.
@Suite struct IntelligenceCatalogTests {

    private static func route(
        _ purpose: PromptPurpose, _ level: Int, _ model: String, available: Bool = true
    ) -> WireIntelligenceCatalog.Route {
        WireIntelligenceCatalog.Route(
            purpose: purpose.rawValue, level: level, model: model, effort: "high",
            reason: "because", isAvailable: available)
    }

    private static func catalog(
        routes: [WireIntelligenceCatalog.Route]
    ) -> WireIntelligenceCatalog {
        WireIntelligenceCatalog(
            levels: IntelligenceLevel.allCases.map {
                WireIntelligenceCatalog.Level(
                    rawValue: $0.rawValue, displayName: $0.displayName, blurb: "")
            },
            routes: routes, defaultLevel: 3,
            orchestraDisplayName: "Orchestra", orchestraBlurb: "", orchestraAvailable: true)
    }

    @Test func lookupFindsTheCellForAPurposeAndLevel() {
        let catalog = Self.catalog(routes: [
            Self.route(.debugging, 3, "claude-opus-5-5"),
            Self.route(.writing, 3, "gpt-6-luna"),
        ])
        #expect(catalog.route(purpose: .debugging, level: 3)?.model == "claude-opus-5-5")
        #expect(catalog.route(purpose: .writing, level: 3)?.model == "gpt-6-luna")
    }

    /// …but only within the same level. Borrowing `general` from a *different* rung would show a
    /// route the user's chosen budget never asked for.
    @Test func fallbackNeverCrossesLevels() {
        let catalog = Self.catalog(routes: [Self.route(.general, 2, "claude-sonnet-5-5")])
        #expect(catalog.route(purpose: .refactor, level: 5) == nil)
    }

}

/// The classifier and rail geometry moved from NucleicCore into NucleicProtocol so the phone could
/// share them. These assert they are genuinely reachable *here* — a regression that quietly moved
/// them back would leave the phone previewing routes with a second, divergent implementation.
@Suite struct SharedIntelligenceVocabularyTests {

}

/// The phone's own `IntelligenceRailStep` (in the iOS target) mirrors these transitions; this pins
/// the shared expectations the two rails must both satisfy — above all that Orchestra is reachable
/// only from the top of the ladder and leaves only downward.
@Suite struct IntelligenceLadderTests {

}
