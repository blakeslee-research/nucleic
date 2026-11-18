import Testing

@testable import NucleicApp

/// The Orchestra "Supervisor model" picker's levels and how stored values resolve onto them.
@Suite("Supervisor choice")
struct SupervisorChoiceTests {
    @Test func everySupervisorModelOffersBalancedDeepAndMax() {
        let models = Set(ModelCatalog.supervisorChoices.map(\.model))
        for model in models {
            let levels = ModelCatalog.supervisorChoices.filter { $0.model == model }
                .map { "\($0.levelName)=\($0.effort)" }
            #expect(levels == ["Balanced=high", "Deep=xhigh", "Max=max"])
        }
    }

    @Test func defaultStaysFableAtDeep() {
        #expect(ModelCatalog.fallbackSupervisorModel == "claude-fable-5-2")
        #expect(ModelCatalog.fallbackSupervisorEffort == "xhigh")
    }

    @Test func balancedRoundTrips() {
        let choice = ModelCatalog.supervisorChoice(model: "claude-fable-5-2", effort: "high")
        #expect(choice.levelName == "Balanced")
        #expect(choice.displayName == "Fable 5.2 (Balanced)")
    }

    @Test func unofferedEffortKeepsTheModelAtDeep() {
        let choice = ModelCatalog.supervisorChoice(model: "gpt-6-astra", effort: "low")
        #expect(choice.model == "gpt-6-astra")
        #expect(choice.effort == "xhigh")
    }
}
