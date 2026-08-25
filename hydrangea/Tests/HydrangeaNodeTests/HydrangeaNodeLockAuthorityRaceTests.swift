import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

/// The node-owned lock authority under concurrency (HYDRANGEA_SDK_DESIGN phase 3 §10.4): two
/// devices racing one session id, the locality snapshot that must never be cached across
/// decisions, the §13.12 clear-after-quiesce ordering, and a producer that stops mid-acquire.
///
/// Every race here is built from suspension gates, never from sleeps: the interleaving is chosen by
/// the test, so a regression fails every run rather than one in fifty.
@Suite("HydrangeaNode Phase 3 lock authority races")
struct HydrangeaNodeLockAuthorityRaceTests {

    @Test("two devices racing one session id leave the map and the refusals agreeing")
    func twoDevicesRacingOneSessionIDAgreeWithTheRefusals() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let gate = NodeTestSuspensionGate()
        let engine = HydrangeaLockManager()
        let dataSource = LockRaceDataSource(
            gate: gate, preparationOutcomes: ["remote-session": .clean])
        let authority = lockRaceAuthority(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        let request = lockRaceRequest(session: "remote-session", project: projectUUID)

        // Both acquires park inside the ONE locality fetch each decision takes, so neither has
        // recorded an origin when the other starts — the window §17.5's second refusal cannot see.
        async let first = authority.acquire(request, from: "device-1")
        async let second = authority.acquire(request, from: "device-2")
        await gate.waitUntilReached(2)
        await gate.release()
        let outcomes = await [first, second]

        // At least one device holds; the loser either lost the map race or was refused by the
        // second refusal, and both orderings are honest. What must NOT vary is the agreement
        // between the recorded origin and who is allowed to release.
        #expect(outcomes.contains(.granted))
        #expect(await engine.heldPaths(session) == ["Sources"])
        let owner = try #require(await authority.remoteLockSessions[session]?.deviceID)
        #expect(owner == "device-1" || owner == "device-2")

        let loser = owner == "device-1" ? "device-2" : "device-1"
        await authority.release(
            lockRaceRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: loser)
        #expect(await engine.heldPaths(session) == ["Sources"])
        await authority.release(
            lockRaceRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: owner)
        #expect(await engine.heldPaths(session).isEmpty)
        #expect(await authority.sessionIsRemote(session) == false)
    }

    @Test("§13.5: locality is re-fetched per decision, never carried over from the last one")
    func localityIsRefetchedForEveryDecision() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "moving-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["moving-session": .clean])
        let authority = lockRaceAuthority(engine: engine, durability: dataSource)
        await authority.installCollaborators()

        // Decision 1: the session runs on its own host, absent from this one's batch.
        #expect(
            await authority.acquire(
                lockRaceRequest(session: "moving-session", project: projectUUID),
                from: "device-1") == .granted)

        // The session moved HERE — a resume, a takeover — and now has a live controller. A cached
        // snapshot would keep answering "remote" and let its old host keep arbitrating for it.
        await dataSource.stage(lockContexts: [
            lockRaceContext(
                projectUUID: projectUUID,
                sessions: [lockRaceSession("moving-session", liveness: .liveController)])
        ])
        #expect(
            await authority.acquire(
                lockRaceRequest(
                    session: "moving-session", project: projectUUID, paths: ["Tests"]),
                from: "device-1") == .cancelled)
        #expect(await engine.heldPaths(session) == ["Sources"])

        // Three fetches, and the arithmetic is the pin: one per authorization decision (2) plus the
        // one update-on-grant takes to resolve the granted session's domain (1). Any caching drops
        // this, and the refusal above flips with it.
        #expect(await dataSource.lockSnapshot().lockContextCalls == 3)
    }

    @Test("§13.12: the origin record outlives the release append it attributes")
    func originRecordOutlivesTheReleaseAppendItAttributes() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockRaceAuthority(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        let observations = LockRaceObservations()
        // Wrap — not replace — the installed collaborator, so every record the engine publishes is
        // observed with the map exactly as the real append saw it.
        await engine.setLedgerAppend { [authority, observations] record in
            await authority.appendLedgerRecord(record)
            await observations.record(kind: record.kind, isRemote: authority.sessionIsRemote(session))
        }

        #expect(
            await authority.acquire(
                lockRaceRequest(session: "remote-session", project: projectUUID),
                from: "device-1") == .granted)
        await authority.release(
            lockRaceRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-1")

        let observed = await observations.all()
        #expect(observed.map(\.kind) == [.acquired, .released])
        // Clearing the record before `ledgerQuiesce()` would publish the release with no origin —
        // the event would lose its device and its project and be dropped on the floor.
        #expect(observed.map(\.isRemote) == [true, true])
        // ...and only then does it retire.
        #expect(await authority.sessionIsRemote(session) == false)
    }

    @Test("a producer that stops mid-acquire closes the ledger gate and uninstalls nothing")
    func producerStoppingMidAcquireClosesTheGateWithoutUninstalling() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let head = lockRaceHead(projectUUID: projectUUID)
        let gate = NodeTestSuspensionGate()
        let dataSource = LockRaceDataSource(
            gate: gate, preparationOutcomes: ["remote-session": .clean])
        let fixture = await makeLockRaceNodeRoute(projectUUID: projectUUID, dataSource: dataSource)
        await fixture.node.start()

        let acquire = Task { [node = fixture.node] in
            await node.lockAcquire(
                lockRaceRequest(session: "remote-session", project: projectUUID),
                from: "device-1")
        }
        await gate.waitUntilReached(1)
        // The generation goes down while a peer's acquire is suspended inside it. Reachable
        // through the node actor precisely because the acquire left it suspended at an await.
        await fixture.node.stop()
        await gate.release()

        // The decision still completes, and it completes as a GRANT: a stopped producer is not a
        // reason to strand a peer, and the lock it took is real.
        #expect(await acquire.value == .granted)
        #expect(await fixture.engine.heldPaths(session) == ["Sources"])
        // Its ledger event is dropped, though — `producerIsRunning()` is the store's admission
        // barrier and it closed first.
        #expect(await MainActor.run { fixture.durability.snapshot().lockCallbacks } == 0)

        // The collaborators are still installed. The fence check is the discriminator: the node's
        // implementation builds its project-root map from `lockContexts()`, so a fenced release
        // that consults the data source proves the closure is still the node's. Had
        // `stopDurabilityProducer` uninstalled it, the engine's unset check would fail OPEN — the
        // same freed path, reached by handing out content this device may not hold.
        let before = await dataSource.lockContextCallCount()
        await fixture.engine.release(session, paths: ["Sources"], requiredHeads: [head])
        #expect(await dataSource.lockContextCallCount() == before + 1)
        #expect(await fixture.engine.allReleasingPaths().isEmpty)
    }
}

// MARK: - Fixtures

/// A data source whose locality fetch parks on a gate, which is what opens the window two racing
/// decisions need. Everything else is the minimum a lock decision touches.
private actor LockRaceDataSource: HydrangeaDurabilityDataSource {
    private let gate: NodeTestSuspensionGate?
    private var contexts: [HydrangeaLockContext]
    private let preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome]
    private var lockContextCalls = 0

    init(
        gate: NodeTestSuspensionGate? = nil,
        contexts: [HydrangeaLockContext] = [],
        preparationOutcomes: [String: HydrangeaLockPreparationBatchResult.Outcome] = [:]
    ) {
        self.gate = gate
        self.contexts = contexts
        self.preparationOutcomes = preparationOutcomes
    }

    func capturableSessions() async -> [HydrangeaService.SessionInput] { [] }
    func projectInputs() async -> [HydrangeaService.ProjectInput] { [] }
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory] { [] }

    func lockContexts() async -> [HydrangeaLockContext] {
        lockContextCalls += 1
        let captured = contexts
        if let gate { await gate.wait() }
        return captured
    }

    func prepareWorktreesForLockGrant(
        _ batch: HydrangeaLockPreparationBatch
    ) async -> HydrangeaLockPreparationBatchResult {
        HydrangeaLockPreparationBatchResult(items: batch.items.map { item in
            HydrangeaLockPreparationBatchResult.Item(
                sessionID: item.sessionID,
                outcome: preparationOutcomes[item.sessionID] ?? .failed(reason: "not staged"))
        })
    }

    func lockContextCallCount() -> Int { lockContextCalls }
}

private actor LockRaceObservations {
    struct Observation: Sendable, Equatable {
        let kind: HydrangeaLockEvent.Kind
        let isRemote: Bool
    }

    private var observations: [Observation] = []

    func record(kind: HydrangeaLockEvent.Kind, isRemote: Bool) {
        observations.append(Observation(kind: kind, isRemote: isRemote))
    }

    func all() -> [Observation] { observations }
}

private struct LockRaceNodeRoute: Sendable {
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let engine: HydrangeaLockManager
    let durability: NodeTestDurabilityRuntime
}

private func makeLockRaceNodeRoute(
    projectUUID: UUID, dataSource: any HydrangeaDurabilityDataSource
) async -> LockRaceNodeRoute {
    let provider = HydrangeaOwnerDeviceIDProvider()
    let durability = await MainActor.run {
        NodeTestDurabilityRuntime(
            ownerDeviceID: provider, emittedHead: lockRaceHead(projectUUID: projectUUID))
    }
    let engine = HydrangeaLockManager()
    let runtime = NodeTestRuntime(
        durabilityDataSource: dataSource,
        durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
        ownerDeviceIDProvider: provider,
        lockEngine: engine,
        timeoutClock: NodeTestClockProbe())
    return LockRaceNodeRoute(
        runtime: runtime,
        node: runtime.makeNode(enabled: [.lan]),
        engine: engine,
        durability: durability)
}

private func lockRaceAuthority(
    engine: HydrangeaLockManager,
    durability: any HydrangeaDurabilityDataSource
) -> HydrangeaLockAuthority {
    let provider = HydrangeaOwnerDeviceIDProvider()
    provider.install("host-A")
    return HydrangeaLockAuthority(
        engine: engine, durability: durability,
        runtimeBox: HydrangeaDurabilityRuntimeBox(), ownerDeviceIDProvider: provider)
}

private func lockRaceContext(
    projectUUID: UUID, sessions: [HydrangeaLockSessionContext]
) -> HydrangeaLockContext {
    HydrangeaLockContext(
        project: HydrangeaLockProjectContext(
            uuid: projectUUID,
            rootPath: "/tmp/lock-race/\(projectUUID.uuidString)",
            defaultBranch: "main",
            isNucleicControlled: true,
            resolvedTrunkPath: nil),
        sessions: sessions)
}

private func lockRaceSession(
    _ sessionID: String, liveness: HydrangeaLockSessionContext.Liveness
) -> HydrangeaLockSessionContext {
    HydrangeaLockSessionContext(
        sessionID: sessionID,
        liveness: liveness,
        worktreePath: "/tmp/lock-race/\(sessionID)",
        branch: "nucleic/\(sessionID)",
        parentRef: "main",
        rootRef: "main",
        domainRef: "main",
        domainOrigin: .rootRef,
        isNvrsionTrunkSession: false,
        lockOwnerSessionID: nil)
}

private func lockRaceRequest(
    session: String, project: UUID, paths: [String]? = ["Sources"]
) -> HydrangeaLockRequest {
    HydrangeaLockRequest(
        requestID: "request-\(session)",
        projectUUID: project,
        domainRef: "main",
        sessionID: session,
        paths: paths)
}

private func lockRaceHead(projectUUID: UUID) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "manifest-1",
        ownerGeneration: 1,
        snapshotSeq: 1)
}
