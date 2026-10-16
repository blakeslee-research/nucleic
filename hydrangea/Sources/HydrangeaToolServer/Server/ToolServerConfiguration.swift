import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The names a host's endpoint is known by. All host data: the server name is persisted in
/// transcripts as the `mcp__<serverName>__<tool>` prefix and in remembered allow rules, so a host
/// that already shipped one keeps it.
public struct ToolServerIdentity: Sendable, Equatable {
    /// The MCP server name the host's tools live under.
    public var serverName: String
    /// The env var a plugin exports the lease's bearer token under for its hook shims.
    public var tokenEnvVar: String
    /// `serverInfo.name` in the MCP `initialize` reply.
    public var implementationName: String
    /// `serverInfo.version` in the MCP `initialize` reply.
    public var implementationVersion: String
    /// The permission-prompt tool's description in `tools/list`.
    public var approvalToolDescription: String

    public init(
        serverName: String, tokenEnvVar: String, implementationName: String? = nil,
        implementationVersion: String = "0.1.0",
        approvalToolDescription: String = "Ask the user to approve or deny a gated tool call."
    ) {
        self.serverName = serverName
        self.tokenEnvVar = tokenEnvVar
        self.implementationName = implementationName ?? "\(serverName)-approval"
        self.implementationVersion = implementationVersion
        self.approvalToolDescription = approvalToolDescription
    }

    /// A tool's provider-facing spelling on this endpoint.
    public func qualifiedName(_ tool: String) -> String { "mcp__\(serverName)__\(tool)" }
}

/// What a host adds to every lease beyond the token and the tools: data the server cannot derive
/// from the request alone. Every field defaults to "nothing", which is what a lease carries when
/// the host supplies no shaping.
public struct ToolServerLeaseExtras: Sendable, Equatable {
    /// Env for the placement's hook/interceptor shims (the host's own variable names).
    public var hookEnv: [String: String]
    /// Native roles the plugin must block even with no replacement tool advertised.
    public var blockedNatives: [NativeToolRole]
    /// Nobody watches this run's transcript.
    public var unattended: Bool
    /// Other MCP servers the client connects to (bridged or in-workspace), already wired.
    public var servers: [AdvertisedServer]
    /// Servers the run asked for that the host left out.
    public var skipped: [SkippedServer]

    public init(
        hookEnv: [String: String] = [:], blockedNatives: [NativeToolRole] = [],
        unattended: Bool = false, servers: [AdvertisedServer] = [], skipped: [SkippedServer] = []
    ) {
        self.hookEnv = hookEnv
        self.blockedNatives = blockedNatives
        self.unattended = unattended
        self.servers = servers
        self.skipped = skipped
    }
}

/// Where a lease's client reaches the endpoint, as the shaping closure sees it.
public struct ToolServerLeaseAddress: Sendable, Equatable {
    /// The host the lease's URL names (always loopback: the host's own, or the guest's bridge).
    public let host: String
    public let port: UInt16
    public let token: String

    public init(host: String, port: UInt16, token: String) {
        self.host = host
        self.port = port
        self.token = token
    }
}

/// How one `ToolEndpointServer` behaves. Everything product-shaped is a value or closure here.
public struct ToolServerConfiguration: Sendable {
    public var identity: ToolServerIdentity
    /// The interface a host-placed lease's loopback listener binds and its URL names.
    public var loopbackHost: String
    /// A container lease's URL port: the in-guest loopback port the workspace's bridge forwards to
    /// the relayed control socket. `nil` = this host leases no container endpoints.
    public var guestBridgePort: UInt16?
    /// How often a streamed (SSE) tool call sends a keepalive while it blocks.
    public var sseKeepaliveInterval: Duration
    /// A fresh bearer token per lease. Tests and the golden corpus inject a deterministic source.
    public var tokenSource: @Sendable () -> String
    /// Per-lease host data (hook env, blocked natives, servers).
    public var leaseExtras: @Sendable (ToolEndpointRequest, ToolServerLeaseAddress) -> ToolServerLeaseExtras
    /// The approval broker an approval-gated host tool raises its card on. `nil` = this host has no
    /// broker, and every approval-gated host tool fails closed.
    public var approvals: (@Sendable (SessionID) -> any HydrangeaApprovalBroker)?
    /// The policy that titles and risks a gated host tool's card.
    public var approvalPolicy: (any HydrangeaApprovalPolicy)?
    /// The clock an approval card's `createdAt` reads.
    public var now: @Sendable () -> Date

    public init(
        identity: ToolServerIdentity, loopbackHost: String = "127.0.0.1",
        guestBridgePort: UInt16? = nil, sseKeepaliveInterval: Duration = .seconds(20),
        tokenSource: @escaping @Sendable () -> String = { UUID().uuidString },
        leaseExtras: @escaping @Sendable (ToolEndpointRequest, ToolServerLeaseAddress)
            -> ToolServerLeaseExtras = { _, _ in ToolServerLeaseExtras() },
        approvals: (@Sendable (SessionID) -> any HydrangeaApprovalBroker)? = nil,
        approvalPolicy: (any HydrangeaApprovalPolicy)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identity = identity
        self.loopbackHost = loopbackHost
        self.guestBridgePort = guestBridgePort
        self.sseKeepaliveInterval = sseKeepaliveInterval
        self.tokenSource = tokenSource
        self.leaseExtras = leaseExtras
        self.approvals = approvals
        self.approvalPolicy = approvalPolicy
        self.now = now
    }
}

/// Why the server refused something. A lease failure maps to `BackendError.spawnFailed` at the
/// plugin, per the port's "throws means unavailable" rule.
public enum ToolServerError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A VM placement: the guest has no channel to the host endpoint until L2/D6.
    case vmPlacementHasNoEndpoint
    /// A container placement on a server built without a guest bridge port.
    case noGuestBridge
    /// The loopback listener did not bind.
    case listenerDidNotBind(String)
    /// A host tool's name is taken (by another host tool, or by the SDK's permission prompt).
    case duplicateTool(String)
    /// The endpoint ref names no live lease.
    case unknownEndpoint
    /// The server was stopped.
    case stopped

    public var description: String {
        switch self {
        case .vmPlacementHasNoEndpoint: return "a VM placement has no tool endpoint yet"
        case .noGuestBridge: return "this host serves no container tool endpoints"
        case .listenerDidNotBind(let why): return "the tool endpoint did not bind (\(why))"
        case .duplicateTool(let name): return "a tool named \(name) is already registered"
        case .unknownEndpoint: return "no live lease for that endpoint"
        case .stopped: return "the tool endpoint is stopped"
        }
    }
}
