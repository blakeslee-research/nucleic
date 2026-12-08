import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces
import HydrangeaWorkspaceRuntime
import Testing

@testable import HydrangeadCore

@Suite struct HydrangeadRunLeaseFactoryTests {
    @Test func buildsPluginsWithTheLeaseHostAndRefusesMissingControlChannel() async throws {
        let (daemon, configuration, root) = HydrangeadSessionTests.daemon(agents: try FakeAgents.Directory(), executables: [:])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let factory = HydrangeadRunLeaseFactory(host: daemon.backendHostFactory,
                                               guestBridgePort: configuration.workspaces.controlBridgePort)
        let lease = WorkspaceLease(workspace: .init(name: "run", workspaceClass: .sessionContainer),
            physicalName: "run", generation: 1, owner: .init(rawValue: "owner"), ownerGeneration: 7, acquiredAt: Date())
        let peer = RunLeasePeer(send: { _ in })
        await #expect(throws: WorkspaceExecError.self) {
            _ = try await factory.makeBackend(.claudeCode, lease: lease, specification: .host,
                                              workspaces: daemon.workspaces, peer: peer)
        }
        let spec = ContainerSpec(name: "run", image: "fake", mounts: [], workdir: "/work", env: [:],
            idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/home",
            relayedSockets: [.init(name: WorkspaceGuestContract.controlSocketName, hostPath: "/tmp/p11-test.sock")])
        for backend in HydrangeadPluginRegistry.allBackends {
            let made = try await factory.makeBackend(backend, lease: lease, specification: .container(spec),
                                                     workspaces: daemon.workspaces, peer: peer)
            #expect(made.capabilities.nativeResume)
        }
        await peer.close()
    }

    // MARK: C3: a resolver-produced spec carries the control channel

    private static func configuration(
        serve: [WorkspaceClass], servesRuns: Bool, runtime: String = "/tmp/c3-run"
    ) -> HydrangeadConfiguration {
        var configuration = HydrangeadConfiguration(runtimeDirectory: runtime)
        configuration.leases = .init(serve: serve, servesRuns: servesRuns)
        return configuration
    }

}
