import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaCore
@testable import HydrangeaNode

/// GC scheduling off the producer pass (canary 1027's busy loop): a busy skip backs its project off
/// instead of leaving it due on the next 10 s pass, the trace root's pass follows every main pass
/// that had the project's key, busy or not, and runs whenever the trace store holds something of
/// that project, and the detached GC run never holds a producer pass up.
@Suite("HydrangeaNode GC scheduling off the producer pass")
struct HydrangeaReplicationProducerGCSchedulingTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Harness {
        let runtime: NodeTestRuntime
        let node: HydrangeaNode
        let durability: NodeTestDurabilityRuntime
        let clock: NodeTestClockProbe
        let date: GCSchedulingDateProbe
        /// When the first GC run is eligible; the date probe is left here.
        let firstDue: Date
    }

    private func makeHarness(
        projects: [UUID],
        outcomes: [HydrangeaGCOutcome],
        garbageCollectionGate: NodeTestSuspensionGate? = nil,
        tickGate: NodeTestSuspensionGate? = nil
    ) async throws -> Harness {
        let date = GCSchedulingDateProbe(Self.start)
        let clock = NodeTestClockProbe()
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider, tickGate: tickGate,
                garbageCollectionGate: garbageCollectionGate,
                garbageCollectionOutcomes: outcomes)
        }
        let runtime = NodeTestRuntime(
            durabilityDataSource: NodeTestDurabilityDataSource(retentionRows: projects.map {
                HydrangeaRetentionProjectInventory(projectUUID: $0, lifecycle: .active, sessions: [])
            }),
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            garbageCollectionMode: .orphanOnly,
            now: { date.now() },
            ownerDeviceIDProvider: provider,
            timeoutClock: clock)
        let node = runtime.makeNode(enabled: [])
        await node.start()
        await clock.waitUntilSleeping(duration: .seconds(10))
        let deviceID = try #require(provider.value())
        let firstDue = Self.start.addingTimeInterval(
            HydrangeaNode.garbageCollectionInitialDelay
                + HydrangeaNode.garbageCollectionJitter(deviceID: deviceID))
        date.set(firstDue)
        return Harness(
            runtime: runtime, node: node, durability: durability, clock: clock, date: date,
            firstDue: firstDue)
    }

    /// One producer pass at `time`, then the GC run it handed off, to its end.
    private func turn(_ harness: Harness, at time: Date) async {
        harness.date.set(time)
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        // The pass hands its GC turn off and only then sleeps again.
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.node.garbageCollectionState.task?.value
    }

    @Test("Busy backoff: 1, 2, 4 and 8 minutes, then 15; any other outcome waits the hour")
    func busyBackoffDoublesFromOneMinuteUpToFifteen() {
        #expect(HydrangeaNode.garbageCollectionRetryDelay(busySkips: 0)
            == HydrangeaNode.garbageCollectionInterval)
        #expect((1...7).map { HydrangeaNode.garbageCollectionRetryDelay(busySkips: $0) }
            == [60, 120, 240, 480, 900, 900, 900])
        #expect(HydrangeaNode.garbageCollectionRetryDelay(busySkips: .max)
            == HydrangeaNode.garbageCollectionBusyBackoffCap)
    }

    @Test("A busy skip is an attempt that backs the project off, and a completed pass resets it")
    func busySkipsBackOffAndACompletedPassResetsTheBackoff() async throws {
        let project = UUID()
        let harness = try await makeHarness(
            projects: [project],
            outcomes: [.skippedBusy, .skippedBusy, .skippedBusy, .skippedBusy, .skippedBusy, .completed])
        var collected: [Date] = []
        func expectTurn(at time: Date, collects: Bool) async {
            await turn(harness, at: time)
            if collects { collected.append(time) }
            #expect(await harness.durability.garbageCollectionCalls().map(\.now) == collected)
        }

        // Each busy skip makes the project due again exactly its backoff later, not a second
        // sooner — and never on the very next 10 s pass, which is what 1027 did.
        var attempt = harness.firstDue
        await expectTurn(at: attempt, collects: true)
        await expectTurn(at: attempt.addingTimeInterval(10), collects: false)
        for delay in [60, 120, 240, 480, 900] as [TimeInterval] {
            await expectTurn(at: attempt.addingTimeInterval(delay - 1), collects: false)
            attempt = attempt.addingTimeInterval(delay)
            await expectTurn(at: attempt, collects: true)
        }
        // The last of those completed: the project waits out the hour again, not the 15-minute cap.
        #expect(await harness.node.garbageCollectionState.busySkipsByProject[project] == nil)
        await expectTurn(
            at: attempt.addingTimeInterval(HydrangeaNode.garbageCollectionBusyBackoffCap),
            collects: false)
        await expectTurn(
            at: attempt.addingTimeInterval(HydrangeaNode.garbageCollectionInterval - 1),
            collects: false)
        await expectTurn(
            at: attempt.addingTimeInterval(HydrangeaNode.garbageCollectionInterval), collects: true)
        #expect(await harness.durability.recordedGarbageCollectionReports().map(\.outcome) == [
            .skippedBusy, .skippedBusy, .skippedBusy, .skippedBusy, .skippedBusy, .completed,
            .completed,
        ])
        await harness.node.stop()
    }

    @Test("The trace root's pass follows a busy main pass over a project it holds, and skips one it holds nothing of")
    func theTracePassRunsAfterABusyMainPassAndIsSkippedForAProjectWithNoTraceContent() async throws {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let withTrace = ids[0]
        let withoutTrace = ids[1]
        let harness = try await makeHarness(
            projects: ids, outcomes: [.skippedBusy, .completed, .completed])
        let traceStore = harness.node.traceReplication.store
        defer {
            try? FileManager.default.removeItem(
                at: traceStore.root.appendingPathComponent(withTrace.uuidString, isDirectory: true))
        }
        let segment = Data("trace segment of \(withTrace.uuidString)".utf8)
        try await traceStore.shards.putShard(
            ciphertext: segment, expectedID: HydrangeaCrypto.blobID(segment),
            projectUUID: withTrace)

        // The main pass over `withTrace` is skipped busy, yet the trace root, whose store is not
        // the busy one, collects it: behind only passes that ran, a project whose main store is
        // never idle would never have its trace orphans collected.
        await turn(harness, at: harness.firstDue)
        #expect(await harness.durability.garbageCollectionCalls().map(\.projectUUID) == [withTrace])
        #expect(await harness.durability.recordedGarbageCollectionReports().map(\.outcome)
            == [.skippedBusy])
        #expect(await traceStore.shards.garbageCollectionPassStats(project: withTrace) != nil)

        // `withoutTrace` completes, but the trace root holds nothing of it: no trace pass.
        await turn(harness, at: harness.firstDue)
        #expect(await harness.durability.garbageCollectionCalls().map(\.projectUUID)
            == [withTrace, withoutTrace])
        #expect(await traceStore.shards.garbageCollectionPassStats(project: withoutTrace) == nil)
        await harness.node.stop()
    }

    /// 1043: the trace store defers its usage measures from construction, and `usage(project:)`
    /// answers an empty usage for a project whose paced walk has not landed — "unknown", not
    /// "holds nothing". The trace pass is gated on the trace root holding the project at all, so
    /// an unmeasured project with trace content is still collected.
    @Test("The trace root's pass runs over a project it holds whose usage is not yet measured")
    func theTracePassRunsForAnUnmeasuredTraceProject() async throws {
        let project = UUID()
        let harness = try await makeHarness(projects: [project], outcomes: [.completed])
        let traceStore = harness.node.traceReplication.store
        defer {
            try? FileManager.default.removeItem(
                at: traceStore.root.appendingPathComponent(project.uuidString, isDirectory: true))
        }
        // Deferred (as the node already set it), and the paced walk held off for the whole test.
        traceStore.shards.setUsageMeasurementDeferred(true)
        await traceStore.shards.setUsageVerificationDelay(.seconds(3600))
        let segment = Data("trace segment of \(project.uuidString)".utf8)
        try await traceStore.shards.putShard(
            ciphertext: segment, expectedID: HydrangeaCrypto.blobID(segment),
            projectUUID: project)

        // The precondition that matters: the project's usage is unmeasured, so it reads as empty.
        #expect(await traceStore.shards.usage(project: project).isEmpty)
        await #expect(throws: (any Error).self) {
            try await traceStore.shards.strictTotalUsage()
        }

        await turn(harness, at: harness.firstDue)
        #expect(await harness.durability.garbageCollectionCalls().map(\.projectUUID) == [project])
        #expect(await traceStore.shards.garbageCollectionPassStats(project: project) != nil)
        await harness.node.stop()
    }

    @Test("The GC run is off the producer pass: passes keep their cadence while it is parked")
    func theGarbageCollectionRunNeverHoldsAProducerPassUp() async throws {
        let project = UUID()
        let gate = NodeTestSuspensionGate()
        let harness = try await makeHarness(
            projects: [project], outcomes: [.completed], garbageCollectionGate: gate)
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.garbageCollectionEntered.waitUntilCount(1)

        // The GC pass is parked inside the runtime, yet the pass that handed it off is asleep
        // again and two more run to their end. Awaited inline, the first one never returned.
        for pass in 2...3 {
            await harness.clock.waitUntilSleeping(duration: .seconds(10))
            await harness.clock.releaseOne(duration: .seconds(10))
            await harness.durability.tickEntered.waitUntilCount(pass)
        }
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await harness.durability.garbageCollectionCalls().count == 1)
        #expect(await harness.durability.recordedGarbageCollectionReports().isEmpty)
        // They asked the parked run for one more turn rather than starting a second beside it.
        #expect(await harness.node.garbageCollectionState.rerunRequested)

        await gate.release()
        await harness.node.garbageCollectionState.task?.value
        // The extra turn found nothing due: the project had just been collected.
        #expect(await harness.durability.garbageCollectionCalls().count == 1)
        #expect(await harness.durability.recordedGarbageCollectionReports().map(\.outcome)
            == [.completed])
        #expect(await harness.node.garbageCollectionState.task == nil)
        await harness.node.stop()
    }

    @Test("Footprint attribution names node start-up and the producer pass while they run")
    func nodeStartUpAndTheProducerPassAreActiveTasks() async throws {
        // `node-start`: the start parks in its identity load.
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let parked = NodeTestRuntime(
            suspension: .identityLoad,
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let starting = parked.makeNode(enabled: [.lan])
        let start = Task { await starting.start() }
        await parked.gate.waitUntilReached()
        #expect(HydrangeaActiveTasks.shared.names.contains("node-start"))
        await parked.gate.release()
        await start.value
        await starting.stop()

        // `durability-pass`: the pass parks in its tick.
        let tickGate = NodeTestSuspensionGate()
        let harness = try await makeHarness(projects: [], outcomes: [], tickGate: tickGate)
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.tickEntered.waitUntilCount(1)
        #expect(HydrangeaActiveTasks.shared.names.contains("durability-pass"))
        await tickGate.release()
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.node.stop()
    }

    @Test("Stopping the producer waits for a parked GC run, which then takes no further turn")
    func stoppingTheProducerWaitsForAParkedRunAndDropsItsRerun() async throws {
        let project = UUID()
        let gate = NodeTestSuspensionGate()
        let harness = try await makeHarness(
            projects: [project], outcomes: [.completed], garbageCollectionGate: gate)
        let node = harness.node
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.garbageCollectionEntered.waitUntilCount(1)
        // The detached run is named while it runs, as the producer pass that carried it was.
        #expect(HydrangeaActiveTasks.shared.names.contains("durability-gc"))
        // A second pass asks the parked run for one more turn.
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.tickEntered.waitUntilCount(2)
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await node.garbageCollectionState.rerunRequested)

        let stopped = GCSchedulingFlag()
        let shutdown = Task {
            await node.stopDurabilityProducer()
            stopped.raise()
        }
        // The shutdown has cancelled the producer's sleep; past the parked run it cannot get.
        await harness.clock.waitUntilCancelled(1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!stopped.isRaised)
        #expect(await node.garbageCollectionState.task != nil)

        await gate.release()
        await shutdown.value
        // The turn in flight finished and was recorded; the rerun went with its producer.
        #expect(await harness.durability.recordedGarbageCollectionReports().map(\.outcome)
            == [.completed])
        #expect(await harness.durability.garbageCollectionCalls().count == 1)
        #expect(await node.garbageCollectionState.task == nil)
        #expect(await node.garbageCollectionState.rerunRequested == false)
        await node.stop()
    }

    @Test("A producer started while a stop waits on the old GC run gets the turn its pass asked for")
    func aStartOverlappingAStopKeepsTheNewProducersRerun() async throws {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let gate = NodeTestSuspensionGate()
        let harness = try await makeHarness(
            projects: ids, outcomes: [.completed, .completed], garbageCollectionGate: gate)
        let node = harness.node
        // The first producer's pass hands its turn to the run, which parks collecting `ids[0]`.
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.garbageCollectionEntered.waitUntilCount(1)
        let first = try #require(await node.activeDurabilityProducerGenerationID)

        // Its shutdown parks on that run, and a newer producer starts meanwhile.
        let shutdown = Task { await node.stopDurabilityProducer() }
        await harness.clock.waitUntilCancelled(1)
        await node.startDurabilityProducerIfNeeded()
        let second = try #require(await node.activeDurabilityProducerGenerationID)
        #expect(second != first)

        // The newer producer's first pass finds the old run in flight and asks it for a turn.
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        await harness.clock.releaseOne(duration: .seconds(10))
        await harness.durability.tickEntered.waitUntilCount(2)
        await harness.clock.waitUntilSleeping(duration: .seconds(10))
        #expect(await node.garbageCollectionState.rerunEpoch == second)
        #expect(await harness.durability.garbageCollectionCalls().count == 1)

        // Released, the old run ends without taking that turn as its own — its producer is
        // gone — and hands it to a run of the newer producer, which collects the other project.
        // Dropped, nothing would collect `ids[1]` until that producer's next pass.
        await gate.release()
        await shutdown.value
        await harness.durability.garbageCollectionOutcomeRecorded.waitUntilCount(2)
        await node.garbageCollectionState.task?.value
        #expect(await harness.durability.garbageCollectionCalls().map(\.projectUUID) == ids)
        #expect(await node.activeDurabilityProducerGenerationID == second)
        #expect(await node.garbageCollectionState.task == nil)
        await node.stop()
    }
}

private final class GCSchedulingDateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func now() -> Date { lock.withLock { value } }

    func set(_ value: Date) { lock.withLock { self.value = value } }
}

private final class GCSchedulingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isRaised: Bool { lock.withLock { raised } }

    func raise() { lock.withLock { raised = true } }
}
