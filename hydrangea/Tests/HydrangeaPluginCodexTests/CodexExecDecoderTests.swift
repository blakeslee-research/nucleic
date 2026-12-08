import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// `CodexExecDecoder`: the `codex exec --json` snake_case/dotted surface (ADAPTERS §3), a
/// distinct schema from the app-server. The simple-turn case replays a real codex-cli 0.141.0
/// capture; the rest are source-shaped synthetic inputs for the tool/file/error items.
@Suite struct CodexExecDecoderTests {
    private func decodeLines(_ s: String) -> [CodexExecDecoder.Decoded] {
        let decoder = CodexExecDecoder()
        return s.split(separator: "\n").flatMap { decoder.decode(line: Data($0.utf8)) }
    }
    private func tags(_ d: [CodexExecDecoder.Decoded]) -> [String] { d.map(\.kind.tag) }

    @Test func realSimpleTurnCapture() throws {
        // A copy of the monorepo's fixtures/codex-exec capture, kept beside the test (Fixtures/).
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex-exec/0.141.0/01-simple-turn.jsonl")
        let out = decodeLines(try String(contentsOf: fixture, encoding: .utf8))

        #expect(tags(out) == ["sessionStarted", "assistantText", "usage", "turnCompleted"])
        guard case .sessionStarted(let s) = out[0].kind else { Issue.record("not sessionStarted"); return }
        #expect(s.backendSessionID == "019ee754-b04c-7d83-94b2-97cb7f137666")
        guard case .assistantText(let chunk) = out[1].kind else { Issue.record("not assistantText"); return }
        #expect(chunk.text == "pong")
        guard case .usage(let usage) = out[2].kind else { Issue.record("not usage"); return }
        #expect(usage.inputTokens == 14746)
        #expect(usage.cachedInputTokens == 14592)
        #expect(usage.outputTokens == 5)
    }

}
