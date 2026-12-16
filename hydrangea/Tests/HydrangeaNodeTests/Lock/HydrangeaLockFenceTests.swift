import Foundation
import HydrangeaConvergence
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore
@testable import HydrangeaNode

/// OPT-1.5, the autonomous half of the handover fence (no wire field): a host that has SEEN another
/// roster member's head for a project's lock chain (or cannot read a foreign head while another
/// member may exist) is superseded. It grants nothing (A6), never takes the chain back (A5, also on a
/// fresh launch, F1), never leaves a wire-arbitrated or local-implicit grant standing without its
/// ledger record, and never destroys a remote chat's earlier locks while undoing a dropped delta (F2).
///
/// The defect on the unmodified code (probe, `notes/opt-1.5-handover-fsync-baseline.out`): after
/// the successor's `authorityChanged(gen 2)` reached A, `A.remoteAuthority == B` yet A granted a wire
/// acquire (both hosts then held the same path), and A's next local grant re-claimed the chain at
/// generation 3 (B's next append was refused as stale).
///
/// Every wait here is bounded (`bounded`): a regression fails promptly, it never hangs the suite.
@Suite("OPT-1.5 superseded lock authority", .serialized)
struct HydrangeaSupersededLockAuthorityTests {
    private actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var parked = 0
        private var isOpen = false
        func wait() async {
            if isOpen { return }
            parked += 1
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            let pending = waiters
            waiters = []
            for waiter in pending { waiter.resume() }
        }
    }

    /// The value of `task`, or nil after `seconds` of real time (the test then fails, not hangs).
    private func bounded<T: Sendable>(
        _ task: Task<T, Never>, seconds: Double = 10, _ what: String
    ) async -> T? {
        let done = LockWorldFlag()
        let box = LockWorldBox<T>()
        Task { box.set(await task.value); done.set() }
        let deadline = Date().addingTimeInterval(seconds)
        while !done.isSet, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        if !done.isSet { Issue.record("timed out after \(seconds) s waiting for \(what)") }
        return box.value
    }

    private func until(_ what: String, seconds: Double = 10, _ condition: @Sendable () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out after \(seconds) s waiting for \(what)")
    }

    private struct Fixture {
        let root: URL
        let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!
        let project: HydrangeaService.ProjectInput
        let service: HydrangeaService
        let box: HydrangeaDurabilityRuntimeBox
        let node: HydrangeaNode
        let engine: HydrangeaLockManager
        let data: LockWorldDurability
        let provider: HydrangeaOwnerDeviceIDProvider
        var chainKey: HydrangeaStreamKey {
            HydrangeaStreamKey(projectUUID: projectUUID, stream: .lock, sessionID: nil)
        }
        var ref: HydrangeaManifest.ProjectRef { HydrangeaManifest.ProjectRef(uuid: projectUUID) }

        static func make(
            sessions: [HydrangeaLockSessionContext] = [], clock: HydrangeaNodeClock? = nil,
            convergence: (any HydrangeaConvergenceHostDelegate)? = nil
        ) async throws -> Fixture {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("opt15-fence-\(UUID().uuidString)", isDirectory: true)
            let repo = root.appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            let git = GitRunner()
            try await git.checked(["init", "-b", "main"], in: repo.path)
            try await git.checked(["config", "user.name", "Fixture"], in: repo.path)
            try await git.checked(["config", "user.email", "fixture@test.local"], in: repo.path)
            try await git.checked(["config", "commit.gpgsign", "false"], in: repo.path)
            try Data("fence\n".utf8).write(to: repo.appendingPathComponent("README.md"))
            try await git.checked(["add", "-A"], in: repo.path)
            try await git.checked(["commit", "--allow-empty", "-m", "init"], in: repo.path)

            let uuid = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!
            let project = HydrangeaService.ProjectInput(
                uuid: uuid, displayName: "Fence", rootPath: repo.path, defaultBranch: "main")
            let data = LockWorldDurability()
            await data.stage(lockContexts: [HydrangeaLockContext(
                project: HydrangeaLockProjectContext(
                    uuid: uuid, rootPath: repo.path, defaultBranch: "main",
                    isNucleicControlled: true, resolvedTrunkPath: nil),
                sessions: sessions)])
            let provider = HydrangeaOwnerDeviceIDProvider()
            provider.install("host-A")
            let engine = HydrangeaLockManager()
            var delegates = HydrangeaNode.Delegates(
                host: NodeTestHostDelegate(), durability: data, dispatch: nil)
            delegates.convergence = convergence
            var dependencies = HydrangeaNodeServerDependencies.live(
                hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
            dependencies.ownerDeviceIDProvider = provider
            dependencies.lockEngine = engine
            if let clock { dependencies.clock = clock }
            let node = HydrangeaNode(
                uncheckedForTesting: HydrangeaNode.Configuration(
                    hostName: "host-A", selfKind: .mac,
                    transports: TransportSelection(enabled: [], directPathEnabled: false),
                    inboundPairingPolicy: .requireApproval,
                    durabilityStoreRoot: root.appendingPathComponent("node", isDirectory: true),
                    profile: .headless),
                delegates: delegates, serverDependencies: dependencies)
            // A REAL service behind the node's runtime box: real store, real lock ledger.
            let box = node.durabilityRuntimeBox
            let seam = HydrangeaDurabilityEscrowSeam(
                prepareProjectKeyServiceMigration: nil, escrow: nil, recover: nil, startLatched: false)
            let factory = HydrangeaDurabilityRuntimeFactory(makeRuntime: { storeRoot, _, _ in
                HydrangeaService.unsafeUnlatchedForTesting(
                    root: storeRoot, ownerDeviceID: { "host-A" })
            })
            try await box.installIfNeeded(
                factory: factory, root: root.appendingPathComponent("store", isDirectory: true),
                escrow: seam, ownerDeviceID: provider)
            let service = try #require(await box.withRuntime { await $0.hydrangeaService } ?? nil)
            _ = try await service.custody.ensureKey(for: uuid)
            await box.startProducing()
            await node.activateLockAuthority()
            return Fixture(
                root: root, project: project, service: service, box: box, node: node,
                engine: engine, data: data, provider: provider)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        /// Host A opens the chain at generation 1.
        func openChainAtGenerationOne() async {
            await service.appendLockEvent(
                HydrangeaLockLedgerRecord(
                    kind: .acquired, domain: LockDomain("main"),
                    session: SessionID(rawValue: "sess-A"), paths: ["x"]),
                project: project)
        }

        /// Host B's claim reaches A's store (what replication does): generation `generation`.
        func successorClaims(generation: UInt64 = 2) async throws {
            _ = try await service.lockLedger.append(
                HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-B"),
                project: ref, ownerDeviceID: "host-B", generation: generation)
        }

        func head() async -> (generation: UInt64, author: String?)? {
            guard let head = await service.store.heads(projectUUID: projectUUID)[chainKey] else {
                return nil
            }
            let manifest = try? await service.store.manifest(
                id: head.manifestID, projectUUID: projectUUID)
            return (head.ownerGeneration, manifest?.ownerDeviceID)
        }

        func request(_ session: String, _ paths: [String]) -> HydrangeaLockRequest {
            HydrangeaLockRequest(
                requestID: UUID().uuidString, projectUUID: projectUUID, domainRef: "main",
                sessionID: session, paths: paths)
        }

        /// Routes every ledger record of the engine through the gates around the authority's own
        /// append: `before` parks it until opened, `after` holds the engine's ledger chain (and so
        /// every `ledgerQuiesce`) once the append has been written. The test decides what has reached
        /// the store at each point, in the order the producers really run: grant, record, answer.
        func gateLedger(before: Gate? = nil, after: Gate? = nil) async {
            guard let authority = await node.lockAuthority else { return }
            await engine.setLedgerAppend { record in
                if let before { await before.wait() }
                await authority.appendLedgerRecord(record)
                if let after { await after.wait() }
            }
        }
    }

    // MARK: - A6: the grant gate

    @Test func aSupersededHostGrantsNothingAndDoesNotTakeTheChainBack() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        try await f.successorClaims()
        #expect(await f.node.lockAuthority?.remoteAuthority(projectUUID: f.projectUUID) == "host-B")

        let holder = "user@client-1:z"
        let would = await f.node.lockWouldBlock(f.request(holder, ["z"]), from: "client-1")
        let outcome = await f.node.lockAcquire(f.request(holder, ["z"]), from: "client-1")
        #expect(outcome == .cancelled)
        #expect(!would, "no interim `queued`: nothing will park")
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)).isEmpty)
        await f.engine.ledgerQuiesce()
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
    }

    @Test func theGateIsOpenForTheHostThatIsTheAuthorityAndAGrantIsInTheFoldWhenItIsReplied() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let outcome = await f.node.lockAcquire(f.request("user@client-1:z", ["z"]), from: "client-1")
        #expect(outcome == .granted)
        let head = try #require(await f.head())
        #expect(head.generation == 1 && head.author == "host-A")
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(fold.domains["main"]?.held["z"]?.sessionID == "user@client-1:z")
    }

    @Test func aGrantWhoseRecordRacesTheSuccessorsHeadIsUndoneBeforeTheReply() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let before = Gate()
        await f.gateLedger(before: before)

        let holder = "user@client-1:z"
        let reply = Task { await f.node.lockAcquire(f.request(holder, ["z"]), from: "client-1") }
        await until("the record to park") { await before.parked > 0 }
        // The engine has granted in memory and its record is parked; the successor's claim arrives.
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)) == ["z"])
        try await f.successorClaims()
        await before.open()

        let answer = await bounded(reply, "the lock reply")
        #expect(answer == .cancelled, "never `granted` for a grant whose record was dropped")
        await f.engine.ledgerQuiesce()
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)).isEmpty)
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B", "the chain was not taken back")
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(fold.domains["main"]?.held["z"] == nil)
    }

    // MARK: - F1: a fresh launch (no generation memo) racing the successor's head

    @Test func aHostWithNoGenerationMemoDoesNotStealTheChainFromTheSuccessor() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        // No chain exists and this host has never appended (a fresh launch): the gate admits the
        // request, the engine grants, and the record parks. Meanwhile the successor opens the chain.
        let before = Gate()
        await f.gateLedger(before: before)
        let holder = "user@client-1:z"
        let reply = Task { await f.node.lockAcquire(f.request(holder, ["z"]), from: "client-1") }
        await until("the record to park") { await before.parked > 0 }
        _ = try await f.service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "host-B"),
            project: f.ref, ownerDeviceID: "host-B", generation: 1)
        await before.open()

        let answer = await bounded(reply, "the lock reply")
        #expect(answer == .cancelled)
        await f.engine.ledgerQuiesce()
        let head = try #require(await f.head())
        #expect(head.generation == 1 && head.author == "host-B", "no `authorityChanged(2)` by this host")
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)).isEmpty)
    }

    // MARK: - F2: only the dropped record's paths are undone

    @Test func aDroppedDeltaOfARemoteChatKeepsItsEarlierLocksAndHandsNothingToAWaiter() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let chat = "remote-chat"
        #expect(await f.node.lockAcquire(f.request(chat, ["a"]), from: "client-1") == .granted)
        // A local chat is queued for `a`.
        let waiter = SessionID(rawValue: "local-waiter")
        let waiting = Task { await f.engine.acquire(waiter, domain: LockDomain("main"), files: ["a"]) }
        await until("the waiter to park") { await f.engine.isWaiting(waiter) }

        let before = Gate()
        await f.gateLedger(before: before)
        let delta = Task { await f.node.lockAcquire(f.request(chat, ["b"]), from: "client-1") }
        await until("the delta's record to park") { await before.parked > 0 }
        try await f.successorClaims()
        await before.open()

        #expect(await bounded(delta, "the delta's reply") == .cancelled)
        await f.engine.ledgerQuiesce()
        let held = await f.engine.heldPaths(SessionID(rawValue: chat))
        #expect(held == ["a"], "`a` stays held by the remote chat; only the dropped `b` was undone: \(held)")
        #expect(await f.engine.isWaiting(waiter), "nobody was handed `a`")
        // Tidy: the waiter is still parked behind the remote chat.
        await f.engine.releaseAll(waiter)
        _ = await bounded(waiting, "the waiter to end")
    }

    @Test func aDroppedWaitOfARemoteChatEndsTheWaitAndKeepsItsHolds() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let chat = "remote-chat"
        #expect(await f.node.lockAcquire(f.request(chat, ["a"]), from: "client-1") == .granted)
        // An agent holds `b`, so the chat's delta `b` parks (its `queued` record is appended).
        _ = await f.engine.acquire(SessionID(rawValue: "agent-A"), domain: LockDomain("main"), files: ["b"])
        await f.engine.ledgerQuiesce()
        let before = Gate()
        await f.gateLedger(before: before)

        let delta = Task { await f.node.lockAcquire(f.request(chat, ["b"]), from: "client-1") }
        await until("the queued record to park") { await before.parked > 0 }
        try await f.successorClaims()
        await before.open()

        #expect(await bounded(delta, "the delta's reply") == .cancelled, "the request that caused the record is refused")
        await f.engine.ledgerQuiesce()
        #expect(await f.engine.rawState().waits.isEmpty)
        #expect(await f.engine.heldPaths(SessionID(rawValue: chat)) == ["a"])
        #expect(await f.engine.heldPaths(SessionID(rawValue: "agent-A")) == ["b"], "its own holder is untouched")
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
    }

    // MARK: - F3: a record that committed before the head arrived stays granted

    @Test func aGrantWhoseRecordCommittedBeforeTheSuccessorsHeadStaysGrantedAndIsReleasedNormally() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let after = Gate()
        await f.gateLedger(after: after)
        let holder = "user@client-1:z"
        let reply = Task { await f.node.lockAcquire(f.request(holder, ["z"]), from: "client-1") }
        // The record is WRITTEN (gen 1) and the engine's chain is held right after it.
        await until("the record to be written") {
            (await f.service.lockFold(projectUUID: f.projectUUID))?.domains["main"]?.held["z"] != nil
        }
        // Only now does the successor's head arrive; then the reply resumes.
        try await f.successorClaims()
        await after.open()

        #expect(await bounded(reply, "the lock reply") == .granted)
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)) == ["z"])
        // Released normally: the holder's release frees it here (its record is dropped: superseded).
        let released = await f.node.lockRelease(
            HydrangeaLockRequest(
                requestID: "r", projectUUID: f.projectUUID, domainRef: "main", sessionID: holder,
                paths: nil),
            from: "client-1")
        #expect(released)
        await f.engine.ledgerQuiesce()
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)).isEmpty)
    }

    // MARK: - other drops

    @Test func aLocalChatsLockIsNotRevokedUnderIt() async throws {
        let chat = HydrangeaLockSessionContext(
            sessionID: "chat-1", liveness: .liveController, worktreePath: "/tmp/chat-1",
            branch: "nucleic/chat-1", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let f = try await Fixture.make(sessions: [chat])
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let before = Gate()
        await f.gateLedger(before: before)
        let grant = Task {
            await f.engine.acquire(SessionID(rawValue: "chat-1"), domain: LockDomain("main"), files: ["z"])
        }
        await until("the record to park") { await before.parked > 0 }
        try await f.successorClaims()
        await before.open()
        _ = await bounded(grant, "the grant")
        await f.engine.ledgerQuiesce()
        // The record was dropped (superseded) but the chat's own arbitration stands: it re-routes to
        // the new authority through `lockRemoteAuthority`; revoking it here would let it edit unlocked.
        #expect(await f.engine.heldPaths(SessionID(rawValue: "chat-1")) == ["z"])
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
    }

    @Test func aDroppedReleaseLeavesTheEngineFreeAndTakesNothingBack() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let holder = "user@client-1:q"
        #expect(await f.node.lockAcquire(f.request(holder, ["q"]), from: "client-1") == .granted)
        try await f.successorClaims()
        // The holder releases at its old authority: the engine frees the path; the `released` record
        // is dropped (superseded). The fold still shows the hold until the NEW authority's own events
        // replace it, and the holder's release to the new authority is accepted by recovering the
        // origin from that fold (`HydrangeaLockAuthority.release`, the restart-recovery branch).
        let released = await f.node.lockRelease(
            HydrangeaLockRequest(
                requestID: "r", projectUUID: f.projectUUID, domainRef: "main", sessionID: holder,
                paths: nil),
            from: "client-1")
        #expect(released)
        await f.engine.ledgerQuiesce()
        #expect(await f.engine.heldPaths(SessionID(rawValue: holder)).isEmpty)
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(fold.domains["main"]?.held["q"]?.deviceID == "client-1")
    }

    @Test func aHostThatIsEntitledAgainStillReclaimsTheChain() async throws {
        // The stamped host is NOT on this host's roster (it left): the §17.3 succession is exactly
        // what the entitlement predicate allows, and the pre-existing re-claim is unchanged.
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let roster = HydrangeaLockAuthority(
            engine: f.engine, durability: f.data, runtimeBox: f.box,
            ownerDeviceIDProvider: f.provider, knownMembers: { ["host-A"] })
        await roster.installCollaborators()
        try await f.successorClaims()
        #expect(await roster.remoteAuthority(projectUUID: f.projectUUID) == nil, "B has left")
        // With no live host granting, the bound is the roster: this host arbitrates again.
        #expect(await roster.acquire(f.request("user@client-1:z", ["z"]), from: "client-1") == .granted)
        await f.service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"),
                session: SessionID(rawValue: "user@client-1:z"), paths: ["z"]),
            project: f.project)
        let head = try #require(await f.head())
        #expect(head.generation == 3 && head.author == "host-A")
    }

    // MARK: - F11: an unreadable foreign head fails closed

    /// A head on the chain whose manifest is not in the store (not back-filled yet): another member
    /// may have written it.
    private func advanceToAnUnreadableForeignHead(_ f: Fixture) async throws {
        try await f.service.store.advanceHead(HydrangeaHead(
            key: f.chainKey, manifestID: String(repeating: "e", count: 64), ownerGeneration: 2,
            snapshotSeq: 1))
    }

    @Test func anUnreadableForeignHeadRefusesWireGrantsAndDropsEventsWhileAnotherMemberExists() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let roster = HydrangeaLockAuthority(
            engine: f.engine, durability: f.data, runtimeBox: f.box,
            ownerDeviceIDProvider: f.provider, knownMembers: { ["host-A", "host-B"] })
        await roster.installCollaborators()
        try await advanceToAnUnreadableForeignHead(f)
        #expect(await roster.anotherAuthorityMayExist(projectUUID: f.projectUUID), "fail closed")

        // This host does not write into it, claim it, or take it back.
        await f.service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"),
                session: SessionID(rawValue: "sess-A"), paths: ["y"]),
            project: f.project)
        let head = await f.service.store.heads(projectUUID: f.projectUUID)[f.chainKey]
        #expect(head?.ownerGeneration == 2 && head?.snapshotSeq == 1, "the foreign head is untouched")
    }

    @Test func anUnreadableForeignHeadDoesNotWedgeAProjectWhoseOnlyOtherMemberLeft() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        // The roster is this host alone: nobody else can be the authority.
        let alone = HydrangeaLockAuthority(
            engine: f.engine, durability: f.data, runtimeBox: f.box,
            ownerDeviceIDProvider: f.provider, knownMembers: { ["host-A"] })
        await alone.installCollaborators()
        try await advanceToAnUnreadableForeignHead(f)
        #expect(await !alone.anotherAuthorityMayExist(projectUUID: f.projectUUID))
        #expect(await alone.acquire(f.request("user@client-1:z", ["z"]), from: "client-1") == .granted)
        // The roster is not known yet (no committed server): still closed, never a guess.
        let unknown = HydrangeaLockAuthority(
            engine: f.engine, durability: f.data, runtimeBox: f.box,
            ownerDeviceIDProvider: f.provider, knownMembers: { nil })
        #expect(await unknown.anotherAuthorityMayExist(projectUUID: f.projectUUID))
    }

    // MARK: - F8: a transferred session is not "remote" any more

    @Test func aRemoteSessionThatNowRunsHereStillGetsItsWorktreePreparation() async throws {
        let chat = HydrangeaLockSessionContext(
            sessionID: "moving-chat", liveness: .liveController, worktreePath: "/tmp/moving-chat",
            branch: "nucleic/moving-chat", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        // It arbitrated over the wire from another host first: the authority keeps an origin entry.
        #expect(await f.node.lockAcquire(f.request("moving-chat", ["a"]), from: "client-1") == .granted)
        // Then its controller moved here: it is a live local session now (the entry is stale).
        await f.data.stage(lockContexts: [HydrangeaLockContext(
            project: HydrangeaLockProjectContext(
                uuid: f.projectUUID, rootPath: f.project.rootPath, defaultBranch: "main",
                isNucleicControlled: true, resolvedTrunkPath: nil),
            sessions: [chat])])
        let before = await f.data.prepareCalls
        _ = await f.engine.acquire(SessionID(rawValue: "moving-chat"), domain: LockDomain("main"), files: ["b"])
        #expect(await f.data.prepareCalls == before + 1, "update-on-grant runs for a session that runs here")
    }

    // MARK: - the cost of the gate

    @Test func theGateIsOneHeadReadPerAsk() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let authority = try #require(await f.node.lockAuthority)
        let started = ContinuousClock.now
        for _ in 0..<1000 { _ = await authority.anotherAuthorityMayExist(projectUUID: f.projectUUID) }
        let elapsed = ContinuousClock.now - started
        let micros = Double(elapsed.components.seconds) * 1e6
            + Double(elapsed.components.attoseconds) / 1e12
        probeLine("A6 gate: anotherAuthorityMayExist = \(String(format: "%.1f", micros / 1000)) us per call (1000 calls)")
        #expect(micros / 1000 < 50_000)
    }

    // MARK: - F5: a local implicit grant is backed by its record

    @Test func aLocalImplicitGrantSupersededWhileItsRecordIsWrittenIsAskedOfTheSuccessorOnce() async throws {
        let live = HydrangeaLockSessionContext(
            sessionID: "chat-1", liveness: .liveController, worktreePath: "/tmp/chat-1",
            branch: "nucleic/chat-1", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let f = try await Fixture.make(sessions: [live])  // a live session in the domain resolves the project
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let before = Gate()
        await f.gateLedger(before: before)

        let wireCalls = LockWorldCounters()
        let successorKnown = LockWorldFlag()
        let port = HydrangeaNodeImplicitLockPort(
            deviceID: "host-A", projectUUID: f.projectUUID, domain: LockDomain("main"),
            engine: f.engine,
            // The authority is this host until the successor's head arrives, then host-B.
            remoteAuthority: { successorKnown.isSet ? "host-B" : nil },
            wireAcquire: { _, _, authority, _ in
                wireCalls.note(verb: "wire-acquire-\(authority)")
                return .granted
            },
            wireRelease: { _, _ in true })
        let answer = Task { await port.tryAcquire(paths: ["z"]) }
        await until("the record to park") { await before.parked > 0 }
        try await f.successorClaims()
        successorKnown.set()
        await before.open()

        let outcomes = await bounded(answer, "the port's answer")
        #expect(outcomes?["z"] == .granted, "the successor granted it over the wire")
        #expect(wireCalls.verbs("wire-acquire-host-B") == 1, "one re-resolution, one ask: no spin")
        #expect(await f.engine.heldPaths(SessionID(rawValue:
            HydrangeaImplicitLockHolder.shared(device: "host-A", project: f.projectUUID))).isEmpty,
                "this host does not hold it any more")
        await f.engine.ledgerQuiesce()
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
    }

    @Test func aLocalImplicitGrantCostsOneLedgerWaitAndIsAnsweredGrantedWhenRecorded() async throws {
        let live = HydrangeaLockSessionContext(
            sessionID: "chat-1", liveness: .liveController, worktreePath: "/tmp/chat-1",
            branch: "nucleic/chat-1", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let f = try await Fixture.make(sessions: [live])
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let port = HydrangeaNodeImplicitLockPort(
            deviceID: "host-A", projectUUID: f.projectUUID, domain: LockDomain("main"),
            engine: f.engine, remoteAuthority: { nil }, wireAcquire: { _, _, _, _ in nil },
            wireRelease: { _, _ in false })
        // Real service, real store, real fsyncs: the cost of the ledger wait in this build.
        var millis: [Double] = []
        for i in 0..<20 {
            let started = ContinuousClock.now
            let answer = await port.tryAcquire(paths: ["file\(i).swift"])
            let elapsed = ContinuousClock.now - started
            millis.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            #expect(answer["file\(i).swift"] == .granted)
        }
        millis.sort()
        probeLine("F5 local implicit acquire (1 path, real ledger): median \(String(format: "%.1f", millis[10])) ms, max \(String(format: "%.1f", millis[19])) ms")
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(fold.domains["main"]?.held["file0.swift"]?.sessionID
            == HydrangeaImplicitLockHolder.shared(device: "host-A", project: f.projectUUID),
                "a local grant is in the fold when it is answered, under the per-project holder")
    }

    // MARK: - the batched request through the grant gate (real service, real ledger)

    private func tryRequest(
        _ f: Fixture, device: String = "client-1", paths: [String]
    ) -> HydrangeaLockTryRequest {
        HydrangeaLockTryRequest(
            requestID: UUID().uuidString, projectUUID: f.projectUUID, domainRef: "main",
            sessionID: HydrangeaImplicitLockHolder.shared(device: device, project: f.projectUUID),
            paths: paths)
    }

    @Test func aSupersededHostRefusesTheBatchAndGrantsNothing() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        try await f.successorClaims()
        let request = tryRequest(f, paths: ["a", "b"])
        let contextReadsBefore = await f.data.lockContextCalls
        let decision = await f.node.lockTryAcquire(request, from: "client-1")
        #expect(decision.refusal == .notAuthority)
        #expect(await f.data.lockContextCalls == contextReadsBefore, "refused at the gate: no work was done for it")
        #expect(decision.granted.isEmpty && decision.denied.isEmpty, "a refusal names nothing")
        #expect(await f.engine.rawState().holds.isEmpty)
        #expect(await f.node.lockAuthority?.remoteLockSessions.isEmpty == true, "no origin record")
        await f.engine.ledgerQuiesce()
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B", "the chain was not taken back")
    }

    @Test func aBatchWhoseRecordIsDroppedIsNeverAnsweredGrantedAndHoldsNothing() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let before = Gate()
        await f.gateLedger(before: before)
        let request = tryRequest(f, paths: ["a", "b", "c"])
        let answer = Task { await f.node.lockTryAcquire(request, from: "client-1") }
        await until("the record to park") { await before.parked > 0 }
        try await f.successorClaims()  // the successor's head arrives while the record waits
        await before.open()

        let decision = await bounded(answer, "the batch's answer")
        #expect(decision?.refusal == .notAuthority, "granted paths whose record was dropped are not granted")
        #expect(decision?.granted.isEmpty == true && decision?.denied.isEmpty == true)
        #expect(await f.engine.rawState().holds.isEmpty, "the dropped record's paths were freed")
        #expect(await f.node.lockAuthority?.remoteLockSessions.isEmpty == true)
        await f.engine.ledgerQuiesce()
        let head = try #require(await f.head())
        #expect(head.generation == 2 && head.author == "host-B")
    }

    @Test func aBatchIsInTheFoldUnderItsHolderAndAttributedToTheRequestingDeviceWhenItIsReplied() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let request = tryRequest(f, paths: ["a", "b", "c"])
        let holder = request.sessionID
        let decision = await f.node.lockTryAcquire(request, from: "client-1")
        #expect(decision.refusal == nil && Set(decision.granted) == ["a", "b", "c"] && decision.denied.isEmpty)
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        for path in ["a", "b", "c"] {
            let held = fold.domains["main"]?.held[path]
            #expect(held?.sessionID == holder, "\(path)")
            #expect(held?.deviceID == "client-1", "the record names the device that asked, not this host")
        }
        // A second request grants nothing new and the origin is unchanged; a denied one leaves no state.
        let denied = await f.node.lockTryAcquire(
            tryRequest(f, device: "client-2", paths: ["a", "b"]), from: "client-2")
        #expect(denied.refusal == nil && denied.granted.isEmpty && Set(denied.denied) == ["a", "b"])
        let authority = try #require(await f.node.lockAuthority)
        #expect(await authority.remoteLockSessions.keys.map(\.rawValue) == [holder])
        // Its release is accepted from the same device only, and it is one `released` record.
        let release = HydrangeaLockRequest(
            requestID: "rel", projectUUID: f.projectUUID, domainRef: "main", sessionID: holder,
            paths: ["a", "b", "c"])
        #expect(await f.node.lockRelease(release, from: "client-2") == false)
        #expect(await f.node.lockRelease(release, from: "client-1"))
        #expect(await f.engine.rawState().holds.isEmpty)
        #expect(await authority.remoteLockSessions.isEmpty)
    }

    // MARK: - review F1, F4 and the holder binding (the fix round)

    /// An ask in flight keeps the holder's origin record against every place that used to clear it on
    /// an empty held set: a `release` of its other paths, the drop hook (`revokeAfterDroppedAppend`).
    /// The state is set by hand (an ask between its origin write and its engine turn cannot be held
    /// still on a wire); the record then goes with the LAST thing that kept it.
    @Test func anAskInFlightKeepsTheOriginAgainstReleaseAndTheDropHook() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let request = tryRequest(f, paths: ["a", "b"])
        let holder = request.sessionID, sid = SessionID(rawValue: holder)
        #expect(await f.node.lockTryAcquire(request, from: "client-1").granted.count == 2)
        let authority = try #require(await f.node.lockAuthority)
        await authority.setAsksInFlightForTest(sid, 1)  // a second batch of the holder is about to grant

        let release = HydrangeaLockRequest(
            requestID: "rel", projectUUID: f.projectUUID, domainRef: "main", sessionID: holder,
            paths: ["a", "b"])
        #expect(await f.node.lockRelease(release, from: "client-1"))
        #expect(await f.engine.heldPaths(sid).isEmpty)
        #expect(await authority.remoteLockSessions[sid] != nil,
                "the holder holds nothing now, but a request of it is about to grant: the origin stays")
        await authority.revokeAfterDroppedAppend(HydrangeaLockLedgerRecord(
            kind: .acquired, domain: LockDomain("main"), session: sid, paths: ["a"]))
        #expect(await authority.remoteLockSessions[sid] != nil, "nor does a dropped record of it take the origin")

        // Nothing in flight any more: the next release finds the holder idle and the record goes.
        await authority.setAsksInFlightForTest(sid, 0)
        #expect(await f.node.lockRelease(release, from: "client-1"))
        #expect(await authority.remoteLockSessions[sid] == nil)
    }

    /// A batch of `a` and `b` is waiting for its record when the client releases `a`. The answer must
    /// not be a refusal ("nothing taken") while `b` stays held at the host: the client would never
    /// release it. What is held is answered as granted, the rest as denied.
    @Test func aPartialReleaseDuringTheLedgerWaitNeverMakesTheBatchRefuseWhileItsOtherPathsStayHeld() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let after = Gate()
        await f.gateLedger(after: after)
        let request = tryRequest(f, paths: ["a", "b"])
        let holder = request.sessionID, sid = SessionID(rawValue: holder)
        let answer = Task { await f.node.lockTryAcquire(request, from: "client-1") }
        await until("the batch's record to be written") { await after.parked > 0 }
        let release = HydrangeaLockRequest(
            requestID: "rel", projectUUID: f.projectUUID, domainRef: "main", sessionID: holder,
            paths: ["a"])
        let released = Task { await f.node.lockRelease(release, from: "client-1") }
        await until("a to be freed in the engine") { await f.engine.heldPaths(sid) == ["b"] }
        await after.open()

        let decision = await bounded(answer, "the batch's answer")
        _ = await bounded(released, "the release")
        let held = await f.engine.heldPaths(sid)
        if decision?.refusal != nil {
            #expect(held.isEmpty, "a refusal says nothing was taken, and \(held) is held")
        }
        #expect(decision?.refusal == nil)
        #expect(decision?.granted == ["b"] && decision?.denied == ["a"], "exactly what is held is granted")
        #expect(held == ["b"])
    }

    /// The host is superseded while a batch of a path the holder already had (`x`) and a new one (`y`)
    /// waits for its record: the dropped record frees `y`, `x` is held and stays so. The answer is
    /// not a refusal either: it is exactly what is held.
    @Test func aDroppedRecordFreesOnlyTheNewPathAndTheAnswerIsWhatIsHeld() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let first = tryRequest(f, paths: ["x"])
        #expect(await f.node.lockTryAcquire(first, from: "client-1").granted == ["x"])
        await f.engine.ledgerQuiesce()
        let before = Gate()
        await f.gateLedger(before: before)
        let request = tryRequest(f, paths: ["x", "y"])
        let sid = SessionID(rawValue: request.sessionID)
        let answer = Task { await f.node.lockTryAcquire(request, from: "client-1") }
        await until("the record to park") { await before.parked > 0 }
        try await f.successorClaims()
        await before.open()
        let decision = await bounded(answer, "the batch's answer")
        #expect(decision?.refusal == nil && decision?.granted == ["x"] && decision?.denied == ["y"])
        #expect(await f.engine.heldPaths(sid) == ["x"])
    }

    /// The holder of an implicit lock is named by the device that owns it, and only that device may
    /// use the name: on every verb, in both shapes.
    @Test func anImplicitHolderOfAnotherDeviceIsRefusedOnEveryVerbAndTakesNothing() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        // A wire acquire that is wrongly accepted for a held path would park for ever: every wait is bounded.
        func acquire(_ holder: String, _ paths: [String], from device: String) async -> HydrangeaLockDecisionMsg.Outcome? {
            let task = Task { await f.node.lockAcquire(f.request(holder, paths), from: device) }
            return await bounded(task, seconds: 5, "the acquire of \(holder) from \(device)")
        }
        let theirs = tryRequest(f, device: "client-1", paths: ["a"])
        let poisoned = await f.node.lockTryAcquire(theirs, from: "client-2")
        #expect(poisoned.refusal == .notPermitted && poisoned.granted.isEmpty && poisoned.denied.isEmpty)
        #expect(await acquire("user@client-1:z", ["z"], from: "client-2") == .cancelled)
        #expect(await acquire("user@client-1", ["z"], from: "client-2") == .cancelled)
        #expect(await f.engine.rawState().holds.isEmpty, "nothing was taken for client-1")
        #expect(await f.node.lockAuthority?.remoteLockSessions.isEmpty == true, "no origin was recorded")
        // client-1's own holds are its own: client-2 can neither take over the name nor release it.
        #expect(await acquire("user@client-1:z", ["z"], from: "client-1") == .granted)
        #expect(await f.node.lockRelease(f.request("user@client-1:z", ["z"]), from: "client-2") == false)
        #expect(await f.engine.heldPaths(SessionID(rawValue: "user@client-1:z")) == ["z"])
        #expect(await f.node.lockRelease(f.request("user@client-1:z", ["z"]), from: "client-1"))
        // A chat id carries no device: it is judged by the §17.5 rules as before.
        #expect(await acquire("chat-77", ["c"], from: "client-2") == .granted)
        #expect(await f.node.lockRelease(f.request("chat-77", ["c"]), from: "client-2"))
    }

    // MARK: - one holder, one record per request on the LOCAL path

    /// The wall time of a LOCAL write of N free paths on the authority host, real service, real
    /// store, real fsyncs (the Mac's `F_FULLFSYNC` is what part A's review measured at about 40 ms
    /// per append). Written to run unchanged on the part A code (per-path holders: N records) and on
    /// this one (one holder: one record): `OPT15_OUT` collects the line for the before/after table.
    @Test(arguments: [1, 100, 1000])
    func aLocalWriteOfManyFreePathsCostsOneLedgerRecord(count: Int) async throws {
        let live = HydrangeaLockSessionContext(
            sessionID: "chat-1", liveness: .liveController, worktreePath: "/tmp/chat-1",
            branch: "nucleic/chat-1", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let f = try await Fixture.make(sessions: [live])
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let appends = LockWorldCounters()
        let authority = try #require(await f.node.lockAuthority)
        await f.engine.setLedgerAppend { record in
            appends.note(record: record)
            await authority.appendLedgerRecord(record)
        }
        let port = HydrangeaNodeImplicitLockPort(
            deviceID: "host-A", projectUUID: f.projectUUID, domain: LockDomain("main"),
            engine: f.engine, remoteAuthority: { nil }, wireAcquire: { _, _, _, _ in nil },
            wireRelease: { _, _ in false })
        let wanted = (0..<count).map { String(format: "src/dir%02d/file%04d.swift", $0 % 7, $0) }
        let started = ContinuousClock.now
        let answer = await port.tryAcquire(paths: wanted)
        let elapsed = ContinuousClock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        #expect(answer.count == count && answer.values.allSatisfy { $0 == .granted })
        let records = appends.ledgerRecords(of: .acquired)
        probeLine("LOCAL write n=\(count): \(String(format: "%.3f", seconds)) s, acquired records \(records), held \(await f.engine.rawState().holds.count)")
        #expect(records == 1, "one holder, one record per request (\(records) for \(count) paths)")
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(fold.domains["main"]?.held[wanted[0]]?.sessionID
            == HydrangeaImplicitLockHolder.shared(device: "host-A", project: f.projectUUID))
        // Giving them back is ONE record too, and leaves the engine and the fold free.
        await port.release(paths: wanted)
        await f.engine.ledgerQuiesce()
        #expect(appends.ledgerRecords(of: .released) == 1)
        #expect(await f.engine.rawState().holds.isEmpty)
    }

    // MARK: - fix round 2: R2-F3b(b), the acknowledgement of a release with nothing to release

    /// A release of an implicit holder that holds nothing on the authority (the request never
    /// arrived, or the hold expired before a handover) used to be refused as `not-a-remote-session`,
    /// and the client retried it every 80 s for the life of the process. The authority acknowledges
    /// it, but only when there really is nothing: it is the authority, the sender's own holder, no
    /// ask of it in flight, nothing in the engine, nothing in the fold. Every other refusal stays.
    @Test func aReleaseOfAnImplicitHolderThatHoldsNothingIsAcknowledgedOnlyUnderEveryCondition() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let authority = try #require(await f.node.lockAuthority)
        let mine = HydrangeaImplicitLockHolder.shared(device: "client-1", project: f.projectUUID)
        let perPath = HydrangeaImplicitLockHolder.name(device: "client-1", path: "x")

        // Nothing held anywhere: acknowledged, in both shapes, for a list of paths and for all.
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-1"), "nothing to release is an acknowledgement")
        #expect(await f.node.lockRelease(f.request(perPath, ["x"]), from: "client-1"))
        let all = HydrangeaLockRequest(
            requestID: "all", projectUUID: f.projectUUID, domainRef: "main", sessionID: mine, paths: nil)
        #expect(await f.node.lockRelease(all, from: "client-1"))
        #expect(await authority.remoteLockSessions.isEmpty, "an acknowledgement records nothing")

        // The first fix round's binding stands: another device's holder is refused, whatever it holds.
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-2") == false)
        // A chat id is no implicit holder: the §17.5 rules apply, and it was never a remote session.
        #expect(await f.node.lockRelease(f.request("chat-9", ["x"]), from: "client-1") == false)
        // A holder of ANOTHER project in this project's request is refused.
        let foreign = HydrangeaImplicitLockHolder.shared(device: "client-1", project: UUID())
        #expect(await f.node.lockRelease(f.request(foreign, ["x"]), from: "client-1") == false)

        // An ask of the holder in flight: it may be about to grant, so nothing is acknowledged.
        let sid = SessionID(rawValue: mine)
        await authority.setAsksInFlightForTest(sid, 1)
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-1") == false)
        await authority.setAsksInFlightForTest(sid, 0)

        // The replicated fold shows the holder holding a path this engine does not (a hold from before
        // a restart, or from the authority before it): not acknowledged by the NOT-HELD rule.
        await f.service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: sid, paths: ["ghost"]),
            project: f.project)
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-1") == false,
                "the fold shows the holder holding: that is not 'nothing'")

        // A holder that holds something is released as always, and a second release is acknowledged.
        let held = tryRequest(f, paths: ["a"])
        #expect(await f.node.lockTryAcquire(held, from: "client-1").granted == ["a"])
        #expect(await f.node.lockRelease(f.request(held.sessionID, ["a"]), from: "client-1"))
        #expect(await f.engine.heldPaths(SessionID(rawValue: held.sessionID)).isEmpty)
    }

    /// A host the successor's head has reached is no longer the authority: its view proves nothing
    /// about what the successor holds, so it acknowledges nothing (the client retries to the new one).
    @Test func aSupersededHostDoesNotAcknowledgeAReleaseOfAHolderItDoesNotSee() async throws {
        let f = try await Fixture.make()
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        let mine = HydrangeaImplicitLockHolder.shared(device: "client-1", project: f.projectUUID)
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-1"), "the authority acknowledges")
        try await f.successorClaims()
        #expect(await f.node.lockRelease(f.request(mine, ["x"]), from: "client-1") == false,
                "a superseded host's empty view says nothing about the successor's engine")
    }

    // MARK: - fix round 2: the node's wiring (timer, fold closure, lifetime) against the real fold

    /// The whole chain on the real service: `makeImplicitLocks` starts the port's own timer on the
    /// node's clock, the fold closure reads the real replicated fold, and a hold the fold shows under
    /// this device's holder that nothing here accounts for (the stranded grant of a decision that
    /// timed out) is released after the grace, while a path the device IS using, taken through the
    /// same port, is never touched. Dropping the locks ends the timer.
    @Test func theNodeReleasesAHoldItsFoldShowsAndNothingAccountsForAndEndsTheTimerWithTheLocks() async throws {
        let live = HydrangeaLockSessionContext(
            sessionID: "chat-1", liveness: .liveController, worktreePath: "/tmp/chat-1",
            branch: "nucleic/chat-1", parentRef: "main", rootRef: "main", domainRef: "main",
            domainOrigin: .rootRef, isNvrsionTrunkSession: false, lockOwnerSessionID: nil)
        let clock = ManualNodeClock()
        let f = try await Fixture.make(
            sessions: [live], clock: clock.nodeClock, convergence: ImplicitLocksOnDelegate())
        defer { f.remove() }
        await f.openChainAtGenerationOne()
        var made: ImplicitPathLocks? = await f.node.makeImplicitLocks(f.projectUUID)
        #expect(made != nil)
        let device = "host-A"
        let sid = SessionID(rawValue: HydrangeaImplicitLockHolder.shared(device: device, project: f.projectUUID))
        await until("the timer to be waiting", { clock.sleepers == 1 })

        // The device's own live hold, through the real port: asked, granted, in the fold.
        let granted = await made!.authorize(["live.txt"])
        #expect(granted.allowed == ["live.txt"])
        // A hold under the device's holder nothing here accounts for: the engine granted a batch
        // whose decision never reached the port.
        _ = await f.engine.tryAcquire(sid, domain: LockDomain("main"), files: ["stray.txt"])
        await f.engine.ledgerQuiesce()
        let fold = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(Set(fold.domains["main"]?.held.keys.map { $0 } ?? []).subtracting(["x"]) == ["live.txt", "stray.txt"])

        // 55 s of passes: inside the grace (60 s from the first sighting): both stand.
        for _ in 0..<11 { guard await pass(clock) else { break } }
        #expect(await f.engine.heldPaths(sid).sorted() == ["live.txt", "stray.txt"], "inside the grace nothing is released")
        // Past the grace the stray goes, through the real release path and the real ledger; the live
        // path is accounted for by the port and is never released.
        for _ in 0..<5 { guard await pass(clock) else { break } }
        await f.engine.ledgerQuiesce()
        #expect(await f.engine.heldPaths(sid) == ["live.txt"], "the stray hold was released, the live one was not")
        let after = try #require(await f.service.lockFold(projectUUID: f.projectUUID))
        #expect(Set(after.domains["main"]?.held.keys.map { $0 } ?? []).subtracting(["x"]) == ["live.txt"])
        for _ in 0..<40 { guard await pass(clock) else { break } }
        #expect(await f.engine.heldPaths(sid) == ["live.txt"], "200 s of passes later the live hold is still held")

        // The timer belongs to the locks: when they go, it goes.
        made = nil
        _ = made
        await until("the timer to end with the locks", { clock.sleepers == 0 })
    }

    /// One pass of the port's timer: the clock moves by the pause and the pass that wakes completes
    /// (the timer is waiting again).
    /// False when it did not (the timer is not running): the caller stops, so a regression fails in
    /// seconds and never spends a bound per remaining pass.
    private func pass(_ clock: ManualNodeClock) async -> Bool {
        let before = clock.registrations
        clock.advance(5)
        await until("the pass to complete", seconds: 3, { clock.registrations == before + 1 })
        return clock.registrations == before + 1
    }
}

/// A node clock a test moves: `sleep` returns when `advance` has passed its time, and throws when
/// its task is cancelled.
final class ManualNodeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed = 0.0
    private var sleepersTable: [UUID: (until: Double, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var registered = 0
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    var nodeClock: HydrangeaNodeClock {
        HydrangeaNodeClock(
            now: { [self] in lock.withLock { epoch.addingTimeInterval(elapsed) } },
            sleep: { [self] duration in try await sleep(duration) })
    }
    /// Sleeps now waiting.
    var sleepers: Int { lock.withLock { sleepersTable.count } }
    /// Sleeps ever started.
    var registrations: Int { lock.withLock { registered } }

    func advance(_ seconds: Double) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            elapsed += seconds
            let ready = sleepersTable.filter { $0.value.until <= elapsed }
            for key in ready.keys { sleepersTable[key] = nil }
            return ready.values.map { $0.continuation }
        }
        for continuation in due { continuation.resume() }
    }

    private func sleep(_ duration: Duration) async throws {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                registered += 1
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else {
                    sleepersTable[id] = (elapsed + seconds, continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let waiting = sleepersTable.removeValue(forKey: id)
            lock.unlock()
            waiting?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// A convergence delegate that switches the implicit path locks on and holds no checkouts.
final class ImplicitLocksOnDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
    func implicitPathLocks() async -> Bool { true }
}
