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

    @Test("§17.5 refusal 4: a release from a device that does not own the session is ignored")
    func releaseRefusesADeviceThatDoesNotOwnTheSession() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        let request = lockAuthorityTestRequest(session: "remote-session", project: projectUUID)
        #expect(await authority.acquire(request, from: "device-1") == .granted)

        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-2") == false)
        #expect(await engine.heldPaths(session) == ["Sources"])

        // The owning device's release is still honored — the refusal is about identity, not state.
        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-1"))
        #expect(await engine.heldPaths(session).isEmpty)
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

    @Test("a device that comes back resets the unreachable clock")
    func reachableAgainResetsTheUnreachableClock() async throws {
        let projectUUID = UUID()
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        #expect(await authority.acquire(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
            from: "device-1") == .granted)
        let start = Date(timeIntervalSince1970: 1_700_000_000)

        _ = await authority.expireUnreachableHolders(reachable: [], now: start, after: 900)
        _ = await authority.expireUnreachableHolders(
            reachable: ["device-1"], now: start.addingTimeInterval(600), after: 900)
        // Ten minutes later it is gone again: the clock starts over rather than resuming.
        #expect(await authority.expireUnreachableHolders(
            reachable: [], now: start.addingTimeInterval(1_200), after: 900).isEmpty)
        #expect(await engine.heldPaths(SessionID(rawValue: "remote-session")) == ["Sources"])
    }

    @Test("an expired holder's late release is acknowledged, and only from its own device")
    func expiredHolderReleaseIsAcknowledgedFromItsOwnDevice() async throws {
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
        #expect(await authority.takeOverRemoteHolder(session, now: Date())?.paths == ["Sources"])
        #expect(await engine.heldPaths(session).isEmpty)

        // Another device naming it is still refused...
        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-2") == false)
        // ...while the returning holder's own retry is acknowledged, so it stops retrying.
        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-1"))
        // And it can arbitrate afresh like any chat.
        #expect(await authority.acquire(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
            from: "device-1") == .granted)
        #expect(await engine.heldPaths(session) == ["Sources"])
    }

    @Test("§17.5 refusal 5: a release naming a different project than the origin is ignored")
    func releaseRefusesAProjectThatDoesNotMatchTheOrigin() async throws {
        let projectUUID = UUID()
        let otherProjectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()
        #expect(
            await authority.acquire(
                lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
                from: "device-1") == .granted)

        #expect(await authority.release(
            lockAuthorityTestRequest(
                session: "remote-session", project: otherProjectUUID, paths: nil),
            from: "device-1") == false)
        #expect(await engine.heldPaths(session) == ["Sources"])

        #expect(await authority.release(
            lockAuthorityTestRequest(session: "remote-session", project: projectUUID, paths: nil),
            from: "device-1"))
        #expect(await engine.heldPaths(session).isEmpty)
    }

    // MARK: - Remoteness by absence (§13.0/§17.5)

    @Test("a session absent from every context is remote, and `dormant` is not `live`")
    func acquireAuthorizesASessionAbsentFromEveryContext() async throws {
        let projectUUID = UUID()
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        // The batch is complete over this host's live controllers, so it lists OTHER sessions —
        // including a dormant row for the very id being acquired. Locality is `liveController`,
        // nothing weaker: a dormant row is a session this host once knew, not one it runs.
        await dataSource.stage(lockContexts: [
            lockAuthorityTestContext(
                projectUUID: projectUUID,
                sessions: [
                    lockAuthorityTestSession("other-session", liveness: .liveController),
                    lockAuthorityTestSession("remote-session", liveness: .dormant),
                ])
        ])
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()

        #expect(
            await authority.acquire(
                lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
                from: "device-1") == .granted)
        #expect(await engine.heldPaths(SessionID(rawValue: "remote-session")) == ["Sources"])
    }

    @Test("A1: the unattached context refuses the acquire — an ephemeral chat is still local")
    func unattachedContextRefusesTheAcquire() async throws {
        let projectUUID = UUID()
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        // The whole reason `project` is optional: an out-of-project chat runs a full agent (live
        // controller) with no project row. Filtering the batch by project here would authorize a
        // remote steal of its id.
        await dataSource.stage(lockContexts: [
            HydrangeaLockContext(
                project: nil,
                sessions: [lockAuthorityTestSession("ephemeral-chat", liveness: .liveController)])
        ])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()

        #expect(
            await authority.acquire(
                lockAuthorityTestRequest(session: "ephemeral-chat", project: projectUUID),
                from: "peer-device") == .cancelled)
        #expect(await engine.heldPaths(SessionID(rawValue: "ephemeral-chat")).isEmpty)
    }

    // MARK: - Update-on-grant (LOCKING §4.5, §2 precedence)

    @Test("a preparation gap keeps the lock HELD and the batch names the ROOT ref")
    func preparationGapsKeepTheLockHeld() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "local-session")
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        // `rootRef` and `parentRef` deliberately differ: LOCKING invariant 2 says the domain is the
        // ROOT ref (the parent ref is the release *target*), and the host ships it resolved.
        await dataSource.stage(lockContexts: [
            lockAuthorityTestContext(
                projectUUID: projectUUID,
                sessions: [
                    lockAuthorityTestSession(
                        "local-session", liveness: .liveController, parentRef: "dev",
                        rootRef: "main", domainRef: "main")
                ])
        ])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)
        await authority.installCollaborators()

        // Nothing staged for this session, so the facade answers `.failed` — the "host could not
        // prepare at all" case the engine's three-case result cannot express.
        let outcome = await engine.acquire(session, domain: LockDomain("main"), files: ["Sources"])
        guard case .updateConflict(let conflicted) = outcome else {
            Issue.record("a preparation that did not demonstrably succeed must not grant clean")
            return
        }
        #expect(conflicted.isEmpty)
        // Fail closed, LOCKING §4.5: the lock is HELD and the session pauses. Never `.clean`.
        #expect(await engine.heldPaths(session) == ["Sources"])

        let batch = try #require(await dataSource.lockSnapshot().preparedBatches.first)
        #expect(batch.items.count == 1)
        #expect(batch.items.first?.sessionID == "local-session")
        #expect(batch.items.first?.domainRef == "main")
        #expect(batch.items.first?.paths == ["Sources"])
    }

    @Test("LOCKING §11: the holder of record is the supervisor the host folded in")
    func holderOfRecordFollowsTheFoldedSupervisor() async throws {
        let projectUUID = UUID()
        let contexts = [
            lockAuthorityTestContext(
                projectUUID: projectUUID,
                sessions: [
                    lockAuthorityTestSession(
                        "worker", liveness: .liveController, lockOwnerSessionID: "supervisor"),
                    lockAuthorityTestSession("supervisor", liveness: .liveController),
                ])
        ]
        let authority = lockAuthorityUnderTest(
            engine: HydrangeaLockManager(), durability: NodeTestDurabilityDataSource())

        #expect(await authority.holderOfRecord("worker", in: contexts) == "supervisor")
        #expect(await authority.holderOfRecord("supervisor", in: contexts) == "supervisor")
        // A session the batch does not know at all is its own holder — never nil, never a guess.
        #expect(await authority.holderOfRecord("stranger", in: contexts) == "stranger")
    }

    // MARK: - Fence check (§13.1/§13.2 — never fail open)

    @Test("the fence answers UNSATISFIED with no runtime, and the path stays parked")
    func fenceCheckAnswersUnsatisfiedWithoutARuntime() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "landing-session")
        let other = SessionID(rawValue: "waiting-session")
        let engine = HydrangeaLockManager()
        let head = lockAuthorityTestHead(projectUUID: projectUUID)
        // An EMPTY box: the node exists but its durability runtime does not (pre-install, or a
        // generation that failed to construct one).
        let authority = lockAuthorityUnderTest(
            engine: engine, durability: NodeTestDurabilityDataSource())
        await authority.installCollaborators()

        #expect(await authority.fenceSatisfied([head]) == false)

        _ = await engine.acquire(session, domain: LockDomain("main"), files: ["Sources"])
        await engine.release(session, paths: ["Sources"], requiredHeads: [head])
        // `?? false` is what parks the path: an unsatisfied fence leaves it `releasing`, so the
        // lock is still effectively held and a competing acquire still blocks. `?? true` here
        // would hand a peer files whose content this device does not hold.
        #expect(await engine.allReleasingPaths() == ["Sources"])
        #expect(await engine.wouldBlock(other, domain: LockDomain("main"), files: ["Sources"]))
    }

    // MARK: - Authority resolution (§17.3)

    @MainActor
    @Test("§10.4.1: authority resolution against a two-host lock chain")
    func authorityResolutionAgainstATwoHostStore() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lock-authority-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectUUID = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("host-A")
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: .live, root: root, escrow: .none, ownerDeviceID: provider)
        let authority = HydrangeaLockAuthority(
            engine: HydrangeaLockManager(),
            durability: NodeTestDurabilityDataSource(),
            runtimeBox: box,
            ownerDeviceIDProvider: provider)
        let service = try #require(await box.withRuntime { $0 } as? HydrangeaService)
        // This host is the producer in this scenario; the `.none` seam is only here to keep the
        // Keychain out of the test. Say so explicitly now that custody enforces mint authority.
        service.custody.bindMintAuthority(canMintProjectKeys: true)
        _ = try service.custody.ensureKey(for: projectUUID)
        let project = HydrangeaManifest.ProjectRef(uuid: projectUUID)

        // Host B opened the chain: it is the authority for this project's domains, so this host
        // must route its arbitration over the wire.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-B"),
            project: project, ownerDeviceID: "host-B", generation: 1)
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == "host-B")

        // The authority moved here. `remoteLockAuthority` answers about OTHER hosts only, so the
        // app arbitrates locally again.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-A"),
            project: project, ownerDeviceID: "host-A", generation: 1)
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == nil)

        // No chain at all: bootstrap makes the first host to lock the authority (§17.3).
        #expect(await authority.remoteAuthority(projectUUID: UUID()) == nil)

        // Back to a remote authority, so the corrupt-head case below cannot pass for the wrong
        // reason.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-B"),
            project: project, ownerDeviceID: "host-B", generation: 1)
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == "host-B")

        // A head this host cannot read back — never backfilled, or corrupt. Resolve to nil and
        // arbitrate locally; do not trap on a peer-supplied head.
        try await service.store.advanceHead(
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .lock, sessionID: nil),
                manifestID: "manifest-that-was-never-stored",
                ownerGeneration: 1,
                snapshotSeq: 99))
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == nil)
    }

    @MainActor
    @Test("§17.3 succession: a stamp from a device off the mesh roster is not the authority")
    func authorityResolutionIgnoresAStampFromANonMember() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lock-succession-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectUUID = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("host-A")
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: .live, root: root, escrow: .none, ownerDeviceID: provider)
        // The roster this host would dial a lock verb over, swapped per case below.
        let roster = LockAuthorityRosterStub()
        let authority = HydrangeaLockAuthority(
            engine: HydrangeaLockManager(),
            durability: NodeTestDurabilityDataSource(),
            runtimeBox: box,
            ownerDeviceIDProvider: provider,
            knownMembers: { await roster.value() })
        let service = try #require(await box.withRuntime { $0 } as? HydrangeaService)
        // This host is the producer in this scenario; the `.none` seam is only here to keep the
        // Keychain out of the test. Say so explicitly now that custody enforces mint authority.
        service.custody.bindMintAuthority(canMintProjectKeys: true)
        _ = try service.custody.ensureKey(for: projectUUID)
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-B"),
            project: HydrangeaManifest.ProjectRef(uuid: projectUUID),
            ownerDeviceID: "host-B", generation: 1)

        // Roster unknown (no committed server generation): keep the pre-existing fail-closed
        // wait. Adopting here would hand a genuinely remote project's authority to this host
        // during every startup race.
        await roster.set(nil)
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == "host-B")

        // host-B is a paired member — offline is not gone, so §17.3's "unreachable ≠ dead" holds
        // and this host still routes over the wire.
        await roster.set(["host-B", "iphone-1"])
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == "host-B")

        // host-B is not on the roster: nothing will ever answer a §17.5 verb for it (PeerClient
        // dials `liveClients`, which only ever contains paired devices). That is authority loss,
        // not a partition — arbitrate locally rather than waiting forever.
        await roster.set(["iphone-1"])
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == nil)

        // The degenerate mesh-of-one this bug actually bit: an empty roster and a stamp left by
        // this machine's own previous host identity.
        await roster.set([])
        #expect(await authority.remoteAuthority(projectUUID: projectUUID) == nil)
    }

    // MARK: - Ledger attribution (§17.2)

    @Test("the ledger project resolves live controller, then wire origin, then domain")
    func ledgerProjectResolvesInThreeStepsInOrder() async throws {
        let controlled = UUID()
        let uncontrolled = UUID()
        let engine = HydrangeaLockManager()
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        let authority = lockAuthorityUnderTest(engine: engine, durability: dataSource)

        let contexts = [
            lockAuthorityTestContext(
                projectUUID: controlled,
                sessions: [
                    lockAuthorityTestSession("live-session", liveness: .liveController),
                    lockAuthorityTestSession("dormant-session", liveness: .dormant),
                ])
        ]
        // 1. A live controller on this host.
        let liveRecord = HydrangeaLockLedgerRecord(
            kind: .acquired, domain: LockDomain("main"),
            session: SessionID(rawValue: "live-session"), paths: ["Sources"])
        #expect(await authority.ledgerProject(for: liveRecord, in: contexts)?.uuid == controlled)

        // 2. The wire origin — the record written by the acquire, which is why a remote session's
        //    events are attributed at all (it has no local controller by design).
        await authority.installCollaborators()
        #expect(
            await authority.acquire(
                lockAuthorityTestRequest(session: "remote-session", project: controlled),
                from: "device-1") == .granted)
        let remoteRecord = HydrangeaLockLedgerRecord(
            kind: .acquired, domain: LockDomain("other"),
            session: SessionID(rawValue: "remote-session"), paths: ["Sources"])
        #expect(await authority.ledgerProject(for: remoteRecord, in: contexts)?.uuid == controlled)

        // 3. Else any LIVE session sharing the domain — a dormant row must not attribute.
        let domainRecord = HydrangeaLockLedgerRecord(
            kind: .released, domain: LockDomain("main"), session: nil, paths: ["Sources"])
        #expect(await authority.ledgerProject(for: domainRecord, in: contexts)?.uuid == controlled)

        // A hit in a project that is not Nucleic Control resolves to nil rather than falling
        // through to a later step: locking is Control-only, and step 3 must not "rescue" it —
        // which it cannot, because a non-control session carries no `domainRef` to match.
        let uncontrolledContexts = [
            lockAuthorityTestContext(
                projectUUID: uncontrolled, isNucleicControlled: false,
                sessions: [
                    lockAuthorityTestSession(
                        "live-session", liveness: .liveController, parentRef: nil, rootRef: nil,
                        domainRef: nil)
                ])
        ]
        #expect(await authority.ledgerProject(for: liveRecord, in: uncontrolledContexts) == nil)
        #expect(await authority.ledgerProject(for: domainRecord, in: uncontrolledContexts) == nil)
    }

    @Test("the ledger append is gated on the running producer, never on the runtime alone")
    func ledgerAppendIsGatedOnTheRunningProducer() async throws {
        let projectUUID = UUID()
        let provider = HydrangeaOwnerDeviceIDProvider()
        provider.install("host-A")
        let head = lockAuthorityTestHead(projectUUID: projectUUID)
        let durabilityRuntime = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider, emittedHead: head)
        }
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: NodeTestDurabilityFactoryProbe(runtime: durabilityRuntime).factory,
            root: FileManager.default.temporaryDirectory,
            escrow: .none,
            ownerDeviceID: provider)
        let dataSource = NodeTestDurabilityDataSource()
        await dataSource.stage(lockContexts: [
            lockAuthorityTestContext(
                projectUUID: projectUUID,
                sessions: [lockAuthorityTestSession("live-session", liveness: .liveController)])
        ])
        let authority = HydrangeaLockAuthority(
            engine: HydrangeaLockManager(), durability: dataSource, runtimeBox: box,
            ownerDeviceIDProvider: provider)
        let record = HydrangeaLockLedgerRecord(
            kind: .acquired, domain: LockDomain("main"),
            session: SessionID(rawValue: "live-session"), paths: ["Sources"])

        // Installed but not producing: the store's admission barrier is the producer flag, not the
        // mere existence of a runtime.
        await authority.appendLedgerRecord(record)
        #expect(await MainActor.run { durabilityRuntime.snapshot().lockCallbacks } == 0)

        await box.startProducing()
        await authority.appendLedgerRecord(record)
        #expect(await MainActor.run { durabilityRuntime.snapshot().lockCallbacks } == 1)

        // A record whose domain resolves to no enrolled control project is dropped, not guessed at.
        let unknown = HydrangeaLockLedgerRecord(
            kind: .acquired, domain: LockDomain("no-such-domain"), session: nil, paths: ["Sources"])
        await authority.appendLedgerRecord(unknown)
        #expect(await MainActor.run { durabilityRuntime.snapshot().lockCallbacks } == 1)
    }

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

    @Test("A6: the fence pump fires after the install, on every producer generation")
    func fencePumpFiresAfterCollaboratorsInstallOnEveryGeneration() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "landing-session")
        let head = lockAuthorityTestHead(projectUUID: projectUUID)
        let fixture = await makeLockAuthorityNodeRoute(projectUUID: projectUUID)
        let domain = LockDomain("main")

        // The app's fail-closed bootstrap, installed at launch before the node exists: every fence
        // is unsatisfied, so a landing-driven release parks its paths.
        await fixture.engine.setFenceCheck { _ in false }
        _ = await fixture.engine.acquire(session, domain: domain, files: ["Sources"])
        await fixture.engine.release(session, paths: ["Sources"], requiredHeads: [head])
        #expect(await fixture.engine.allReleasingPaths() == ["Sources"])

        // Starting the producer installs the node's live fence check and THEN pumps. Nothing else
        // re-drives a parked path: `reconcileLocks()` never calls `recheckFences()`, and `isIdle()`
        // reports true for a table holding only fenced paths.
        // The pump is a follow-up of the start (the 1034 start no longer waits for it), so it is
        // awaited with a bounded poll rather than read when `start()` returns.
        await fixture.node.start()
        #expect(await Self.pollUntilNothingIsReleasing(fixture.engine))

        // Second generation: stop, re-park behind the app's bootstrap, restart. The pump is not a
        // one-shot at first launch.
        await fixture.node.stop()
        await fixture.engine.setFenceCheck { _ in false }
        _ = await fixture.engine.acquire(session, domain: domain, files: ["Sources"])
        await fixture.engine.release(session, paths: ["Sources"], requiredHeads: [head])
        #expect(await fixture.engine.allReleasingPaths() == ["Sources"])

        await fixture.node.start()
        #expect(await Self.pollUntilNothingIsReleasing(fixture.engine))

        await fixture.node.stop()
    }

    /// Polls every 5 ms, up to 5 s, until `engine` has no fenced path; false when it never does.
    private static func pollUntilNothingIsReleasing(_ engine: HydrangeaLockManager) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await engine.allReleasingPaths().isEmpty { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await engine.allReleasingPaths().isEmpty
    }

    @Test("the node borrows the app's engine — the authority never constructs one")
    func nodeArbitratesInTheInjectedEngine() async throws {
        let projectUUID = UUID()
        let session = SessionID(rawValue: "remote-session")
        let fixture = await makeLockAuthorityNodeRoute(projectUUID: projectUUID)
        await fixture.dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        await fixture.node.start()

        #expect(
            await fixture.node.lockAcquire(
                lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
                from: "device-1") == .granted)
        // The paths land in the engine the HARNESS injected. One engine per process is what makes
        // LOCKING §11 re-entrancy work; a node-constructed engine would arbitrate in a parallel
        // universe and every local session would still see the files free.
        #expect(await fixture.engine.heldPaths(session) == ["Sources"])
        #expect(fixture.runtime.lockEngine === fixture.engine)

        await fixture.node.stop()
    }

    // MARK: - The reap exemption (§17.5, LOCKING §6.2)

    @Test("a wire-arbitrated session survives a reconcile pass with no local controller")
    func wireArbitratedSessionSurvivesAReconcilePassWithNoLocalController() async throws {
        let projectUUID = UUID()
        let remote = SessionID(rawValue: "remote-session")
        let abandoned = SessionID(rawValue: "abandoned-session")
        let fixture = await makeLockAuthorityNodeRoute(projectUUID: projectUUID)
        await fixture.dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        await fixture.node.start()
        #expect(
            await fixture.node.lockAcquire(
                lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
                from: "device-1") == .granted)
        _ = await fixture.engine.acquire(
            abandoned, domain: LockDomain("main"), files: ["Tests"])

        // The app's reconcile sweep, transposed: a session holding locks with no live controller is
        // released — EXCEPT one this host wire-arbitrated, which has no local controller BY DESIGN.
        for holder in await fixture.engine.sessionsHoldingLocks() {
            if await fixture.node.lockSessionIsRemote(holder) { continue }
            await fixture.engine.releaseAll(holder)
        }

        #expect(await fixture.engine.heldPaths(remote) == ["Sources"])
        #expect(await fixture.engine.heldPaths(abandoned).isEmpty)

        await fixture.node.stop()
    }

    @Test("a parked remote waiter is not reaped as dead when the holder releases")
    func parkedRemoteWaiterIsNotReapedAsDead() async throws {
        let projectUUID = UUID()
        let remote = SessionID(rawValue: "remote-session")
        let holder = SessionID(rawValue: "holder-session")
        let fixture = await makeLockAuthorityNodeRoute(projectUUID: projectUUID)
        await fixture.dataSource.stage(preparationOutcomes: ["remote-session": .clean])
        await fixture.node.start()
        // The app's reap check, which stays app-owned on BOTH routes but now has to ASK the node
        // for the origin record it used to own.
        await fixture.engine.setReapCheck { [node = fixture.node] session in
            await !node.lockSessionIsRemote(session)
        }
        _ = await fixture.engine.acquire(holder, domain: LockDomain("main"), files: ["Sources"])

        let waiter = Task { [node = fixture.node] in
            await node.lockAcquire(
                lockAuthorityTestRequest(session: "remote-session", project: projectUUID),
                from: "device-1")
        }
        #expect(await lockAuthorityTestYieldUntil { await fixture.engine.isWaiting(remote) })

        // `release` polls, and `poll` reaps first. Reading the exemption re-enters the authority
        // while it is suspended inside this very acquire — which is why that read is a pure map
        // lookup with no engine await in it.
        await fixture.engine.release(holder, paths: ["Sources"])

        #expect(await waiter.value == .granted)
        #expect(await fixture.engine.heldPaths(remote) == ["Sources"])

        await fixture.node.stop()
    }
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

/// A settable stand-in for the node's paired roster, so one test can walk the three answers the
/// succession check distinguishes: unknown (nil), present, absent.
private actor LockAuthorityRosterStub {
    private var members: Set<String>?

    func set(_ members: Set<String>?) { self.members = members }
    func value() -> Set<String>? { members }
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

/// Yields (never sleeps) until `predicate` holds, bounded so a broken hand-off fails the test
/// instead of hanging the suite.
private func lockAuthorityTestYieldUntil(_ predicate: () async -> Bool) async -> Bool {
    for _ in 0..<10_000 {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
