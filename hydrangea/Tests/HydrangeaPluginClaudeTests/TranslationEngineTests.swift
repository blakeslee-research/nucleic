import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaPluginClaude

@Suite struct TranslationEngineTests {
    private func target(_ sku: String = "gpt-6.1-sol") throws -> TranslationTarget {
        try #require(TranslationTarget.forSKU(sku, environment: { _ in nil }))
    }

    private func json(_ data: Data) throws -> JSONValue { try JSONValue(parsing: data) }

    private func openAIFrame(_ type: String, _ object: JSONValue) -> Data {
        var value = object.objectValue ?? [:]
        value["type"] = .string(type)
        return Data("event: \(type)\ndata: \(JSONValue.object(value).canonicalString())\n\n".utf8)
    }

    private func anthropicEvents(_ frames: [Data]) throws -> [JSONValue] {
        try frames.map { frame in
            let string = String(decoding: frame, as: UTF8.self)
            let dataLine = try #require(string.split(separator: "\n").first {
                $0.hasPrefix("data:")
            })
            return try JSONValue(parsing: String(dataLine.dropFirst(5)).trimmingCharacters(in: .whitespaces))
        }
    }

    private func eventTypes(_ frames: [Data]) throws -> [String] {
        try anthropicEvents(frames).compactMap { $0["type"]?.stringValue }
    }

    private var realisticRequest: Data {
        Data(#"""
        {
          "model":"gpt-6.1-sol",
          "system":[
            {"type":"text","text":"You are Claude Code.","cache_control":{"type":"ephemeral"}},
            {"type":"text","text":"Work carefully.","future_beta":true}
          ],
          "messages":[
            {"role":"user","content":[
              {"type":"text","text":"Inspect this image"},
              {"type":"image","source":{"type":"base64","media_type":"image/png","data":"aW1hZ2U="}}
            ]},
            {"role":"assistant","content":[
              {"type":"thinking","thinking":"I should inspect.","signature":"encrypted-one"},
              {"type":"redacted_thinking","data":"encrypted-two"},
              {"type":"text","text":"I'll read it."},
              {"type":"tool_use","id":"call_exact_1","name":"Read","input":{"path":"README.md"}}
            ]},
            {"role":"user","content":[
              {"type":"tool_result","tool_use_id":"call_exact_1","is_error":false,"content":[
                {"type":"text","text":"contents"},
                {"type":"image","source":{"type":"base64","media_type":"image/webp","data":"d2VicA=="}}
              ]}
            ]}
          ],
          "tools":[{
            "name":"Read","description":"Read a file","strict":true,
            "input_schema":{"type":"object","properties":{"path":{"type":"string"},"mode":{"enum":["text","bytes"]}},"required":["path"],"additionalProperties":false},
            "cache_control":{"type":"ephemeral"},"future_tool_field":"ignored"
          }],
          "tool_choice":{"type":"any","disable_parallel_tool_use":false},
          "thinking":{"type":"enabled","budget_tokens":10000},
          "output_config":{"effort":"xhigh"},
          "max_tokens":8192,"temperature":0.2,"top_p":0.9,
          "stop_sequences":["STOP"],"stream":true,
          "metadata":{"user_id":"opaque"},"future_top_level":{"enabled":true}
        }
        """#.utf8)
    }

    @Test func translationTargetsCoverEveryCatalogSKUWithoutProcessMutation() throws {
        let openAI = [
            "gpt-6-astra", "gpt-6.1-sol", "gpt-6-luna", "gpt-5.5", "gpt-5.4",
            "gpt-5.4-mini",
        ]
        for sku in openAI {
            let value = try #require(TranslationTarget.forSKU(sku, environment: { name in
                name == "TEST_TRANSLATION_OPENAI_UPSTREAM" ? "http://127.0.0.1:8123" : nil
            }))
            #expect(value.provider == .openAI)
            #expect(value.requestedSKU == sku)
            #expect(value.upstreamModelID == sku)
            #expect(value.backgroundModelID == "gpt-6-luna")
            #expect(value.baseURL.absoluteString == "http://127.0.0.1:8123")
        }
        let grok = try #require(TranslationTarget.forSKU("grok-4.7", environment: { _ in nil }))
        #expect(grok.provider == .xAI)
        #expect(grok.upstreamModelID == "grok-4.7")
        #expect(grok.backgroundModelID == "grok-4.3")
        let build = try #require(TranslationTarget.forSKU("grok-build", environment: { _ in nil }))
        #expect(build.upstreamModelID == "grok-code-fast-1")
        #expect(TranslationTarget.forSKU("claude-opus-5-5", environment: { _ in nil }) == nil)
        #expect(TranslationTarget.forSKU(nil, environment: { _ in nil }) == nil)
        #expect(TranslationTarget.forSKU("opencode", environment: { _ in nil }) == nil)
    }

    @Test func realisticClaudeCodeRequestMapsToResponsesWithoutLosingSchemaOrImages() throws {
        let output = try json(OpenAIResponsesTranslator.translate(
            request: realisticRequest, target: target()))
        #expect(output["model"]?.stringValue == "gpt-6.1-sol")
        #expect(output["instructions"]?.stringValue == "You are Claude Code.\nWork carefully.")
        #expect(output["max_output_tokens"]?.intValue == 8192)
        #expect(output["stream"]?.boolValue == true)
        #expect(output["store"]?.boolValue == false)
        #expect(output["include"]?[0]?.stringValue == "reasoning.encrypted_content")
        #expect(output["reasoning"]?["effort"]?.stringValue == "xhigh")
        #expect(output["reasoning"]?["summary"]?.stringValue == "auto")
        #expect(output["temperature"] == nil)
        #expect(output["top_p"] == nil)
        #expect(output["stop"] == nil)
        #expect(output["future_top_level"] == nil)

        let tools = try #require(output["tools"]?.arrayValue)
        #expect(tools.count == 1)
        #expect(tools[0]["strict"]?.boolValue == true)
        #expect(tools[0]["parameters"]?["properties"]?["mode"]?["enum"]?[1]?.stringValue == "bytes")
        #expect(tools[0]["cache_control"] == nil)
        #expect(output["tool_choice"]?.stringValue == "required")
        #expect(output["parallel_tool_calls"]?.boolValue == true)

        let input = try #require(output["input"]?.arrayValue)
        #expect(input.contains { $0["type"]?.stringValue == "function_call"
            && $0["call_id"]?.stringValue == "call_exact_1" })
        #expect(input.contains { $0["type"]?.stringValue == "function_call_output"
            && $0["call_id"]?.stringValue == "call_exact_1" })
        #expect(input.contains { item in
            (item["content"]?.arrayValue ?? []).contains {
                $0["image_url"]?.stringValue == "data:image/png;base64,aW1hZ2U="
            }
        })
        let reasoning = input.filter { $0["type"]?.stringValue == "reasoning" }
        #expect(reasoning.count == 2)
        #expect(reasoning[0]["encrypted_content"]?.stringValue == "encrypted-one")
        #expect(reasoning[1]["encrypted_content"]?.stringValue == "encrypted-two")
    }

    @Test func namedToolChoiceDisablesParallelCallsAndNonReasoningSamplingCanPass() throws {
        let data = Data(#"{"model":"gpt-x","max_tokens":20,"messages":[],"tools":[{"name":"Bash","input_schema":{"type":"object"}}],"tool_choice":{"type":"tool","name":"Bash","disable_parallel_tool_use":true},"temperature":0.4,"top_p":0.8,"stop_sequences":["done"]}"#.utf8)
        let custom = TranslationTarget(
            provider: .openAI, baseURL: URL(string: "https://example.test")!, requestedSKU: "gpt-x",
            upstreamModelID: "chat-model", backgroundModelID: "small")
        let output = try json(OpenAIResponsesTranslator.translate(request: data, target: custom))
        #expect(output["tool_choice"]?["type"]?.stringValue == "function")
        #expect(output["tool_choice"]?["name"]?.stringValue == "Bash")
        #expect(output["parallel_tool_calls"]?.boolValue == false)
        #expect(output["temperature"]?.numberValue == 0.4)
        #expect(output["top_p"]?.numberValue == 0.8)
        #expect(output["stop"]?[0]?.stringValue == "done")
    }

    @Test func unsupportedAnthropicServerToolsFailCleanly() throws {
        let data = Data(#"{"model":"gpt-6.1-sol","messages":[],"max_tokens":10,"tools":[{"type":"web_search_20250305","name":"web_search","input_schema":{"type":"object"}}]}"#.utf8)
        do {
            _ = try OpenAIResponsesTranslator.translate(request: data, target: target())
            Issue.record("server tool should not be translated as a client function")
        } catch let error as TranslationEngineError {
            #expect(error.description.contains("no local OpenAI executor"))
        }
    }

    @Test func textOnlyStreamEmitsTheCompleteAnthropicLifecycle() throws {
        var bridge = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        var frames: [Data] = []
        frames += try bridge.feed(openAIFrame("response.created", [
            "response": ["id": "resp_1", "model": "gpt-6.1-sol"],
        ]))
        frames += try bridge.feed(openAIFrame("response.output_text.delta", [
            "item_id": "msg_1", "output_index": 0, "delta": "Hel",
        ]))
        frames += try bridge.feed(openAIFrame("response.output_text.done", [
            "item_id": "msg_1", "output_index": 0, "text": "Hello",
        ]))
        frames += try bridge.feed(openAIFrame("response.completed", [
            "response": ["id": "resp_1", "status": "completed", "output": [],
                "usage": ["input_tokens": 4, "output_tokens": 2]],
        ]))
        let types = try eventTypes(frames)
        #expect(types == [
            "message_start", "content_block_start", "content_block_delta", "content_block_delta",
            "content_block_stop", "message_delta", "message_stop",
        ])
        let events = try anthropicEvents(frames)
        #expect(events[0]["message"]?["id"]?.stringValue == "msg_1")
        #expect(events[2]["delta"]?["text"]?.stringValue == "Hel")
        #expect(events[3]["delta"]?["text"]?.stringValue == "lo")
        #expect(events[5]["delta"]?["stop_reason"]?.stringValue == "end_turn")
    }

    @Test func parallelToolCallsKeepIDsAndIncrementalArgumentDeltas() throws {
        var bridge = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        var frames = try bridge.feed(openAIFrame("response.created", ["response": ["id": "resp_tools"]]))
        frames += try bridge.feed(openAIFrame("response.output_item.added", [
            "output_index": 0, "item": ["type": "function_call", "id": "fc_1", "call_id": "call_A", "name": "Read", "arguments": ""],
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.added", [
            "output_index": 1, "item": ["type": "function_call", "id": "fc_2", "call_id": "call_B", "name": "Glob", "arguments": ""],
        ]))
        frames += try bridge.feed(openAIFrame("response.function_call_arguments.delta", [
            "item_id": "fc_1", "output_index": 0, "delta": "{\"pa",
        ]))
        frames += try bridge.feed(openAIFrame("response.function_call_arguments.delta", [
            "item_id": "fc_2", "output_index": 1, "delta": "{\"pat",
        ]))
        frames += try bridge.feed(openAIFrame("response.function_call_arguments.delta", [
            "item_id": "fc_1", "output_index": 0, "delta": "th\":\"a\"}",
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.done", [
            "output_index": 0, "item": ["type": "function_call", "id": "fc_1", "call_id": "call_A", "name": "Read", "arguments": "{\"path\":\"a\"}"],
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.done", [
            "output_index": 1, "item": ["type": "function_call", "id": "fc_2", "call_id": "call_B", "name": "Glob", "arguments": "{\"pattern\":\"*\"}"],
        ]))
        frames += try bridge.feed(openAIFrame("response.completed", [
            "response": ["status": "completed", "output": [], "usage": ["input_tokens": 20, "output_tokens": 5]],
        ]))

        let events = try anthropicEvents(frames)
        let starts = events.filter { $0["type"]?.stringValue == "content_block_start" }
        #expect(starts.count == 2)
        #expect(starts[0]["content_block"]?["id"]?.stringValue == "call_A")
        #expect(starts[1]["content_block"]?["id"]?.stringValue == "call_B")
        let partials = events.compactMap { $0["delta"]?["partial_json"]?.stringValue }
        #expect(partials[0] == "{\"pa")
        #expect(partials[1] == "{\"pat")
        #expect(partials.joined().contains("th\":\"a\"}"))
        #expect(events.filter { $0["type"]?.stringValue == "content_block_stop" }.count == 2)
        #expect(events.last { $0["type"]?.stringValue == "message_delta" }?["delta"]?["stop_reason"]?.stringValue == "tool_use")
    }

    @Test func thinkingTextToolAndEncryptedReasoningKeepTheirOrder() throws {
        var bridge = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        var frames = try bridge.feed(openAIFrame("response.created", ["response": ["id": "resp_mix"]]))
        frames += try bridge.feed(openAIFrame("response.reasoning_summary_text.delta", [
            "item_id": "r1", "output_index": 0, "delta": "Plan",
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.done", [
            "output_index": 0, "item": ["type": "reasoning", "id": "r1", "summary": [["type": "summary_text", "text": "Plan"]], "encrypted_content": "opaque-r1"],
        ]))
        frames += try bridge.feed(openAIFrame("response.output_text.delta", [
            "item_id": "m1", "output_index": 1, "delta": "Using a tool",
        ]))
        frames += try bridge.feed(openAIFrame("response.output_text.done", [
            "item_id": "m1", "output_index": 1, "text": "Using a tool",
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.added", [
            "output_index": 2, "item": ["type": "function_call", "id": "f1", "call_id": "call_1", "name": "Bash", "arguments": "{}"],
        ]))
        frames += try bridge.feed(openAIFrame("response.output_item.done", [
            "output_index": 2, "item": ["type": "function_call", "id": "f1", "call_id": "call_1", "name": "Bash", "arguments": "{}"],
        ]))
        frames += try bridge.feed(openAIFrame("response.completed", ["response": ["output": []]]))
        let events = try anthropicEvents(frames)
        let starts = events.filter { $0["type"]?.stringValue == "content_block_start" }
        #expect(starts.map { $0["content_block"]?["type"]?.stringValue } == [
            "thinking", "redacted_thinking", "text", "tool_use",
        ])
        #expect(starts.map { $0["index"]?.intValue } == [0, 1, 2, 3])
        #expect(starts[0]["content_block"]?["signature"] == nil)
        #expect(starts[1]["content_block"]?["data"]?.stringValue == "opaque-r1")
    }

    @Test func emptyThinkingSignatureIsToleratedButNeverForwardedAsEncryptedReasoning() throws {
        let input = Data(#"{"model":"gpt-6.1-sol","messages":[{"role":"assistant","content":[{"type":"thinking","thinking":"summary","signature":""}]}]}"#.utf8)
        let output = try json(OpenAIResponsesTranslator.translate(request: input, target: target()))
        let reasoning = try #require(output["input"]?.arrayValue?.first)
        #expect(reasoning["type"]?.stringValue == "reasoning")
        #expect(reasoning["summary"]?[0]?["text"]?.stringValue == "summary")
        #expect(reasoning["encrypted_content"] == nil)
    }

    @Test func stopReasonsAreMappedWithoutCollapsingToolUse() {
        let cases: [(String?, Bool, String)] = [
            ("stop", false, "end_turn"), ("length", false, "max_tokens"),
            ("tool_calls", false, "tool_use"), ("content_filter", false, "refusal"),
            ("refusal", false, "refusal"), ("stop_sequence", false, "stop_sequence"),
            ("context_length_exceeded", false, "model_context_window_exceeded"),
            ("stop", true, "tool_use"),
        ]
        for (upstream, sawTool, expected) in cases {
            #expect(OpenAIResponsesSSEBridge.stopReason(
                upstreamReason: upstream, sawToolCall: sawTool) == expected)
        }
    }

    @Test func usageSeparatesUncachedReadAndWriteTokens() throws {
        var bridge = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        var frames = try bridge.feed(openAIFrame("response.created", ["response": ["id": "resp_usage"]]))
        frames += try bridge.feed(openAIFrame("response.completed", [
            "response": ["output": [], "usage": [
                "input_tokens": 100,
                "input_tokens_details": ["cached_tokens": 30, "cache_write_tokens": 10],
                "output_tokens": 7,
            ]],
        ]))
        let events = try anthropicEvents(frames)
        let delta = try #require(events.last {
            $0["type"]?.stringValue == "message_delta"
        })
        #expect(delta["usage"]?["input_tokens"]?.intValue == 60)
        #expect(delta["usage"]?["cache_read_input_tokens"]?.intValue == 30)
        #expect(delta["usage"]?["cache_creation_input_tokens"]?.intValue == 10)
        #expect(delta["usage"]?["output_tokens"]?.intValue == 7)
        #expect(delta["usage"]?["total_cost_usd"] == nil)
    }

    @Test func midStreamFailureClosesBlocksThenEmitsAnthropicError() throws {
        var bridge = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        var frames = try bridge.feed(openAIFrame("response.created", ["response": ["id": "resp_fail"]]))
        frames += try bridge.feed(openAIFrame("response.output_text.delta", ["item_id": "m", "delta": "partial"] ))
        frames += try bridge.feed(openAIFrame("response.failed", [
            "response": ["id": "req_upstream", "error": ["type": "rate_limit_error", "message": "quota exhausted"]],
        ]))
        let types = try eventTypes(frames)
        let events = try anthropicEvents(frames)
        #expect(types.suffix(3) == ["content_block_stop", "message_delta", "error"])
        let error = try #require(events.last)
        #expect(error["error"]?["type"]?.stringValue == "rate_limit_error")
        #expect(error["error"]?["message"]?.stringValue == "quota exhausted")
        #expect(!types.contains("message_stop"))
    }

    @Test func fragmentedBytesUnknownEventsAndPingAreSafe() throws {
        var bridge = OpenAIResponsesSSEBridge(
            model: "gpt-6.1-sol", now: { Date(timeIntervalSince1970: 42) })
        let stream = openAIFrame("response.created", ["response": ["id": "resp_utf8"]])
            + openAIFrame("response.future.beta", ["future": ["x": 1]])
            + openAIFrame("response.output_text.delta", ["item_id": "m", "delta": "héllo 👋"])
            + Data("data: [DONE]\n\n".utf8)
        var output: [Data] = []
        for byte in stream { output += try bridge.feed(Data([byte])) }
        let events = try anthropicEvents(output)
        #expect(events.contains {
            $0["delta"]?["text"]?.stringValue == "héllo 👋"
        })
        #expect(bridge.lastEmittedAt == Date(timeIntervalSince1970: 42))
        let ping = bridge.ping()
        #expect(String(decoding: ping, as: UTF8.self).contains("event: ping"))
    }

    @Test func xAIShimRewritesModelAndStripsOnlyItsDocumentedUnsupportedSurface() throws {
        let xai = try #require(TranslationTarget.forSKU("grok-build", environment: { _ in nil }))
        let input = Data(#"""
        {"model":"grok-build","messages":[{"role":"user","content":[{"type":"text","text":"hi","cache_control":{"type":"ephemeral"},"future_content":1}]}],"system":[{"type":"text","text":"sys","cache_control":{"type":"ephemeral"}}],"max_tokens":100,"thinking":{"type":"adaptive"},"output_config":{"effort":"high"},"context_management":{"edits":[]},"cache_control":{"type":"ephemeral"},"tools":[{"name":"Bash","description":"run","input_schema":{"type":"object"},"cache_control":{"type":"ephemeral"},"defer_loading":true}],"tool_choice":{"type":"auto"},"metadata":{"user_id":"u"},"future_top":true}
        """#.utf8)
        let output = try json(XAIMessagesShim.rewriteRequest(input, target: xai))
        #expect(output["model"]?.stringValue == "grok-code-fast-1")
        #expect(output["thinking"] == nil)
        #expect(output["output_config"] == nil)
        #expect(output["context_management"] == nil)
        #expect(output["future_top"] == nil)
        #expect(output["messages"]?[0]?["content"]?[0]?["future_content"]?.intValue == 1)
        #expect(output["messages"]?[0]?["content"]?[0]?["cache_control"] == nil)
        #expect(output["tools"]?[0]?["defer_loading"] == nil)
        #expect(output["tools"]?[0]?["input_schema"]?["type"]?.stringValue == "object")
        #expect(output["stream"]?.boolValue == false)
    }

    @Test func xAIDataOnlySSEIsNamedAndCorrectNamedSSEPassesThrough() throws {
        var bridge = XAIMessagesSSEBridge()
        let values: [JSONValue] = [
            ["type": "message_start", "message": ["id": "m"]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "ok"]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 1]],
        ]
        var output: [Data] = []
        for value in values {
            output += try bridge.feed(Data("data: \(value.canonicalString())\n\n".utf8))
        }
        output += try bridge.feed(Data("data: [DONE]\n\n".utf8))
        let types = try eventTypes(output)
        #expect(types == [
            "message_start", "content_block_start", "content_block_delta", "content_block_stop",
            "message_delta", "message_stop",
        ])

        let named = AnthropicSSE.frame(event: "message_start", value: [
            "type": "message_start", "message": ["id": "m2"],
        ])
        var passthrough = XAIMessagesSSEBridge()
        let passedThrough = try passthrough.feed(named)
        #expect(passedThrough == [named])
    }

    @Test func emptySuccessfulStreamsAlwaysEndInAnAnthropicError() throws {
        var openAI = OpenAIResponsesSSEBridge(model: "gpt-6.1-sol")
        let openAIEvents = try anthropicEvents(try openAI.finish())
        #expect(openAIEvents.map { $0["type"]?.stringValue } == ["error"])
        #expect(openAIEvents[0]["error"]?["type"]?.stringValue == "api_error")
        #expect(openAIEvents[0]["error"]?["message"]?.stringValue == "upstream produced no events")

        var xAI = XAIMessagesSSEBridge()
        let xAIEvents = try anthropicEvents(try xAI.finish())
        #expect(xAIEvents.map { $0["type"]?.stringValue } == ["error"])
        #expect(xAIEvents[0]["error"]?["type"]?.stringValue == "api_error")
        #expect(xAIEvents[0]["error"]?["message"]?.stringValue == "upstream produced no events")
    }

    @Test func xAIMidStreamErrorClosesBlocksAndTerminatesWithError() throws {
        var bridge = XAIMessagesSSEBridge()
        var frames = try bridge.feed(Data(
            "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}\n\n".utf8))
        frames += try bridge.feed(Data(
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n".utf8))
        frames += try bridge.feed(Data(
            "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded\",\"message\":\"busy\"}}\n\n".utf8))
        #expect(try eventTypes(frames).suffix(3) == [
            "content_block_stop", "message_delta", "error",
        ])
    }

    @Test func xAIInvalidLifecycleAndStreamErrorsNormalize() throws {
        var invalid = XAIMessagesSSEBridge()
        let delta = Data("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{}}\n\n".utf8)
        #expect(throws: TranslationEngineError.self) { try invalid.feed(delta) }

        var failing = XAIMessagesSSEBridge()
        _ = try failing.feed(Data("data: {\"type\":\"message_start\",\"message\":{}}\n\n".utf8))
        let errors = try failing.feed(Data("data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded\",\"message\":\"busy\"}}\n\n".utf8))
        let events = try anthropicEvents(errors)
        let error = try #require(events.last)
        #expect(error["error"]?["type"]?.stringValue == "overloaded_error")
        #expect(error["error"]?["message"]?.stringValue == "busy")
    }

    @Test func HTTPErrorNormalizationPreservesWordingRetryAfterAndAnthropicBodies() throws {
        let body = Data(#"{"error":{"type":"rate_limit_exceeded","message":"Try tomorrow"}}"#.utf8)
        let response = TranslationErrors.response(
            status: 429, upstreamBody: body, upstreamHeaders: [("Retry-After", "17")],
            requestID: "req_local")
        let normalized = try json(response.body)
        #expect(normalized["error"]?["type"]?.stringValue == "rate_limit_error")
        #expect(normalized["error"]?["message"]?.stringValue == "Try tomorrow")
        #expect(response.headers.contains { $0.name == "retry-after" && $0.value == "17" })

        let anthropic = Data(#"{"type":"error","error":{"type":"permission_error","message":"no"},"request_id":"req_existing"}"#.utf8)
        #expect(TranslationErrors.response(status: 403, upstreamBody: anthropic).body == anthropic)
    }

    @Test func effortMappingUsesExplicitValueThenBudgetHeuristic() throws {
        let explicit = [
            ("none", "none"), ("low", "low"), ("medium", "medium"), ("high", "high"),
            ("xhigh", "xhigh"), ("max", "max"), ("ultra", "max"),
        ]
        for (effort, expected) in explicit {
            let request = try AnthropicMessagesRequest(data: Data(#"{"model":"m","messages":[],"output_config":{"effort":"\#(effort)"}}"#.utf8))
            #expect(TranslationEffort.openAI(from: request) == expected)
        }
        let budgets = [(1_000, "low"), (3_999, "low"), (4_000, "medium"),
            (15_999, "medium"), (16_000, "high"), (50_000, "high")]
        for (budget, expected) in budgets {
            let data = Data("{\"model\":\"m\",\"messages\":[],\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":\(budget)}}".utf8)
            #expect(TranslationEffort.openAI(from: try AnthropicMessagesRequest(data: data)) == expected)
        }
        let adaptive = try AnthropicMessagesRequest(data: Data(#"{"model":"m","messages":[],"thinking":{"type":"adaptive"}}"#.utf8))
        #expect(TranslationEffort.openAI(from: adaptive) == "medium")
    }

    @Test func tokenEstimatorCountsToolsImagesAndBiasesAboveNaiveText() throws {
        let minimal = Data(#"{"model":"m","system":"123456789012","messages":[{"role":"user","content":"abcdefghijkl"}]}"#.utf8)
        let rich = Data(#"{"model":"m","system":"123456789012","messages":[{"role":"user","content":[{"type":"text","text":"abcdefghijkl"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"aW1hZ2U="}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_image","content":[{"type":"image","source":{"type":"base64","media_type":"image/webp","data":"d2VicA=="}}]}]}],"tools":[{"name":"Complex","description":"A schema","input_schema":{"type":"object","properties":{"path":{"type":"string"},"flags":{"type":"array","items":{"type":"string"}}},"required":["path"]}}]}"#.utf8)
        let minimalCount = try json(TranslationTokenEstimator.response(for: minimal))["input_tokens"]?.intValue
        let richCount = try json(TranslationTokenEstimator.response(for: rich))["input_tokens"]?.intValue
        let requiredMinimalCount = try #require(minimalCount)
        let requiredRichCount = try #require(richCount)
        #expect(requiredMinimalCount > 8) // naive ASCII chars / 4 is six tokens here
        #expect(requiredRichCount > requiredMinimalCount + 4_000)
    }
}
