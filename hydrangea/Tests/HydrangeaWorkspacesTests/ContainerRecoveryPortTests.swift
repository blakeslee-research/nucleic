import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// An engine with a retained emergency lane, the way the container manager sees one (C1 W5): only
/// the lane is real; the rest of the container protocol is inert.
private actor LaneEngine: ContainerEmergencyLane {
    private let live = ContainerEmergencyGeneration(generation: 3, handleID: UUID())
    private(set) var retired: [ContainerEmergencyGeneration] = []

    nonisolated var kind: WorkspaceEngineKind { "test.lane" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: live.generation)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool { true }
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
        name == "box" ? live : nil
    }
    nonisolated func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult {
        generation == live ? .failed("silent") : .staleGeneration
    }
    nonisolated func requestEmergencyStop(name: String, generation: ContainerEmergencyGeneration)
        -> Bool
    { generation == live }
    nonisolated func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration, deadline: ContinuousClock.Instant
    ) async -> Bool { generation == live }
    func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) -> Bool {
        retired.append(generation)
        return generation == live
    }
}

@Suite("Container recovery ports (C1 W5)")
struct ContainerRecoveryPortTests {
    @Test("an engine is found to carry an emergency lane through the container protocol")
    func emergencyLaneThroughTheProtocol() async throws {
        let engine: any ContainerWorkspaceEngine = LaneEngine()
        let lane = try #require(engine as? any ContainerEmergencyLane)
        let generation = try #require(lane.emergencyGeneration(name: "box"))
        #expect(generation.generation == 3)
        #expect(lane.emergencyGeneration(name: "other") == nil)
        let stale = ContainerEmergencyGeneration(generation: 3, handleID: UUID())
        guard case .failed = await lane.freshChannelPing(
            name: "box", generation: generation, deadline: .seconds(1))
        else { Issue.record("live generation should fail its ping"); return }
        guard case .staleGeneration = await lane.freshChannelPing(
            name: "box", generation: stale, deadline: .seconds(1))
        else { Issue.record("another handle is a stale generation"); return }
        #expect(lane.requestEmergencyStop(name: "box", generation: generation))
        #expect(!lane.requestEmergencyStop(name: "box", generation: stale))
        #expect(await lane.retireEmergencyGeneration(name: "box", generation: generation, force: false))
        #expect(await lane.restart(name: "box"))
    }

    @Test("the cancelling timeout returns the value in time and nil past the deadline")
    func cancellingTimeout() async {
        let fast: Int? = await withCancellingTimeout(5) { 7 }
        #expect(fast == 7)
        let slow: Int? = await withCancellingTimeout(0.05) {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return 1
        }
        #expect(slow == nil)
        let unbounded: Int? = await withCancellingTimeout(0) { 2 }
        #expect(unbounded == 2)
    }

    @Test("recovery values keep their shapes")
    func recoveryValues() {
        let generation = ContainerEmergencyGeneration(generation: 1, handleID: UUID())
        let registration = ContainerAttachedRunRegistration(
            id: UUID(), containerName: "box", generation: generation)
        #expect(registration.generation == generation)
        let record = ContainerTurnActivityRecord(
            activityEpoch: 2, rawOutputAtNanos: 1, decodedEventAtNanos: nil,
            pendingControlAtNanos: nil, modelStreamOpenAtNanos: nil, lastEvent: .rawOutput,
            expectedActivity: .decodedEvent, silenceOnsetNanos: 5, leaseExhaustedAtNanos: 9)
        #expect(record.lastEvent.rawValue == "rawOutput" && record.expectedActivity == .decodedEvent)
        let event = ContainerSpawnTimeoutEvent(
            attemptID: UUID(), containerName: "box", generation: 1, phase: "dialing",
            occurredAt: Date(timeIntervalSince1970: 0))
        #expect(event.phase == "dialing" && event.generation == 1)
        #expect(
            WorkspaceInventoryEntry(logicalName: "a", physicalName: "b", running: true)
                == WorkspaceInventoryEntry(logicalName: "a", physicalName: "b", running: true))
    }
}
