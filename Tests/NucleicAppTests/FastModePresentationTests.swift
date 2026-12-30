import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Fast mode control presentation")
struct FastModePresentationTests {
    private func state(
        _ enabled: Bool, _ model: String?, orchestra: Bool = false
    ) -> FastModePresentation.State {
        FastModePresentation(enabled: enabled, model: model, orchestra: orchestra).state
    }

    @Test func stateFollowsTheChoiceAndTheModel() {
        #expect(state(false, "claude-fable-5-2") == .off)
        #expect(state(true, "claude-fable-5-2") == .on)
        #expect(state(true, "claude-opus-5-6") == .on)
        #expect(state(false, "claude-sonnet-5-6") == .unavailable)
        // A stored choice survives a model without a fast tier, and can still be switched off.
        #expect(state(true, "claude-sonnet-5-6") == .waiting)
        #expect(state(true, "gpt-6-astra") == .waiting)
        // Still routing: nothing rules it out yet.
        #expect(state(false, nil) == .off)
        // An Orchestra's workers may support it when the supervisor doesn't.
        #expect(state(false, "gpt-6-astra", orchestra: true) == .off)
    }

    @Test func theSubstitutionIsNamedOnlyWhenThereIsOne() {
        let opus = FastModePresentation(enabled: true, model: "claude-opus-5-6", orchestra: false)
        #expect(opus.substitutionNote == "Opus 5.6 has no fast mode, so fast turns run on Opus 5.5.")
        #expect(opus.help.contains("Opus 5.5"))
        #expect(
            FastModePresentation(enabled: true, model: "claude-fable-5-2", orchestra: false)
                .substitutionNote == nil)
    }

    /// The default Claude lineup must keep at least one model the control can turn on for.
    @Test func theCatalogStillOffersAFastModel() {
        #expect(ModelCatalog.models.contains { FastMode.servingModel(for: $0) != nil })
    }
}
