import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// Transport-independent MCP framing and approval dispatch. The embedding actor owns this value;
/// every product tool is supplied as a host surface, preserving listing order and wire bytes.
public struct MCPServerCore: Sendable {
    public typealias ApprovalHandler = @Sendable (PermissionPromptCall) async -> PermissionPromptReply
    public struct Response: Sendable {
        public let status: Int
        public let statusText: String
        public let contentType: String?
        public let body: Data

        public init(status: Int, statusText: String, contentType: String?, body: Data) {
            self.status = status
            self.statusText = statusText
            self.contentType = contentType
            self.body = body
        }

        public static func json(_ value: JSONValue) -> Self {
            Self(status: 200, statusText: "OK", contentType: "application/json",
                 body: (try? value.encodedData()) ?? Data())
        }
    }

    public struct HostSurface: Sendable {
        public var tools: @Sendable () async -> [JSONValue]
        public var call: @Sendable (JSONValue, String?, JSONValue?) async -> Response
        public init(
            tools: @escaping @Sendable () async -> [JSONValue],
            call: @escaping @Sendable (JSONValue, String?, JSONValue?) async -> Response
        ) {
            self.tools = tools
            self.call = call
        }
    }

    private struct Binding: Sendable {
        var session: SessionID?
        var approval: ApprovalHandler?
        var host: HostSurface?
    }
    private var bindings: [String: Binding] = [:]
    public let identity: ToolServerIdentity

    public init(identity: ToolServerIdentity) { self.identity = identity }

    public mutating func bindSession(_ session: SessionID, token: String) {
        bindings[token, default: Binding()].session = session
    }
    public func session(for token: String) -> SessionID? { bindings[token]?.session }
    public mutating func registerApproval(token: String, handler: @escaping ApprovalHandler) {
        bindings[token, default: Binding()].approval = handler
    }
    public mutating func registerHost(token: String, surface: HostSurface) {
        bindings[token, default: Binding()].host = surface
    }
    public func hasApproval(token: String) -> Bool { bindings[token]?.approval != nil }
    public func hasTools(token: String) -> Bool {
        bindings[token]?.approval != nil || bindings[token]?.host != nil
    }
    public mutating func unregister(token: String) { bindings.removeValue(forKey: token) }
    public mutating func removeAll() { bindings.removeAll() }

    public static func bearerToken(headers: [String: String]) -> String {
        let authorization = headers["authorization"] ?? ""
        return authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
    }

    public func respond(body: Data, token: String) async -> Response {
        guard let binding = bindings[token], hasTools(token: token) else {
            return Response(status: 401, statusText: "Unauthorized", contentType: "application/json",
                            body: Data(#"{"error":"invalid bearer token"}"#.utf8))
        }
        guard let message = try? JSONValue(parsing: body) else {
            return .json(ToolServerWire.rpcError(id: .null, code: -32700, message: "Parse error"))
        }
        guard let id = message["id"] else {
            return Response(status: 202, statusText: "Accepted", contentType: nil, body: Data())
        }
        let method = message["method"]?.stringValue ?? ""
        switch method {
        case "initialize":
            let version = message["params"]?["protocolVersion"]?.stringValue ?? "2025-06-18"
            return .json(ToolServerWire.rpcResult(id: id, result: .object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object([
                    "name": .string(identity.implementationName),
                    "version": .string(identity.implementationVersion),
                ]),
            ])))
        case "ping":
            return .json(ToolServerWire.rpcResult(id: id, result: .object([:])))
        case "tools/list":
            var tools = binding.approval == nil ? [] : [Self.approvalListing(description: identity.approvalToolDescription)]
            if let host = binding.host { tools += await host.tools() }
            return .json(ToolServerWire.rpcResult(id: id, result: .object(["tools": .array(tools)])))
        case "tools/call":
            let name = message["params"]?["name"]?.stringValue
            let arguments = message["params"]?["arguments"]
            if name == ToolEndpointServer.approvalToolName {
                let reply = await Self.permissionReply(arguments: arguments, handler: binding.approval)
                return .json(ToolServerWire.toolText(id: id, ToolServerWire.permissionReply(reply)))
            }
            if let host = binding.host { return await host.call(id, name, arguments) }
            return .json(ToolServerWire.rpcError(id: id, code: -32602, message: "Unknown tool"))
        default:
            return .json(ToolServerWire.rpcError(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    public static func permissionReply(
        arguments: JSONValue?, handler: ApprovalHandler?
    ) async -> PermissionPromptReply {
        guard let handler else {
            return .deny(message: "Approvals are handled natively for this agent.")
        }
        return await handler(PermissionPromptCall(
            toolName: arguments?["tool_name"]?.stringValue ?? "unknown",
            input: arguments?["input"] ?? .object([:]),
            toolUseID: arguments?["tool_use_id"]?.stringValue))
    }

    public static func approvalListing(description: String) -> JSONValue {
        .object([
            "name": .string(ToolEndpointServer.approvalToolName),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "tool_name": .object(["type": .string("string")]),
                    "input": .object(["type": .string("object")]),
                    "tool_use_id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("tool_name"), .string("input")]),
            ]),
        ])
    }
}
