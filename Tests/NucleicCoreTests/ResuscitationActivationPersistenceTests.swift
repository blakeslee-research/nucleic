import Foundation
import GRDB
import Testing
import HydrangeaCore
import HydrangeaTransfer

@testable import HydrangeaNode
@testable import NucleicCore

/// The automatic failover commit boundary on real GRDB (`GRDBMetadataStore+Resuscitation`): one
/// transaction compares the resolved `(owner, generation)` with the expected stamp and, only on a
/// match, installs the arrival and exactly generation + 1. The contract is the port's doc comment
/// (`HydrangeaResuscitationActivationPersistence`).
@Suite("Resuscitation activation persistence — GRDB compare-and-set")
struct ResuscitationActivationPersistenceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let here = "host-A"
    private let owner = "host-B"

    private func makeProject() -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            defaultBackend: .claudeCode, worktreeBase: nil, setupScript: nil, setupPolicy: .warn,
            createdAt: now)
    }

    private func makeSession(projectID: ProjectID) -> Session {
        Session(
            id: .generate(), projectID: projectID, backend: .claudeCode, backendSessionID: "be-1",
            title: "original", status: .running, worktreePath: "/wt/x", branch: "nucleic/x",
            baseSHA: "abc123", model: "opus", effort: "high", lastSeq: 7,
            transcriptPath: "/t/x.jsonl", createdAt: now, updatedAt: now)
    }

    private func activation(
        _ sessionID: SessionID, in projectID: ProjectID, title: String = "Rescued"
    ) -> TransferDestinationActivation {
        let root = URL(fileURLWithPath: "/repos/demo")
        return TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: "resuscitate-\(sessionID.rawValue)", sourceDeviceID: owner,
                record: SessionTransferRecord(
                    sessionID: sessionID, backend: .claudeCode, backendSessionID: nil,
                    title: title, branch: "nucleic/rescued", baseSHA: "base",
                    model: nil, effort: nil, lastSeq: 9, createdAt: now, ownerGeneration: nil),
                project: TransferDestinationProject(
                    projectID: projectID, root: root, defaultBranch: "main",
                    worktreeBase: root.appendingPathComponent("worktrees"),
                    transcriptsRoot: root.appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: root.appendingPathComponent("rescued"),
                    branch: "nucleic/rescued", baseSHA: "base"),
                transcriptURL: root.appendingPathComponent("rescued.jsonl"),
                payloads: [], effectiveBackendSessionID: nil, nativeTranscriptPath: nil,
                revertEpoch: 0, stagedAt: now),
            status: .awaitingInput, activatedAt: now)
    }

    private func store() async throws -> (GRDBMetadataStore, Project) {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        return (store, project)
    }

    private func stamp(_ store: GRDBMetadataStore, _ id: SessionID) async throws -> SessionOwnership? {
        try await store.sessionOwnership(id: id, localDeviceID: here)
    }

    // MARK: Success

    @Test func commitsTheArrivalAndExactlyOneGenerationAboveTheTombstone() async throws {
        let (store, project) = try await store()
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        // This Mac moved the session to host-B earlier: a "Moved to" tombstone at generation 1.
        try await store.tombstoneSession(id: session.id, movedToDeviceID: owner, at: now)
        let expected = SessionOwnership(ownerDeviceID: owner, generation: 1)
        #expect(try await stamp(store, session.id) == expected)

        let claim = SessionOwnership.claim(by: here, over: expected)
        let committed = try await store.activateResuscitation(
            activation(session.id, in: project.id), expectedOwner: expected, claimingOwner: claim)

        #expect(committed)
        #expect(try await stamp(store, session.id) == SessionOwnership(ownerDeviceID: here, generation: 2))
        let row = try #require(try await store.loadSession(id: session.id))
        #expect(!row.archived)
        #expect(row.movedToDeviceID == nil)
        #expect(row.title == "Rescued")
        #expect(row.arrivedByResuscitation)
        #expect(try await store.sessionsOwnedElsewhere().isEmpty)
    }

    @Test func replacesARowAnotherDevicesFenceClaimSuperseded() async throws {
        let (store, project) = try await store()
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        // host-B claimed generation 2 over this Mac; a still-running controller then saved its
        // pre-demotion row over the tombstone, so the row reads live but the stamp names host-B.
        let theirs = SessionOwnership(ownerDeviceID: owner, generation: 2)
        _ = try await store.claimSession(id: session.id, theirs, localDeviceID: here, at: now)
        try await store.saveSession(session)
        #expect(try await store.sessionsOwnedElsewhere() == [session.id: owner])

        let committed = try await store.activateResuscitation(
            activation(session.id, in: project.id), expectedOwner: theirs,
            claimingOwner: SessionOwnership.claim(by: here, over: theirs))

        #expect(committed)
        #expect(try await stamp(store, session.id) == SessionOwnership(ownerDeviceID: here, generation: 3))
        #expect(try await store.loadSession(id: session.id)?.title == "Rescued")
        #expect(try await store.sessionsOwnedElsewhere().isEmpty)
    }

    // MARK: Lost races: no writes

    @Test func wrongOwnerLosesEvenWhenItsClaimWouldOutrank() async throws {
        let (store, project) = try await store()
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        try await store.tombstoneSession(id: session.id, movedToDeviceID: owner, at: now)
        let before = try await store.loadSession(id: session.id)

        // The election was run against host-C, but host-B has since taken the session: a stale
        // election must not leapfrog it, whatever the claim's generation.
        let stale = SessionOwnership(ownerDeviceID: "host-C", generation: 1)
        let committed = try await store.activateResuscitation(
            activation(session.id, in: project.id), expectedOwner: stale,
            claimingOwner: SessionOwnership.claim(by: here, over: stale))

        #expect(!committed)
        #expect(try await stamp(store, session.id) == SessionOwnership(ownerDeviceID: owner, generation: 1))
        #expect(try await store.loadSession(id: session.id) == before)
    }

    // MARK: Replay

    // MARK: Malformed claims
}
