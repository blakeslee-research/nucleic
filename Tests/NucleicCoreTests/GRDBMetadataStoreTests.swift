import Foundation
import GRDB
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTransfer

@testable import HydrangeaNode
@testable import NucleicCore

// `.isolatedContainerSettings`: `controllerPersistsThroughPipeline` starts a SessionController
// turn, whose spawn gate reads ContainerServiceSettings — pin it to a clean task-local suite.
@Suite("GRDBMetadataStore — in-memory SQLite", .isolatedContainerSettings)
struct GRDBMetadataStoreTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    func makeProject() -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo",
            defaultBranch: "main", defaultBackend: .claudeCode,
            worktreeBase: nil, setupScript: "npm install", setupPolicy: .warn, createdAt: now)
    }

    func makeSession(projectID: ProjectID) -> Session {
        Session(
            id: .generate(), projectID: projectID, backend: .claudeCode,
            backendSessionID: "be-1", title: "fix bug", status: .running,
            worktreePath: "/wt/x", branch: "nucleic/fix-bug", baseSHA: "abc123",
            model: "opus", effort: "high", lastSeq: 7, transcriptPath: "/t/x.jsonl",
            diffStat: DiffStat(filesChanged: 2, added: 10, removed: 3), ahead: 1, behind: 0,
            createdAt: now, updatedAt: now)
    }

    @Test func nvrsionActiveGate() {
        // A control-located repo with nvrsion on and the shared container → active.
        let controlPath = (ProjectCloner.controlBase as NSString).appendingPathComponent("demo")
        var control = Project(
            id: .generate(), name: "demo", rootPath: controlPath, defaultBranch: "main",
            nvrsion: ProjectNvrsion(enabled: true), createdAt: now)
        #expect(control.isNucleicControlled)
        #expect(control.usesSharedControlContainer)
        #expect(control.nvrsionActive)

        // Disabled → not active.
        control.nvrsion = ProjectNvrsion(enabled: false)
        #expect(!control.nvrsionActive)

        // Enabled but per-session containers (no shared container) → not active in v0.
        control.nvrsion = ProjectNvrsion(enabled: true)
        control.sandbox = ProjectSandbox(enabled: true, perSessionContainers: true)
        #expect(!control.usesSharedControlContainer)
        #expect(!control.nvrsionActive)

        // A non-control repo is never nvrsion-active, even with the flag on.
        let outside = Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            nvrsion: ProjectNvrsion(enabled: true), createdAt: now)
        #expect(!outside.isNucleicControlled)
        #expect(!outside.nvrsionActive)
    }

    @Test func shipDestinationResolutionPrecedence() {
        var project = makeProject()  // defaultBranch == "main", no autoship override
        var session = makeSession(projectID: project.id)

        // No overrides, no parentRef → the project root repo's default branch.
        session.parentRef = nil
        #expect(session.shipDestination(in: project) == .merge(GitRef("main")))

        // A nested child (parentRef set, no overrides) ships into its parent branch.
        session.parentRef = "nucleic/parent"
        #expect(session.shipDestination(in: project) == .merge(GitRef("nucleic/parent")))

        // A project autoship branch overrides the parentRef fallback.
        project.autoShipBranch = GitRef("staging")
        #expect(session.shipDestination(in: project) == .merge(GitRef("staging")))

        // A per-session override beats the project setting; blank/whitespace is ignored.
        session.shipBranch = "  "
        #expect(session.shipDestination(in: project) == .merge(GitRef("staging")))
        session.shipBranch = "release"
        #expect(session.shipDestination(in: project) == .merge(GitRef("release")))
    }

    @Test func sessionUpsertAndLoad() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        var session = makeSession(projectID: project.id)
        try await store.saveSession(session)

        let loaded = try await store.loadSession(id: session.id)
        #expect(loaded == session)
        #expect(loaded?.model == "opus")
        #expect(loaded?.effort == "high")  // v2 migration column

        #expect(loaded?.lastTurnDisposition == nil)  // v8 migration column, default null
        #expect(loaded?.archivedAt == nil)  // v16 migration column, default null
        #expect(loaded?.spawnedBySessionID == nil)  // v25 migration column, default null
        #expect(loaded?.rootSpawnedBySessionID == nil)  // v26 migration column, default null
        #expect(loaded?.orchestraSequence == nil)  // v39 migration column, default null
        #expect(loaded?.orchestraBatch == nil)  // v40 migration column, default null
        #expect(loaded?.keywords == nil)  // v31 migration column, default null
        #expect(loaded?.contextSwitchMuted == false)  // v37 migration column, default false
        #expect(loaded?.fastMode == false)  // v59 migration column, default false

        // Upsert: change status + lastSeq + diffstat + disposition + archive stamp.
        session.status = .finished
        session.lastSeq = 42
        session.diffStat = DiffStat(filesChanged: 3, added: 20, removed: 5)
        session.lastTurnDisposition = .completed
        session.archived = true
        session.archivedAt = now.addingTimeInterval(3600)
        session.spawnedBySessionID = SessionID(rawValue: "supervisor-1")
        session.rootSpawnedBySessionID = SessionID(rawValue: "root-1")
        session.orchestraSequence = OrchestraSequencePlacement(
            id: "sequence-1", name: "inspect then build", purpose: "ordered handoff",
            step: 2, count: 3, dependsOnWorkerID: SessionID(rawValue: "worker-1"))
        session.orchestraBatch = OrchestraBatchPlacement(
            id: "batch-1", name: "implementation", purpose: "independent edits")
        session.keywords = "auth, login, session"
        session.contextSwitchMuted = true
        session.fastMode = true
        try await store.saveSession(session)

        let reloaded = try await store.loadSession(id: session.id)
        #expect(reloaded?.keywords == "auth, login, session")  // v31 round-trip
        #expect(reloaded?.fastMode == true)  // v59 round-trip
        #expect(reloaded?.status == .finished)
        #expect(reloaded?.lastSeq == 42)
        #expect(reloaded?.diffStat == DiffStat(filesChanged: 3, added: 20, removed: 5))
        #expect(reloaded?.lastTurnDisposition == .completed)  // v8 round-trip
        #expect(reloaded?.archivedAt == now.addingTimeInterval(3600))  // v16 round-trip
        #expect(reloaded?.spawnedBySessionID == SessionID(rawValue: "supervisor-1"))  // v25 round-trip
        #expect(reloaded?.rootSpawnedBySessionID == SessionID(rawValue: "root-1"))  // v26 round-trip
        #expect(reloaded?.orchestraSequence == OrchestraSequencePlacement(
            id: "sequence-1", name: "inspect then build", purpose: "ordered handoff",
            step: 2, count: 3, dependsOnWorkerID: SessionID(rawValue: "worker-1")))
        #expect(reloaded?.orchestraBatch == OrchestraBatchPlacement(
            id: "batch-1", name: "implementation", purpose: "independent edits"))
        #expect(reloaded?.contextSwitchMuted == true)  // v37 round-trip
        // Still a single row.
        #expect(try await store.loadSessions(projectID: project.id).count == 1)
    }

    @Test func ordinarySessionSaveCannotRewriteHydrangeaOriginColumn() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        var session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        try await store.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue, originDeviceID: "origin-authoritative"))

        session.hydrangeaOriginDeviceID = nil
        try await store.saveSession(session)
        #expect(try await store.loadSession(id: session.id)?.hydrangeaOriginDeviceID
            == "origin-authoritative")

        session.hydrangeaOriginDeviceID = "origin-stale-cache"
        try await store.saveSession(session)
        #expect(try await store.loadSession(id: session.id)?.hydrangeaOriginDeviceID
            == "origin-authoritative")
    }

    @Test func ordinarySessionSaveCannotChangeReconciledAttributionDocument() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-origin-pin-\(UUID().uuidString)",
                isDirectory: true)
        let suite = "hydrangea-origin-pin-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("keep-domain", forKey: "fixture-sentinel")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        var session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        try await store.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue, originDeviceID: "origin-authoritative"))
        let adapter = HydrangeaLegacyPersistenceAdapter(
            database: store,
            verifyingDefaults: HydrangeaVerifyingUserDefaults(
                defaults: defaults, persistentDomainName: suite),
            pairedDevicesURL: root.appendingPathComponent("paired-devices.json"))
        let nodeDocument = FileHydrangeaDocumentStore<[HydrangeaLegacySessionAttribution]>(
            url: root.appendingPathComponent("session-attribution.json"))

        func reconcile() async throws {
            let bytes = try #require(await adapter.readDocument(for: .sessionAttribution))
            try await nodeDocument.write(JSONDecoder().decode(
                [HydrangeaLegacySessionAttribution].self, from: bytes))
        }

        try await reconcile()
        let expected = try #require(await nodeDocument.read())
        session.hydrangeaOriginDeviceID = nil
        try await store.saveSession(session)
        try await reconcile()
        #expect(try await nodeDocument.read() == expected)

        session.hydrangeaOriginDeviceID = "origin-stale-cache"
        try await store.saveSession(session)
        try await reconcile()
        #expect(try await nodeDocument.read() == expected)
    }

    /// The retire obligation lands with the row delete and outlives both the row and its project
    /// — including across a reopen, which is what a crash between delete and retire looks like.
    @Test func deletingASessionRecordsItsHydrangeaRetirementDurably() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("retire-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let project = makeProject()
        let kept = makeSession(projectID: project.id)
        let deleted = makeSession(projectID: project.id)
        let input = HydrangeaService.ProjectInput(
            uuid: UUID(), displayName: project.name, rootPath: project.rootPath,
            defaultBranch: "main")
        let pending = HydrangeaPendingRetirement(
            sessionID: deleted.id, project: input, createdAt: Date(timeIntervalSince1970: 1_000))
        do {
            let store = try GRDBMetadataStore(path: path)
            try await store.saveProject(project)
            try await store.saveSession(kept)
            try await store.saveSession(deleted)
            try await store.deleteSession(id: kept.id)
            try await store.deleteSession(id: deleted.id, retiring: pending)
            try await store.deleteProject(id: project.id)
            #expect(try await store.loadSession(id: deleted.id) == nil)
        }
        let reopened = try GRDBMetadataStore(path: path)
        // A plain delete records nothing; the retiring one survives its row and project.
        #expect(try await reopened.pendingHydrangeaRetirements() == [pending])
        try await reopened.clearHydrangeaRetirement(sessionID: deleted.id)
        #expect(try await reopened.pendingHydrangeaRetirements().isEmpty)
    }

    @Test func persistsToDiskFileAndReopens() async throws {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-db-\(UUID().uuidString)")
        let path = (dir as NSString).appendingPathComponent("nucleic.sqlite")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let project = makeProject()
        let session = makeSession(projectID: project.id)
        do {
            let store = try GRDBMetadataStore(path: path)
            try await store.saveProject(project)
            try await store.saveSession(session)
        }
        // Reopen a fresh handle on the same file — data survives.
        let reopened = try GRDBMetadataStore(path: path)
        #expect(try await reopened.loadSession(id: session.id) == session)
    }

    // MARK: - Session transfer (v23)

    @Test func transferLockRejectsSecondActiveForSameSession() async throws {
        // The UNIQUE-while-active guard needs real FK/constraint enforcement — use a disk path.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-xfer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBMetadataStore(path: dir.appendingPathComponent("db.sqlite").path)
        let sid = SessionID.generate()
        try await store.beginTransfer(SessionTransferLock(
            transferID: "a", sessionID: sid, direction: .outbound, peerDeviceID: "B",
            state: .offering, createdAt: now, updatedAt: now))

        // A second active transfer for the SAME session is rejected.
        await #expect(throws: SessionTransferConflict(sessionID: sid)) {
            try await store.beginTransfer(SessionTransferLock(
                transferID: "b", sessionID: sid, direction: .outbound, peerDeviceID: "C",
                state: .offering, createdAt: now, updatedAt: now))
        }

        // Once the first completes (terminal), a new transfer for the session is allowed.
        try await store.updateTransferState(transferID: "a", to: .committed, at: now)
        try await store.beginTransfer(SessionTransferLock(
            transferID: "c", sessionID: sid, direction: .outbound, peerDeviceID: "D",
            state: .offering, createdAt: now, updatedAt: now))
        #expect(try await store.activeTransfer(sessionID: sid)?.transferID == "c")
    }

    @Test func activateTransferredSessionIsAtomicAndIdempotent() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        var session = makeSession(projectID: project.id)
        session.hydrangeaOriginDeviceID = "origin-transfer"
        let sid = session.id
        try await store.beginTransfer(SessionTransferLock(
            transferID: "x", sessionID: sid, direction: .inbound, peerDeviceID: "A",
            state: .ready, createdAt: now, updatedAt: now))

        // Activate: inserts the session row AND flips the lock to activated, atomically.
        try await store.activateTransferredSession(session, transferID: "x")
        #expect(try await store.loadSession(id: sid) != nil)
        #expect(try await store.loadSession(id: sid)?.hydrangeaOriginDeviceID == "origin-transfer")
        #expect(try await store.transfer(transferID: "x")?.state == .activated)
        #expect(try await store.activeTransfer(sessionID: sid) == nil)  // no longer active

        // A re-delivered commit is a no-op that still succeeds (idempotent).
        try await store.activateTransferredSession(session, transferID: "x")
        #expect(try await store.loadSessions(projectID: project.id).count == 1)
    }

    // MARK: - Session owner fence (v54)

    @Test func claimIsACompareAndSetThatOrdinarySavesCannotUndo() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        var session = makeSession(projectID: project.id)
        try await store.saveSession(session)

        let claim = SessionOwnership(ownerDeviceID: "host-B", generation: 2)
        let claimedAt = now.addingTimeInterval(30)
        #expect(
            try await store.claimSession(
                id: session.id, claim, localDeviceID: "host-A", at: claimedAt) == claim)
        // Superseded: tombstoned in the same write.
        let demoted = try #require(try await store.loadSession(id: session.id))
        #expect(demoted.archived)
        #expect(demoted.movedToDeviceID == "host-B")
        #expect(demoted.movedAt == claimedAt)
        // A stale claim is refused and the stored stamp returned.
        let stale = SessionOwnership(ownerDeviceID: "host-C", generation: 2)
        #expect(
            try await store.claimSession(
                id: session.id, stale, localDeviceID: "host-A", at: now) == claim)

        // A still-running controller saves its pre-demotion row over the tombstone. The stamp
        // survives, so the session still counts as owned elsewhere.
        session.title = "still saving"
        try await store.saveSession(session)
        #expect(try await store.loadSession(id: session.id)?.movedToDeviceID == nil)
        #expect(try await store.sessionOwnership(id: session.id, localDeviceID: "host-A") == claim)
        #expect(try await store.sessionsOwnedElsewhere() == [session.id: "host-B"])
        #expect(
            try await store.claimSession(
                id: SessionID(rawValue: "missing"), claim, localDeviceID: "host-A", at: now) == nil)
    }

    @Test func recordingAnotherHostsNewerStampDoesNotTombstone() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        try await store.tombstoneSession(
            id: session.id, movedToDeviceID: "host-B", at: now.addingTimeInterval(60))
        let claim = SessionOwnership(ownerDeviceID: "host-C", generation: 2)
        _ = try await store.claimSession(
            id: session.id, claim, localDeviceID: "host-A", at: now.addingTimeInterval(90))
        // The row was already host-B's tombstone; the claim moves the stamp, not the tombstone.
        #expect(try await store.loadSession(id: session.id)?.movedToDeviceID == "host-B")
        #expect(try await store.loadSession(id: session.id)?.movedAt == now.addingTimeInterval(60))
        #expect(try await store.sessionOwnership(id: session.id, localDeviceID: "host-A") == claim)
    }

    @Test func reclaimingASessionThisHostMovedAwayResolvesHere() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        // It moved to host-B, which then died; this host resuscitates it.
        try await store.tombstoneSession(id: session.id, movedToDeviceID: "host-B", at: now)
        let claim = SessionOwnership(ownerDeviceID: "host-A", generation: 2)
        #expect(
            try await store.claimSession(
                id: session.id, claim, localDeviceID: "host-A", at: now) == claim)
        #expect(try await store.sessionOwnership(id: session.id, localDeviceID: "host-A") == claim)
        #expect(try await store.sessionsOwnedElsewhere().isEmpty)
        // The tombstone stays until reconstruction re-activates the row.
        #expect(try await store.loadSession(id: session.id)?.movedToDeviceID == "host-B")
    }

    @Test func tombstoneHandsOwnershipToTheDestination() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        // This host claimed the session (a resuscitation), then moved it on cooperatively.
        let claim = SessionOwnership(ownerDeviceID: "host-A", generation: 3)
        _ = try await store.claimSession(id: session.id, claim, localDeviceID: "host-A", at: now)
        try await store.tombstoneSession(
            id: session.id, movedToDeviceID: "host-B", at: now.addingTimeInterval(60))
        #expect(
            try await store.sessionOwnership(id: session.id, localDeviceID: "host-A")
                == SessionOwnership(ownerDeviceID: "host-B", generation: 3))
    }

    private func arrival(
        _ sessionID: SessionID, in projectID: ProjectID, ownerGeneration: UInt64?
    ) -> TransferDestinationActivation {
        let root = URL(fileURLWithPath: "/repos/demo")
        return TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: "transfer-\(UUID().uuidString)", sourceDeviceID: "host-B",
                record: SessionTransferRecord(
                    sessionID: sessionID, backend: .claudeCode, backendSessionID: nil,
                    title: "Transferred", branch: "nucleic/transferred", baseSHA: "base",
                    model: nil, effort: nil, lastSeq: 0, createdAt: now,
                    ownerGeneration: ownerGeneration),
                project: TransferDestinationProject(
                    projectID: projectID, root: root, defaultBranch: "main",
                    worktreeBase: root.appendingPathComponent("worktrees"),
                    transcriptsRoot: root.appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: root.appendingPathComponent("transferred"),
                    branch: "nucleic/transferred", baseSHA: "base"),
                transcriptURL: root.appendingPathComponent("transferred.jsonl"),
                payloads: [], effectiveBackendSessionID: nil, nativeTranscriptPath: nil,
                revertEpoch: 0, stagedAt: now),
            status: .idle, activatedAt: now)
    }

    @Test func resuscitationCandidatesUpsertAndRemove() async throws {
        let store = try GRDBMetadataStore(path: nil)
        func candidate(_ id: String, lastSeq: UInt64) -> HydrangeaResuscitationCandidate {
            HydrangeaResuscitationCandidate(
                summary: WireSessionSummary(
                    sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "P",
                    backend: .claudeCode, status: .awaitingInput, title: id, branch: "b",
                    lastSeq: lastSeq, diffStat: nil, updatedAt: now,
                    ownership: SessionOwnership(ownerDeviceID: "host-B", generation: 1)),
                observedAt: now)!
        }
        var changes = HydrangeaResuscitationLedger.Changes()
        changes.upserts = [candidate("s1", lastSeq: 1), candidate("s2", lastSeq: 1)]
        try await store.applyResuscitationCandidateChanges(changes)
        #expect(Set(try await store.resuscitationCandidates().map(\.sessionID.rawValue)) == ["s1", "s2"])

        changes = HydrangeaResuscitationLedger.Changes()
        changes.upserts = [candidate("s1", lastSeq: 5)]
        changes.removals = [SessionID(rawValue: "s2")]
        try await store.applyResuscitationCandidateChanges(changes)
        let stored = try await store.resuscitationCandidates()
        #expect(stored == [candidate("s1", lastSeq: 5)])
    }

    @Test func sessionReturningToAMacItLeftReplacesItsMovedTombstone() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let session = makeSession(projectID: project.id)
        try await store.saveSession(session)
        // The session left this Mac for host-B: its row here is now a "Moved to" tombstone.
        try await store.tombstoneSession(
            id: session.id, movedToDeviceID: "host-B", at: now.addingTimeInterval(60))

        // It comes back from host-B.
        var returning = session
        returning.status = .awaitingInput
        returning.title = "fix bug, continued on host-B"
        returning.arrivedFromDeviceID = "host-B"
        returning.arrivedAt = now.addingTimeInterval(120)
        try await store.beginTransfer(SessionTransferLock(
            transferID: "back", sessionID: session.id, direction: .inbound, peerDeviceID: "host-B",
            state: .ready, createdAt: now, updatedAt: now))
        try await store.activateTransferredSession(returning, transferID: "back")

        let loaded = try #require(try await store.loadSession(id: session.id))
        #expect(loaded.archived == false)
        #expect(loaded.movedToDeviceID == nil)
        #expect(loaded.title == "fix bug, continued on host-B")
        #expect(loaded.arrivedFromDeviceID == "host-B")
        #expect(try await store.transfer(transferID: "back")?.state == .activated)
        #expect(try await store.loadSessions(projectID: project.id).count == 1)
    }

}

/// HYDRANGEA_MATERIALIZATION §5.2/§6 (persistence half): the durable idempotency surface a
/// dispatched acquisition and a dispatched start are keyed on.
///
/// Every one of these is about a crash or a duplicate, so they are all written as "do it twice"
/// or "do it with a different payload under the same key" — the two shapes the network actually
/// produces.
@Suite("GRDBMetadataStore — Hydrangea materialization journal", .isolatedContainerSettings)
struct GRDBMetadataStoreHydrangeaMaterializationTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!

    private func makeProject(_ name: String = "materialized") -> Project {
        Project(
            id: .generate(), name: name, rootPath: "/repos/\(name)", defaultBranch: "main",
            defaultBackend: .claudeCode, worktreeBase: nil, setupScript: nil, setupPolicy: .warn,
            createdAt: now)
    }

    private func makePin(headTip: String = String(repeating: "a", count: 40))
        -> HydrangeaMaterializationPin
    {
        HydrangeaMaterializationPin(
            sourceDeviceID: "host-A", projectUUID: projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .history, writerDeviceID: "host-A",
                manifestID: "history-1", ownerGeneration: 1, snapshotSeq: 3),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: .worktreeSnapshot, writerDeviceID: "host-A",
                manifestID: "root-1", ownerGeneration: 1, snapshotSeq: 4),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: headTip)],
            headBranch: "main", headTipSHA: headTip)
    }

    private func makeRecord(
        digest: String = "digest-1", requestID: String = "acq-1",
        phase: HydrangeaAcquisitionJournalPhase = .staging,
        pin: HydrangeaMaterializationPin? = nil, originProjectID: ProjectID? = nil,
        adoptedExistingProject: Bool = false
    ) -> HydrangeaProjectAcquisitionRecord {
        HydrangeaProjectAcquisitionRecord(
            sourceDeviceID: "host-A", acquisitionRequestID: requestID, payloadDigest: digest,
            phase: phase, stagingPath: "/staging/\(requestID)",
            adoptedExistingProject: adoptedExistingProject,
            originProjectID: originProjectID ?? ProjectID(rawValue: projectUUID.uuidString),
            sourceProjectUUID: projectUUID, pin: pin ?? makePin(), createdAt: now, updatedAt: now)
    }

    private func makeAppliedPin(
        localProjectID: ProjectID, pin: HydrangeaMaterializationPin? = nil
    ) -> HydrangeaAppliedProjectPinRecord {
        let pin = pin ?? makePin()
        return HydrangeaAppliedProjectPinRecord(
            localProjectID: localProjectID, sourceProjectUUID: projectUUID,
            sourceDeviceID: "host-A", historyManifestID: pin.history.manifestID,
            rootCheckoutManifestID: pin.rootCheckout.manifestID, pin: pin,
            commonGitDirectory: "/repos/materialized/.git",
            promisedCommitSHAs: [pin.headTipSHA],
            promisedTreeSHAs: [String(repeating: "b", count: 40)], verifiedAt: now)
    }

    // MARK: - Project insert

    /// `insertProjectIfAbsent` exists because `saveProject` upserts: an acquisition that adopted
    /// an existing local project must never overwrite the user's own name, root path, or
    /// settings with the origin's copy of them.
    @Test func insertingAProjectNeverOverwritesTheLocalRow() async throws {
        let store = try GRDBMetadataStore(path: nil)
        var local = makeProject("local-name")
        #expect(try await store.insertProjectIfAbsent(local) == true)

        let origin = Project(
            id: local.id, name: "origin-name", rootPath: "/elsewhere/origin",
            defaultBranch: "trunk", defaultBackend: .codex, worktreeBase: "/wt",
            setupScript: "make", setupPolicy: .warn, createdAt: now)
        #expect(try await store.insertProjectIfAbsent(origin) == false)

        let loaded = try #require(try await store.loadProjects().first(where: { $0.id == local.id }))
        #expect(loaded.name == "local-name")
        #expect(loaded.rootPath == "/repos/local-name")
        #expect(loaded.defaultBranch == "main")
        // And the ordinary upsert still updates, which is why the two must stay distinct.
        local.name = "renamed-by-user"
        try await store.saveProject(local)
        #expect(
            try await store.loadProjects().first(where: { $0.id == local.id })?.name
                == "renamed-by-user")
    }

    // MARK: - Acquisition journal

    /// Reserving twice with the same key returns the *stored* row — a retry reads its own
    /// history rather than restarting — and a differing digest is refused outright.
    @Test func reservingAnAcquisitionIsCompareAndInsert() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let first = try await store.reserveHydrangeaAcquisition(makeRecord())
        #expect(first.phase == .staging)
        #expect(first.stagingPath == "/staging/acq-1")

        _ = try await store.advanceHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", to: .objectsVerified,
            stagingPath: nil, finalPath: nil, localProjectID: nil, at: now.addingTimeInterval(1))

        // A replay of the identical request sees where it got to, not a fresh row.
        let replay = try await store.reserveHydrangeaAcquisition(makeRecord())
        #expect(replay.phase == .objectsVerified)
        #expect(replay.createdAt == first.createdAt)

        // Same key, different content: the request is a different request wearing an old name.
        await #expect(
            throws: HydrangeaDurableRequestError.digestConflict(
                key: "host-A/acq-1", stored: "digest-1", offered: "digest-2")
        ) {
            _ = try await store.reserveHydrangeaAcquisition(makeRecord(digest: "digest-2"))
        }
        // The refusal changed nothing.
        let after = try #require(
            try await store.hydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-1"))
        #expect(after.payloadDigest == "digest-1")
        #expect(after.phase == .objectsVerified)

        // The key is the *pair*: another device may use the same request ID.
        #expect(
            try await store.hydrangeaAcquisition(
                sourceDeviceID: "host-B", acquisitionRequestID: "acq-1") == nil)
    }

    /// The journal is a ladder. A late-arriving advance from a retried attempt must not walk a
    /// row backwards, and nothing leaves a terminal phase.
    @Test func advancingAnAcquisitionIsMonotonicAndPreservesReservedFields() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaAcquisition(makeRecord())
        let projectID = ProjectID.generate()

        _ = try await store.advanceHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", to: .objectsVerified,
            stagingPath: nil, finalPath: nil, localProjectID: nil, at: now.addingTimeInterval(1))
        let reserved = try await store.advanceHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", to: .destinationReserved,
            stagingPath: nil, finalPath: "/repos/final", localProjectID: projectID,
            at: now.addingTimeInterval(2))
        #expect(reserved.finalPath == "/repos/final")
        #expect(reserved.localProjectID == projectID)

        // An advance that supplies nothing keeps what an earlier phase reserved.
        let renamed = try await store.advanceHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", to: .renamed,
            stagingPath: nil, finalPath: nil, localProjectID: nil, at: now.addingTimeInterval(3))
        #expect(renamed.finalPath == "/repos/final")
        #expect(renamed.localProjectID == projectID)
        #expect(renamed.stagingPath == "/staging/acq-1")

        await #expect(
            throws: HydrangeaDurableRequestError.nonMonotonicPhase(
                from: .renamed, to: .objectsVerified)
        ) {
            _ = try await store.advanceHydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", to: .objectsVerified,
                stagingPath: nil, finalPath: nil, localProjectID: nil,
                at: now.addingTimeInterval(4))
        }
        await #expect(
            throws: HydrangeaDurableRequestError.unknownAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "missing")
        ) {
            _ = try await store.advanceHydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "missing", to: .renamed,
                stagingPath: nil, finalPath: nil, localProjectID: nil, at: now)
        }
    }

    /// Finishing is idempotent and terminal: a duplicate arrival cannot relabel a completed
    /// acquisition, and a failed one cannot be quietly re-run into success under the same key.
    @Test func finishingAnAcquisitionIsTerminalAndIdempotent() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaAcquisition(makeRecord(requestID: "acq-fail"))
        let failed = try await store.finishHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-fail", acquisition: nil,
            localProjectID: nil, finalPath: nil, terminalError: "objects unreachable",
            at: now.addingTimeInterval(5))
        #expect(failed.phase == .failed)
        #expect(failed.terminalError == "objects unreachable")

        let refinished = try await store.finishHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-fail", acquisition: .materialized,
            localProjectID: .generate(), finalPath: "/repos/sneaky", terminalError: nil,
            at: now.addingTimeInterval(6))
        #expect(refinished == failed)

        await #expect(throws: (any Error).self) {
            _ = try await store.advanceHydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-fail", to: .registered,
                stagingPath: nil, finalPath: nil, localProjectID: nil, at: now)
        }
    }

    /// Boot recovery's whole input: the rows that began and did not finish. A terminal row is
    /// invisible to it, or every restart would re-run completed work.
    @Test func onlyUnfinishedAcquisitionsAreRecovered() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaAcquisition(makeRecord(requestID: "acq-open"))
        _ = try await store.reserveHydrangeaAcquisition(
            makeRecord(digest: "digest-2", requestID: "acq-closed"))
        _ = try await store.finishHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-closed", acquisition: nil,
            localProjectID: nil, finalPath: nil, terminalError: "gave up", at: now)

        let unfinished = try await store.unfinishedHydrangeaAcquisitions()
        #expect(unfinished.map(\.acquisitionRequestID) == ["acq-open"])
        #expect(unfinished.first?.pin == makePin())
    }

    // MARK: - Registration transaction

    /// The registration is all-or-nothing, and a lost race reports the loss rather than
    /// half-registering: a destination that is registered but unprovable is the one state the
    /// caller cannot repair by guesswork.
    @Test func registrationIsOneTransactionAndReportsALostRace() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaAcquisition(makeRecord())
        let project = makeProject()
        let registration = HydrangeaMaterializedRegistration(
            project: project,
            binding: HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: projectUUID,
                sourceDeviceID: "host-A", createdAt: now),
            appliedPin: makeAppliedPin(localProjectID: project.id), sourceDeviceID: "host-A",
            acquisitionRequestID: "acq-1", acquisition: .materialized,
            finalPath: "/repos/materialized", at: now.addingTimeInterval(7))

        let outcome = try await store.registerMaterializedProject(registration)
        #expect(outcome.insertedProject)
        #expect(outcome.disposition == .registered)
        #expect(outcome.record.phase == .registered)
        #expect(outcome.record.terminalAcquisition == .materialized)
        #expect(outcome.record.finalPath == "/repos/materialized")
        #expect(outcome.record.localProjectID == project.id)
        #expect(try await store.loadProjects().contains(where: { $0.id == project.id }))
        #expect(try await store.hydrangeaNamespaceBindings().count == 1)
        #expect(try await store.hydrangeaAppliedProjectPins().count == 1)
        #expect(try await store.unfinishedHydrangeaAcquisitions().isEmpty)

        // A second acquisition that lost the race to the same project ID: the project row is
        // reported as not inserted, and nothing about the existing row is disturbed.
        _ = try await store.reserveHydrangeaAcquisition(
            makeRecord(digest: "digest-2", requestID: "acq-2"))
        let loser = HydrangeaMaterializedRegistration(
            project: Project(
                id: project.id, name: "loser", rootPath: "/repos/loser", defaultBranch: "main",
                createdAt: now),
            binding: HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: projectUUID,
                sourceDeviceID: "host-A", createdAt: now),
            appliedPin: makeAppliedPin(localProjectID: project.id), sourceDeviceID: "host-A",
            acquisitionRequestID: "acq-2", acquisition: .held, finalPath: "/repos/materialized",
            at: now.addingTimeInterval(8))
        let lost = try await store.registerMaterializedProject(loser)
        #expect(!lost.insertedProject)
        #expect(lost.disposition == .projectIDTaken)
        #expect(
            try await store.loadProjects().first(where: { $0.id == project.id })?.name
                == "materialized")

        // Registering a strict match into an existing project carries no project row at all.
        _ = try await store.reserveHydrangeaAcquisition(
            makeRecord(digest: "digest-3", requestID: "acq-3"))
        let adopt = HydrangeaMaterializedRegistration(
            project: nil,
            binding: HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: projectUUID,
                sourceDeviceID: "host-B", createdAt: now),
            appliedPin: makeAppliedPin(localProjectID: project.id), sourceDeviceID: "host-A",
            acquisitionRequestID: "acq-3", acquisition: .held, finalPath: "/repos/materialized",
            at: now.addingTimeInterval(9))
        let adopted = try await store.registerMaterializedProject(adopt)
        #expect(!adopted.insertedProject)
        // An adopt registration inserts no project row and commits everything else, so it wears
        // the *same* `insertedProject: false` as the lost race above while meaning the opposite.
        // Only the disposition separates them, and the caller deletes a promoted directory on
        // one of the two.
        #expect(adopted.disposition == .registered)
        #expect(adopted.record.phase == .registered)
        #expect(try await store.hydrangeaNamespaceBindings().count == 2)
    }

    /// The third `insertedProject: false`: a request whose journal row is already terminal.
    ///
    /// Nothing is committed here either, but for a reason that is not a lost race — the work was
    /// already settled, by an earlier delivery of this very request. Reading the flag alone made
    /// the caller treat a completed request as a race it lost and delete the directory it had
    /// just promoted, so the two have to be distinguishable at the transaction boundary.
    @Test func aTerminalJournalRowRegistersNothingAndSaysSo() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaAcquisition(makeRecord())
        _ = try await store.finishHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-1", acquisition: nil,
            localProjectID: nil, finalPath: nil, terminalError: "gave up", at: now)

        let project = makeProject()
        let outcome = try await store.registerMaterializedProject(
            HydrangeaMaterializedRegistration(
                project: project,
                binding: HydrangeaMaterializedNamespaceBinding(
                    localProjectID: project.id, sourceProjectUUID: projectUUID,
                    sourceDeviceID: "host-A", createdAt: now),
                appliedPin: makeAppliedPin(localProjectID: project.id), sourceDeviceID: "host-A",
                acquisitionRequestID: "acq-1", acquisition: .materialized,
                finalPath: "/repos/materialized", at: now.addingTimeInterval(7)))

        #expect(!outcome.insertedProject)
        #expect(outcome.disposition == .journalTerminal)
        #expect(outcome.record.phase == .failed)
        #expect(outcome.record.terminalError == "gave up")
        // Nothing was committed: not the project, not the binding, not the marker.
        #expect(try await store.loadProjects().isEmpty)
        #expect(try await store.hydrangeaNamespaceBindings().isEmpty)
        #expect(try await store.hydrangeaAppliedProjectPins().isEmpty)
    }

    /// The adopt decision is durable because recovery acts on it: a row that reserved an existing
    /// project's own root as its `stagingPath` must still say so after a restart, or boot cleanup
    /// reads the phase ladder alone and deletes the user's project.
    @Test func theAdoptDecisionSurvivesTheJournal() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let fresh = try await store.reserveHydrangeaAcquisition(makeRecord())
        #expect(!fresh.adoptedExistingProject)
        let adopted = try await store.reserveHydrangeaAcquisition(
            makeRecord(digest: "digest-2", requestID: "acq-2", adoptedExistingProject: true))
        #expect(adopted.adoptedExistingProject)

        let reread = try #require(
            try await store.hydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-2"))
        #expect(reread.adoptedExistingProject)
        #expect(
            try await store.unfinishedHydrangeaAcquisitions()
                .filter(\.adoptedExistingProject).map(\.acquisitionRequestID) == ["acq-2"])
        // And it survives the phase advances, which rewrite the row.
        let advanced = try await store.advanceHydrangeaAcquisition(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-2", to: .objectsVerified,
            stagingPath: nil, finalPath: nil, localProjectID: nil, at: now.addingTimeInterval(1))
        #expect(advanced.adoptedExistingProject)
    }

    /// The binding and the applied marker are what a *second* dispatch reads to tell "already
    /// materialized here" from "never seen", so both have to round-trip and be deletable.
    @Test func bindingsAndAppliedPinsRoundTrip() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let binding = HydrangeaMaterializedNamespaceBinding(
            localProjectID: project.id, sourceProjectUUID: projectUUID, sourceDeviceID: "host-A",
            createdAt: now)
        try await store.upsertHydrangeaNamespaceBinding(binding)
        try await store.upsertHydrangeaNamespaceBinding(binding)
        #expect(try await store.hydrangeaNamespaceBindings() == [binding])

        let applied = makeAppliedPin(localProjectID: project.id)
        try await store.upsertHydrangeaAppliedProjectPin(applied)
        let storedPins = try await store.hydrangeaAppliedProjectPins()
        #expect(storedPins == [applied])
        #expect(storedPins.first?.appliedPin.projectID == project.id)
        #expect(storedPins.first?.pin == makePin())

        // A later verification of the same lane pair replaces the earlier evidence in place.
        let reverified = HydrangeaAppliedProjectPinRecord(
            localProjectID: project.id, sourceProjectUUID: projectUUID, sourceDeviceID: "host-A",
            historyManifestID: applied.historyManifestID,
            rootCheckoutManifestID: applied.rootCheckoutManifestID, pin: applied.pin,
            commonGitDirectory: applied.commonGitDirectory,
            promisedCommitSHAs: applied.promisedCommitSHAs,
            promisedTreeSHAs: applied.promisedTreeSHAs, verifiedAt: now.addingTimeInterval(600))
        try await store.upsertHydrangeaAppliedProjectPin(reverified)
        #expect(try await store.hydrangeaAppliedProjectPins() == [reverified])

        try await store.deleteHydrangeaAppliedProjectPin(
            localProjectID: project.id, sourceProjectUUID: projectUUID, sourceDeviceID: "host-A",
            historyManifestID: applied.historyManifestID,
            rootCheckoutManifestID: applied.rootCheckoutManifestID)
        #expect(try await store.hydrangeaAppliedProjectPins().isEmpty)
        try await store.deleteHydrangeaNamespaceBinding(
            localProjectID: project.id, sourceProjectUUID: projectUUID, sourceDeviceID: "host-A")
        #expect(try await store.hydrangeaNamespaceBindings().isEmpty)
    }

    // MARK: - Start receipts (§6)

    /// The receipt is reserved before any side effect, so the interesting state is the one with
    /// neither outcome: "began and did not finish" must be distinguishable from "never seen",
    /// or a reconnect creates a second session for one dispatch.
    @Test func startReceiptsAreReservedBeforeAnySideEffect() async throws {
        let store = try GRDBMetadataStore(path: nil)
        #expect(
            try await store.hydrangeaStartReceipt(
                sourceDeviceID: "host-A", dispatchIntentID: "intent-1") == nil)

        let receipt = HydrangeaDispatchStartReceipt(
            sourceDeviceID: "host-A", dispatchIntentID: "intent-1", payloadDigest: "start-1",
            createdAt: now, updatedAt: now)
        let reserved = try await store.reserveHydrangeaStartReceipt(receipt)
        #expect(!reserved.isTerminal)
        #expect(reserved.sessionID == nil)
        #expect(reserved.terminalError == nil)

        // A duplicate of the identical start reads the in-flight row rather than starting again.
        let replay = try await store.reserveHydrangeaStartReceipt(receipt)
        #expect(replay == reserved)

        // A different start wearing the same intent ID is refused.
        await #expect(
            throws: HydrangeaDurableRequestError.digestConflict(
                key: "host-A/intent-1", stored: "start-1", offered: "start-2")
        ) {
            _ = try await store.reserveHydrangeaStartReceipt(
                HydrangeaDispatchStartReceipt(
                    sourceDeviceID: "host-A", dispatchIntentID: "intent-1",
                    payloadDigest: "start-2", createdAt: now, updatedAt: now))
        }
    }

    /// A refusal the host may answer differently in a moment does *not* settle the receipt.
    ///
    /// Without this, one unlucky instant — no durable runtime yet, a write that didn't land —
    /// poisoned `(sourceDeviceID, dispatchIntentID)` forever: the row read terminal, the sender's
    /// retry replayed the stored "no", and the only way past it was a fresh intent ID, which is
    /// precisely the key that must not change. A transient row stays open to the same key.
    @Test func aTransientRefusalLeavesTheReceiptOpenToTheSameIntentID() async throws {
        let store = try GRDBMetadataStore(path: nil)
        _ = try await store.reserveHydrangeaStartReceipt(
            HydrangeaDispatchStartReceipt(
                sourceDeviceID: "host-A", dispatchIntentID: "intent-1", payloadDigest: "start-1",
                createdAt: now, updatedAt: now))

        let refused = try await store.finishHydrangeaStartReceipt(
            sourceDeviceID: "host-A", dispatchIntentID: "intent-1", sessionID: nil,
            terminalError: HydrangeaStartRefusalClass.transient.wireError(
                "This host has no durable runtime."),
            refusalClass: .transient, at: now.addingTimeInterval(1))
        #expect(refused.refusalClass == .transient)
        #expect(refused.terminalError != nil)
        #expect(!refused.isTerminal)
        #expect(
            try await store.hydrangeaStartReceipt(
                sourceDeviceID: "host-A", dispatchIntentID: "intent-1") == refused)

        // The re-attempt writes through it, because it was never an answer.
        let sessionID = SessionID.generate()
        let settled = try await store.finishHydrangeaStartReceipt(
            sourceDeviceID: "host-A", dispatchIntentID: "intent-1", sessionID: sessionID,
            terminalError: nil, refusalClass: nil, at: now.addingTimeInterval(2))
        #expect(settled.sessionID == sessionID)
        #expect(settled.refusalClass == nil)
        #expect(settled.isTerminal)

        // And that one is final, exactly as before.
        let again = try await store.finishHydrangeaStartReceipt(
            sourceDeviceID: "host-A", dispatchIntentID: "intent-1", sessionID: nil,
            terminalError: "too late", refusalClass: .terminal, at: now.addingTimeInterval(3))
        #expect(again == settled)
    }

    /// The v48 tables and v49 cleanup obligation survive a real reopen of the same file, the only
    /// way the migrations are exercised rather than a fresh in-memory schema.
    @Test func theMaterializationTablesSurviveAReopen() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("grdb-materialization-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("metadata.sqlite").path

        let record = makeRecord()
        let storeAuthorityID = UUID()
        let storeAuthorityRoot = "/test/hydrangea/root"
        do {
            let store = try GRDBMetadataStore(path: path)
            _ = try await store.reserveHydrangeaAcquisition(record)
            _ = try await store.reserveHydrangeaStartReceipt(
                HydrangeaDispatchStartReceipt(
                    sourceDeviceID: "host-A", dispatchIntentID: "intent-1",
                    payloadDigest: "start-1", createdAt: now, updatedAt: now))
            try await store.setProjectKeyMaterialCleanupPending(true)
            _ = try await store.initializeProjectKeyStoreAuthority(
                canonicalRoot: storeAuthorityRoot, authorityID: storeAuthorityID)
        }
        let reopened = try GRDBMetadataStore(path: path)
        let stored = try #require(
            try await reopened.hydrangeaAcquisition(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-1"))
        #expect(stored.payloadDigest == "digest-1")
        #expect(stored.pin == makePin())
        #expect(stored.sourceProjectUUID == projectUUID)
        #expect(
            try await reopened.hydrangeaStartReceipt(
                sourceDeviceID: "host-A", dispatchIntentID: "intent-1")?.payloadDigest
                == "start-1")
        // Re-running the migrator on a populated file is a no-op, not a wipe.
        #expect(try await reopened.unfinishedHydrangeaAcquisitions().count == 1)
        #expect(try await reopened.projectKeyMaterialCleanupPending())
        #expect(try await reopened.projectKeyStoreAuthorityBindings() == [
            ProjectKeyStoreAuthorityBinding(
                canonicalRoot: storeAuthorityRoot, authorityID: storeAuthorityID,
                epoch: 0, state: .active)
        ])
        try await reopened.setProjectKeyMaterialCleanupPending(false)
        #expect(!(try await reopened.projectKeyMaterialCleanupPending()))
    }

    @Test("The v51 store authority is root-keyed, retired, and epoch-fenced")
    func projectKeyStoreAuthorityBindingLifecycleIsStrict() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let sourceID = UUID()
        let destinationID = UUID()
        #expect(try await store.projectKeyStoreAuthorityBindings().isEmpty)

        let source = try await store.initializeProjectKeyStoreAuthority(
            canonicalRoot: "/source", authorityID: sourceID)
        #expect(source.epoch == 0)
        #expect(source.state == .active)
        let relocation = try await store.relocateProjectKeyStoreAuthority(
            sourceCanonicalRoot: "/source", sourceAuthorityID: sourceID,
            destinationCanonicalRoot: "/destination", destinationAuthorityID: destinationID)
        #expect(relocation.sourceAfter.state == .retired)
        #expect(relocation.destinationAfter.state == .active)
        #expect(relocation.destinationAfter.epoch == 0)

        let reactivated = try await store
            .reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
                canonicalRoot: "/source", authorityID: sourceID)
        #expect(reactivated.state == .active)
        #expect(reactivated.epoch == 1)
        let bindings = try await store.projectKeyStoreAuthorityBindings()
        #expect(bindings.first { $0.canonicalRoot == "/destination" }?.state == .retired)
        #expect(bindings.filter { $0.state == .active } == [reactivated])

        await #expect(throws: (any Error).self) {
            try await store.reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
                canonicalRoot: "/source", authorityID: UUID())
        }
    }

    @Test("A missing v49 singleton fails closed; only setting the obligation repairs it")
    func aMissingProjectKeySecuritySingletonFailsClosed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("grdb-project-key-singleton-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("metadata.sqlite").path
        do { _ = try GRDBMetadataStore(path: path) }
        let raw = try DatabaseQueue(path: path)
        try await raw.write { db in
            try db.execute(sql: "DELETE FROM hydrangea_project_key_security_state")
        }

        let reopened = try GRDBMetadataStore(path: path)
        await #expect(throws: (any Error).self) {
            try await reopened.projectKeyMaterialCleanupPending()
        }
        await #expect(throws: (any Error).self) {
            try await reopened.setProjectKeyMaterialCleanupPending(false)
        }
        try await reopened.setProjectKeyMaterialCleanupPending(true)
        #expect(try await reopened.projectKeyMaterialCleanupPending())
    }

    private func projectKeyTombstoneRetryDatabase(
        _ label: String
    ) throws -> (root: URL, path: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "grdb-project-key-tombstone-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, root.appendingPathComponent("metadata.sqlite").path)
    }

    private func corruptProjectKeyTombstoneRetry(
        at path: String, sql: String
    ) async throws {
        let raw = try DatabaseQueue(path: path)
        try await raw.write { db in try db.execute(sql: sql) }
    }

    @Test("The v52 project-key tombstone retry survives a real reopen")
    func projectKeyTombstoneRetryRoundTripsAndSurvivesReopen() async throws {
        let database = try projectKeyTombstoneRetryDatabase("reopen")
        defer { try? FileManager.default.removeItem(at: database.root) }
        let stone = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: Date(timeIntervalSinceReferenceDate: 12_345.25),
            originDeviceID: "producer-a")
        do {
            let store = try GRDBMetadataStore(path: database.path)
            #expect(try await store.pendingProjectKeyCredentialTombstone() == nil)
            try await store.setPendingProjectKeyCredentialTombstone(stone)
            #expect(try await store.pendingProjectKeyCredentialTombstone() == stone)
        }

        let reopened = try GRDBMetadataStore(path: database.path)
        #expect(try await reopened.pendingProjectKeyCredentialTombstone() == stone)
    }

    @Test("The v52 retry merge never moves a tombstone backward")
    func projectKeyTombstoneRetryMergeNeverMovesBackward() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let newer = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: Date(timeIntervalSinceReferenceDate: 200),
            originDeviceID: "producer-z")
        let older = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: Date(timeIntervalSinceReferenceDate: 100),
            originDeviceID: "producer-a")
        try await store.setPendingProjectKeyCredentialTombstone(newer)
        try await store.setPendingProjectKeyCredentialTombstone(older)
        #expect(try await store.pendingProjectKeyCredentialTombstone() == newer)

        let tieWinner = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle, deletedAt: newer.deletedAt,
            originDeviceID: "producer-a")
        try await store.setPendingProjectKeyCredentialTombstone(tieWinner)
        #expect(try await store.pendingProjectKeyCredentialTombstone() == tieWinner)
    }

    @Test("Malformed v52 singleton state fails closed")
    func malformedProjectKeyTombstoneRetryFailsClosed() async throws {
        let database = try projectKeyTombstoneRetryDatabase("malformed")
        defer { try? FileManager.default.removeItem(at: database.root) }
        do { _ = try GRDBMetadataStore(path: database.path) }
        try await corruptProjectKeyTombstoneRetry(at: database.path, sql: """
            DROP TABLE hydrangea_project_key_tombstone_retry;
            CREATE TABLE hydrangea_project_key_tombstone_retry (
              singleton INTEGER, kind TEXT, deleted_at REAL, origin_device_id TEXT
            );
            INSERT INTO hydrangea_project_key_tombstone_retry VALUES
              (1, 'hydrangea-project-key-bundle', 100, 'a'),
              (1, 'hydrangea-project-key-bundle', 200, 'b');
            """)

        let reopened = try GRDBMetadataStore(path: database.path)
        await #expect(
            throws: ProjectKeyTombstoneRetryPersistenceError.malformedState
        ) {
            try await reopened.pendingProjectKeyCredentialTombstone()
        }

        let nonfinite = try projectKeyTombstoneRetryDatabase("nonfinite")
        defer { try? FileManager.default.removeItem(at: nonfinite.root) }
        do { _ = try GRDBMetadataStore(path: nonfinite.path) }
        try await corruptProjectKeyTombstoneRetry(at: nonfinite.path, sql: """
            INSERT INTO hydrangea_project_key_tombstone_retry (
              singleton, kind, deleted_at, origin_device_id
            ) VALUES (1, 'hydrangea-project-key-bundle', 1e999, 'producer-a');
            """)
        let nonfiniteStore = try GRDBMetadataStore(path: nonfinite.path)
        await #expect(
            throws: ProjectKeyTombstoneRetryPersistenceError.malformedState
        ) {
            try await nonfiniteStore.pendingProjectKeyCredentialTombstone()
        }
    }

    @Test("Clearing v52 verifies that the singleton is absent")
    func clearingProjectKeyTombstoneRetryVerifiesAbsence() async throws {
        let database = try projectKeyTombstoneRetryDatabase("clear")
        defer { try? FileManager.default.removeItem(at: database.root) }
        let stone = CredentialTombstone(
            kind: .hydrangeaProjectKeyBundle,
            deletedAt: Date(timeIntervalSinceReferenceDate: 300),
            originDeviceID: "producer-a")
        do {
            let store = try GRDBMetadataStore(path: database.path)
            try await store.setPendingProjectKeyCredentialTombstone(stone)
        }
        try await corruptProjectKeyTombstoneRetry(at: database.path, sql: """
            CREATE TRIGGER refuse_project_key_tombstone_retry_delete
            BEFORE DELETE ON hydrangea_project_key_tombstone_retry
            BEGIN SELECT RAISE(IGNORE); END;
            """)

        let reopened = try GRDBMetadataStore(path: database.path)
        await #expect(
            throws: ProjectKeyTombstoneRetryPersistenceError.verificationFailed
        ) {
            try await reopened.setPendingProjectKeyCredentialTombstone(nil)
        }
        try await corruptProjectKeyTombstoneRetry(
            at: database.path,
            sql: "DROP TRIGGER refuse_project_key_tombstone_retry_delete;")
        try await reopened.setPendingProjectKeyCredentialTombstone(nil)
        #expect(try await reopened.pendingProjectKeyCredentialTombstone() == nil)
    }
}
