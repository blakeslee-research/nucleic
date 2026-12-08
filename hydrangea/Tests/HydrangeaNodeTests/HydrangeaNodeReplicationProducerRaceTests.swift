import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

@Suite("HydrangeaNode checkpoint-2c replication producer gate")
struct HydrangeaNodeReplicationProducerRaceTests {
    @Test("P1: lifecycle keeps one producer, observer, and replication owner")
    func lifecycleMaintainsSingleProducerObserverAndReplicationOwner() async throws {
        let projectUUID = UUID()
        let head = nodeTestHead(projectUUID: projectUUID, snapshotSeq: 1)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, emittedHead: head)
        }
        let factory = NodeTestDurabilityFactoryProbe(runtime: durability)
        let delegate = NodeTestHostDelegate()
        let hostBridge = NodeTestHostBridge(
            base: HydrangeaHostDelegateBridge(delegate: delegate))
        let runtime = NodeTestRuntime(
            suspension: .identityLoad,
            durabilityRuntimeFactory: factory.factory,
            ownerDeviceIDProvider: provider,
            hostBridge: hostBridge,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [.lan])

        let start = Task { await node.start() }
        await runtime.gate.waitUntilReached()
        // The identity is the first thing a generation resolves (the 0.8.1 (996) fix): while it
        // is parked, no durability runtime has been made, nothing sleeps on the clock, and
        // nothing ticks. Before the fix the producer was already running here, gating each pass
        // on the unresolved provider instead.
        #expect(factory.makeCount() == 0)
        #expect(await durability.snapshot().ticks == 0)
        #expect(provider.value() == nil)

        await runtime.gate.release()
        await start.value
        await runtime.clientCommitSignal.waitUntilCount()
        let installedOwner = try #require(provider.value())
        await clock.waitUntilSleeping(duration: .seconds(10))
        await clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()

        var durabilityState = await durability.snapshot()
        #expect(factory.makeCount() == 1)
        #expect(durabilityState.ticks == 1)
        #expect(durabilityState.tickOwnerDeviceIDs == [installedOwner])
        #expect(durabilityState.activations == 1)
        #expect(durabilityState.maximumActiveReplicationTransports == 1)
        #expect(runtime.client(generation: 1).snapshot().headObserverInstallCalls == 1)

        let adapter = runtime.bridge(generation: 1)
        #expect(await adapter.hydrangeaHeads(projectUUID: projectUUID) == [head])
        #expect(await adapter.hydrangeaManifestBlob(
            id: head.manifestID, projectUUID: projectUUID) == Data("node-manifest".utf8))
        #expect(await adapter.hydrangeaShardBlob(
            id: "shard-1", projectUUID: projectUUID) == Data("node-shard".utf8))
        // Phase 3: the lock trio is answered by the node's own authority and never reaches the
        // displaced host-bridge implementation — the same branch the manifests and shards above
        // already take. `remote-session` is absent from the (empty) lock-context batch, so it is
        // remote by absence and the acquire is authorized; the paths land in the engine the
        // HARNESS injected, which is the borrow made visible.
        let session = SessionID(rawValue: "remote-session")
        let lockRequest = HydrangeaLockRequest(
            requestID: "wrong-project",
            projectUUID: projectUUID,
            domainRef: "main",
            sessionID: session.rawValue,
            paths: ["Sources"])
        #expect(await adapter.hydrangeaLockWouldBlock(
            lockRequest, from: "wrong-device") == false)
        #expect(await adapter.hydrangeaLockAcquire(
            lockRequest, from: "wrong-device") == .granted)
        #expect(await runtime.lockEngine.heldPaths(session) == ["Sources"])
        #expect(await adapter.hydrangeaLockRelease(
            lockRequest, from: "wrong-device"))
        #expect(await runtime.lockEngine.heldPaths(session).isEmpty)

        let served = await durability.snapshot()
        let forwarded = hostBridge.snapshot()
        #expect(served.headsServed == 1)
        #expect(served.manifestsServed == 1)
        #expect(served.shardsServed == 1)
        #expect(forwarded.heads == 0)
        #expect(forwarded.manifests == 0)
        #expect(forwarded.shards == 0)
        #expect(forwarded.lockWouldBlock == 0)
        #expect(forwarded.lockAcquire == 0)
        #expect(forwarded.lockRelease == 0)

        let producerGeneration = await node.diagnostics.durabilitySnapshot()
            .producerGenerationID
        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        await runtime.clientCommitSignal.waitUntilCount(2)
        durabilityState = await durability.snapshot()
        #expect(factory.makeCount() == 1)
        #expect(durabilityState.activations == 2)
        #expect(durabilityState.deactivations == 1)
        #expect(durabilityState.maximumActiveReplicationTransports == 1)
        #expect(runtime.client(generation: 2).snapshot().headObserverInstallCalls == 1)
        #expect(await node.diagnostics.durabilitySnapshot().producerGenerationID
            == producerGeneration)

        await node.stop()
        durabilityState = await durability.snapshot()
        #expect(durabilityState.deactivations == 2)
        #expect(await node.diagnostics.durabilitySnapshot().state == .off)
        #expect(runtime.snapshot().listeners.allSatisfy { $0.stopCalls == 1 })

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount(3)
        #expect(factory.makeCount() == 1)
        #expect(await durability.snapshot().activations == 3)
        #expect(await durability.snapshot().maximumActiveReplicationTransports == 1)
        await node.stop()
        #expect(await durability.snapshot().deactivations == 3)
        #expect(runtime.snapshot().listeners.allSatisfy { $0.stopCalls == 1 })
    }

    // MARK: - Archive-time retirement (§7.4)

    // MARK: - Project mutation fence (global project-then-session order)

    /// Order, observed from inside a pass: parked in `capturableSessions()`, the session half is
    /// demonstrably running under no project lease at all — a writer for the pass's only project is
    /// granted on the spot instead of queuing, which it could not be had the pass still taken one
    /// batch reader up front. The fence is consulted only afterwards, one project at a time, so the
    /// writer that just took the project costs the pass that project's content and nothing else.
    @Test("PF2: the session half runs under no project lease, and content is fenced after it")
    func sessionHalfRunsUnfencedAndProjectContentIsFencedAfterIt() async throws {
        let openUUID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-0000000000CC")!
        let openProject = projectFenceProject(openUUID, name: "open")
        let openSession = projectFenceSession("open-session", project: openProject)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let sessionGate = NodeTestSuspensionGate()
        let dataSource = NodeTestDurabilityDataSource(
            sessions: [openSession], projects: [openProject], sessionGate: sessionGate)
        let base = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let durability = await MainActor.run {
            NodeTestProjectTickRuntime(base: base)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: dataSource,
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))

        await releaseProducerTurn(clock)
        await sessionGate.waitUntilReached()
        // Granted, not queued: nothing holds a reader on this project while the session half runs.
        let writer = try await node.projectMutationFence.acquireWriter(
            projectUUID: openUUID, reason: "integrate")
        #expect(writer.projectUUID == openUUID)
        #expect(await node.projectMutationFence.hasPendingWriter(projectUUID: openUUID) == false)

        await sessionGate.release()
        await base.tickEntered.waitUntilCount()
        // The session is captured anyway — a transfer's project writer must not stop the project's
        // other chats from being snapshotted for the duration of the move.
        #expect(await base.snapshot().tickSessions == [[openSession]])
        #expect(await base.snapshot().tickProjects == [[openProject]])
        // The producer parks on its next sleep only once the project loop has run, so an empty log
        // here is the loop's verdict rather than a race with it.
        await clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await durability.projectTickLog().isEmpty)

        await node.projectMutationFence.releaseWriter(writer)
        await clock.releaseOne(duration: .seconds(10))
        await durability.projectTickEntered.waitUntilCount()
        // One entry, from the second pass: the fenced pass really did contribute none.
        #expect(await durability.projectTickLog() == [openUUID])

        await node.stop()
    }

}

/// Two projects that differ only in identity, so a fence assertion cannot pass by accident.
private func projectFenceProject(_ uuid: UUID, name: String) -> HydrangeaService.ProjectInput {
    HydrangeaService.ProjectInput(
        uuid: uuid,
        displayName: name,
        rootPath: "/tmp/\(name)",
        defaultBranch: "main")
}

private func projectFenceSession(
    _ sessionID: String, project: HydrangeaService.ProjectInput
) -> HydrangeaService.SessionInput {
    HydrangeaService.SessionInput(
        sessionID: sessionID,
        worktreePath: "\(project.rootPath)/\(sessionID)",
        branch: "agent/\(sessionID)",
        baseSHA: "base",
        project: project)
}

/// The per-project half of a pass, made observable.
///
/// `tickProject` is defaulted to nothing on the runtime protocol, so the shared node double
/// inherits it and the producer's project loop leaves no trace — which is exactly the granularity
/// these fence tests are about. This forwards every other requirement to that shared double, so
/// `snapshot()`, `tickEntered` and every existing assertion keep meaning what they meant, and adds
/// the two things the loop needs: which projects were asked to produce content, in order, and a
/// per-project gate that parks the pass *inside* one project's turn, while that project's reader
/// lease — and only that project's — is held.
///
/// `tickSessions` is deliberately not implemented here: inheriting its default routes the session
/// half through `tick`, which is where the shared double already records.
@MainActor
private final class NodeTestProjectTickRuntime: HydrangeaDurabilityRuntime, @unchecked Sendable {
    let base: NodeTestDurabilityRuntime
    let projectTickEntered = NodeTestCounterSignal()
    private let projectTickGates: [UUID: NodeTestSuspensionGate]
    private var projectTicks: [UUID] = []

    init(
        base: NodeTestDurabilityRuntime,
        projectTickGates: [UUID: NodeTestSuspensionGate] = [:]
    ) {
        self.base = base
        self.projectTickGates = projectTickGates
    }

    /// The projects this pass produced content for, in the order it asked. A project the fence
    /// refused never appears.
    func projectTickLog() -> [UUID] { projectTicks }

    func tickProject(_ project: HydrangeaService.ProjectInput, now: Date) async {
        _ = now
        projectTicks.append(project.uuid)
        await projectTickEntered.record()
        if let gate = projectTickGates[project.uuid] { await gate.wait() }
    }

    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)? {
        get { base.onHeadAdvanced }
        set { base.onHeadAdvanced = newValue }
    }
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)? {
        get { base.onLockLedgerAdvanced }
        set { base.onLockLedgerAdvanced = newValue }
    }
    var advertisementDidChange: (@Sendable (HydrangeaStorageAdvertisement) async -> Void)? {
        get { base.advertisementDidChange }
        set { base.advertisementDidChange = newValue }
    }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async {
        await base.tick(sessions: sessions, projects: projects, now: now)
    }
    func tickSession(_ session: HydrangeaService.SessionInput) async {
        await base.tickSession(session)
    }
    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        await base.updatePolicy(policy)
    }
    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        await base.replacePlacementRoster(roster)
    }
    func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement? {
        await base.currentStorageAdvertisement()
    }
    func storagePolicy() async -> HydrangeaStoragePolicy { await base.storagePolicy() }
    func updatePeerConnections(_ connections: [String: Bool]) async {
        await base.updatePeerConnections(connections)
    }
    func retireSession(_ sessionID: String, repoPath: String) async {
        await base.retireSession(sessionID, repoPath: repoPath)
    }
    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        try await base.fetchCopies(
            projectUUID: projectUUID, candidates: candidates, progress: progress)
    }
    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        try await base.restoreWorktree(
            projectRepoPath: projectRepoPath, projectUUID: projectUUID, sessionID: sessionID,
            at: worktreePath, manifestID: manifestID, candidates: candidates, progress: progress)
    }
    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        base.activateReplication(transport: transport)
    }
    func deactivateReplication() { base.deactivateReplication() }
    func reconcile(peers: [String]) async { await base.reconcile(peers: peers) }
    func observePeerHead(
        _ head: HydrangeaHead, from deviceID: String, candidates: [String]
    ) async {
        await base.observePeerHead(head, from: deviceID, candidates: candidates)
    }
    func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead] {
        await base.headsSnapshot(projectUUID: projectUUID)
    }
    func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.manifestBlob(id: id, projectUUID: projectUUID)
    }
    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await base.shardBlob(id: id, projectUUID: projectUUID)
    }
    func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord,
        project: HydrangeaService.ProjectInput,
        sessionDeviceID: String?
    ) async {
        await base.appendLockEvent(record, project: project, sessionDeviceID: sessionDeviceID)
    }
    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        await base.remoteLockAuthority(projectUUID: projectUUID, localDeviceID: localDeviceID)
    }
    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await base.lockFenceSatisfied(heads, projectRoots: projectRoots)
    }
    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        await base.produceSessionHistoryNow(session)
    }
    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        await base.produceBaseHistoryNow(project, branch: branch)
    }
    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        await base.lockFold(projectUUID: projectUUID)
    }
    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        await base.storeSnapshot(peers: peers)
    }
    func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport {
        await base.collectGarbage(
            projectUUID: projectUUID, mode: mode, now: now, fullModePolicy: fullModePolicy)
    }
    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?, connectedPeers: Set<String>,
        now: Date, inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        await base.runStorageEvictionPass(
            inventory: inventory, connectedPeers: connectedPeers, now: now, inspectAll: inspectAll)
    }
    func reconcileHoldingLedgers(now: Date) async {
        await base.reconcileHoldingLedgers(now: now)
    }
    func recoverPendingEvictions() async -> [UUID] { await base.recoverPendingEvictions() }
    func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int) {
        await base.evictionRecoveryCounts()
    }
    func locallyEvictedProjects() async -> Set<UUID>? { await base.locallyEvictedProjects() }
    func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission {
        await base.captureAdmission(projectUUID: projectUUID)
    }
    func reevaluateBudget() async { await base.reevaluateBudget() }
    func knownStoreProjects() async -> [UUID] { await base.knownStoreProjects() }
    func evictStoreProject(_ projectUUID: UUID) async {
        await base.evictStoreProject(projectUUID)
    }
}

private func releaseProducerTurn(_ clock: NodeTestClockProbe) async {
    await clock.waitUntilSleeping(duration: .seconds(10))
    await clock.releaseOne(duration: .seconds(10))
}

private func nodeTestHead(projectUUID: UUID, snapshotSeq: UInt64) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "manifest-\(snapshotSeq)",
        ownerGeneration: 1,
        snapshotSeq: snapshotSeq)
}

// MARK: - Retained roots through the producer's transport

