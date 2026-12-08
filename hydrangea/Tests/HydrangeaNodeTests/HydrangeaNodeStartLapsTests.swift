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

    // MARK: - The laps line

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

    // MARK: - The laps line carries the seed's Read and Wait

    // MARK: - Where a late seed's time went (landing stamped off the node actor)

    // MARK: - Schedule / acquire / read / wait / hop (1037: SQL 0 ms, wait 17.5 s)

}
