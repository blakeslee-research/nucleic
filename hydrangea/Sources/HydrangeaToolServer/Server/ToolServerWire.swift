import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The bytes the endpoint speaks. Each shape is the one agent CLIs already parse from a host
/// endpoint, so a plugin moved onto this server sees no difference.
public enum ToolServerWire {
    /// The permission-prompt reply inside the tool result's text block: `behavior`/`message`/
    /// `updatedInput`, never `decision`/`reason`.
    public static func permissionReply(_ reply: PermissionPromptReply) -> String {
        switch reply {
        case .allow(let updatedInput):
            return JSONValue.object([
                "behavior": .string("allow"), "updatedInput": updatedInput,
            ]).canonicalString()
        case .deny(let message):
            return JSONValue.object([
                "behavior": .string("deny"), "message": .string(message),
            ]).canonicalString()
        }
    }

    /// The pre-tool-use route's JSON body.
    public static func preToolUseReply(_ decision: PreToolUseDecision) -> String {
        switch decision {
        case .allow:
            return JSONValue.object(["decision": .string("allow")]).canonicalString()
        case .deny(let reason):
            return JSONValue.object([
                "decision": .string("deny"), "reason": .string(reason),
            ]).canonicalString()
        }
    }

    /// The MCP client document (`--mcp-config`) for one endpoint: the host server over HTTP with
    /// the lease's bearer, plus any other servers the lease wires. Canonical (sorted keys), so the
    /// bytes are stable for a given lease.
    public static func mcpConfigJSON(
        serverName: String, host: String, port: UInt16, token: String,
        servers: [AdvertisedServer] = []
    ) -> String {
        let baseURL = "http://\(host):\(port)"
        var documents: [String: JSONValue] = [
            serverName: .object([
                "type": .string("http"),
                "url": .string("\(baseURL)/mcp"),
                "headers": .object(["Authorization": .string("Bearer \(token)")]),
            ])
        ]
        for server in servers where server.name != serverName {
            switch server.transport {
            case .http(let url, _):
                documents[server.name] = .object([
                    "type": .string("http"),
                    "url": .string(url),
                    "headers": .object(["Authorization": .string("Bearer \(token)")]),
                ])
            case .stdio(let command, let args, _):
                documents[server.name] = .object([
                    "type": .string("stdio"),
                    "command": .string(command),
                    "args": .array(args.map(JSONValue.string)),
                    "env": .object((server.workspace?.env ?? [:]).mapValues(JSONValue.string)),
                ])
            }
        }
        return JSONValue.object(["mcpServers": .object(documents)]).canonicalString()
    }

    /// The URL a lease names for its client.
    public static func endpointURL(host: String, port: UInt16) -> String {
        "http://\(host):\(port)/mcp"
    }

    // MARK: JSON-RPC

    static func rpcResult(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func rpcError(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object([
            "jsonrpc": .string("2.0"), "id": id,
            "error": .object(["code": .number(Double(code)), "message": .string(message)]),
        ])
    }

    static func toolResult(id: JSONValue, _ result: HostToolResult) -> JSONValue {
        rpcResult(
            id: id,
            result: .object(["content": .array(result.content), "isError": .bool(result.isError)]))
    }

    static func toolText(id: JSONValue, _ text: String) -> JSONValue {
        toolResult(id: id, .text(text))
    }
}
