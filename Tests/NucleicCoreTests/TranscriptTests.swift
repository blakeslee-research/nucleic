import Foundation
import Testing

@testable import NucleicCore

@Suite struct TranscriptTests {
    func makeEvent(seq: UInt64, kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "t-session"),
            seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode,
            nativeType: "assistant",
            kind: kind)
    }

    func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-\(UUID().uuidString)/transcript.jsonl")
    }

    @Test func appendReadRoundTrip() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let header = SessionHeader(
            sessionID: SessionID(rawValue: "t-session"),
            backend: .claudeCode,
            worktree: "/tmp/wt",
            model: "claude-fable-5",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: url, header: header)

        let events: [AgentEvent.Kind] = [
            .sessionStarted(
                SessionStarted(backendSessionID: "native-1", model: "m", cwd: "/tmp/wt", toolNames: [])),
            .assistantText(TextChunk(messageID: "m1", text: "hi", isPartial: false)),
            .runFinished(RunFinished(outcome: .completed, finalText: "hi")),
        ]
        for kind in events {
            try await writer.append(makeEvent(seq: 0, kind: kind))
        }
        try await writer.close()

        let (readHeader, readEvents) = try TranscriptReader(url: url).read()
        #expect(readHeader == header)
        #expect(readEvents.map(\.kind) == events)
    }

    @Test func canonicalSeqIsAssignedAtAppendAndMonotonic() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: SessionID(rawValue: "t"), backend: .claudeCode, worktree: "/",
                createdAt: Date(timeIntervalSince1970: 0)))

        // Adapter seq is provisional and may collide (synthetic events) — the
        // writer is the authority (RUNTIME §2.1).
        let provisionalSeqs: [UInt64] = [7, 7, 3]
        var canonical: [UInt64] = []
        for provisional in provisionalSeqs {
            let appended = try await writer.append(
                makeEvent(
                    seq: provisional,
                    kind: .assistantText(TextChunk(messageID: "m", text: "x", isPartial: false))))
            canonical.append(appended.seq)
        }
        try await writer.close()
        #expect(canonical == [1, 2, 3])

        let (_, events) = try TranscriptReader(url: url).read()
        #expect(events.map(\.seq) == [1, 2, 3])
    }

    /// Replay invariant (OBSERVABILITY B.3): reading the JSONL back reconstructs
    /// the exact event stream that was ingested live.
    @Test func replayInvariant() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: SessionID(rawValue: "t"), backend: .claudeCode, worktree: "/",
                createdAt: Date(timeIntervalSince1970: 0)))

        let decoder = ClaudeStreamDecoder()
        var live: [AgentEvent] = []
        for line in try Fixtures.lines("02-tool-approval") {
            for decoded in decoder.decode(line: line) {
                let appended = try await writer.append(
                    makeEvent(seq: 0, kind: decoded.kind))
                live.append(appended)
            }
        }
        try await writer.close()

        let (_, replayed) = try TranscriptReader(url: url).read()
        #expect(replayed == live)
    }

    // MARK: - Tool-call coalescing

    private func toolEvent(_ seq: UInt64, _ id: String, _ name: String, _ path: String) -> AgentEvent {
        makeEvent(seq: seq, kind: .toolCallCompleted(
            ToolCall(toolCallID: id, name: name, input: ["file_path": .string(path)])))
    }

    @Test func coalescesConsecutiveToolCallsIntoOneGroup() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            toolEvent(1, "t2", "Read", "B.swift"),
            toolEvent(2, "t3", "Edit", "C.swift"),
        ])
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected a .toolGroup"); return
        }
        #expect(calls.count == 3)
    }

    @Test func singleToolCallStaysUngrouped() {
        let items = TranscriptProjection.items([toolEvent(0, "t1", "Read", "A.swift")])
        #expect(items.count == 1)
        if case .toolGroup = items[0] { Issue.record("a lone tool call must not become a group") }
    }

    @Test func nonToolEventBreaksTheRun() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            makeEvent(seq: 1, kind: .assistantText(TextChunk(messageID: "m", text: "hi", isPartial: false))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        // Prose between the two reads splits them — neither run reaches length 2.
        #expect(!items.contains { if case .toolGroup = $0 { return true } else { return false } })
    }

    @Test func debugEventDoesNotBreakAToolGroup() {
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            // A hidden token-usage tally lands mid-run: it must not split the two reads
            // into separate cards (which would leave a gap where the invisible row was).
            makeEvent(seq: 1, kind: .usage(Usage(outputTokens: 42))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        // The two reads still coalesce; the debug row is held aside (and would render
        // after the group only when "advanced detail" is on).
        guard let group = items.first(where: { if case .toolGroup = $0 { return true } else { return false } }),
              case .toolGroup(_, _, let calls) = group else {
            Issue.record("a debug event between two tool calls must not break the group"); return
        }
        #expect(calls.count == 2)
    }

    @Test func emptyThinkingDoesNotBreakAToolGroup() {
        // Claude streams a finalized empty thinking block whenever the reasoning is
        // redacted; the view renders nothing for it, so it must not split a tool run.
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Grep", "A.swift"),
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "", isPartial: false))),
            makeEvent(seq: 2, kind: .raw(Raw(native: ["subtype": "thinking_tokens"]))),
            toolEvent(3, "t2", "Read", "B.swift"),
        ])
        guard let group = items.first(where: { if case .toolGroup = $0 { return true } else { return false } }),
              case .toolGroup(_, _, let calls) = group else {
            Issue.record("an empty thinking block between two tool calls must not break the group"); return
        }
        #expect(calls.count == 2)
    }

    @Test func nonEmptyThinkingStillBreaksTheRun() {
        // A thinking block with real text is a visible row, so it should split the run.
        let items = TranscriptProjection.items([
            toolEvent(0, "t1", "Read", "A.swift"),
            makeEvent(seq: 1, kind: .thinking(TextChunk(messageID: "m1", text: "pondering", isPartial: false))),
            toolEvent(2, "t2", "Read", "B.swift"),
        ])
        #expect(!items.contains { if case .toolGroup = $0 { return true } else { return false } })
    }

    @Test func toolGroupSignatureIsStableAndContentAddressed() {
        let a = ToolCall(toolCallID: "x", name: "Read", input: ["file_path": "A.swift"])
        let a2 = ToolCall(toolCallID: "y", name: "Read", input: ["file_path": "A.swift"])  // same content, diff id
        let b = ToolCall(toolCallID: "z", name: "Read", input: ["file_path": "B.swift"])
        #expect(TranscriptProjection.toolGroupSignature([a]) == TranscriptProjection.toolGroupSignature([a2]))
        #expect(TranscriptProjection.toolGroupSignature([a]) != TranscriptProjection.toolGroupSignature([b]))
    }

    @Test func editFileChangeFoldsIntoItsToolCall() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t1", name: "Edit", input: ["file_path": "A.swift"]))),
            makeEvent(seq: 1, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: "t1"))),
        ])
        // The edit row already shows the path; the separate "Update <path>" line is folded away.
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _) = items[0] else {
            Issue.record("expected the edit tool row to remain"); return
        }
        #expect(call.name == "Edit")
    }

    @Test func unmatchedFileChangeStaysStandalone() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .fileChange(
                FileChange(path: "A.swift", kind: .update, toolCallID: nil))),
        ])
        #expect(items.count == 1)
        if case .event = items[0] {} else {
            Issue.record("a file change with no matching call should stay a standalone row")
        }
    }

    // MARK: - Subagent (orchestration) nesting

    /// A spawned subagent's inner tool calls arrive in this same stream tagged with a
    /// `parentToolCallID`. They must be hidden from the top level so the parent `Task`
    /// spawns stay adjacent (and so the orchestration card forms from them alone), rather
    /// than interleaving and breaking the all-subagent run into a generic tool block.
    @Test func subagentInnerCallsAreHiddenFromTopLevel() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task2", name: "Task", input: ["description": "B"]))),
            // Subagent A's internal work — would otherwise land as top-level rows between
            // the spawns and the next turn, breaking the all-subagent run.
            makeEvent(seq: 2, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Read", input: ["file_path": "X.swift"],
                         parentToolCallID: "task1"))),
            makeEvent(seq: 3, kind: .toolResult(
                ToolResult(toolCallID: "in1", content: "...", isError: false))),
            makeEvent(seq: 4, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in2", name: "Bash", input: ["command": "ls"],
                         parentToolCallID: "task2"))),
            makeEvent(seq: 5, kind: .toolResult(
                ToolResult(toolCallID: "in2", content: "x", isError: false))),
        ])
        // Only the two Task spawns survive, coalesced — exactly the all-subagent group the
        // orchestration card needs.
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the two Task spawns to coalesce into one group"); return
        }
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.call.name == "Task" })
    }

    @Test func loneSubagentStaysOneCardDespiteInnerCalls() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Bash", input: ["command": "ls"],
                         parentToolCallID: "task1"))),
            makeEvent(seq: 2, kind: .toolResult(
                ToolResult(toolCallID: "in1", content: "x", isError: false))),
            // The subagent's own result (parent is nil — it's the main agent's Task) stays.
            makeEvent(seq: 3, kind: .toolResult(
                ToolResult(toolCallID: "task1", content: "done", isError: false))),
        ])
        #expect(items.count == 1)
        guard case .tool(_, let call, let result, _) = items[0] else {
            Issue.record("expected a lone subagent tool row"); return
        }
        #expect(call.name == "Task")
        #expect(result != nil)  // the Task's own report is preserved
    }

    @Test func subagentInnerFileChangeDoesNotLeak() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "task1", name: "Task", input: ["description": "A"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "in1", name: "Edit", input: ["file_path": "X.swift"],
                         parentToolCallID: "task1"))),
            // The decoder infers a file change for the subagent's edit; it must be hidden too,
            // not fall through to a standalone "Update <path>" row.
            makeEvent(seq: 2, kind: .fileChange(
                FileChange(path: "X.swift", kind: .update, toolCallID: "in1"))),
        ])
        #expect(items.count == 1)
        guard case .tool(_, let call, _, _) = items[0], call.name == "Task" else {
            Issue.record("expected only the Task spawn to remain"); return
        }
    }

    @Test func editFileChangesDoNotBreakAToolGroup() {
        let items = TranscriptProjection.items([
            makeEvent(seq: 0, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t1", name: "Edit", input: ["file_path": "A.swift"]))),
            makeEvent(seq: 1, kind: .toolCallCompleted(
                ToolCall(toolCallID: "t2", name: "Edit", input: ["file_path": "B.swift"]))),
            makeEvent(seq: 2, kind: .fileChange(FileChange(path: "A.swift", kind: .update, toolCallID: "t1"))),
            makeEvent(seq: 3, kind: .fileChange(FileChange(path: "B.swift", kind: .update, toolCallID: "t2"))),
        ])
        // Folding the changes away leaves the two edits adjacent, so they still coalesce.
        #expect(items.count == 1)
        guard case .toolGroup(_, _, let calls) = items[0] else {
            Issue.record("expected the two edits to coalesce"); return
        }
        #expect(calls.count == 2)
    }
}
