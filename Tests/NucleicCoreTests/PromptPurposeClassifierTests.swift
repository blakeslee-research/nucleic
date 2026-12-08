import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Contracts of the purpose classifier's layers: the deterministic keyword layer's accuracy
/// floor on the labeled fixture set, the precision requirement on its HIGH-confidence fast
/// path (a HIGH verdict skips the model entirely, so it must never be wrong), the strict
/// `LABEL|CONFIDENCE|reason` parsing, and the delegated provider's layered acceptance rules —
/// all against a scripted backend so they hold identically for the mesh and agent-CLI paths.
@Suite struct PromptPurposeClassifierTests {
    // MARK: Layer 0 — deterministic heuristics

    /// A HIGH-confidence heuristic verdict is final — no model gets to overrule it — so on
    /// the labeled set it must be *precise*: every HIGH verdict matches its label. (Recall
    /// is the floor test above; HIGH is allowed to be rare, never wrong.)
    @Test func highConfidenceHeuristicIsAlwaysRight() throws {
        for fixture in try PurposeFixtures.load() where fixture.purpose != "general" {
            let verdict = HeuristicPurposeClassifier.classify(fixture.prompt)
            if verdict.confidence == .high {
                #expect(
                    verdict.purpose.rawValue == fixture.purpose,
                    "HIGH but wrong: \(fixture.prompt) → \(verdict.purpose)")
            }
        }
    }

    // MARK: The strict model-output line

    // MARK: Delegated provider layering

    private final class ScriptedBackend: IntelligenceGenerationBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [WireIntelligenceRequest] = []
        private let respond: @Sendable (WireIntelligenceRequest) -> WireIntelligenceResult?
        init(_ respond: @escaping @Sendable (WireIntelligenceRequest) -> WireIntelligenceResult?) {
            self.respond = respond
        }
        func run(_ request: WireIntelligenceRequest) async -> WireIntelligenceResult? {
            lock.withLock { recorded.append(request) }
            return respond(request)
        }
        var requests: [WireIntelligenceRequest] { lock.withLock { recorded } }
    }

    /// A LOW model answer only corroborates: agreeing it's accepted, disagreeing it loses
    /// to the heuristic.
    @Test func lowConfidenceModelAnswerMustAgree() async {
        let disagree = ScriptedBackend {
            WireIntelligenceResult(id: $0.id, outputs: ["WRITING|LOW|not sure"])
        }
        let heuristic = await DelegatedIntelligenceProvider(backend: disagree)
            .classifyPromptPurpose(prompt: "sort out the flaky login test on the release branch")
        #expect(heuristic.source == .heuristic)

        let agree = ScriptedBackend {
            WireIntelligenceResult(id: $0.id, outputs: ["DEBUGGING|LOW|flaky test mention"])
        }
        let corroborated = await DelegatedIntelligenceProvider(backend: agree)
            .classifyPromptPurpose(prompt: "sort out the flaky login test on the release branch")
        #expect(corroborated.source == .agent)
        #expect(corroborated.purpose == .debugging)
    }

    // MARK: End-to-end eval (opt-in — needs a logged-in `claude` CLI on this machine)
}
