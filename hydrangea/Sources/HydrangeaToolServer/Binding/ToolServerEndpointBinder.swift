import Foundation
import HydrangeaWorkspaces

/// The workspace side's endpoint binder over a ``ToolEndpointServer`` (C1 plan §5.2): what D1 swaps
/// in for an embedding app's own binder. A workspace's relayed control socket becomes one more
/// listener on the same token-multiplexed server, held for as long as a lease that bound it lives.
///
/// TCP channels (a guest that reaches the host over a gateway) are not served yet: the shell-only
/// rung and the Unix-socket relays have no use for them, and a gateway-facing bind needs the guest's
/// address policy, which arrives with the engines that need it.
public struct ToolServerEndpointBinder: WorkspaceEndpointBinder {
    public let server: ToolEndpointServer

    public init(server: ToolEndpointServer) {
        self.server = server
    }

    public func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool {
        await server.hasLease(token: endpoint.token)
    }

    public func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel)
        async throws -> WorkspaceControlChannel
    {
        switch channel {
        case .unixSocket(let hostPath):
            return .unixSocket(
                hostPath: try await server.bind(token: endpoint.token, unixSocketPath: hostPath))
        case .tcp:
            throw ToolServerEndpointBinderError.tcpChannelsUnsupported
        }
    }

    public func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel)
        async -> Bool
    {
        guard await server.hasLease(token: endpoint.token) else { return false }
        switch channel {
        case .unixSocket(let hostPath): return await server.isListening(unixSocketPath: hostPath)
        case .tcp: return false
        }
    }

    public func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {
        await server.noteHostShellSocket(token: endpoint.token, path: path)
    }
}

public enum ToolServerEndpointBinderError: Error, Sendable, Equatable {
    /// A `.tcp` control channel: not served by this binder yet.
    case tcpChannelsUnsupported
}
