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
    private func decodeNotifications(
        _ s: String, decoder: ACPDecoder = ACPDecoder(turnScope: "t")
    ) -> [ACPDecoder.Decoded] {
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
        // The thought and the reply are separate runs, each minted a turn-scoped id.
        #expect(think.messageID == "acp-t-1")
        #expect(msg.messageID == "acp-t-2")
    }

    private func messageIDs(_ d: [ACPDecoder.Decoded]) -> [String] {
        d.compactMap {
            switch $0.kind {
            case .assistantText(let c), .thinking(let c): return c.messageID
            default: return nil
            }
        }
    }

    /// Antigravity sends `agent_message_chunk` without a `messageId`. Chunks of one run must share
    /// an id, but text after a tool call is a new message — it must not fold back into the first.
    @Test func missingMessageIDStartsANewMessageAfterEachToolCall() {
        let out = decodeNotifications(
            """
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Let me "}}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"look."}}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"c1","kind":"read","status":"completed","rawInput":{"path":"a.txt"}}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}}
            """)
        #expect(messageIDs(out) == ["acp-t-1", "acp-t-1", "acp-t-2"])
    }

    /// An agent that reuses one `messageId` across a tool call still gets a fresh row afterwards,
    /// and a changed `messageId` with no tool call between is a new row too.
    @Test func reusedOrChangedMessageIDNeverFoldsIntoAnEarlierRow() {
        let out = decodeNotifications(
            """
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"x","content":{"type":"text","text":"a"}}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"c1","kind":"read","status":"completed"}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"x","content":{"type":"text","text":"b"}}}}
            {"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"y","content":{"type":"text","text":"c"}}}}
            """)
        #expect(messageIDs(out) == ["acp-t-1", "acp-t-2", "acp-t-3"])
    }

    /// Each turn runs a fresh agent process with a fresh decoder; the same agent ids in a later
    /// turn must not land in the earlier turn's rows.
    @Test func idsNeverRecurAcrossTurns() {
        let line = #"{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"hi"}}}}"#
        let first = messageIDs(decodeNotifications(line, decoder: ACPDecoder()))
        let second = messageIDs(decodeNotifications(line, decoder: ACPDecoder()))
        #expect(first.count == 1 && second.count == 1)
        #expect(first != second)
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
