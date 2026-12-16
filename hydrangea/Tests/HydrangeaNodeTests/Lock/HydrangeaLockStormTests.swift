import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode

/// OPT-1.5, the autonomous part (no wire change): what a device-user write touching N paths costs
/// over the real lock wire (`PeerClient` -> `SyncHost` -> `HydrangeaNode` lock entry points ->
/// `HydrangeaLockAuthority` -> `HydrangeaLockManager`), through a link with latency and a serial
/// ledger. Counts are exact; elapsed time is virtual.
///
/// BASELINE on the unmodified code (taken with the same harness, `notes/opt-1.5-storm-baseline.out`),
/// frames up / ledger appends / `lockContexts` calls:
///   free first write, N paths:  N / N / 2N, and N serial round trips (N=100 @ 100 ms: 10.0 s)
///   a denied path, EVERY ask:   2 / 2 / 1 per path (first write and each 2 s retry)
///   10 contested paths, 60 s:   600 frames, 600 appends, 300 `lockContexts`
@Suite("OPT-1.5 implicit lock storm (link model)", .serialized)
struct HydrangeaLockStormTests {
    private func paths(_ n: Int) -> [String] {
        (0..<n).map { String(format: "src/dir%02d/file%04d.swift", $0 % 7, $0) }
    }

    /// The value of `task`, or nil after `seconds` of real time (the test then fails, never hangs).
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

    // MARK: - A1: the asks overlap

    @Test func aWriteTouchingManyFreePathsDoesNotWaitOneRoundTripPerPath() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.002)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)  // 100 ms round trip
        let wanted = Set(paths(100))
        let locks = world.makeLocks()
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        let cost = await world.measure { result.set(await locks.authorize(wanted)) }

        #expect(result.value?.allowed == wanted)
        #expect(cost.acquire == 100)
        // Serial: 100 x 0.1 s = 10 s. Overlapped 16 at a time: 7 waves, the 2 ms ledger chain
        // (100 x 2 ms) behind them. Anything under half of the serial time proves the overlap.
        #expect(cost.elapsed < 5.0, "elapsed \(cost.elapsed) s")
        probeLine("A1 free first write n=100 rtt=100ms: \(cost.elapsed) s, frames up \(cost.up), appends \(cost.ledger)")
    }

    @Test func overlappingAsksStillAnswerEachPathExactly() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let all = paths(40)
        // Half of them held by someone else.
        await holdAll(world, Array(all.prefix(20)))
        let locks = world.makeLocks()
        let result = LockWorldBox<ImplicitPathLocks.Authorization>()
        _ = await world.measure { result.set(await locks.authorize(Set(all))) }

        #expect(result.value?.allowed == Set(all.suffix(20)))
        #expect(result.value?.parked == Set(all.prefix(20)))
        // The authority holds exactly what the client was told it holds.
        let held = await world.engine.rawState().holds
            .filter { $0.session.rawValue.hasPrefix(world.userPrefix) }.map(\.path)
        #expect(Set(held) == Set(all.suffix(20)))
    }

    @Test func cancellingAWriteMidWindowLeavesNothingHeldOnTheAuthority() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let wanted = Set(paths(64))
        let locks = world.makeLocks()
        let finished = LockWorldFlag()
        let task = Task { _ = await locks.authorize(wanted); finished.set() }
        let counters = world.counters
        // Stop the write when a few asks are on the wire (the first wave is 16 wide).
        await world.link.run { counters.verbs("acquire") >= 8 }
        task.cancel()
        await world.link.run { finished.isSet }
        #expect(finished.isSet)
        // A cancelled caller starts no new ask: only the first wave ever reached the host.
        #expect(counters.verbs("acquire") <= 16 + 1, "asks: \(counters.verbs("acquire"))")

        // Every grant that arrived after the cancel was reported to the engine above (owned, not
        // dropped): giving everything back leaves the authority with no holder at all.
        _ = await world.measure { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
        #expect(await locks.status.held.isEmpty)
    }

    @Test func aLinkCutMidWindowConvergesAndStrandsNoGrant() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.05)
        let wanted = Set(paths(32))
        let locks = world.makeLocks()
        let finished = LockWorldFlag()
        let task = Task { _ = await locks.authorize(wanted); finished.set() }
        let counters = world.counters
        await world.link.run { counters.verbs("acquire") >= 6 }
        // The wire dies with asks in flight (granted at the host, answers lost, or never sent).
        world.dialer.cut()
        await world.link.run(patience: 30) { finished.isSet }
        _ = task
        #expect(finished.isSet)
        // The client redials on a real timer: wait (in real time) for the wire to be back.
        let client = world.client
        let reconnected = await world.link.run(patience: 30) {
            (await client.presences()).contains { $0.connected }
        }
        #expect(reconnected)

        // The client retries what it did not get (each tick asks again; a re-ask of a path the
        // authority already granted to this holder is answered granted, not queued).
        for _ in 0..<12 {
            if await locks.status.held == wanted { break }
            await world.idle(2.5)
            _ = await world.measure(patience: 30) {
                _ = await locks.tick(fence: 0, fenceApplied: { _ in true })
            }
        }
        #expect(await locks.status.held == wanted)
        let mine = await world.engine.rawState().holds
            .filter { $0.session.rawValue.hasPrefix(world.userPrefix) }.map(\.path)
        #expect(Set(mine) == wanted, "the authority holds exactly what the client believes it holds")

        _ = await world.measure(patience: 30) { await locks.releaseAll() }
        #expect(await world.engine.rawState().holds.isEmpty)
    }

    // MARK: - A2: no update-on-grant work for a holder that is no chat

    @Test func aGrantToTheDeviceUserCostsOneLockContextsAndNoWorktreePreparation() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.001)
        let locks = world.makeLocks()
        let cost = await world.measure { _ = await locks.authorize(Set(paths(10))) }
        // Baseline: 2 `lockContexts` and 1 `prepareWorktreesForLockGrant` per granted path.
        #expect(cost.contexts == 10)
        #expect(cost.prepares == 0)
    }

    @Test func aGrantToASessionServedForAnotherHostRunsNoWorktreePreparation() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0)
        defer { Task { await world.stop() } }
        let request = HydrangeaLockRequest(
            requestID: "r1", projectUUID: world.project, domainRef: "main",
            sessionID: "remote-chat-session", paths: ["Sources"])
        let before = await world.data.prepareCalls
        let outcome = await world.node.lockAcquire(request, from: "some-other-host")
        #expect(outcome == .granted)
        #expect(await world.data.prepareCalls == before)
    }

    /// Three kinds of holder id are told apart for ever: a chat's session id, the per-path shape
    /// `user@<device>:<path>` and the per-project shape `user@<device>#<project>`. `matches` takes the
    /// last two (the shape of both is what the authority's update-on-grant skip and its drop hook key
    /// on), and no chat id.
    @Test func onlyTheImplicitHolderShapesSkipTheWorktreePreparation() {
        let matches = HydrangeaImplicitLockHolder.matches
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        #expect(matches(HydrangeaImplicitLockHolder.name(device: "dev", path: "a/b.swift")))
        #expect(matches(HydrangeaImplicitLockHolder.shared(device: "dev", project: project)))
        #expect(matches("user@dev:x"))
        #expect(!matches("user"))
        #expect(!matches("user@"))
        #expect(!matches("user@:x"), "no device")
        #expect(!matches("session-1"))
        #expect(!matches("remote-session"))
        #expect(!matches("xuser@dev:x"))
        // Chat session ids are generated as UUID strings: no `@`, so never a shape.
        for _ in 0..<1000 { #expect(!matches(SessionID.generate().rawValue)) }
    }

    /// One builder, one parser: hostile names (`#`, `:`, `@`, uuid-looking tails) are read the way
    /// they were built, and never as something else.
    @Test func theHolderParserReadsWhatTheBuilderWroteWhateverTheNames() {
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        let upper = project.uuidString  // upper case: not the canonical project suffix
        let tail = "#" + project.uuidString.lowercased()
        typealias Holder = HydrangeaImplicitLockHolder
        // The per-project shape.
        #expect(Holder.parse(Holder.shared(device: "dev", project: project))
            == .shared(device: "dev", project: project))
        #expect(Holder.shared(device: "dev", project: project)
            == "user@dev#0a0a0a0a-1234-4567-89ab-0123456789ab")
        // A device with `#` or `@` in it: the project is still the LAST 37 characters.
        let odd = Holder.shared(device: "d#e@v", project: project)
        #expect(Holder.parse(odd) == .shared(device: "d#e@v", project: project))
        #expect(Holder.device(of: odd) == "d#e@v")
        // A path that looks like a per-project suffix is still a path: the first `:` ends the device.
        let looksShared = Holder.name(device: "dev", path: "x\(tail)")
        #expect(Holder.parse(looksShared) == .perPath(device: "dev"))
        for path in ["a:b", "a@b", "a#b", "#", ":", "@:#", tail, upper, "../x", ""] {
            let name = Holder.name(device: "dev", path: path)
            #expect(Holder.parse(name) == .perPath(device: "dev"), "\(path)")
            #expect(Holder.device(of: name) == "dev")
        }
        // An upper-case or short suffix is not a project: a bare device that happens to contain `#`.
        #expect(Holder.parse("user@dev#\(upper)") == .shared(device: "dev#\(upper)", project: nil))
        #expect(Holder.parse("user@dev#1234") == .shared(device: "dev#1234", project: nil))
        // Not holders at all.
        for id in ["", "user", "user@", "user@:x", "chat", "USER@dev:x", " user@dev:x", "agent@dev#\(project)"] {
            #expect(Holder.parse(id) == nil, "\(id)")
        }
    }

    /// What a build that does not know the per-project shape (part A and earlier) makes of such a
    /// holder in a replicated fold: someone else's, never free and never its own.
    @Test func aBuildThatKnowsOnlyThePerPathShapeReadsAProjectHolderAsSomeoneElses() {
        let project = UUID(uuidString: "0A0A0A0A-1234-4567-89AB-0123456789AB")!
        // Part A's own-holder test, verbatim: `sessionID != per-path name for this path`.
        let shared = HydrangeaImplicitLockHolder.shared(device: "dev", project: project)
        #expect(shared != HydrangeaImplicitLockHolder.name(device: "dev", path: "a.swift"))
        // And part A's `matches` (a colon after the prefix) does not match it, so a part A authority
        // treats it as any other session: it is a holder, it keeps the path from every other holder.
        let partAMatches: (String) -> Bool = {
            $0.hasPrefix("user@") && $0.dropFirst("user@".count).contains(":")
        }
        #expect(!partAMatches(shared))
    }

    // MARK: - A3: the engine's non-waiting acquire

    @Test func engineTryAcquireAnswersEachPathExactlyAndPublishesOneRecord() async {
        let engine = HydrangeaLockManager()
        let records = LockWorldCounters()
        await engine.setLedgerAppend { records.note(record: $0) }
        let domain = LockDomain("main")
        let other = SessionID(rawValue: "other")
        let mine = SessionID(rawValue: "user@dev:p")
        _ = await engine.acquire(other, domain: domain, files: ["src/"])
        _ = await engine.acquire(mine, domain: domain, files: ["kept.txt"])
        await engine.ledgerQuiesce()
        let base = records.ledgerRecords

        let answer = await engine.tryAcquire(
            mine, domain: domain,
            files: ["src/a.swift", "free.txt", "kept.txt", "free.txt", "./other/x.txt", ""])
        #expect(answer["src/a.swift"] == false)       // directory-aware: `src/` is held by another
        #expect(answer["free.txt"] == true)
        #expect(answer["kept.txt"] == true)           // already held: granted
        #expect(answer["./other/x.txt"] == true)      // normalised for the decision, keyed as asked
        #expect(answer[""] == false)
        await engine.ledgerQuiesce()
        // ONE `acquired` record for everything newly granted, none for the denied path.
        #expect(records.ledgerRecords - base == 1)
        let held = await engine.heldPaths(mine)
        #expect(Set(held) == ["kept.txt", "free.txt", "other/x.txt"])

        // A call that grants nothing writes nothing and queues nothing.
        let none = await engine.tryAcquire(
            SessionID(rawValue: "user@dev:q"), domain: domain, files: ["src/b.swift"])
        #expect(none["src/b.swift"] == false)
        await engine.ledgerQuiesce()
        #expect(records.ledgerRecords - base == 1)
        #expect(await engine.rawState().waits.isEmpty)
    }

    @Test func concurrentTryAcquiresNeverGrantAPathTwice() async {
        let engine = HydrangeaLockManager()
        let domain = LockDomain("main")
        let files = (0..<40).map { "dir/file\($0).txt" }
        let answers = await withTaskGroup(of: (Int, [String: Bool]).self) { group in
            for i in 0..<25 {
                group.addTask {
                    (i, await engine.tryAcquire(
                        SessionID(rawValue: "user@dev\(i):x"), domain: domain, files: files))
                }
            }
            var all: [(Int, [String: Bool])] = []
            for await answer in group { all.append(answer) }
            return all
        }
        for file in files {
            #expect(answers.filter { $0.1[file] == true }.count == 1, "\(file)")
        }
        let holds = await engine.rawState().holds
        #expect(holds.count == files.count)
        #expect(Set(holds.map(\.path)).count == files.count)
    }

    @Test func aQueuedWaiterKeepsItsPlaceWhileTryAcquiresKeepArriving() async {
        let engine = HydrangeaLockManager()
        let domain = LockDomain("main")
        let holder = SessionID(rawValue: "holder")
        let w1 = SessionID(rawValue: "waiter-1")
        let w2 = SessionID(rawValue: "waiter-2")
        _ = await engine.acquire(holder, domain: domain, files: ["x"])
        let first = Task { await engine.acquire(w1, domain: domain, files: ["x"]) }
        await waiting(engine, w1)
        let second = Task { await engine.acquire(w2, domain: domain, files: ["x"]) }
        await waiting(engine, w2)
        for i in 0..<50 {
            let answer = await engine.tryAcquire(
                SessionID(rawValue: "user@dev:\(i)"), domain: domain, files: ["x"])
            #expect(answer["x"] == false)
        }
        await engine.release(holder, paths: ["x"])
        let firstOutcome = await bounded(first, "the first waiter's grant")
        #expect(firstOutcome != nil && firstOutcome != .cancelled)
        #expect(await engine.heldPaths(w1) == ["x"])
        #expect(await engine.isWaiting(w2))
        await engine.releaseAll(w1)
        _ = await bounded(second, "the second waiter to end")
    }

    @Test func cancelWaitEndsOnlyTheParkedWaitAndTouchesNoHold() async {
        let engine = HydrangeaLockManager()
        let domain = LockDomain("main")
        let chat = SessionID(rawValue: "chat")
        let agent = SessionID(rawValue: "agent")
        _ = await engine.acquire(chat, domain: domain, files: ["a"])
        _ = await engine.acquire(agent, domain: domain, files: ["b"])
        let delta = Task { await engine.acquire(chat, domain: domain, files: ["b"]) }
        await waiting(engine, chat)

        await engine.cancelWait(chat, domain: domain)
        let outcome = await bounded(delta, "the cancelled wait to end")
        if outcome == nil { await engine.releaseAll(agent) }  // frees the parked wait if cancelWait did not
        #expect(outcome == .cancelled)
        #expect(await engine.heldPaths(chat) == ["a"], "the earlier hold is untouched")
        #expect(await engine.heldPaths(agent) == ["b"])
        #expect(await engine.rawState().waits.isEmpty)
        // Nothing parked: a no-op.
        await engine.cancelWait(chat, domain: domain)
        #expect(await engine.heldPaths(chat) == ["a"])
    }

    @Test func aLocallyArbitratedDeniedPathWritesNothingAndParksNothing() async {
        let engine = HydrangeaLockManager()
        let counters = LockWorldCounters()
        await engine.setLedgerAppend { counters.note(record: $0) }
        let domain = LockDomain("main")
        let all = paths(30)
        _ = await engine.acquire(SessionID(rawValue: "agent-A"), domain: domain, files: all)
        await engine.ledgerQuiesce()
        let base = counters.ledgerRecords
        let port = HydrangeaNodeImplicitLockPort(
            deviceID: "dev", projectUUID: UUID(), domain: domain, engine: engine,
            remoteAuthority: { nil }, wireAcquire: { _, _, _, _ in nil },
            wireRelease: { _, _ in false })
        let started = Date()
        let answers = await port.tryAcquire(paths: all)
        #expect(Date().timeIntervalSince(started) < 2, "no 250 ms park per contested path")
        #expect(answers.values.allSatisfy { $0 == .denied })
        await engine.ledgerQuiesce()
        #expect(counters.ledgerRecords == base)
        #expect(await engine.rawState().waits.isEmpty)
    }

    // MARK: - A4: the retry asks the replicated fold first

    /// 10 contested paths for 60 s of 2 s retries: baseline 600 frames up, 600 ledger appends,
    /// 300 `lockContexts` (30 asks x 10 paths x (2, 2, 1)).
    @Test func tenContestedPathsForSixtySecondsStopStormingTheAuthority() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let contested = paths(10)
        await holdAll(world, contested)
        // The replicated fold shows the agent's hold (the authority's ledger has replicated it).
        let locks = world.makeLocks(port: world.makePort(heldElsewhere: Set(contested)))
        let start = await world.measure { _ = await locks.authorize(Set(contested)) }
        #expect(start.up == 20 && start.ledger == 20)  // the FIRST pass is the old two-round-trip ask

        var upTotal = start.up, appendTotal = start.ledger, contextTotal = start.contexts
        var passes = 1
        for _ in 0..<30 {
            await world.idle(2.0)
            let tick = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
            upTotal += tick.up; appendTotal += tick.ledger; contextTotal += tick.contexts
            if tick.up > 0 { passes += 1 }
        }
        probeLine("A4 10 contested paths 60 s: frames up \(upTotal), appends \(appendTotal), lockContexts \(contextTotal), real passes \(passes)")
        // The backstop (30 s) allows a real pass at 30 s and at 60 s: 3 passes in all.
        #expect(passes <= 3)
        #expect(upTotal <= 3 * 20)
        #expect(appendTotal <= 3 * 20)
        #expect(await locks.status.parked == Set(contested))
    }

    @Test func aStaleFoldDelaysAGrantByAtMostTheBackstopAndNeverCreatesOne() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let path = "src/contested.swift"
        await holdAll(world, [path])
        // The fold is STALE: it keeps showing the agent's hold after the agent released.
        let locks = world.makeLocks(port: world.makePort(heldElsewhere: [path]))
        _ = await world.measure { _ = await locks.authorize([path]) }
        #expect(await locks.status.parked == [path])
        let began = world.link.now

        var grantedAt: Double?
        var released = false
        for _ in 0..<25 {
            await world.idle(2.0)
            if !released, world.link.now - began >= 3 {
                released = true
                _ = await world.measure { await world.engine.releaseAll(SessionID(rawValue: "agent-A")) }
            }
            let held = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
            _ = held
            if await locks.status.held.contains(path) {
                grantedAt = world.link.now - began
                break
            }
        }
        let at = try #require(grantedAt, "a released path must be granted by the first real ask")
        #expect(at >= 3, "never granted while the agent held it")
        #expect(at <= 30 + 2 + 1, "granted within the 30 s backstop (+ one tick): \(at) s")
    }

    @Test func aFoldThatShowsThePathFreeOrUnknownIsAskedAtOnceAndNeverGrantsWhatIsHeld() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.005)
        let path = "a.swift"
        await holdAll(world, [path])
        // The fold knows nothing (an empty set): every retry is a real ask, and the authority's
        // answer, not the fold's, decides: still denied while the agent holds it.
        let locks = world.makeLocks(port: world.makePort(heldElsewhere: []))
        _ = await world.measure { _ = await locks.authorize([path]) }
        await world.idle(2.5)
        let again = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        #expect(again.up == 2, "asked at once, not held back")
        #expect(await locks.status.parked == [path])
        #expect(await locks.status.held.isEmpty)
        // Freed: the very next tick takes it.
        _ = await world.measure { await world.engine.releaseAll(SessionID(rawValue: "agent-A")) }
        await world.idle(2.5)
        _ = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        #expect(await locks.status.held == [path])
    }

    // MARK: - review fixes

    /// F4: teardown runs in a cancelled task; the release still gives EVERYTHING back.
    @Test func aCancelledTeardownReleasesEveryPath() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.01)
        let wanted = Set(paths(40))
        let locks = world.makeLocks()
        _ = await world.measure { _ = await locks.authorize(wanted) }
        #expect(await locks.status.held == wanted)

        let finished = LockWorldFlag()
        let teardown = Task { await locks.releaseAll(); finished.set() }
        teardown.cancel()
        await world.link.run { finished.isSet }
        await world.link.run { world.link.pendingEvents == 0 }
        #expect(finished.isSet)
        let left = await world.engine.rawState().holds.filter { $0.session.rawValue.hasPrefix(world.userPrefix) }
        #expect(left.isEmpty, "\(left.count) of 40 paths were left held on the authority")
    }

    /// F6: a write cancelled mid-window notes as asked only the paths that were really asked and
    /// answered denied; the rest are asked at the very next retry, whatever the fold says.
    @Test func aCancelledWriteDoesNotSuppressThePathsItNeverAsked() async throws {
        let world = try await LockWorld.make(ledgerAppendSeconds: 0.001)
        defer { Task { await world.stop() } }
        world.link.configure(oneWay: 0.02)
        let all = paths(64)
        await holdAll(world, all)
        // The fold shows every path held: a path that WAS asked and denied is held back for 30 s.
        let locks = world.makeLocks(port: world.makePort(heldElsewhere: Set(all)))
        let finished = LockWorldFlag()
        let write = Task { _ = await locks.authorize(Set(all)); finished.set() }
        let counters = world.counters
        await world.link.run { counters.verbs("acquire") >= 4 }
        write.cancel()
        await world.link.run { finished.isSet }
        await world.link.run { world.link.pendingEvents == 0 }
        let asked = counters.verbs("acquire")
        #expect(asked < all.count, "a cancelled caller starts no new ask (asked \(asked))")

        await world.idle(2.5)
        let retry = await world.measure { _ = await locks.tick(fence: 0, fenceApplied: { _ in true }) }
        // The never-asked paths are asked now; the denied ones are held back by the fold check.
        #expect(retry.acquire >= all.count - asked, "never-asked paths asked at once: \(retry.acquire) of \(all.count - asked)")
        #expect(retry.acquire <= all.count - asked + 16, "the denied ones stay suppressed: \(retry.acquire)")
    }

    @Test func theAskLogStaysAsSmallAsTheParkedSet() {
        let log = HydrangeaImplicitAskLog()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        log.recordDenied((0..<500).map { "p\($0)" }, at: start, expiring: 60)
        #expect(log.count == 500, "recent denials are kept (they are the parked set)")
        // A minute and a half later (a path discarded or deleted never asks again): pruned on the next record.
        log.recordDenied(["fresh"], at: start.addingTimeInterval(90), expiring: 60)
        #expect(log.count == 1)
        #expect(log.lastDenied("p3") == nil)
        #expect(log.lastDenied("fresh") != nil)
        // `begin` marks a path while it is asked; a second ask of it is refused; `end` frees it.
        #expect(log.begin(["a", "b"]) == ["a", "b"])
        #expect(log.begin(["b", "c"]) == ["c"])
        log.end("b")
        #expect(log.begin(["b"]) == ["b"])
    }

    /// F7: the fold check is directory-aware and normalised, against a REAL fold value.
    @Test func theFoldCheckSeesDirectoryLocksAndKeepsItsOwnHolds() {
        let other = HydrangeaLockFold.Holder(sessionID: "agent-A", deviceID: "host")
        let mine = HydrangeaLockFold.Holder(
            sessionID: HydrangeaImplicitLockHolder.name(device: "dev", path: "docs/readme.md"),
            deviceID: "dev")
        let fold = HydrangeaLockFold(domains: ["main": .init(held: [
            "src": other, "lib/x.swift": other, "docs/readme.md": mine,
        ])])
        let held = fold.domains["main"]?.held ?? [:]
        let elsewhere = HydrangeaImplicitFoldCheck.heldElsewhere(
            held: held,
            paths: ["src/dir00/file0001.swift", "./src/a.swift", "src", "lib/x.swift", "lib/y.swift",
                    "docs/readme.md", "free.txt", "srcx/a.swift", ""],
            device: "dev")
        #expect(elsewhere == ["src/dir00/file0001.swift", "./src/a.swift", "src", "lib/x.swift"])
        // Nothing held: nothing is held back.
        #expect(HydrangeaImplicitFoldCheck.heldElsewhere(held: [:], paths: ["a"], device: "dev").isEmpty)
    }
}

func probeLine(_ line: String) {
    print("OPT15 \(line)")
    guard let path = ProcessInfo.processInfo.environment["OPT15_OUT"] else { return }
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
    } else {
        FileManager.default.createFile(atPath: path, contents: Data((line + "\n").utf8))
    }
}
