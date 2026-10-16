import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// Who a host tool call is for: the lease it arrived on, and the plugin's callbacks for it.
public struct HostToolContext: Sendable {
    public let sessionID: SessionID
    public let backend: BackendID
    public let placement: WorkspacePlacement
    /// The lease's bearer token, the key every per-run host structure can use.
    public let token: String
    /// The plugin's stream hand-off, for transcript activity the tool reports.
    public let emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?
    /// The plugin's run cancellation, for a tool whose user picked "cancel the run".
    public let cancelRun: (@Sendable () async -> Void)?

    public init(
        sessionID: SessionID, backend: BackendID, placement: WorkspacePlacement, token: String,
        emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)? = nil,
        cancelRun: (@Sendable () async -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.placement = placement
        self.token = token
        self.emit = emit
        self.cancelRun = cancelRun
    }
}

/// One `tools/call` of a host tool.
public struct HostToolCall: Sendable {
    /// The call's `arguments` (an empty object when the client sent none), after any edit the
    /// approver made on the card.
    public let arguments: JSONValue
    public let context: HostToolContext

    public init(arguments: JSONValue, context: HostToolContext) {
        self.arguments = arguments
        self.context = context
    }
}

/// What a host tool returns: MCP content blocks and the error flag.
public struct HostToolResult: Sendable, Equatable {
    public var content: [JSONValue]
    public var isError: Bool

    public init(content: [JSONValue], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    /// One text block, the shape every gate and most tools answer with.
    public static func text(_ text: String, isError: Bool = false) -> HostToolResult {
        HostToolResult(
            content: [.object(["type": .string("text"), "text": .string(text)])], isError: isError)
    }
}

/// A tool the host serves on its leased endpoints. The SDK runs the MCP plumbing (listing,
/// dispatch, the approval gate when `approvalGated`); the host supplies the schema and the work.
public struct HostTool: Sendable {
    /// The bare name ("host_exec"); the provider-facing spelling is the identity's qualified name.
    public let name: String
    public let description: String
    /// The MCP `inputSchema`.
    public let inputSchema: JSONValue
    /// Every call is surfaced for approval before the handler runs.
    public let approvalGated: Bool
    public let replacesNative: [NativeToolRole]
    public let longRunning: Bool
    /// The card's default risk; `nil` asks the server's approval policy at call time.
    public let risk: Risk?
    /// Whether a lease gets this tool (grants, placement, backend). Decided once, at lease time.
    public let offered: @Sendable (ToolEndpointRequest) -> Bool
    public let handler: @Sendable (HostToolCall) async -> HostToolResult

    public init(
        name: String, description: String,
        inputSchema: JSONValue = .object(["type": .string("object")]),
        approvalGated: Bool = false, replacesNative: [NativeToolRole] = [],
        longRunning: Bool = false, risk: Risk? = nil,
        offered: @escaping @Sendable (ToolEndpointRequest) -> Bool = { _ in true },
        handler: @escaping @Sendable (HostToolCall) async -> HostToolResult
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.approvalGated = approvalGated
        self.replacesNative = replacesNative
        self.longRunning = longRunning
        self.risk = risk
        self.offered = offered
        self.handler = handler
    }

    /// The tool as a lease advertises it.
    public func advertised(in identity: ToolServerIdentity) -> AdvertisedTool {
        AdvertisedTool(
            name: name, qualifiedName: identity.qualifiedName(name), approvalGated: approvalGated,
            replacesNative: replacesNative, longRunning: longRunning, risk: risk)
    }

    /// The `tools/list` entry.
    var listing: JSONValue {
        .object([
            "name": .string(name), "description": .string(description),
            "inputSchema": inputSchema,
        ])
    }
}

/// The host's tools, in registration order. A lease snapshots the ones it is offered, so a tool
/// registered later reaches only later leases.
public struct HostToolRegistry: Sendable {
    public private(set) var tools: [HostTool] = []

    public init() {}

    public init(_ tools: [HostTool]) throws {
        for tool in tools { try register(tool) }
    }

    /// Add `tool`. Names are unique, and the SDK's permission prompt's name is reserved.
    public mutating func register(_ tool: HostTool) throws {
        guard tool.name != ToolEndpointServer.approvalToolName,
            !tools.contains(where: { $0.name == tool.name })
        else { throw ToolServerError.duplicateTool(tool.name) }
        tools.append(tool)
    }

    /// The tools `request` is offered.
    public func offered(to request: ToolEndpointRequest) -> [HostTool] {
        tools.filter { $0.offered(request) }
    }
}
