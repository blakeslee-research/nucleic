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

}
