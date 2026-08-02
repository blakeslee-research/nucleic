import NucleicCore
import Testing

@testable import NucleicApp

/// `IntelligenceRailStep` is the one definition of "one detent along the rail", shared by the
/// slider's arrow keys and the composers' ⌥-arrow shortcut. These pin the ends and the
/// Max ⇄ Orchestra half-step — the part a second implementation would get subtly wrong.
@Suite struct IntelligenceRailStepTests {
    private typealias Step = IntelligenceRailStep

    @Test func stepsThroughOrdinaryLevels() {
        for (from, up) in [
            (IntelligenceLevel.quick, IntelligenceLevel.light),
            (.light, .balanced),
            (.balanced, .deep),
            (.deep, .max),
        ] {
            let raised = Step.stepped(
                from: from, orchestraTier: nil, delta: +1, orchestraAvailable: false)
            #expect(raised?.level == up)
            #expect(raised?.orchestraTier == nil)

            let lowered = Step.stepped(
                from: up, orchestraTier: nil, delta: -1, orchestraAvailable: false)
            #expect(lowered?.level == from)
            #expect(lowered?.orchestraTier == nil)
        }
    }

    @Test func clampsBelowQuick() {
        #expect(Step.stepped(
            from: .quick, orchestraTier: nil, delta: -1, orchestraAvailable: false) == nil)
        #expect(Step.stepped(
            from: .quick, orchestraTier: nil, delta: -1, orchestraAvailable: true) == nil)
    }

    @Test func maxIsTheCeilingWithoutOrchestra() {
        #expect(Step.stepped(
            from: .max, orchestraTier: nil, delta: +1, orchestraAvailable: false) == nil)
    }

    @Test func stepsPastMaxOntoOrchestraWhenOffered() {
        let stepped = Step.stepped(
            from: .max, orchestraTier: nil, delta: +1, orchestraAvailable: true)
        #expect(stepped?.orchestraTier == .orchestra)
        // Orchestra always carries Max intelligence — it selects a backend mode, not a level.
        #expect(stepped?.level == .max)
    }

    @Test func leavingOrchestraLandsOnMax() {
        let stepped = Step.stepped(
            from: .max, orchestraTier: .orchestra, delta: -1, orchestraAvailable: true)
        #expect(stepped?.level == .max)
        #expect(stepped?.orchestraTier == nil)
    }

    @Test func orchestraIsTheFarEnd() {
        #expect(Step.stepped(
            from: .max, orchestraTier: .orchestra, delta: +1, orchestraAvailable: true) == nil)
    }

    @Test func zeroDeltaIsANoOp() {
        #expect(Step.stepped(
            from: .balanced, orchestraTier: nil, delta: 0, orchestraAvailable: true) == nil)
    }
}
