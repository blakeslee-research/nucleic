import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// `SessionActivity` is the Workers panel's live line — what a worker is doing right now, folded
/// out of the same event batch the store already ingests. These pin the fold (which events move the
/// reading, which leave it alone, and when it clears) and the vocabulary the line is built from,
/// since a wrong reading here is a row that quietly lies about a worker's state.
@Suite("Session activity")
struct SessionActivityTests {

    private let root = "/tmp/worktree"

    private func event(_ kind: AgentEvent.Kind, at seconds: TimeInterval = 0) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "w1"), seq: UInt64(seconds), at: Date(timeIntervalSince1970: seconds),
            backend: .claudeCode, nativeType: nil, kind: kind)
    }

    private func call(
        _ name: String, _ input: JSONValue, id: String = "call-1"
    ) -> ToolCall {
        ToolCall(toolCallID: id, name: name, input: input)
    }

    private func advance(_ batch: [AgentEvent], from current: SessionActivity? = nil)
        -> SessionActivity?
    {
        SessionActivity.advanced(from: current, by: batch, relativeTo: root)
    }

    // MARK: - The fold

    /// The headline case: a worker in a shell call reads as the command it's running, not as the
    /// bare word "Running" — naming the command is the whole reason the line exists.
    @Test func toolCallNamesTheCommand() {
        let activity = advance([
            event(.toolCallStarted(call("Bash", .object(["command": .string("swift build")]))))
        ])
        #expect(activity?.kind == .tool)
        #expect(activity?.verb == "Running")
        #expect(activity?.detail == "swift build")
        #expect(activity?.line == "Running swift build")
        #expect(activity?.toolName == "Bash")
    }

    /// A file path is shown where it sits in the worktree, so a row says "Sources/AppStore.swift"
    /// rather than spending its width on the absolute path every worker shares.
    @Test func filePathsAreWorktreeRelative() {
        let activity = advance([
            event(.toolCallStarted(call("Read", .object([
                "file_path": .string("/tmp/worktree/Sources/AppStore.swift")
            ]))))
        ])
        #expect(activity?.line == "Reading Sources/AppStore.swift")
    }

    /// A call's arguments arrive twice — the name on `started`, the full input on `completed` —
    /// and the second wave must refine the line in place, not restart the clock behind it.
    @Test func completionRefinesWithoutRestartingTheClock() {
        let started = advance([event(.toolCallStarted(call("Bash", .object([:]))), at: 10)])
        #expect(started?.detail == nil)
        let completed = advance(
            [event(.toolCallCompleted(call("Bash", .object(["command": .string("make test")]))), at: 20)],
            from: started)
        #expect(completed?.detail == "make test")
        #expect(completed?.since == Date(timeIntervalSince1970: 10))
    }

    /// A streamed phase repeats its event many times a second. The fold must return the *same*
    /// value each time, so the store writes nothing and no observer wakes for an unchanged line.
    @Test func repeatedReadingsAreUnchanged() {
        let first = advance([event(.thinking(chunk("thinking hard")), at: 5)])
        let second = advance([event(.thinking(chunk("still thinking")), at: 6)], from: first)
        #expect(first == second)
        #expect(second?.since == Date(timeIntervalSince1970: 5))
    }

    /// Only the result of the call currently on screen retires it: a nested worker's result can
    /// land while the parent's own call is still open.
    @Test func onlyItsOwnResultRetiresTheCall() {
        let running = advance([
            event(.toolCallStarted(call("Bash", .object(["command": .string("sleep 30")]), id: "a")))
        ])
        let other = advance(
            [event(.toolResult(ToolResult(toolCallID: "b", content: .string("done"), isError: false)))],
            from: running)
        #expect(other == running)
        let own = advance(
            [event(.toolResult(ToolResult(toolCallID: "a", content: .string("done"), isError: false)))],
            from: running)
        #expect(own?.kind == .working)
        #expect(own?.line == "Working…")
    }

    /// A finished turn clears the line outright — a settled worker showing "Running swift build"
    /// forever is worse than showing nothing.
    @Test func finishedTurnClearsTheLine() {
        let running = advance([
            event(.toolCallStarted(call("Bash", .object(["command": .string("swift build")]))))
        ])
        let finished = advance(
            [event(.runFinished(RunFinished(outcome: .completed)))], from: running)
        #expect(finished == nil)
    }

    /// Events that say nothing about what the session is *doing* leave the reading alone, so a
    /// usage ping mid-command doesn't blank the line.
    @Test func unrelatedEventsLeaveItAlone() {
        let running = advance([
            event(.toolCallStarted(call("Grep", .object(["pattern": .string("TODO")]))))
        ])
        let after = advance([event(.usage(Usage(inputTokens: 1, outputTokens: 2)))], from: running)
        #expect(after == running)
    }

    // MARK: - Vocabulary

    /// The verbs the line is built from, including the fall-through that names Nucleic's own
    /// sandbox tools by where the work is happening rather than by their `mcp__nucleic__` name.
    @Test func verbsReadAsWork() {
        #expect(SessionActivity.verb(forTool: "Read") == "Reading")
        #expect(SessionActivity.verb(forTool: "Write") == "Writing")
        #expect(SessionActivity.verb(forTool: "Grep") == "Searching")
        #expect(SessionActivity.verb(forTool: "mcp__nucleic__mac_vm_exec") == "Running on a macOS VM")
        #expect(SessionActivity.verb(forTool: "mcp__nucleic__nucleic_supervise") == "Waiting on subagents")
        #expect(SessionActivity.verb(forTool: "Whatever") == "Running Whatever")
    }

    /// A long or multi-line argument (a heredoc, a big `Write` body) is collapsed to one bounded
    /// line before it ever reaches the store — the row can't show more, and the value is held for
    /// every live worker at once.
    @Test func detailIsCollapsedAndBounded() {
        let heredoc = "cat <<'EOF' > x.txt\n  line one\n  line two\nEOF"
        let activity = advance([
            event(.toolCallStarted(call("Bash", .object(["command": .string(heredoc)]))))
        ])
        #expect(activity?.detail == "cat <<'EOF' > x.txt line one line two EOF")

        let long = String(repeating: "x", count: 400)
        let capped = advance([
            event(.toolCallStarted(call("Bash", .object(["command": .string(long)]))))
        ])
        #expect((capped?.detail?.count ?? 0) <= 161)
        #expect(capped?.detail?.hasSuffix("…") == true)
    }

    private func chunk(_ text: String) -> TextChunk {
        TextChunk(messageID: "m1", text: text, isPartial: true)
    }
}
