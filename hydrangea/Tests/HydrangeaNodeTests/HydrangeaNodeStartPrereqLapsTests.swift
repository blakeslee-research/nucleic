import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
@testable import HydrangeaNode

private final class PrereqLapsLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    func lines(withPrefix prefix: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines.filter { $0.hasPrefix(prefix) }
    }
}

/// Polls every 5 ms until `predicate` holds or `seconds` pass; false when it never does, so a
/// broken hand-off fails the test instead of hanging the suite.
private func pollUntil(seconds: Double = 10, _ predicate: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await predicate()
}

/// The 1034 canary logged `reconcile.prereqs=23760 ms` on a launch whose identity, custody and
/// persistence gate were long since ready. What it left in the prerequisites were the lock-fence
/// pump (a project-heads walk behind the app's lock contexts) and the `.running` publish's
/// per-project store walk, neither of which the server needs to serve. These pin that the server
/// generation starts while both are parked, that they still complete (and clear their markers)
/// once released, that a stop drops them, and that every await of the prerequisites is lapped
/// under its own name.
@Suite("HydrangeaNode start prerequisite laps and follow-ups", .serialized)
struct HydrangeaNodeStartPrereqLapsTests {
    private struct Fixture {
        let runtime: NodeTestRuntime
        let node: HydrangeaNode
        let engine: HydrangeaLockManager
        let durability: NodeTestDurabilityRuntime
        let fenceGate: NodeTestSuspensionGate
        let snapshotGate: NodeTestSuspensionGate
        let log: PrereqLapsLog
    }

    private static func fixture() async -> Fixture {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let fenceGate = NodeTestSuspensionGate()
        let snapshotGate = NodeTestSuspensionGate()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                lockFenceGate: fenceGate,
                storeSnapshotGate: snapshotGate)
        }
        let engine = HydrangeaLockManager()
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: NodeTestDurabilityFactoryProbe(runtime: durability).factory,
            ownerDeviceIDProvider: provider,
            lockEngine: engine)
        let node = runtime.makeNode(enabled: [.lan])
        let log = PrereqLapsLog()
        var policy = HydrangeaServerRecoveryPolicy()
        policy.log = { _, message in log.append(message) }
        await node.setServerRecoveryPolicy(policy)
        return Fixture(
            runtime: runtime, node: node, engine: engine, durability: durability,
            fenceGate: fenceGate, snapshotGate: snapshotGate, log: log)
    }

    @Test("The `nodeStart laps:` line names each await of the prerequisites in order, and reconcile.prereqs is at least their sum")
    func everyPrerequisiteAwaitIsLapped() async throws {
        let f = await Self.fixture()
        // Ungated: the follow-ups run straight through.
        await f.fenceGate.release()
        await f.snapshotGate.release()
        await f.node.start()
        // The line waits for the detached presence seed (bounded), so it may print just after
        // `start()` returns.
        _ = await pollUntil { !f.log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).isEmpty }
        let line = try #require(
            f.log.lines(withPrefix: HydrangeaNodeStartLaps.linePrefix).first)
        await f.node.stop()

        var searchFrom = line.startIndex
        var figures: [String: Int] = [:]
        for key in HydrangeaNodeStartLaps.prerequisiteKeys + ["reconcile.prereqs"] {
            let range = try #require(
                line.range(of: " \(key)=", range: searchFrom..<line.endIndex),
                "\(key) missing or out of order in: \(line)")
            searchFrom = range.upperBound
            let digits = line[range.upperBound...].prefix { $0.isNumber }
            figures[key] = Int(digits)
        }
        let components = HydrangeaNodeStartLaps.prerequisiteKeys.compactMap { figures[$0] }
        #expect(components.count == HydrangeaNodeStartLaps.prerequisiteKeys.count)
        #expect((figures["reconcile.prereqs"] ?? -1) >= components.reduce(0, +))
    }

}
