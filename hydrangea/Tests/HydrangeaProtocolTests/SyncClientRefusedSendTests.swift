import Foundation
import Testing

@testable import HydrangeaProtocol

/// What a sender does with free-form content too deep for the wire: display content is bounded,
/// content a receiver acts on is refused, never altered, and every refusal is logged once. The
/// end-to-end paths (a real host and `SyncClient`) are in `DeepToolContentSyncTests`.
@Suite struct SyncClientRefusedSendTests {
    static let sid = SessionID(rawValue: "refused-session")
    static let at = Date(timeIntervalSince1970: 1)

    static func nested(_ levels: Int) -> JSONValue {
        var value: JSONValue = "leaf"
        for _ in 0..<levels { value = .object(["k": value]) }
        return value
    }

    static func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: nil, kind: kind)
    }

    static func approval(_ id: String, input: JSONValue, suggested: Decision? = nil) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: sid, toolCallID: "toolu_1", toolName: "Bash",
            input: input, title: "Run it", risk: .execute, suggested: suggested, createdAt: at)
    }

    // MARK: Control traffic is refused, not altered

    @Test func aTooDeepApprovalAnswerIsRefusedWithANestingReason() throws {
        let answer = ClientMsg.approvalRespond(
            ApprovalID(rawValue: "a1"), .allow(updatedInput: Self.nested(70)))
        do {
            _ = try CBOREncoder().encode(answer)
            Issue.record("a too-deep answer encoded")
        } catch {
            #expect(WireRefusalLog.encodeReason(error) == "nested deeper than 64 levels")
        }
        #expect(WireRefusalLog.caseName(answer) == "approvalRespond")
        #expect(answer.refusalSubject == " approval=a1")
        // Nothing a receiver acts on is bounded: `sendInput` is named by its session in a refusal.
        #expect(ClientMsg.sendInput(Self.sid, AgentInput(text: "hi")).refusalSubject == " session=refused-")
    }

    // MARK: A send reports whether it went out

    // A send after `disconnect()` or after the peer closed the connection is only meaningful on a
    // client that had a session (this one never does, so it answers `.noSession` whatever the
    // flag says). Those cases run on a real handshake in `PeerClientSendResultTests`
    // (`syncClientSendReportsSentRefusedAndNoSession`,
    // `syncClientSendIsNoSessionOnceThePeerClosedTheConnection`).

    // MARK: The log is once per kind, subject and reason, and capped

    // MARK: Display traffic is bounded; approvals are withheld, never altered

    @Test func toolContentIsBoundedAndADeepApprovalBecomesRawAtTheSameSeq() throws {
        let deep = Self.nested(80)
        let events = [
            Self.event(1, .toolCallStarted(ToolCall(toolCallID: "t", name: "Read", input: deep))),
            Self.event(2, .toolResult(ToolResult(toolCallID: "t", content: deep, isError: true))),
            Self.event(3, .error(AgentError(recoverable: true, message: "m", native: deep))),
            Self.event(4, .raw(Raw(native: deep))),
            Self.event(5, .approvalRequested(Self.approval("deep", input: deep))),
            Self.event(6, .approvalResolved(ApprovalResolved(
                id: ApprovalID(rawValue: "deep"), decision: .allow(updatedInput: deep),
                decidedBy: "Mac", decidedAt: Self.at))),
        ]
        let message = HostMsg.transcriptChunk(TranscriptChunk(
            requestID: "r", sessionID: Self.sid, batchIndex: 0, events: events))
        let (bounded, report) = message.boundingDisplayContent()
        guard case .transcriptChunk(let chunk) = bounded else { Issue.record("not a chunk"); return }

        let shown = deep.boundingNestingDepth()
        #expect(chunk.events.map(\.seq) == [1, 2, 3, 4, 5, 6])
        #expect(chunk.events[0].kind == .toolCallStarted(ToolCall(toolCallID: "t", name: "Read", input: shown)))
        #expect(chunk.events[1].kind == .toolResult(ToolResult(toolCallID: "t", content: shown, isError: true)))
        #expect(chunk.events[2].kind == .error(AgentError(recoverable: true, message: "m", native: shown)))
        #expect(chunk.events[3].kind == .raw(Raw(native: shown)))
        // The approval is not shown with an input other than the tool's: it becomes `raw` naming it.
        guard case .raw(let stand) = chunk.events[4].kind else { Issue.record("approval not raw"); return }
        #expect(stand.native["approvalID"] == "deep")
        #expect(stand.native["withheld"]?.stringValue == ApprovalRequest.withheldReason)
        #expect(stand.native["input"] == nil)
        // The resolution keeps its id and kind, without the updated input.
        #expect(chunk.events[5].kind == .approvalResolved(ApprovalResolved(
            id: ApprovalID(rawValue: "deep"), decision: .allow(updatedInput: nil),
            decidedBy: "Mac", decidedAt: Self.at)))

        #expect(report.replacedSubtrees == 4)
        #expect(report.withheldApprovals.map(\.id.rawValue) == ["deep"])
        #expect(report.strippedResolutions.map(\.rawValue) == ["deep"])
        // And the whole chunk now encodes, where before it could not.
        #expect(throws: EncodingError.self) { try CBOREncoder().encode(message) }
        #expect(try CBORDecoder().decode(HostMsg.self, from: CBOREncoder().encode(bounded)) == bounded)
    }

}
