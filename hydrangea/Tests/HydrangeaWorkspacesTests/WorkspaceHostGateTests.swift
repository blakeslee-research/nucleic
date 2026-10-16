import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The host-owned gate coordinator (C1 D6) and the VM readout fields the Darwin engine's registry
/// rows alias onto `VMEntry`.
@Suite("Workspace host gate and VM readouts (C1 D6)")
struct WorkspaceHostGateTests {
    private struct Transport: HydrangeaGateTransport {
        let generationID: String
        func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
            HydrangeaGateApplyResult(supported: true, registeredSubjects: 0, mode: plan.mode.rawValue)
        }
        func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {}
    }

    /// A host with every required member and nothing else, so the gate members take the defaults
    /// unless `coordinator` is set.
    private struct Host: WorkspaceHost {
        let coordinator: HydrangeaGateCoordinator?
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
        var kernelGateCoordinator: HydrangeaGateCoordinator? { coordinator }
    }

    private struct BareHost: WorkspaceHost {
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
    }

    private struct NoDelegate: WorkspaceHostDelegate {}

    /// An engine whose only live behaviour is a gate transport for every name.
    private struct GatedEngine: ContainerWorkspaceEngine {
        var kind: WorkspaceEngineKind { "test.gated" }
        func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
        func reconcileDisk(keep: WorkspaceKeepSet) async {}
        func reclaimMemoryNow() async {}
        func stopAllForRelocation() async {}
        func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
            WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 0)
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
        func gateTransport(name: String) async -> (any HydrangeaGateTransport)? {
            Transport(generationID: "g-\(name)")
        }
    }

    @Test("a host without a coordinator attaches nothing")
    func noCoordinatorNoAttachment() {
        #expect(BareHost().kernelGateCoordinator == nil)
        #expect(BareHost().gateAttachment(for: GatedEngine()) == nil)
        #expect(Host(coordinator: nil).gateAttachment(for: GatedEngine()) == nil)
    }

    @Test("a host's coordinator receives the containers its engines start")
    func ownedCoordinatorReceivesStarts() async throws {
        let coordinator = HydrangeaGateCoordinator(
            naming: WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: []),
            policy: { WorkspacePolicy() })
        let host = Host(coordinator: coordinator)
        #expect(host.kernelGateCoordinator === coordinator)
        let attachment = try #require(
            host.gateAttachment(for: GatedEngine()) as? HydrangeaGateEngineAttachment)
        #expect(attachment.coordinator === coordinator)

        #expect(await coordinator.status(container: "acme-phys") == nil)
        let spec = ContainerSpec(
            name: "acme-box", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        await attachment.containerStarted(spec, physicalName: "acme-phys")
        #expect(await coordinator.status(container: "acme-phys") != nil)
        #expect(await coordinator.statusByLogicalName()["acme-box"] != nil)
    }

    @Test("registry flags derive the state, and the state derives the flags")
    func vmEntryFlagsAndState() {
        #expect(VMEntry(name: "a", ipAddress: nil, booting: true).state == .booting)
        #expect(VMEntry(name: "a", ipAddress: nil, paused: true, resuming: true).state == .booting)
        #expect(VMEntry(name: "a", ipAddress: nil, paused: true).state == .suspended)
        #expect(VMEntry(name: "a", ipAddress: nil, paused: true, suspendedToDisk: true).state
            == .suspended)
        #expect(VMEntry(name: "a", ipAddress: "192.168.64.2").state == .running)

        let linux = VMEntry(name: "b", ipAddress: "10.0.0.2", os: .linux)
        #expect(linux.os == .linux)
        #expect(linux.guestOS == .linux)
        #expect(linux.ipAddress == "10.0.0.2")
        #expect(linux.owner == nil)
        #expect(VMEntry(name: "c", ipAddress: nil).os == .macOS)

        let booting = VMEntry(name: "d", guestOS: .linux, state: .booting)
        #expect(booting.booting && !booting.paused && booting.ipAddress == nil)
        let suspended = VMEntry(name: "d", guestOS: .linux, state: .suspended)
        #expect(suspended.paused && !suspended.booting && !suspended.suspendedToDisk)
        #expect(VMEntry(name: "d", guestOS: .linux, state: .booting)
            == VMEntry(name: "d", ipAddress: nil, os: .linux, booting: true))
        #expect(VMEntry(name: "d", guestOS: .linux, state: .running)
            == VMEntry(name: "d", ipAddress: nil, os: .linux))
    }
}
