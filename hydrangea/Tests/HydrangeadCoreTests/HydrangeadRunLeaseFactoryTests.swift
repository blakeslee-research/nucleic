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

    private actor RecordingProvider: WorkspaceExecProvider {
        var specs: [WorkspaceSpec] = []
        func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
                     kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
            specs.append(spec)
            return WorkspaceLease(workspace: .init(name: "guest", workspaceClass: spec.workspaceClass),
                physicalName: "physical", generation: 1, owner: owner,
                ownerGeneration: ownerGeneration, acquiredAt: Date())
        }
        func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
            throw WorkspaceExecError.unknownLease
        }
        func release(_ lease: WorkspaceLease) async {}
        func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
            -> WorkspaceRunAttachment? { nil }
        func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
    }

    private static let session = SessionID(rawValue: "A1B2C3D4-0000-4000-8000-0000000000C3")

    private static func offer(_ workspaceClass: WorkspaceClass) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: session, ownerGeneration: 5,
            spec: WorkspaceLeaseSpec(
                workspaceClass: workspaceClass.rawValue, architectures: [], logicalName: "agent-run"))
    }

    private static func configuration(
        serve: [WorkspaceClass], servesRuns: Bool, runtime: String = "/tmp/c3-run"
    ) -> HydrangeadConfiguration {
        var configuration = HydrangeadConfiguration(runtimeDirectory: runtime)
        configuration.leases = .init(serve: serve, servesRuns: servesRuns)
        return configuration
    }

    @Test func aResolverProducedSpecBuildsEveryRunBackend() async throws {
        let (daemon, configuration, root) = HydrangeadSessionTests.daemon(agents: try FakeAgents.Directory(), executables: [:])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let provider = RecordingProvider()
        let lending = try #require(HydrangeadLeaseLending.compose(
            configuration: Self.configuration(serve: [.sessionContainer], servesRuns: true),
            containers: provider))
        let request = Self.offer(.sessionContainer)
        let (lease, resolution) = try await lending.server.acquire(request, adopting: nil)

        // The spec the grantor handed its provider is the one with the channel, not a hand-built one.
        let held = await provider.specs
        #expect(held.count == 1)
        guard case .container(let container) = try #require(held.first) else {
            Issue.record("not a container"); return
        }
        let control = try #require(container.relayedSocket(named: WorkspaceGuestContract.controlSocketName))
        #expect(control.hostPath == "/tmp/c3-run/ws/\(container.name).sock")
        #expect(container.agentHomeStaging == "/run/hydrangea/agent-home-staging")
        #expect(container.agentHomeWritable == "/run/hydrangea/agent-home")
        #expect(resolution.spec.workspaceClass == .sessionContainer)

        let factory = HydrangeadRunLeaseFactory(host: daemon.backendHostFactory,
                                               guestBridgePort: lending.guestBridgePort)
        #expect(lending.guestBridgePort == configuration.workspaces.controlBridgePort)
        let peer = RunLeasePeer(send: { _ in })
        for backend in HydrangeadPluginRegistry.allBackends {
            let made = try await factory.makeBackend(backend, lease: lease, specification: resolution.spec,
                                                     workspaces: daemon.workspaces, peer: peer)
            #expect(made.capabilities.nativeResume)
        }
        await peer.close()
    }

    @Test func aDefaultConfigurationLendsNothing() {
        let provider = RecordingProvider()
        #expect(HydrangeadConfiguration(runtimeDirectory: "/tmp/c3-run").leases == .init())
        #expect(HydrangeadLeaseLending.compose(
            configuration: HydrangeadConfiguration(runtimeDirectory: "/tmp/c3-run"),
            containers: provider) == nil)
        // Named classes with no container provider (the shell-only rung), and VM classes (no
        // provider here), lend nothing either: the node would advertise what it refuses.
        #expect(HydrangeadLeaseLending.compose(
            configuration: Self.configuration(serve: [.sessionContainer], servesRuns: true),
            containers: nil) == nil)
        #expect(HydrangeadLeaseLending.compose(
            configuration: Self.configuration(serve: [.linuxVM, .macOSVM], servesRuns: true),
            containers: provider) == nil)
    }

    @Test func execOnlyLendingLeavesTheSpecUntouchedAndNeedsNoRunFactory() async throws {
        let provider = RecordingProvider()
        let lending = try #require(HydrangeadLeaseLending.compose(
            configuration: Self.configuration(serve: [.scratchContainer, .linuxVM], servesRuns: false),
            containers: provider))
        // The VM class was dropped; the container class is lent as plain exec.
        #expect(lending.classes == [.scratchContainer])
        _ = try await lending.server.acquire(Self.offer(.scratchContainer), adopting: nil)
        guard case .container(let container) = try #require(await provider.specs.first) else {
            Issue.record("not a container"); return
        }
        #expect(container.relayedSockets.isEmpty)
        #expect(container.agentHomeStaging.isEmpty && container.agentHomeWritable.isEmpty)
        #expect(container.role == .scratchContainer)
        // A class that is not lent is refused.
        await #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try await lending.server.acquire(Self.offer(.sessionContainer), adopting: nil)
        }
    }

    @Test func theLeasesSectionIsOptionalAndValidated() throws {
        let absent = try HydrangeadConfigurationTests.decode(#"{"version":1}"#)
        #expect(absent.leases.serve.isEmpty && !absent.leases.servesRuns)
        #expect(absent.leases.guestBridgePort == nil)
        let full = try HydrangeadConfigurationTests.decode(
            #"{"version":1,"leases":{"serve":["sessionContainer"],"guestBridgePort":9100,"servesRuns":true}}"#)
        #expect(full.leases == .init(serve: [.sessionContainer], guestBridgePort: 9100, servesRuns: true))
        let empty = try HydrangeadConfigurationTests.decode(#"{"version":1,"leases":{}}"#)
        #expect(empty.leases == .init())
        #expect(throws: HydrangeadConfigurationError.invalid("leases.serve", "host")) {
            _ = try HydrangeadConfigurationTests.decode(#"{"version":1,"leases":{"serve":["host"]}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("leases.guestBridgePort", "0")) {
            _ = try HydrangeadConfigurationTests.decode(#"{"version":1,"leases":{"guestBridgePort":0}}"#)
        }
        let round = try JSONDecoder().decode(
            HydrangeadConfiguration.self, from: try JSONEncoder().encode(full))
        #expect(round == full)
    }
}
