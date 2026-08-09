import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

/// Pins the opt-in cloud lane's two halves: which SKU a Settings choice resolves to against a
/// given set of connected providers, and how the layered classifier reorders itself once that
/// lane exists — the bundled model still leads, but only at HIGH, and the cloud model takes over
/// the keyword heuristic's, AFM's, and the escalation's share of the decisions.
@Suite struct CloudPurposeClassifierTests {

    // MARK: Stubs

    private struct FixedModel: PurposeModelClassifying {
        let verdict: PurposeVerdict?
        func classify(prompt: String) async -> PurposeVerdict? { verdict }
    }

    /// Counts calls so a test can assert the cloud lane was skipped entirely, not merely
    /// out-voted — the difference between a prompt that stayed on this machine and one that
    /// didn't is the whole point of the setting.
    private final class CloudSpy: CloudPurposeClassifying, @unchecked Sendable {
        let model = CloudPurposeModel.luna
        let verdict: PurposeVerdict?
        private let lock = NSLock()
        private var _calls = 0
        private var _replyCalls = 0
        var calls: Int { lock.withLock { _calls } }
        var replyCalls: Int { lock.withLock { _replyCalls } }

        init(verdict: PurposeVerdict?) { self.verdict = verdict }

        func classify(prompt: String) async -> PurposeVerdict? {
            lock.withLock { _calls += 1 }
            return verdict
        }

        func classifyReply(prose: String) async -> PurposeVerdict? {
            lock.withLock { _replyCalls += 1 }
            return verdict
        }
    }

    private func cloudVerdict(_ purpose: PromptPurpose) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: .high, source: .cloud,
            reason: "gpt-5.6-luna: test cloud verdict")
    }

    // MARK: Lane resolution

    @Test func automaticPrefersLunaWhereverCodexIsConnected() {
        #expect(
            CloudPurposeClassifierMode.automatic.resolvedModel(
                connected: [.claudeCode, .codex]) == .luna)
        // `codexExec` is the same OpenAI account as `codex`, exactly as the router treats it.
        #expect(
            CloudPurposeClassifierMode.automatic.resolvedModel(connected: [.codexExec]) == .luna)
        #expect(
            CloudPurposeClassifierMode.automatic.resolvedModel(connected: [.claudeCode]) == .haiku)
    }

    @Test func pinnedLaneYieldsToTheOtherWhenItsProviderIsAbsent() {
        #expect(CloudPurposeClassifierMode.haiku.resolvedModel(connected: [.claudeCode]) == .haiku)
        #expect(CloudPurposeClassifierMode.haiku.resolvedModel(connected: [.codex]) == .luna)
        #expect(CloudPurposeClassifierMode.luna.resolvedModel(connected: [.claudeCode]) == .haiku)
    }

    @Test func laneStaysOffWithoutAConnectedProviderOrAnOptIn() {
        #expect(CloudPurposeClassifierMode.automatic.resolvedModel(connected: []) == nil)
        #expect(CloudPurposeClassifierMode.automatic.resolvedModel(connected: [.grok]) == nil)
        #expect(
            CloudPurposeClassifierMode.off.resolvedModel(connected: [.claudeCode, .codex]) == nil)
    }

    // MARK: Layering

    /// The decision this feature turns on: with the lane enabled, an unambiguous *keyword* match
    /// no longer ends the classification. Locally this exact prompt is a HIGH heuristic verdict
    /// that skips every model (`highHeuristicSkipsEveryModelLayer`).
    @Test func cloudLaneReplacesTheHighConfidenceHeuristic() async {
        let text = "Fix the typo and update the version in the README"
        #expect(HeuristicPurposeClassifier.classify(text).confidence == .high)
        let cloud = CloudSpy(verdict: cloudVerdict(.writing))
        let result = await LayeredPurposeClassifier.classify(
            text, modelClassifier: nil, cloud: cloud, intelligence: nil, escalation: nil)
        #expect(result.source == .cloud)
        #expect(result.purpose == .writing)
        #expect(cloud.calls == 1)
    }

    @Test func bundledClassifierStillLeadsAtHighConfidence() async {
        let local = PurposeVerdict(
            purpose: .review, confidence: .high, source: .custom, reason: "confident local model")
        let cloud = CloudSpy(verdict: cloudVerdict(.debugging))
        let result = await LayeredPurposeClassifier.classify(
            "Please consider the requested behavior across the application",
            modelClassifier: FixedModel(verdict: local), cloud: cloud,
            intelligence: nil, escalation: nil)
        #expect(result == local)
        #expect(cloud.calls == 0)
    }

    /// A MEDIUM local verdict is accepted on the all-local ladder and is *not* accepted here —
    /// "everything the purpose classifier can't call with high confidence" is the lane's job.
    @Test func anythingShortOfLocalHighGoesToTheCloud() async {
        let text = "Please consider the requested behavior across the application"
        let local = PurposeVerdict(
            purpose: .review, confidence: .medium, source: .custom, reason: "unsure local model")
        let cloud = CloudSpy(verdict: cloudVerdict(.planning))
        let routed = await LayeredPurposeClassifier.classify(
            text, modelClassifier: FixedModel(verdict: local), cloud: cloud,
            intelligence: nil, escalation: nil)
        #expect(routed.purpose == .planning)
        #expect(cloud.calls == 1)

        let localOnly = await LayeredPurposeClassifier.classify(
            text, modelClassifier: FixedModel(verdict: local), intelligence: nil, escalation: nil)
        #expect(localOnly == local)
    }

    /// The lane is best-effort: signed out, offline, or past its deadline, routing carries on
    /// through the layers it displaced rather than failing the send.
    @Test func anUnservedCloudCallFallsBackToTheLocalLayers() async {
        let text = "Fix the typo and update the version in the README"
        let cloud = CloudSpy(verdict: nil)
        let result = await LayeredPurposeClassifier.classify(
            text, modelClassifier: nil, cloud: cloud, intelligence: nil, escalation: nil)
        #expect(cloud.calls == 1)
        #expect(result == HeuristicPurposeClassifier.classify(text))
    }

    /// The one heuristic verdict the lane does *not* replace. No model below can answer with
    /// `adversarialReview` (it's outside `classifiable`), so asking one here wouldn't be a
    /// second opinion — it would quietly demote a stated adversarial pass to an ordinary review.
    @Test func adversarialFramingSurvivesTheCloudLane() async {
        let text = "Red team this session-resume design and tell me where it falls over"
        let cloud = CloudSpy(verdict: cloudVerdict(.review))
        let result = await LayeredPurposeClassifier.classify(
            text, modelClassifier: nil, cloud: cloud, intelligence: nil, escalation: nil)
        #expect(result.purpose == .adversarialReview)
        #expect(result.source == .heuristic)
        #expect(cloud.calls == 0)
    }

    /// A three-word draft carries no signal worth a network round trip — the length gate holds
    /// on the cloud ladder exactly as it does locally.
    @Test func shortDraftsNeverReachTheCloud() async {
        let cloud = CloudSpy(verdict: cloudVerdict(.backendImpl))
        let result = await LayeredPurposeClassifier.classify(
            "fix it", modelClassifier: nil, cloud: cloud, intelligence: nil, escalation: nil)
        #expect(cloud.calls == 0)
        #expect(result.source == .heuristic)
    }
}
