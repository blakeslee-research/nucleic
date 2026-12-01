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

    @Test("Three overlapping stop() calls all return, each exactly once, after the first passes the release point")
    func threeOverlappingStopsAllReturnOnce() async {
        let (node, runtime, _, _, gate, clock) = await Self.departingNode()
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
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let third = Task {
            await node.stop()
            await stopped.record()
        }
        let parked = await Self.waitUntil("the second and third stop() wait at the release point, or one returned") {
            let waiting = await node.stopCompletionWaiters.count == 2
            let returned = await stopped.value() > 0
            return waiting || returned
        }
        #expect(parked)
        #expect(
            await stopped.value() == 0,
            "a stop() returned while the first stop() was still before its release point")

        await gate.release()
        let allReturned = await Self.waitUntil("all three stop() calls returned") {
            await stopped.value() >= 3
        }
        guard allReturned else { return }
        await first.value
        await second.value
        await third.value
        // A waiter resumed twice would trap in its checked continuation; none is left over.
        #expect(await stopped.value() == 3)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        await clock.releaseAll()
    }

    @Test("A stop() whose task is cancelled while it waits still waits for the first and returns once")
    func aCancelledStopStillWaitsAndReturnsOnce() async {
        let (node, runtime, _, _, gate, clock) = await Self.departingNode()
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
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let parked = await Self.waitUntil("the second stop() waits at the release point, or returned") {
            let waiting = await node.stopCompletionWaiters.count == 1
            let returned = await stopped.value() > 0
            return waiting || returned
        }
        #expect(parked)
        second.cancel()
        // Bounded: give a cancellation that wrongly ended the wait the time to return.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(
            await stopped.value() == 0,
            "a cancelled stop() returned while the first stop() was still before its release point")
        #expect(await node.stopCompletionWaiters.count == 1)

        await gate.release()
        let bothReturned = await Self.waitUntil("both stop() calls returned") {
            await stopped.value() >= 2
        }
        guard bothReturned else { return }
        await first.value
        await second.value
        #expect(await stopped.value() == 2)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        await clock.releaseAll()
    }

    @Test("stop(), start(), stop() in sequence: each returns, nothing waits, the node ends stopped")
    func stopStartStopInSequence() async {
        let (node, runtime, _, _, gate, clock) = await Self.departingNode()
        defer { withExtendedLifetime(runtime) {} }
        // Nothing is held here: the departure's clearing card goes straight through.
        await gate.release()

        guard await Self.returnsWithinBound("the first stop()", { await node.stop() }) else { return }
        #expect(await node.presencePublicationStopped)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)

        guard await Self.returnsWithinBound("start()", { await node.start() }) else { return }
        #expect(await node.desiredRunning)
        #expect(await node.presencePublicationStopped == false)
        await Self.waitUntil("the restarted node committed a server") {
            await node.hasCommittedServerForStopSerialisationTesting()
        }

        guard await Self.returnsWithinBound("the second stop()", { await node.stop() }) else { return }
        #expect(await node.desiredRunning == false)
        #expect(await node.presencePublicationStopped)
        #expect(await node.hasCommittedServerForStopSerialisationTesting() == false)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        await clock.releaseAll()
    }

    @Test("stop() on a node that never ran returns at once and leaves no waiter")
    func aStopOnANodeThatNeverRanReturnsAtOnce() async {
        let runtime = NodeTestRuntime(
            castMigrationPort: NodeTestCastMigrationPort(),
            dispatchDelegate: FakeDispatchDelegate())
        defer { withExtendedLifetime(runtime) {} }
        let node = runtime.makeNode(enabled: [])

        let returned = await Self.returnsWithinBound("stop() on a node that never ran") {
            await node.stop()
        }
        #expect(returned)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        // A node that never ran sets no presence flag (the launch path stops a fresh node).
        #expect(await node.presencePublicationStopped == false)
    }

    /// `start()` neither waits for the stops in flight nor cancels their wait: it returns while
    /// they are held, the waiting stop still returns only once the first has passed its release
    /// point (the first returns after its reconcile), and since a start came in the last one out reconciles, so the node ends running.
    @Test("A start() while two stop() calls are in flight does not wait for them; they return only after the first has passed its release point, and the node ends running")
    func aStartDuringOverlappingStopsDoesNotWaitAndTheNodeEndsRunning() async {
        let (node, runtime, _, _, gate, clock) = await Self.departingNode()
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
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let parked = await Self.waitUntil("the second stop() waits at the release point, or returned") {
            let waiting = await node.stopCompletionWaiters.count == 1
            let returned = await stopped.value() > 0
            return waiting || returned
        }
        #expect(parked)

        let started = await Self.returnsWithinBound("start() while two stop() calls are in flight") {
            await node.start()
        }
        #expect(started, "start() waited for the stop() calls in flight")
        #expect(
            await stopped.value() == 0,
            "a stop() returned while the first stop() was still before its release point")
        #expect(await node.stopCompletionWaiters.count == 1)

        await gate.release()
        let bothReturned = await Self.waitUntil("both stop() calls returned") {
            await stopped.value() >= 2
        }
        guard bothReturned else { return }
        await first.value
        await second.value
        #expect(await stopped.value() == 2)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
        #expect(await node.desiredRunning)
        #expect(await node.presencePublicationStopped == false)
        await Self.waitUntil("the node runs again after the stops' reconcile") {
            await node.hasCommittedServerForStopSerialisationTesting()
        }

        await Self.returnsWithinBound("the final stop()") { await node.stop() }
        await clock.releaseAll()
    }

    /// Only the last `stop()` out of the release point runs the reconcile for a `start()` that
    /// came in; a `stop()` waiting there returns as soon as it is resumed. The reconcile is held
    /// in its server commit's fold, so a waiting `stop()` that ran it too, or waited for it,
    /// would not return. Each stop-side reconcile reaches the durability factory once, before the
    /// race for `serverReconcileInFlight`, whichever stop wins it; so the factory is counted:
    /// one call after the start's follow-up on this code, two on the code where every stop
    /// reconciles.
    @Test("A start() during two overlapping stop() calls: the waiting stop() returns once the first passes the release point, without waiting for the reconcile, which runs once")
    func aWaitingStopDoesNotWaitForTheReconcileOfAStartThatCameIn() async {
        let calls = FactoryCalls()
        let inertCounting = HydrangeaDurabilityRuntimeFactory { _, _, _ in
            calls.record()
            throw CancellationError()  // inert, like `.nodeTestInert`
        }
        let (node, runtime, _, _, gate, clock) = await Self.departingNode(factory: inertCounting)
        defer { withExtendedLifetime(runtime) {} }
        let firstStopped = NodeTestCounterSignal()
        let secondStopped = NodeTestCounterSignal()

        let first = Task {
            await node.stop()
            await firstStopped.record()
        }
        guard await Self.firstStopHeld(gate) else {
            await gate.release()
            await Self.returnsWithinBound("the first stop()") { await first.value }
            return
        }
        let second = Task {
            await node.stop()
            await secondStopped.record()
        }
        let parked = await Self.waitUntil("the second stop() waits at the release point, or returned") {
            let waiting = await node.stopCompletionWaiters.count == 1
            let returned = await secondStopped.value() > 0
            return waiting || returned
        }
        #expect(parked)
        #expect(await secondStopped.value() == 0, "the second stop() returned before the first passed the release point")

        let started = await Self.returnsWithinBound("start() while two stop() calls are in flight") {
            await node.start()
        }
        #expect(started, "start() waited for the stop() calls in flight")
        // The first generation's fold has run; from here every server commit's fold parks.
        await Self.returnsWithinBound("the first generation's server-commit follow-up") {
            await node.awaitServerCommitFollowUp()
        }
        let commitsBefore = await runtime.serverCommitArrivals.value()
        let preludesBefore = calls.value
        runtime.holdServerCommitFold()

        await gate.release()
        let secondReturnedDuringReconcile = await Self.waitUntil(
            "the second stop() returned and the first stop()'s reconcile reached its server commit"
        ) {
            let returned = await secondStopped.value() == 1
            let reconciling = await runtime.serverCommitArrivals.value() > commitsBefore
            return returned && reconciling
        }
        #expect(secondReturnedDuringReconcile, "the waiting stop() waited for the reconcile")
        #expect(
            await firstStopped.value() == 0,
            "the first stop() returned before its reconcile's server-commit fold was released")
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)

        await runtime.serverCommitGate.release()
        let firstReturned = await Self.waitUntil("the first stop() returned after its reconcile") {
            await firstStopped.value() == 1
        }
        guard firstReturned else {
            await runtime.serverCommitGate.release()
            await gate.release()
            return
        }
        await first.value
        await second.value
        #expect(await secondStopped.value() == 1)
        #expect(
            calls.value == preludesBefore + 1,
            "more than one stop() ran the reconcile for the start that came in")
        // One reconcile, one new generation: never two, and not none.
        #expect(
            await runtime.serverCommitArrivals.value() == commitsBefore + 1,
            "the stops' reconcile did not commit exactly one generation")
        #expect(await node.desiredRunning)
        #expect(await node.hasCommittedServerForStopSerialisationTesting())

        await Self.returnsWithinBound("the final stop()") { await node.stop() }
        await clock.releaseAll()
    }

    /// A teardown that hangs holds every later `stop()` at the release point; the wait is logged
    /// once after `stopReleaseWaitLogBound` (the clock probe stands in for it), and goes on.
    @Test("A stop() waiting at the release point past the bound logs one line and keeps waiting")
    func aLongWaitAtTheReleasePointIsLoggedOnce() async {
        let bound = HydrangeaNode.stopReleaseWaitLogBound
        let (node, runtime, _, _, gate, clock) = await Self.departingNode(probing: [.seconds(2), bound])
        defer { withExtendedLifetime(runtime) {} }
        let log = StopReleaseLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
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
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let timing = await Self.returnsWithinBound("the waiting stop()'s log timer sleeps on the probe") {
            await clock.waitUntilSleeping(duration: bound)
        }
        guard timing else {
            await gate.release()
            await Self.returnsWithinBound("the first stop()") { await first.value }
            return
        }
        #expect(await node.stopCompletionWaiters.count == 1)
        #expect(log.lines(containing: Self.releaseWaitLine).isEmpty)
        // The probe counts outstanding sleepers only in total, not by duration; the timer is the one.
        #expect(await clock.snapshot().outstanding == 1, "the log timer is not the only outstanding sleeper")

        await clock.releaseOne(duration: bound)
        let logged = await Self.waitUntil("the wait at the release point was logged") {
            log.lines(containing: Self.releaseWaitLine).count >= 1
        }
        #expect(logged)
        #expect(log.lines(containing: Self.releaseWaitLine).count == 1)
        // The line ends nothing: the second stop() still waits for the first.
        #expect(await stopped.value() == 0, "a stop() returned when its wait was logged")
        #expect(await node.stopCompletionWaiters.count == 1)

        await gate.release()
        let bothReturned = await Self.waitUntil("both stop() calls returned") {
            await stopped.value() >= 2
        }
        guard bothReturned else { return }
        await first.value
        await second.value
        await clock.releaseAll()
        #expect(log.lines(containing: Self.releaseWaitLine).count == 1)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
    }

    /// A wait at the release point that ends before the bound logs nothing: the waiter cancels
    /// its timer when it is resumed. Should the probe still list the timer afterwards, the test
    /// fires it; that the timer then finds the waiter resumed is checked only if it gets that far.
    @Test("A short wait at the release point logs nothing")
    func aShortWaitAtTheReleasePointLogsNothing() async {
        let bound = HydrangeaNode.stopReleaseWaitLogBound
        let (node, runtime, _, _, gate, clock) = await Self.departingNode(probing: [.seconds(2), bound])
        defer { withExtendedLifetime(runtime) {} }
        let log = StopReleaseLog()
        await node.setServerRecoveryPolicy(Self.policy(log))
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
        let second = Task {
            await node.stop()
            await stopped.record()
        }
        let timing = await Self.returnsWithinBound("the waiting stop()'s log timer sleeps on the probe") {
            await clock.waitUntilSleeping(duration: bound)
        }
        #expect(timing)
        #expect(await clock.snapshot().outstanding == 1, "the log timer is not the only outstanding sleeper")

        await gate.release()
        let bothReturned = await Self.waitUntil("both stop() calls returned") {
            await stopped.value() >= 2
        }
        guard bothReturned else { return }
        await first.value
        await second.value
        // Fires the timer should the probe still list it (its cancellation not landed yet).
        await clock.releaseAll()
        // Bounded: give a timer that wrongly logs the time to do so.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(log.lines(containing: Self.releaseWaitLine).isEmpty)
        #expect(await node.stopsInFlight == 0)
        #expect(await node.stopCompletionWaiters.isEmpty)
    }

    // MARK: - Helpers

    private static let releaseWaitLine = "stop(): still waiting at the release point"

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

/// Counts the calls of an otherwise inert durability factory (one per reconcile prelude).
private final class FactoryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func record() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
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
