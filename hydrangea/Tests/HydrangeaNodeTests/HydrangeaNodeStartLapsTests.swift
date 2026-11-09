import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaContinuity
@testable import HydrangeaNode

private final class StartLapsLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func lines(withPrefix prefix: String) -> [String] { all.filter { $0.hasPrefix(prefix) } }
}

/// Polls `predicate` every 5 ms until it holds or `seconds` pass. Nothing here can hang the run:
/// a predicate that never holds returns false, and every test releases what it holds first.
private func pollUntil(
    seconds: Double = 10, _ predicate: () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return false
}

/// The 1033 soak held `node.start()` ~18 s behind main-actor hops that its own work never read:
/// the paired-devices refresh and the app's `nodeServerDidCommit` fold. These pin that the launch
/// start (`startDetachingServerCommitFollowUp`) returns while that fold is still blocked, that
/// everything that needs the fold still waits for it, that the durable presence seed is read
/// beside the start (the runtime starts while it is parked) and merged newer-wins when it lands,
/// and that the `nodeStart laps:` line names every await on the critical path.
@Suite("HydrangeaNode start laps and the detached server commit", .serialized)
struct HydrangeaNodeStartLapsTests {
    fileprivate static func policy(_ log: StartLapsLog) -> HydrangeaServerRecoveryPolicy {
        var policy = HydrangeaServerRecoveryPolicy()
        policy.log = { _, message in log.append(message) }
        return policy
    }

    private static func presence(_ hostID: String) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 4,
            maxConcurrent: 8,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            environmentProfile: nil)
    }

    // MARK: - The detached server commit

    @Test("The launch start returns while the app's server fold is blocked; releasing it folds the lease once and republishes presence once, because the client committed first")
    func detachedStartReturnsWhileTheFoldIsBlocked() async {
        let runtime = NodeTestRuntime()
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        let returned = NodeTestCounterSignal()

        let start = Task {
            await node.startDetachingServerCommitFollowUp()
            await returned.record()
        }
        let startReturned = await pollUntil { await returned.value() == 1 }
        // Read everything while the fold is parked, then release, so a failing expectation
        // can never leave anything held.
        let parked = runtime.snapshot()
        let arrivals = await runtime.serverCommitArrivals.value()
        let republishesWhileParked = await node.serverFoldPresenceRepublishCount
        let foldedWhileParked = await node.serverCommitFoldedGeneration
        // The line waits for the detached seed read (bounded), so it may print just after `start()`.
        _ = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }
        let lapLines = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)
        await runtime.serverCommitGate.release()
        await start.value

        #expect(startReturned)
        #expect(arrivals == 1)
        #expect(parked.committedGenerationIDs.isEmpty)
        #expect(foldedWhileParked == nil)
        #expect(republishesWhileParked == 0)
        // The server is serving and the client is committed: only the app's fold is outstanding.
        #expect(parked.committedClientGenerationIDs == [1])
        #expect(await node.diagnostics.serverSnapshot().state == .running)
        // The laps line went out once, and records the ordering for the soak.
        #expect(lapLines.count == 1)
        #expect(lapLines.first?.contains("clientBeforeFold=1") == true)

        await node.awaitServerCommitFollowUp()
        #expect(runtime.snapshot().committedGenerationIDs == [1])
        #expect(await node.serverCommitFoldedGeneration == 1)
        // Exactly one republication, for the card the client's commit published without the lease.
        #expect(await node.serverFoldPresenceRepublishCount == 1)
        #expect(log.lines(withPrefix: "nodeStart follow-up generation 1:").count == 1)
        await node.stop()
    }

    @Test("awaitServerCommitFollowUp waits for the blocked fold and returns once it lands")
    func awaitingTheFollowUpWaitsForTheFold() async {
        let runtime = NodeTestRuntime()
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        let returned = NodeTestCounterSignal()
        let waited = NodeTestCounterSignal()
        let start = Task {
            await node.startDetachingServerCommitFollowUp()
            await returned.record()
        }
        let startReturned = await pollUntil { await returned.value() == 1 }
        let waiter = Task {
            await node.awaitServerCommitFollowUp()
            await waited.record()
        }
        try? await Task.sleep(for: .milliseconds(150))
        let waitedWhileParked = await waited.value()
        await runtime.serverCommitGate.release()
        let waitReturned = await pollUntil { await waited.value() == 1 }
        await start.value
        await waiter.value

        #expect(startReturned)
        #expect(waitedWhileParked == 0)
        #expect(waitReturned)
        #expect(runtime.snapshot().committedGenerationIDs == [1])
        await node.stop()
    }

    @Test("A plain start() still waits for the fold, so its callers and every existing test see the lease folded when it returns")
    func plainStartWaitsForTheFold() async {
        let runtime = NodeTestRuntime()
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        let returned = NodeTestCounterSignal()
        let start = Task {
            await node.start()
            await returned.record()
        }
        let folded = await pollUntil { await runtime.serverCommitArrivals.value() == 1 }
        try? await Task.sleep(for: .milliseconds(150))
        let returnedWhileParked = await returned.value()
        await runtime.serverCommitGate.release()
        let startReturned = await pollUntil { await returned.value() == 1 }
        await start.value

        #expect(folded)
        #expect(returnedWhileParked == 0)
        #expect(startReturned)
        #expect(runtime.snapshot().committedGenerationIDs == [1])
        await node.stop()
    }

    @Test("stop() drains a blocked fold before the generation is torn down, so no lease is folded after the stop")
    func stopDrainsTheBlockedFold() async {
        let runtime = NodeTestRuntime()
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        let returned = NodeTestCounterSignal()
        let stopped = NodeTestCounterSignal()
        let start = Task {
            await node.startDetachingServerCommitFollowUp()
            await returned.record()
        }
        let startReturned = await pollUntil { await returned.value() == 1 }
        let stop = Task {
            await node.stop()
            await stopped.record()
        }
        try? await Task.sleep(for: .milliseconds(150))
        let stoppedWhileParked = await stopped.value()
        let foldedWhileParked = runtime.snapshot().committedGenerationIDs
        await runtime.serverCommitGate.release()
        let stopReturned = await pollUntil { await stopped.value() == 1 }
        await start.value
        await stop.value

        #expect(startReturned)
        #expect(stoppedWhileParked == 0)
        #expect(foldedWhileParked.isEmpty)
        #expect(stopReturned)
        // The fold in flight landed before the teardown, and nothing folded after it.
        let after = runtime.snapshot()
        #expect(after.committedGenerationIDs == [1])
        #expect(after.hosts.first?.stopCalls == 1)
        #expect(await runtime.serverCommitArrivals.value() == 1)
    }

    // MARK: - The laps line

    @Test("One `nodeStart laps:` line per start names every lap in order, the clientBeforeFold counter and the total")
    func lapsLineNamesEveryLap() async throws {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))

        await node.startDetachingServerCommitFollowUp()
        await node.awaitServerCommitFollowUp()
        // The line waits for the detached seed read (bounded), so it may print just after `start()`.
        _ = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }

        let lines = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        var searchFrom = line.startIndex
        for key in HydrangeaNodeStartLaps.keys + HydrangeaNodeStartLaps.counterKeys {
            let range = try #require(
                line.range(of: " \(key)=", range: searchFrom..<line.endIndex),
                "\(key) missing or out of order in: \(line)")
            searchFrom = range.upperBound
        }
        #expect(line.contains(" total="))
        // Every lap is whole milliseconds; the counter has no unit.
        #expect(
            line.components(separatedBy: " ms").count - 1
                == HydrangeaNodeStartLaps.keys.count + 1)
        // A nil recorder outside a start: the reconcile of a later restart prints nothing more.
        #expect(await node.nodeStartLaps == nil)
        await node.stop()
    }

    @Test("The recorder accumulates a repeated lap, counts, and totals")
    func recorderAccumulates() {
        let laps = HydrangeaNodeStartLaps()
        laps.lap("a")
        laps.lap("b")
        laps.lap("a")
        laps.count("clientBeforeFold")
        let line = laps.line()
        #expect(line.hasPrefix("nodeStart laps: a="))
        #expect(line.components(separatedBy: " a=").count == 2)
        #expect(line.contains(" b="))
        #expect(line.contains(" clientBeforeFold=1 "))
        #expect(line.hasSuffix(" ms"))
    }

    // MARK: - The durable presence seed never gates the dial

    /// A live runner-presence card as the peer client delivers it.
    private static func liveCast(
        _ hostID: String, presence: RunnerPresence, seq: UInt64, deleted: Bool = false
    ) -> WireCast {
        WireCast(
            originHostID: hostID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: seq,
            mode: .state,
            key: hostID,
            typeID: RunnerPresence.typeID,
            payload: presence.encodedCastPayload() ?? Data(),
            deleted: deleted,
            sentAt: Date(timeIntervalSince1970: 1_704_164_700))
    }

    private static func presence(_ hostID: String, active: Int) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: active,
            maxConcurrent: 8,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            environmentProfile: nil)
    }

    @Test("runtime.start() is reached and the client commits while the durable seed read is parked; releasing it merges the seed in")
    func runtimeStartsWhileTheSeedReadIsParked() async {
        let seeded = Self.presence("peer-b")
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": seeded])
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        let returned = NodeTestCounterSignal()
        let start = Task {
            await node.startDetachingServerCommitFollowUp()
            await returned.record()
        }
        let read = await pollUntil { await port.snapshotReadCount() == 1 }
        // The read is parked, yet the start runs to its end: the runtime started, the client
        // committed, and `start()` returned. The node's scoring state is still empty.
        let startReturned = await pollUntil { await returned.value() == 1 }
        let parked = runtime.snapshot()
        let presenceWhileParked = await node.runnerPresenceByHost
        let linePrintedWhileParked = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)
        let seedPending = await node.presenceSeedTask != nil
        await gate.release()
        let landed = await pollUntil { await node.presenceSeedTask == nil }
        await start.value

        #expect(read)
        #expect(startReturned)
        #expect(parked.clients.first?.startCalls == 1)
        #expect(parked.committedClientGenerationIDs == [1])
        #expect(presenceWhileParked.isEmpty)
        #expect(seedPending)
        // The laps line is held for the read (bounded), not printed with a hole in it.
        #expect(linePrintedWhileParked.isEmpty)
        #expect(landed)
        #expect(await node.runnerPresenceByHost["peer-b"] == seeded)
        await node.stop()
    }

    @Test("A card that arrived live before the seed landed is not overwritten by the older seeded card, a live tombstone is not resurrected, and other hosts are seeded")
    func aLiveCardOutranksTheSeed() async {
        let port = NodeTestCastMigrationPort(seededPresence: [
            "peer-live": Self.presence("peer-live", active: 4),
            "peer-gone": Self.presence("peer-gone", active: 2),
            "peer-quiet": Self.presence("peer-quiet", active: 1),
        ])
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let start = Task { await node.startDetachingServerCommitFollowUp() }
        let startReturned = await pollUntil { runtime.snapshot().committedClientGenerationIDs == [1] }
        _ = await pollUntil { await port.snapshotReadCount() == 1 }

        let live = Self.presence("peer-live", active: 1)
        let changedLive = await node.ingestRunnerPresence(
            .live([Self.liveCast("peer-live", presence: live, seq: 9)]))
        // A live tombstone for a host the node never held: nothing to remove, but the host is
        // live-touched, so the older seeded card must not bring it back.
        let changedGone = await node.ingestRunnerPresence(
            .live([Self.liveCast("peer-gone", presence: Self.presence("peer-gone"), seq: 3, deleted: true)]))
        await gate.release()
        let landed = await pollUntil { await node.presenceSeedTask == nil }
        await start.value

        #expect(startReturned)
        #expect(changedLive)
        #expect(!changedGone)
        #expect(landed)
        let cards = await node.runnerPresenceByHost
        #expect(cards["peer-live"] == live)
        #expect(cards["peer-live"]?.activeSessionCount == 1)
        #expect(cards["peer-gone"] == nil)
        #expect(cards["peer-quiet"]?.activeSessionCount == 1)
        await node.stop()
    }

    @Test("Seeding is idempotent and never removes: the same snapshot twice changes nothing, and a host absent from it keeps its card")
    func seedingIsIdempotentAndMergeOnly() async {
        let node = NodeTestRuntime().makeNode(enabled: [])
        let a = Self.presence("a", active: 1)
        await node.seedRunnerPresence(["a": a, "b": Self.presence("b", active: 2)])
        await node.seedRunnerPresence(["a": a, "b": Self.presence("b", active: 2)])
        await node.seedRunnerPresence(["a": a])
        let cards = await node.runnerPresenceByHost
        #expect(cards.keys.sorted() == ["a", "b"])
        #expect(cards["a"] == a)
    }

    @Test("The first outbound publish waits for a pending seed, bounded: it holds while the seed is parked, publishes at the bound, and republishes once when the seed lands")
    func firstPublishWaitsAtMostTheBound() async {
        let bound = HydrangeaNode.presenceSeedPublishBound
        let clock = NodeTestClockProbe()
        let seeded = Self.presence("peer-b")
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": seeded])
        let gate = await port.holdSnapshot()
        let delegate = FakeDispatchDelegate(card: Self.presence("self-device"))
        let runtime = NodeTestRuntime(
            timeoutClock: clock, probedSleepDurations: [bound],
            castMigrationPort: port, dispatchDelegate: delegate)
        // The follow-up's own presence publication (and its debounce sleep) stays out of the way.
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        runtime.ownerDeviceIDProvider.install("self-device")
        let start = Task { await node.startDetachingServerCommitFollowUp() }
        _ = await pollUntil { runtime.snapshot().committedClientGenerationIDs == [1] }
        _ = await pollUntil { await port.snapshotReadCount() == 1 }

        let done = NodeTestCounterSignal()
        let publish = Task {
            await node.publishPresenceNow()
            await done.record()
        }
        await clock.waitUntilSleeping(duration: bound)
        try? await Task.sleep(for: .milliseconds(50))
        // Parked on the seed: nothing has gone out, and the publish has not returned.
        let publishedWhileWaiting = await port.published()
        let doneWhileWaiting = await done.value()
        // The bound elapses with the seed still pending: the node publishes what it has.
        await clock.releaseOne(duration: bound)
        await done.waitUntilCount()
        let publishedAtBound = await port.published()
        let flagged = await node.presencePublishedBeforeSeed
        // The card changes before the seed lands, so the repeat is observable (an unchanged
        // card is deduplicated by `samePresenceContent`).
        await delegate.setCard(Self.presence("self-device", active: 7))
        await gate.release()
        let landed = await pollUntil { await node.presenceSeedTask == nil }
        let republished = await pollUntil { await port.published().count == 2 }
        await publish.value
        await start.value

        #expect(publishedWhileWaiting.isEmpty)
        #expect(doneWhileWaiting == 0)
        #expect(publishedAtBound.count == 1)
        #expect(flagged)
        #expect(landed)
        #expect(republished)
        #expect(await node.presencePublishedBeforeSeed == false)
        #expect(await port.published().last?.activeSessionCount == 7)
        // The seed it waited for is in the node's scoring state.
        #expect(await node.runnerPresenceByHost["peer-b"] == seeded)
        await runtime.serverCommitGate.release()
        await node.stop()
    }

    @Test("A publish that finds the seed landing inside the bound goes out once, after the seed, with no repeat")
    func firstPublishCarriesTheSeedWhenItLandsInTime() async {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(
            castMigrationPort: port,
            dispatchDelegate: FakeDispatchDelegate(card: Self.presence("self-device")))
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        runtime.ownerDeviceIDProvider.install("self-device")
        let start = Task { await node.startDetachingServerCommitFollowUp() }
        _ = await pollUntil { runtime.snapshot().committedClientGenerationIDs == [1] }
        _ = await pollUntil { await port.snapshotReadCount() == 1 }

        let done = NodeTestCounterSignal()
        let publish = Task {
            await node.publishPresenceNow()
            await done.record()
        }
        try? await Task.sleep(for: .milliseconds(100))
        let publishedWhileWaiting = await port.published()
        await gate.release()
        await done.waitUntilCount()
        let seedAlreadyInState = await node.runnerPresenceByHost["peer-b"] != nil
        await publish.value
        await start.value

        #expect(publishedWhileWaiting.isEmpty)
        #expect(seedAlreadyInState)
        #expect(await port.published().count == 1)
        #expect(await node.presencePublishedBeforeSeed == false)
        await runtime.serverCommitGate.release()
        await node.stop()
    }

    // MARK: - The laps line carries the seed's Read and Wait

    @Test("The laps line is held for the detached read and then names client.presenceSeedRead (the store's SQL) and client.presenceSeedWait (the rest), with client.presenceSeed near 0 and a total that excludes the parked read")
    func lapsLineSplitsTheReadFromTheWait() async throws {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        await port.reportSQLMilliseconds(7)
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        await node.startDetachingServerCommitFollowUp()
        let heldWhileParked = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)
        try? await Task.sleep(for: .milliseconds(1_000))
        await gate.release()
        let printed = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }
        let lines = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)

        #expect(heldWhileParked.isEmpty)
        #expect(printed)
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        func figure(_ key: String) throws -> Int {
            let range = try #require(line.range(of: " \(key)="), "\(key) missing in: \(line)")
            let digits = line[range.upperBound...].prefix(while: \.isNumber)
            return try #require(Int(digits), "\(key) has no figure in: \(line)")
        }
        #expect(try figure("client.presenceSeedRead") == 7)
        // The read was parked 1 s: all of it beyond the 7 ms of SQL is wait.
        let wait = try figure("client.presenceSeedWait")
        #expect(wait >= 900)
        // The seed no longer sits on the critical path, and the frozen total is the start's.
        #expect(try figure("client.presenceSeed") < wait)
        #expect(try figure("total") < wait)
        #expect(!line.contains("presenceSeed=pending"))
        await node.stop()
    }

    @Test("A seed that never lands inside the fallback prints the line marked presenceSeed=pending, without the Read and Wait keys")
    func lapsLineFallsBackWhenTheSeedIsHung() async throws {
        let fallback = HydrangeaNode.presenceSeedLapsFallback
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(
            timeoutClock: clock, probedSleepDurations: [fallback], castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        await node.startDetachingServerCommitFollowUp()
        await clock.waitUntilSleeping(duration: fallback)
        let heldBeforeFallback = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)
        // Other node timers loop on the same probed 5 s (the lock-handover watcher, say), and
        // `releaseOne` takes the probe's first sleeper in dictionary order, which can be the
        // re-sleeping loop every time: wake every probed sleeper until the fallback's has fired.
        let printed = await pollUntil {
            if !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty { return true }
            await clock.releaseAll()
            return false
        }
        let probe = await clock.snapshot()
        let line = try #require(
            log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).first,
            "no laps line; clock \(probe); log: \(log.all)")
        await gate.release()
        _ = await pollUntil { await node.presenceSeedTask == nil }
        try? await Task.sleep(for: .milliseconds(50))

        #expect(heldBeforeFallback.isEmpty)
        #expect(printed)
        #expect(line.contains(" presenceSeed=pending "))
        #expect(!line.contains("client.presenceSeedRead="))
        #expect(!line.contains("client.presenceSeedWait="))
        // The late landing does not print a second line.
        #expect(log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).count == 1)
        await node.stop()
    }

    @Test("The recorder places a late Read and Wait where `keys` has them, whatever order they were recorded in")
    func recorderOrdersTheSeedEntries() {
        let late = HydrangeaNodeStartLaps()
        late.lap("client.handlers")
        late.lap("client.presenceSeed")
        late.lap("client.observer")
        late.record("client.presenceSeedRead", milliseconds: 3)
        late.record("client.presenceSeedWait", milliseconds: 4)
        let early = HydrangeaNodeStartLaps()
        early.lap("client.handlers")
        early.record("client.presenceSeedRead", milliseconds: 3)
        early.record("client.presenceSeedWait", milliseconds: 4)
        early.lap("client.presenceSeed")
        early.lap("client.observer")
        for laps in [late, early] {
            let line = laps.line()
            let names = ["client.handlers", "client.presenceSeed", "client.presenceSeedRead",
                         "client.presenceSeedWait", "client.observer"]
            let positions = names.compactMap { line.range(of: " \($0)=")?.lowerBound }
            #expect(positions.count == names.count, "\(line)")
            #expect(positions == positions.sorted(), "\(line)")
        }
    }

    @Test("In source the seed read is kicked synchronously on the port's reader queue before the first await, its delivery callback only yields to a one-shot stream, the node hop is a detached task awaiting that stream, and the client start never waits for it or applies it inline")
    func clientLifecycleSourceOrder() throws {
        let source = try String(
            contentsOf: Self.nodeSourceRoot.appendingPathComponent(
                "Client/HydrangeaClientLifecycle.swift"),
            encoding: .utf8)
        let opening = try #require(source.range(of: "    func startCommittedClient(\n"))
        let closing = try #require(source.range(
            of: "    private func installClientHandlers(",
            range: opening.upperBound..<source.endIndex))
        let body = String(source[opening.upperBound..<closing.lowerBound])

        let firstAwait = try #require(body.range(
            of: "await server.transports.startRendezvousPublisher"))
        // The kick: a synchronous call on the port, before the node-hop task and before any await.
        let kick = try #require(body.range(of: "castPort.runnerPresenceSnapshotOnReaderQueue {"))
        let yield = try #require(body.range(of: "seedDelivery.yield(read)"))
        let hopTask = try #require(body.range(
            of: "presenceSeedTask = Task.detached(priority: .userInitiated)"))
        let awaitsStream = try #require(body.range(of: "await reads.next()"))
        let apply = try #require(body.range(of: "self.applyPresenceSeed(read.presence"))
        let runtimeStart = try #require(body.range(of: "presenceStream = try await runtime.start()"))
        let commit = try #require(body.range(of: "migrationHook.nodeClientDidCommit("))
        #expect(kick.lowerBound < firstAwait.lowerBound)
        #expect(yield.lowerBound > kick.lowerBound && yield.lowerBound < hopTask.lowerBound)
        #expect(hopTask.lowerBound < firstAwait.lowerBound)
        #expect(awaitsStream.lowerBound > hopTask.lowerBound && awaitsStream.lowerBound < firstAwait.lowerBound)
        #expect(apply.lowerBound > awaitsStream.lowerBound && apply.lowerBound < firstAwait.lowerBound)
        // The read itself is never awaited from the start's own context, nor started from a task.
        #expect(!body.contains("castPort.runnerPresenceSnapshotTimed()"))
        #expect(!body.contains("await castPort"))
        // Between the kick and the hop task nothing awaits (the kick returns at once).
        #expect(!body[kick.lowerBound..<hopTask.lowerBound].contains("await "))
        #expect(runtimeStart.lowerBound < commit.lowerBound)
        // Nothing in the start awaits the seed or applies it inline.
        #expect(!body.contains("presenceSeedTask?.value"))
        #expect(!body.contains("await presenceSeed"))
        #expect(!body.contains("seedRunnerPresence(seeded"))
        // The committed client is not ordered behind the fold: `start()`'s critical path stays
        // clear of the main actor. The follow-up republishes presence instead.
        #expect(!body.contains("serverCommitFollowUp"))
        #expect(body.contains("clientCommittedBeforeFoldGeneration = generationID"))
    }

    private static var nodeSourceRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HydrangeaNode")
    }

    // MARK: - Where a late seed's time went (landing stamped off the node actor)

    @Test("A seed that lands in time adds client.presenceSeedHop to the laps line, right after client.presenceSeedWait, and prints no late line")
    func lapsLineCarriesTheHopWhenTheSeedLandsInTime() async throws {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        await port.reportSQLMilliseconds(5)
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        await node.startDetachingServerCommitFollowUp()
        await gate.release()
        let printed = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }
        try? await Task.sleep(for: .milliseconds(50))
        let lines = log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix)

        #expect(printed)
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        let wait = try #require(line.range(of: " client.presenceSeedWait="), "wait missing in: \(line)")
        let hop = try #require(line.range(of: " client.presenceSeedHop="), "hop missing in: \(line)")
        let observer = try #require(line.range(of: " client.observer="), "observer missing in: \(line)")
        #expect(wait.upperBound <= hop.lowerBound)
        #expect(hop.upperBound <= observer.lowerBound)
        let digits = line[hop.upperBound...].prefix(while: \.isNumber)
        #expect(Int(digits) != nil, "hop has no figure in: \(line)")
        #expect(!line.contains("presenceSeed=pending"))
        // Landing in time: the one laps line is the whole report.
        #expect(log.lines(withPrefix: HydrangeaNodeStartLaps.lateLinePrefix).isEmpty)
        await node.stop()
    }

    @Test("A seed that lands after the fallback line prints one late line with read, wait, hop and after, and no second laps line")
    func lateLandingLineFiresOnceAfterTheFallback() async throws {
        let fallback = HydrangeaNode.presenceSeedLapsFallback
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        await port.reportSQLMilliseconds(3)
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(
            timeoutClock: clock, probedSleepDurations: [fallback], castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        await node.startDetachingServerCommitFollowUp()
        await clock.waitUntilSleeping(duration: fallback)
        // Wake every probed sleeper until the fallback's own has fired and printed the line.
        let fallbackPrinted = await pollUntil {
            if !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty { return true }
            await clock.releaseAll()
            return false
        }
        let lateBeforeLanding = log.lines(withPrefix: HydrangeaNodeStartLaps.lateLinePrefix)
        await gate.release()
        let late = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.lateLinePrefix).isEmpty }
        _ = await pollUntil { await node.presenceSeedTask == nil }
        try? await Task.sleep(for: .milliseconds(50))
        let lateLines = log.lines(withPrefix: HydrangeaNodeStartLaps.lateLinePrefix)

        #expect(fallbackPrinted)
        #expect(lateBeforeLanding.isEmpty)
        #expect(late)
        #expect(lateLines.count == 1)
        let line = try #require(lateLines.first)
        var searchFrom = line.startIndex
        for key in ["read", "wait", "hop", "after"] {
            let range = try #require(
                line.range(of: " \(key)=", range: searchFrom..<line.endIndex),
                "\(key) missing or out of order in: \(line)")
            let digits = line[range.upperBound...].prefix(while: \.isNumber)
            #expect(Int(digits) != nil, "\(key) has no figure in: \(line)")
            searchFrom = range.upperBound
        }
        #expect(line.hasSuffix(" ms"))
        #expect(line.contains(" read=3 ms "))
        // The laps line stayed the one printed at the fallback.
        #expect(log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).count == 1)
        await node.stop()
    }

    @Test("The recorder prints the late line once, only after the fallback printed, with the landing stamped before the hop")
    func recorderLateLineIsOnceAndOnlyAfterTheFallback() {
        func run(fallbackFirst: Bool) -> (laps: [String], late: [String]) {
            let recorder = HydrangeaNodeStartLaps()
            let printed = NSLock()
            nonisolated(unsafe) var lapsLines: [String] = []
            nonisolated(unsafe) var lateLines: [String] = []
            let sink: @Sendable (String) -> Void = { text in
                printed.lock()
                defer { printed.unlock() }
                if text.hasPrefix(HydrangeaNodeStartLaps.lateLinePrefix) {
                    lateLines.append(text)
                } else {
                    lapsLines.append(text)
                }
            }
            recorder.expectPresenceSeed()
            recorder.lap("client.presenceSeed")
            _ = recorder.emitWhenSeedLands(sink)
            if fallbackFirst { recorder.emitFallback() }
            recorder.presenceSeedReturned(readMilliseconds: 4, waitMilliseconds: 6)
            recorder.presenceSeedEnteredNode()
            recorder.presenceSeedLanded()
            recorder.presenceSeedLanded()
            printed.lock()
            defer { printed.unlock() }
            return (lapsLines, lateLines)
        }

        let afterFallback = run(fallbackFirst: true)
        #expect(afterFallback.laps.count == 1)
        #expect(afterFallback.laps.first?.contains(" presenceSeed=pending ") == true)
        #expect(afterFallback.late.count == 1)
        // A recorder fed no schedule/acquire stamps (a port that cannot tell) prints them n/a.
        #expect(afterFallback.late.first?.hasPrefix(
            "presence seed landed: schedule=n/a acquire=n/a read=4 ms wait=6 ms hop=") == true)
        #expect(afterFallback.late.first?.contains(" after=") == true)

        // In time: the held laps line carries the hop and there is no late line.
        let inTime = run(fallbackFirst: false)
        #expect(inTime.late.isEmpty)
        #expect(inTime.laps.count == 1)
        #expect(inTime.laps.first?.contains(" client.presenceSeedHop=") == true)
        #expect(inTime.laps.first?.contains("presenceSeed=pending") == false)
    }

    @Test("publishPresenceNow(waitingForSeed: false) publishes at once while the seed is parked: no bound sleep, no parked waiter, and the seed's landing republishes once")
    func publishNotWaitingForTheSeedReturnsWhileItIsParked() async {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        let gate = await port.holdSnapshot()
        let delegate = FakeDispatchDelegate(card: Self.presence("self-device"))
        let runtime = NodeTestRuntime(castMigrationPort: port, dispatchDelegate: delegate)
        runtime.holdServerCommitFold()
        let node = runtime.makeNode(enabled: [.lan])
        runtime.ownerDeviceIDProvider.install("self-device")
        let start = Task { await node.startDetachingServerCommitFollowUp() }
        _ = await pollUntil { runtime.snapshot().committedClientGenerationIDs == [1] }
        _ = await pollUntil { await port.snapshotReadCount() == 1 }

        let done = NodeTestCounterSignal()
        let publish = Task {
            await node.publishPresenceNow(waitingForSeed: false)
            await done.record()
        }
        // Well inside the 2 s bound the waiting variant spends on the same parked seed.
        let returned = await pollUntil(seconds: 1) { await done.value() == 1 }
        let publishedWhileParked = await port.published()
        let waiters = await node.presenceSeedWaiters.count
        let seedStillPending = await node.presenceSeedTask != nil
        let flagged = await node.presencePublishedBeforeSeed
        // The card changes before the seed lands so the repeat is observable.
        await delegate.setCard(Self.presence("self-device", active: 7))
        await gate.release()
        let landed = await pollUntil { await node.presenceSeedTask == nil }
        let republished = await pollUntil { await port.published().count == 2 }
        await publish.value
        await start.value

        #expect(returned)
        #expect(publishedWhileParked.count == 1)
        #expect(waiters == 0)
        #expect(seedStillPending)
        #expect(flagged)
        #expect(landed)
        #expect(republished)
        #expect(await node.presencePublishedBeforeSeed == false)
        #expect(await port.published().last?.activeSessionCount == 7)
        await runtime.serverCommitGate.release()
        await node.stop()
    }

    // MARK: - Schedule / acquire / read / wait / hop (1037: SQL 0 ms, wait 17.5 s)

    @Test("A read parked inside the store shows a near-zero client.presenceSeedSchedule (the synchronous kick) and a small client.presenceSeedAcquire while client.presenceSeedWait carries the park, in keys order")
    func scheduleStaysNearZeroWhileTheStoreIsParked() async throws {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        await port.reportSQLMilliseconds(7)
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let log = StartLapsLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
        await node.startDetachingServerCommitFollowUp()
        try? await Task.sleep(for: .milliseconds(600))
        await gate.release()
        let printed = await pollUntil { !log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }
        let line = try #require(log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).first)

        func figure(_ key: String) throws -> Int {
            let range = try #require(line.range(of: " \(key)="), "\(key) missing in: \(line)")
            let digits = line[range.upperBound...].prefix(while: \.isNumber)
            return try #require(Int(digits), "\(key) has no figure in: \(line)")
        }
        #expect(printed)
        // The spawn to the kick returning (synchronous), and the kick to the read starting (this
        // port's default stamps the detached task body): neither is the park.
        #expect(try figure("client.presenceSeedSchedule") < 300)
        #expect(try figure("client.presenceSeedAcquire") < 300)
        #expect(try figure("client.presenceSeedWait") >= 500)
        #expect(try figure("client.presenceSeedRead") == 7)
        let names = ["client.presenceSeed", "client.presenceSeedSchedule",
                     "client.presenceSeedAcquire", "client.presenceSeedRead",
                     "client.presenceSeedWait", "client.presenceSeedHop"]
        let positions = names.compactMap { line.range(of: " \($0)=")?.lowerBound }
        #expect(positions.count == names.count, "\(line)")
        #expect(positions == positions.sorted(), "\(line)")
        await node.stop()
    }

    @Test("The port protocol's default reader-queue read returns at once, delivers exactly once with the timed read's presence and ordered stamps, and keeps a port-reported SQL time")
    func defaultReaderQueueReadFallsBackToTheDetachedTimedRead() async throws {
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": Self.presence("peer-b")])
        await port.reportSQLMilliseconds(9)
        let gate = await port.holdSnapshot()
        let deliveries = NodeTestCounterSignal()
        let box = StartLapsLog()
        let beforeKick = ContinuousClock.now
        // The call itself is synchronous: it returns while the read is still parked.
        port.runnerPresenceSnapshotOnReaderQueue { read in
            box.append("\(read.presence.keys.sorted()) sql=\(read.sqlMilliseconds ?? -1)"
                + " stamped=\(read.enteredAt != nil && read.deliveredAt != nil)"
                + " ordered=\(read.enteredAt.map { $0 >= beforeKick } ?? false)"
                + " ends=\(read.enteredAt.flatMap { entered in read.deliveredAt.map { entered <= $0 } } ?? false)")
            Task { await deliveries.record() }
        }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(box.all.isEmpty)
        await gate.release()
        await deliveries.waitUntilCount()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await deliveries.value() == 1)
        #expect(box.all == ["[\"peer-b\"] sql=9 stamped=true ordered=true ends=true"])
    }

    @Test("The recorder places Schedule and Acquire between client.presenceSeed and Read whatever order they land in, and the late line names schedule, acquire, read, wait, hop and after with wait still the total")
    func recorderSplitsTheWaitIntoScheduleAndAcquire() {
        let recorder = HydrangeaNodeStartLaps()
        let printed = NSLock()
        nonisolated(unsafe) var lateLines: [String] = []
        let sink: @Sendable (String) -> Void = { text in
            printed.lock()
            defer { printed.unlock() }
            if text.hasPrefix(HydrangeaNodeStartLaps.lateLinePrefix) { lateLines.append(text) }
        }
        recorder.lap("client.handlers")
        recorder.expectPresenceSeed()
        // The read lands before the seed lap and the later laps: its entries move to the anchor.
        let deliveredEarlier = ContinuousClock.now - .milliseconds(5)
        recorder.presenceSeedReturned(
            readMilliseconds: 3, waitMilliseconds: 40,
            scheduleMilliseconds: 11, acquireMilliseconds: 22, returnedAt: deliveredEarlier)
        recorder.lap("client.presenceSeed")
        recorder.lap("client.observer")
        let line = recorder.line()
        let names = ["client.handlers", "client.presenceSeed", "client.presenceSeedSchedule",
                     "client.presenceSeedAcquire", "client.presenceSeedRead",
                     "client.presenceSeedWait", "client.observer"]
        let positions = names.compactMap { line.range(of: " \($0)=")?.lowerBound }
        #expect(positions.count == names.count, "\(line)")
        #expect(positions == positions.sorted(), "\(line)")
        #expect(line.contains(" client.presenceSeedSchedule=11 ms "))
        #expect(line.contains(" client.presenceSeedAcquire=22 ms "))

        // The late line (the fallback printed first): schedule+acquire are parts of wait.
        let late = HydrangeaNodeStartLaps()
        late.expectPresenceSeed()
        late.lap("client.presenceSeed")
        _ = late.emitWhenSeedLands(sink)
        late.emitFallback()
        late.presenceSeedReturned(
            readMilliseconds: 3, waitMilliseconds: 40,
            scheduleMilliseconds: 11, acquireMilliseconds: 22, returnedAt: deliveredEarlier)
        late.presenceSeedEnteredNode()
        late.presenceSeedLanded()
        printed.lock()
        defer { printed.unlock() }
        #expect(lateLines.count == 1)
        let text = lateLines.first ?? ""
        #expect(text.hasPrefix(
            "presence seed landed: schedule=11 ms acquire=22 ms read=3 ms wait=40 ms hop="))
        #expect(text.contains(" after="))
        // The hop runs from the store's delivery stamp (5 ms in the past), not from "now".
        let hop = text.range(of: " hop=").map { text[$0.upperBound...].prefix(while: \.isNumber) }
        #expect((hop.flatMap { Int($0) } ?? -1) >= 5, "\(text)")
    }
}
