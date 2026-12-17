import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// `AppStore.previewIntelligence`, the host half of a remote rail's per-context preview. A remote
/// sends the pair the preview showed, so each answer must be exactly what the router resolves for
/// that context, one route per stop, and every refusal must come back correlated so the asking
/// rail stops waiting.
@MainActor
@Suite("Remote Intelligence preview", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct RemoteIntelligencePreviewTests {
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
        store.setConnectedProvidersForTesting([.claudeCode, .codex])
        return store
    }

    @Test func draftPreviewRoutesEveryStopForTheClassifiedPurpose() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let prompt = "The app crashes on launch with a nil unwrap in the settings loader, fix it"

        let answer = await store.previewIntelligence(
            WireIntelligencePreviewRequest(requestID: "r1", prompt: prompt))

        #expect(answer.requestID == "r1")
        #expect(answer.error == nil)
        // No cloud lane is connected for classification here, so the host classifies with the
        // shared heuristic, the same code the send path falls back to.
        let purpose = HeuristicPurposeClassifier.classify(prompt).purpose
        #expect(answer.purpose == purpose.rawValue)
        #expect(answer.routes.map(\.level) == IntelligenceLevel.allCases.map(\.rawValue))
        for level in IntelligenceLevel.allCases {
            let expected = store.routeRemote(purpose: purpose, level: level)
            let route = try #require(answer.route(level: level.rawValue))
            #expect(route.model == expected.model)
            #expect(route.effort == expected.effort)
            #expect(route.isAvailable == expected.isAvailable)
            #expect(route.purpose == purpose.rawValue)
        }
    }

    @Test func refusalsAreCorrelatedAndCarryNoRoutes() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let blank = await store.previewIntelligence(
            WireIntelligencePreviewRequest(requestID: "blank", prompt: "   \n"))
        #expect(blank.requestID == "blank")
        #expect(blank.routes.isEmpty)
        #expect(blank.error != nil)

        let unknown = await store.previewIntelligence(WireIntelligencePreviewRequest(
            requestID: "unknown", sessionID: SessionID(rawValue: "no-such-session")))
        #expect(unknown.requestID == "unknown")
        #expect(unknown.routes.isEmpty)
        #expect(unknown.error != nil)

        store.intelligenceRoutingEnabled = false
        let off = await store.previewIntelligence(
            WireIntelligencePreviewRequest(requestID: "off", prompt: "rename a variable"))
        #expect(off.requestID == "off")
        #expect(off.routes.isEmpty)
        #expect(off.error != nil)
    }

    @Test func capabilityFollowsTheRoutingSetting() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        #expect(store.capabilities.canPreviewIntelligence)
        store.intelligenceRoutingEnabled = false
        #expect(!store.capabilities.canPreviewIntelligence)
    }
}
