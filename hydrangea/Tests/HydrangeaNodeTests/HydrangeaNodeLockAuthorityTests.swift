import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

/// HYDRANGEA_SHARDING §17.3/§17.5 as the NODE owns them (HYDRANGEA_SDK_DESIGN phase 3): the five
/// wire refusals, remoteness-by-absence, authority resolution against a two-host store, the
/// never-fail-open proxy, and the three collaborators the node installs on the borrowed engine.
///
/// Every case here is portable — no app, no AppKit, no git. The authority is exercised either
/// directly (a bare actor over a borrowed `HydrangeaLockManager`) or through a started node, whose
/// durability producer is what stands it up.
@Suite("HydrangeaNode Phase 3 lock authority")
struct HydrangeaNodeLockAuthorityTests {

    // MARK: - The five §17.5 refusals, node-side

    // These five are the node-route parallel of the app-side refusal pins in
    // `LockLifecycleLeakTests`. They are written out one per test on purpose: a single
    // table-driven case can be silenced wholesale by one edit, five named tests cannot.

    @Test("§17.5 refusal 1: an acquire naming a session with a live controller here is refused")
    func acquireRefusesASessionWithALiveControllerHere() async throws {
        let projectUUID = UUID()
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(lockContexts: [
            lockAuthorityTestContext(
                projectUUID: projectUUID,
                sessions: [lockAuthorityTestSession("local-session", liveness: .liveController)])
        ])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()

        let request = lockAuthorityTestRequest(session: "local-session", project: projectUUID)
        #expect(await authority.acquire(request, from: "peer-device") == .cancelled)
        #expect(await engine.heldPaths(SessionID(rawValue: "local-session")).isEmpty)
        // Exactly one batch for the decision: not cached across decisions (the §13.5 stale-locality
        // bug) and not fetched twice within one (the two refusals would then be able to disagree
        // about locality).
        #expect(await dataSource.lockSnapshot().lockContextCalls == 1)
    }

    @Test("§17.5 refusal 2: a second device cannot claim a session while the first still holds")
    func acquireRefusesASecondDeviceWhileTheFirstStillHolds() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        let request = lockAuthorityTestRequest(session: "remote-session", project: projectUUID)

        #expect(await authority.acquire(request, from: "device-1") == .granted)
        #expect(await engine.heldPaths(session) == ["Sources"])
        #expect(await authority.acquire(request, from: "device-2") == .cancelled)
        // Refused, and the refusal is inert: device-1 still holds and is still the recorded origin.
        #expect(await engine.heldPaths(session) == ["Sources"])

        // A scoped release that empties the claim frees the origin record too.
        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
            from: "device-1"))
        #expect(await engine.heldPaths(session).isEmpty)
        // Re-claimable: a session that moved hosts is not wedged out by its old host's record.
        #expect(await authority.acquire(request, from: "device-2") == .granted)
        #expect(await engine.heldPaths(session) == ["Sources"])
    }

    @Test("§17.5 refusal 3: a release for a session the authority never arbitrated is ignored")
    func releaseRefusesASessionTheAuthorityNeverArbitrated() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "local-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        // A session arbitrating locally: it holds through the engine, never through the wire.
        _ = await engine.acquire(session, domain: LockDomain("main"), files: ["Sources"])

        #expect(await authority.release(
            lockAuthorityTestRequest(session: "local-session", project: projectUUID, paths: nil),
            from: "peer-device") == false)

        // Fail closed: the lock stays HELD. Without this refusal any control-scope peer could
        // free a locally-running session's files mid-edit by naming its id.
        #expect(await engine.heldPaths(session) == ["Sources"])
    }

    // MARK: - Dead holders (§17.8: a remote session's host stops or leaves the mesh)

    @Test("a remote holder's locks release once its device has been unreachable long enough")
    func unreachableRemoteHolderExpiresAfterTheThreshold() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        #expect(await authority.acquire(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
            from: "device-1") == .granted)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        // Reachable: no clock runs, however long it has been.
        #expect(await authority.expireUnreachableHolders(
            reachable: ["device-1"], now: start, after: 900).isEmpty)
        // Gone: the clock starts, and a blip shorter than the threshold releases nothing.
        #expect(await authority.expireUnreachableHolders(
            reachable: [], now: start, after: 900).isEmpty)
        #expect(await authority.unreachableHolders()[session]?.since == start)
        #expect(await authority.expireUnreachableHolders(
            reachable: [], now: start.addingTimeInterval(899), after: 900).isEmpty)
        #expect(await engine.heldPaths(session) == ["Sources"])
        #expect(await authority.sessionIsRemote(session))

        let expired = await authority.expireUnreachableHolders(
            reachable: [], now: start.addingTimeInterval(900), after: 900)
        #expect(expired.map(\.sessionID) == [session])
        #expect(expired.first?.paths == ["Sources"])
        #expect(expired.first?.unreachableSince == start)
        #expect(await engine.heldPaths(session).isEmpty)
        // Its reap exemption ends with it, so a waiter it left parked is not granted to nobody.
        #expect(!(await authority.sessionIsRemote(session)))
    }

    // MARK: - Remoteness by absence (§13.0/§17.5)

    // MARK: - Update-on-grant (LOCKING §4.5, §2 precedence)

    // MARK: - Fence check (§13.1/§13.2 — never fail open)

    // MARK: - Authority resolution (§17.3)

    // MARK: - Ledger attribution (§17.2)

    // MARK: - The node proxy (§10.4.2 — never fail open)

    @Test("§10.4.2: the node answers fail-CLOSED until its authority exists, then serves")
    func nodeAnswersFailClosedBeforeTheAuthorityExists() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let fixture = await makeLockAuthorityNodeRoute(projectUUID: projectUUID)
        await fixture.dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let request = lockAuthorityTestRequest(session: "remote-session", project: projectUUID)

        // The window between a node-owned generation committing its server and its producer going
        // live. Every answer here leaves locks held and arbitration local.
        #expect(await fixture.node.lockWouldBlock(request, from: "device-1"))
        #expect(await fixture.node.lockAcquire(request, from: "device-1") == .cancelled)
        #expect(await fixture.node.lockRelease(request, from: "device-1") == false)
        #expect(await fixture.node.lockRemoteAuthority(projectUUID: projectUUID) == nil)
        #expect(await fixture.node.lockSessionIsRemote(session) == false)
        #expect(await fixture.engine.heldPaths(session).isEmpty)

        // A peer that retries after the producer comes up gets a real decision — the refusal was a
        // "not yet", never a silent grant.
        await fixture.node.start()
        #expect(await fixture.node.lockAcquire(request, from: "device-1") == .granted)
        #expect(await fixture.engine.heldPaths(session) == ["Sources"])
        #expect(await fixture.node.lockSessionIsRemote(session))

        // The ledger stamp names a device that never paired with this host, so no §17.5 verb can
        // ever reach it — §17.3 succession, not a partition (see the succession case above).
        #expect(await fixture.node.lockRemoteAuthority(projectUUID: projectUUID) == nil)

        // Put it on the roster and the same stamp resolves: an authority this host has paired with
        // is routed to over the wire whether or not it is currently online (§17.3 "unreachable ≠
        // dead" — which is exactly the case the succession check must NOT swallow).
        await fixture.runtime.store(generation: 1)
            .upsert(nodeTestDevice(id: "remote-authority"))
        #expect(await fixture.node.lockRemoteAuthority(projectUUID: projectUUID)
            == "remote-authority")

        await fixture.node.stop()
    }

    // MARK: - The reap exemption (§17.5, LOCKING §6.2)

}

// MARK: - Fixtures

private struct LockAuthorityNodeRoute: Sendable {
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let engine: HydrangeaLockManager
    let dataSource: NodeTestDurabilityDataSource
    let durability: NodeTestDurabilityRuntime
    let provider: HydrangeaOwnerDeviceIDProvider
    let clock: NodeTestClockProbe
}

/// A started node with durability running, which is what stands the authority up, and with the
/// producer's tick loop parked on a controllable clock so nothing sleeps.
private func makeLockAuthorityNodeRoute(projectUUID: UUID) async -> LockAuthorityNodeRoute {
    let provider = HydrangeaOwnerDeviceIDProvider()
    let durability = await MainActor.run {
        NodeTestDurabilityRuntime(
            ownerDeviceID: provider,
            emittedHead: lockAuthorityTestHead(projectUUID: projectUUID))
    }
    let engine = HydrangeaLockManager()
    let dataSource = NodeTestDurabilityDataSource()
    let clock = NodeTestClockProbe()
    let runtime = NodeTestRuntime(
        durabilityDataSource: dataSource,
        durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
        ownerDeviceIDProvider: provider,
        lockEngine: engine,
        timeoutClock: clock)
    return LockAuthorityNodeRoute(
        runtime: runtime,
        node: runtime.makeNode(enabled: [.lan]),
        engine: engine,
        dataSource: dataSource,
        durability: durability,
        provider: provider,
        clock: clock)
}

private func lockAuthorityUnderTest(
    engine: HydrangeaLockManager,
    durability: any HydrangeaDurabilityDataSource,
    runtimeBox: HydrangeaDurabilityRuntimeBox = HydrangeaDurabilityRuntimeBox(),
    ownerDeviceID: String = "host-A"
) -> HydrangeaLockAuthority {
    let provider = HydrangeaOwnerDeviceIDProvider()
    provider.install(ownerDeviceID)
    return HydrangeaLockAuthority(
        engine: engine, durability: durability, runtimeBox: runtimeBox,
        ownerDeviceIDProvider: provider)
}

private func lockAuthorityTestContext(
    projectUUID: UUID,
    isNucleicControlled: Bool = true,
    sessions: [HydrangeaLockSessionContext]
) -> HydrangeaLockContext {
    HydrangeaLockContext(
        project: HydrangeaLockProjectContext(
            uuid: projectUUID,
            rootPath: "/tmp/lock-authority/\(projectUUID.uuidString)",
            defaultBranch: "main",
            isNucleicControlled: isNucleicControlled,
            resolvedTrunkPath: nil),
        sessions: sessions)
}

private func lockAuthorityTestSession(
    _ sessionID: String,
    liveness: HydrangeaLockSessionContext.Liveness,
    parentRef: String? = "main",
    rootRef: String? = "main",
    domainRef: String? = "main",
    lockOwnerSessionID: String? = nil
) -> HydrangeaLockSessionContext {
    HydrangeaLockSessionContext(
        sessionID: sessionID,
        liveness: liveness,
        worktreePath: "/tmp/lock-authority/\(sessionID)",
        branch: "nucleic/\(sessionID)",
        parentRef: parentRef,
        rootRef: rootRef,
        domainRef: domainRef,
        domainOrigin: rootRef == nil ? .projectDefaultBranch : .rootRef,
        isNvrsionTrunkSession: false,
        lockOwnerSessionID: lockOwnerSessionID)
}

private func lockAuthorityTestRequest(
    session: String,
    project: UUID,
    paths: [String]? = ["Sources"],
    domainRef: String = "main",
    requiredHeads: [HydrangeaHead]? = nil
) -> HydrangeaLockRequest {
    HydrangeaLockRequest(
        requestID: "request-\(session)",
        projectUUID: project,
        domainRef: domainRef,
        sessionID: session,
        paths: paths,
        requiredHeads: requiredHeads)
}

private func lockAuthorityTestHead(
    projectUUID: UUID, snapshotSeq: UInt64 = 1
) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "manifest-\(snapshotSeq)",
        ownerGeneration: 1,
        snapshotSeq: snapshotSeq)
}

