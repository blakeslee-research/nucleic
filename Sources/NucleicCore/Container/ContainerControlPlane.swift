import Foundation

/// Brings a containerized run's container + control plane up in the platform's required
/// ORDER (docs/WINDOWS_PORT.md §5), shared by every backend so the sequencing can't drift:
///
///   • macOS (vsock relay): create/start the container FIRST — the engine relays the control
///     unix socket into the guest at create — then bind the approval server on that relayed
///     socket and assert it is actually listening.
///   • Windows (gateway TCP): bind the approval server on the wslc session's WSL-facing
///     gateway FIRST, bake the endpoint into the spec env (`NUCLEIC_CONTROL_HOST`/`PORT`,
///     read by the in-guest bridge at container create), THEN create/start.
///
/// Either way the agent-side contract is identical: inside the guest, the control endpoint
/// is loopback `WorkspaceGuestContract.nucleicControl.bridgePort`, served by the supervised bridge.
///
/// The sequencing itself is the SDK's (`WorkspaceControlPlane.bringUp(_:order:…)`, C1 D6/X1); this
/// name stays for every call site, and the extension below supplies the product's order, the
/// bridge's env names, the manager and the `BackendError` wording.
public typealias ContainerControlPlane = WorkspaceControlPlane

extension WorkspaceControlPlane {
    /// `server == nil` (no approval registry for this run) skips control-plane binding and
    /// just brings the container up — the pre-existing behavior of the registry-less paths.
    public static func bringUp(
        spec: ContainerSpec, manager: ContainerManager, server: MCPApprovalServer?
    ) async throws -> Ready {
        try await bringUp(
            spec: spec, manager: manager,
            binding: server.map {
                WorkspaceEndpointBinding(
                    binder: ApprovalServerBinder(server: $0), endpoint: ApprovalServerBinder.endpoint)
            })
    }

    /// The same bring-up with the control-socket bind behind the SDK's endpoint binder (C1 plan
    /// §5.2): the binder is whoever serves the run's tool endpoint, so D1 swaps only the binder.
    /// `binding == nil`, or an endpoint its binder does not serve, skips control-plane binding.
    /// An unreachable control plane throws `BackendError.spawnFailed` with the SDK's wording.
    public static func bringUp(
        spec: ContainerSpec, manager: ContainerManager, binding: WorkspaceEndpointBinding?
    ) async throws -> Ready {
        do {
            return try await bringUp(
                spec, order: productControlChannelOrder, binding: binding,
                gatewayEnvironment: { gateway, port in
                    [
                        "NUCLEIC_CONTROL_HOST": gateway,
                        "NUCLEIC_CONTROL_PORT": String(port),
                    ]
                },
                ensureRunning: { try await manager.ensureRunning($0).name },
                sessionHostGateway: { try await manager.sessionHostGateway() })
        } catch let failure as BringUpFailure {
            throw BackendError.spawnFailed(failure.message)
        }
    }

    /// The product's control-channel order: Windows binds the gateway endpoint before create (the
    /// wslc bridge reads it from create-time env); every other platform relays after start.
    static var productControlChannelOrder: WorkspaceControlChannelOrder {
        #if os(Windows)
        .bindBeforeStart
        #else
        .relayAfterStart
        #endif
    }
}

/// One approval server as an endpoint binder: the bind ``ContainerControlPlane`` always did, now
/// behind the SDK protocol. It serves whichever endpoint it is asked for, because the caller already
/// resolved the run's server; the app's per-lease binder (`NucleicEndpointBinder`) resolves through
/// the tool endpoint and delegates here.
struct ApprovalServerBinder: WorkspaceEndpointBinder {
    /// The endpoint a caller that already holds its server binds under.
    static let endpoint = WorkspaceEndpointRef(token: "")

    let server: MCPApprovalServer

    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        switch channel {
        case .unixSocket(let path):
            return .unixSocket(hostPath: try await server.start(unixSocketPath: path))
        case .tcp(let host, _):
            return .tcp(host: host, port: try await server.start(host: host))
        }
    }

    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    {
        switch channel {
        case .unixSocket(let path): return await server.isUnixSocketListening(atPath: path)
        case .tcp(_, let port): return port != 0
        }
    }
}
