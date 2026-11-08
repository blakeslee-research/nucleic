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

    private static func head(_ projectUUID: UUID) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            manifestID: "manifest-1",
            ownerGeneration: 1,
            snapshotSeq: 1)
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

    /// The app's fail-closed bootstrap parks a landing-driven release behind a fence that only
    /// the node's own check (installed by the producer start, then pumped) can satisfy.
    private static func parkARelease(on engine: HydrangeaLockManager) async {
        await engine.setFenceCheck { _ in false }
        _ = await engine.acquire(
            SessionID(rawValue: "landing-session"), domain: LockDomain("main"), files: ["Sources"])
        await engine.release(
            SessionID(rawValue: "landing-session"), paths: ["Sources"],
            requiredHeads: [head(UUID())])
    }

    @Test("The server generation starts while the fence pump and the store walk are parked; releasing them completes both and clears the stale marker")
    func serverStartsWhileTheFollowUpsAreParked() async {
        let f = await Self.fixture()
        await Self.parkARelease(on: f.engine)
        #expect(await f.engine.allReleasingPaths() == ["Sources"])

        let start = Task { await f.node.start() }
        // The server is serving and `.running` is published while both gates are closed. (`start()`
        // itself may still be inside the committed-client start, whose own diagnostics publish
        // walks the store through the same gate: that is not what this test waits for.) Before the
        // change the producer start sat in the fence pump and the store walk and never got here.
        let serving = await pollUntil {
            await f.node.diagnostics.serverSnapshot().state == .running
        }
        let running = await pollUntil {
            await f.node.diagnostics.durabilitySnapshot().state == .running
        }
        let pumpParked = await pollUntil(seconds: 5) {
            await f.durability.lockFenceEntered.value() >= 1
        }
        let snapshotParked = await pollUntil(seconds: 5) {
            await f.durability.storeSnapshotEntered.value() >= 1
        }
        let whileParked = await f.node.diagnostics.durabilitySnapshot()
        let stillFenced = await f.engine.allReleasingPaths()

        await f.fenceGate.release()
        await f.snapshotGate.release()
        await start.value
        let cleared = await pollUntil {
            let diagnostics = await f.node.diagnostics.durabilitySnapshot()
            return await f.engine.allReleasingPaths().isEmpty && !diagnostics.storageSnapshotStale
        }
        let after = await f.node.diagnostics.durabilitySnapshot()
        await f.node.stop()

        #expect(serving)
        #expect(running)
        // The `.running` publish went out on carried-over figures and said so.
        #expect(whileParked.storageSnapshotStale)
        #expect(pumpParked)
        #expect(snapshotParked)
        // The pump had begun but could not finish: the parked path stayed held (fail closed).
        #expect(stillFenced == ["Sources"])
        #expect(cleared)
        #expect(!after.storageSnapshotStale)
        #expect(after.state == .running)
    }

    @Test("A stop while the follow-ups are parked drops them: their handles are cleared and diagnostics end `.off`")
    func stopDropsTheFollowUps() async {
        let f = await Self.fixture()
        await Self.parkARelease(on: f.engine)

        let start = Task { await f.node.start() }
        let pumpParked = await pollUntil(seconds: 5) {
            await f.durability.lockFenceEntered.value() >= 1
        }
        let snapshotParked = await pollUntil(seconds: 5) {
            await f.durability.storeSnapshotEntered.value() >= 1
        }
        let stopped = Task { await f.node.stop() }
        // Released so the stop and the start can drain; the cancelled, epoch-stale follow-ups
        // must not publish a `.running` snapshot over the stop's `.off`.
        await f.fenceGate.release()
        await f.snapshotGate.release()
        await start.value
        await stopped.value
        try? await Task.sleep(for: .milliseconds(100))
        let after = await f.node.diagnostics.durabilitySnapshot()

        #expect(pumpParked)
        #expect(snapshotParked)
        #expect(after.state == .off)
        #expect(await f.node.lockFencePumpTask == nil)
        #expect(await f.node.durabilityDiagnosticsFollowUpTask == nil)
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

    @Test("lapSum closes the interval since the previous lap into the sum, keeps the components' own entries and moves the mark")
    func lapSumAddsComponentsAndTheResidual() {
        let laps = HydrangeaNodeStartLaps()
        laps.lap("a")
        laps.lap("b")
        let sum = laps.lapSum("sum", of: ["a", "b", "absent"])
        let line = laps.line()
        #expect(sum >= 0)
        #expect(line.contains(" a="))
        #expect(line.contains(" b="))
        #expect(line.contains(" sum=\(sum) ms"))
        // The mark moved: a following lap measures from the sum, not from `b`.
        #expect(laps.lap("c") <= 50)
    }
}
