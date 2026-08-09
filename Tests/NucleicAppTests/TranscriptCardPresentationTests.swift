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

    @Test func workerPreparationParsesSpecializedCollapsedFields() {
        let host = ToolCall(
            toolCallID: "host",
            name: MCPApprovalServer.qualifiedHostExecToolName,
            input: ["command": "cd /tmp/project && swift test --filter CardTests"])
        let result = ToolResult(
            toolCallID: host.toolCallID,
            content: .string("All tests passed"),
            isError: false)
        let events = [
            event(10, .toolCallCompleted(host)),
            event(11, .toolResult(result)),
        ]
        let items: [TranscriptItem] = [
            .tool(id: host.toolCallID, call: host, result: result, finished: true, children: []),
        ]

        var builder = TranscriptCardPresentationBuilder()
        let snapshot = builder.update(
            items: items,
            events: events,
            worktreeRoot: "/tmp/project",
            projectRoot: "/tmp/project",
            lockLines: [:])
        let card = snapshot.tools[host.toolCallID]

        #expect(card?.kind == .hostExec)
        #expect(card?.host?.summary?.purpose.contains("Swift test suite") == true)
        #expect(card?.hasOutput == true)
        #expect(card?.payload != nil)
        #expect(card?.detail?.count ?? 0 <= 513)
    }

    @Test func providerNeutralQuestionUsesNativeAnsweredCardPresentation() throws {
        let input: JSONValue = [
            "questions": [
                [
                    "question": "Which sections?", "header": "Sections",
                    "multiSelect": true,
                    "options": [
                        ["label": "Intro", "description": "Opening"],
                        ["label": "Conclusion", "description": "Closing"],
                    ],
                ]
            ]
        ]
        let call = ToolCall(
            toolCallID: "ask-user",
            name: AskUserQuestion.qualifiedNucleicToolName,
            input: input)
        let result = ToolResult(
            toolCallID: call.toolCallID,
            content: .string(
                #"{"answered":[{"labels":["Intro","Conclusion"],"question":"Which sections?"}],"answers":{"Which sections?":["Intro","Conclusion"]},"ok":true}"#),
            isError: false)
        let item = TranscriptItem.tool(
            id: call.toolCallID, call: call, result: result, finished: true, children: [])

        var builder = TranscriptCardPresentationBuilder()
        let snapshot = builder.update(
            items: [item],
            events: [
                event(1, .toolCallCompleted(call)),
                event(2, .toolResult(result)),
            ],
            worktreeRoot: nil,
            projectRoot: nil,
            lockLines: [:])
        let card = try #require(snapshot.tools[call.toolCallID])

        #expect(card.kind == .answeredQuestion)
        #expect(card.questionAnswer?.questions.first?.question == "Which sections?")
        #expect(card.questionAnswer?.answers["Which sections?"] == ["Intro", "Conclusion"])
    }

    @Test func disclosureMaterializesOffViewAndCapsLargeOutput() {
        let oversized = String(repeating: "x", count: TranscriptRow.outputDisplayCap + 4_096)
        let payload = ToolPayloadReference(
            revision: 9,
            content: .string(oversized),
            isError: false)

        let body = payload.displayBody()

        #expect(body?.text.count == TranscriptRow.outputDisplayCap)
        #expect(body?.elidedBytes == 4_096)
        #expect(body?.isError == false)
    }

    /// A worker/subagent report is agent prose, so the card renders it as Markdown whether or
    /// not it happens to fence anything — bullets, `code` spans and links are the common shape.
    @Test func workerReportsAreMarkdownWithoutAFence() {
        let report = """
            Created exactly these files:

            - `website/wrangler.jsonc`
            - [README](https://example.com/readme)
            """
        let envelope = try! JSONSerialization.data(
            withJSONObject: ["ok": true, "output": report])
        let payload = ToolPayloadReference(
            revision: 1,
            content: .string(String(decoding: envelope, as: UTF8.self)),
            isError: false)

        let body = payload.displayBody(mode: .workerReport)
        #expect(body?.text == report)
        #expect(body?.isMarkdown == true)
    }

    /// Ordinary tool output stays literal: a Markdown pass would eat a diff's leading `-` and a
    /// glob's `*`, so there it still takes a fence to opt in.
    @Test func ordinaryToolOutputStillNeedsAFenceToRenderAsMarkdown() {
        let payload = ToolPayloadReference(
            revision: 1,
            content: .string("- removed_line\n+ added_line"),
            isError: false)

        #expect(payload.displayBody()?.isMarkdown == false)
        #expect(payload.displayBody(mode: .workerReport)?.isMarkdown == true)
    }

    /// An errored report is a raw failure message, not prose — it stays literal in both modes.
    @Test func failedWorkerReportsStayLiteral() {
        let payload = ToolPayloadReference(
            revision: 1,
            content: .string("worker exited: *panic*"),
            isError: true)

        #expect(payload.displayBody(mode: .workerReport)?.isMarkdown == false)
    }

    @Test func swiftUIViewComparisonDoesNotWalkToolPayloads() {
        let call = ToolCall(toolCallID: "large", name: "Bash", input: ["command": "run"])
        let firstResult = ToolResult(
            toolCallID: call.toolCallID,
            content: .string(String(repeating: "a", count: 1_000_000)),
            isError: false)
        let secondResult = ToolResult(
            toolCallID: call.toolCallID,
            content: .string(String(repeating: "b", count: 1_000_000)),
            isError: false)
        let first = TranscriptItem.tool(
            id: call.toolCallID, call: call, result: firstResult, finished: true, children: [])
        let second = TranscriptItem.tool(
            id: call.toolCallID, call: call, result: secondResult, finished: true, children: [])

        #expect(first.hasSameViewIdentityAndText(as: second))
        #expect(first != second) // lossless equality remains available to canonical tests

        var builder = TranscriptCardPresentationBuilder()
        let firstSnapshot = builder.update(
            items: [first],
            events: [
                event(1, .toolCallCompleted(call)),
                event(2, .toolResult(firstResult)),
            ],
            worktreeRoot: nil,
            projectRoot: nil,
            lockLines: [:])
        let secondSnapshot = builder.update(
            items: [second],
            events: [
                event(1, .toolCallCompleted(call)),
                event(3, .toolResult(secondResult)),
            ],
            worktreeRoot: nil,
            projectRoot: nil,
            lockLines: [:])

        #expect(firstSnapshot.revision(for: first) != secondSnapshot.revision(for: second))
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

    @Test func groupHeadlinePreparationIsBounded() {
        let calls = (0..<20).map { index in
            ToolCall(
                toolCallID: "call-\(index)",
                name: "CustomTool\(index)",
                input: ["value": .string("value-\(index)")])
        }
        let entries: [ToolEntry] = calls.map {
            (call: $0, result: nil, finished: true, children: [])
        }
        let item = TranscriptItem.toolGroup(id: "large-group", signature: 42, calls: entries)
        let events = calls.enumerated().map { offset, call in
            event(UInt64(offset + 1), .toolCallCompleted(call))
        }

        var builder = TranscriptCardPresentationBuilder()
        let snapshot = builder.update(
            items: [item], events: events, worktreeRoot: nil, projectRoot: nil, lockLines: [:])
        let group = snapshot.groups["large-group"]

        #expect(group?.plainLines.count == ToolGroupPresentation.headlineLimit)
        #expect(group?.families.count == ToolGroupPresentation.headlineLimit)
        #expect(group?.plainLineCount == 20)
        #expect(group?.familyCount == 20)
    }

    @Test func repeatedGroupProjectionReportsWarmPresentationCacheHits() {
        let calls = (0..<12).map { index in
            ToolCall(
                toolCallID: "warm-\(index)", name: "CustomTool",
                input: ["value": .string("value-\(index)")])
        }
        let entries: [ToolEntry] = calls.map {
            (call: $0, result: nil, finished: true, children: [])
        }
        let item = TranscriptItem.toolGroup(id: "warm-group", signature: 7, calls: entries)
        let events = calls.enumerated().map { offset, call in
            event(UInt64(offset + 1), .toolCallCompleted(call))
        }

        var builder = TranscriptCardPresentationBuilder()
        let cold = builder.update(
            items: [item], events: events, worktreeRoot: nil,
            projectRoot: nil, lockLines: [:])
        let warm = builder.update(
            items: [item], events: events, worktreeRoot: nil,
            projectRoot: nil, lockLines: [:])
        let coldCost = TranscriptRenderCost.measure(
            [item], cardPresentations: cold, markdownCacheState: .warm)
        let warmCost = TranscriptRenderCost.measure(
            [item], cardPresentations: warm, markdownCacheState: .warm)

        #expect(cold.coldToolIDs.count == calls.count)
        #expect(cold.coldGroupIDs == ["warm-group"])
        #expect(warm.coldToolIDs.isEmpty)
        #expect(warm.coldGroupIDs.isEmpty)
        #expect(coldCost.coldPresentationCount == calls.count + 1)
        #expect(coldCost.totalWeight > warmCost.totalWeight)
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

    /// A reply that widens a worker's write scope is a real change to what that worker may touch, so
    /// it has to be visible in the transcript rather than buried in the reply prose. The paths come
    /// off the RESULT (the scope the store actually applied), not off the call's arguments.
    @Test func replyToWorkerCardSurfacesAGrantedScope() {
        let reply = ToolCall(
            toolCallID: "reply-worker",
            name: MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName,
            input: [
                "worker_id": "worker-42", "reply": "Yes — go ahead.",
                "files": [["path": "Sources/Loader.swift"]],
            ])
        let result = ToolResult(
            toolCallID: reply.toolCallID,
            content: .string(
                #"{"ok":true,"scope":[{"path":"Sources/mine.swift","region":"the parser"},{"path":"Sources/Loader.swift"}]}"#
            ),
            isError: false)
        let item = TranscriptItem.tool(
            id: reply.toolCallID, call: reply, result: result, finished: true, children: [])

        var builder = TranscriptCardPresentationBuilder()
        let snapshot = builder.update(
            items: [item],
            events: [
                event(1, .toolCallCompleted(reply)), event(2, .toolResult(result)),
            ],
            worktreeRoot: nil, projectRoot: nil, lockLines: [:])

        guard case let .repliedToWorker(_, _, answer, delivered, _, grantedScope)? =
            snapshot.tools[reply.toolCallID]?.orchestraExchange?.kind
        else {
            Issue.record("Expected a parsed reply-to-worker exchange")
            return
        }
        #expect(delivered == true)
        #expect(answer == "Yes — go ahead.")
        // The worker's FULL new scope, not just the file that rode in on this call.
        #expect(grantedScope == ["Sources/mine.swift", "Sources/Loader.swift"])
    }
}
