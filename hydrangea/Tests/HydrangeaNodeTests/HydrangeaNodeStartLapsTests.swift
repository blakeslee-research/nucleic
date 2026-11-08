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
/// everything that needs the fold still waits for it, that the committed client is seeded with
/// durable presence before its runtime starts, and that the `nodeStart laps:` line names every
/// await on the critical path.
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

    // MARK: - Presence is seeded before the client's first outbound traffic

    @Test("The durable runner-presence seed is read and applied before the client runtime starts, and nothing is published before it")
    func presenceIsSeededBeforeTheRuntimeStarts() async {
        let seeded = Self.presence("peer-b")
        let port = NodeTestCastMigrationPort(seededPresence: ["peer-b": seeded])
        let gate = await port.holdSnapshot()
        let runtime = NodeTestRuntime(castMigrationPort: port)
        let node = runtime.makeNode(enabled: [.lan])
        let returned = NodeTestCounterSignal()
        let start = Task {
            await node.startDetachingServerCommitFollowUp()
            await returned.record()
        }
        let read = await pollUntil { await port.snapshotReadCount() == 1 }
        try? await Task.sleep(for: .milliseconds(150))
        // The read is parked: the runtime has not started, nothing went out, and the node's
        // scoring state is still empty.
        let parked = runtime.snapshot()
        let publishedWhileParked = await port.published()
        let returnedWhileParked = await returned.value()
        let presenceWhileParked = await node.runnerPresenceByHost
        await gate.release()
        let startReturned = await pollUntil { await returned.value() == 1 }
        await start.value

        #expect(read)
        #expect(parked.clients.allSatisfy { $0.startCalls == 0 })
        #expect(parked.committedClientGenerationIDs.isEmpty)
        #expect(publishedWhileParked.isEmpty)
        #expect(returnedWhileParked == 0)
        #expect(presenceWhileParked.isEmpty)
        #expect(startReturned)
        #expect(runtime.snapshot().clients.first?.startCalls == 1)
        #expect(await node.runnerPresenceByHost["peer-b"] == seeded)
        await node.stop()
    }

    @Test("In source the seed read starts before the first await, is applied before runtime.start(), and nothing orders the client's commit behind the fold")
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
        let read = try #require(body.range(
            of: "let presenceSeed = Task { () -> (presence: [String: RunnerPresence], readMilliseconds: Int) in"))
        let seed = try #require(body.range(of: "seedRunnerPresence(seeded.presence)"))
        let runtimeStart = try #require(body.range(of: "presenceStream = try await runtime.start()"))
        let commit = try #require(body.range(of: "migrationHook.nodeClientDidCommit("))
        #expect(read.lowerBound < firstAwait.lowerBound)
        #expect(firstAwait.lowerBound < seed.lowerBound)
        #expect(seed.upperBound < runtimeStart.lowerBound)
        #expect(runtimeStart.lowerBound < commit.lowerBound)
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
}
