import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// `CodexAppServerDecoder`: app-server notifications → normalized `AgentEvent` kinds
/// (ADAPTERS §2.5). Inputs here are **source-shaped synthetic** payloads built from the
/// confirmed `openai/codex` wire contract (`v2/{item,turn}.rs`, tagged camelCase items);
/// they become byte-level golden fixtures once a live `codex` capture lands (M3).
@Suite struct CodexAppServerDecoderTests {
    private func tags(_ decoded: [CodexAppServerDecoder.Decoded]) -> [String] {
        decoded.map(\.kind.tag)
    }

    @Test func commandExecutionStartsThenCompletesWithResult() {
        let decoder = CodexAppServerDecoder()
        let started = decoder.decode(
            method: "item/started",
            params: ["item": ["type": "commandExecution", "id": "c1",
                              "command": "ls -la", "cwd": "/repo", "status": "inProgress"]])
        #expect(tags(started) == ["toolCallStarted"])
        guard case .toolCallStarted(let call) = started[0].kind else { Issue.record("not toolCallStarted"); return }
        #expect(call.name == "Bash")
        #expect(call.input["command"]?.stringValue == "ls -la")

        let completed = decoder.decode(
            method: "item/completed",
            params: ["item": ["type": "commandExecution", "id": "c1", "command": "ls -la",
                              "status": "completed", "exitCode": 0, "aggregatedOutput": "a\nb"]])
        // No re-announce of toolCallStarted (dedup by id).
        #expect(tags(completed) == ["toolCallCompleted", "toolResult"])
        guard case .toolResult(let result) = completed[1].kind else { Issue.record("not toolResult"); return }
        #expect(result.isError == false)
        #expect(result.content.stringValue == "a\nb")
    }

    /// Replays a real `codex app-server` (codex-cli 0.141.0) turn capture through the decoder.
    /// Locks the byte-level wire layout against drift (ADAPTERS §4); the fixture was captured
    /// live, so this is golden, not synthetic.
    @Test func realCaptureDecodesToExpectedEvents() throws {
        // A copy of the monorepo's fixtures/codex-appserver capture, kept beside the test so the SDK
        // package runs it on its own (the target excludes Fixtures/ from its sources).
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeaPluginCodexTests
            .appendingPathComponent("Fixtures/codex-appserver/0.141.0/01-simple-turn.jsonl")
        let content = try String(contentsOf: fixture, encoding: .utf8)

        let decoder = CodexAppServerDecoder()
        var kinds: [AgentEvent.Kind] = []
        for line in content.split(separator: "\n") {
            let root = try JSONValue(parsing: String(line))
            guard let method = root["method"]?.stringValue else { continue }
            kinds.append(contentsOf: decoder.decode(method: method, params: root["params"] ?? .object([:])).map(\.kind))
        }

        let tagList = kinds.map(\.tag)
        // The streamed delta ("pong") + the final agentMessage, then token usage and turn
        // completion. The thread/started + turn/started + userMessage lines yield nothing
        // (sessionStarted is emitted by the backend from the thread/start response).
        #expect(tagList == ["assistantText", "assistantText", "usage", "turnCompleted"])

        guard case .assistantText(let delta) = kinds[0] else { Issue.record("not assistantText"); return }
        #expect(delta.text == "pong")
        #expect(delta.isPartial == true)  // the agentMessage/delta
        guard case .assistantText(let final) = kinds[1] else { Issue.record("not assistantText"); return }
        #expect(final.text == "pong")
        #expect(final.isPartial == false)  // the item/completed agentMessage
        guard case .usage(let usage) = kinds[2] else { Issue.record("not usage"); return }
        #expect(usage.inputTokens == 14746)
        #expect(usage.cachedInputTokens == 11520)
        #expect(usage.outputTokens == 5)
        #expect(usage.contextInputTokens == 14746 + 11520)
        guard case .turnCompleted(let tc) = kinds[3] else { Issue.record("not turnCompleted"); return }
        #expect(tc.stopReason == "completed")
    }

    // MARK: - fileChange item paths (conflict arbitration acquire side)
}
