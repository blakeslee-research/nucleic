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

    @Test func aTooDeepFrameIsDescribedByItsReasonOnDecode() {
        var bytes: [UInt8] = []
        for _ in 0..<70 { bytes.append(0x81) }  // 70 nested one-element arrays
        bytes.append(0x00)
        do {
            _ = try CBORDecoder().decode(JSONValue.self, from: Data(bytes))
            Issue.record("a too-deep frame decoded")
        } catch {
            #expect(WireRefusalLog.decodeReason(error) == "nested deeper than 64 levels")
        }
    }

    // MARK: A send reports whether it went out

    /// A channel that records what it was handed and never answers, so a `SyncClient` on it stays
    /// without a session.
    private final class SilentChannel: FrameChannel, @unchecked Sendable {
        private let lock = NSLock()
        private var handed = 0
        private var closes = 0
        var peerDescription: String { "silent" }
        func frames() -> AsyncStream<Data> { AsyncStream { _ in } }
        func send(_ frame: Data) { lock.withLock { handed += 1 } }
        func close() { lock.withLock { closes += 1 } }
        var framesHanded: Int { lock.withLock { handed } }
    }

    private static func unconnectedClient(_ channel: SilentChannel) -> SyncClient {
        SyncClient(
            channel: channel, identity: DeviceIdentity(), hostStaticKey: Data(repeating: 7, count: 32),
            mode: .reconnect, deviceID: "phone", deviceLabel: "phone")
    }

    @Test func aSendBeforeTheSessionExistsIsNoSessionAndHandsNothingToTheChannel() async {
        let channel = SilentChannel()
        let client = Self.unconnectedClient(channel)
        let answer = ClientMsg.approvalRespond(
            ApprovalID(rawValue: "a1"), .allow(updatedInput: ["ok": true]))
        #expect(await client.send(answer) == .noSession)
        #expect(await client.send(.listSessions) == .noSession)
        // Too deep to encode, but with no session it is "no session", not "refused": there is
        // nothing to seal it with, and nothing is logged.
        let deep = ClientMsg.approvalRespond(
            ApprovalID(rawValue: "a2"), .allow(updatedInput: Self.nested(70)))
        #expect(await client.send(deep) == .noSession)
        #expect(await client.refusalLineCount == 0)
        #expect(channel.framesHanded == 0)
    }

    // A send after `disconnect()` or after the peer closed the connection is only meaningful on a
    // client that had a session (this one never does, so it answers `.noSession` whatever the
    // flag says). Those cases run on a real handshake in `PeerClientSendResultTests`
    // (`syncClientSendReportsSentRefusedAndNoSession`,
    // `syncClientSendIsNoSessionOnceThePeerClosedTheConnection`).

    // MARK: The log is once per kind, subject and reason, and capped

    @Test func eachRefusalIsLoggedOnceAndTheLogIsCapped() {
        var log = WireRefusalLog()
        #expect(log.admit("line a", key: "a") == "line a")
        #expect(log.admit("line a again", key: "a") == nil)
        for index in 1..<WireRefusalLog.maxLines {
            #expect(log.admit("line \(index)", key: "k\(index)") == "line \(index)")
        }
        #expect(log.admit("one too many", key: "overflow") == WireRefusalLog.suppressedLine)
        #expect(log.admit("still too many", key: "overflow-2") == nil)
        #expect(log.admittedCount == WireRefusalLog.maxLines + 1)
        #expect(log.lastLine == WireRefusalLog.suppressedLine)
    }

    // MARK: Display traffic is bounded; approvals are withheld, never altered

    @Test func ordinaryMessagesAreReturnedAsTheyAre() {
        let events = [
            Self.event(1, .toolResult(ToolResult(toolCallID: "t", content: ["out": [1, 2]], isError: false))),
            Self.event(2, .approvalRequested(Self.approval("a", input: ["command": "ls"]))),
        ]
        for message: HostMsg in [
            .events(EventBatch(sessionID: Self.sid, events: events)),
            .transcriptChunk(TranscriptChunk(requestID: "r", sessionID: Self.sid, batchIndex: 0, events: events)),
            .approvalRequested(Self.approval("a", input: ["command": "ls"])),
            .pong,
        ] {
            let (bounded, report) = message.boundingDisplayContent()
            #expect(bounded == message)
            #expect(report.isEmpty)
            #expect(message.withheldApproval() == nil)
        }
    }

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

    @Test func aSnapshotLeavesOutOnlyTheApprovalsTooDeepToOffer() {
        let shallow = Self.approval("shallow", input: ["command": "ls"])
        let deepInput = Self.approval("deep-input", input: Self.nested(70))
        let deepSuggestion = Self.approval(
            "deep-suggestion", input: ["command": "ls"], suggested: .allow(updatedInput: Self.nested(70)))
        let summary = SessionSummary(
            sessionID: Self.sid, projectID: "p", projectName: "P", backend: .claudeCode,
            status: .running, title: "t", branch: "b", lastSeq: 0,
            diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0), updatedAt: Self.at)
        let snapshot = HostMsg.snapshot(SessionSnapshot(
            summary: summary, recentEvents: [], pendingApprovals: [shallow, deepInput, deepSuggestion],
            cursor: 0, treePendingApprovals: [deepInput, shallow]))
        let (bounded, report) = snapshot.boundingDisplayContent()
        guard case .snapshot(let state) = bounded else { Issue.record("not a snapshot"); return }
        #expect(state.pendingApprovals == [shallow])
        #expect(state.treePendingApprovals == [shallow])
        #expect(report.withheldApprovals.map(\.id.rawValue) == ["deep-input", "deep-suggestion", "deep-input"])

        // Offered on its own, such an approval is withheld by the sender.
        #expect(HostMsg.approvalRequested(deepInput).withheldApproval()?.id.rawValue == "deep-input")
        #expect(HostMsg.approvalRequested(shallow).withheldApproval() == nil)
    }

    @Test func aLaneFrameBoundsItsEventsButNotItsCheckpoint() {
        let frame = LaneFrame(
            subject: .session(sessionID: Self.sid), epoch: 1, frameSeq: 1,
            events: [Self.event(1, .toolResult(ToolResult(toolCallID: "t", content: Self.nested(80), isError: false)))])
        let (bounded, report) = HostMsg.laneFrame(frame).boundingDisplayContent()
        guard case .laneFrame(let out) = bounded else { Issue.record("not a lane frame"); return }
        #expect(report.replacedSubtrees == 1)
        #expect(out.events?.first?.kind == .toolResult(ToolResult(
            toolCallID: "t", content: Self.nested(80).boundingNestingDepth(), isError: false)))
        #expect(out.epoch == frame.epoch && out.frameSeq == frame.frameSeq && out.checkpoint == frame.checkpoint)
    }
}
