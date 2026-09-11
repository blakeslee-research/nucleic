import Foundation

public struct MCPToolAnnotations: Codable, Sendable, Equatable {
    public var title: String?
    public var readOnlyHint: Bool?
    public var destructiveHint: Bool?
    public var idempotentHint: Bool?
    public var openWorldHint: Bool?

    public init(
        title: String? = nil,
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPToolDefinition: Codable, Sendable, Equatable {
    public var name: String
    public var description: String?
    public var inputSchema: JSONValue
    public var annotations: MCPToolAnnotations?

    public init(
        name: String,
        description: String? = nil,
        inputSchema: JSONValue,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }
}

public struct MCPServerInfo: Sendable, Equatable {
    public var name: String
    public var version: String?
    public var protocolVersion: String
    public var capabilities: JSONValue

    public init(
        name: String,
        version: String? = nil,
        protocolVersion: String,
        capabilities: JSONValue
    ) {
        self.name = name
        self.version = version
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }
}

public protocol MCPBridgeProviding: Sendable {
    func initialize(server: MCPServerConfig, scope: MCPBridgeScope) async throws -> MCPServerInfo
    func listTools(server: MCPServerConfig, scope: MCPBridgeScope) async throws
        -> [MCPToolDefinition]
    func callTool(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        name: String,
        arguments: JSONValue?
    ) async throws -> JSONValue
    func forward(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        method: String,
        params: JSONValue?
    ) async throws -> JSONValue
    func detach(scope: MCPBridgeScope) async
    /// Undo a previous `detach` for this session, so calls on `scope` are accepted again. Called by
    /// a *new* registration for the same session id and by nothing else — see
    /// `MCPHostBridge.reactivate(scope:)` for why an incoming call must not do it itself.
    func reactivate(scope: MCPBridgeScope) async
    func stop(serverID: String) async
    func statuses() async -> [MCPServerStatus]
    /// Start the server outside any session scope, read its handshake and tool list, then stop it.
    /// Used by settings to show the user what a definition actually exposes before trusting it.
    func probe(config: MCPServerConfig) async throws -> (MCPServerInfo, [MCPToolDefinition])
    func restart(serverID: String) async
    func shutdownAll() async
}

extension MCPBridgeProviding {
    /// A bridge that does not pool per-session state has nothing to retire, so reactivation is a
    /// no-op for it.
    public func reactivate(scope: MCPBridgeScope) async {}
}

/// Errors the bridge raises about the *scope* of a call rather than about the server it targets.
public enum MCPBridgeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The session was detached, and no new registration has reactivated it. Raised instead of
    /// silently re-attaching a scope nobody will ever detach again.
    case detached(UUID)

    public var description: String {
        switch self {
        case .detached(let sessionID):
            return "MCP session \(sessionID.uuidString) is no longer registered; its servers were released."
        }
    }
}

public struct MCPToolRisk: Sendable {
    /// Maps a tool's server-supplied annotations onto the approval risk ladder.
    ///
    /// No annotations at all means the server told us nothing, which is *not* the same as "safe":
    /// it maps to `.unknown` so Auto mode still stops and asks. `destructiveHint` is checked before
    /// `readOnlyHint` so a tool that claims both is treated as destructive.
    ///
    /// Note that `readOnlyHint` is supplied by the server itself, so it is a hint from the very
    /// party we are gating — it only ever buys the tool a skipped prompt in Auto mode, never any
    /// broader authority. The explicit trust knob is the per-server `.autoAllow` approval mode,
    /// which the user sets.
    public static func risk(for annotations: MCPToolAnnotations?) -> Risk {
        guard let annotations else { return .unknown }
        if annotations.destructiveHint == true { return .destructive }
        if annotations.readOnlyHint == true { return .readOnly }
        // An annotations object that carries a title but no hint at all says exactly as much about
        // the tool's effect as no annotations did, so it lands in the same place.
        if annotations.readOnlyHint == nil, annotations.destructiveHint == nil,
            annotations.idempotentHint == nil, annotations.openWorldHint == nil
        {
            return .unknown
        }
        return .write
    }
}
