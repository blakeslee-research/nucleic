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

}

private final class GCSchedulingDateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func now() -> Date { lock.withLock { value } }

    func set(_ value: Date) { lock.withLock { self.value = value } }
}

