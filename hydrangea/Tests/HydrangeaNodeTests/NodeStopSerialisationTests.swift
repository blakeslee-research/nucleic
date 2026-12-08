import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

/// Overlapping `stop()` calls (a storage relocation's quiesce racing a Remote Access restart or a
/// mesh reset; two termination signals to a daemon). No `stop()` may return while another is
/// still before the release point at the end of its teardown, or the caller of the one that
/// returned (a relocation moving the store) runs while the other is still stopping a writer.
///
/// The first `stop()` is held before the presence flag: the node carries a departure notice, so
/// `stopEvacuationTriggers()` clears it with a presence publication, and the dispatch delegate
/// parks that publication's compose on a gate. A second `stop()` then runs its whole body
/// meanwhile; `stopCompletionWaiters` shows when it waits at the release point.
@Suite("Overlapping stop() calls")
struct NodeStopSerialisationTests {
    @Test("A second stop() that overtakes the first, before the presence flag is set, does not return before the first has passed the release point")
    func aSecondStopThatOvertakesTheFirstWaitsForIt() async {
        let (node, runtime, port, _, gate, clock) = await Self.departingNode()
        defer { withExtendedLifetime(runtime) {} }
        let stopped = NodeTestCounterSignal()

        let first = Task {
            await node.stop()
            await stopped.record()
        }
        guard await Self.firstStopHeld(gate) else {
            await gate.release()
            await Self.returnsWithinBound("the first stop()") { await first.value }
            return
        }
        #expect(await node.presencePublicationStopped == false)
        let writesBefore = await port.published().count

        // Returns how many cards had been written when this `stop()` returned.
        let second = Task {
            await node.stop()
            await stopped.record()
            return await port.published().count
        }
        let parked = await Self.waitUntil("the second stop() waits at the release point, or returned") {
            let waiting = await node.stopCompletionWaiters.count == 1
            let returned = await stopped.value() > 0
            return waiting || returned
        }
        #expect(parked)
        #expect(
            await stopped.value() == 0,
            "a stop() returned while the first stop() was still before its release point")
        // The first is still held before the flag.
        #expect(await node.presencePublicationStopped == false)
        #expect(await node.stopsInFlight == 1)

        await gate.release()
        let bothReturned = await Self.waitUntil("both stop() calls returned") {
            await stopped.value() == 2
        }
        guard bothReturned else { return }
        await first.value
        let writesSeenBySecond = await second.value
        // The first stop's clearing card landed before the second returned.
        #expect(
            writesSeenBySecond == writesBefore + 1,
            "the second stop() returned before the first stop's departure card was written")
        #expect(await node.presencePublicationStopped)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        #expect(await node.presencePublicationHeld == false)
        await clock.releaseAll()
    }

    // MARK: - Helpers

    private static func policy(_ log: StopReleaseLog) -> HydrangeaServerRecoveryPolicy {
        var policy = HydrangeaServerRecoveryPolicy()
        policy.log = { _, message in log.append(message) }
        return policy
    }

    /// Polls `condition` until it holds, bounded by `timeout`; records a failure naming what was
    /// awaited instead of hanging. Returns whether the condition held.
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

    /// Runs `body` in its own task and waits (bounded) for it to return.
    @discardableResult
    private static func returnsWithinBound(
        _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let done = NodeTestCounterSignal()
        Task {
            await body()
            await done.record()
        }
        return await waitUntil("\(what) returned", sourceLocation: sourceLocation) {
            await done.value() > 0
        }
    }

    /// Waits (bounded) until the first `stop()` is parked in its departure-clearing publication,
    /// before the presence flag. The gate's own wait is unbounded, so it runs in a helper task.
    private static func firstStopHeld(
        _ gate: NodeTestSuspensionGate, sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Bool {
        let reached = NodeTestCounterSignal()
        Task {
            await gate.waitUntilReached(1)
            await reached.record()
        }
        return await waitUntil(
            "the first stop() is held in its departure-clearing publication",
            sourceLocation: sourceLocation
        ) {
            await reached.value() > 0
        }
    }

    /// A started node that publishes `self-device`'s card and carries a departure notice, its
    /// durable seed landed (so a publication does not park on the seed bound instead), and the
    /// delegate armed: the next compose, the clearing card of the first `stop()`, parks on `gate`.
    /// Only sleeps of the `probing` durations (by default the 2 s presence timers) are on `clock`.
    private static func departingNode(
        probing: Set<Duration> = [.seconds(2)],
        factory: HydrangeaDurabilityRuntimeFactory = .nodeTestInert
    ) async -> (
        HydrangeaNode, NodeTestRuntime, NodeTestCastMigrationPort, ArmedGateCardDelegate,
        NodeTestSuspensionGate, NodeTestClockProbe
    ) {
        let clock = NodeTestClockProbe()
        let port = NodeTestCastMigrationPort()
        let gate = NodeTestSuspensionGate()
        let delegate = ArmedGateCardDelegate(card: card("self-device"), gate: gate)
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: factory,
            timeoutClock: clock,
            probedSleepDurations: probing,
            castMigrationPort: port,
            dispatchDelegate: delegate)
        runtime.ownerDeviceIDProvider.install("self-device")
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await waitUntil("the first client generation committed") {
            await runtime.clientCommitSignal.value() >= 1
        }
        await waitUntil("the durable presence seed landed") {
            await node.presenceSeedTask == nil
        }
        await node.setDepartureForStopSerialisationTesting(HydrangeaDeparture(
            reason: .lowBattery,
            deadline: Date(timeIntervalSince1970: 1_704_168_245),
            evacuationID: HydrangeaEvacuationID(rawValue: "stop-serialisation")))
        // Nothing may hold the publication slot when the gate is armed, or another publication
        // could take the gate instead of the first stop's clearing card.
        #expect(
            await node.presencePublicationHeld == false,
            "a presence publication holds the slot before the gate is armed")
        await delegate.arm()
        return (node, runtime, port, delegate, gate, clock)
    }

    private static func card(_ hostID: String) -> RunnerPresence {
        RunnerPresence(
            hostName: hostID,
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 0,
            maxConcurrent: nil,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645))
    }
}

extension HydrangeaNode {
    /// Stands in the departure notice an evacuation run leaves, so `stop()`'s
    /// `stopEvacuationTriggers()` clears it with a presence publication.
    func setDepartureForStopSerialisationTesting(_ departure: HydrangeaDeparture) {
        evacuation.departure = departure
    }

    func hasCommittedServerForStopSerialisationTesting() -> Bool { committedServer != nil }
}

/// The node's log lines (`serverRecoveryPolicy.log`), captured for assertions.
private final class StopReleaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func lines(containing text: String) -> [String] {
        lock.withLock { lines.filter { $0.contains(text) } }
    }
}

/// A dispatch delegate whose first `presenceCard()` after `arm()` parks on `gate`, so a test can
/// hold one publication mid-compose (holding the publication slot). Everything else forwards.
private actor ArmedGateCardDelegate: HydrangeaDispatchDelegate {
    nonisolated let dispatchStore: any MeshDispatchPersisting
    private let base: FakeDispatchDelegate
    private let gate: NodeTestSuspensionGate
    private let card: RunnerPresence
    private var armed = false

    init(card: RunnerPresence, gate: NodeTestSuspensionGate) {
        let base = FakeDispatchDelegate()
        self.base = base
        self.dispatchStore = base.dispatchStore
        self.gate = gate
        self.card = card
    }

    func arm() { armed = true }

    func presenceCard() async -> RunnerPresence {
        let composed = card
        if armed {
            armed = false
            await gate.wait()
        }
        return composed
    }

    func runDispatchedChat(
        _ request: StartChatRequest, requestID: String, from sourceDeviceID: String
    ) async -> WireChatStarted {
        await base.runDispatchedChat(request, requestID: requestID, from: sourceDeviceID)
    }

    func materializeProject(
        _ request: WireCreateProjectRequest, from sourceDeviceID: String
    ) async throws -> WireProjectCreated {
        try await base.materializeProject(request, from: sourceDeviceID)
    }

    func placementFacts(pin: HydrangeaMaterializationPin?) async -> HydrangeaPlacementFacts {
        await base.placementFacts(pin: pin)
    }

    func recaptureForDispatch(_ chat: HydrangeaChatDispatch) async -> HydrangeaDispatchRecapture {
        await base.recaptureForDispatch(chat)
    }

    func rebalanceCandidates() async -> [HydrangeaRebalanceCandidate] {
        await base.rebalanceCandidates()
    }

    func didRebalanceSession(_ id: SessionID, to hostID: String, ackPending: Bool) async {
        await base.didRebalanceSession(id, to: hostID, ackPending: ackPending)
    }
}
