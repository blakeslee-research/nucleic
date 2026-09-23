import Foundation

public struct MCPBridgedToolCall: Sendable {
    public var serverName: String
    public var serverID: String
    public var toolName: String
    public var arguments: JSONValue?
    public var annotations: MCPToolAnnotations?
    public var approvalMode: MCPServerApprovalMode
    public var qualifiedName: String { "mcp__\(serverName)__\(toolName)" }

    // Kept module-internal because it is presentation metadata, not part of the bridge approval
    // contract. The proxy supplies it from the cached tools/list response so backends can render a
    // useful summary without changing the public call shape consumed by other harnesses.
    var toolDescription: String?

    public init(
        serverName: String,
        serverID: String,
        toolName: String,
        arguments: JSONValue?,
        annotations: MCPToolAnnotations?,
        approvalMode: MCPServerApprovalMode
    ) {
        self.serverName = serverName
        self.serverID = serverID
        self.toolName = toolName
        self.arguments = arguments
        self.annotations = annotations
        self.approvalMode = approvalMode
        toolDescription = nil
    }

    init(
        serverName: String,
        serverID: String,
        toolName: String,
        arguments: JSONValue?,
        annotations: MCPToolAnnotations?,
        approvalMode: MCPServerApprovalMode,
        toolDescription: String?
    ) {
        self.serverName = serverName
        self.serverID = serverID
        self.toolName = toolName
        self.arguments = arguments
        self.annotations = annotations
        self.approvalMode = approvalMode
        self.toolDescription = toolDescription
    }
}

public enum MCPBridgedToolDecision: Sendable, Equatable {
    case allow
    case deny(reason: String)
}

public typealias MCPBridgedToolApprovalHandler =
    @Sendable (MCPBridgedToolCall) async -> MCPBridgedToolDecision

public enum MCPBridgedToolPolicy {
    /// Decide the calls that do not require a human. `nil` deliberately means “ask”: callers must
    /// not interpret it as either allow or deny.
    ///
    /// A tool whose server sent no annotations is `.unknown`, and Auto mode does not skip the
    /// prompt for it — an absent hint is not a claim of safety. A previously remembered
    /// "Allow always" still applies to it, because that decision was made by the user against this
    /// exact tool and arguments. Destructive tools are never auto-allowed and are never satisfied
    /// by a remembered decision.
    public static func preDecision(
        call: MCPBridgedToolCall,
        autoApprove: Bool,
        remembered: (_ qualifiedName: String, _ arguments: JSONValue?) -> Bool
    ) -> MCPBridgedToolDecision? {
        if call.approvalMode == .autoAllow { return .allow }

        let risk = MCPToolRisk.risk(for: call.annotations)
        if risk != .destructive, remembered(call.qualifiedName, call.arguments) {
            return .allow
        }
        if autoApprove, risk == .readOnly || risk == .write {
            return .allow
        }
        return nil
    }
}
