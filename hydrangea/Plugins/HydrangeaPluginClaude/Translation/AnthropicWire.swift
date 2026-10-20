import Foundation
import HydrangeaProtocol

/// Lenient Anthropic Messages request. The raw object is retained so new beta fields never make
/// decoding fail; each provider translator explicitly preserves or strips fields it understands.
struct AnthropicMessagesRequest: Sendable, Equatable {
    var object: [String: JSONValue]

    init(data: Data) throws {
        guard let object = try JSONValue(parsing: data).objectValue else {
            throw TranslationEngineError.invalidRequest("Anthropic request must be a JSON object")
        }
        self.object = object
    }

    init(object: [String: JSONValue]) { self.object = object }

    var model: String? { object["model"]?.stringValue }
    var maxTokens: Int? { object["max_tokens"]?.intValue }
    var system: JSONValue? { object["system"] }
    var messages: [AnthropicMessage] {
        (object["messages"]?.arrayValue ?? []).compactMap(AnthropicMessage.init)
    }
    var tools: [AnthropicTool] {
        (object["tools"]?.arrayValue ?? []).compactMap(AnthropicTool.init)
    }
    var toolChoice: JSONValue? { object["tool_choice"] }
    var thinking: JSONValue? { object["thinking"] }
    var outputConfig: JSONValue? { object["output_config"] }
    /// Anthropic Messages defaults to a non-streaming JSON response when `stream` is absent.
    var stream: Bool { object["stream"]?.boolValue ?? false }
    var stopSequences: [String] {
        (object["stop_sequences"]?.arrayValue ?? []).compactMap(\.stringValue)
    }
    var temperature: Double? { object["temperature"]?.numberValue }
    var topP: Double? { object["top_p"]?.numberValue }

    func encodedData() throws -> Data { try JSONValue.object(object).encodedData() }
}

struct AnthropicMessage: Sendable, Equatable {
    let object: [String: JSONValue]

    init?(_ value: JSONValue) {
        guard let object = value.objectValue,
            object["role"]?.stringValue != nil,
            object["content"] != nil
        else { return nil }
        self.object = object
    }

    var role: String { object["role"]?.stringValue ?? "user" }
    var content: [AnthropicContentBlock] {
        guard let content = object["content"] else { return [] }
        if let text = content.stringValue {
            return [AnthropicContentBlock(["type": "text", "text": .string(text)])]
        }
        return (content.arrayValue ?? []).compactMap { value in
            value.objectValue.map(AnthropicContentBlock.init)
        }
    }
}

struct AnthropicContentBlock: Sendable, Equatable {
    let object: [String: JSONValue]
    init(_ object: [String: JSONValue]) { self.object = object }

    var type: String { object["type"]?.stringValue ?? "unknown" }
    var text: String? { object["text"]?.stringValue }
}

struct AnthropicTool: Sendable, Equatable {
    let object: [String: JSONValue]

    init?(_ value: JSONValue) {
        guard let object = value.objectValue, object["name"]?.stringValue != nil else { return nil }
        self.object = object
    }

    var name: String { object["name"]?.stringValue ?? "" }
}

struct AnthropicUsage: Sendable, Equatable {
    var inputTokens = 0
    var cacheCreationInputTokens = 0
    var cacheReadInputTokens = 0
    var outputTokens = 0

    var value: JSONValue {
        [
            "input_tokens": .number(Double(inputTokens)),
            "cache_creation_input_tokens": .number(Double(cacheCreationInputTokens)),
            "cache_read_input_tokens": .number(Double(cacheReadInputTokens)),
            "output_tokens": .number(Double(outputTokens)),
        ]
    }
}

enum AnthropicSSE {
    static func frame(event: String, value: JSONValue) -> Data {
        Data("event: \(event)\ndata: \(value.canonicalString())\n\n".utf8)
    }

    static func messageStart(id: String, model: String, usage: AnthropicUsage = AnthropicUsage()) -> Data {
        frame(event: "message_start", value: [
            "type": "message_start",
            "message": [
                "id": .string(id),
                "type": "message",
                "role": "assistant",
                "model": .string(model),
                "content": [],
                "stop_reason": nil,
                "stop_sequence": nil,
                "usage": usage.value,
            ],
        ])
    }

    static func blockStart(index: Int, block: JSONValue) -> Data {
        frame(event: "content_block_start", value: [
            "type": "content_block_start", "index": .number(Double(index)), "content_block": block,
        ])
    }

    static func blockDelta(index: Int, delta: JSONValue) -> Data {
        frame(event: "content_block_delta", value: [
            "type": "content_block_delta", "index": .number(Double(index)), "delta": delta,
        ])
    }

    static func blockStop(index: Int) -> Data {
        frame(event: "content_block_stop", value: [
            "type": "content_block_stop", "index": .number(Double(index)),
        ])
    }

    static func messageDelta(stopReason: String, usage: AnthropicUsage) -> Data {
        frame(event: "message_delta", value: [
            "type": "message_delta",
            "delta": ["stop_reason": .string(stopReason), "stop_sequence": nil],
            "usage": usage.value,
        ])
    }

    static var messageStop: Data { frame(event: "message_stop", value: ["type": "message_stop"]) }
    static var ping: Data { frame(event: "ping", value: ["type": "ping"]) }
}

extension JSONValue {
    func removingKeys(recursively keys: Set<String>) -> JSONValue {
        switch self {
        case .array(let values):
            return .array(values.map { $0.removingKeys(recursively: keys) })
        case .object(let object):
            return .object(object.reduce(into: [:]) { result, item in
                guard !keys.contains(item.key) else { return }
                result[item.key] = item.value.removingKeys(recursively: keys)
            })
        default:
            return self
        }
    }
}
