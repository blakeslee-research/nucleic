import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginGrok

@Suite struct GrokStreamDecoderTests {
    private func decode(_ text: String) -> [GrokStreamDecoder.Decoded] {
        let decoder = GrokStreamDecoder(fallbackModel: "grok-build", fallbackCWD: "/repo")
        return text.split(separator: "\n").flatMap { decoder.decode(line: Data($0.utf8)) }
    }

    @Test func documentedHeadlessStreamMapsToNormalizedEvents() {
        let events = decode("""
            {"type":"thought","data":"Analyzing..."}
            {"type":"tool_call","toolCallId":"c1","kind":"read","status":"in_progress","rawInput":{"path":"README.md"}}
            {"type":"tool_call_update","toolCallId":"c1","status":"completed","content":[]}
            {"type":"text","data":"Done"}
            {"type":"usage","usage":{"input_tokens":10,"cache_read_input_tokens":20,"output_tokens":3,"reasoning_tokens":2}}
            {"type":"end","stopReason":"end_turn","sessionId":"session-1","usage":{"input_tokens":10,"cache_read_input_tokens":20,"output_tokens":3,"reasoning_tokens":2}}
            """)
        let tags = events.map(\.kind.tag)
        #expect(tags == [
            "thinking", "toolCallStarted", "toolCallCompleted", "toolResult",
            "assistantText", "usage", "sessionStarted", "usage", "turnCompleted", "runFinished",
        ])
        guard case .sessionStarted(let start) = events[6].kind else {
            Issue.record("missing session start"); return
        }
        #expect(start.backendSessionID == "session-1")
        #expect(start.model == "grok-build")
        guard case .usage(let usage) = events[5].kind else {
            Issue.record("missing usage"); return
        }
        #expect(usage.contextInputTokens == 30)
        #expect(usage.reasoningTokens == 2)
    }
}
