import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The canonical JSON of a ``ToolEndpointLease`` (version 1): every field, keys sorted, optional
/// values omitted when absent. A lease is an in-process value, so this is not a wire message; it is
/// what the `tool-endpoint-lease/v1` golden corpus pins and what a daemon's control API returns to an
/// out-of-process client. Decoding is the exact inverse.
public enum ToolEndpointLeaseCoding {
    public static let version = 1

    public enum DecodingError: Error, Sendable, Equatable {
        case notAnObject
        case unsupportedVersion(Int?)
        case missing(String)
    }

    public static func encode(_ lease: ToolEndpointLease) -> JSONValue {
        .object([
            "version": .number(Double(version)),
            "token": .string(lease.token),
            "url": .string(lease.url),
            "mcpConfigJSON": .string(lease.mcpConfigJSON),
            "tools": .array(lease.tools.map(encode(tool:))),
            "hookEnv": stringMap(lease.hookEnv),
            "serverName": .string(lease.serverName),
            "tokenEnvVar": .string(lease.tokenEnvVar),
            "servers": .array(lease.servers.map(encode(server:))),
            "skipped": .array(lease.skipped.map(encode(skipped:))),
            "unattended": .bool(lease.unattended),
            "blockedNatives": .array(lease.blockedNatives.map { .string($0.rawValue) }),
        ])
    }

    /// The canonical text, one trailing newline (the corpus file format).
    public static func canonicalText(_ lease: ToolEndpointLease) -> String {
        encode(lease).prettyCanonical + "\n"
    }

    public static func decode(_ value: JSONValue) throws -> ToolEndpointLease {
        guard case .object = value else { throw DecodingError.notAnObject }
        guard value["version"]?.intValue == version else {
            throw DecodingError.unsupportedVersion(value["version"]?.intValue)
        }
        func string(_ key: String) throws -> String {
            guard let text = value[key]?.stringValue else { throw DecodingError.missing(key) }
            return text
        }
        return ToolEndpointLease(
            token: try string("token"), url: try string("url"),
            mcpConfigJSON: try string("mcpConfigJSON"),
            tools: try (value["tools"]?.arrayValue ?? []).map(decodeTool),
            hookEnv: stringMap(value["hookEnv"]),
            serverName: try string("serverName"), tokenEnvVar: try string("tokenEnvVar"),
            servers: try (value["servers"]?.arrayValue ?? []).map(decodeServer),
            skipped: try (value["skipped"]?.arrayValue ?? []).map(decodeSkipped),
            unattended: value["unattended"]?.boolValue ?? false,
            blockedNatives: (value["blockedNatives"]?.arrayValue ?? []).compactMap {
                $0.stringValue.map(NativeToolRole.init(rawValue:))
            })
    }

    // MARK: Parts

    static func encode(tool: AdvertisedTool) -> JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(tool.name),
            "qualifiedName": .string(tool.qualifiedName),
            "approvalGated": .bool(tool.approvalGated),
            "replacesNative": .array(tool.replacesNative.map { .string($0.rawValue) }),
            "longRunning": .bool(tool.longRunning),
        ]
        if let risk = tool.risk { object["risk"] = .string(risk.rawValue) }
        return .object(object)
    }

    static func decodeTool(_ value: JSONValue) throws -> AdvertisedTool {
        guard let name = value["name"]?.stringValue,
            let qualified = value["qualifiedName"]?.stringValue
        else { throw DecodingError.missing("tools[].name") }
        return AdvertisedTool(
            name: name, qualifiedName: qualified,
            approvalGated: value["approvalGated"]?.boolValue ?? false,
            replacesNative: (value["replacesNative"]?.arrayValue ?? []).compactMap {
                $0.stringValue.map(NativeToolRole.init(rawValue:))
            },
            longRunning: value["longRunning"]?.boolValue ?? false,
            risk: value["risk"]?.stringValue.flatMap(Risk.init(rawValue:)))
    }

    static func encode(server: AdvertisedServer) -> JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(server.name), "autoApprove": .bool(server.autoApprove),
        ]
        switch server.transport {
        case .http(let url, let bearerEnv):
            var transport: [String: JSONValue] = ["type": .string("http"), "url": .string(url)]
            if let bearerEnv { transport["bearerEnv"] = .string(bearerEnv) }
            object["transport"] = .object(transport)
        case .stdio(let command, let args, let env):
            object["transport"] = .object([
                "type": .string("stdio"), "command": .string(command),
                "args": .array(args.map(JSONValue.string)), "env": stringMap(env),
            ])
        }
        if let launch = server.workspace {
            var workspace: [String: JSONValue] = [
                "command": .string(launch.command), "args": .array(launch.args.map(JSONValue.string)),
                "env": stringMap(launch.env), "secretsPresent": .bool(launch.secretsPresent),
            ]
            if let cwd = launch.cwd { workspace["cwd"] = .string(cwd) }
            object["workspace"] = .object(workspace)
        }
        return .object(object)
    }

    static func decodeServer(_ value: JSONValue) throws -> AdvertisedServer {
        guard let name = value["name"]?.stringValue, let transport = value["transport"] else {
            throw DecodingError.missing("servers[].name")
        }
        let decoded: AdvertisedServer.Transport
        switch transport["type"]?.stringValue {
        case "http":
            guard let url = transport["url"]?.stringValue else {
                throw DecodingError.missing("servers[].transport.url")
            }
            decoded = .http(url: url, bearerEnv: transport["bearerEnv"]?.stringValue)
        case "stdio":
            guard let command = transport["command"]?.stringValue else {
                throw DecodingError.missing("servers[].transport.command")
            }
            decoded = .stdio(
                command: command,
                args: (transport["args"]?.arrayValue ?? []).compactMap(\.stringValue),
                env: stringMap(transport["env"]))
        default:
            throw DecodingError.missing("servers[].transport.type")
        }
        let workspace = value["workspace"].flatMap { launch -> WorkspaceServerLaunch? in
            guard let command = launch["command"]?.stringValue else { return nil }
            return WorkspaceServerLaunch(
                command: command, args: (launch["args"]?.arrayValue ?? []).compactMap(\.stringValue),
                cwd: launch["cwd"]?.stringValue, env: stringMap(launch["env"]),
                secretsPresent: launch["secretsPresent"]?.boolValue ?? false)
        }
        return AdvertisedServer(
            name: name, transport: decoded, autoApprove: value["autoApprove"]?.boolValue ?? false,
            workspace: workspace)
    }

    static func encode(skipped: SkippedServer) -> JSONValue {
        var object: [String: JSONValue] = ["name": .string(skipped.name)]
        if let reason = skipped.reason { object["reason"] = .string(reason) }
        return .object(object)
    }

    static func decodeSkipped(_ value: JSONValue) throws -> SkippedServer {
        guard let name = value["name"]?.stringValue else { throw DecodingError.missing("skipped[].name") }
        return SkippedServer(name: name, reason: value["reason"]?.stringValue)
    }

    static func stringMap(_ map: [String: String]) -> JSONValue {
        .object(map.mapValues(JSONValue.string))
    }

    static func stringMap(_ value: JSONValue?) -> [String: String] {
        (value?.objectValue ?? [:]).compactMapValues(\.stringValue)
    }
}

extension JSONValue {
    /// Two-space-indented JSON with sorted keys: the golden corpus's file format, so a diff of a
    /// corpus file reads field by field. Strings are escaped as `canonicalString()` escapes them.
    public var prettyCanonical: String {
        render(indent: 0)
    }

    private func render(indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent + 1)
        let close = String(repeating: "  ", count: indent)
        switch self {
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            return "[\n" + items.map { pad + $0.render(indent: indent + 1) }.joined(separator: ",\n")
                + "\n" + close + "]"
        case .object(let fields):
            guard !fields.isEmpty else { return "{}" }
            let rendered = fields.keys.sorted().map { key in
                pad + JSONValue.string(key).canonicalString() + ": "
                    + fields[key]!.render(indent: indent + 1)
            }
            return "{\n" + rendered.joined(separator: ",\n") + "\n" + close + "}"
        default:
            return canonicalString()
        }
    }
}
