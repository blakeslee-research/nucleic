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

    @Test func summaryIsGroundedInAgentActionsNotProse() {
        let sid = SessionID(rawValue: "S")
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(sessionID: sid, seq: 0, at: Date(timeIntervalSince1970: 1_700_000_000),
                       backend: .claudeCode, nativeType: nil, kind: kind)
        }
        let events = [
            ev(.userText(TextChunk(messageID: "u", text: "what's in this repo", isPartial: false))),
            ev(.toolCallCompleted(ToolCall(toolCallID: "t1", name: "Read", input: ["file_path": "README.md"]))),
            ev(.toolCallCompleted(ToolCall(toolCallID: "t2", name: "Bash", input: ["command": "ls -la"]))),
            // Prose that mentions OTHER work — must NOT be treated as this agent's "done".
            ev(.assistantText(TextChunk(messageID: "a",
                text: "The repo contains a Swift package; another agent already added GRDB and the iPhone client.",
                isPartial: false))),
            ev(.runFinished(RunFinished(outcome: .completed))),
        ]

        let turn = HeuristicSummary.lastTurn(events)
        #expect(turn.request == "what's in this repo")
        #expect(turn.actions == ["read README.md", "ran `ls -la`"])

        let digest = HeuristicSummary.lastTurnDigest(events)
        #expect(digest.contains("read README.md"))
        #expect(digest.contains("ran `ls -la`"))
        // The reply is explicitly flagged as context-only, not work done.
        #expect(digest.contains("do not summarize its contents as work done"))

        let session = Session(id: sid, projectID: .generate(), backend: .claudeCode, title: "t",
                              status: .awaitingInput, transcriptPath: "/t",
                              createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                              updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let text = HeuristicSummary.text(session: session, events: events)
        // Sectioned + abstracted: an overview, not a literal command log.
        #expect(text.contains("**Just now:**"))
        #expect(text.lowercased().contains("explored the codebase"))
        #expect(!text.contains("ls -la"))     // literal command not echoed
        #expect(!text.contains("another agent"))  // prose not echoed

        let sessionDigest = HeuristicSummary.sessionDigest(events)
        #expect(sessionDigest.contains("what's in this repo"))   // the task
        #expect(sessionDigest.contains("explored the codebase"))  // abstracted, not "ran ls -la"
        #expect(!sessionDigest.contains("ls -la"))
    }

    @Test func turnClassifierTellsAskingApartFromDone() {
        // Ends with a question / an ask → the agent is waiting on the user.
        #expect(HeuristicTurnClassifier.classify(
            "I found two approaches. Which would you prefer?") == .awaitingInput)
        #expect(HeuristicTurnClassifier.classify(
            "I can refactor this now. Want me to go ahead?") == .awaitingInput)
        #expect(HeuristicTurnClassifier.classify(
            "There are unstaged changes. Let me know how you'd like to proceed.") == .awaitingInput)
        // Ends by reporting finished work → done, nothing required from the user.
        #expect(HeuristicTurnClassifier.classify(
            "Fixed the login bug and added a regression test. All tests pass.") == .completed)
        #expect(HeuristicTurnClassifier.classify("Done.") == .completed)
        // A long completion (question-free tail) still reads as done — the classifier
        // weighs the ending, not the full reply.
        #expect(HeuristicTurnClassifier.classify(
            String(repeating: "I traced the failure through the call stack. ", count: 12)
            + "Root cause was a nil unwrap; patched and verified, all green.") == .completed)
        // Empty / whitespace → treat as done rather than spuriously "awaiting".
        #expect(HeuristicTurnClassifier.classify("   \n ") == .completed)
    }

    @Test func completedSessionSummaryIsDoneOnly() {
        let sid = SessionID(rawValue: "S")
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(sessionID: sid, seq: 0, at: Date(timeIntervalSince1970: 1_700_000_000),
                       backend: .claudeCode, nativeType: nil, kind: kind)
        }
        let events = [
            ev(.userText(TextChunk(messageID: "u", text: "add a license file", isPartial: false))),
            ev(.toolCallCompleted(ToolCall(toolCallID: "t", name: "Write", input: ["file_path": "LICENSE"]))),
            ev(.assistantText(TextChunk(messageID: "a", text: "Done — added the license.", isPartial: false))),
            ev(.runFinished(RunFinished(outcome: .completed))),
        ]
        func summary(_ disposition: TurnDisposition?) -> String {
            let session = Session(
                id: sid, projectID: .generate(), backend: .claudeCode, title: "t",
                status: .awaitingInput, transcriptPath: "/t", lastTurnDisposition: disposition,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
            return HeuristicSummary.text(session: session, events: events)
        }

        // Completed → a done-only recap: a Done section, and nothing else.
        let done = summary(.completed)
        #expect(done.contains("**Done:**"))
        #expect(!done.contains("**Just now:**"))
        #expect(!done.contains("**Next:**"))

        // Not completed → the normal status format still carries Just now / Next.
        let open = summary(.awaitingInput)
        #expect(open.contains("**Just now:**"))
        #expect(open.contains("**Next:**"))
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
