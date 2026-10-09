import Foundation
import HydrangeaProtocol

public enum XAIMessagesShim {
    /// xAI's native Messages schema intentionally gets a conservative allow-list. We preserve the
    /// established Anthropic fields, rewrite `model`, recursively remove `cache_control`, and strip
    /// newer top-level reasoning/context beta fields plus unadvertised tool-definition extensions.
    /// In particular, xAI's native MessageRequest does not advertise `thinking` or `output_config`;
    /// forwarding them risks a 400, so Claude effort selection intentionally has no effect here.
    public static func rewriteRequest(_ data: Data, target: TranslationTarget) throws -> Data {
        guard target.provider == .xAI else {
            throw TranslationEngineError.invalidRequest("xAI shim received a non-xAI target")
        }
        let request = try AnthropicMessagesRequest(data: data)
        let allowedTopLevel: Set<String> = [
            "model", "messages", "system", "max_tokens", "metadata", "stop_sequences", "stream",
            "temperature", "top_p", "top_k", "tools", "tool_choice",
        ]
        var output = request.object.filter { allowedTopLevel.contains($0.key) }
        output["model"] = .string(target.upstreamModelID)
        output["stream"] = .bool(request.stream)

        if let tools = output["tools"]?.arrayValue {
            let allowedToolFields: Set<String> = [
                "type", "name", "description", "input_schema",
            ]
            output["tools"] = .array(tools.map { value in
                guard let object = value.objectValue else { return value }
                return .object(object.filter { allowedToolFields.contains($0.key) })
            })
        }
        return try JSONValue.object(output)
            .removingKeys(recursively: ["cache_control"])
            .encodedData()
    }

    public static func normalizeError(
        status: Int,
        body: Data?,
        headers: [(name: String, value: String)] = []
    ) -> TranslationErrorResponse {
        TranslationErrors.response(status: status, upstreamBody: body, upstreamHeaders: headers)
    }

    /// xAI's non-streaming route already returns an Anthropic Message. Preserve its content and
    /// stop fields, while pinning the rewritten model and filling the cache counters Claude clients
    /// commonly decode as non-optional integers.
    public static func normalizeNonStreamingResponse(
        _ data: Data, target: TranslationTarget
    ) throws -> Data {
        guard var message = try JSONValue(parsing: data).objectValue,
            message["type"]?.stringValue == "message",
            message["content"]?.arrayValue != nil
        else {
            throw TranslationEngineError.invalidUpstreamEvent(
                "xAI non-streaming response was not an Anthropic Message")
        }
        message["model"] = .string(target.upstreamModelID)
        var usage = message["usage"]?.objectValue ?? [:]
        for key in [
            "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens",
            "output_tokens",
        ] where usage[key]?.intValue == nil {
            usage[key] = 0
        }
        message["usage"] = .object(usage)
        return try JSONValue.object(message).encodedData()
    }
}

/// Validates xAI's Anthropic-shaped lifecycle and adds named SSE event lines when xAI emits only
/// `data:` frames. Already-correct named frames are returned byte-for-byte.
public struct XAIMessagesSSEBridge: Sendable {
    private var parser = IncrementalSSEParser()
    private var started = false
    private var terminal = false
    private var sawMessageDelta = false
    private var openBlocks = Set<Int>()

    public init() {}

    public mutating func feed(_ bytes: Data) throws -> [Data] {
        var output: [Data] = []
        for frame in parser.feed(bytes) { try consume(frame, into: &output) }
        return output
    }

    public mutating func finish() throws -> [Data] {
        var output: [Data] = []
        for frame in parser.finish() { try consume(frame, into: &output) }
        if !started, !terminal {
            terminateWithError(
                status: 502, message: "upstream produced no events", into: &output)
        } else if !terminal, openBlocks.isEmpty, sawMessageDelta {
            output.append(AnthropicSSE.messageStop)
            terminal = true
        } else if !terminal {
            terminateWithError(
                status: 502,
                message: "xAI stream ended before completing the Anthropic lifecycle",
                into: &output)
        }
        return output
    }

    /// Close any in-flight lifecycle before an HTTP-200 transport failure. The `error` frame is
    /// terminal, so no `message_stop` follows it.
    mutating func fail(status: Int, message: String) -> [Data] {
        var output: [Data] = []
        terminateWithError(status: status, message: message, into: &output)
        return output
    }

    private mutating func consume(_ frame: SSEFrame, into output: inout [Data]) throws {
        guard !terminal else { return }
        if frame.isComment { output.append(frame.raw); return }
        if frame.data == "[DONE]" {
            if started, !terminal, openBlocks.isEmpty, sawMessageDelta {
                output.append(AnthropicSSE.messageStop)
                terminal = true
            }
            return
        }
        guard let value = try? JSONValue(parsing: frame.data) else {
            throw TranslationEngineError.invalidUpstreamEvent("xAI emitted a non-JSON SSE event")
        }
        let type = value["type"]?.stringValue ?? frame.event
        guard let type else { return }

        switch type {
        case "message_start":
            guard !started else {
                throw TranslationEngineError.invalidUpstreamEvent("xAI emitted message_start twice")
            }
            started = true
        case "content_block_start":
            try requireStarted(type)
            guard let index = value["index"]?.intValue, openBlocks.insert(index).inserted else {
                throw TranslationEngineError.invalidUpstreamEvent("xAI emitted an invalid content_block_start")
            }
        case "content_block_delta":
            try requireStarted(type)
            guard let index = value["index"]?.intValue, openBlocks.contains(index) else {
                throw TranslationEngineError.invalidUpstreamEvent("xAI emitted a delta for a closed block")
            }
        case "content_block_stop":
            try requireStarted(type)
            guard let index = value["index"]?.intValue, openBlocks.remove(index) != nil else {
                throw TranslationEngineError.invalidUpstreamEvent("xAI stopped an unopened content block")
            }
        case "message_delta":
            try requireStarted(type)
            sawMessageDelta = true
        case "message_stop":
            try requireStarted(type)
            guard openBlocks.isEmpty else {
                throw TranslationEngineError.invalidUpstreamEvent("xAI stopped a message with open content blocks")
            }
            terminal = true
        case "error":
            let error = value["error"] ?? value
            terminateWithError(
                status: 500,
                message: error["message"]?.stringValue ?? "xAI stream failed",
                upstreamType: error["type"]?.stringValue,
                into: &output)
            return
        case "ping":
            break
        default:
            // Open-list event tolerance: preserve future Anthropic/xAI events.
            break
        }

        if frame.event == type {
            output.append(frame.raw)
        } else {
            output.append(AnthropicSSE.frame(event: type, value: value))
        }
    }

    private func requireStarted(_ event: String) throws {
        guard started else {
            throw TranslationEngineError.invalidUpstreamEvent("xAI emitted \(event) before message_start")
        }
    }

    private mutating func terminateWithError(
        status: Int,
        message: String,
        upstreamType: String? = nil,
        into output: inout [Data]
    ) {
        guard !terminal else { return }
        if started {
            for index in openBlocks.sorted() { output.append(AnthropicSSE.blockStop(index: index)) }
            openBlocks.removeAll()
            if !sawMessageDelta {
                output.append(AnthropicSSE.messageDelta(
                    stopReason: "end_turn", usage: AnthropicUsage()))
                sawMessageDelta = true
            }
        }
        output.append(TranslationErrors.sseEvent(
            status: status, message: message, upstreamType: upstreamType))
        terminal = true
    }
}
