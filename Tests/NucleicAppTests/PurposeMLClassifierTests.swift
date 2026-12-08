import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Purpose ML classifier", .serialized)
struct PurposeMLClassifierTests {
    private struct Golden: Decodable {
        let prompt: String
        let normalizedPrompt: String
        let inputIds: [Int32]
        let attentionMask: [Int32]
        let tokenTypeIds: [Int32]
    }

    private struct FixedModel: PurposeModelClassifying {
        let verdict: PurposeVerdict?
        func classify(prompt: String) async -> PurposeVerdict? { verdict }
    }

    private actor CountingModel: PurposeModelClassifying {
        private(set) var calls = 0
        func classify(prompt: String) async -> PurposeVerdict? {
            calls += 1
            return PurposeVerdict(
                purpose: .planning, confidence: .high, source: .custom,
                reason: "should have been skipped")
        }
    }

    private actor CountingIntelligence: IntelligenceProviding {
        private(set) var calls = 0
        func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
        func sessionName(fromFirstMessage message: String) async -> String? { nil }
        func classifyPromptPurpose(prompt: String) async -> PurposeVerdict {
            calls += 1
            return PurposeVerdict(
                purpose: .debugging, confidence: .high, source: .afm,
                reason: "must not run for Context Switch")
        }
    }

    private struct FixedIntelligence: IntelligenceProviding {
        let verdict: PurposeVerdict
        func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
        func sessionName(fromFirstMessage message: String) async -> String? { nil }
        func classifyPromptPurpose(prompt: String) async -> PurposeVerdict { verdict }
    }

    // `@MainActor` because the assertions read `PromptPurposeService`'s state directly, and the
    // service is main-actor isolated; without it the test target doesn't compile at all.
    @MainActor
    @Test func trustedPurposeOverrideBypassesEveryClassifierLayer() async {
        let intelligence = CountingIntelligence()
        let model = CountingModel()
        let service = PromptPurposeService(
            intelligence: intelligence,
            modelClassifier: model,
            escalation: nil,
            purposeOverride: .debugging)

        #expect(service.verdict?.purpose == .debugging)
        #expect(service.verdict?.source == .explicit)
        #expect(!service.prepareDraftChange("write some unrelated documentation"))
        #expect(await service.draftChanged("now refactor the whole module")?.purpose == .debugging)
        #expect(await service.resolveForSend("anything at all").purpose == .debugging)
        #expect(await model.calls == 0)
        #expect(await intelligence.calls == 0)
        #expect(service.verdict?.routingClassificationDescription
            == "Purpose override: Purpose fixed by a trusted Nucleic entry point")
    }

    @Test func tokenizerMatchesExportGoldensExactly() throws {
        let vocabularyURL = try #require(PurposeClassifierResources.url(
            named: "vocab", extensions: ["txt"]))
        let goldensURL = try #require(Bundle.module.url(
            forResource: "tokenizer-goldens", withExtension: "json",
            subdirectory: "Fixtures"))
        let tokenizer = try PurposeWordPieceTokenizer(
            vocabularyText: String(contentsOf: vocabularyURL, encoding: .utf8))
        let goldens = try JSONDecoder().decode(
            [Golden].self, from: Data(contentsOf: goldensURL))

        #expect(goldens.count == 4)
        for golden in goldens {
            #expect(PurposeWordPieceTokenizer.normalizePrompt(golden.prompt) == golden.normalizedPrompt)
            let encoded = tokenizer.encode(golden.prompt)
            #expect(encoded.inputIDs == golden.inputIds)
            #expect(encoded.attentionMask == golden.attentionMask)
            #expect(encoded.tokenTypeIDs == golden.tokenTypeIds)
        }
    }

    @Test func calibratedLocalVerdictWinsBeforeAFM() async {
        let local = PurposeVerdict(
            purpose: .review, confidence: .medium, source: .custom,
            reason: "test local model")
        let afm = PurposeVerdict(
            purpose: .debugging, confidence: .high, source: .afm,
            reason: "should not win")
        let result = await PromptPurposeService.classifyLayered(
            "Please consider the requested behavior across the application",
            modelClassifier: FixedModel(verdict: local),
            intelligence: FixedIntelligence(verdict: afm),
            escalation: nil)
        #expect(result == local)
    }

    @Test @MainActor func contextSwitchDraftScopeNeverReachesAFMOrEscalation() async {
        let local = PurposeVerdict(
            purpose: .frontendImpl, confidence: .medium, source: .custom,
            reason: "bundled local model")
        let intelligence = CountingIntelligence()
        let service = PromptPurposeService(
            intelligence: intelligence,
            modelClassifier: FixedModel(verdict: local),
            escalation: intelligence,
            classificationScope: .localOnly)
        let prompt = "Please consider the requested behavior across the application"

        #expect(service.prepareDraftChange(prompt))
        #expect(await service.draftChanged(prompt) == local)
        #expect(await intelligence.calls == 0)
    }

}
