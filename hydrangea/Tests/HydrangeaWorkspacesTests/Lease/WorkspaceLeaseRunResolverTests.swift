import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.21 / brief C3: the run-capable wrapper over the grantor's resolver.
@Suite("C5 run lease resolver: control socket, agent home, exec leases untouched")
struct WorkspaceLeaseRunResolverTests {
    private let session = SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001")
    private let directory = "/run/hydrangead/ws"

    private func policy(_ classes: Set<WorkspaceClass>) -> PolicyWorkspaceLeaseSpecResolver {
        PolicyWorkspaceLeaseSpecResolver(
            policy: { WorkspaceLeaseServePolicy(classes: classes) }, hostArchitecture: "arm64",
            defaults: .init(containerImage: "default-img"))
    }

    private func offer(
        _ workspaceClass: WorkspaceClass, name: String = "agent-box"
    ) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: session, ownerGeneration: 3,
            spec: WorkspaceLeaseSpec(
                workspaceClass: workspaceClass.rawValue, architectures: ["arm64"],
                logicalName: name, worktree: WorkspaceLeaseWorktree(
                    sessionID: session, projectUUID: UUID(), guestPath: "/work/tree")))
    }

    private func container(_ resolution: WorkspaceLeaseResolution) throws -> ContainerSpec {
        guard case .container(let spec) = resolution.spec else {
            Issue.record("not a container"); throw CancellationError()
        }
        return spec
    }

    @Test("a container run gets the control socket at <dir>/<hostedName>.sock and the agent home")
    func runGetsControlSocketAndAgentHome() async throws {
        let base = policy([.sessionContainer])
        let resolver = RunWorkspaceLeaseSpecResolver(base: base, socketDirectory: directory)
        let request = offer(.sessionContainer)
        let resolved = try await resolver.resolve(request.spec, for: request)
        let spec = try container(resolved)
        let hosted = WorkspaceLeaseNaming.hostedName(session: session, logicalName: "agent-box")
        #expect(spec.name == hosted)
        let control = try #require(spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName))
        #expect(control.hostPath == "\(directory)/\(hosted).sock")
        #expect(spec.relayedSockets.count == 1)
        #expect(spec.agentHomeStaging == "/run/hydrangea/agent-home-staging")
        #expect(spec.agentHomeWritable == "/run/hydrangea/agent-home")
        #expect(spec.role == .sessionContainer)

        // Nothing else moves: the base's image, caps, env, workdir and architecture carry through.
        let plain = try container(try await base.resolve(request.spec, for: request))
        #expect(spec.image == plain.image && spec.workdir == plain.workdir)
        #expect(spec.cpus == plain.cpus && spec.memoryGiB == plain.memoryGiB)
        #expect(spec.env == plain.env && spec.mounts == plain.mounts)
        #expect(spec.idleTimeout == plain.idleTimeout && spec.extensions == plain.extensions)
        let direct = try await base.resolve(request.spec, for: request)
        #expect(resolved.architecture == direct.architecture)
        #expect(resolved.guestWorktreePath == direct.guestWorktreePath)
    }

}
