import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import NucleicCore

@MainActor
@Suite(
    "Mesh dispatch rebalance", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride, .hostGitTestTrust)
struct MeshDispatchRebalanceTests {
    private let tick = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore(repo: GitTestRepo) -> AppStore {
        let tick = tick
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { tick })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { tick }
        ) { _ in
            ScriptedBackend { _, _ in }
        }
    }

    @Test("Node candidate batch preserves every app-owned eligibility gate")
    func nodeCandidateBatchPreservesEligibilityGates() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let eligible = try await store.createSession(
            in: project, title: "eligible", useWorktree: false, startRun: false,
            hydrangeaOriginDeviceID: "origin-eligible")
        _ = try await store.createSession(
            in: project, title: "missing-origin", useWorktree: false, startRun: false)
        let claimed = try await store.createSession(
            in: project, title: "claimed", useWorktree: false, startRun: false,
            hydrangeaOriginDeviceID: "origin-claimed")
        let archived = try await store.createSession(
            in: project, title: "archived", useWorktree: false, startRun: false,
            hydrangeaOriginDeviceID: "origin-archived")
        _ = try await store.createSession(
            in: project, title: "running", prompt: "busy", useWorktree: false,
            startRun: false, hydrangeaOriginDeviceID: "origin-running")
        let typing = try await store.createSession(
            in: project, title: "typing", useWorktree: false, startRun: false,
            hydrangeaOriginDeviceID: "origin-typing")
        _ = try await store.createSession(
            in: project, title: "autoship", useWorktree: false, autoShip: true,
            startRun: false, hydrangeaOriginDeviceID: "origin-autoship")

        try await store.setArchived(archived, true)
        store.composerTypingBySession[typing] = ComposerTypingState(
            sessionID: typing,
            deviceID: "phone",
            deviceName: "Phone",
            text: "draft",
            at: tick)
        await store.publishTransferClaims(HydrangeaTransferClaimSnapshot(
            sessionIDs: [claimed],
            revision: 1))

        let candidates = await store.nodeRebalanceCandidates()
        #expect(candidates.map(\.sessionID) == [eligible])
        #expect(candidates.first?.projectID == project.id)
        #expect(candidates.first?.originDeviceID == "origin-eligible")
    }

    @Test("Session diagnostics take the rebalance trio from the node, not from transfer claims")
    func sessionDiagnosticsSourceTheRebalanceTrioFromTheNode() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let managed = try await store.createSession(
            in: project, title: "managed", useWorktree: false, startRun: false,
            hydrangeaOriginDeviceID: "origin-managed")
        _ = store.hydrangeaNodeForStart(additionalListeners: [])

        // The node has evaluated nothing, so it holds no entry for this session and all three
        // fields report idle rather than stale bookkeeping.
        let idle = await store.hydrangeaSessionDiagnostics()
        #expect(idle.map(\.sessionID) == [managed])
        #expect(idle.first?.isRebalancing == false)
        #expect(idle.first?.lastRebalanceAttempt == nil)
        #expect(idle.first?.cooldownRemaining == 0)

        // A transfer claim is not a rebalance. The node's rebalancer owns the in-flight guard, so
        // an app-visible claim — the stand-in this field carried while the trio was being moved —
        // must no longer light it.
        await store.publishTransferClaims(HydrangeaTransferClaimSnapshot(
            sessionIDs: [managed],
            revision: 1))
        let claimed = await store.hydrangeaSessionDiagnostics()
        #expect(claimed.map(\.sessionID) == [managed])
        #expect(claimed.first?.isRebalancing == false)
        #expect(claimed.first?.lastRebalanceAttempt == nil)
        #expect(claimed.first?.cooldownRemaining == 0)
    }
}
