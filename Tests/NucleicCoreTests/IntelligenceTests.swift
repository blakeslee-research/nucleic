import Foundation
import Testing

@testable import NucleicCore

@Suite("Intelligence heuristics & export")
struct IntelligenceTests {
    @Test func looksLikeTitleRejectsRefusalsAndRambles() {
        #expect(HeuristicTitle.looksLikeTitle("Explore Repository Contents"))
        #expect(!HeuristicTitle.looksLikeTitle("Apple GPT is not applicable here"))  // the bug
        #expect(!HeuristicTitle.looksLikeTitle("I'm sorry, I cannot do that"))
        #expect(!HeuristicTitle.looksLikeTitle(
            "This is a very long sentence that clearly is not a short title at all really"))
        #expect(!HeuristicTitle.looksLikeTitle("line one\nline two"))
        // Small-model token looping and leaked few-shot scaffolding are gibberish, not titles.
        #expect(!HeuristicTitle.looksLikeTitle("Login Login Button Button"))
        #expect(!HeuristicTitle.looksLikeTitle("Title: Fix Login Button"))
        // Tool-calling narration the seed answers a naming prompt with. A chat name is the one
        // place a stray line lands verbatim in the UI, so it is rejected here too.
        #expect(!HeuristicTitle.looksLikeTitle("Tool call: Explore Repository"))
        #expect(!HeuristicTitle.looksLikeTitle("Tool Results: Sidebar Flicker"))
    }

    @Test func aiEligibilityNeverIncludesReadAndRespectsScope() {
        let reads = [
            ToolCall(toolCallID: "1", name: "Read", input: ["file_path": "/r/A.swift"]),
            ToolCall(toolCallID: "2", name: "Read", input: ["file_path": "/r/B.swift"]),
        ]
        let bash = [
            ToolCall(toolCallID: "3", name: "Bash", input: ["command": "swift build"]),
            ToolCall(toolCallID: "4", name: "Bash", input: ["command": "swift test"]),
        ]
        let edits = [
            ToolCall(toolCallID: "5", name: "Edit", input: ["file_path": "/r/A.swift"]),
            ToolCall(toolCallID: "6", name: "Edit", input: ["file_path": "/r/B.swift"]),
        ]
        let families = HeuristicSummary.families(reads + bash + edits)
        let readFamily = families.first { $0.isRead }!
        let bashFamily = families.first { $0.isBash }!
        let editFamily = families.first { $0.key == "edit" }!

        // Read is never AI-eligible, whatever the scope.
        #expect(!readFamily.aiEligible(scope: .all))
        #expect(!readFamily.aiEligible(scope: .bashOnly))
        // Bash is eligible under both scopes; non-bash, non-read only under `.all`.
        #expect(bashFamily.aiEligible(scope: .bashOnly))
        #expect(bashFamily.aiEligible(scope: .all))
        #expect(!editFamily.aiEligible(scope: .bashOnly))
        #expect(editFamily.aiEligible(scope: .all))

        // A lone Bash call is still eligible — its summary is the run's PURPOSE, not a
        // merge — but a lone non-bash call has nothing to merge, so it isn't.
        let loneBash = HeuristicSummary.families([bash[0]])[0]
        #expect(loneBash.aiEligible(scope: .all))
        #expect(loneBash.aiEligible(scope: .bashOnly))
        let loneEdit = HeuristicSummary.families([edits[0]])[0]
        #expect(!loneEdit.aiEligible(scope: .all))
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

    /// ACP agents (Gemini via Antigravity, Grok) stream a message only as partial deltas and never
    /// send a finalized block. An Orchestra worker's report is `lastReply`, so before the fold a
    /// Gemini worker reported "Worker completed without a final reply" while its answer sat in
    /// its own transcript.
    @Test func lastReplyFoldsAStreamOnlyBackendsPartialChunks() {
        let sid = SessionID(rawValue: "S")
        func ev(_ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(sessionID: sid, seq: 0, at: Date(timeIntervalSince1970: 1_700_000_000),
                       backend: .antigravity, nativeType: nil, kind: kind)
        }
        func delta(_ id: String, _ text: String) -> AgentEvent {
            ev(.assistantText(TextChunk(messageID: id, text: text, isPartial: true)))
        }
        let events = [
            ev(.userText(TextChunk(messageID: "u", text: "do the thing", isPartial: false))),
            delta("m1", "Let me look. "),
            ev(.toolCallStarted(ToolCall(toolCallID: "t1", name: "Read", input: [:]))),
            ev(.toolCallCompleted(ToolCall(toolCallID: "t1", name: "Read", input: ["file_path": "A"]))),
            delta("m2", "Done: "),
            delta("m2", "changed A."),
            ev(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil))),
            ev(.runFinished(RunFinished(outcome: .completed))),
        ]
        #expect(AppStore.lastReply(in: events) == "Done: changed A.")

        // A message with no id shares one across the turn; a tool call still ends the message.
        let anonymous = [
            ev(.userText(TextChunk(messageID: "u", text: "go", isPartial: false))),
            delta("msg-unknown", "First. "),
            ev(.toolCallStarted(ToolCall(toolCallID: "t1", name: "Read", input: [:]))),
            delta("msg-unknown", "Second."),
        ]
        #expect(AppStore.lastReply(in: anonymous) == "Second.")

        // A finalized block still wins over the deltas that streamed before it.
        let finalized = [
            ev(.userText(TextChunk(messageID: "u", text: "go", isPartial: false))),
            delta("m", "par"),
            ev(.assistantText(TextChunk(messageID: "m", text: "Full text.", isPartial: false))),
        ]
        #expect(AppStore.lastReply(in: finalized) == "Full text.")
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

}
