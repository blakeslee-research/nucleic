import Foundation
import Testing

@testable import NucleicCore
#if canImport(Containerization)
// The engine's nested types (`ContainerEngine.ControlPlaneProbe`, `.Configuration`) are declared in
// the SDK target it moved to (C1 W5 move), which a file must import to name them.
import HydrangeaWorkspacesDarwin
#endif

/// The app's `WorkspaceHost` (C1 D5): one policy provider whose container fields are the container
/// settings' own, one delegate both managers share (removals forwarded, the VM eviction ranking bound
/// late), the guest contract that replaced `ContainerSpec`'s four guest-path statics, and the
/// construction paths the app, headless and hostd use.
@Suite("Workspace host (C1 D5)")
struct WorkspaceHostTests {
    private actor ControlEngine: ContainerWorkspaceEngine {
        nonisolated let localStorageRoot: URL? = URL(fileURLWithPath: "/tmp/host-control-store")
        nonisolated let kind: WorkspaceEngineKind = "test.control"
        private(set) var memoryPasses = 0
        func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
        func reconcileDisk(keep: WorkspaceKeepSet) async {}
        func reclaimMemoryNow() async { memoryPasses += 1 }
        func stopAllForRelocation() async {}
        func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
            WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 0)
        }
        func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
            throw CancellationError()
        }
        func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
            async -> (exitCode: Int32, output: String)? { nil }
        func stop(name: String) async {}
        func restart(name: String) async -> Bool { true }
        func remove(name: String) async -> Bool { true }
        func isRunning(_ name: String) async -> Bool { false }
        func containerExists(_ name: String) async -> Bool { false }
        func list() async -> [String] { [] }
        func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
        func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
        func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
        func resetNetwork() async {}
        func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
            WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
        }
        func removeDefaultRootfs() async {}
        func prefetchDefaultImage() async {}
        func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
    }

    @Test func controlForwardingKeepsFamilyScopeAndEngineStorage() async {
        func reclaim<H: WorkspaceHost>(_ host: H, _ families: WorkspaceFamilies) async {
            await host.reclaimMemoryNow(families)
        }
        let engine = ControlEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let host = NucleicWorkspaceHost(managing: manager, macVMManager: nil)
        #expect(host.storageRoots(.containers) == [engine.localStorageRoot!])
        #expect(host.storageRoots(.vms).isEmpty)
        await reclaim(host, .vms)
        #expect(await engine.memoryPasses == 0)
        await reclaim(host, .containers)
        #expect(await engine.memoryPasses == 1)
        #expect(await host.checkImageUpdate(.vms) == .idle)
        #expect(await host.checkImageUpdate(.containers) == .upToDate)
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func append(_ name: String) { lock.withLock { names.append(name) } }
        var values: [String] { lock.withLock { names } }
    }

    /// The single provider is the VM settings applied over the container settings, so every
    /// container field a container manager or engine reads is unchanged.
    @Test func policyKeepsTheContainerSettingsFields() {
        let host = NucleicWorkspaceHost()
        let policy = host.currentPolicy()
        let container = ContainerServiceSettings.workspacePolicy()
        #expect(policy == MacVMSettings.workspacePolicy())
        #expect(policy.lifecycle.defaultIdleTimeout == container.lifecycle.defaultIdleTimeout)
        #expect(policy.resources.sizes[.sessionContainer] == container.resources.sizes[.sessionContainer])
        #expect(policy.resources.sizes[.controlContainer] == container.resources.sizes[.controlContainer])
        #expect(policy.resources.perExecMemoryCapBytes == container.resources.perExecMemoryCapBytes)
        #expect(policy.memory == container.memory)
        #expect(policy.images == container.images)
        #expect(policy.gate == container.gate)
        #expect(host.policyProvider() == policy)
    }

    @Test func hostSuppliesNucleicValues() {
        let host = NucleicWorkspaceHost()
        #expect(host.naming == .nucleic)
        #expect(host.guestContract == .nucleic)
        #expect(host.provisioner is NucleicWorkspaceProvisioner)
        #expect(host.spawnTimeouts is NucleicSpawnTimeoutSource)
    }

    /// The four retired statics' bytes, now only in the guest contract.
    @Test func guestContractCarriesTheRetiredStaticsBytes() {
        let contract = WorkspaceGuestContract.nucleic
        #expect(contract.control == WorkspaceGuestContract.nucleicControl)
        #expect(contract.proxy == WorkspaceGuestContract.nucleicProxy)
        #expect(WorkspaceGuestContract.nucleicControl.guestPath == "/run/nucleic/control.sock")
        #expect(WorkspaceGuestContract.nucleicControl.bridgePort == 9099)
        #expect(WorkspaceGuestContract.nucleicProxy.guestPath == "/run/nucleic/proxy.sock")
        #expect(WorkspaceGuestContract.nucleicProxy.bridgePort == 9098)
        #expect(WorkspaceGuestContract.nucleicProxy.bridgeEnvPrefix
            == "NUCLEIC_PROXY_BRIDGE_PORT=9098 NUCLEIC_PROXY_BRIDGE_SOCKET=/run/nucleic/proxy.sock ")
        #expect(contract.controlBridgeGuestPath == "/opt/nucleic/control-bridge.js")
        #expect(contract.vmAgentPort == 2035)
    }

    @Test func delegateForwardsRemovalsAndBindsTheRankingLate() async {
        let removed = Recorder()
        let host = NucleicWorkspaceHost(onSharedWorkspaceRemoved: { removed.append($0) })
        let delegate: any WorkspaceHostDelegate = host.delegate
        await delegate.sharedWorkspaceRemoved("nucleic-control")
        #expect(removed.values == ["nucleic-control"])

        // Until the store binds its ranking the VM manager installs none (a boot at the ceiling
        // fails at once, as before the store wired it).
        #expect(!delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["a"]) == [])
        host.hostDelegate.bindEvictionRanking { names in names.filter { $0 != "busy" } }
        #expect(delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["busy", "done"]) == ["done"])
        // A copy of the host shares the delegate.
        let copy = host
        #expect(copy.hostDelegate === host.hostDelegate)
    }

    /// Explicit-role builders produce the same spec the legacy builder did.
    @Test func explicitBuildersMatchTheLegacyMapping() {
        let explicit = ContainerSpec(
            name: ContainerManager.sharedControlContainerName, image: "i", mounts: [], workdir: "/w",
            env: [:], idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h",
            role: .controlContainer,
            relayedSockets: [.control(hostPath: "/tmp/c.sock"), .proxy(hostPath: "/tmp/p.sock")],
            extensions: .nucleic(installGitInterceptor: true, installCloudflared: false))
        #expect(explicit.controlSocketHostPath == "/tmp/c.sock")
        #expect(explicit.proxySocketHostPath == "/tmp/p.sock")
        #expect(explicit.installGitInterceptor)
        #expect(!explicit.installCloudflared)
        #expect(WorkspaceExtensions.nucleic() == WorkspaceExtensions())
    }

    #if canImport(Containerization)
    @Test func containerConstructionGoesThroughTheHost() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NucleicWorkspaceHost()
        let engine = host.containerEngine(storageRoot: root)
        #expect(engine.localStorageRoot == root)
        #expect(host.gateAttachment(for: engine) is NucleicKernelGateAttachment)
        let configuration = ContainerEngine.Configuration.nucleic(storageRoot: root, host: host)
        #expect(configuration.naming == host.naming)
        #expect(configuration.guestContract == host.guestContract)
        #expect(configuration.policy() == host.currentPolicy())
        #expect(configuration.gate is HydrangeaGateCoordinator)
        let manager = host.containerManager(engine: engine)
        #expect(manager.naming == .nucleic)
    }
    #endif

    #if os(macOS)
    @Test func vmManagersShareTheHostDelegate() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-vm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NucleicWorkspaceHost()
        let manager = host.macVMManager(engine: host.macVMEngine(storageRoot: root))
        #expect(manager.workspaceHostDelegate === host.hostDelegate)
        // The shim builds through a fresh host, so a store built over it still binds its ranking.
        #expect(MacVMManager(engine: MacVMEngine(storageRoot: root)).workspaceHostDelegate != nil)
        // A manager built on the designated init with no delegate has none to bind.
        #expect(MacVMManager(
            engine: MacVMEngine(storageRoot: root), naming: .nucleic,
            policy: { WorkspacePolicy() }).workspaceHostDelegate == nil)
        let configuration = MacVMEngine.Configuration.nucleic(storageRoot: root, host: host)
        #expect(configuration.policy() == host.currentPolicy())
        #expect(configuration.activityReason == "Nucleic macOS VM running")
    }
    #endif

    /// The store's host (C1 D6) with no managers wired (tests, host-only setups): every lifecycle
    /// call is the no-op the store's `containerManager?` / `macVMManager?` calls were.
    @Test func hostOverNoManagersDoesNothing() async {
        let host = NucleicWorkspaceHost(managing: nil, macVMManager: nil)
        let owner = SessionID.generate()
        #expect(host.containerWorkspaces == nil && host.vmWorkspaces == nil)
        #expect(await host.teardown(owner: owner, in: .all, waitForActive: false).isEmpty)
        #expect(await host.inventory(.all) == WorkspaceInventory())
        await host.reconcile(keep: WorkspaceOwnerKeep(containers: [owner], vms: [owner]))
        await host.reclaim(.all, keep: [], scratchRetention: nil)
        await host.stopAllForRelocation(.all)
        await host.prefetch()
        #expect(await host.pin(owner).kind == .pin)
        await host.releasePins(of: owner)
        // No managers: no VM class and no container count, exactly the old profile.
        let profile = await host.environmentProfile(inputs: WorkspaceEnvironmentInputs(
            servesMacVMs: true, servesLinuxVMs: true, countsContainers: true, nativeArch: "arm64",
            memory: .low, cpuCores: 4))
        #expect(profile == AppStore.environmentProfile(
            admission: nil, servesMacVMs: true, servesLinuxVMs: true, runningContainers: nil,
            nativeArch: "arm64", memory: .low, cpuCores: 4))
    }

    @Test func controlHostWithoutManagersPreservesEmptyReadouts() async throws {
        let host = NucleicWorkspaceHost(managing: nil, macVMManager: nil)
        #expect(host.storageRoots(.all).isEmpty)
        #expect(await host.controlContainers(.containers).isEmpty)
        #expect(await host.controlContainerUsages(.containers, of: nil).isEmpty)
        #expect(await host.baseMaintenanceVM(.vms) == nil)
        #expect(await host.baseProgress(.vms) == nil)
        #expect(await host.baseStatus(.vms) == nil)
        #expect(await host.captureScreen(.vms, name: "missing") == nil)
        #expect(await host.backgroundLog(.vms, name: "missing").isEmpty)
        #expect(try await host.installPackages(.vms, name: "missing", packageIDs: []).isEmpty)
        // A family outside the requested operation never reaches a manager.
        #expect(await host.checkImageUpdate(.vms) == .idle)
        #expect(await host.controlContainers(.vms).isEmpty)
        await host.restartShared(.vms)
        await host.stop(.containers, name: "missing")
    }

    #if os(Linux)
    @Test func linuxUsesPortableContainerPolicyAndHostNaming() async {
        let host = NucleicWorkspaceHost()
        let manager: ContainerWorkspaceManager = host.containerManager()
        #expect(manager.naming == .nucleic)
        #expect(manager.nucleicHostDelegate === host.hostDelegate)
        let managing = NucleicWorkspaceHost(managing: manager, macVMManager: nil)
        #expect(managing.hostDelegate === host.hostDelegate)
        #expect(managing.storageRoots(.containers).isEmpty)
        #expect(await managing.inventory(.containers).containers.isEmpty)
        #expect(await managing.controlContainers(.containers).isEmpty)
        #expect(await managing.checkImageUpdate(.containers) == .idle)
    }
    #endif

    #if canImport(Containerization)
    /// The store's host adopts the delegate and gate coordinator of the managers a host built.
    @Test func hostOverManagersSharesTheirDelegateAndGate() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-managing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NucleicWorkspaceHost()
        let manager = host.containerManager(engine: host.containerEngine(storageRoot: root))
        let store = NucleicWorkspaceHost(managing: manager, macVMManager: nil)
        #expect(store.hostDelegate === host.hostDelegate)
        #expect(store.gateCoordinator === host.gateCoordinator)
        #expect(store.containerWorkspaces === manager)
    }
    #endif

    /// The routing requirements (C1 X1) with no managers: no `.vm` provider and no gate transport.
    @Test func routingWithoutManagersServesNothing() async {
        let host = NucleicWorkspaceHost(managing: nil, macVMManager: nil)
        #expect(host.vmExecProvider() == nil)
        #expect(await host.gateTransport(.containers, name: "missing") == nil)
        #expect(host.macOSBaseImageHost(.vms) == nil)
        #expect(host.baseImageProvisioner(.vms) == nil)
        #if os(macOS)
        #expect(host.macOSBaseImageBranding == MacVMEngine.baseImageBranding)
        #else
        #expect(host.macOSBaseImageBranding == nil)
        #endif
    }

    #if os(macOS)
    /// Over a VM manager the host serves `.vm` (A2 P6) and the base pipeline's inputs (M3), for the
    /// VM family only.
    @Test func routingOverAVMManagerServesTheVMFamily() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-host-routing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let builder = NucleicWorkspaceHost()
        let manager = builder.macVMManager(engine: builder.macVMEngine(storageRoot: root))
        let host = NucleicWorkspaceHost(managing: nil, macVMManager: manager)
        #expect(host.vmExecProvider() is MacVMWorkspaceExecProvider)
        #expect(host.macOSBaseImageHost(.vms) is NucleicMacOSBaseImageHost)
        #expect(host.macOSBaseImageHost(.containers) == nil)
        #expect(host.baseImageProvisioner(.vms) is NucleicVMBaseImageProvisioner)
        #expect(host.baseImageProvisioner(.containers) == nil)
    }
    #endif
}
