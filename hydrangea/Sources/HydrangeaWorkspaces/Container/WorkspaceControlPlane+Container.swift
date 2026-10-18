import Foundation

/// A containerized run's container and control plane brought up in the engine's required order
/// (C1 plan §5.2), shared by every caller so the sequencing cannot drift:
///
///   • ``WorkspaceControlChannelOrder/relayAfterStart`` (Virtualization vsock, cloud-hypervisor
///     hybrid vsock): create and start the container FIRST, because the engine relays the control
///     unix socket into the guest at create, then bind the endpoint on that relayed socket and
///     assert it is actually listening.
///   • ``WorkspaceControlChannelOrder/bindBeforeStart`` (wslc): bind the endpoint on the session's
///     guest-facing gateway FIRST, bake it into the spec's env under the image's own names, THEN
///     create and start.
///
/// Either way the agent-side contract is identical: inside the guest the control endpoint is the
/// guest contract's loopback bridge port.
extension WorkspaceControlPlane {
    /// What a container bring-up produced.
    public struct Ready: Sendable {
        /// The (logical) container name `ensureRunning` returned.
        public let containerName: String
        /// The relayed control socket's host path under the relay order (host-side shell events
        /// post here); `nil` under the bind-first order and when nothing was bound.
        public let hostShellSocketPath: String?

        public init(containerName: String, hostShellSocketPath: String?) {
            self.containerName = containerName
            self.hostShellSocketPath = hostShellSocketPath
        }
    }

    /// Why a container bring-up's control plane could not be reached. ``message`` is the wording a
    /// caller surfaces as its retryable spawn failure.
    public enum BringUpFailure: Error, Sendable, Equatable {
        /// Bind-first order: the engine reported no session gateway.
        case noGateway
        /// Bind-first order: the endpoint bound no port.
        case unboundPort
        /// Relay order: the spec relays no control socket (a silent fallback would leave the agent
        /// with no tools, so it fails loudly).
        case noControlSocket
        /// Relay order: the bind did not take on the relayed socket at `path`.
        case notListening(path: String)

        public var message: String {
            switch self {
            case .noGateway:
                return "no sandbox session gateway (control endpoint unreachable)"
            case .unboundPort:
                return "approval server did not bind a port (control endpoint unreachable)"
            case .noControlSocket:
                return "containerized run has no control socket — the vsock control plane is mandatory"
            case .notListening(let path):
                return "approval control socket \(path) is not listening "
                    + "(control endpoint unreachable)"
            }
        }
    }

    /// Bring `spec`'s container up and bind `binding` to its control channel in `order`.
    ///
    /// `binding == nil`, or an endpoint its binder does not serve, skips control-plane binding and
    /// only brings the container up. `gatewayEnvironment` names the bound gateway endpoint in the
    /// create-time env (bind-first order only; the names are the image's). `ensureRunning` starts
    /// the container and returns its logical name; `sessionHostGateway` is the engine's
    /// guest-facing gateway (bind-first order only).
    ///
    /// - Throws: a ``BringUpFailure`` when the control plane is unreachable, else whatever the
    ///   binder or `ensureRunning` throws.
    public static func bringUp(
        _ spec: ContainerSpec, order: WorkspaceControlChannelOrder,
        binding: WorkspaceEndpointBinding?,
        gatewayEnvironment: (_ host: String, _ port: UInt16) -> [String: String],
        ensureRunning: (ContainerSpec) async throws -> String,
        sessionHostGateway: () async throws -> String?
    ) async throws -> Ready {
        var binding = binding
        if let endpoint = binding, !(await endpoint.isServed()) { binding = nil }
        switch order {
        case .bindBeforeStart:
            var spec = spec
            if let binding {
                guard let gateway = try await sessionHostGateway() else {
                    throw BringUpFailure.noGateway
                }
                let bound = try await binding.bind(to: .tcp(host: gateway, port: 0))
                guard case .tcp(_, let tcpPort) = bound, tcpPort != 0 else {
                    throw BringUpFailure.unboundPort
                }
                spec = spec.withEnvironment(merging: gatewayEnvironment(gateway, tcpPort))
            }
            let name = try await ensureRunning(spec)
            return Ready(containerName: name, hostShellSocketPath: nil)
        case .relayAfterStart:
            let name = try await ensureRunning(spec)
            guard let binding else {
                return Ready(containerName: name, hostShellSocketPath: nil)
            }
            // Every containerized session spec carries a control socket here. A spec without one
            // would silently fall back to a TCP endpoint the guest can't reach — enforce the
            // invariant loudly instead.
            guard
                let controlSock = spec.relayedSocket(
                    named: WorkspaceGuestContract.controlSocketName)?.hostPath
            else {
                throw BringUpFailure.noControlSocket
            }
            _ = try await binding.bind(to: .unixSocket(hostPath: controlSock))
            // Assert it is actually listening. A desynced or unbound socket would otherwise surface
            // only as the CLI's opaque "no tools", and, because the endpoint is shared by the whole
            // container, poison every session in the box. Fail the run loudly and retryably.
            guard await binding.isListening(on: .unixSocket(hostPath: controlSock)) else {
                throw BringUpFailure.notListening(path: controlSock)
            }
            return Ready(containerName: name, hostShellSocketPath: controlSock)
        }
    }
}
