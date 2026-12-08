import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore
@testable import NucleicProjection

/// The `sessionSummaries()` pass shares one routing posture across its rows and memoizes the rail
/// inference on it, `wireSummary` infers the stop once for both the summary and the session facet,
/// and the facet codec builds its `JSONValue` in place. None of that may change a published byte.
///
/// How "before" is reproduced: the pre-change inference survives verbatim as
/// `AppStore.referenceClosestIntelligenceLevel` (five `routeRemote` calls against live state), the
/// pre-change `railIntelligenceLevel` body is copied below as `referenceRailLevel` on top of it,
/// and the pre-change facet encoding survives as `NucleicFacetCodec.roundTripEncode`. Those were
/// the only inputs to `wireSummary` the change touched; every other field still comes from the
/// same code. So a pass summary whose `routedLevel` and facet bytes match those references is the
/// summary the pre-change code published.
@MainActor
@Suite("Remote Intelligence level memo", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct RemoteIntelligenceLevelMemoTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        store.defaultModel = "sonnet"
        store.defaultEffort = "medium"
        store.defaultSupervisorModel = "fable-5"
        store.defaultSupervisorEffort = "max"
        return store
    }

    /// The pre-change `railIntelligenceLevel`, unmemoized.
    private func referenceRailLevel(_ store: AppStore, _ session: Session) -> Int? {
        if let recorded = session.routedLevel { return recorded }
        guard store.intelligenceRoutingEnabled,
              IntelligenceRouter.supportsInSessionRouting(on: session.backend),
              !OrchestrationMode.isOrchestra(session.effort),
              let model = session.model ?? store.defaultModel
        else { return nil }
        let effort = EffortLadder.clampedEffort(
            session.effort ?? store.defaultEffort ?? EffortLadder.fallbackEffort,
            for: model, codexPro: store.isCodexPro)
        return store.referenceClosestIntelligenceLevel(
            toModel: model,
            effort: effort,
            purpose: session.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general,
            backendLock: session.backend,
            anchoredAt: store.defaultIntelligenceLevel
        ).rawValue
    }

    // MARK: - Sweep inputs

    private static let models: [String] =
        IntelligenceRouter.routedModels.sorted() + ["opus", "sonnet", "mystery-model"]
    private static let efforts = ["low", "medium", "high", "xhigh", "max", EffortLadder.proEffort]
    private static let backends: [BackendID] = [.claudeCode, .codex, .codexExec, .grok, .opencode]

    // MARK: - closestIntelligenceLevel

    /// Every (purpose × anchor) of the matrix against every routed model, a few aliases, the
    /// effort ladder and each backend lane, routed in-lane and off-lane. One shared posture, so
    /// the second lookup of each key is a memo hit and must still agree with the reference.
    @Test func memoizedInferenceMatchesTheReferenceAcrossTheMatrix() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let posture = AppStore.RailRoutingPosture(store)
        var keys = 0
        for purpose in PromptPurpose.allCases {
            for anchor in IntelligenceLevel.allCases {
                for backend in Self.backends {
                    for model in Self.models {
                        for effort in Self.efforts {
                            let reference = store.referenceClosestIntelligenceLevel(
                                toModel: model, effort: effort, purpose: purpose,
                                backendLock: backend, anchoredAt: anchor)
                            for _ in 0..<2 {
                                let memoized = store.closestIntelligenceLevel(
                                    toModel: model, effort: effort, purpose: purpose,
                                    backendLock: backend, anchoredAt: anchor, posture: posture)
                                #expect(
                                    memoized == reference,
                                    "\(purpose) \(anchor) \(backend) \(model) \(effort)")
                            }
                            #expect(
                                store.closestIntelligenceLevel(
                                    toModel: model, effort: effort, purpose: purpose,
                                    backendLock: backend, anchoredAt: anchor) == reference)
                            keys += 1
                        }
                    }
                }
            }
        }
        // Every key was computed once and then served from the memo.
        #expect(posture.closest.count == keys)
    }

    // MARK: - sessionSummaries
}

/// `NucleicFacetCodec.encode` builds in place what `roundTripEncode` serializes and parses.
@Suite("Facet codec in-place build", .hostGitTestTrust)
struct NucleicFacetCodecDirectBuildTests {
}
