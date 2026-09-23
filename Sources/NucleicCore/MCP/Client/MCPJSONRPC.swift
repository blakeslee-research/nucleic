import Foundation

public enum MCPJSONRPCID: Sendable, Hashable, Equatable, Codable {
    case integer(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "A JSON-RPC id must be an integer or string")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .integer(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    public var jsonValue: JSONValue {
        switch self {
        case .integer(let value): .number(Double(value))
        case .string(let value): .string(value)
        }
    }

    public init(jsonValue: JSONValue) throws {
        if let value = jsonValue.intValue {
            self = .integer(value)
        } else if let value = jsonValue.stringValue {
            self = .string(value)
        } else {
            throw MCPClientError.protocolViolation("JSON-RPC id is not an integer or string")
        }
    }
}

public struct MCPJSONRPCRequest: Sendable, Equatable {
    public var id: MCPJSONRPCID
    public var method: String
    public var params: JSONValue?

    public init(id: MCPJSONRPCID, method: String, params: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "jsonrpc": .string("2.0"), "id": id.jsonValue, "method": .string(method),
        ]
        if let params { object["params"] = params }
        return .object(object)
    }
}

public struct MCPJSONRPCNotification: Sendable, Equatable {
    public var method: String
    public var params: JSONValue?

    public init(method: String, params: JSONValue? = nil) {
        self.method = method
        self.params = params
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "jsonrpc": .string("2.0"), "method": .string(method),
        ]
        if let params { object["params"] = params }
        return .object(object)
    }
}

public struct MCPJSONRPCErrorObject: Sendable, Equatable {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "code": .number(Double(code)), "message": .string(message),
        ]
        if let data { object["data"] = data }
        return .object(object)
    }
}

public struct MCPJSONRPCResponse: Sendable, Equatable {
    public var id: MCPJSONRPCID
    public var result: JSONValue?
    public var error: MCPJSONRPCErrorObject?

    public init(id: MCPJSONRPCID, result: JSONValue) {
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: MCPJSONRPCID, error: MCPJSONRPCErrorObject) {
        self.id = id
        self.result = nil
        self.error = error
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": id.jsonValue]
        if let error {
            object["error"] = error.jsonValue
        } else {
            object["result"] = result ?? .null
        }
        return .object(object)
    }
}

public enum MCPJSONRPCMessage: Sendable, Equatable {
    case request(MCPJSONRPCRequest)
    case notification(MCPJSONRPCNotification)
    case response(MCPJSONRPCResponse)

    public var jsonValue: JSONValue {
        switch self {
        case .request(let request): request.jsonValue
        case .notification(let notification): notification.jsonValue
        case .response(let response): response.jsonValue
        }
    }

    public init(jsonValue: JSONValue) throws {
        guard let object = jsonValue.objectValue else {
            throw MCPClientError.protocolViolation("JSON-RPC message is not an object")
        }
        guard object["jsonrpc"]?.stringValue == "2.0" else {
            throw MCPClientError.protocolViolation("JSON-RPC message is missing jsonrpc 2.0")
        }

        if let method = object["method"]?.stringValue {
            if let rawID = object["id"] {
                self = .request(
                    MCPJSONRPCRequest(
                        id: try MCPJSONRPCID(jsonValue: rawID),
                        method: method,
                        params: object["params"]))
            } else {
                self = .notification(
                    MCPJSONRPCNotification(method: method, params: object["params"]))
            }
            return
        }

        guard let rawID = object["id"] else {
            throw MCPClientError.protocolViolation("JSON-RPC response is missing its id")
        }
        let id = try MCPJSONRPCID(jsonValue: rawID)
        let result = object["result"]
        let rawError = object["error"]
        guard (result == nil) != (rawError == nil) else {
            throw MCPClientError.protocolViolation(
                "JSON-RPC response must contain exactly one of result or error")
        }
        if let rawError {
            guard let errorObject = rawError.objectValue,
                let code = errorObject["code"]?.intValue,
                let message = errorObject["message"]?.stringValue
            else {
                throw MCPClientError.protocolViolation("Malformed JSON-RPC error object")
            }
            self = .response(
                MCPJSONRPCResponse(
                    id: id,
                    error: MCPJSONRPCErrorObject(
                        code: code, message: message, data: errorObject["data"])))
        } else {
            self = .response(MCPJSONRPCResponse(id: id, result: result ?? .null))
        }
    }

    public init(data: Data) throws {
        try self.init(jsonValue: JSONValue(parsing: data))
    }

    public func encodedData() throws -> Data {
        try jsonValue.encodedData()
    }
}

public actor MCPJSONRPCIDAllocator {
    private var nextID: Int

    public init(startingAt: Int = 1) {
        nextID = startingAt
    }

    public func allocate() -> MCPJSONRPCID {
        defer { nextID &+= 1 }
        return .integer(nextID)
    }
}

public enum MCPClientError: Error, Sendable, Equatable, CustomStringConvertible {
    case transportClosed(String?)
    case timeout(method: String)
    case protocolViolation(String)
    case serverError(code: Int, message: String, data: JSONValue?)
    case unsupportedProtocolVersion(String)

    public var description: String {
        switch self {
        case .transportClosed(let detail):
            return detail.map { "MCP transport closed: \($0)" } ?? "MCP transport closed"
        case .timeout(let method):
            return "MCP request timed out: \(method)"
        case .protocolViolation(let message):
            return "MCP protocol violation: \(message)"
        case .serverError(let code, let message, _):
            return "MCP server error \(code): \(message)"
        case .unsupportedProtocolVersion(let version):
            return "Unsupported MCP protocol version: \(version)"
        }
    }
}
