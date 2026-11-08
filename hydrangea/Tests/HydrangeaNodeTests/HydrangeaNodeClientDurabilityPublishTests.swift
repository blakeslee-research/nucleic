import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
@testable import HydrangeaNode

private final class StartFinished: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func mark() {
        lock.lock()
        defer { lock.unlock() }
        finished = true
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}

private func pollUntil(seconds: Double = 10, _ predicate: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await predicate()
}

/// The 1034 host's committed client published `.running` through a measured store walk
/// (`client.durabilityDiagnostics=654 ms` of the node start). It now publishes on the previous
/// snapshot's figures, flagged `storageSnapshotStale`, exactly as the producer's own `.running`
/// publish does, and the producer's measured follow-up replaces them.
@Suite("HydrangeaNode client durability publish", .serialized)
struct HydrangeaNodeClientDurabilityPublishTests {
    @Test("Node start finishes with the store walk parked: the client's `.running` publish carries the stale flag until the producer's follow-up measures")
    func clientPublishDoesNotWalkTheStore() async {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let snapshotGate = NodeTestSuspensionGate()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                storeSnapshotGate: snapshotGate)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        let finished = StartFinished()
        let start = Task {
            await node.start()
            finished.mark()
        }
        // Before the change `start()` waited inside the client's own measured publish, behind the
        // closed gate, and never finished while it stayed closed.
        let startReturned = await pollUntil(seconds: 10) { finished.isFinished }
        let followUpWalking = await pollUntil(seconds: 5) {
            await durability.storeSnapshotEntered.value() >= 1
        }
        let whileParked = await node.diagnostics.durabilitySnapshot()
        // Only the producer's follow-up walks the store: the client publish did not.
        let walks = await durability.storeSnapshotEntered.value()

        await snapshotGate.release()
        await start.value
        let cleared = await pollUntil {
            await !node.diagnostics.durabilitySnapshot().storageSnapshotStale
        }
        let after = await node.diagnostics.durabilitySnapshot()
        await node.stop()

        #expect(startReturned)
        #expect(followUpWalking)
        #expect(whileParked.state == .running)
        #expect(whileParked.storageSnapshotStale)
        #expect(walks == 1)
        #expect(cleared)
        #expect(!after.storageSnapshotStale)
        #expect(after.state == .running)
    }
}
