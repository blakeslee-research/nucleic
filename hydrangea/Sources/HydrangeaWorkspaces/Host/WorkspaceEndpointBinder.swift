import Foundation

// The tool-endpoint control-socket bind (C1 plan §5.2). The workspace side never sees a server type:
// it asks a binder to bind the run's endpoint to the channel the guest reaches, and the binder is
// whoever serves the endpoint (the embedding app's server today, the SDK endpoint after D1). What
// moves in D1 is only the binder implementation.

/// The run's tool endpoint, as the workspace side names it: the lease token the endpoint issued.
/// Opaque here; the binder resolves it to its server.
public struct WorkspaceEndpointRef: Sendable, Hashable, Codable {
    public let token: String

    public init(token: String) {
        self.token = token
    }
}

/// Where a guest reaches the host's control endpoint.
public enum WorkspaceControlChannel: Sendable, Equatable {
    /// A host socket the engine relays into the guest after start (VZ vsock, cloud-hypervisor
    /// hybrid vsock, the Hyper-V utility VM through the broker).
    case unixSocket(hostPath: String)
    /// A TCP listener the guest reaches over a gateway (wslc). Bind with port 0 for an ephemeral
    /// port; the bound channel carries the chosen one.
    case tcp(host: String, port: UInt16)
}

/// Implemented by whoever serves the run's tool endpoint.
public protocol WorkspaceEndpointBinder: Sendable {
    /// Whether this binder serves `endpoint` at all. A workspace whose endpoint it does not serve is
    /// brought up with no control plane (the registry-less paths). Default: every endpoint.
    func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool
    /// Bind `endpoint` to `channel` and return the bound channel (a TCP bind returns the chosen
    /// port). Throws when the endpoint could not be bound.
    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    /// Whether `endpoint` is actually listening on `channel`. A bound-but-dead socket would
    /// otherwise surface only as an agent with no tools.
    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    /// The relayed control socket's host path for `endpoint`'s run, once prepared (`nil` when the
    /// workspace has none): host-side shells post their events there.
    func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async
}

extension WorkspaceEndpointBinder {
    public func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool { true }
    public func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {}
}

/// One run's endpoint paired with the binder that serves it: what a prepare hands an exec provider.
public struct WorkspaceEndpointBinding: Sendable {
    public let binder: any WorkspaceEndpointBinder
    public let endpoint: WorkspaceEndpointRef

    public init(binder: any WorkspaceEndpointBinder, endpoint: WorkspaceEndpointRef) {
        self.binder = binder
        self.endpoint = endpoint
    }

    /// ``WorkspaceEndpointBinder/serves(_:)`` for this endpoint.
    public func isServed() async -> Bool { await binder.serves(endpoint) }

    public func bind(to channel: WorkspaceControlChannel) async throws -> WorkspaceControlChannel {
        try await binder.bind(endpoint, to: channel)
    }

    public func isListening(on channel: WorkspaceControlChannel) async -> Bool {
        await binder.isListening(endpoint, on: channel)
    }
}
