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

    @Test func haikuIsTheDefaultAndLunaRunsAtMax() {
        #expect(ConversationCompactionModel.haiku.sku == "claude-haiku-5-5")
        #expect(ConversationCompactionModel.haiku.effort == nil)
        #expect(ConversationCompactionModel.lunaMax.sku == "gpt-6-luna")
        #expect(ConversationCompactionModel.lunaMax.effort == "max")
    }

    @Test func chosenModelYieldsToTheOtherWhenItsProviderIsNotConnected() {
        let claudeOnly: Set<BackendID> = [.claudeCode]
        let codexOnly: Set<BackendID> = [.codex]
        #expect(ConversationCompactionModel.lunaMax.resolved(connected: claudeOnly) == .haiku)
        #expect(ConversationCompactionModel.haiku.resolved(connected: codexOnly) == .lunaMax)
        #expect(ConversationCompactionModel.lunaMax.resolved(connected: [.codexExec]) == .lunaMax)
        #expect(ConversationCompactionModel.haiku.resolved(connected: []) == nil)
        #expect(
            ConversationCompactionModel.lunaMax.resolved(connected: [.claudeCode, .codex])
                == .lunaMax)
    }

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

    @Test func subagentChatterStaysOutOfTheTranscript() {
        let nested = TextChunk(
            messageID: "a2", text: "inner monologue", isPartial: false, parentToolCallID: "task-1")
        let rendered = ConversationCompactionPrompt.transcript(from: [
            event(.assistantText(nested)),
        ])
        #expect(rendered.isEmpty)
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

    @Test func handoverNamesTheModelAndCarriesTheSummary() {
        let handover = ConversationCompactionPrompt.handover(
            summary: "  Goal: ship it.  \n", model: .lunaMax)
        #expect(handover.contains("Luna Max"))
        #expect(handover.hasSuffix("Goal: ship it."))
    }

    // MARK: - Divider seam

    @Test func compactionDividerIsASeamLikeAContextSwitch() {
        func note(_ text: String, icon: String?) -> AgentEvent {
            event(.note(NoteEvent(text: text, icon: icon)))
        }
        let icon = "arrow.triangle.2.circlepath"
        #expect(SessionController.isContextSwitchDivider(
            note("⇄ Context compacted by Haiku 5.5 · your next message carries the summary", icon: icon)))
        #expect(SessionController.isContextSwitchDivider(
            note("⇄ Context switched — a → b", icon: icon)))
        #expect(!SessionController.isContextSwitchDivider(
            note("⇄ Context compacted by Haiku 5.5", icon: nil)))
        #expect(!SessionController.isContextSwitchDivider(note("Lock released", icon: icon)))
    }
}
