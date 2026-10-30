import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode
@testable import HydrangeaTransfer
@testable import HydrangeaCore
@testable import NucleicCore

@MainActor
@Suite(
    "AppStore Hydrangea persistence", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreHydrangeaPersistenceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("production composition activates all eight gates through the injected adapter")
    func productionCompositionActivatesDocuments() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        #expect(verifyingDefaults.defaults === UserDefaults.standard)
        #expect(!verifyingDefaults.persistentDomainName.isEmpty)

        let project = Project(
            id: ProjectID(rawValue: "project-persistence"),
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main",
            createdAt: now)
        let session = Session(
            id: SessionID(rawValue: "session-persistence"),
            projectID: project.id,
            backend: .claudeCode,
            title: "Imported",
            transcriptPath: "/tmp/session-persistence.jsonl",
            createdAt: now,
            updatedAt: now)
        try await fixture.database.saveProject(project)
        try await fixture.database.saveSession(session)
        try await fixture.database.upsertHydrangeaSessionAttribution(
            HydrangeaLegacySessionAttribution(
                sessionID: session.id.rawValue,
                originDeviceID: "origin-imported"))

        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await node.sessionMirrors()
        }
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let states = await node.diagnostics.persistenceStatuses()
        let expectedSources: Set<HydrangeaPersistenceSourceID> = [
            .meshDispatch,
            .sessionAttribution,
            .sessionMirror,
            .settings,
            .credentialTombstones,
            .pairedDevices,
            .hostIdentity,
            .relayCredential,
        ]
        #expect(expectedSources.count == 8)
        #expect(Set(states.map(\.source)) == expectedSources)
        #expect(states.count == 8)
        #expect(states.allSatisfy { $0.state == .verified })
        #expect(states.allSatisfy { $0.state != .unused })
        #expect(try await node.sessionAttribution(sessionID: session.id)?.originDeviceID
            == "origin-imported")
        #expect(try await node.sessionMirrors().isEmpty)
        #expect(try await node.persistedCredentialTombstones().isEmpty)
        #expect(try await node.settings() == .defaults)

        try await node.setSessionAttribution(
            sessionID: session.id, originDeviceID: "origin-updated")
        #expect(try await fixture.database.hydrangeaSessionAttributions().first?
            .originDeviceID == "origin-updated")
    }

    @Test("session create and delete route attribution through the verified node facade")
    func createAndDeleteAttributionHooks() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        clearLegacyDefaults(verifyingDefaults.defaults)
        defer { clearLegacyDefaults(verifyingDefaults.defaults) }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let project = try #require(await fixture.store.addProject(
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main"))

        let sessionID = try await fixture.store.createSession(
            in: project,
            title: "Remote origin",
            useWorktree: false,
            startRun: false,
            hydrangeaOriginDeviceID: "origin-phone")
        #expect(try await node.sessionAttribution(sessionID: sessionID)?.originDeviceID
            == "origin-phone")
        #expect(try await fixture.database.hydrangeaSessionAttributions().first(where: {
            $0.sessionID == sessionID.rawValue
        })?.originDeviceID == "origin-phone")

        // The node overlay, not the stale in-memory Session field, feeds scheduling inputs.
        try await node.setSessionAttribution(
            sessionID: sessionID, originDeviceID: "origin-corrected")
        let candidates = await fixture.store.nodeRebalanceCandidates()
        #expect(candidates.first(where: { $0.sessionID == sessionID })?.originDeviceID
            == "origin-corrected")

        await fixture.store.deleteSession(sessionID)
        #expect(try await node.sessionAttribution(sessionID: sessionID) == nil)
        #expect(!((try await node.sessionAttributions()).contains {
            $0.sessionID == sessionID.rawValue
        }))
    }

    @Test("a chat or project deleted before Hydrangea runs leaves its retire obligations durable")
    func deletesRecordRetireObligationsWithoutANode() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaNode == nil)
        let project = try #require(await fixture.store.addProject(
            name: "Retiring", rootPath: fixture.repo.root, defaultBranch: "main"))
        let projectUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        let deleted = try await fixture.store.createSession(
            in: project, title: "Deleted alone", useWorktree: false, startRun: false)
        let cascaded = try await fixture.store.createSession(
            in: project, title: "Deleted with its project", useWorktree: false, startRun: false)

        // No node to retire through — the window a quit or crash leaves open. The obligation
        // committed with the row delete, so the next sweep still owes the retire.
        await fixture.store.deleteSession(deleted)
        #expect(try await fixture.database.loadSession(id: deleted) == nil)
        var pending = try await fixture.database.pendingHydrangeaRetirements()
        #expect(pending.map(\.sessionID) == [deleted])
        #expect(pending.first?.project.uuid == projectUUID)

        await fixture.store.deleteProject(project.id)
        pending = try await fixture.database.pendingHydrangeaRetirements()
        #expect(Set(pending.map(\.sessionID)) == [deleted, cascaded])
        #expect(pending.allSatisfy { $0.project.uuid == projectUUID })
    }

    @Test("session creation reconciles with a transfer committed before activation attribution")
    func concurrentCreateAndTransferActivationPreserveBothAttributions() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        clearLegacyDefaults(verifyingDefaults.defaults)
        defer { clearLegacyDefaults(verifyingDefaults.defaults) }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))
        let project = try #require(await fixture.store.addProject(
            name: "Persistence",
            rootPath: fixture.repo.root,
            defaultBranch: "main"))
        let activationGate = AppNodeSuspensionGate()
        defer { Task { await activationGate.release() } }
        let transferPersistence = SessionMetadataTransferPersistence(
            fixture.database,
            serializeActivation: { body in try await body() },
            didActivate: { sessionID, originDeviceID in
                await activationGate.wait()
                try await node.setSessionAttribution(
                    sessionID: sessionID, originDeviceID: originDeviceID)
            })
        let transferredID = SessionID(rawValue: "session-transferred")
        let activation = TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: "transfer-attribution-race",
                sourceDeviceID: "source-device",
                record: SessionTransferRecord(
                    sessionID: transferredID,
                    backend: .claudeCode,
                    backendSessionID: nil,
                    title: "Transferred",
                    branch: "nucleic/transferred",
                    baseSHA: "base",
                    model: nil,
                    effort: nil,
                    lastSeq: 0,
                    createdAt: now,
                    hydrangeaOriginDeviceID: "origin-transfer"),
                project: TransferDestinationProject(
                    projectID: project.id,
                    root: URL(fileURLWithPath: fixture.repo.root),
                    defaultBranch: "main",
                    worktreeBase: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("worktrees"),
                    transcriptsRoot: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: URL(fileURLWithPath: fixture.repo.root)
                        .appendingPathComponent("transferred"),
                    branch: "nucleic/transferred",
                    baseSHA: "base"),
                transcriptURL: URL(fileURLWithPath: fixture.repo.root)
                    .appendingPathComponent("transferred.jsonl"),
                payloads: [],
                effectiveBackendSessionID: nil,
                nativeTranscriptPath: nil,
                revertEpoch: 0,
                stagedAt: now),
            status: .idle,
            activatedAt: now)

        let activationTask = Task {
            try await transferPersistence.activateDestination(activation)
        }
        await activationGate.waitUntilReached()
        let createdID = try await fixture.store.createSession(
            in: project,
            title: "Created concurrently",
            useWorktree: false,
            startRun: false,
            hydrangeaOriginDeviceID: "origin-created")
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: fixture.store.hydrangeaDurabilityStoreRoot)
        let primaryStore = FileHydrangeaDocumentStore<
            [HydrangeaLegacySessionAttribution]
        >(url: paths.sessionAttribution)
        let adoptedRows = try #require(try await primaryStore.read())
        #expect(adoptedRows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(adoptedRows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")
        let adoptedBytes = try canonical(adoptedRows)
        let adoptedMarker = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        #expect(adoptedMarker.fingerprint == persistenceFingerprint(adoptedBytes))
        #expect(adoptedMarker.destinationFingerprint == persistenceFingerprint(adoptedBytes))
        #expect(adoptedMarker.recordCount == 2)
        #expect(adoptedMarker.byteCount == adoptedBytes.count)

        await activationGate.release()
        try await activationTask.value

        let rows = try await node.sessionAttributions()
        #expect(rows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(rows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")
        let databaseRows = try await fixture.database.hydrangeaSessionAttributions()
        #expect(databaseRows.first { $0.sessionID == createdID.rawValue }?.originDeviceID
            == "origin-created")
        #expect(databaseRows.first { $0.sessionID == transferredID.rawValue }?.originDeviceID
            == "origin-transfer")

        let primaryBeforeRestart = try await primaryStore.read()
        let markerBeforeRestart = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        let restarted = HydrangeaPersistenceCoordinator(
            runtime: fixture.store.hydrangeaPersistenceRuntime)
        #expect(await restarted.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await restarted.sessionAttributions() == rows)
        #expect(try await primaryStore.read() == primaryBeforeRestart)
        #expect(try await fixture.database.hydrangeaSessionAttributions() == databaseRows)
        let markerAfterRestart = try #require(await HydrangeaImportMarkerStore(
            url: paths.importMarkers
        ).marker(for: HydrangeaPersistenceSourceID.sessionAttribution.rawValue))
        #expect(markerAfterRestart.fingerprint == markerBeforeRestart.fingerprint)
        #expect(markerAfterRestart.destinationFingerprint
            == markerBeforeRestart.destinationFingerprint)
        #expect(markerAfterRestart.recordCount == markerBeforeRestart.recordCount)
        #expect(markerAfterRestart.byteCount == markerBeforeRestart.byteCount)
    }

    /// `AppStore.withProjectWriterLease` — the outer half of the global project-then-session order
    /// on the integrate path — asserted end to end through `integrateOpenSession`.
    ///
    /// Two facts, one flow. A merge rewrites the project's own checkout, so it must not run while
    /// periodic capture holds the project: with a reader held, integrate queues as a *writer*
    /// (`hasPendingWriter` is the seam that says so without a sleep) and does not merge until the
    /// reader lets go. And the lease spans the fenced release-head calculation that follows the
    /// merge, not just the merge: `landedRequiredHeads` reads the head this merge just moved, so
    /// the release it publishes must not be observable from outside the lease. The waiting reader
    /// queued behind that writer is resumed at exactly the release instant, which makes it the
    /// one observer that can tell the two apart — it samples the lock table and must already see
    /// the release published.
    @Test("a held project reader defers integrate, and its writer spans the release publication")
    func integrateOpenSessionQueuesBehindProjectReaderAndHoldsWriterThroughRelease() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        // Installing the node is what gives `withProjectWriterLease` a fence to consult; the
        // server never has to start for the lease itself to arbitrate.
        _ = store.hydrangeaNodeForStart(additionalListeners: [])
        let fence = try #require(await store.hydrangeaNode?.projectMutationFence)

        let project = try #require(await store.addProject(
            name: "fenced-integrate", rootPath: fixture.repo.root, defaultBranch: "main"))
        let projectUUID = try #require(UUID(uuidString: project.id.rawValue))
        let sessionID = try await store.createSession(
            in: project, title: "ship it", prompt: "go")
        store.openSessionID = sessionID
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.summaries.first { $0.id == sessionID }?.status == .awaitingInput
            }
        })
        // This fixture's scripted agent only finishes its run, so the worktree change the merge
        // is supposed to land is written here instead.
        let worktree = try #require(await store.liveSnapshot(sessionID)?.session.worktreePath)
        try "fenced\n".write(
            toFile: (worktree as NSString).appendingPathComponent("landed.txt"),
            atomically: true, encoding: .utf8)
        // A lock the landing release is expected to publish (§17.4). No arbitration collaborators
        // are installed on this fixture, so the grant is the table's own mechanics.
        #expect(await store.lockManager.acquire(
            sessionID, domain: LockDomain("main"), files: ["landed.txt"]) == .granted)
        #expect(await store.lockManager.heldPaths(sessionID) == ["landed.txt"])

        // Periodic capture holds the project, so the merge has to wait for it.
        let capture = await fence.tryAcquireReaders(projectUUIDs: [projectUUID])
        #expect(capture.projectUUIDs == [projectUUID])

        let integration = Task { @MainActor in
            await store.integrateOpenSession(strategy: .squash)
        }
        #expect(await hydrangeaEventually {
            await fence.hasPendingWriter(projectUUID: projectUUID)
        })
        // Queued, therefore not merged: nothing has been published while capture is held.
        #expect(await store.lockManager.heldPaths(sessionID) == ["landed.txt"])

        // Queued behind a writer that is pending (and stays blocked once it is active), so this
        // reader cannot be granted before the integrate lease is released.
        let afterRelease = Task { @MainActor () -> (HydrangeaProjectReaderLease, [String]) in
            let lease = try await fence.acquireReader(projectUUID: projectUUID)
            return (lease, await store.lockManager.heldPaths(sessionID))
        }

        await fence.releaseReader(capture)
        guard case .clean = await integration.value else {
            Issue.record("expected the fenced integrate to land cleanly")
            afterRelease.cancel()
            return
        }

        let (dispatchLease, pathsAtGrant) = try await afterRelease.value
        // The release published inside the lease: the first thing readmitted to the project
        // already sees the lock gone, so nothing was admitted into the window between the merge
        // and the release-head calculation that fences it.
        #expect(pathsAtGrant.isEmpty)
        #expect(await store.lockManager.heldPaths(sessionID).isEmpty)
        await fence.releaseReader(dispatchLease)
        // And the writer left nothing behind: capture is admitted again.
        let readmitted = await fence.tryAcquireReaders(projectUUIDs: [projectUUID])
        #expect(readmitted.projectUUIDs == [projectUUID])
        await fence.releaseReader(readmitted)
    }

    /// One fenced-integrate fixture: a project with one idle session that has a change to land.
    private func fencedIntegrateFixture(
        _ fixture: AppStoreHydrangeaFixture, name: String
    ) async throws -> (
        store: AppStore, fence: HydrangeaProjectMutationFence,
        authority: HydrangeaTransferClaimAuthority, projectUUID: UUID, sessionID: SessionID
    ) {
        let store = fixture.store
        _ = store.hydrangeaNodeForStart(additionalListeners: [])
        let node = try #require(await store.hydrangeaNode)
        let project = try #require(await store.addProject(
            name: name, rootPath: fixture.repo.root, defaultBranch: "main"))
        let projectUUID = try #require(UUID(uuidString: project.id.rawValue))
        let sessionID = try await store.createSession(in: project, title: "ship it", prompt: "go")
        store.openSessionID = sessionID
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.summaries.first { $0.id == sessionID }?.status == .awaitingInput
            }
        })
        let worktree = try #require(await store.liveSnapshot(sessionID)?.session.worktreePath)
        try "\(name)\n".write(
            toFile: (worktree as NSString).appendingPathComponent("\(name).txt"),
            atomically: true, encoding: .utf8)
        return (
            store, await node.projectMutationFence, await node.transferClaimAuthority,
            projectUUID, sessionID)
    }

    /// The incident behind the lane split: a session move that never got an answer held the
    /// project writer, and every merge in the project parked behind it indefinitely.
    @Test("a session move holding its project never holds back a merge")
    func integrateIsNotBlockedByASessionTransferWriter() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let f = try await fencedIntegrateFixture(fixture, name: "lane-split")
        let move = try await f.fence.acquireWriter(
            projectUUID: f.projectUUID, reason: "session-transfer-outbound",
            lane: .sessionTransfer)

        guard case .clean = await f.store.integrateOpenSession(strategy: .squash) else {
            Issue.record("expected the merge to land while the move holds its lane")
            await f.fence.releaseWriter(move)
            return
        }
        await f.fence.releaseWriter(move)
    }

    @Test("a chat that is mid-move is refused rather than merged out from under the move")
    func integrateRefusesASessionThatIsBeingTransferred() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let f = try await fencedIntegrateFixture(fixture, name: "moving")
        let (claim, _) = try await f.authority.acquireTransfer(
            sessionID: f.sessionID, transferID: "move-in-flight")

        #expect(await f.store.integrateOpenSession(strategy: .squash) == nil)
        #expect(f.store.lastError?.contains("moving to another Mac") == true)
        // The refusal released the project writer it took first.
        let readmitted = await f.fence.tryAcquireReaders(projectUUIDs: [f.projectUUID])
        #expect(readmitted.projectUUIDs == [f.projectUUID])
        await f.fence.releaseReader(readmitted)
        _ = await f.authority.releaseTransfer(claim)
    }

    @Test("a merge parked on a wedged project fence gives up and names the holder")
    func integrateTimesOutNamingWhatHoldsTheProject() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let f = try await fencedIntegrateFixture(fixture, name: "wedged")
        f.store.projectWriterWaitTimeout = .milliseconds(300)
        let capture = await f.fence.tryAcquireReaders(projectUUIDs: [f.projectUUID])

        #expect(await f.store.integrateOpenSession(strategy: .squash) == nil)
        let error = f.store.lastError ?? ""
        #expect(error.contains("a Hydrangea backup of this project"))
        // The abandoned waiter is gone: once the holder lets go, nothing is left queued.
        #expect(!(await f.fence.hasPendingWriter(projectUUID: f.projectUUID)))
        await f.fence.releaseReader(capture)
    }

    @Test func describeProjectWriterHolderNamesEachHolder() {
        #expect(AppStore.describeProjectWriterHolder(.init(
            activeReaders: 0, activeWriterReasons: ["integrate-autoship"], queuedAhead: []))
            == "another chat's merge")
        #expect(AppStore.describeProjectWriterHolder(.init(
            activeReaders: 2, activeWriterReasons: [], queuedAhead: ["integrate-remote"]))
            == "a Hydrangea backup of this project")
        #expect(AppStore.describeProjectWriterHolder(.init(
            activeReaders: 0, activeWriterReasons: [], queuedAhead: [])) == nil)
    }

    @Test("a creation refused by the attribution gate allocates nothing and registers nothing")
    func createSessionRefusedByTheGateLeavesNothingBehind() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let verifyingDefaults = fixture.store.hydrangeaPersistenceRuntime.verifyingDefaults
        clearLegacyDefaults(verifyingDefaults.defaults)
        defer { clearLegacyDefaults(verifyingDefaults.defaults) }
        let project = try #require(await fixture.store.addProject(
            name: "Persistence", rootPath: fixture.repo.root, defaultBranch: "main"))
        // A directory where the attribution document belongs: the source can neither read nor
        // adopt it, so the gate stays unverified and `prepareAndRequireVerified` answers false.
        let paths = HydrangeaPersistencePaths(
            durabilityStoreRoot: fixture.store.hydrangeaDurabilityStoreRoot)
        try FileManager.default.createDirectory(
            at: paths.sessionAttribution, withIntermediateDirectories: true)
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(!(await node.persistenceCoordinator.prepareAndRequireVerified(
            .serverPrerequisites)))
        let summariesBefore = fixture.store.summaries.count

        // A worktree session, so the guard has a checkout and branch to leave uncut.
        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await fixture.store.createSession(
                in: project, title: "Refused", useWorktree: true, startRun: false)
        }

        #expect(fixture.store.summaries.count == summariesBefore)
        #expect(try await fixture.database.loadSessions(projectID: project.id).isEmpty)
        // No transcript was opened for it.
        let transcripts = (fixture.repo.container as NSString).appendingPathComponent("transcripts")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: transcripts)) ?? []).isEmpty)
        // No checkout or branch was cut for it.
        let branches = try await GitRunner().checked(
            ["branch", "--list", "nucleic/*"], in: fixture.repo.root)
        #expect(branches.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("an automatic resuscitation activation runs alone on the attribution lane")
    func automaticResuscitationActivationSerializesOnTheAttributionLane() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let project = try #require(await store.addProject(
            name: "Persistence", rootPath: fixture.repo.root, defaultBranch: "main"))
        let spy = ResuscitationActivationSpy(result: true)
        let activation = store.laneSerializedResuscitationActivation(spy)
        let expected = SessionOwnership(ownerDeviceID: "owner-device", generation: 1)
        let claim = SessionOwnership.claim(by: "local-device", over: expected)
        let payload = resuscitationActivation(in: project, root: fixture.repo.root)

        // A reconciliation (or any attribution body) holding the lane keeps the activation out.
        let held = AppNodeSuspensionGate()
        defer { Task { await held.release() } }
        let holder = Task { @MainActor in
            await store.withSessionAttributionLane { await held.wait() }
        }
        await held.waitUntilReached()
        let activating = Task {
            try await activation.activateResuscitation(
                payload, expectedOwner: expected, claimingOwner: claim)
        }
        // The activation is queued behind the holder (admission boundary reached), so it can only
        // run once the lane is handed over: no timed negative check is needed.
        await waitForLaneWaiters(1, on: store)
        #expect(await spy.calls == 0)
        await held.release()
        _ = await joinBounded(holder, "the lane holder", releasing: [held])
        let activated = try await joinBounded(
            activating, "the held-off activation", releasing: [held]).get()
        #expect(activated)
        #expect(await spy.calls == 1)
        // The compare-and-set arguments pass through to the store untouched.
        #expect(await spy.lastExpected == expected)
        #expect(await spy.lastClaim == claim)

        // While the activation is in flight it holds the lane: a lane body waits for it, and runs
        // as soon as it returns.
        let inFlight = AppNodeSuspensionGate()
        defer { Task { await inFlight.release() } }
        await spy.park(on: inFlight)
        let second = Task {
            try await activation.activateResuscitation(
                payload, expectedOwner: expected, claimingOwner: claim)
        }
        await inFlight.waitUntilReached()
        let probe = AppNodeCounterSignal()
        let laneProbe = Task { @MainActor in
            await store.withSessionAttributionLane { await probe.record() }
        }
        // The probe is queued behind the in-flight activation, so its body cannot have run.
        await waitForLaneWaiters(1, on: store)
        #expect(await probe.value() == 0)
        await inFlight.release()
        _ = try await joinBounded(second, "the in-flight activation", releasing: [inFlight]).get()
        _ = await joinBounded(laneProbe, "the lane probe", releasing: [inFlight])
        #expect(await probe.value() == 1)

        // A lost compare-and-set is reported as lost, not swallowed by the lane.
        let loser = store.laneSerializedResuscitationActivation(
            ResuscitationActivationSpy(result: false))
        #expect(try await loser.activateResuscitation(
            payload, expectedOwner: expected, claimingOwner: claim) == false)
    }

    /// Wait, bounded, until `count` callers are queued behind the attribution lane's holder: each
    /// has reached the lane's admission boundary, so it cannot run before the lane is handed over.
    private func waitForLaneWaiters(
        _ count: Int, on store: AppStore,
        fileID: String = #fileID, filePath: String = #filePath, line: Int = #line,
        column: Int = #column
    ) async {
        await hydrangeaWaitOrFail(
            fileID: fileID, filePath: filePath, line: line, column: column,
            outstanding: {
                "lane has \(await MainActor.run { store.sessionAttributionLaneWaiterCountForTesting }) of \(count) waiters"
            },
            until: { await MainActor.run { store.sessionAttributionLaneWaiterCountForTesting >= count } })
    }

    /// Join `task`, but never hang on it: an independent timer (a `.timeLimit` cancellation would
    /// not resume a checked continuation) records an issue and opens every held gate so the task
    /// can finish and the test fails instead of stalling the serialized suite.
    private func joinBounded<Success: Sendable, Failure: Error>(
        _ task: Task<Success, Failure>, _ what: String,
        releasing gates: [AppNodeSuspensionGate],
        timeout: Duration = hydrangeaFixtureWaitTimeout,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Result<Success, Failure> {
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            Issue.record(
                "\(what) did not finish within \(timeout); releasing the held gates",
                sourceLocation: sourceLocation)
            for gate in gates { await gate.release() }
            task.cancel()
        }
        defer { timer.cancel() }
        return await task.result
    }

    /// Records the compare-and-set a lane-wrapped activation forwards, optionally parking inside it.
    private actor ResuscitationActivationSpy: HydrangeaResuscitationActivationPersistence {
        private let result: Bool
        private var gate: AppNodeSuspensionGate?
        private(set) var calls = 0
        private(set) var lastExpected: SessionOwnership?
        private(set) var lastClaim: SessionOwnership?

        init(result: Bool) { self.result = result }

        func park(on gate: AppNodeSuspensionGate) { self.gate = gate }

        func activateResuscitation(
            _ activation: TransferDestinationActivation,
            expectedOwner: SessionOwnership, claimingOwner: SessionOwnership
        ) async throws -> Bool {
            calls += 1
            lastExpected = expectedOwner
            lastClaim = claimingOwner
            if let gate { await gate.wait() }
            return result
        }
    }

    private func resuscitationActivation(
        in project: Project, root: String
    ) -> TransferDestinationActivation {
        let rootURL = URL(fileURLWithPath: root)
        return TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: "transfer-resuscitation-lane",
                sourceDeviceID: "owner-device",
                record: SessionTransferRecord(
                    sessionID: SessionID(rawValue: "session-resuscitated"),
                    backend: .claudeCode, backendSessionID: nil, title: "Rescued",
                    branch: "nucleic/rescued", baseSHA: "base", model: nil, effort: nil,
                    lastSeq: 0, createdAt: now, hydrangeaOriginDeviceID: nil),
                project: TransferDestinationProject(
                    projectID: project.id, root: rootURL, defaultBranch: "main",
                    worktreeBase: rootURL.appendingPathComponent("worktrees"),
                    transcriptsRoot: rootURL.appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: rootURL.appendingPathComponent("rescued"),
                    branch: "nucleic/rescued", baseSHA: "base"),
                transcriptURL: rootURL.appendingPathComponent("rescued.jsonl"),
                payloads: [], effectiveBackendSessionID: nil, nativeTranscriptPath: nil,
                revertEpoch: 0, stagedAt: now),
            status: .idle, activatedAt: now)
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func persistenceFingerprint(_ bytes: Data?) -> String {
        var material = Data([bytes == nil ? 0 : 1])
        if let bytes { material.append(bytes) }
        return DeviceIdentity.hostID(ofStaticKey: material)
    }

    private func clearLegacyDefaults(_ defaults: UserDefaults) {
        for key in [
            HydrangeaSessionMirrorStore.defaultsKey,
            CredentialTombstoneStore.defaultsKey,
            HydrangeaNodeSettings.storageModeKey,
            HydrangeaNodeSettings.diskCapGiBKey,
            HydrangeaNodeSettings.snapshotSecondsKey,
            HydrangeaNodeSettings.relayAllowedKey,
            HydrangeaNodeSettings.paranoidModeKey,
        ] {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }

}
