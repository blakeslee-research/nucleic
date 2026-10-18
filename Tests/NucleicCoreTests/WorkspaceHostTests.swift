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
}
