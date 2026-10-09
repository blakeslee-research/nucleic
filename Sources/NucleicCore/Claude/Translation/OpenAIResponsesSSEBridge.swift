import Foundation
import HydrangeaProtocol

/// Incrementally converts OpenAI Responses SSE bytes to the Anthropic Messages lifecycle.
public struct OpenAIResponsesSSEBridge: Sendable {
    public typealias Now = @Sendable () -> Date

    private enum BlockKind: Sendable {
        case text
        case thinking
        case tool(id: String, name: String)
    }

    private struct Block: Sendable {
        let index: Int
        let kind: BlockKind
        var emitted = ""
        var isOpen = true
    }

    private var parser = IncrementalSSEParser()
    private var blocks: [String: Block] = [:]
    private var doneItems = Set<String>()
    private var nextBlockIndex = 0
    private var started = false
    private var terminal = false
    private var sawToolCall = false
    private var responseID = "msg_\(UUID().uuidString.lowercased())"
    private var responseModel: String
    private var usage = AnthropicUsage()
    private let now: Now

    public private(set) var lastEmittedAt: Date?

    public init(model: String, now: @escaping Now = { Date() }) {
        self.responseModel = model
        self.now = now
    }

    /// Feed any byte-sized fragment. Every returned Data value is one complete Anthropic SSE frame.
    public mutating func feed(_ bytes: Data) throws -> [Data] {
        var output: [Data] = []
        for frame in parser.feed(bytes) {
            try consume(frame, into: &output)
        }
        return output
    }

    /// Flushes a final unterminated SSE frame and closes a stream that ended at `[DONE]`.
    public mutating func finish() throws -> [Data] {
        var output: [Data] = []
        for frame in parser.finish() { try consume(frame, into: &output) }
        if !started, !terminal {
            emit(TranslationErrors.sseEvent(
                status: 502, message: "upstream produced no events"), into: &output)
            terminal = true
        } else if !terminal {
            closeAllBlocks(into: &output)
            emit(AnthropicSSE.messageDelta(
                stopReason: Self.stopReason(upstreamReason: nil, sawToolCall: sawToolCall),
                usage: usage), into: &output)
            emit(AnthropicSSE.messageStop, into: &output)
            terminal = true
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

    /// Transport timers can call this during a silent upstream gap. The bridge owns no timer or I/O.
    public mutating func ping() -> Data {
        lastEmittedAt = now()
        return AnthropicSSE.ping
    }

    public static func stopReason(upstreamReason: String?, sawToolCall: Bool = false) -> String {
        switch upstreamReason?.lowercased() {
        case "length", "max_output_tokens", "max_tokens": return "max_tokens"
        case "stop_sequence": return "stop_sequence"
        case "tool_calls", "function_call", "tool_use": return "tool_use"
        case "content_filter", "refusal": return "refusal"
        case "context_length_exceeded", "model_context_window_exceeded":
            return "model_context_window_exceeded"
        case "pause_turn": return "pause_turn"
        case "stop", "completed", "end_turn": return sawToolCall ? "tool_use" : "end_turn"
        default: return sawToolCall ? "tool_use" : "end_turn"
        }
    }

    private mutating func consume(_ frame: SSEFrame, into output: inout [Data]) throws {
        guard !terminal else { return }
        if frame.isComment || frame.data.isEmpty { return }
        if frame.data == "[DONE]" {
            if !started { ensureStarted(into: &output) }
            closeAllBlocks(into: &output)
            emit(AnthropicSSE.messageDelta(
                stopReason: Self.stopReason(upstreamReason: nil, sawToolCall: sawToolCall),
                usage: usage), into: &output)
            emit(AnthropicSSE.messageStop, into: &output)
            terminal = true
            return
        }
        guard let event = OpenAIResponseEvent(data: frame.data, explicitEvent: frame.event) else {
            // Tolerate future or non-JSON keepalive events from the upstream.
            return
        }

        switch event.type {
        case "response.created":
            let response = event.value["response"] ?? event.value
            responseID = response["id"]?.stringValue ?? responseID
            responseModel = response["model"]?.stringValue ?? responseModel
            usage = Self.usage(from: response["usage"]) ?? usage
            ensureStarted(into: &output)

        case "response.output_item.added":
            ensureStarted(into: &output)
            if let item = event.value["item"] { consumeAddedItem(item, event: event.value, into: &output) }

        case "response.output_text.delta":
            ensureStarted(into: &output)
            let key = itemKey(event.value, prefix: "text")
            let delta = event.value["delta"]?.stringValue ?? ""
            let block = openBlock(key: key, kind: .text, into: &output)
            if !delta.isEmpty {
                emit(AnthropicSSE.blockDelta(index: block.index, delta: [
                    "type": "text_delta", "text": .string(delta),
                ]), into: &output)
                appendEmitted(delta, to: key)
            }

        case "response.output_text.done":
            ensureStarted(into: &output)
            let key = itemKey(event.value, prefix: "text")
            let full = event.value["text"]?.stringValue ?? ""
            emitUnsatisfied(full: full, key: key, kind: .text, deltaType: "text_delta", field: "text", into: &output)
            closeBlock(key: key, into: &output)

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            ensureStarted(into: &output)
            let key = itemKey(event.value, prefix: "reasoning")
            let delta = event.value["delta"]?.stringValue ?? ""
            guard !delta.isEmpty else { break }
            let block = openBlock(key: key, kind: .thinking, into: &output)
            emit(AnthropicSSE.blockDelta(index: block.index, delta: [
                "type": "thinking_delta", "thinking": .string(delta),
            ]), into: &output)
            appendEmitted(delta, to: key)

        case "response.function_call_arguments.delta":
            ensureStarted(into: &output)
            let key = itemKey(event.value, prefix: "tool")
            let delta = event.value["delta"]?.stringValue ?? ""
            let existing = blocks[key]
            let id = event.value["call_id"]?.stringValue ?? key
            let name = event.value["name"]?.stringValue ?? ""
            let block = existing ?? openBlock(key: key, kind: .tool(id: id, name: name), into: &output)
            if !delta.isEmpty {
                emit(AnthropicSSE.blockDelta(index: block.index, delta: [
                    "type": "input_json_delta", "partial_json": .string(delta),
                ]), into: &output)
                appendEmitted(delta, to: key)
            }

        case "response.function_call_arguments.done":
            ensureStarted(into: &output)
            let key = itemKey(event.value, prefix: "tool")
            ensureToolBlock(key: key, item: event.value, into: &output)
            let full = event.value["arguments"]?.stringValue ?? ""
            emitUnsatisfied(
                full: full, key: key, kind: blocks[key]?.kind ?? .tool(id: key, name: ""),
                deltaType: "input_json_delta", field: "partial_json", into: &output)

        case "response.output_item.done":
            ensureStarted(into: &output)
            if let item = event.value["item"] { consumeDoneItem(item, event: event.value, into: &output) }

        case "response.completed", "response.incomplete":
            let response = event.value["response"] ?? event.value
            responseID = response["id"]?.stringValue ?? responseID
            responseModel = response["model"]?.stringValue ?? responseModel
            usage = Self.usage(from: response["usage"]) ?? usage
            ensureStarted(into: &output)
            consumeFinalOutput(response["output"], into: &output)
            closeAllBlocks(into: &output)
            let reason = response["incomplete_details"]?["reason"]?.stringValue
                ?? response["finish_reason"]?.stringValue
                ?? (event.type == "response.incomplete" ? "max_output_tokens" : "completed")
            emit(AnthropicSSE.messageDelta(
                stopReason: Self.stopReason(upstreamReason: reason, sawToolCall: sawToolCall),
                usage: usage), into: &output)
            emit(AnthropicSSE.messageStop, into: &output)
            terminal = true

        case "response.failed", "error":
            ensureStarted(into: &output)
            let response = event.value["response"] ?? event.value
            let error = response["error"] ?? event.value["error"] ?? event.value
            let message = error["message"]?.stringValue ?? "OpenAI response stream failed"
            let type = error["type"]?.stringValue ?? error["code"]?.stringValue
            terminateWithError(
                status: status(for: type), message: message, upstreamType: type,
                requestID: response["id"]?.stringValue ?? responseID, into: &output)

        default:
            // Responses is an open event list. Unknown lifecycle additions must not terminate a turn.
            break
        }
    }

    private mutating func consumeAddedItem(
        _ item: JSONValue, event: JSONValue, into output: inout [Data]
    ) {
        guard item["type"]?.stringValue == "function_call" else { return }
        let key = itemKey(item, fallback: itemKey(event, prefix: "tool"), prefix: "tool")
        ensureToolBlock(key: key, item: item, into: &output)
        let arguments = item["arguments"]?.stringValue ?? ""
        if !arguments.isEmpty {
            emitUnsatisfied(
                full: arguments, key: key, kind: blocks[key]?.kind ?? .tool(id: key, name: ""),
                deltaType: "input_json_delta", field: "partial_json", into: &output)
        }
    }

    private mutating func consumeDoneItem(
        _ item: JSONValue, event: JSONValue, into output: inout [Data]
    ) {
        let type = item["type"]?.stringValue
        let fallback = itemKey(event, prefix: type == "function_call" ? "tool" : "item")
        let key = itemKey(item, fallback: fallback, prefix: "item")
        guard !doneItems.contains(key) else { return }
        switch type {
        case "function_call":
            ensureToolBlock(key: key, item: item, into: &output)
            emitUnsatisfied(
                full: item["arguments"]?.stringValue ?? "", key: key,
                kind: blocks[key]?.kind ?? .tool(id: key, name: ""),
                deltaType: "input_json_delta", field: "partial_json", into: &output)
            closeBlock(key: key, into: &output)
        case "reasoning":
            let summary = (item["summary"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined()
            if !summary.isEmpty {
                emitUnsatisfied(
                    full: summary, key: key, kind: .thinking,
                    deltaType: "thinking_delta", field: "thinking", into: &output)
            }
            closeBlock(key: key, into: &output)
            if let encrypted = item["encrypted_content"]?.stringValue, !encrypted.isEmpty {
                emitRedactedThinking(encrypted, into: &output)
            }
        case "message":
            let text = (item["content"]?.arrayValue ?? []).compactMap { content in
                content["type"]?.stringValue == "output_text" ? content["text"]?.stringValue : nil
            }.joined()
            if !text.isEmpty {
                emitUnsatisfied(
                    full: text, key: key, kind: .text,
                    deltaType: "text_delta", field: "text", into: &output)
                closeBlock(key: key, into: &output)
            }
        default:
            break
        }
        doneItems.insert(key)
    }

    private mutating func consumeFinalOutput(_ value: JSONValue?, into output: inout [Data]) {
        for item in value?.arrayValue ?? [] {
            consumeDoneItem(item, event: item, into: &output)
        }
    }

    @discardableResult
    private mutating func openBlock(
        key: String, kind: BlockKind, into output: inout [Data]
    ) -> Block {
        if let block = blocks[key] { return block }
        let block = Block(index: nextBlockIndex, kind: kind)
        nextBlockIndex += 1
        blocks[key] = block
        let content: JSONValue
        switch kind {
        case .text:
            content = ["type": "text", "text": ""]
        case .thinking:
            // OpenAI supplies a reasoning summary, not an Anthropic-verifiable signature. Keep the
            // summary as thinking but never manufacture an empty signature or signature delta.
            content = ["type": "thinking", "thinking": ""]
        case .tool(let id, let name):
            sawToolCall = true
            content = ["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]]
        }
        emit(AnthropicSSE.blockStart(index: block.index, block: content), into: &output)
        return block
    }

    private mutating func ensureToolBlock(key: String, item: JSONValue, into output: inout [Data]) {
        guard blocks[key] == nil else { return }
        let callID = item["call_id"]?.stringValue ?? item["id"]?.stringValue ?? key
        let name = item["name"]?.stringValue ?? ""
        _ = openBlock(key: key, kind: .tool(id: callID, name: name), into: &output)
    }

    private mutating func emitUnsatisfied(
        full: String, key: String, kind: BlockKind,
        deltaType: String, field: String, into output: inout [Data]
    ) {
        let block = blocks[key] ?? openBlock(key: key, kind: kind, into: &output)
        let delta: String
        if full.hasPrefix(block.emitted) {
            delta = String(full.dropFirst(block.emitted.count))
        } else if block.emitted.isEmpty {
            delta = full
        } else {
            return
        }
        guard !delta.isEmpty else { return }
        emit(AnthropicSSE.blockDelta(index: block.index, delta: [
            "type": .string(deltaType), field: .string(delta),
        ]), into: &output)
        appendEmitted(delta, to: key)
    }

    private mutating func appendEmitted(_ delta: String, to key: String) {
        guard var block = blocks[key] else { return }
        block.emitted += delta
        blocks[key] = block
    }

    private mutating func closeBlock(key: String, into output: inout [Data]) {
        guard var block = blocks[key], block.isOpen else { return }
        block.isOpen = false
        blocks[key] = block
        emit(AnthropicSSE.blockStop(index: block.index), into: &output)
    }

    private mutating func closeAllBlocks(into output: inout [Data]) {
        let open = blocks.filter { $0.value.isOpen }.sorted { $0.value.index < $1.value.index }
        for (key, _) in open { closeBlock(key: key, into: &output) }
    }

    private mutating func terminateWithError(
        status: Int,
        message: String,
        upstreamType: String? = nil,
        requestID: String? = nil,
        into output: inout [Data]
    ) {
        guard !terminal else { return }
        if started {
            closeAllBlocks(into: &output)
            emit(AnthropicSSE.messageDelta(
                stopReason: Self.stopReason(upstreamReason: nil, sawToolCall: sawToolCall),
                usage: usage), into: &output)
        }
        emit(TranslationErrors.sseEvent(
            status: status, message: message, upstreamType: upstreamType,
            requestID: requestID ?? responseID), into: &output)
        terminal = true
    }

    private mutating func emitRedactedThinking(_ encrypted: String, into output: inout [Data]) {
        let index = nextBlockIndex
        nextBlockIndex += 1
        emit(AnthropicSSE.blockStart(index: index, block: [
            "type": "redacted_thinking", "data": .string(encrypted),
        ]), into: &output)
        emit(AnthropicSSE.blockStop(index: index), into: &output)
    }

    private mutating func ensureStarted(into output: inout [Data]) {
        guard !started else { return }
        started = true
        emit(AnthropicSSE.messageStart(
            id: responseID.replacingOccurrences(of: "resp_", with: "msg_"),
            model: responseModel, usage: usage), into: &output)
    }

    private mutating func emit(_ data: Data, into output: inout [Data]) {
        output.append(data)
        lastEmittedAt = now()
    }

    private func itemKey(_ value: JSONValue, fallback: String? = nil, prefix: String) -> String {
        if let id = value["item_id"]?.stringValue ?? value["id"]?.stringValue { return id }
        if let callID = value["call_id"]?.stringValue { return callID }
        if let outputIndex = value["output_index"]?.intValue { return "\(prefix)-\(outputIndex)" }
        return fallback ?? "\(prefix)-\(nextBlockIndex)"
    }

    private static func usage(from value: JSONValue?) -> AnthropicUsage? {
        guard let value, value.objectValue != nil else { return nil }
        let totalInput = value["input_tokens"]?.intValue ?? 0
        let cached = value["input_tokens_details"]?["cached_tokens"]?.intValue
            ?? value["cached_tokens"]?.intValue ?? 0
        let cacheWrite = value["input_tokens_details"]?["cache_write_tokens"]?.intValue
            ?? value["cache_write_tokens"]?.intValue ?? 0
        return AnthropicUsage(
            inputTokens: max(0, totalInput - cached - cacheWrite),
            cacheCreationInputTokens: cacheWrite,
            cacheReadInputTokens: cached,
            outputTokens: value["output_tokens"]?.intValue ?? 0)
    }

    private func status(for errorType: String?) -> Int {
        let type = errorType?.lowercased() ?? ""
        if type.contains("rate") { return 429 }
        if type.contains("auth") || type.contains("api_key") { return 401 }
        if type.contains("overload") { return 529 }
        if type.contains("invalid") || type.contains("context") { return 400 }
        return 500
    }
}
