import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

/// The stale runner card after a link drop: on a mesh with mirrors, a catch-up reset answering a
/// re-subscribe could replace a newer card with an older one, so dispatches were ranked on a card
/// the host had already superseded. A catch-up reset must never put back anything older than the
/// highest-sequence card or tombstone the node has seen for a host (live, or a row of any
/// catch-up batch, over any link); the cursor never falls except when the origin is forgotten;
/// a host a reset lacks is removed only by the origin's own complete reset, and stays removed;
/// the durable seed must not overwrite a card received in this process; overlapping
/// publications must end on the newest card; a stopped node writes no card, and `stop()` waits
/// (bounded) for one in flight; and a parked dispatch must be retried when its host's card
/// turns ready.
///
/// `clientCastCursors` (what PeerClient calls before every castSubscribe) plays no part in the
/// rule; the tests that call it only spell out where the subscribes happen in a sequence.
@Suite("Runner presence reset, seed, publication and parked-dispatch regressions")
struct PresenceResetRegressionTests {
    // MARK: - Reset

    @Test("A catch-up reset older than a live card does not replace it")
    func resetSnapshotOlderThanALiveCardNeverRegressesIt() async {
        let (node, runtime) = await Self.connectedNode()
        let good = Self.card("peer-b", ready: true)
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 5)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.dispatchCandidates().map(\.presence) == [good])
        // The cursor keeps the live sequence, never the snapshot's lower tip.
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)

        // The same cast again in a later reset changes nothing.
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 5)], tip: 5),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    @Test("A catch-up reset older than a live tombstone does not bring the host back")
    func resetSnapshotOlderThanALiveTombstoneNeverResurrectsTheHost() async {
        let (node, runtime) = await Self.connectedNode()
        let stale = Self.card("peer-b", ready: false)

        await Self.emit(.live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 3)]), runtime)
        await Self.emit(.live([Self.cast(nil, host: "peer-b", seq: 5)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(stale, host: "peer-b", seq: 4)], tip: 4),
            runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.dispatchCandidates().isEmpty)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 5)
        await node.stop()
    }

    // MARK: - Removal for lack of a row

    /// The origin's own complete reset lacks a host: it is removed, and its record becomes a
    /// tombstone at the tip, so a mirror's older row (reset or live) never brings it back; only a
    /// cast above the tip does. App twin: `theOriginsOwnCompleteResetRemovesAKeyForGood`.
    @Test("The origin's own complete reset removes a host it lacks, and a mirror's older row does not bring it back")
    func theOriginsOwnCompleteResetRemovesAHostForGood() async {
        let (node, runtime) = await Self.connectedNode()
        let relayed = Self.card("peer-x", active: 4)
        let good = Self.card("peer-b", ready: true)
        let back = Self.card("peer-x", active: 7)

        await Self.emit(.live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime)
        await Self.emit(.live([Self.cast(good, host: "peer-b", seq: 3)]), runtime)
        await Self.emit(
            Self.reset(origin: "peer-b", [Self.cast(good, host: "peer-b", seq: 3)], tip: 4),
            runtime, from: "peer-b")
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.deleted == true)
        #expect(await node.presenceHighestCastByHost["peer-x"]?.castSeq == 4)
        #expect(await node.runnerPresenceByHost["peer-b"] == good)

        // A mirror behind the origin still has peer-x's old row: in its reset, and live.
        await Self.emit(
            Self.reset(origin: "peer-b", [
                Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2),
                Self.cast(good, host: "peer-b", seq: 3),
            ], tip: 3),
            runtime, from: "peer-y")
        await Self.emit(
            .live([Self.cast(relayed, host: "peer-x", origin: "peer-b", seq: 2)]), runtime,
            from: "peer-y")
        #expect(await node.runnerPresenceByHost["peer-x"] == nil)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == 4)

        // Only a cast above the tip brings it back.
        await Self.emit(.live([Self.cast(back, host: "peer-x", origin: "peer-b", seq: 5)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-x"] == back)
        await node.stop()
    }

    // MARK: - Forget

    /// Revoke forgets the device's presence first, then awaits the tombstone, the paired list and
    /// the reconcile that closes its link; a live card and an answer from it that land during
    /// those awaits put the card and cursor back, so it forgets again at the end.
    @Test("A batch from a device that lands during its revoke leaves no card, record or cursor")
    func aBatchInFlightDuringARevokeLeavesNothingBehind() async {
        let runtime = NodeTestRuntime(
            suspension: .leaveMeshTombstone,
            durabilityRuntimeFactory: .nodeTestInert,
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate())
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await Self.waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        await runtime.store(generation: 1).upsert(nodeTestDevice(id: "peer-b"))
        await Self.emit(.live([Self.cast(Self.card("peer-b"), host: "peer-b", seq: 3)]), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] != nil)

        let revoke = Task { await node.revokePairedDevice(id: "peer-b") }
        // The revoke is parked in its durable tombstone, after its first forget. Bounded: a
        // revoke that returned false before its tombstone never reaches the gate.
        let gateReached = NodeTestCounterSignal()
        Task {
            await runtime.gate.waitUntilReached()
            await gateReached.record()
        }
        let parked = await Self.waitUntil("the revoke reached its durable tombstone") {
            await gateReached.value() > 0
        }
        guard parked else {
            await runtime.gate.release()
            _ = await revoke.value
            await node.stop()
            return
        }
        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        await Self.emit(
            .live([Self.cast(Self.card("peer-b", active: 2), host: "peer-b", seq: 4)]), runtime)
        await Self.emit(Self.batch(origin: "peer-b", tip: 6), runtime)
        #expect(await node.runnerPresenceByHost["peer-b"] != nil)
        await runtime.gate.release()
        #expect(await revoke.value)

        #expect(await node.runnerPresenceByHost["peer-b"] == nil)
        #expect(await node.presenceHighestCastByHost["peer-b"] == nil)
        #expect(await node.runnerPresenceCursorByOrigin["peer-b"] == nil)
        await node.stop()
    }

    // MARK: - Seed

    // MARK: - Single-flight publication

    // MARK: - No publication after stop()

    // MARK: - Parked dispatches

    // MARK: - Helpers

    private static let projectID = ProjectID(rawValue: "project-local")
    private static let targetProjectID = ProjectID(rawValue: "project-peer")
    private static let sentAt = Date(timeIntervalSince1970: 1_704_164_645)

    /// The one wait in this suite: polls `condition` until it holds, bounded by `timeout`, and
    /// records a failure naming what was awaited instead of hanging the suite. Returns whether
    /// the condition held.
    @discardableResult
    private static func waitUntil(
        _ what: String,
        timeout: Duration = .seconds(5),
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        if await condition() { return true }
        Issue.record("timed out after \(timeout) waiting until \(what)", sourceLocation: sourceLocation)
        return false
    }

    private static func descriptor(id: ProjectID = projectID) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: id,
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main")
    }

    /// `ready: false` is a card the scorer passes over (not accepting mesh dispatch).
    private static func card(_ hostID: String, ready: Bool = true, active: Int = 0) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: ready,
            activeSessionCount: active,
            maxConcurrent: nil,
            backends: [],
            projects: [descriptor(id: targetProjectID)],
            canCreateProjects: true,
            updatedAt: sentAt)
    }

    /// A card, or a tombstone when `presence` is nil.
    private static func cast(
        _ presence: RunnerPresence?, host: String, origin: String? = nil, seq: UInt64
    ) -> WireCast {
        WireCast(
            originHostID: origin ?? host,
            channel: MeshCastChannel.runnerPresence,
            castSeq: seq,
            mode: .state,
            key: host,
            typeID: RunnerPresence.typeID,
            payload: presence?.encodedCastPayload() ?? Data(),
            deleted: presence == nil,
            sentAt: sentAt)
    }

    /// A reset; `complete: false` is the first chunk of a chunked answer.
    private static func reset(
        origin: String, _ casts: [WireCast], tip: UInt64, complete: Bool = true
    ) -> PeerClient.PeerCastEvent {
        .catchUp(CastCatchUp(
            originHostID: origin,
            channel: MeshCastChannel.runnerPresence,
            mode: .state,
            batchIndex: 0,
            casts: casts,
            complete: complete,
            tipSeq: tip,
            reset: true))
    }

    private static func policy(_ log: PresenceStopLog) -> HydrangeaServerRecoveryPolicy {
        var policy = HydrangeaServerRecoveryPolicy()
        policy.log = { _, message in log.append(message) }
        return policy
    }

    /// A non-reset (incremental) batch; with no casts, the empty answer a holder sends when the
    /// subscriber's cursor covers its tip.
    private static func batch(
        origin: String, tip: UInt64, _ casts: [WireCast] = []
    ) -> PeerClient.PeerCastEvent {
        .catchUp(CastCatchUp(
            originHostID: origin,
            channel: MeshCastChannel.runnerPresence,
            mode: .state,
            batchIndex: 0,
            casts: casts,
            complete: true,
            tipSeq: tip,
            reset: false))
    }

    private static func emit(
        _ event: PeerClient.PeerCastEvent, _ runtime: NodeTestRuntime, from link: String = "peer-b"
    ) async {
        await runtime.client(generation: 1).emitCast(event, from: link)
    }

    private static func record() -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: "parked",
            projectID: projectID,
            message: "run the suite",
            model: nil,
            effort: nil,
            auto: nil,
            createdAt: sentAt)
    }

    /// A started node whose generation-1 client sees `peer-b` connected. With `clock`, the start
    /// budget sleeps on the probe, so a placed start waits for the test's acknowledgement.
    private static func connectedNode(
        port: NodeTestCastMigrationPort = NodeTestCastMigrationPort(),
        delegate: FakeDispatchDelegate = FakeDispatchDelegate(),
        clock: NodeTestClockProbe? = nil
    ) async -> (HydrangeaNode, NodeTestRuntime) {
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: clock == nil
                ? nil : [.seconds(HydrangeaNode.startBudgetSeconds)],
            castMigrationPort: port,
            dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-b",
                label: "Peer B",
                connected: true,
                canReceiveSessionTransfer: true,
                canAcknowledgeDispatch: true),
        ])
        await waitUntil("the node saw peer-b connected") {
            await node.diagnostics.clientSnapshot().peerCount == 1
        }
        return (node, runtime)
    }

}

/// The node's recovery-policy log lines, for the one `stop()` writes when its wait times out.
private final class PresenceStopLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func lines(containing text: String) -> [String] {
        lock.withLock { lines.filter { $0.contains(text) } }
    }
}

