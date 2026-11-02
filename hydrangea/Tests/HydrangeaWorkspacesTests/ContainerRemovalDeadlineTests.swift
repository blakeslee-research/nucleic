import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// What the fake engine was asked to do, readable from the test without hopping onto the engine.
private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var removes = 0
    private var stopRequests = 0
    private var retires: [Bool] = []

    func recordRemove() -> Int {
        lock.lock(); defer { lock.unlock() }
        removes += 1
        return removes
    }
    func recordStopRequest() { lock.lock(); stopRequests += 1; lock.unlock() }
    func recordRetire(force: Bool) { lock.lock(); retires.append(force); lock.unlock() }

    var removeCount: Int { lock.lock(); defer { lock.unlock() }; return removes }
    var stopRequestCount: Int { lock.lock(); defer { lock.unlock() }; return stopRequests }
    var retireForces: [Bool] { lock.lock(); defer { lock.unlock() }; return retires }
}

/// A container engine with a retained emergency lane whose graceful `remove` can wedge the way a
/// `LinuxContainer.stop` against an unresponsive guest does: the first call never returns. Any
/// later call (after the lane retired the generation) returns at once.
private actor WedgeableEngine: ContainerEmergencyLane {
    let calls = Calls()
    private let wedgeFirstRemove: Bool
    private let hasLiveGeneration: Bool
    private let generation = ContainerEmergencyGeneration(generation: 1, handleID: UUID())

    init(wedgeFirstRemove: Bool, hasLiveGeneration: Bool = true) {
        self.wedgeFirstRemove = wedgeFirstRemove
        self.hasLiveGeneration = hasLiveGeneration
    }

    nonisolated var kind: WorkspaceEngineKind { "test.wedgeable" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: generation.generation)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool {
        let call = calls.recordRemove()
        if wedgeFirstRemove, call == 1 {
            // The graceful stop that never comes back. Not cancellable in the real engine either.
            try? await Task.sleep(for: .seconds(3600))
        }
        return true
    }
    func isRunning(_ name: String) async -> Bool { true }
    func containerExists(_ name: String) async -> Bool { true }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: true, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }

    nonisolated func emergencyGeneration(name: String) -> ContainerEmergencyGeneration? {
        hasLiveGeneration ? generation : nil
    }
    nonisolated func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult { .failed("silent") }
    nonisolated func requestEmergencyStop(name: String, generation: ContainerEmergencyGeneration)
        -> Bool
    {
        calls.recordStopRequest()
        return true
    }
    nonisolated func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration, deadline: ContinuousClock.Instant
    ) async -> Bool { true }
    func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) -> Bool {
        calls.recordRetire(force: force)
        return true
    }
}

@Suite("Container removal deadline")
struct ContainerRemovalDeadlineTests {
    private static let naming = WorkspaceNaming(
        prefix: "acme", channelSuffix: "-beta",
        nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"])

    private func makeManager(_ engine: WedgeableEngine) -> ContainerWorkspaceManager {
        ContainerWorkspaceManager(
            engine: engine, naming: Self.naming, policy: { WorkspacePolicy() },
            removalDeadline: 0.2)
    }

    @Test("a healthy removal never touches the emergency lane", .timeLimit(.minutes(1)))
    func healthyRemovalIsUnchanged() async {
        let engine = WedgeableEngine(wedgeFirstRemove: false)
        let manager = makeManager(engine)
        let residue = await manager.teardown(SessionID(rawValue: "S1"))
        #expect(residue == nil)
        #expect(engine.calls.removeCount >= 1)
        #expect(engine.calls.stopRequestCount == 0)
        #expect(engine.calls.retireForces.isEmpty)
    }

    @Test("a wedged graceful stop falls back to the hard stop and the teardown completes",
        .timeLimit(.minutes(1)))
    func wedgedStopFallsBackToHardStop() async {
        let engine = WedgeableEngine(wedgeFirstRemove: true)
        let manager = makeManager(engine)
        let residue = await manager.teardown(SessionID(rawValue: "S1"))
        // The container is gone, so there is nothing to warn the user about.
        #expect(residue == nil)
        #expect(engine.calls.stopRequestCount == 1)
        // The hard stop completed in the fake, so the retire needs no force.
        #expect(engine.calls.retireForces == [false])
        // The wedged call plus the retry that only had the clone left to delete.
        #expect(engine.calls.removeCount == 2)
    }

    @Test("a wedged throwaway box is removed the same way", .timeLimit(.minutes(1)))
    func wedgedAgentContainerFallsBackToHardStop() async {
        let engine = WedgeableEngine(wedgeFirstRemove: true)
        let manager = makeManager(engine)
        let removed = await manager.removeAgentContainer(name: "scratch")
        #expect(removed)
        #expect(engine.calls.stopRequestCount == 1)
    }

    @Test("with no live generation to force, the wait is abandoned and the box is reported",
        .timeLimit(.minutes(1)))
    func unforceableWedgeIsReportedNotAwaited() async {
        let engine = WedgeableEngine(wedgeFirstRemove: true, hasLiveGeneration: false)
        let manager = makeManager(engine)
        let session = SessionID(rawValue: "S1")
        let residue = await manager.teardown(session)
        // Reported back so the archive path can warn, instead of hanging on it.
        #expect(residue != nil)
        #expect(engine.calls.stopRequestCount == 0)
        #expect(engine.calls.removeCount == 1)
    }
}
