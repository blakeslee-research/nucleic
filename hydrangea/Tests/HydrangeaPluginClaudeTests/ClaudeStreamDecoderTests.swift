import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol

@testable import HydrangeaPluginClaude

/// Tier-0 golden normalization (OBSERVABILITY B.3): recorded native line →
/// expected AgentEvent kinds, exact equality.
@Suite struct ClaudeStreamDecoderTests {
    @Test func simpleTurn() throws {
        let kinds = try Fixtures.decode("01-simple-turn")
        #expect(
            kinds == [
                .sessionStarted(
                    SessionStarted(
                        backendSessionID: "sess-claude-001",
                        model: "claude-fable-5-2",
                        cwd: "/tmp/demo",
                        toolNames: ["Bash", "Read", "Edit"])),
                .assistantText(
                    TextChunk(messageID: "msg_01", text: "Hello! Build is green.", isPartial: false)),
                .usage(
                    Usage(inputTokens: 12, cachedInputTokens: 100, outputTokens: 9, costUSD: 0.0042,
                        contextInputTokens: 112)),
                // A successful `result` is a TURN boundary in streaming mode; the
                // run's terminal runFinished is synthesized on process exit (§adapter).
                .turnCompleted(
                    TurnCompleted(
                        stopReason: nil,
                        usage: Usage(
                            inputTokens: 12, cachedInputTokens: 100, outputTokens: 9, costUSD: 0.0042,
                            contextInputTokens: 112))),
            ])
    }

    @Test func toolUseLifecycle() throws {
        let kinds = try Fixtures.decode("02-tool-approval")
        let expectedCall = ToolCall(
            toolCallID: "toolu_01", name: "Bash", input: ["command": "rm -rf build/"])
        #expect(kinds[1] == .toolCallStarted(expectedCall))
        #expect(kinds[2] == .toolCallCompleted(expectedCall))
        #expect(
            kinds[3]
                == .toolResult(
                    ToolResult(toolCallID: "toolu_01", content: "removed", isError: false)))
        #expect(
            kinds[4]
                == .assistantText(
                    TextChunk(
                        messageID: "msg_03", text: "Removed the build directory.", isPartial: false)))
    }

    /// M0 live-capture regression (2026-06-12): a denied Write produced a phantom
    /// fileChange. A failed/denied editing tool changed nothing on disk.
    @Test func deniedWriteEmitsNoFileChange() {
        let decoder = ClaudeStreamDecoder()
        let toolUse = #"{"type":"assistant","message":{"id":"m","role":"assistant","content":[{"type":"tool_use","id":"toolu_d","name":"Write","input":{"file_path":"/tmp/blocked.txt","content":"x"}}]},"session_id":"s"}"#
        let deniedResult = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_d","content":"Denied by user","is_error":true}]},"session_id":"s"}"#

        var kinds: [AgentEvent.Kind] = []
        for line in [toolUse, deniedResult] {
            kinds += decoder.decode(line: Data(line.utf8)).map(\.kind)
        }
        let hasFileChange = kinds.contains { if case .fileChange = $0 { return true } else { return false } }
        #expect(!hasFileChange)
    }

    @Test func unknownEventBecomesRawNotCrash() {
        let decoder = ClaudeStreamDecoder()
        let unknown = #"{"type":"hologram","payload":{"v":2}}"#
        let decoded = decoder.decode(line: Data(unknown.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].nativeType == "hologram")
        guard case .raw = decoded[0].kind else {
            Issue.record("expected .raw, got \(decoded[0].kind)")
            return
        }
    }
}

/// The recorded `stream-json` captures under `Fixtures/claude` (copies of the app's
/// `NucleicCoreTests/Fixtures/claude`, which the app's transcript tests keep using), read through
/// `#filePath` so the SDK package runs them on its own.
private enum Fixtures {
    static func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // HydrangeaPluginClaudeTests
            .appendingPathComponent("Fixtures/claude/\(name).ndjson")
    }

    static func lines(_ name: String) throws -> [Data] {
        // Split as bytes: on Linux, `Data.split` is ambiguous between the stdlib and Foundation.
        let bytes = [UInt8](try Data(contentsOf: url(name)))
        return bytes.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }

    /// Run a whole fixture through a fresh decoder, returning just the kinds.
    static func decode(_ name: String) throws -> [AgentEvent.Kind] {
        let decoder = ClaudeStreamDecoder()
        return try lines(name).flatMap { decoder.decode(line: $0).map(\.kind) }
    }
}
