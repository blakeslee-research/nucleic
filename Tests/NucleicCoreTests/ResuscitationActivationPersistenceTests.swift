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

    @Test func createsTheRowForAMirrorOnlyRescue() async throws {
        let (store, project) = try await store()
        let id = SessionID(rawValue: "mirror-only")
        #expect(try await store.loadSession(id: id) == nil)
        let expected = SessionOwnership(ownerDeviceID: owner, generation: 4)

        let committed = try await store.activateResuscitation(
            activation(id, in: project.id), expectedOwner: expected,
            claimingOwner: SessionOwnership.claim(by: here, over: expected))

        #expect(committed)
        #expect(try await stamp(store, id) == SessionOwnership(ownerDeviceID: here, generation: 5))
        let row = try #require(try await store.loadSession(id: id))
        #expect(row.projectID == project.id)
        #expect(row.status == .awaitingInput)
        #expect(row.arrivedByResuscitation)
        #expect(row.arrivedFromDeviceID == owner)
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

    @Test func wrongGenerationLosesAndWritesNothing() async throws {
        let (store, project) = try await store()
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        let theirs = SessionOwnership(ownerDeviceID: owner, generation: 3)
        _ = try await store.claimSession(id: session.id, theirs, localDeviceID: here, at: now)
        let before = try await store.loadSession(id: session.id)

        // The candidate was stamped at generation 2; the owner has moved on to 3.
        let old = SessionOwnership(ownerDeviceID: owner, generation: 2)
        let committed = try await store.activateResuscitation(
            activation(session.id, in: project.id), expectedOwner: old,
            claimingOwner: SessionOwnership.claim(by: here, over: old))

        #expect(!committed)
        #expect(try await stamp(store, session.id) == theirs)
        #expect(try await store.loadSession(id: session.id) == before)
    }

    @Test func aSessionThisMacAlreadyRunsIsNotRescuedOverItself() async throws {
        let (store, project) = try await store()
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)   // this host's own live row
        let before = try await store.loadSession(id: session.id)
        let expected = SessionOwnership(ownerDeviceID: owner, generation: 1)

        let committed = try await store.activateResuscitation(
            activation(session.id, in: project.id), expectedOwner: expected,
            claimingOwner: SessionOwnership.claim(by: here, over: expected))

        #expect(!committed)
        #expect(try await stamp(store, session.id) == .baseline(ownerDeviceID: here))
        #expect(try await store.loadSession(id: session.id) == before)
    }

    // MARK: Replay

    @Test func aReplayReturnsFalseAndTouchesNothing() async throws {
        let (store, project) = try await store()
        let id = SessionID(rawValue: "replayed")
        let expected = SessionOwnership(ownerDeviceID: owner, generation: 1)
        let claim = SessionOwnership.claim(by: here, over: expected)
        let first = activation(id, in: project.id)
        #expect(try await store.activateResuscitation(first, expectedOwner: expected, claimingOwner: claim))
        let committedRow = try await store.loadSession(id: id)

        // The same activation again, carrying edits the second attempt must not apply.
        let second = activation(id, in: project.id, title: "Second attempt")
        let replayed = try await store.activateResuscitation(
            second, expectedOwner: expected, claimingOwner: claim)

        #expect(!replayed)
        #expect(try await stamp(store, id) == claim)
        #expect(try await store.loadSession(id: id) == committedRow)
    }

    // MARK: Malformed claims

    @Test func aClaimThatIsNotExactlyOneAboveThrows() async throws {
        let (store, project) = try await store()
        let id = SessionID(rawValue: "malformed")
        let expected = SessionOwnership(ownerDeviceID: owner, generation: 2)
        for generation: UInt64 in [2, 4] {
            await #expect(throws: ResuscitationActivationError.invalidClaim) {
                try await store.activateResuscitation(
                    activation(id, in: project.id), expectedOwner: expected,
                    claimingOwner: SessionOwnership(ownerDeviceID: here, generation: generation))
            }
        }
        #expect(try await store.loadSession(id: id) == nil)
    }

    @Test func generationOverflowThrowsRatherThanWrapping() async throws {
        let (store, project) = try await store()
        let id = SessionID(rawValue: "overflow")
        let expected = SessionOwnership(ownerDeviceID: owner, generation: UInt64.max)
        await #expect(throws: ResuscitationActivationError.invalidClaim) {
            try await store.activateResuscitation(
                activation(id, in: project.id), expectedOwner: expected,
                claimingOwner: SessionOwnership(ownerDeviceID: here, generation: 0))
        }
        #expect(try await store.loadSession(id: id) == nil)
    }
}
