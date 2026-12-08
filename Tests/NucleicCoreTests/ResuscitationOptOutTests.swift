import Foundation
import Testing
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaNode

@testable import NucleicCore

/// AGENT_RESUSCITATION decision 5 (a per-project opt-out) and the "Resuscitated from" wording,
/// the ship tail of §10 item 2.
@Suite("Resuscitation opt-out and provenance")
struct ResuscitationOptOutPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: Advertising

    /// A peer's ledger drops a candidate the moment its owner republishes the summary without a
    /// stamp, so turning the opt-out on withdraws the offer rather than only blocking new ones.
    @Test func aConnectedPeerDropsACandidateWhoseStampWasWithdrawn() {
        func summary(stamped: Bool) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: SessionID(rawValue: "s1"), projectID: "p1", projectName: "P",
                backend: .claudeCode, status: .awaitingInput, title: "t", branch: "b",
                lastSeq: 1, diffStat: nil, updatedAt: now,
                ownership: stamped ? SessionOwnership(ownerDeviceID: "dev-A", generation: 1) : nil)
        }
        let known = [
            SessionID(rawValue: "s1"): HydrangeaResuscitationCandidate(
                summary: summary(stamped: true), observedAt: now)!
        ]
        let withdrawn = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "dev-A", connected: true, listed: true,
                sessions: [summary(stamped: false)])],
            known: known, now: now)
        #expect(withdrawn.removals == [SessionID(rawValue: "s1")])
        #expect(withdrawn.upserts.isEmpty)
    }

    // MARK: Wording

}

@Suite("Resuscitation opt-out persistence")
struct ResuscitationOptOutPersistenceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeProject(optedOut: Bool = false) -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            resuscitationOptOut: optedOut, defaultBackend: .claudeCode, worktreeBase: nil,
            setupScript: nil, setupPolicy: .warn, createdAt: now)
    }

}

@MainActor
@Suite("Resuscitation opt-out through the store", .serialized, .isolatedContainerSettings)
struct ResuscitationOptOutStoreTests {
    @Test func optingAProjectOutWithdrawsItsSessionsAndBlocksRebuildingThemHere() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let db = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        store.hydrangeaOwnerDeviceIDProvider.install("dev-A")
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(in: project, title: "rescuable-chat")

        // Rescuable by default: the stamp is published, and nothing blocks a rebuild here.
        #expect(!store.projectOptsOutOfResuscitation(project.id))
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership
            == .baseline(ownerDeviceID: "dev-A"))
        let candidate = HydrangeaResuscitationCandidate(
            summary: WireSessionSummary(
                sessionID: SessionID(rawValue: "peer-chat"), projectID: project.id.rawValue,
                projectName: "demo", backend: .claudeCode, status: .awaitingInput, title: "t",
                branch: "b", lastSeq: 0, diffStat: nil, updatedAt: Date(),
                ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1)),
            observedAt: Date())!
        #expect(await store.resuscitationEligibility(candidate) == .eligible)

        // Opting out stops advertising, persists, and blocks a rebuild of the project here.
        await store.setProjectResuscitationOptOut(project.id, optedOut: true)
        #expect(store.projectOptsOutOfResuscitation(project.id))
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership == nil)
        #expect(try await db.loadProjects().first { $0.id == project.id }?
            .resuscitationOptOut == true)
        #expect(await store.resuscitationEligibility(candidate) == .optedOut)

        // Turning it back on restores both.
        await store.setProjectResuscitationOptOut(project.id, optedOut: false)
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership
            == .baseline(ownerDeviceID: "dev-A"))
        #expect(await store.resuscitationEligibility(candidate) == .eligible)
    }
}
