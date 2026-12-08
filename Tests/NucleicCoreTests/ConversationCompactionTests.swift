import Foundation
import Testing

@testable import NucleicCore
@testable import HydrangeaProtocol

@Suite("Conversation compaction")
struct ConversationCompactionTests {
    private let sessionID = SessionID.generate()

    private func event(_ kind: AgentEvent.Kind, seq: UInt64 = 1) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: seq, at: Date(timeIntervalSince1970: 0),
            backend: .claudeCode, nativeType: nil, kind: kind)
    }

    private func text(_ id: String, _ body: String, partial: Bool = false) -> TextChunk {
        TextChunk(messageID: id, text: body, isPartial: partial)
    }

    // MARK: - Model choice

    // MARK: - Transcript rendering

    @Test func rendersRequestsRepliesAndActionsButNotToolOutput() {
        let call = ToolCall(
            toolCallID: "t1", name: "Edit", input: .object(["file_path": .string("a/b.swift")]))
        let events = [
            event(.userText(text("u1", "Add a compact button")), seq: 1),
            event(.assistantText(text("a1", "streaming…", partial: true)), seq: 2),
            event(.assistantText(text("a1", "I'll add it.")), seq: 3),
            event(.toolCallStarted(call), seq: 4),
            event(.toolResult(ToolResult(
                toolCallID: "t1", content: .string("HUGE OUTPUT"), isError: false)), seq: 5),
            event(.toolResult(ToolResult(
                toolCallID: "t1", content: .string("permission denied"), isError: true)), seq: 6),
            event(.fileChange(FileChange(path: "a/b.swift", kind: .update)), seq: 7),
        ]
        let rendered = ConversationCompactionPrompt.transcript(from: events)

        #expect(rendered.contains("## User\nAdd a compact button"))
        #expect(rendered.contains("## Agent\nI'll add it."))
        #expect(rendered.contains("- tool: edited a/b.swift"))
        #expect(rendered.contains("- tool error: permission denied"))
        #expect(rendered.contains("- file update: a/b.swift"))
        #expect(!rendered.contains("streaming"))
        #expect(!rendered.contains("HUGE OUTPUT"))
    }

    @Test func oversizedTranscriptKeepsTheOpeningAndTheTail() {
        let events = (1...400).flatMap { index -> [AgentEvent] in
            [event(.userText(text("u\(index)", "request \(index) " + String(repeating: "x", count: 200))),
                   seq: UInt64(index))]
        }
        let rendered = ConversationCompactionPrompt.transcript(from: events, maxCharacters: 5_000)

        #expect(rendered.contains("request 1 "))
        #expect(rendered.contains("request 400 "))
        #expect(!rendered.contains("request 200 "))
        #expect(rendered.contains("characters from the middle of the conversation omitted"))
        // The marker adds a line or so; nothing close to the untruncated ~90K.
        #expect(rendered.count < 5_200)
    }

    // MARK: - Orchestra supervisors

    /// Worker ids and reports reach a supervisor only in its Orchestra tools' results, so a
    /// supervisor's transcript keeps those (clipped) while every other tool result stays out.
    @Test func supervisorTranscriptKeepsOrchestraToolResultsOnly() {
        let plan = ToolCall(
            toolCallID: "p1", name: MCPApprovalServer.qualifiedOrchestraPlanToolName,
            input: .object(["plan": .string("split the header work")]))
        let supervise = ToolCall(
            toolCallID: "s1", name: MCPApprovalServer.qualifiedOrchestraSuperviseToolName,
            input: .object([:]))
        let read = ToolCall(
            toolCallID: "r1", name: "Read", input: .object(["file_path": .string("a.swift")]))
        let longReport = "report " + String(repeating: "y", count: 10_000)
        let events = [
            event(.toolCallStarted(plan), seq: 1),
            event(.toolResult(ToolResult(
                toolCallID: "p1",
                content: .array([.object([
                    "type": .string("text"),
                    "text": .string(#"{"workers":[{"worker_id":"w-123","task":"header"}]}"#),
                ])]),
                isError: false)), seq: 2),
            event(.toolCallStarted(read), seq: 3),
            event(.toolResult(ToolResult(
                toolCallID: "r1", content: .string("FILE BODY"), isError: false)), seq: 4),
            event(.toolCallStarted(supervise), seq: 5),
            event(.toolResult(ToolResult(
                toolCallID: "s1", content: .string(longReport), isError: false)), seq: 6),
        ]

        let supervisor = ConversationCompactionPrompt.transcript(
            from: events, orchestraSupervisor: true)
        #expect(supervisor.contains(#"- result: {"workers":[{"worker_id":"w-123","task":"header"}]}"#))
        #expect(supervisor.contains("- result: report yyy"))
        #expect(!supervisor.contains(String(repeating: "y", count: 5_000)))
        #expect(!supervisor.contains("FILE BODY"))

        // An ordinary chat keeps none of them.
        let ordinary = ConversationCompactionPrompt.transcript(from: events)
        #expect(!ordinary.contains("w-123"))
        #expect(!ordinary.contains("report yyy"))
    }

    /// The roster comes from Nucleic's records, not the summarizer, so the ids are exact; it tells
    /// the compacted supervisor not to dispatch listed work again.
    @Test func rosterListsWorkersWithExactIdsAfterTheSummary() {
        let roster = ConversationCompactionPrompt.orchestraRoster([
            .init(workerID: "w-1", task: "header", group: "batch impl", state: "running"),
            .init(workerID: "w-2", task: "migrate", group: nil, state: "done"),
        ])
        #expect(roster?.contains("- `w-1`: header (batch impl), running") == true)
        #expect(roster?.contains("- `w-2`: migrate, done") == true)
        #expect(roster?.contains("dispatch nothing") == true)
        #expect(ConversationCompactionPrompt.orchestraRoster([]) == nil)

        let handover = ConversationCompactionPrompt.handover(
            summary: "Goal: ship it.", model: .haiku, roster: roster)
        let summaryAt = handover.range(of: "Goal: ship it.")?.lowerBound
        let rosterAt = handover.range(of: "## Orchestra workers")?.lowerBound
        #expect(summaryAt != nil && rosterAt != nil && summaryAt! < rosterAt!)
    }

    // MARK: - Summarizer CLI

    @Test func claudeLaneUsesTheMediatedLoginAndStripsABlankAPIKey() {
        let (env, remove) = ConversationCompactor.claudeEnvironment(
            token: "tok-123", ambient: ["ANTHROPIC_API_KEY": "  "])
        #expect(env == ["CLAUDE_CODE_OAUTH_TOKEN": "tok-123"])
        #expect(remove == ["ANTHROPIC_API_KEY"])
    }

    @Test func claudeLaneRunsToolFreeAndLeavesNoSessionFile() {
        let args = ConversationCompactor.claudeArguments
        #expect(args.first == "-p")
        #expect(args.contains("--no-session-persistence"))
        let tools = args.firstIndex(of: "--tools")
        #expect(tools.map { args[$0 + 1] } == "")
        // The prompt rides stdin, never argv.
        #expect(!args.contains { $0.contains("CONVERSATION") })
    }

    @Test func failureDiagnosticKeepsTheLastLinesAndClipsThem() {
        let said = ConversationCompactor.diagnostic(
            from: ["", "one", "two", "Not logged in · Please run /login", "  "])
        #expect(said == "one two Not logged in · Please run /login")
        #expect(ConversationCompactor.diagnostic(from: ["a", "b", "c", "d"]) == "b c d")
        let clipped = ConversationCompactor.diagnostic(
            from: [String(repeating: "x", count: 500)], limit: 50)
        #expect(clipped.count == 51)
        #expect(clipped.hasSuffix("…"))
        #expect(ConversationCompactor.diagnostic(from: []).isEmpty)
    }

    // MARK: - Divider seam

}
