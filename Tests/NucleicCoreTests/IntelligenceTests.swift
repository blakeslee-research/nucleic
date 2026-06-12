import Foundation
import Testing

@testable import NucleicCore

@Suite("Intelligence heuristics & export")
struct IntelligenceTests {
    @Test func heuristicTitleFromMessage() {
        #expect(HeuristicTitle.fromMessage("what's in this repo") == "What's In This Repo")
        #expect(HeuristicTitle.fromMessage("Fix the login button that won't respond on tap")
            == "Fix The Login Button That Won't")  // capped at 6 words
        #expect(HeuristicTitle.fromMessage("   ") == "New chat")
    }

    @Test func looksLikeTitleRejectsRefusalsAndRambles() {
        #expect(HeuristicTitle.looksLikeTitle("Explore Repository Contents"))
        #expect(!HeuristicTitle.looksLikeTitle("Apple GPT is not applicable here"))  // the bug
        #expect(!HeuristicTitle.looksLikeTitle("I'm sorry, I cannot do that"))
        #expect(!HeuristicTitle.looksLikeTitle(
            "This is a very long sentence that clearly is not a short title at all really"))
        #expect(!HeuristicTitle.looksLikeTitle("line one\nline two"))
    }

    @Test func exportIncludesDebugFieldsAndRawEvents() {
        let session = Session(
            id: SessionID(rawValue: "S1"), projectID: .generate(), backend: .claudeCode,
            backendSessionID: "be-xyz", title: "Fix Login", status: .awaitingInput,
            worktreePath: "/wt/fix", branch: "nucleic/fix-login", baseSHA: "abc123",
            model: "opus", effort: "high", transcriptPath: "/t.jsonl",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let events = [
            AgentEvent(sessionID: session.id, seq: 1, at: Date(timeIntervalSince1970: 1_700_000_000),
                       backend: .claudeCode, nativeType: nil,
                       kind: .userText(TextChunk(messageID: "u1", text: "fix the login", isPartial: false))),
            AgentEvent(sessionID: session.id, seq: 2, at: Date(timeIntervalSince1970: 1_700_000_000),
                       backend: .claudeCode, nativeType: nil,
                       kind: .assistantText(TextChunk(messageID: "a1", text: "Done.", isPartial: false))),
        ]
        let md = ConversationExport.markdown(session: session, project: nil, events: events)

        #expect(md.contains("Backend session id:** be-xyz"))   // debug info
        #expect(md.contains("nucleic/fix-login"))
        #expect(md.contains("**User:** fix the login"))
        #expect(md.contains("**Assistant:** Done."))
        #expect(md.contains("```jsonl"))                       // raw appendix
        #expect(md.contains("\"type\":\"userText\""))          // raw event encoded
        #expect(ConversationExport.suggestedFileName(for: session).hasSuffix(".md"))
    }
}
