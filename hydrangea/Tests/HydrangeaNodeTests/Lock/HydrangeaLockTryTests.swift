import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode

/// OPT-1.5, the wire part, first half: the batched, non-waiting lock request
/// (`hydrangeaLockTryAcquire`) behind the host capability `canTryAcquireLocks`, and ONE HOLDER AND
/// ONE LEDGER RECORD PER REQUEST (`user@<device>#<project>`), against the real client (`PeerClient`),
/// the real host (`SyncHost`), the node's real lock entry points, authority and engine, over the link
/// model of `ProbeLink.swift` (in-order queue, one-way delay, a serial ledger with a service time, cuts
/// and refused dials; virtual time). Counts are exact; elapsed time is virtual; every real-time wait is
/// bounded, so a regression fails promptly and never hangs the suite.
@Suite("OPT-1.5 batched lock request (link model)", .serialized)
struct HydrangeaLockTryTests {
    private func paths(_ n: Int, prefix: String = "src") -> [String] {
        (0..<n).map { String(format: "\(prefix)/dir%02d/file%04d.swift", $0 % 7, $0) }
    }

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

    private func waiting(_ engine: HydrangeaLockManager, _ session: SessionID) async {
        let deadline = Date().addingTimeInterval(10)
        while await !engine.isWaiting(session), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        if await !engine.isWaiting(session) { Issue.record("\(session.rawValue) never parked") }
    }

    /// A holder on the authority that is not the device user (an agent session).
    private func holdAll(_ world: LockWorld, _ paths: [String]) async {
        _ = await world.engine.acquire(
            SessionID(rawValue: "agent-A"), domain: world.domain, files: paths)
        let link = world.link
        await link.run { link.pendingEvents == 0 }
    }

    /// The per-project holder of `device` (default: the world's client: an implicit holder names the
    /// device that sends it, and the host refuses another's).
    private func shared(_ world: LockWorld, device: String? = nil) -> String {
        HydrangeaImplicitLockHolder.shared(device: device ?? world.clientID, project: world.project)
    }

    /// `PeerClient.hydrangeaLockTryAcquire` awaits its decision on the link, so the link must be
    /// driven while it waits.
    private func tryAsk(
        _ world: LockWorld, holder: String, paths: [String], project: UUID? = nil,
        domain: String = "main"
    ) async -> HydrangeaLockTryDecision? {
        let box = LockWorldBox<HydrangeaLockTryDecision?>()
        let done = LockWorldFlag()
        let client = world.client, authority = world.authorityID, project = project ?? world.project
        Task {
            box.set(await client.hydrangeaLockTryAcquire(
                projectUUID: project, domainRef: domain, sessionID: holder, paths: paths,
                authorityEpoch: nil, from: authority))
            done.set()
        }
        await world.link.run(patience: 30) { done.isSet }
        return box.value.flatMap { $0 }
    }

    private func releaseAsk(
        _ world: LockWorld, holder: String, paths: [String]?, project: UUID? = nil,
        domain: String = "main"
    ) async -> Bool {
        let box = LockWorldBox<Bool>()
        let done = LockWorldFlag()
        let client = world.client, authority = world.authorityID, project = project ?? world.project
        Task {
            box.set(await client.hydrangeaLockRelease(
                projectUUID: project, domainRef: domain, sessionID: holder, paths: paths,
                requiredHeads: [], from: authority))
            done.set()
        }
        await world.link.run(patience: 30) { done.isSet }
        return box.value ?? false
    }

    private func acquireAsk(
        _ world: LockWorld, holder: String, paths: [String], project: UUID? = nil,
        domain: String = "main"
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        let box = LockWorldBox<HydrangeaLockDecisionMsg.Outcome?>()
        let done = LockWorldFlag()
        let client = world.client, authority = world.authorityID, project = project ?? world.project
        Task {
            box.set(await client.hydrangeaLockAcquire(
                projectUUID: project, domainRef: domain, sessionID: holder, paths: paths,
                from: authority))
            done.set()
        }
        await world.link.run(patience: 30) { done.isSet }
        return box.value.flatMap { $0 }
    }

    /// `ledgerQuiesce` waits on the ledger stub's virtual sleeps: the link must be driven meanwhile.
    private func drain(_ world: LockWorld) async {
        let done = LockWorldFlag(), engine = world.engine
        Task { await engine.ledgerQuiesce(); done.set() }
        await world.link.run(patience: 30) { done.isSet }
    }

    private func holders(_ world: LockWorld) async -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for hold in await world.engine.rawState().holds {
            out[hold.session.rawValue, default: []].insert(hold.path)
        }
        return out
    }

    // MARK: - the batch: one request, one record

    @Test(arguments: [(100, 1), (256, 1), (257, 2), (1000, 4)])
    func aFreeWriteIsOneRequestPer256PathsAndOneRecordPerRequest(count: Int, requests: Int) async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.012, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.01)  // 20 ms round trip
        let wanted = Set(paths(count))
        let locks = world.makeLocks()
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        let cost = await world.measure { result.set(await locks.authorize(wanted)) }

        #expect(result.value?.allowed == wanted)
        #expect(cost.up == requests, "one frame up per request: \(cost.up)")
        #expect(cost.down == requests, "exactly one decision per request, never interim: \(cost.down)")
        #expect(world.counters.verbs("try") == requests)
        #expect(cost.acquire == 0 && cost.wouldBlock == 0 && cost.release == 0)
        #expect(cost.ledger == requests, "one `acquired` record per request: \(cost.ledger)")
        #expect(world.counters.ledgerRecords(of: .acquired) == requests)
        #expect(cost.contexts == requests, "`lockContexts()` once per request")
        #expect(cost.prepares == 0)
        let held = await holders(world)
        #expect(held.keys.sorted() == [shared(world)], "one holder holds everything")
        #expect(held[shared(world)] == wanted)
        probeLine("TRY free first write n=\(count) rtt=20ms: \(cost.elapsed) s, frames up \(cost.up) down \(cost.down), appends \(cost.ledger), lockContexts \(cost.contexts)")
    }

    @Test func aDeniedBatchIsOneRequestAndNoLedgerRecordAtAll() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.012, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.01)
        let wanted = Set(paths(100))
        await holdAll(world, Array(wanted))
        await drain(world)
        let locks = world.makeLocks()
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        let base = world.counters.ledgerRecords
        let cost = await world.measure { result.set(await locks.authorize(wanted)) }

        #expect(result.value?.parked == wanted)
        #expect(cost.up == 1 && cost.down == 1, "1 request, 1 decision: \(cost.up)/\(cost.down)")
        #expect(cost.ledger == 0, "a denied batch writes nothing: \(cost.ledger)")
        #expect(world.counters.ledgerRecords == base)
        #expect(cost.contexts <= 1)
        #expect(await world.engine.rawState().waits.isEmpty, "nothing was parked on the authority")
        #expect(await world.node.lockAuthority?.remoteLockSessions[SessionID(rawValue: shared(world))] == nil,
                "a request that grants nothing leaves no origin record")
        #expect(await world.node.lockAuthority?.triesInFlight.isEmpty == true)
        probeLine("TRY denied batch n=100 rtt=20ms: \(cost.elapsed) s, frames up \(cost.up) down \(cost.down), appends \(cost.ledger), lockContexts \(cost.contexts)")
    }

    @Test func partialGrantsAreExactAndTheOriginRecordFollowsTheGrant() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        // Someone else holds a file and a whole directory.
        _ = await world.engine.acquire(
            SessionID(rawValue: "agent-A"), domain: world.domain, files: ["held.txt", "dir/"])
        let holder = shared(world)
        let ask: [String] = ["free.txt", "held.txt", "dir/inside/a.swift", "./free.txt", "mine.txt",
                             "free.txt", "other/x.txt", "/slash.txt/", "  "]
        // `mine.txt` is already this holder's.
        let first = await tryAsk(world, holder: holder, paths: ["mine.txt"])
        #expect(first?.granted == ["mine.txt"] && first?.denied == [] && first?.refusal == nil)
        let link = world.link
        await link.run { link.pendingEvents == 0 }
        await drain(world)
        let base = world.counters.ledgerRecords

        let decision = try #require(await tryAsk(world, holder: holder, paths: ask))
        #expect(decision.refusal == nil)
        let normalised: Set<String> = ["free.txt", "held.txt", "dir/inside/a.swift", "mine.txt", "other/x.txt", "slash.txt"]
        #expect(Set(decision.granted).isDisjoint(with: decision.denied), "disjoint")
        #expect(Set(decision.granted).union(decision.denied) == normalised, "union = the normalised request")
        #expect(decision.granted.count + decision.denied.count == normalised.count, "duplicates collapse")
        #expect(Set(decision.granted) == ["free.txt", "mine.txt", "other/x.txt", "slash.txt"])
        #expect(Set(decision.denied) == ["held.txt", "dir/inside/a.swift"], "directory-aware")
        await drain(world)
        #expect(world.counters.ledgerRecords - base == 1, "ONE record for the granted set")
        let origin = await world.node.lockAuthority?.remoteLockSessions[SessionID(rawValue: holder)]
        #expect(origin?.projectUUID == world.project)
        // Asking again changes nothing and writes nothing: every path the holder has is granted.
        let again = try #require(await tryAsk(world, holder: holder, paths: ask))
        #expect(Set(again.granted) == Set(decision.granted) && Set(again.denied) == Set(decision.denied))
        await drain(world)
        #expect(world.counters.ledgerRecords - base == 1, "an idempotent re-ask writes nothing")
    }

    @Test func moreThan256PathsAreRefusedAndNothingIsTaken() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.002)
        let holder = shared(world)
        let base = world.counters.ledgerRecords
        let tooMany = try #require(await tryAsk(world, holder: holder, paths: paths(257)))
        #expect(tooMany.refusal == .tooManyPaths)
        #expect(tooMany.granted.isEmpty && tooMany.denied.isEmpty)
        #expect(world.counters.verbs("try") == 0, "refused at the connection, before the bridge")
        #expect(await world.engine.rawState().holds.isEmpty)
        #expect(world.counters.ledgerRecords == base)
        // The same request at the node entry (a bridge other than the connection's): same answer.
        let node = await world.node.lockTryAcquire(HydrangeaLockTryRequest(
            requestID: "r", projectUUID: world.project, domainRef: "main", sessionID: holder,
            paths: paths(300)), from: "someone")
        #expect(node.refusal == .tooManyPaths && node.granted.isEmpty && node.denied.isEmpty)
        #expect(await world.engine.rawState().holds.isEmpty)
        // 256 exactly is a whole request.
        let exact = try #require(await tryAsk(world, holder: holder, paths: paths(256)))
        #expect(exact.refusal == nil && exact.granted.count == 256)
    }

    // MARK: - concurrency: nothing granted twice, nobody starved

    @Test func noPathIsGrantedTwiceUnderConcurrentBatchesSinglesAndReleases() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.002, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.003)
        let all = paths(60)
        // Two device users and an agent session, over one wire, asking the same 60 paths at once.
        let second = try await world.addClient()
        let portA = world.makePort()
        let a = world.makeLocks(port: portA)
        let b = world.makeLocks(port: world.makePort(device: second.id, via: second.client))
        let ra = LockWorldBox<ImplicitPathLocks.Authorization>()
        let rb = LockWorldBox<ImplicitPathLocks.Authorization>()
        let client = world.client, authority = world.authorityID, project = world.project
        let single = LockWorldBox<HydrangeaLockDecisionMsg.Outcome?>()
        let taskA = Task { ra.set(await a.authorize(Set(all))) }
        let taskB = Task { rb.set(await b.authorize(Set(all))) }
        // A single acquire (a chat-like session) of the LAST path, racing the batches: it may be
        // granted before them, or park behind one of them. Never together.
        let taskC = Task {
            single.set(await client.hydrangeaLockAcquire(
                projectUUID: project, domainRef: "main", sessionID: "chat-C", paths: [all[59]],
                from: authority))
        }
        let link = world.link
        await link.run { ra.value != nil && rb.value != nil }
        let grantedA = ra.value?.allowed ?? [], grantedB = rb.value?.allowed ?? []
        #expect(grantedA.isDisjoint(with: grantedB), "no path is granted to both device users")
        let heldA = await a.status.held, heldB = await b.status.held
        #expect(heldA == grantedA && heldB == grantedB)
        let held = await holders(world)
        let mineA = held[shared(world)] ?? []
        let mineB = held[shared(world, device: second.id)] ?? []
        let chat = held["chat-C"] ?? []
        #expect(mineA == grantedA && mineB == grantedB, "the authority holds exactly what each was told")
        #expect(mineA.isDisjoint(with: mineB) && mineA.isDisjoint(with: chat) && mineB.isDisjoint(with: chat))
        #expect(mineA.union(mineB).union(chat).count == mineA.count + mineB.count + chat.count)
        // Every path ended with exactly one holder, or one of the two lost it to the chat's wait.
        #expect(mineA.union(mineB).union(chat).isSuperset(of: Set(all).subtracting([all[59]])))

        // Releases and re-asks while the chat's wait is parked: A gives half back, B asks again.
        let aPaths = Array(grantedA.sorted())
        let half = Array(aPaths.prefix(aPaths.count / 2))
        let rb2 = LockWorldBox<ImplicitPathLocks.Authorization>()
        _ = await world.measure {
            await portA.release(paths: half)
            rb2.set(await b.authorize(Set(all)))
        }
        let nowA = await holders(world)[shared(world)] ?? []
        let nowB = await holders(world)[shared(world, device: second.id)] ?? []
        #expect(nowA.isDisjoint(with: nowB))
        #expect(await b.status.held == nowB, "B believes what the authority holds")
        taskC.cancel()
        _ = (taskA, taskB)
        // Teardown: everything goes back.
        _ = await world.measure { await a.releaseAll(); await b.releaseAll() }
    }

    @Test func aQueuedSingleRequestIsNotStarvedByAStreamOfBatches() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.002, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let contested = "src/contested.swift"
        let waiterPath = [contested, "src/other.swift"]
        let a = world.makeLocks(port: world.makePort())
        _ = await world.measure { _ = await a.authorize([contested]) }
        #expect(await a.status.held == [contested])

        // A chat parks behind A for the path (an all-or-nothing single acquire).
        let client = world.client, authority = world.authorityID, project = world.project
        let chatOutcome = LockWorldBox<HydrangeaLockDecisionMsg.Outcome?>()
        let queued = LockWorldFlag()
        let chat = Task {
            chatOutcome.set(await client.hydrangeaLockAcquire(
                projectUUID: project, domainRef: "main", sessionID: "chat-C", paths: waiterPath,
                from: authority, onQueued: { queued.set() }))
        }
        let link = world.link
        await link.run { queued.isSet }
        #expect(queued.isSet, "the chat's wait is parked behind A")

        // B keeps asking for the contested path (and others) in a stream of batches, one per round trip.
        let second = try await world.addClient()
        let b = world.makeLocks(port: world.makePort(device: second.id, via: second.client))
        for i in 0..<10 {
            _ = await world.measure { _ = await b.authorize([contested, "free\(i).txt"]) }
            #expect(!(await b.status.held.contains(contested)), "batch \(i) cannot take a path with a waiter ahead... held by A")
        }
        // A lets go: the chat is granted by the release (waiters are served before the next batch).
        _ = await world.measure { await a.releaseAll() }
        await link.run { chatOutcome.value != nil }
        #expect(chatOutcome.value == .some(.granted), "the queued request was served")
        let held = await holders(world)
        #expect(held["chat-C"] == Set(waiterPath))
        // And a batch after that finds the path taken.
        _ = await world.measure { _ = await b.authorize([contested]) }
        #expect(await b.status.parked == [contested])
        chat.cancel()
        _ = await world.measure { await b.releaseAll() }
    }

    // MARK: - link failures and reconciliation

    @Test func aDecisionLostToACutIsReconciledByTheRetryUnderTheSameHolder() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let wanted = Set(paths(20))
        let locks = world.makeLocks()
        let finished = LockWorldFlag()
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        let task = Task { result.set(await locks.authorize(wanted)); finished.set() }
        // The request reaches the host and is granted there; the wire dies before the decision lands.
        let counters = world.counters, engine = world.engine
        await world.link.run { counters.verbs("try") >= 1 }
        await drain(world)
        #expect(await engine.rawState().holds.count == 20, "the host granted all 20")
        world.dialer.cut()
        await world.link.run(patience: 30) { finished.isSet }
        _ = task
        #expect(finished.isSet)
        #expect(result.value?.parked == wanted, "no decision is never a grant: the edit is withheld")
        #expect(await locks.status.held.isEmpty)

        // The client redials; the tick asks again under the same holder: every path is granted (it
        // already holds them), nothing is written, and the two views agree.
        let client = world.client
        let reconnected = await world.link.run(patience: 30) {
            (await client.presences()).contains { $0.connected }
        }
        #expect(reconnected)
        let recordsBefore = world.counters.ledgerRecords(of: .acquired)
        for _ in 0..<10 {
            if await locks.status.held == wanted { break }
            await world.idle(2.5)
            _ = await world.measure(patience: 30) {
                _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
            }
        }
        #expect(await locks.status.held == wanted)
        #expect(await holders(world)[shared(world)] == wanted, "the host holds exactly what the client believes")
        #expect(world.counters.ledgerRecords(of: .acquired) == recordsBefore, "the re-ask granted nothing new: no record")
        #expect(world.counters.verbs("acquire") == 0, "never fell back to the per-path flow")
        _ = await world.measure(patience: 30) { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    @Test func aLostDecisionForAnAbandonedEditIsReleasedByTheNextCallOnThePort() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let lost = Set(paths(8))
        let locks = world.makeLocks()
        let finished = LockWorldFlag()
        let task = Task { _ = await locks.authorize(lost); finished.set() }
        let counters = world.counters
        await world.link.run { counters.verbs("try") >= 1 }
        world.dialer.cut()
        await world.link.run(patience: 30) { finished.isSet }
        _ = task
        let client = world.client
        _ = await world.link.run(patience: 30) { (await client.presences()).contains { $0.connected } }
        await drain(world)
        #expect(await holders(world)[shared(world)] == lost, "the host holds what the client does not know of")

        // The user reverts the edit: the parked paths are discarded and never asked again.
        for path in lost { _ = await locks.discard(path) }
        // The next write of something else is the next call on the port: it settles the strays.
        _ = await world.measure(patience: 30) { _ = await locks.authorize(["other/new.swift"]) }
        let remaining = await holders(world)[shared(world)] ?? []
        #expect(remaining == ["other/new.swift"], "the stray hold was released: \(remaining.count) held")
        _ = await world.measure(patience: 30) { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    @Test func cancellingAWriteMidBatchLeavesNothingHeldAfterTheTeardown() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let wanted = Set(paths(5000))
        let locks = world.makeLocks()
        let finished = LockWorldFlag()
        let task = Task { _ = await locks.authorize(wanted); finished.set() }
        let counters = world.counters
        await world.link.run(patience: 30) { counters.verbs("try") >= 1 }
        task.cancel()
        await world.link.run(patience: 30) { finished.isSet }
        #expect(finished.isSet)
        // Chunks already on the wire were answered and owned; no new chunk was started.
        #expect(counters.verbs("try") <= 16, "no chunk is started after the cancel: \(counters.verbs("try"))")
        _ = await world.measure { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty, "everything that was or will be granted is given back")
        #expect(await locks.status.held.isEmpty)
    }

    @Test func aRefusedDialOrAnOfflineAuthorityNeverReachesTheBatchOrTheOldFlow() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.01)
        world.dialer.refuse(true)
        world.dialer.cut()
        let client = world.client
        let down = await world.link.run(patience: 5) { !(await client.presences()).contains { $0.connected } }
        #expect(down)
        let locks = world.makeLocks()
        let before = world.link.frames(LockLink.toHost)
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        _ = await world.measure { result.set(await locks.authorize(Set(paths(10)))) }
        #expect(result.value?.parked == Set(paths(10)), "unavailable is parked, never granted")
        #expect(world.link.frames(LockLink.toHost) == before, "nothing is sent: no live connection, no Welcome to read")
        #expect(world.counters.verbs("try") == 0 && world.counters.verbs("acquire") == 0)
        // The link comes back: the capability is read from the NEW connection's Welcome and the
        // batch is used, not the per-path flow (a lost connection never means "old host").
        world.dialer.refuse(false)
        let up = await world.link.run(patience: 30) { (await client.presences()).contains { $0.connected } }
        #expect(up)
        await world.idle(2.5)
        _ = await world.measure(patience: 30) { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        #expect(await locks.status.held == Set(paths(10)))
        #expect(world.counters.verbs("try") == 1 && world.counters.verbs("acquire") == 0)
        _ = await world.measure { await locks.releaseAll() }
    }

    @Test func aTimeoutNeverConcludesOldHostForTheRestOfTheSession() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.01)
        // A decision that never arrives within the client's decision timeout (shortened for the test).
        await world.client.setHydrangeaLockTryTimeout(.milliseconds(150))
        world.link.configure(oneWay: 10_000)  // the frame will not land on any step the test takes
        let started = Date()
        let task = Task {
            await world.client.hydrangeaLockTryAcquire(
                projectUUID: world.project, domainRef: "main", sessionID: shared(world), paths: ["a"],
                authorityEpoch: nil, from: world.authorityID)
        }
        let decision = await bounded(task, "the timeout")
        #expect(decision != nil && decision! == nil, "nil after the timeout, never a grant")
        #expect(Date().timeIntervalSince(started) < 5)
        // The capability is still read from the live connection: true.
        #expect(await world.client.canTryAcquireLocks(on: world.authorityID) == true)
    }

    // MARK: - the pairings (section 5.5)

    @Test func aNewClientNeverSendsTheVerbToAHostThatDidNotAnnounceIt() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: false)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        #expect(await world.client.canTryAcquireLocks(on: world.authorityID) == false)
        // Asked directly, the client sends nothing either: an old host would throw on the tag.
        let before = world.link.frames(LockLink.toHost)
        let direct = await world.client.hydrangeaLockTryAcquire(
            projectUUID: world.project, domainRef: "main", sessionID: shared(world), paths: ["a"],
            authorityEpoch: nil, from: world.authorityID)
        #expect(direct == nil)
        #expect(world.link.frames(LockLink.toHost) == before)

        let wanted = Set(paths(10))
        let locks = world.makeLocks()
        let cost = await world.measure { _ = await locks.authorize(wanted) }
        #expect(world.counters.verbs("try") == 0)
        #expect(cost.acquire == 10, "today's flow: one acquire per path")
        let held = await holders(world)
        #expect(held.keys.allSatisfy { $0.hasPrefix(world.userPrefix) }, "the per-path holder: \(held.keys)")
        #expect(held.count == 10)
        _ = await world.measure { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    @Test func anOldClientAgainstANewHostKeepsToday_sFlowAndFrames() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        // The port of a client that predates the batch: it never reads the capability.
        let wanted = Set(paths(10))
        let locks = world.makeLocks(port: world.makePort(knowsTheBatch: false))
        let cost = await world.measure { _ = await locks.authorize(wanted) }
        #expect(world.counters.verbs("try") == 0)
        #expect(cost.acquire == 10 && cost.up == 10 && cost.down == 10,
                "one acquire frame and one decision frame per path, no interim, no extra field: \(cost.up)/\(cost.down)")
        let held = await holders(world)
        #expect(held.keys.allSatisfy { $0.hasPrefix(world.userPrefix) })
        _ = await world.measure { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    @Test func newClientAndNewHostUseTheBatchAndReleaseWithOneRecord() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let wanted = Set(paths(300))
        let locks = world.makeLocks()
        _ = await world.measure { _ = await locks.authorize(wanted) }
        #expect(world.counters.verbs("try") == 2)
        let release = await world.measure { await locks.releaseAll() }
        #expect(release.release == 2, "300 paths: two release requests of at most 256")
        #expect(release.ledger == 2, "one released record per request")
        #expect(await world.engine.rawState().holds.isEmpty)
        #expect(await world.node.lockAuthority?.remoteLockSessions.isEmpty == true, "the origin record goes with the last hold")
    }

    /// The two-host port of the handover tests: ONE device (one identity, so the id every host sees
    /// as the sender is the id in the holder names) dialing two hosts, and an authority `current`
    /// that the test moves. `local` is this device's own engine (the authority when `current` is
    /// empty). Clock: the link's.
    private func twoHostPort(
        _ worlds: [LockWorld], device: String, current: LockWorldBox<String>,
        local: HydrangeaLockManager = HydrangeaLockManager()
    ) -> HydrangeaNodeImplicitLockPort {
        let clients = Dictionary(uniqueKeysWithValues: worlds.map { ($0.authorityID, $0.client) })
        let project = worlds[0].project, domain = worlds[0].domain, link = worlds[0].link
        var port = HydrangeaNodeImplicitLockPort(
            deviceID: device, projectUUID: project, domain: domain, engine: local,
            remoteAuthority: { current.value.flatMap { $0.isEmpty ? nil : $0 } },
            wireAcquire: { holder, path, authority, onQueued in
                guard let client = clients[authority] else { return nil }
                return await client.hydrangeaLockAcquire(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: [path],
                    from: authority, onQueued: onQueued)
            },
            wireRelease: { holder, authority in
                guard let client = clients[authority] else { return false }
                return await client.hydrangeaLockRelease(
                    projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: nil,
                    requiredHeads: [], from: authority)
            })
        port.wireTry = { holder, paths, authority in
            guard let client = clients[authority] else { return nil }
            return await client.hydrangeaLockTryAcquire(
                projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: paths,
                authorityEpoch: nil, from: authority)
        }
        port.wireCapability = { authority in await clients[authority]?.canTryAcquireLocks(on: authority) }
        port.wireReleasePaths = { holder, paths, authority in
            guard let client = clients[authority] else { return false }
            return await client.hydrangeaLockRelease(
                projectUUID: project, domainRef: domain.ref, sessionID: holder, paths: paths,
                requiredHeads: [], from: authority)
        }
        port.now = { Date(timeIntervalSince1970: 1_800_000_000 + link.now) }
        return port
    }

    /// What a successor authority has after the replicated lock fold reached it: its engine holds
    /// what the old authority granted (replayed under the same holder) and the origin of the holder
    /// is known (the authority recovers it from the fold: `HydrangeaLockAuthority.release`, tested
    /// against a real fold in `HydrangeaSupersededLockAuthorityTests`). The two isolated engines of
    /// the first version of this test had none of it, which hid a release sent to the wrong host.
    private func replayFold(
        into world: LockWorld, holder: String, paths: [String], device: String
    ) async {
        _ = await world.engine.tryAcquire(
            SessionID(rawValue: holder), domain: world.domain, files: paths)
        await world.node.lockAuthority?.adoptOriginForTest(
            SessionID(rawValue: holder), device: device, project: world.project)
    }

    private func disconnected(_ world: LockWorld) async {
        world.dialer.refuse(true)
        world.dialer.cut()
        let client = world.client, id = world.authorityID
        let down = await world.link.run(patience: 10) { await client.canTryAcquireLocks(on: id) == nil }
        #expect(down, "the old authority is gone")
    }

    private func reconnected(_ world: LockWorld) async {
        world.dialer.refuse(false)
        let client = world.client, id = world.authorityID
        let up = await world.link.run(patience: 30) { await client.canTryAcquireLocks(on: id) == true }
        #expect(up, "the authority is back")
        await world.link.run { world.link.pendingEvents == 0 }
    }

    /// One port, an authority that changes between a NEW host (batch, per-project holder) and an OLD
    /// one (per-path holders) with holds outstanding on both. The old host, when it becomes the
    /// authority, has the replicated fold's holds in ITS engine: every hold is released to the
    /// authority of that moment under the name it was taken under, and the host that granted it is
    /// told too: nothing leaks and nothing is held twice.
    @Test func theAuthorityChangingBetweenANewAndAnOldHostReleasesEachHoldWithItsOwnName() async throws {
        let link = LockLink()
        let identity = DeviceIdentity()
        let newWorld = try await LockWorld.make(
            ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        let oldWorld = try await LockWorld.make(
            ledgerAppendSeconds: 0.001, announcesTry: false, sharing: link, clientIdentity: identity)
        defer { Task { await newWorld.stop(); await oldWorld.stop() } }
        link.configure(oneWay: 0.005)
        let current = LockWorldBox<String>()
        current.set(newWorld.authorityID)
        let project = newWorld.project
        let device = identity.hostID
        let sharedName = HydrangeaImplicitLockHolder.shared(device: device, project: project)
        let locks = ImplicitPathLocks(
            port: twoHostPort([newWorld, oldWorld], device: device, current: current),
            now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })

        // On the new host: p1, p2 under the per-project holder.
        _ = await newWorld.measure { _ = await locks.authorize(["p1", "p2"]) }
        // The authority moves to the old host, which has replayed the fold: p1, p2 are in ITS engine
        // under the shared name. q1 is then taken there under its per-path holder.
        current.set(oldWorld.authorityID)
        await replayFold(into: oldWorld, holder: sharedName, paths: ["p1", "p2"], device: device)
        _ = await oldWorld.measure { _ = await locks.authorize(["q1"]) }
        #expect(await holders(newWorld).keys.sorted() == [sharedName])
        #expect(await holders(oldWorld).keys.sorted() == [sharedName, "user@\(device):q1"].sorted())
        #expect(await locks.status.held == ["p1", "p2", "q1"])

        // Release everything while the OLD host is the authority: all three go back to it, each with
        // the name it was taken under; the new host, which granted p1 and p2, is told too.
        _ = await oldWorld.measure { await locks.releaseAll() }
        _ = await newWorld.measure { await newWorld.engine.ledgerQuiesce() }
        let newLeft = await holders(newWorld), oldLeft = await holders(oldWorld)
        #expect(oldLeft.isEmpty, "the authority's holds went back: \(oldLeft)")
        #expect(newLeft.isEmpty, "the host that granted them was told too: \(newLeft)")
        #expect(oldWorld.counters.verbs("try") == 0, "the old host never saw the verb")

        // Back to the new host, with holds outstanding on it again: nothing is held twice.
        current.set(newWorld.authorityID)
        _ = await newWorld.measure { _ = await locks.authorize(["p1"]) }
        #expect(await holders(newWorld).values.reduce(0) { $0 + $1.count } == 1)
        #expect(await oldWorld.engine.rawState().holds.isEmpty)
        _ = await newWorld.measure { await locks.releaseAll() }
        #expect(await newWorld.engine.rawState().holds.isEmpty)
    }

    // MARK: - review F3: a release goes to the authority NOW

    /// The old authority is gone (a normal departure) and the successor has the lock from the
    /// replicated fold: the release must reach the SUCCESSOR, or the lock is leaked for good (the
    /// client is reachable, so nothing ever expires it).
    @Test func aReleaseGoesToTheSuccessorWhenTheGrantingAuthorityHasLeft() async throws {
        let link = LockLink()
        let identity = DeviceIdentity()
        let a = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        let b = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        defer { Task { await a.stop(); await b.stop() } }
        link.configure(oneWay: 0.005)
        let current = LockWorldBox<String>()
        current.set(a.authorityID)
        let device = identity.hostID
        let sharedName = HydrangeaImplicitLockHolder.shared(device: device, project: a.project)
        let port = twoHostPort([a, b], device: device, current: current)
        let locks = ImplicitPathLocks(port: port, now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })

        _ = await a.measure { _ = await locks.authorize(["p1", "p2"]) }
        #expect(await holders(a)[sharedName] == ["p1", "p2"])
        // Handover: the successor replays what A granted; A goes away; the successor is the authority.
        await replayFold(into: b, holder: sharedName, paths: ["p1", "p2"], device: device)
        await disconnected(a)
        current.set(b.authorityID)

        _ = await b.measure { await locks.releaseAll() }
        _ = await b.measure { await b.engine.ledgerQuiesce() }
        let successorHolds = await holders(b)
        #expect(successorHolds.isEmpty, "the successor's engine holds nothing the client let go of: \(successorHolds)")
        #expect(b.counters.ledgerRecords(of: .released) == 1, "one record for the two paths")
        #expect(port.grants.count == 0, "nothing is left in the release-pending set")
    }

    /// This host becomes the authority (it was a client of A): the hold it took at A is in its own
    /// engine from the fold, and the release must free THAT, not go to A.
    @Test func aReleaseGoesToThisHostsEngineWhenThisHostBecameTheAuthority() async throws {
        let link = LockLink()
        let identity = DeviceIdentity()
        let a = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        defer { Task { await a.stop() } }
        link.configure(oneWay: 0.005)
        let current = LockWorldBox<String>()
        current.set(a.authorityID)
        let device = identity.hostID
        let sharedName = HydrangeaImplicitLockHolder.shared(device: device, project: a.project)
        let local = HydrangeaLockManager()
        let port = twoHostPort([a], device: device, current: current, local: local)
        let locks = ImplicitPathLocks(port: port, now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })

        _ = await a.measure { _ = await locks.authorize(["p1", "p2"]) }
        _ = await local.tryAcquire(SessionID(rawValue: sharedName), domain: a.domain, files: ["p1", "p2"])  // the fold's replay
        current.set("")  // this host is the authority now

        _ = await a.measure { await locks.releaseAll() }
        #expect(await local.heldPaths(SessionID(rawValue: sharedName)).isEmpty, "this host's engine was freed")
        #expect(await holders(a).isEmpty, "and the host that granted it is told too (best effort)")
        #expect(port.grants.count == 0)
    }

    /// A release that cannot be delivered stays pending and is retried, to the authority of that
    /// moment, until it is confirmed.
    @Test func aReleaseThatCannotBeDeliveredIsRetriedUntilTheAuthorityConfirms() async throws {
        let link = LockLink()
        let identity = DeviceIdentity()
        let a = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        let b = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        defer { Task { await a.stop(); await b.stop() } }
        link.configure(oneWay: 0.005)
        let current = LockWorldBox<String>()
        current.set(a.authorityID)
        let device = identity.hostID
        let sharedName = HydrangeaImplicitLockHolder.shared(device: device, project: a.project)
        let port = twoHostPort([a, b], device: device, current: current)
        let locks = ImplicitPathLocks(port: port, now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })

        _ = await a.measure { _ = await locks.authorize(["p1", "p2"]) }
        await replayFold(into: b, holder: sharedName, paths: ["p1", "p2"], device: device)
        await disconnected(a)
        await disconnected(b)  // the successor cannot be reached when the release runs
        current.set(b.authorityID)
        _ = await a.measure { await locks.releaseAll() }
        #expect(port.grants.uncertainCount == 2, "the release-pending set keeps both paths")
        #expect(await holders(b)[sharedName] == ["p1", "p2"])

        await reconnected(b)
        // Called again at once, the port does not hammer the authority: the attempts are spaced.
        let framesBefore = link.frames(LockLink.toHost)
        _ = await b.measure { _ = await locks.authorize(["q1"]) }
        #expect(port.grants.uncertainCount == 2, "too soon to try again: nothing was sent for the strays")
        #expect(b.counters.verbs("release") == 0 && link.frames(LockLink.toHost) - framesBefore == 1, "only the new ask went out")
        // Later calls retry; the successor confirms; the set empties.
        for _ in 0..<6 where port.grants.uncertainCount > 0 {
            await b.idle(10)
            _ = await b.measure { _ = await locks.authorize(["q\(Int.random(in: 2...9999))"]) }
        }
        #expect(port.grants.uncertainCount == 0)
        let left = await holders(b)[sharedName] ?? []
        #expect(!left.contains("p1") && !left.contains("p2"), "the successor freed what the client let go of: \(left)")
        _ = await b.measure { await locks.releaseAll() }
    }

    // MARK: - holder shapes side by side, projects

    @Test func bothHolderShapesCoexistAndReadAsTheirOwnersAcrossTheFoldCheck() {
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        let mine = HydrangeaImplicitLockHolder.shared(device: "dev", project: project)
        let minePerPath = HydrangeaImplicitLockHolder.name(device: "dev", path: "old.txt")
        let theirs = HydrangeaImplicitLockHolder.shared(device: "other", project: project)
        let theirsPerPath = HydrangeaImplicitLockHolder.name(device: "other", path: "their.txt")
        let fold = HydrangeaLockFold(domains: ["main": .init(held: [
            "a.txt": .init(sessionID: mine, deviceID: "dev"),
            "old.txt": .init(sessionID: minePerPath, deviceID: "dev"),
            "b.txt": .init(sessionID: theirs, deviceID: "other"),
            "their.txt": .init(sessionID: theirsPerPath, deviceID: "other"),
            "chat.txt": .init(sessionID: "chat-1", deviceID: "dev"),
        ])])
        let elsewhere = HydrangeaImplicitFoldCheck.heldElsewhere(
            held: fold.domains["main"]?.held ?? [:],
            paths: ["a.txt", "old.txt", "b.txt", "their.txt", "chat.txt", "free.txt"], device: "dev")
        #expect(elsewhere == ["b.txt", "their.txt", "chat.txt"],
                "own holds of either shape are mine; another device's and a chat's are someone else's")
    }

    @Test func theSameRelativePathInTwoProjectsIsHeldAndReleasedIndependently() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.002)
        let p1 = world.project
        let p2 = UUID(uuidString: "0B0B0B0B-1234-4567-89AB-0123456789AB")!
        let h1 = HydrangeaImplicitLockHolder.shared(device: world.clientID, project: p1)
        let h2 = HydrangeaImplicitLockHolder.shared(device: world.clientID, project: p2)
        let first = await tryAsk(world, holder: h1, paths: ["README.md"], project: p1, domain: "main")
        let second = await tryAsk(world, holder: h2, paths: ["README.md"], project: p2, domain: "dev")
        #expect(first?.granted == ["README.md"])
        #expect(second?.granted == ["README.md"], "another project, another domain")
        let authority = try #require(await world.node.lockAuthority)
        #expect(await authority.remoteLockSessions[SessionID(rawValue: h1)]?.projectUUID == p1)
        #expect(await authority.remoteLockSessions[SessionID(rawValue: h2)]?.projectUUID == p2)
        // Releasing project 1's hold AFTER project 2's acquire is accepted: each holder has its own origin.
        let released = await releaseAsk(
            world, holder: h1, paths: ["README.md"], project: p1, domain: "main")
        #expect(released)
        #expect(await world.engine.heldPaths(SessionID(rawValue: h1)).isEmpty)
        #expect(await world.engine.heldPaths(SessionID(rawValue: h2)) == ["README.md"])
        #expect(await releaseAsk(world, holder: h2, paths: nil, project: p2, domain: "dev"))
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    /// The finding that made the holder per-PROJECT: a holder name shared by two projects has ONE
    /// origin record (device and project), so the first project's release is refused `wrong-project`
    /// once the second has acquired. Today's per-path holder `user@<device>:<path>` has exactly this
    /// flaw when the same relative path is locked in two projects served by one authority; the
    /// per-path shape is kept for hosts that predate the batch and keeps the flaw against them.
    @Test func aHolderNameSharedByTwoProjectsHasItsReleaseRefused_theFindingBehindTheProjectInTheName() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: false)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.002)
        let p1 = world.project
        let p2 = UUID(uuidString: "0B0B0B0B-1234-4567-89AB-0123456789AB")!
        let holder = HydrangeaImplicitLockHolder.name(device: world.clientID, path: "README.md")  // per-path shape
        let first = await acquireAsk(world, holder: holder, paths: ["README.md"], project: p1, domain: "main")
        let second = await acquireAsk(world, holder: holder, paths: ["README.md"], project: p2, domain: "dev")
        #expect(first == .granted)
        #expect(second == .granted)
        let refused = await releaseAsk(
            world, holder: holder, paths: ["README.md"], project: p1, domain: "main")
        #expect(refused == false, "wrong-project: the origin record names the last project asked")
        #expect(await world.engine.rawState().holds.count == 2, "both holds stay: a stuck lock")
    }

    // MARK: - the release-in-flight guard (review N6)

    /// A host on the other end of a slow release. The order is the real one: `tick` ends a hold and
    /// its release is on its way; the user edits the same path again; the authority has not yet
    /// applied the release. Without the guard the ask finds the holder still holding the path and is
    /// granted, and the release then frees the path under a client that believes it holds it.
    @Test func aRewriteDuringAnInFlightReleaseIsNotGrantedAndThenFreed() async throws {
        let engine = HydrangeaLockManager()
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        let domain = LockDomain("main")
        let gate = ReleaseGate()
        let clock = LockWorldBox<Double>()
        clock.set(0)
        var port = HydrangeaNodeImplicitLockPort(
            deviceID: "dev", projectUUID: project, domain: domain, engine: HydrangeaLockManager(),
            remoteAuthority: { "authority" },
            wireAcquire: { _, _, _, _ in nil }, wireRelease: { _, _ in false })
        port.wireCapability = { _ in true }
        port.wireTry = { holder, paths, _ in
            let answers = await engine.tryAcquire(SessionID(rawValue: holder), domain: domain, files: paths)
            return HydrangeaLockTryDecision(
                requestID: "r", projectUUID: project, domainRef: "main", sessionID: holder,
                granted: paths.filter { answers[$0] == true }, denied: paths.filter { answers[$0] != true })
        }
        port.wireReleasePaths = { holder, paths, _ in
            await gate.pass()  // the release is on its way, not yet applied
            await engine.release(SessionID(rawValue: holder), paths: paths)
            return true
        }
        let locks = ImplicitPathLocks(
            port: port, now: { Date(timeIntervalSince1970: 1_800_000_000 + (clock.value ?? 0)) })

        _ = await locks.authorize(["p"])
        #expect(await locks.status.held == ["p"])
        // The hold has been idle for a minute: the tick ends it, and its release parks at the gate.
        clock.set(61)
        await gate.arm()
        let tick = Task { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        let deadline = Date().addingTimeInterval(10)
        while await gate.parked == 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(await gate.parked == 1, "the release is in flight")
        // The user edits the path again while it is.
        let again = Task { await locks.authorize(["p"]) }
        try? await Task.sleep(for: .milliseconds(100))  // let an unguarded ask reach the authority
        await gate.open()
        _ = await bounded(tick, "the tick")
        let authorization = await bounded(again, "the second write")

        let holds = await engine.heldPaths(SessionID(rawValue: HydrangeaImplicitLockHolder.shared(device: "dev", project: project)))
        let believed = await locks.status.held.contains("p")
        #expect(believed == !holds.isEmpty,
                "the client believes it holds p: \(believed); the authority holds it: \(!holds.isEmpty)")
        #expect(authorization?.allowed == ["p"], "granted by an ask made AFTER the release was answered")
        #expect(holds == ["p"])
    }

    // MARK: - measurement (the same table as part A)

    /// Free first write of N paths, a denied batch, and 10 contested paths for 60 s, on the part A
    /// harness: link model, 12 ms per ledger append on the virtual clock. The lines go to `OPT15_OUT`.
    @Test(arguments: [(20.0, 100), (20.0, 1000), (100.0, 100), (100.0, 1000)])
    func theMeasurementTable(rttMillis: Double, count: Int) async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.012, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: rttMillis / 2000)
        let wanted = Set(paths(count))
        let locks = world.makeLocks()
        let free = await world.measure { _ = await locks.authorize(wanted) }
        let release = await world.measure { await locks.releaseAll() }
        await holdAll(world, Array(wanted))
        await drain(world)
        let deniedLocks = world.makeLocks()
        let denied = await world.measure { _ = await deniedLocks.authorize(wanted) }
        let retry = await world.measure {
            await world.link.sleep(2.1)
            _ = await deniedLocks.tick(fence: 0, fenceApplied: { _ in true })
        }
        func row(_ name: String, _ c: LockWorld.Cost) -> String {
            "TRYTABLE rtt=\(Int(rttMillis))ms n=\(count) \(name): \(String(format: "%.3f", c.elapsed)) s / up \(c.up) / down \(c.down) / appends \(c.ledger) / lockContexts \(c.contexts) / prepares \(c.prepares)"
        }
        probeLine(row("free-first-write", free))
        probeLine(row("release-all", release))
        probeLine(row("denied-first-write", denied))
        probeLine(row("denied-retry-tick(no fold)", retry))
        #expect(free.finished && release.finished && denied.finished)
        #expect(denied.ledger == 0)
    }

    @Test func tenContestedPathsForSixtySecondsCostOneFramePerPassAndNoAppends() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let contested = paths(10)
        await holdAll(world, contested)
        await drain(world)
        let locks = world.makeLocks(port: world.makePort(heldElsewhere: Set(contested)))
        let start = await world.measure { _ = await locks.authorize(Set(contested)) }
        #expect(start.up == 1 && start.ledger == 0, "the FIRST pass is one request and no append: \(start.up)/\(start.ledger)")
        var upTotal = start.up, appendTotal = start.ledger, contextTotal = start.contexts
        var passes = 1
        for _ in 0..<30 {
            await world.idle(2.0)
            let tick = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
            upTotal += tick.up; appendTotal += tick.ledger; contextTotal += tick.contexts
            if tick.up > 0 { passes += 1 }
        }
        probeLine("TRY 10 contested paths 60 s: frames up \(upTotal), appends \(appendTotal), lockContexts \(contextTotal), real passes \(passes)")
        #expect(passes <= 3)
        #expect(upTotal <= 3)
        #expect(appendTotal == 0)
        #expect(await locks.status.parked == Set(contested))
    }
}

/// A gate a test parks a release at, to hold it "on its way".
actor ReleaseGate {
    private var armed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var parked = 0
    func arm() { armed = true }
    func pass() async {
        guard armed else { return }
        parked += 1
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        armed = false
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

// MARK: - the fix round after the adversarial review (F1 to F5, the two notes)

/// A port that records what it was asked while a release of the same path was on its way, for the
/// order of `ImplicitPathLocks` calls (review F5). A release parks until the test opens it.
actor StubPortState {
    private var releasing: [String: Int] = [:]
    private(set) var asksWhileReleasing: [String] = []
    private(set) var releaseCalls = 0
    private var parked: [Int: CheckedContinuation<Void, Never>] = [:]
    private var opened = Set<Int>()

    func beginRelease(_ paths: [String]) -> Int {
        releaseCalls += 1
        for path in paths { releasing[path, default: 0] += 1 }
        return releaseCalls
    }
    func wait(_ id: Int) async {
        if opened.contains(id) { return }
        await withCheckedContinuation { parked[id] = $0 }
    }
    func open(_ id: Int) {
        opened.insert(id)
        parked.removeValue(forKey: id)?.resume()
    }
    func endRelease(_ paths: [String]) {
        for path in paths {
            guard let count = releasing[path] else { continue }
            releasing[path] = count > 1 ? count - 1 : nil
        }
    }
    func noteAsk(_ paths: [String]) {
        for path in paths where (releasing[path] ?? 0) > 0 { asksWhileReleasing.append(path) }
    }
}

struct StubPort: ImplicitLockPort {
    let state: StubPortState
    func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
        await state.noteAsk(paths)
        return Dictionary(uniqueKeysWithValues: paths.map { ($0, ImplicitLockOutcome.granted) })
    }
    func release(paths: [String]) async {
        let id = await state.beginRelease(paths)
        await state.wait(id)
        await state.endRelease(paths)
    }
}

extension HydrangeaLockTryTests {
    private func until(_ what: String, seconds: Double = 10, _ condition: @Sendable () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(3))
        }
        Issue.record("timed out after \(seconds) s waiting for \(what)")
    }

    // MARK: F1: the origin record lives as long as the holder holds, waits or is being granted

    /// A remote chat holds `x` and has an acquire for `y` parked behind another session; it releases
    /// `x`. The release leaves the chat holding NOTHING, but its parked acquire is about to grant:
    /// the origin record must stay (the reap sweeps exempt the session by it, the ledger attributes
    /// the grant to the device by it, and its later release is authorized by it). Before the fix the
    /// release cleared it on an empty held set: the grant then stood with no origin, and the release
    /// of it was refused for good (`not-a-remote-session`).
    @Test func aParkedAcquireKeepsTheOriginAgainstTheReleaseOfAnotherPathOfTheSameHolder() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.002, announcesTry: false)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let chat = SessionID(rawValue: "chat-7")
        _ = await world.engine.acquire(SessionID(rawValue: "agent-A"), domain: world.domain, files: ["y"])
        #expect(await acquireAsk(world, holder: chat.rawValue, paths: ["x"]) == .granted)
        let client = world.client, authority = world.authorityID, project = world.project
        let parked = Task {
            await client.hydrangeaLockAcquire(
                projectUUID: project, domainRef: "main", sessionID: chat.rawValue, paths: ["y"],
                from: authority)
        }
        let engine = world.engine
        await world.link.run { await engine.isWaiting(chat) }
        #expect(await engine.isWaiting(chat), "the second acquire is parked behind agent-A")

        #expect(await releaseAsk(world, holder: chat.rawValue, paths: ["x"]), "the release of x is accepted")
        let auth = try #require(await world.node.lockAuthority)
        #expect(await auth.sessionIsRemote(chat), "a waiting holder is still a remote session")

        // The other session lets go: the parked acquire is granted, with its origin.
        await engine.releaseAll(SessionID(rawValue: "agent-A"))
        let outcome = LockWorldBox<HydrangeaLockDecisionMsg.Outcome?>()
        let done = LockWorldFlag()
        Task { outcome.set(await parked.value); done.set() }
        await world.link.run(patience: 30) { done.isSet }
        #expect(outcome.value == .some(.granted))
        #expect(await auth.sessionIsRemote(chat), "the grant has its origin record")
        #expect(await releaseAsk(world, holder: chat.rawValue, paths: nil), "and its release is accepted, not refused")
        #expect(await engine.rawState().holds.isEmpty)
        #expect(await auth.sessionIsRemote(chat) == false, "the record goes with the last hold")
    }

    /// The same holder asks for `p2` (batch) while it releases `p1`, back to back on one connection,
    /// as the producers send them (the host runs the batch in its own task and the release inline):
    /// whatever the interleaving, a holder that holds a path has its origin record and its ledger
    /// records name the device. A stress GUARD: the window between a request's origin write and its
    /// engine turn cannot be held still on a real wire; the deterministic proof is in
    /// `HydrangeaSupersededLockAuthorityTests` (an ask in flight is a state the origin outlives).
    @Test func aBatchAndTheReleaseOfAnotherPathBackToBackNeverLeaveAHoldWithoutItsOrigin() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.002)
        let holder = shared(world)
        let auth = try #require(await world.node.lockAuthority)
        #expect((await tryAsk(world, holder: holder, paths: ["p0"]))?.granted == ["p0"])
        for i in 1...25 {
            let client = world.client, authority = world.authorityID, project = world.project
            let done = LockWorldCounter()
            // Back to back in the producers' order: the release of the old path, then the batch.
            Task {
                _ = await client.hydrangeaLockRelease(
                    projectUUID: project, domainRef: "main", sessionID: holder, paths: ["p\(i - 1)"],
                    requiredHeads: [], from: authority)
                done.bump()
            }
            Task {
                _ = await client.hydrangeaLockTryAcquire(
                    projectUUID: project, domainRef: "main", sessionID: holder, paths: ["p\(i)"],
                    authorityEpoch: nil, from: authority)
                done.bump()
            }
            await world.link.run(patience: 30) { done.value == 2 }
            #expect(done.value == 2)
            await drain(world)
            let held = await holders(world)[holder] ?? []
            if !held.isEmpty {
                #expect(await auth.sessionIsRemote(SessionID(rawValue: holder)),
                        "round \(i): the holder holds \(held) and has no origin record")
            }
        }
        #expect(await releaseAsk(world, holder: holder, paths: nil), "its release is accepted")
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    // MARK: F2: a stray release on its way is never overtaken by an ask of the same path

    /// A path whose decision was lost to a cut (granted at the host, unknown to the client) is a stray;
    /// the next call on the port releases it. While that release is on its way, the parked edit's retry
    /// asks for the same path. The ask must wait for the release: an ask that went out beside it is
    /// granted, and the release then frees the path under a client that believes it holds it (two
    /// writers on one file). The release's send is held back at a gate to put the two in the one order
    /// the unordered senders of the old build could produce.
    @Test func aStrayReleaseOnItsWayIsNeverOvertakenByAnAskOfTheSamePath() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let gate = ReleaseGate()
        var port = world.makePort()
        let realRelease = port.wireReleasePaths
        port.wireReleasePaths = { holder, paths, authority in
            await gate.pass()
            return await realRelease(holder, paths, authority)
        }
        let locks = world.makeLocks(port: port)
        let p1 = "src/p1.swift", p2 = "src/p2.swift"
        let counters = world.counters

        // The ask of p1 reaches the host and is granted; the wire dies before the decision lands.
        let finished = LockWorldFlag()
        let first = Task { _ = await locks.authorize([p1]); finished.set() }
        await world.link.run { counters.verbs("try") >= 1 }
        await drain(world)
        world.dialer.cut()
        await world.link.run(patience: 30) { finished.isSet }
        _ = first
        let client = world.client, authority = world.authorityID
        _ = await world.link.run(patience: 30) { await client.canTryAcquireLocks(on: authority) == true }
        #expect(await holders(world)[shared(world)] == [p1], "the host holds what the client does not know of")
        #expect(await locks.status.parked == [p1])

        // A write of ANOTHER path is the next call on the port: it settles the stray, and the release parks.
        await gate.arm()
        let otherDone = LockWorldFlag()
        let other = Task { let a = await locks.authorize([p2]); otherDone.set(); return a }
        await until("the stray release to be on its way") { await gate.parked == 1 }
        // Two seconds later the retry of the parked p1 asks for it, while that release is in flight.
        await world.idle(2.5)
        let triesBefore = counters.verbs("try")
        let retryDone = LockWorldFlag()
        let retry = Task {
            _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
            retryDone.set()
        }
        await world.link.run(patience: 1) { retryDone.isSet }
        #expect(counters.verbs("try") == triesBefore, "no ask for p1 goes out while its release is on its way")

        await gate.open()
        let linkRunning = world.link
        await linkRunning.run(patience: 30) { retryDone.isSet && otherDone.isSet }
        _ = await bounded(other, "the write of the other path")
        _ = await bounded(retry, "the retry")
        await linkRunning.run { linkRunning.pendingEvents == 0 }
        await drain(world)

        let held = await holders(world)[shared(world)] ?? []
        let believed = await locks.status.held
        #expect(believed.contains(p1) == held.contains(p1),
                "the client believes it holds p1: \(believed.contains(p1)); the authority holds it: \(held.contains(p1))")
        #expect(believed.contains(p2) == held.contains(p2))
        _ = await world.measure(patience: 30) { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    // MARK: F5: an ask waits until NO release of its paths is in flight

    @Test func anAskWaitsUntilNoReleaseOfItsPathsIsInFlightNotJustTheFirst() async throws {
        let state = StubPortState()
        let clock = LockWorldBox<Double>()
        clock.set(0)
        let locks = ImplicitPathLocks(
            port: StubPort(state: state),
            now: { Date(timeIntervalSince1970: 1_800_000_000 + (clock.value ?? 0)) })
        _ = await locks.authorize(["p1"])
        clock.set(40)
        _ = await locks.authorize(["p2"])
        // p1 ends (release 1 parks); later p2 ends (release 2 parks).
        clock.set(61)
        let tickA = Task { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        await until("release 1 on its way") { await state.releaseCalls == 1 }
        clock.set(101)
        let tickB = Task { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        await until("release 2 on its way") { await state.releaseCalls == 2 }
        // Two writes want p1 (the second also p2): both wait for the releases.
        let wantsBoth = Task { await locks.authorize(["p1", "p2"]) }
        let wantsOne = Task { await locks.authorize(["p1"]) }
        try? await Task.sleep(for: .milliseconds(50))
        await state.open(1)
        _ = await bounded(wantsOne, "the write of p1")
        #expect(await locks.status.held == ["p1"], "the write of p1 took it once release 1 was answered")
        // p1 is given back again (release 3 parks) while the other write still waits for release 2.
        let giveBack = Task { await locks.releaseAll() }
        await until("release 3 on its way") { await state.releaseCalls == 3 }
        await state.open(2)
        try? await Task.sleep(for: .milliseconds(100))
        await state.open(3)
        _ = await bounded(wantsBoth, "the write of p1 and p2")
        _ = await bounded(giveBack, "the give-back")
        _ = (tickA, tickB)
        let violations = await state.asksWhileReleasing
        #expect(violations.isEmpty, "asked while a release was on its way: \(violations)")
    }

    // MARK: note (ii): refusals that say "not the authority" re-resolve instead of recording a denial

    @Test func aNotAuthorityOrClosingRefusalIsUnavailableAndRecordsNoDenial() async throws {
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        let answers = LockWorldBox<[HydrangeaLockTryDecision.Refusal?]>()
        answers.set([.notAuthority, .closing, .staleEpoch, .notPermitted, nil])
        let calls = LockWorldCounters()
        var port = HydrangeaNodeImplicitLockPort(
            deviceID: "dev", projectUUID: project, domain: LockDomain("main"),
            engine: HydrangeaLockManager(), remoteAuthority: { "authority" },
            wireAcquire: { _, _, _, _ in nil }, wireRelease: { _, _ in false })
        port.wireCapability = { _ in true }
        port.wireTry = { holder, paths, _ in
            calls.note(verb: "try")
            let next = answers.value?.first ?? nil
            answers.set(Array((answers.value ?? []).dropFirst()))
            return HydrangeaLockTryDecision(
                requestID: "r", projectUUID: project, domainRef: "main", sessionID: holder,
                granted: next == nil ? paths : [], denied: [], refusal: next)
        }
        // The replicated fold shows the path held by someone else: a recorded denial would suppress
        // the next ask for the backstop time.
        port.heldElsewhere = { $0 }
        let expected: [ImplicitLockOutcome] = [.unavailable, .unavailable, .unavailable, .denied, .granted]
        for (round, outcome) in expected.enumerated() {
            let answer = await port.tryAcquire(paths: ["p"])
            #expect(answer["p"] == outcome, "round \(round)")
            if outcome == .unavailable {
                #expect(port.asks.lastDenied("p") == nil, "round \(round): no denial recorded")
            }
            if outcome == .denied { port.asks.forget(["p"]) }
        }
        #expect(calls.verbs("try") == 5, "every ask went out: no suppression by a recorded denial")
    }

    // MARK: note (i): the holder is bound to the device that sends it (the wire)

    @Test func aRequestNamingAnotherDevicesImplicitHolderIsRefusedOnEveryVerb() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let other = shared(world, device: "someone-elses-device")
        let try1 = try #require(await tryAsk(world, holder: other, paths: ["a"]))
        #expect(try1.refusal == .notPermitted && try1.granted.isEmpty && try1.denied.isEmpty)
        let perPath = HydrangeaImplicitLockHolder.name(device: "someone-elses-device", path: "z")
        #expect(await acquireAsk(world, holder: perPath, paths: ["z"]) == .cancelled)
        #expect(await world.engine.rawState().holds.isEmpty, "nothing was taken for another device")
        // The legitimate holder is untouched by all of it, and the other device cannot release it.
        let mine = shared(world)
        #expect((await tryAsk(world, holder: mine, paths: ["a"]))?.granted == ["a"])
        #expect(await world.node.lockAuthority?.sessionIsRemote(SessionID(rawValue: other)) == false)
        #expect(await releaseAsk(world, holder: other, paths: nil) == false)
        #expect(await holders(world)[mine] == ["a"])
        // A chat id is no implicit holder: any device may name it (its own authorization applies).
        #expect(await acquireAsk(world, holder: "chat-9", paths: ["c"]) == .granted)
        #expect(await releaseAsk(world, holder: "chat-9", paths: nil))
        #expect(await releaseAsk(world, holder: mine, paths: nil))
    }
}

// MARK: - fix round 2: R2-F3a, R2-F3b and the reconciliation of the periodic settle

extension HydrangeaLockTryTests {
    /// A virtual `sleep` for `HydrangeaImplicitSettleLoop`: the link's clock.
    private func linkSleep(_ link: LockLink) -> @Sendable (Duration) async throws -> Void {
        { duration in
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            await link.sleep(seconds)
            try Task.checkCancellation()
        }
    }

    /// `port` reading `fold` as the fold of this device, with `grace`.
    private func withFold(
        _ port: HydrangeaNodeImplicitLockPort, _ fold: LockFoldReplica, _ world: LockWorld,
        grace: TimeInterval
    ) -> HydrangeaNodeImplicitLockPort {
        var staged = port
        staged.heldByMe = fold.heldByMe(device: world.clientID, project: world.project)
        staged.foldGrace = grace
        return staged
    }

    /// `passes` passes of the port's own duty, `every` virtual seconds apart (what the timer does).
    private func settlePasses(
        _ world: LockWorld, _ port: HydrangeaNodeImplicitLockPort, passes: Int, every: Double = 5
    ) async {
        for _ in 0..<passes {
            await world.idle(every)
            _ = await world.measure(patience: 30) { await port.settle() }
        }
    }

    // MARK: R2-F3a: an idle device retries an owed release on a timer of its own

    /// The review's interleaving, in the producers' real order: a device holds p1 and p2 on authority
    /// A; A hands over to B; the holds idle out (the lane ticks the locks every second) while B cannot
    /// be reached, and the release is owed. B comes back. The user makes NO further edit: the locks
    /// have nothing held, releasing or parked, so `ImplicitPathLocks.tick` never calls the port, and B,
    /// which never expires a CONNECTED device's holds, kept both paths for as long as the device was
    /// online. The port's own timer sends the release again and B confirms.
    @Test func anIdleDeviceRetriesAnOwedReleaseOnItsOwnTimerWithoutAnyEdit() async throws {
        let link = LockLink()
        let identity = DeviceIdentity()
        let a = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        let b = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true, sharing: link, clientIdentity: identity)
        defer { Task { await a.stop(); await b.stop() } }
        link.configure(oneWay: 0.005)
        let current = LockWorldBox<String>()
        current.set(a.authorityID)
        let device = identity.hostID
        let sharedName = HydrangeaImplicitLockHolder.shared(device: device, project: a.project)
        let port = twoHostPort([a, b], device: device, current: current)
        let locks = ImplicitPathLocks(port: port, now: { Date(timeIntervalSince1970: 1_800_000_000 + link.now) })

        _ = await a.measure { _ = await locks.authorize(["p1", "p2"]) }
        await replayFold(into: b, holder: sharedName, paths: ["p1", "p2"], device: device)
        await disconnected(a)
        await disconnected(b)
        current.set(b.authorityID)
        // 65 s with no edit: the lane's tick ends the holds and the release cannot be delivered.
        await a.idle(65)
        _ = await a.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        #expect(await locks.status.held.isEmpty)
        #expect(port.grants.uncertainCount == 2, "the release is owed")
        await reconnected(b)
        #expect(await holders(b)[sharedName] == ["p1", "p2"], "B still holds both")

        // From here the device is idle and online: the lane keeps ticking the locks (it does so every
        // second, and `tick` returns at once), and the port's timer is the only thing that can send.
        let stop = LockWorldFlag()
        let ticker = Task {
            while !stop.isSet {
                await link.sleep(1)
                _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
            }
        }
        let loop = HydrangeaImplicitSettleLoop(port: port, sleep: linkSleep(link))
        await b.idle(120)
        stop.set()
        loop.stop()
        _ = ticker
        let left = await holders(b)[sharedName] ?? []
        #expect(left.isEmpty, "the owed release was retried on the timer: B still holds \(left)")
        #expect(port.grants.uncertainCount == 0, "and confirmed")
        #expect(loop.completedPasses >= 10, "the timer ran: \(loop.completedPasses) passes in 120 s")
    }

    // MARK: R2-F3b(a): the client stops when the fold shows its holder does not hold the path

    /// A lost batch that never reached the host leaves an owed release for a hold the host never had.
    /// The host cannot confirm it (this world's authority has no fold to acknowledge it from; a refusal
    /// is what the unfixed host answers too), and before the fix it was sent every 80 s for the life of
    /// the process. Now the replicated fold, shown not to hold the path a grace after the last answer,
    /// ends it, and nothing more is sent.
    @Test func anOwedReleaseForAHoldTheHostNeverHadStopsWhenTheFoldShowsItFree() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let fold = LockFoldReplica(engine: world.engine, link: world.link, domain: world.domain, interval: 0)
        let port = withFold(world.makePort(), fold, world, grace: 60)
        // The batch's frame is cut before it arrives.
        let before = world.link.frames(LockLink.toHost)
        let link = world.link
        let finished = LockWorldFlag()
        let ask = Task { _ = await port.tryAcquire(paths: ["ghost.swift"]); finished.set() }
        await link.run(patience: 5) { link.frames(LockLink.toHost) > before }
        world.dialer.cut()
        await link.run(patience: 30) { finished.isSet }
        _ = ask
        await reconnected(world)
        #expect(world.counters.verbs("try") == 0, "the request never arrived")
        #expect(port.grants.uncertainCount == 1, "the port cannot know: the hold is owed a release")

        await settlePasses(world, port, passes: 6)  // 30 s
        #expect(port.grants.uncertainCount == 1, "inside the grace the fold proves nothing about a path just asked")
        let sentInside = world.counters.verbs("release")
        #expect(sentInside >= 1, "it is released again meanwhile (spaced), as an owed release is")
        await settlePasses(world, port, passes: 10)  // 80 s
        #expect(port.grants.uncertainCount == 0, "the fold shows the path free after the grace: settled")
        let sentAtStop = world.counters.verbs("release")
        await settlePasses(world, port, passes: 60, every: 10)  // 600 s more
        #expect(world.counters.verbs("release") == sentAtStop, "nothing is sent for a settled path, ever again")
    }

    /// The same decision of the log, exactly: the grace, the busy checks, a clock that steps back, an
    /// entry that is certain, and the fold that must show a stray for the whole grace.
    @Test func theGraceAndTheBusyChecksOfTheReconciliationAreExact() {
        let log = HydrangeaImplicitGrantLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
        log.note(["u"], shared: true, authority: "A", certain: false, at: t0)
        log.note(["c"], shared: true, authority: "A", certain: true, at: t0)
        // The fold does not show `u`: not before the grace, never while a call decides it or an ask
        // of it is in flight, never on a clock that stepped back; a certain entry never.
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(59), grace: 60).settled.isEmpty)
        log.enter(["u"])
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(61), grace: 60).settled.isEmpty, "being decided")
        log.leave(["u"])
        #expect(log.reconcile(foldHeld: [:], inFlight: ["u"], at: at(61), grace: 60).settled.isEmpty, "being asked")
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(-5), grace: 60).settled.isEmpty, "clock stepped back")
        #expect(log.reconcile(foldHeld: ["u": true], inFlight: [], at: at(500), grace: 60).settled.isEmpty, "the fold shows it held")
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(61), grace: 60).settled == ["u"])
        #expect(log.count == 1 && log.grant(for: "c")?.certain == true, "the certain entry stays for ever")
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(100_000), grace: 60).settled.isEmpty)

        // An entry with no age is never old enough.
        log.note(["z"], shared: true, authority: "A", certain: false)
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(100_000), grace: 60).settled.isEmpty)
        log.forget(["z"])
        // A stray: accounted for by an entry of either certainty, by a path spelled differently, by a
        // call deciding it, by an ask in flight; and its clock starts over each time it is accounted
        // for or leaves the fold.
        let stray: [String: Bool] = ["s": true]
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(0), grace: 60).adopted.isEmpty)
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(59), grace: 60).adopted.isEmpty)
        #expect(log.reconcile(foldHeld: [:], inFlight: [], at: at(70), grace: 60).adopted.isEmpty, "it left the fold: the clock restarts")
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(80), grace: 60).adopted.isEmpty)
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(139), grace: 60).adopted.isEmpty, "59 s since it came back")
        log.enter(["s"])
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(300), grace: 60).adopted.isEmpty, "being decided")
        log.leave(["s"])
        #expect(log.reconcile(foldHeld: stray, inFlight: ["s"], at: at(301), grace: 60).adopted.isEmpty, "being asked")
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(302), grace: 60).adopted.isEmpty, "the clock restarted")
        #expect(log.reconcile(foldHeld: stray, inFlight: [], at: at(363), grace: 60).adopted == ["s"])
        #expect(log.grant(for: "s")?.certain == false && log.grant(for: "s")?.shared == true)
        // A certain entry of a path the fold shows held is the device's own: never adopted, however long.
        #expect(log.reconcile(foldHeld: ["c": true], inFlight: [], at: at(10_000), grace: 60).adopted.isEmpty)
        // The same path spelled `./c` in the fold's key is the same path.
        log.note(["./d"], shared: true, authority: nil, certain: true, at: t0)
        #expect(log.reconcile(foldHeld: ["d": true], inFlight: [], at: at(20_000), grace: 60).adopted.isEmpty)
        #expect(log.reconcile(foldHeld: ["d": true], inFlight: [], at: at(40_000), grace: 60).adopted.isEmpty)
    }

    // MARK: the reconciliation: a stranded grant is released, a used path never is

    /// The host runs a batch in its own task and a release inline. A batch whose decision timed out is
    /// still on the host, waiting for the main actor's snapshot; the stray release for it (the holder
    /// holds `p0`, so its origin exists) runs first, finds nothing to release and is answered "released";
    /// the client forgets the path; the batch then grants it and its decision is dropped. The host holds
    /// `p1` under the device's holder for as long as the device is online. The periodic settle finds it
    /// in the fold, accounted for by nothing, and releases it after the grace; `p0` is never touched.
    @Test func aGrantThatLandsAfterItsDecisionTimedOutAndAStrayReleaseRanFirstIsReleasedByTheSettle() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        await world.client.setHydrangeaLockTryTimeout(.milliseconds(150))
        let fold = LockFoldReplica(engine: world.engine, link: world.link, domain: world.domain, interval: 0)
        let port = withFold(world.makePort(), fold, world, grace: 30)
        let sharedName = shared(world)
        let link = world.link

        let first = await world.measure(patience: 30) { _ = await port.tryAcquire(paths: ["p0"]) }
        #expect(first.finished)
        #expect(await holders(world)[sharedName] == ["p0"])

        // The batch for p1 reaches the host and stalls before its engine turn; the client's decision
        // wait ends (150 ms of real time): p1 is owed a release.
        let stall = LockWorldStall()
        await world.data.armStall(stall)
        let finished = LockWorldFlag()
        let ask = Task { _ = await port.tryAcquire(paths: ["p1"]); finished.set() }
        await link.run(patience: 30) { finished.isSet }
        _ = ask
        #expect(await world.data.stalledCalls == 1, "the batch is parked on the host's snapshot")
        #expect(port.grants.uncertainCount == 1)

        // The stray release goes out and runs inline on the host: p0 is held, so the origin is there,
        // p1 is not held yet: "released". The client forgets p1.
        _ = await world.measure(patience: 30) { await port.settle() }
        #expect(port.grants.grant(for: "p1") == nil, "the client believes p1 is released")
        // The snapshot arrives; the batch grants p1 and its decision is dropped.
        await stall.open()
        await link.run(patience: 30) { await holders(world)[sharedName] == ["p0", "p1"] }
        #expect(await holders(world)[sharedName] == ["p0", "p1"], "p1 is held on the host, under a client that has forgotten it")
        #expect(port.grants.count == 1 && port.grants.grant(for: "p0")?.certain == true)

        // Inside the grace nothing is released; after it, p1 goes and p0 stays.
        await settlePasses(world, port, passes: 4)  // 20 s
        #expect(await holders(world)[sharedName] == ["p0", "p1"], "the grace is not over")
        await settlePasses(world, port, passes: 8)  // 60 s
        #expect(await holders(world)[sharedName] == ["p0"], "the stranded grant was released; the held path was not")
        #expect(port.grants.grant(for: "p0")?.certain == true)
        await settlePasses(world, port, passes: 12)
        #expect(await holders(world)[sharedName] == ["p0"], "and it stays so")
        _ = await world.measure(patience: 30) { await port.release(paths: ["p0"]) }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    /// Safety, in three states a careless reconciliation would release a path the device uses in.
    /// (1) A grant in flight: the host has granted it (the engine holds it, the fold shows it) and the
    /// answer is 40 s away (a slow ledger). (2) A re-acquire: the path was released and confirmed, then
    /// taken again, while the fold lags and still shows the old hold. (3) A fold that lags or is briefly
    /// AHEAD of the port: both are covered by the same checks.
    @Test func aGrantInFlightAndAReacquiredPathAreNeverReleasedByTheSettle() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 40, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let fold = LockFoldReplica(engine: world.engine, link: world.link, domain: world.domain, interval: 0)
        let port = withFold(world.makePort(), fold, world, grace: 10)
        let link = world.link
        let counters = world.counters

        // (1) the fold is AHEAD of the port for 40 s: the engine holds q, the answer has not come.
        let answer = LockWorldBox<[String: ImplicitLockOutcome]>()
        let done = LockWorldFlag()
        let ask = Task { answer.set(await port.tryAcquire(paths: ["q"])); done.set() }
        let settling = LockWorldFlag()
        let passes = Task {
            for _ in 0..<12 {
                await link.sleep(5)
                await port.settle()
            }
            settling.set()
        }
        await link.run(patience: 30) { done.isSet && settling.isSet }
        _ = ask; _ = passes
        #expect(answer.value?["q"] == .granted)
        #expect(counters.verbs("release") == 0, "no release was sent for a path being granted")
        #expect(await holders(world)[shared(world)] == ["q"])
        #expect(port.grants.grant(for: "q")?.certain == true)

        // (2) a re-acquire with a lagging fold.
        let lagging = LockFoldReplica(engine: world.engine, link: link, domain: world.domain, interval: 30)
        let lagged = withFold(port, lagging, world, grace: 10)
        _ = await world.measure(patience: 30) { await lagged.release(paths: ["q"]) }
        #expect(lagged.grants.grant(for: "q") == nil)
        _ = await world.measure(patience: 30) { _ = await lagged.tryAcquire(paths: ["q"]) }
        let releasesBefore = counters.verbs("release")
        await settlePasses(world, lagged, passes: 24)  // 120 s, the fold behind by up to 30 s
        lagging.stop()
        #expect(await holders(world)[shared(world)] == ["q"], "the re-acquired path is still held")
        #expect(counters.verbs("release") == releasesBefore, "and nothing was sent for it")
        #expect(lagged.grants.grant(for: "q")?.certain == true)
        _ = await world.measure(patience: 30) { await lagged.release(paths: ["q"]) }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    /// A fold that is BEHIND for longer than the grace (here 100 s against 20 s) costs a trip, never a
    /// hold: the owed release of a path the host really holds, undeliverable meanwhile, is dropped
    /// when the fold shows it free; the fold then catches up, shows the hold, and the reconciliation
    /// releases it after the grace again.
    @Test func aFoldThatLagsLongerThanTheGraceCostsATripAndNeverAStrandedHold() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001, announcesTry: true)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let fold = LockFoldReplica(engine: world.engine, link: world.link, domain: world.domain, interval: 100)
        let port = withFold(world.makePort(), fold, world, grace: 20)
        let link = world.link, counters = world.counters
        let sharedName = shared(world)

        // The host grants p; the wire dies before the decision lands; the host stays unreachable.
        let finished = LockWorldFlag()
        let ask = Task { _ = await port.tryAcquire(paths: ["p"]); finished.set() }
        await link.run(patience: 5) { counters.verbs("try") >= 1 }
        await drain(world)
        world.dialer.refuse(true)
        world.dialer.cut()
        await link.run(patience: 30) { finished.isSet }
        _ = ask
        #expect(await holders(world)[sharedName] == ["p"])
        #expect(port.grants.uncertainCount == 1)
        // The fold (published every 100 s) was last read before the grant: it shows nothing.
        await settlePasses(world, port, passes: 3)  // 15 s: inside the grace
        #expect(port.grants.uncertainCount == 1, "inside the grace the entry stands")
        await settlePasses(world, port, passes: 4)  // 35 s: past the grace, the stale fold still shows free
        #expect(port.grants.uncertainCount == 0, "the lagging fold settled the entry (the price of a fold that lags)")
        #expect(await holders(world)[sharedName] == ["p"], "the host still holds p")
        // The link is back and the fold catches up (its next publication at t = 100 s).
        world.dialer.refuse(false)
        let client = world.client, authorityID = world.authorityID
        _ = await link.run(patience: 30) { await client.canTryAcquireLocks(on: authorityID) == true }
        await settlePasses(world, port, passes: 40)  // +200 s
        #expect(await holders(world)[sharedName] == nil, "the fold showed the hold; the reconciliation released it")
        #expect(port.grants.count == 0)
        fold.stop()
    }
}

/// A counter two tasks can bump.
final class LockWorldCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
