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
}
