import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginACP

/// `ACPDecoder`: Grok's **ACP** `session/update` notifications → normalized `AgentEvent`s
/// (BACKEND_PROTOCOL §3). Unlike the previous inferred streaming-json vocab, these shapes are
/// pinned to the published Agent Client Protocol schema. Note ACP carries no session-start /
/// turn-complete / usage *notifications* — those are synthesized by `ACPBackend` from the
/// handshake + the `session/prompt` response — so the decoder's surface is message/thought
/// chunks, tool calls, and (synthesized) file changes.
@Suite struct ACPDecoderTests {
    /// Decode a stream of `session/update` notification lines (one JSON object per line).
    private func decodeNotifications(_ s: String) -> [ACPDecoder.Decoded] {
        let decoder = ACPDecoder()
        return s.split(separator: "\n").flatMap { line -> [ACPDecoder.Decoded] in
            guard let msg = try? JSONValue(parsing: Data(line.utf8)),
                let method = msg["method"]?.stringValue
            else { return [] }
            return decoder.decode(method: method, params: msg["params"] ?? .object([:]))
        }
    }
    private func tags(_ d: [ACPDecoder.Decoded]) -> [String] { d.map(\.kind.tag) }

    /// A copy of the monorepo's fixtures/grok/acp captures, kept beside the test (Fixtures/).
    private func fixture(_ name: String) throws -> String {
        try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/acp/\(name)"),
            encoding: .utf8)
    }

    @Test func simpleTurnFixture() throws {
        let out = decodeNotifications(try fixture("01-simple-turn.jsonl"))
        #expect(tags(out) == ["thinking", "assistantText"])

        guard case .thinking(let think) = out[0].kind else { Issue.record("not thinking"); return }
        #expect(think.text == "The user said ping, so I should reply pong.")
        #expect(think.isPartial == true)  // ACP streams content as chunks

        guard case .assistantText(let msg) = out[1].kind else { Issue.record("not assistantText"); return }
        #expect(msg.text == "pong")
        #expect(msg.messageID == "m1")
    }

    @Test func fileChangeFixtureSynthesizesUpdateOnSuccess() throws {
        let out = decodeNotifications(try fixture("02-file-change.jsonl"))
        #expect(tags(out) == [
            "toolCallStarted", "toolCallCompleted", "toolResult", "fileChange", "assistantText",
        ])
        guard case .toolCallStarted(let call) = out[0].kind else { Issue.record("not toolCallStarted"); return }
        #expect(call.name == "Edit")  // ACP kind "edit" → Nucleic "Edit"
        #expect(call.input["file_path"]?.stringValue == "hello.txt")

        guard case .fileChange(let change) = out[3].kind else { Issue.record("not fileChange"); return }
        #expect(change.path == "hello.txt")
        #expect(change.kind == .update)
        #expect(change.toolCallID == "call_1")
    }
}
