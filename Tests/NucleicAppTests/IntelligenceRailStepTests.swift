import NucleicCore
import Testing

@testable import NucleicApp

/// `IntelligenceRailStep` is the one definition of "one detent along the rail", shared by the
/// slider's arrow keys and the composers' ⌥-arrow shortcut. These pin the ends and the
/// Max ⇄ Orchestra half-step — the part a second implementation would get subtly wrong.
@Suite struct IntelligenceRailStepTests {
    private typealias Step = IntelligenceRailStep

    @Test func stepsPastMaxOntoOrchestraWhenOffered() {
        let stepped = Step.stepped(
            from: .max, orchestraTier: nil, delta: +1, orchestraAvailable: true)
        #expect(stepped?.orchestraTier == .orchestra)
        // Orchestra always carries Max intelligence — it selects a backend mode, not a level.
        #expect(stepped?.level == .max)
    }

}
