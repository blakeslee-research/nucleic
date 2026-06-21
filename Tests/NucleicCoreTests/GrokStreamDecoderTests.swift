import Foundation
import Testing

@testable import NucleicCore

/// `GrokStreamDecoder`: xAI's `streaming-json` vocab (`session.*`/`model.*`/`tool.*`) →
/// normalized `AgentEvent`s (GROK_ADAPTER §2). The wire schema is inferred until a Phase 0
/// live capture re-pins it; these fixtures *are* that spec in the meantime, so re-recording on
/// a CLI upgrade is the protocol-drift regression signal.
@Suite struct GrokStreamDecoderTests {
    private func decodeLines(_ s: String) -> [GrokStreamDecoder.Decoded] {
        let decoder = GrokStreamDecoder()
        return s.split(separator: "\n").flatMap { decoder.decode(line: Data($0.utf8)) }
    }
    private func tags(_ d: [GrokStreamDecoder.Decoded]) -> [String] { d.map(\.kind.tag) }

    private func fixture(_ name: String) throws -> String {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repoRoot.appendingPathComponent("fixtures/grok/0.1.0/\(name)"),
            encoding: .utf8)
    }

    @Test func simpleTurnFixture() throws {
        let out = decodeLines(try fixture("01-simple-turn.jsonl"))
        #expect(tags(out) == ["sessionStarted", "thinking", "assistantText", "usage", "turnCompleted"])

        guard case .sessionStarted(let s) = out[0].kind else { Issue.record("not sessionStarted"); return }
        #expect(s.backendSessionID == "grok-sess-001")
        #expect(s.model == "grok-code-fast")
        #expect(s.cwd == "/tmp/nucleic-grok-demo")
        #expect(s.toolNames == ["read_file", "write_file", "run_command"])

        guard case .thinking(let think) = out[1].kind else { Issue.record("not thinking"); return }
        #expect(think.text == "The user said ping, so I should reply pong.")
        #expect(think.isPartial == false)

        guard case .assistantText(let msg) = out[2].kind else { Issue.record("not assistantText"); return }
        #expect(msg.text == "pong")

        guard case .usage(let usage) = out[3].kind else { Issue.record("not usage"); return }
        #expect(usage.inputTokens == 1200)
        #expect(usage.cachedInputTokens == 1000)
        #expect(usage.outputTokens == 3)
        #expect(usage.reasoningTokens == 8)
        #expect(usage.costUSD == 0.0012)
        #expect(usage.contextInputTokens == 2200)  // input + cached

        guard case .turnCompleted(let turn) = out[4].kind else { Issue.record("not turnCompleted"); return }
        #expect(turn.stopReason == "completed")
    }

    @Test func fileChangeFixtureSynthesizesAddOnSuccess() throws {
        let out = decodeLines(try fixture("02-file-change.jsonl"))
        #expect(tags(out) == [
            "sessionStarted", "toolCallStarted", "toolCallCompleted", "toolResult", "fileChange",
            "assistantText", "usage", "turnCompleted",
        ])
        guard case .fileChange(let change) = out[4].kind else { Issue.record("not fileChange"); return }
        #expect(change.path == "hello.txt")
        #expect(change.kind == .add)
        #expect(change.toolCallID == "call_1")
    }

    @Test func toolCallStartedIsDedupedByID() {
        // A repeated tool.call for the same id announces toolCallStarted once, completed each time.
        let out = decodeLines("""
            {"type":"tool.call","id":"c1","name":"run_command","input":{"command":"ls"}}
            {"type":"tool.call","id":"c1","name":"run_command","input":{"command":"ls"}}
            """)
        #expect(tags(out) == ["toolCallStarted", "toolCallCompleted", "toolCallCompleted"])
        guard case .toolCallStarted(let call) = out[0].kind else { Issue.record("not toolCallStarted"); return }
        #expect(call.name == "run_command")
        #expect(call.input["command"]?.stringValue == "ls")
    }

    @Test func failedWriteEmitsNoFileChange() {
        // A denied/failed write changed nothing — no fileChange is synthesized (mirrors Claude).
        let out = decodeLines("""
            {"type":"tool.call","id":"w1","name":"write_file","input":{"path":"a.txt","content":"x"}}
            {"type":"tool.result","id":"w1","output":"permission denied","is_error":true}
            """)
        #expect(tags(out) == ["toolCallStarted", "toolCallCompleted", "toolResult"])
        guard case .toolResult(let result) = out[2].kind else { Issue.record("not toolResult"); return }
        #expect(result.isError == true)
    }

    @Test func editToolMapsToUpdate() {
        let out = decodeLines("""
            {"type":"tool.call","id":"e1","name":"edit_file","input":{"path":"b.swift"}}
            {"type":"tool.result","id":"e1","output":"ok","is_error":false}
            """)
        let change = out.compactMap { d -> FileChange? in
            if case .fileChange(let fc) = d.kind { return fc }
            return nil
        }.first
        #expect(change?.path == "b.swift")
        #expect(change?.kind == .update)
    }

    @Test func partialDeltasAreMarkedPartial() {
        let out = decodeLines("""
            {"type":"model.delta","message_id":"m1","kind":"text","text":"po"}
            {"type":"model.delta","message_id":"m1","kind":"text","text":"ng"}
            {"type":"model.delta","message_id":"m1","kind":"thinking","text":"hmm"}
            """)
        #expect(tags(out) == ["assistantText", "assistantText", "thinking"])
        guard case .assistantText(let chunk) = out[0].kind else { Issue.record("not assistantText"); return }
        #expect(chunk.text == "po")
        #expect(chunk.isPartial == true)
        guard case .thinking(let think) = out[2].kind else { Issue.record("not thinking"); return }
        #expect(think.isPartial == true)
    }

    @Test func errorOutcomeFinishesTheRun() {
        let out = decodeLines("""
            {"type":"session.end","outcome":"error","message":"the model failed","duration_ms":12}
            """)
        #expect(tags(out) == ["runFinished"])
        guard case .runFinished(let finished) = out[0].kind else { Issue.record("not runFinished"); return }
        #expect(finished.outcome == .errored)
        #expect(finished.finalText == "the model failed")
        #expect(finished.durationMs == 12)
    }

    @Test func maxTurnsOutcomeMapsToMaxTurns() {
        let out = decodeLines(#"{"type":"session.end","outcome":"max_turns"}"#)
        guard case .runFinished(let finished) = out.last?.kind else { Issue.record("not runFinished"); return }
        #expect(finished.outcome == .maxTurns)
    }

    @Test func explicitErrorEventSurfaces() {
        let out = decodeLines(#"{"type":"error","message":"rate limited","recoverable":true}"#)
        #expect(tags(out) == ["error"])
        guard case .error(let err) = out[0].kind else { Issue.record("not error"); return }
        #expect(err.message == "rate limited")
        #expect(err.recoverable == true)
    }

    @Test func unknownLineBecomesRaw() {
        // Lenient by contract: an unrecognized event is passthrough, never a trap (drift signal).
        let out = decodeLines(#"{"type":"telemetry.heartbeat","seq":7}"#)
        #expect(tags(out) == ["raw"])
        #expect(out[0].nativeType == "telemetry.heartbeat")
    }

    @Test func sessionStartIsSurfacedOnce() {
        // Like Claude's system/init, a repeated session.start is suppressed after the first.
        let out = decodeLines("""
            {"type":"session.start","session_id":"s1","model":"grok-4"}
            {"type":"session.start","session_id":"s1","model":"grok-4"}
            """)
        #expect(tags(out) == ["sessionStarted"])
    }

    @Test func reasoningEffortMapsOntoGrokLadder() {
        // Grok's --reasoning-effort accepts none|low|medium|high (default high). The shared
        // names pass through; Claude's higher rungs + orchestra saturate at high; minimal→none;
        // an absent/unknown effort defaults to high — so the flag always gets a valid value.
        #expect(GrokBuildBackend.grokReasoningEffort(from: "none") == "none")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "minimal") == "none")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "low") == "low")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "medium") == "medium")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "high") == "high")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "xhigh") == "high")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "max") == "high")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "orchestra") == "high")
        #expect(GrokBuildBackend.grokReasoningEffort(from: nil) == "high")
        #expect(GrokBuildBackend.grokReasoningEffort(from: "") == "high")
    }
}
