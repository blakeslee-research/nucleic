import Foundation
import HydrangeaProtocol

public enum OpenAIResponsesTranslator {
    /// Converts one complete Anthropic Messages JSON body into an OpenAI Responses request body.
    /// Unknown Anthropic beta fields and cache markers are intentionally stripped.
    public static func translate(request data: Data, target: TranslationTarget) throws -> Data {
        guard target.provider == .openAI else {
            throw TranslationEngineError.invalidRequest("OpenAI translator received a non-OpenAI target")
        }
        let request = try AnthropicMessagesRequest(data: data)
        var output: [String: JSONValue] = [
            "model": .string(target.upstreamModelID),
            "input": .array(try inputItems(from: request)),
            "stream": .bool(request.stream),
            "store": false,
            "include": ["reasoning.encrypted_content"],
        ]

        if let instructions = instructions(from: request.system), !instructions.isEmpty {
            output["instructions"] = .string(instructions)
        }
        if let maxTokens = request.maxTokens {
            output["max_output_tokens"] = .number(Double(maxTokens))
        }
        if !request.tools.isEmpty {
            output["tools"] = .array(try request.tools.map(tool(from:)))
            output["parallel_tool_calls"] = .bool(parallelToolCalls(from: request.toolChoice))
        }
        if let choice = toolChoice(from: request.toolChoice) { output["tool_choice"] = choice }
        if let effort = TranslationEffort.openAI(from: request) {
            output["reasoning"] = ["effort": .string(effort), "summary": "auto"]
        }

        if OpenAIResponsesCapabilities.supportsSampling(model: target.upstreamModelID) {
            if let temperature = request.temperature { output["temperature"] = .number(temperature) }
            if let topP = request.topP { output["top_p"] = .number(topP) }
        }
        if OpenAIResponsesCapabilities.supportsStop(model: target.upstreamModelID),
            !request.stopSequences.isEmpty
        {
            output["stop"] = .array(request.stopSequences.map(JSONValue.string))
        }
        return try JSONValue.object(output).encodedData()
    }

    static func inputItems(from request: AnthropicMessagesRequest) throws -> [JSONValue] {
        var result: [JSONValue] = []
        for message in request.messages {
            var messageContent: [JSONValue] = []
            func flushMessage() {
                guard !messageContent.isEmpty else { return }
                result.append(.object([
                    "type": "message", "role": .string(message.role),
                    "content": .array(messageContent),
                ]))
                messageContent.removeAll(keepingCapacity: true)
            }

            for block in message.content {
                switch block.type {
                case "text":
                    messageContent.append([
                        "type": .string(message.role == "assistant" ? "output_text" : "input_text"),
                        "text": .string(block.text ?? ""),
                    ])
                case "image":
                    if let image = inputImage(from: block) { messageContent.append(image) }
                case "tool_use":
                    flushMessage()
                    let callID = block.object["id"]?.stringValue ?? ""
                    let name = block.object["name"]?.stringValue ?? ""
                    let arguments = block.object["input"]?.canonicalString() ?? "{}"
                    result.append([
                        "type": "function_call", "call_id": .string(callID),
                        "name": .string(name), "arguments": .string(arguments),
                    ])
                case "tool_result":
                    flushMessage()
                    let callID = block.object["tool_use_id"]?.stringValue ?? ""
                    result.append([
                        "type": "function_call_output", "call_id": .string(callID),
                        "output": toolResultOutput(from: block),
                    ])
                case "thinking":
                    flushMessage()
                    var reasoning: [String: JSONValue] = ["type": "reasoning"]
                    if let text = block.object["thinking"]?.stringValue, !text.isEmpty {
                        reasoning["summary"] = [["type": "summary_text", "text": .string(text)]]
                    }
                    if let signature = block.object["signature"]?.stringValue, !signature.isEmpty {
                        reasoning["encrypted_content"] = .string(signature)
                    }
                    result.append(.object(reasoning))
                case "redacted_thinking":
                    flushMessage()
                    if let encrypted = block.object["data"]?.stringValue {
                        result.append([
                            "type": "reasoning", "encrypted_content": .string(encrypted),
                            "summary": [],
                        ])
                    }
                default:
                    // Open-list policy: unknown content is ignored rather than rejecting a new
                    // Anthropic beta block. Server tools are rejected at definition time below.
                    continue
                }
            }
            flushMessage()
        }
        return result
    }

    private static func instructions(from system: JSONValue?) -> String? {
        if let text = system?.stringValue { return text }
        let blocks = system?.arrayValue ?? []
        let text = blocks.compactMap { block -> String? in
            guard block["type"]?.stringValue == "text" else { return nil }
            return block["text"]?.stringValue
        }
        return text.isEmpty ? nil : text.joined(separator: "\n")
    }

    private static func inputImage(from block: AnthropicContentBlock) -> JSONValue? {
        guard let source = block.object["source"]?.objectValue,
            source["type"]?.stringValue == "base64",
            let mediaType = source["media_type"]?.stringValue,
            let bytes = source["data"]?.stringValue
        else { return nil }
        return [
            "type": "input_image",
            "image_url": .string("data:\(mediaType);base64,\(bytes)"),
            "detail": "auto",
        ]
    }

    private static func toolResultOutput(from block: AnthropicContentBlock) -> JSONValue {
        let content = block.object["content"] ?? .string("")
        let isError = block.object["is_error"]?.boolValue ?? false
        if !isError, let text = content.stringValue { return .string(text) }

        let parts: [JSONValue]
        if let values = content.arrayValue {
            parts = values.compactMap { value in
                guard let object = value.objectValue else { return nil }
                let nested = AnthropicContentBlock(object)
                if nested.type == "text" {
                    return ["type": "input_text", "text": .string(nested.text ?? "")]
                }
                return inputImage(from: nested)
            }
        } else if let text = content.stringValue {
            parts = [["type": "input_text", "text": .string(text)]]
        } else {
            parts = [["type": "input_text", "text": .string(content.canonicalString())]]
        }
        if !isError { return .array(parts) }
        // Responses has no Anthropic `is_error` bit. Preserve it explicitly in the output rather
        // than silently converting a failed tool result into a successful one.
        return .string(JSONValue.object([
            "is_error": true, "content": .array(parts),
        ]).canonicalString())
    }

    private static func tool(from tool: AnthropicTool) throws -> JSONValue {
        if let type = tool.object["type"]?.stringValue,
            type != "custom", type != "function"
        {
            throw TranslationEngineError.unsupportedFeature(
                "Anthropic server tool '\(type)' has no local OpenAI executor")
        }
        var result: [String: JSONValue] = [
            "type": "function",
            "name": .string(tool.name),
            "parameters": tool.object["input_schema"] ?? ["type": "object"],
        ]
        if let description = tool.object["description"]?.stringValue {
            result["description"] = .string(description)
        }
        if let strict = tool.object["strict"]?.boolValue { result["strict"] = .bool(strict) }
        return .object(result)
    }

    private static func toolChoice(from value: JSONValue?) -> JSONValue? {
        guard let object = value?.objectValue,
            let type = object["type"]?.stringValue
        else { return nil }
        switch type {
        case "auto": return "auto"
        case "any": return "required"
        case "none": return "none"
        case "tool":
            guard let name = object["name"]?.stringValue else { return nil }
            return ["type": "function", "name": .string(name)]
        default: return nil
        }
    }

    private static func parallelToolCalls(from value: JSONValue?) -> Bool {
        !(value?["disable_parallel_tool_use"]?.boolValue ?? false)
    }
}
