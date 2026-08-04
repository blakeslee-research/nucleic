import Foundation
import Testing

@testable import NucleicCore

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

    @Test func terminalErrorsAndUnknownEventsAreSafe() {
        let events = decode("""
            {"type":"future_event","value":1}
            {"type":"error","message":"rate limited"}
            """)
        #expect(events.map(\.kind.tag) == ["raw", "error", "runFinished"])
        guard case .runFinished(let finished) = events.last?.kind else {
            Issue.record("missing runFinished"); return
        }
        #expect(finished.outcome == .errored)
    }

    @Test func stopReasonsMapToOutcomes() {
        #expect(GrokStreamDecoder.outcome(for: "end_turn") == .completed)
        #expect(GrokStreamDecoder.outcome(for: "cancelled") == .interrupted)
        #expect(GrokStreamDecoder.outcome(for: "max_turns_reached") == .maxTurns)
        #expect(GrokStreamDecoder.outcome(for: "failed") == .errored)
    }

    @Test func generatedHookCarriesThePerTurnEndpointAndCleansUp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-grok-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let hook = try GrokHookConfig.generate(
            inWorktree: root.path, serverURL: "http://127.0.0.1:9123/pre-tool-use",
            token: "turn-token")
        #expect(hook.configPath.lastPathComponent.hasPrefix("nucleic-"))
        #expect(hook.scriptPath.lastPathComponent.hasSuffix(".py"))
        #expect(hook.environment["GROK_FOLDER_TRUST"] == "0")
        let script = try String(contentsOf: hook.scriptPath, encoding: .utf8)
        let config = try String(contentsOf: hook.configPath, encoding: .utf8)
        #expect(script.contains("http://127.0.0.1:9123/pre-tool-use"))
        #expect(script.contains("Bearer turn-token"))
        #expect(config.contains(hook.scriptPath.path))

        hook.cleanup()
        #expect(!FileManager.default.fileExists(atPath: hook.configPath.path))
        #expect(!FileManager.default.fileExists(atPath: hook.scriptPath.path))
    }
}
