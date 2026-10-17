import Foundation
import HydrangeaProtocol

// What the workspace-exec adapter (HydrangeaWorkspaceRuntime, C1 plan §5.1) drives for one family
// of workspaces: local leases (§1.6) plus the exec and the post-mortem a run needs. The portable
// managers implement it once they move (W5 for containers, D4/D6 for VMs); until then the embedding
// app adapts its own managers, and `VMEngineExecProvider` serves a VM engine directly.

/// Why a workspace could not be prepared or run in. The adapter's embedder maps these onto its own
/// error vocabulary; the descriptions keep today's wording where the app had one.
public enum WorkspaceExecError: Error, Equatable, CustomStringConvertible {
    /// The host serves no workspaces of this class (no container service, no VM service).
    case noProvider(WorkspaceClass)
    /// A provider was handed a spec it does not serve.
    case unsupportedSpec(WorkspaceClass)
    /// A container run whose spec relays no control socket while an endpoint is to be bound.
    case noControlSocket(workspace: String)
    /// The endpoint was bound but is not listening on the relayed socket.
    case notListening(path: String)
    /// The workspace class has no channel to the host's control endpoint yet (VM placements are
    /// exec-only in C1).
    case noControlChannel(WorkspaceClass)
    /// A launch or attach for a workspace this adapter holds no lease on (never prepared, or
    /// already released).
    case unknownLease

    public var description: String {
        switch self {
        case .noProvider(let workspaceClass):
            return "no \(Self.serviceName(workspaceClass)) service on this host"
        case .unsupportedSpec(let workspaceClass):
            return "this provider does not serve \(workspaceClass.rawValue) workspaces"
        case .noControlSocket:
            return "containerized run has no control socket — the vsock control plane is mandatory"
        case .notListening(let path):
            return "approval control socket \(path) is not listening (control endpoint unreachable)"
        case .noControlChannel(let workspaceClass):
            return "a \(workspaceClass.rawValue) workspace has no control endpoint channel yet"
        case .unknownLease:
            return "the workspace holds no lease (not prepared, or already released)"
        }
    }

    private static func serviceName(_ workspaceClass: WorkspaceClass) -> String {
        switch workspaceClass {
        case .host: return "host process"
        case .sessionContainer, .controlContainer, .scratchContainer: return "sandbox container"
        case .macOSVM: return "macOS VM"
        case .linuxVM: return "Linux VM"
        }
    }
}

extension WorkspaceSpec {
    /// The class a lease on this spec holds: the host, the container's role, or the guest's class.
    public var workspaceClass: WorkspaceClass {
        switch self {
        case .host: return .host
        case .container(let spec): return spec.role
        case .vm(let spec): return spec.workspaceClass
        }
    }
}

/// A prepared lease: the hold, plus what the run's tool endpoint was bound to.
public struct WorkspaceAcquisition: Sendable {
    public let lease: WorkspaceLease
    /// The relayed control socket's host path when the endpoint was bound to one (host-side shells
    /// post their events there); `nil` with no control plane.
    public let hostShellSocketPath: String?

    public init(lease: WorkspaceLease, hostShellSocketPath: String? = nil) {
        self.lease = lease
        self.hostShellSocketPath = hostShellSocketPath
    }
}

/// One family of workspaces as the exec adapter drives them.
public protocol WorkspaceExecProvider: WorkspaceLeasing {
    /// Bring the workspace up, bind `endpoint` (when given) in the engine's order, and hold it for
    /// `owner` with a `.run` lease. Defaulted: acquire, then ``WorkspaceControlPlane`` binds the
    /// relayed control socket (the relay-after-start order every engine but wslc has); a failed bind
    /// releases the lease again.
    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition
    /// Run `exec` in the workspace `lease` holds. The adapter has set the exec's attribution from
    /// the lease's owner.
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle
    /// Drop a run registration ``WorkspaceLeasing/attach(_:onLost:)`` returned. Idempotent; a late
    /// detach after the workspace was replaced is a no-op. Default: nothing to drop.
    func detach(_ attachment: WorkspaceRunAttachment) async
    /// Post-mortem input for an abnormal exit in `workspace`; `nil` when nothing could be probed.
    /// Keyed by identity rather than lease, because a run may be diagnosed after its release.
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis?
}

extension WorkspaceExecProvider {
    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition {
        let lease = try await acquire(spec, for: owner, ownerGeneration: ownerGeneration, kind: .run)
        do {
            let socket = try await WorkspaceControlPlane.bindAfterStart(spec, endpoint: endpoint)
            return WorkspaceAcquisition(lease: lease, hostShellSocketPath: socket)
        } catch {
            await release(lease)
            throw error
        }
    }

    public func detach(_ attachment: WorkspaceRunAttachment) async {}
}

/// The portable half of the control-plane bring-up (C1 plan §5.2) for engines that relay a host
/// socket into the guest after start. The bind-before-start order (wslc) stays with the embedder
/// until its engine moves (N1), because the guest reads that endpoint from create-time env whose
/// names are the image's.
public enum WorkspaceControlPlane {
    /// Bind `endpoint` to `spec`'s relayed control socket and assert it is listening. Returns the
    /// socket's host path, or `nil` when there is nothing to bind (no endpoint, an endpoint its
    /// binder does not serve, or a host workspace).
    ///
    /// - Throws: ``WorkspaceExecError/noControlSocket(workspace:)`` for a container spec without a
    ///   control socket (a silent fallback would leave the agent with no tools),
    ///   ``WorkspaceExecError/notListening(path:)`` when the bind did not take, and
    ///   ``WorkspaceExecError/noControlChannel(_:)`` for a VM, which has no channel to the host's
    ///   endpoint in C1.
    public static func bindAfterStart(_ spec: WorkspaceSpec, endpoint: WorkspaceEndpointBinding?)
        async throws -> String?
    {
        guard let endpoint, await endpoint.isServed() else { return nil }
        switch spec {
        case .host:
            return nil
        case .vm(let vm):
            throw WorkspaceExecError.noControlChannel(vm.workspaceClass)
        case .container(let container):
            guard
                let path = container.relayedSocket(
                    named: WorkspaceGuestContract.controlSocketName)?.hostPath
            else {
                throw WorkspaceExecError.noControlSocket(workspace: container.name)
            }
            let channel = try await endpoint.bind(to: .unixSocket(hostPath: path))
            guard await endpoint.isListening(on: channel) else {
                throw WorkspaceExecError.notListening(path: path)
            }
            return path
        }
    }
}
