import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Transcript card presentations")
struct TranscriptCardPresentationTests {
    private let sessionID = SessionID(rawValue: "card-presentations")

    private func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID,
            seq: seq,
            at: Date(timeIntervalSince1970: TimeInterval(seq)),
            backend: .claudeCode,
            nativeType: nil,
            kind: kind)
    }

    @Test func canonicalHydrationReplacesSameSequenceSkeletonPayload() {
        let skeletonCall = ToolCall(
            toolCallID: "hydrated", name: "Bash", input: ["command": "swift test"])
        let canonicalCall = ToolCall(
            toolCallID: "hydrated", name: "Bash",
            input: ["command": "swift test --filter TranscriptCardPresentationTests"])
        let skeletonResult = ToolResult(
            toolCallID: "hydrated", content: .string("Output available"), isError: false)
        let canonicalResult = ToolResult(
            toolCallID: "hydrated", content: .string("Canonical complete output"), isError: false)
        let skeleton = TranscriptItem.tool(
            id: "hydrated", call: skeletonCall, result: skeletonResult,
            finished: true, children: [])
        let canonical = TranscriptItem.tool(
            id: "hydrated", call: canonicalCall, result: canonicalResult,
            finished: true, children: [])

        var builder = TranscriptCardPresentationBuilder()
        let preview = builder.update(
            items: [skeleton],
            events: [
                event(10, .toolCallCompleted(skeletonCall)),
                event(11, .toolResult(skeletonResult)),
            ],
            worktreeRoot: nil, projectRoot: nil, lockLines: [:])
        let hydrated = builder.update(
            items: [canonical],
            events: [
                event(10, .toolCallCompleted(canonicalCall)),
                event(11, .toolResult(canonicalResult)),
            ],
            worktreeRoot: nil, projectRoot: nil, lockLines: [:])

        #expect(preview.revision(for: skeleton) != hydrated.revision(for: canonical))
        #expect(hydrated.tools["hydrated"]?.payload?.displayBody()?.text
            == "Canonical complete output")
    }

    @Test func orchestraExchangeCardsParseQuestionsAnswersAndWorkers() {
        let ask = ToolCall(
            toolCallID: "ask-supervisor",
            name: MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName,
            input: ["question": "Which migration should I use?"])
        let reply = ToolCall(
            toolCallID: "reply-worker",
            name: MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName,
            input: ["worker_id": "worker-42", "reply": "Use the additive migration."])
        let supervise = ToolCall(
            toolCallID: "supervise",
            name: MCPApprovalServer.qualifiedOrchestraSuperviseToolName,
            input: [:])
        let askResult = ToolResult(
            toolCallID: ask.toolCallID,
            content: .string(#"{"answer":"Use the additive migration.","ok":true}"#),
            isError: false)
        let replyResult = ToolResult(
            toolCallID: reply.toolCallID, content: .string(#"{"ok":true}"#), isError: false)
        let superviseResult = ToolResult(
            toolCallID: supervise.toolCallID,
            content: .string(#"{"events":[{"kind":"question","question":"Which migration should I use?","task":"Check migrations","worker_id":"worker-42"}],"remaining_running":1}"#),
            isError: false)
        let entries: [(ToolCall, ToolResult)] = [
            (ask, askResult), (supervise, superviseResult), (reply, replyResult),
        ]
        let items = entries.map { call, result in
            TranscriptItem.tool(
                id: call.toolCallID, call: call, result: result, finished: true, children: [])
        }
        let events = entries.enumerated().flatMap { offset, entry in
            [
                event(UInt64(offset * 2 + 1), .toolCallCompleted(entry.0)),
                event(UInt64(offset * 2 + 2), .toolResult(entry.1)),
            ]
        }

        var builder = TranscriptCardPresentationBuilder()
        let snapshot = builder.update(
            items: items, events: events, worktreeRoot: nil, projectRoot: nil, lockLines: [:])

        #expect(snapshot.tools[ask.toolCallID]?.kind == .orchestraExchange)
        if case let .askedSupervisor(question, answer, unavailable)? =
            snapshot.tools[ask.toolCallID]?.orchestraExchange?.kind {
            #expect(question == "Which migration should I use?")
            #expect(answer == "Use the additive migration.")
            #expect(unavailable == false)
        } else {
            Issue.record("Expected a parsed ask-supervisor exchange")
        }

        if case let .repliedToWorker(workerID, question, answer, delivered, message, grantedScope)? =
            snapshot.tools[reply.toolCallID]?.orchestraExchange?.kind {
            #expect(workerID == SessionID(rawValue: "worker-42"))
            #expect(question?.body == "Which migration should I use?")
            #expect(answer == "Use the additive migration.")
            #expect(delivered == true)
            #expect(message == nil)
            #expect(grantedScope.isEmpty)  // a plain answer widened nothing
        } else {
            Issue.record("Expected a parsed reply-to-worker exchange")
        }

        if case let .supervised(events, remainingRunning)? =
            snapshot.tools[supervise.toolCallID]?.orchestraExchange?.kind {
            #expect(remainingRunning == 1)
            #expect(events.count == 1)
            #expect(events.first?.workerID == SessionID(rawValue: "worker-42"))
            #expect(events.first?.task == "Check migrations")
            #expect(events.first?.kind == .question)
            #expect(events.first?.body == "Which migration should I use?")
        } else {
            Issue.record("Expected a parsed supervision exchange")
        }
    }

}
