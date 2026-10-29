import Foundation
import Testing

@testable import NucleicCore

/// The safety net required by docs/TRANSCRIPT_INCREMENTAL_PROJECTION.md, mirrored from the iOS
/// suite (`Tests/NucleicRemoteProjectionTests`): replay an event stream and assert
/// `incremental(prefix) == TranscriptProjection.items(prefix, worktreeRoot:)` — items *and*
/// `lockLines` — for **every** prefix. This mechanically proves the seam never reorders items,
/// orphans a lock note, splits a tool run or a thinking-tokens meter, or bakes a stale message —
/// the entire correctness argument of `IncrementalTranscriptProjection`.
@Suite struct IncrementalTranscriptProjectionTests {

    static let root = "/repo/wt"

    // MARK: - Stream builder

    /// Grows a synthetic `AgentEvent` stream with the same shapes the decoders emit — streaming
    /// deltas, whole-message finals, tool lifecycles with input-delta bursts and trailing file
    /// changes, subagent scopes, lock-lifecycle notes, thinking-tokens pings — so the equivalence
    /// property is exercised on realistic seams.
    final class Stream {
        private(set) var events: [AgentEvent] = []
        private var seq: UInt64

        init(startSeq: UInt64 = 0) { self.seq = startSeq }

        func add(_ kind: AgentEvent.Kind, nativeType: String? = nil) {
            seq += 1
            events.append(AgentEvent(
                sessionID: SessionID(rawValue: "s"), seq: seq,
                at: Date(timeIntervalSince1970: 1_750_000_000),
                backend: .claudeCode, nativeType: nativeType, kind: kind))
        }

        func started(cwd: String = IncrementalTranscriptProjectionTests.root) {
            add(.sessionStarted(SessionStarted(
                backendSessionID: "native", model: "claude-fable-5-1", cwd: cwd, toolNames: [])))
        }
        func user(_ id: String, _ text: String) {
            add(.userText(TextChunk(messageID: id, text: text, isPartial: false)))
        }
        func textDelta(_ id: String, _ text: String, parent: String? = nil) {
            add(.assistantText(TextChunk(messageID: id, text: text, isPartial: true, parentToolCallID: parent)))
        }
        func textFinal(_ id: String, _ text: String, parent: String? = nil) {
            add(.assistantText(TextChunk(messageID: id, text: text, isPartial: false, parentToolCallID: parent)))
        }
        func thinkingDelta(_ id: String, _ text: String, parent: String? = nil) {
            add(.thinking(TextChunk(messageID: id, text: text, isPartial: true, parentToolCallID: parent)))
        }
        func thinkingFinal(_ id: String, _ text: String, parent: String? = nil) {
            add(.thinking(TextChunk(messageID: id, text: text, isPartial: false, parentToolCallID: parent)))
        }
        func toolStart(_ id: String, _ name: String, _ input: JSONValue = .object([:]), parent: String? = nil) {
            add(.toolCallStarted(ToolCall(toolCallID: id, name: name, input: input, parentToolCallID: parent)))
        }
        func inputDelta(_ id: String, _ partial: String) {
            add(.toolCallInputDelta(ToolInputDelta(toolCallID: id, partialJSON: partial)))
        }
        func toolComplete(_ id: String, _ name: String, _ input: JSONValue = .object([:]), parent: String? = nil) {
            add(.toolCallCompleted(ToolCall(toolCallID: id, name: name, input: input, parentToolCallID: parent)))
        }
        func result(_ id: String, _ content: JSONValue = .string("ok"), isError: Bool = false) {
            add(.toolResult(ToolResult(toolCallID: id, content: content, isError: isError)))
        }
        func fileChange(_ id: String?, _ path: String, _ kind: FileChange.ChangeKind = .update) {
            add(.fileChange(FileChange(path: path, kind: kind, toolCallID: id)))
        }
        func note(_ text: String, icon: String? = nil, lockEvent: Bool = false, lock: NoteLock? = nil,
                  toolCallID: String? = nil, narratesTool: Bool = false) {
            add(.note(NoteEvent(text: text, icon: icon, lockEvent: lockEvent, lock: lock,
                                toolCallID: toolCallID, narratesTool: narratesTool)))
        }
        func usage() { add(.usage(Usage(inputTokens: 100, outputTokens: 20, contextInputTokens: 1000))) }
        func turn() { add(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil))) }
        func finished(_ outcome: RunFinished.Outcome = .completed) {
            add(.runFinished(RunFinished(outcome: outcome)))
        }
        func error(_ message: String) {
            add(.error(AgentError(recoverable: false, message: message)))
        }
        func approval(_ toolName: String) {
            add(.approvalRequested(ApprovalRequest(
                id: ApprovalID(rawValue: "appr-\(seq)"), sessionID: SessionID(rawValue: "s"),
                toolCallID: nil, toolName: toolName, input: .object([:]), title: toolName,
                risk: .execute, createdAt: Date(timeIntervalSince1970: 1_750_000_000))))
        }
        func raw(_ body: String) {
            add(.raw(Raw(native: .string(body))), nativeType: "mystery")
        }
        /// A Claude `system/thinking_tokens` progress ping — coalesced by the projection into one
        /// live `.thinkingTokens` meter per run.
        func thinkingTokens(_ total: Int, delta: Int = 10) {
            add(.raw(Raw(native: .object([
                "estimated_tokens": .number(Double(total)),
                "estimated_tokens_delta": .number(Double(delta)),
            ]))), nativeType: "system/thinking_tokens")
        }

        /// A full edit-class tool lifecycle: Edit start/complete/result + inferred fileChange,
        /// the exact adjacency ClaudeStreamDecoder emits.
        func edit(_ id: String, path: String, parent: String? = nil) {
            let input = JSONValue.object(["file_path": .string(path)])
            toolStart(id, "Edit", input, parent: parent)
            toolComplete(id, "Edit", input, parent: parent)
            result(id)
            fileChange(id, path)
        }
    }

    // MARK: - The property

    /// Elementwise equality for summarizable units (tuples, so no synthesized `==`).
    static func unitsEqual(
        _ a: [TranscriptProjection.SummarizableUnit], _ b: [TranscriptProjection.SummarizableUnit]
    ) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.signature == y.signature, x.calls == y.calls,
                  x.allFinished == y.allFinished else { return false }
        }
        return true
    }

    /// Replays every prefix of `events` through one live projector instance and diffs it against
    /// the one-shot fold; optionally asserts the watermark actually advanced (so a projector that
    /// degenerates to "never seal" — trivially equivalent — can't pass silently). The units
    /// consumer is asserted alongside on the same instance (the mixed display+summary case, the
    /// two consumers sharing one seam) *and* on a dedicated units-only instance (the store's
    /// summary-pass case, where the display fold is never requested).
    @discardableResult
    func assertEquivalent(
        _ events: [AgentEvent], worktreeRoot: String? = IncrementalTranscriptProjectionTests.root,
        expectSealing: Bool = true, sourceLocation: SourceLocation = #_sourceLocation
    ) -> IncrementalTranscriptProjection {
        let incremental = IncrementalTranscriptProjection()
        let unitsOnly = IncrementalTranscriptProjection()
        for p in 0...events.count {
            let prefix = Array(events.prefix(p))
            let full = TranscriptProjection.items(prefix, worktreeRoot: worktreeRoot)
            let live = incremental.update(events: prefix, worktreeRoot: worktreeRoot)
            if live.items != full.items {
                Issue.record(
                    "items diverged at prefix \(p)/\(events.count): incremental \(live.items.count) items, full \(full.items.count)",
                    sourceLocation: sourceLocation)
                return incremental
            }
            if live.lockLines != full.lockLines {
                Issue.record(
                    "lockLines diverged at prefix \(p)/\(events.count): incremental \(live.lockLines), full \(full.lockLines)",
                    sourceLocation: sourceLocation)
                return incremental
            }
            let fullUnits = TranscriptProjection.summarizableUnits(prefix)
            if !Self.unitsEqual(incremental.summarizableUnits(events: prefix), fullUnits) {
                Issue.record(
                    "units (shared instance) diverged at prefix \(p)/\(events.count)",
                    sourceLocation: sourceLocation)
                return incremental
            }
            if !Self.unitsEqual(unitsOnly.summarizableUnits(events: prefix), fullUnits) {
                Issue.record(
                    "units (units-only instance) diverged at prefix \(p)/\(events.count)",
                    sourceLocation: sourceLocation)
                return incremental
            }
        }
        if expectSealing {
            #expect(incremental.sealedEventCountForTesting > 0,
                    "watermark never advanced — no incremental win", sourceLocation: sourceLocation)
            #expect(unitsOnly.sealedEventCountForTesting > 0,
                    "units-only instance never sealed", sourceLocation: sourceLocation)
        }
        return incremental
    }

    // MARK: - Scenarios

    @Test func multiTurnStreaming() {
        let s = Stream()
        s.started()
        for t in 0..<4 {
            s.user("u\(t)", "do thing \(t)")
            s.thinkingDelta("m\(t)", "hmm ")
            s.thinkingDelta("m\(t)", "okay")
            s.thinkingFinal("m\(t)", "hmm okay")
            s.textDelta("m\(t)", "work")
            s.textDelta("m\(t)", "ing…")
            s.toolStart("t\(t)a", "Bash", .object(["command": .string("ls")]))
            s.toolComplete("t\(t)a", "Bash", .object(["command": .string("ls")]))
            s.result("t\(t)a", .string("files"))
            s.textFinal("m\(t)", "working…")
            s.usage()
            s.turn()
        }
        s.finished()
        let projector = assertEquivalent(s.events)
        // The frozen turns must actually be sealed — the live tail is the current turn, not
        // the whole session.
        #expect(projector.sealedEventCountForTesting > s.events.count / 2)
    }

    @Test func toolRunsAndEmptyThinking() {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        // A run of tools with a redacted (empty) thinking block in the middle: held rows must
        // not split the run, and the seam must not land inside it.
        s.textFinal("m0", "let me look")
        s.toolStart("t1", "Read"); s.toolComplete("t1", "Read"); s.result("t1")
        s.thinkingFinal("empty", "")
        s.toolStart("t2", "Grep"); s.toolComplete("t2", "Grep"); s.result("t2")
        s.toolStart("t3", "Read"); s.toolComplete("t3", "Read"); s.result("t3")
        s.textFinal("m1", "found it")
        s.turn()
        s.user("u1", "next")
        s.textFinal("m2", "on it")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func inputDeltaBursts() {
        let s = Stream()
        s.started()
        s.user("u0", "write a lot")
        s.textFinal("m0", "streaming a big input")
        s.toolStart("t1", "Write")
        for i in 0..<25 { s.inputDelta("t1", "chunk \(i) ") }
        s.toolComplete("t1", "Write", .object(["file_path": .string("\(Self.root)/big.txt"),
                                               "content": .string("all chunks")]))
        s.result("t1")
        s.fileChange("t1", "\(Self.root)/big.txt")
        s.textFinal("m1", "written")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func subagentNestingWithGrandchild() {
        let s = Stream()
        s.started()
        s.user("u0", "fan out")
        s.textFinal("m0", "spawning")
        s.toolStart("task1", "Task", .object(["prompt": .string("explore")]))
        s.toolComplete("task1", "Task", .object(["prompt": .string("explore")]))
        // Child activity interleaves with the parent's own stream.
        s.thinkingFinal("c1", "child thinks", parent: "task1")
        s.toolStart("ct1", "Read", .object(["file_path": .string("\(Self.root)/a.txt")]), parent: "task1")
        s.toolComplete("ct1", "Read", .object(["file_path": .string("\(Self.root)/a.txt")]), parent: "task1")
        s.result("ct1")
        // Grandchild: the child spawns its own Task.
        s.toolStart("task2", "Task", parent: "task1")
        s.toolComplete("task2", "Task", parent: "task1")
        s.textFinal("g1", "grandchild prose", parent: "task2")
        s.result("task2", .string("inner done"))
        s.textFinal("c2", "child wraps up", parent: "task1")
        s.result("task1", .string("done"))
        s.textFinal("m1", "all merged")
        s.turn()
        s.user("u1", "again")
        s.textFinal("m2", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func fanOutBlockOfTasks() {
        let s = Stream()
        s.started()
        s.user("u0", "parallel")
        s.textFinal("m0", "spawning two")
        s.toolStart("A", "Task"); s.toolComplete("A", "Task")
        s.toolStart("B", "Task"); s.toolComplete("B", "Task")
        s.textFinal("a1", "agent A working", parent: "A")
        s.textFinal("b1", "agent B working", parent: "B")
        s.result("A", .string("a done"))
        s.result("B", .string("b done"))
        s.textFinal("m1", "both returned")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "next")
        s.turn()
        assertEquivalent(s.events)
    }

    /// The subtle run-split case: two Task spawns that are *adjacent at the top level* but
    /// separated in the raw stream by the first Task's child activity and result. Child prose
    /// must not count as a top-level separator, or the seam could split the fan-out block.
    @Test func adjacentSpawnsSeparatedByChildActivity() {
        let s = Stream()
        s.started()
        s.user("u0", "two waves")
        s.textFinal("m0", "first spawn")
        s.toolStart("task1", "Task"); s.toolComplete("task1", "Task")
        s.textFinal("c1", "child prose only — no trailing child tool", parent: "task1")
        s.result("task1", .string("done"))
        // Top level now ends with the task1 card; the next spawn must coalesce with it.
        s.toolStart("task2", "Task"); s.toolComplete("task2", "Task")
        s.textFinal("c2", "second child", parent: "task2")
        s.result("task2", .string("done"))
        s.textFinal("m1", "both waves done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func lockNotesFoldWithinTurn() {
        let s = Stream()
        s.started()
        s.user("u0", "edit please")
        s.textFinal("m0", "editing")
        s.note("Waiting for a lock on src/a.swift…", icon: "lock", lockEvent: true,
               lock: NoteLock(state: .waiting, paths: ["src/a.swift"]))
        s.edit("e1", path: "\(Self.root)/src/a.swift")
        s.note("Lock acquired on src/a.swift.", icon: "lock.fill", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift"]))
        s.note("Lock released on src/a.swift.", icon: "lock.open", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["src/a.swift"]))
        s.textFinal("m1", "done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "next")
        s.turn()
        assertEquivalent(s.events)
    }

    /// A lock/nvrsion note *tagged* with a subagent's edit nests in that subagent's card instead
    /// of leaking into the main transcript; an untagged note stays at the top level. The
    /// incremental projector must agree across every prefix — a routed note stays on its
    /// subagent's side of every seal seam.
    @Test func taggedNotesNestInSubagentCard() {
        let s = Stream()
        s.started()
        s.user("u0", "delegate an edit")
        s.textFinal("m0", "spawning a subagent")
        s.toolStart("A", "Task"); s.toolComplete("A", "Task")
        s.textFinal("a0", "on it", parent: "A")
        s.edit("e1", path: "\(Self.root)/src/a.swift", parent: "A")
        s.note("Lock acquired on src/a.swift.", icon: "lock.fill", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift"]), toolCallID: "e1")
        s.note("nvrsion: landed src/a.swift · abc1234", icon: "checkmark.circle", toolCallID: "e1")
        s.result("A", .string("edited"))
        s.textFinal("m1", "subagent done")
        s.turn()
        // The turn-end release is untagged: it lands after A returned, so it stays top level.
        s.note("Lock released on src/a.swift.", icon: "lock.open", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["src/a.swift"]))
        s.textFinal("m2", "landed")
        s.turn()
        assertEquivalent(s.events)
    }

    /// The hard case the `PriorEdit` registry exists for: a lock's `released` note lands when the
    /// file lands in the parent — several turns after the edit card it must fold onto is sealed.
    @Test func lockReleaseManyTurnsAfterEdit() {
        let s = Stream()
        s.started()
        s.user("u0", "edit")
        s.textFinal("m0", "editing")
        s.edit("e1", path: "\(Self.root)/src/deep/file.swift")
        s.note("Lock acquired on src/deep/file.swift.", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/deep/file.swift"]))
        s.textFinal("m1", "edited")
        s.turn()
        // Two full unrelated turns so the edit is deeply sealed.
        for t in 1...2 {
            s.user("u\(t)", "other work")
            s.textFinal("mx\(t)", "sure")
            s.toolStart("t\(t)", "Bash"); s.toolComplete("t\(t)", "Bash"); s.result("t\(t)")
            s.textFinal("my\(t)", "done")
            s.turn()
        }
        // The landing releases the lock — the note must fold under the sealed edit's id.
        s.note("Lock released on src/deep/file.swift.", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["src/deep/file.swift"]))
        s.textFinal("m9", "shipped")
        s.turn()
        s.user("u9", "tail")
        s.textFinal("m10", "yep")
        s.turn()
        let projector = assertEquivalent(s.events)
        // Make the hard case explicit: the release actually folded onto the sealed edit.
        let (_, lockLines) = projector.update(events: s.events, worktreeRoot: Self.root)
        #expect(lockLines["e1"]?.map(\.state) == [.acquired, .released])
    }

    /// A supervisor card can seal before a late holder-level release arrives. Its sentinel entry in
    /// the prior-edit registry must keep that release off the transcript and on the same card.
    @Test func orchestraLockAfterSealedSupervisingCard() {
        let s = Stream()
        s.started()
        s.user("u0", "fan out")
        s.toolStart("supervise", MCPApprovalServer.qualifiedOrchestraSuperviseToolName)
        s.toolComplete("supervise", MCPApprovalServer.qualifiedOrchestraSuperviseToolName)
        s.result("supervise")
        s.textFinal("m0", "workers finished")
        s.turn()
        for t in 1...2 {
            s.user("u\(t)", "follow-up")
            s.textFinal("m\(t)", "done")
            s.turn()
        }
        s.note("Lock released on Worker.swift.", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["Worker.swift"]))
        s.textFinal("m9", "landed")
        s.turn()

        let projector = assertEquivalent(s.events)
        let (items, lockLines) = projector.update(events: s.events, worktreeRoot: Self.root)
        #expect(!items.contains(where: { $0.isLockEvent }))
        #expect(lockLines["supervise"]?.map(\.state) == [.released])
    }

    /// Codex's shape: writes arrive as bare `fileChange` events (no tool lifecycle), and the edit
    /// gate takes their lock *before* the patch applies — so `waiting`/`acquired` precede the cards
    /// they fold onto. That forward fold is the one place the seam could split a note from its
    /// still-unseen card, so every prefix is checked, interleaved with Codex's `Bash` calls.
    @Test func codexWritesWithPrecedingLockNotes() {
        let s = Stream()
        s.started()
        s.user("u0", "patch two files")
        s.textFinal("m0", "applying a patch")
        s.note("Waiting for a lock on src/a.swift, src/b.swift…", lockEvent: true,
               lock: NoteLock(state: .waiting, paths: ["src/a.swift", "src/b.swift"]))
        s.note("Lock acquired on src/a.swift, src/b.swift.", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift", "src/b.swift"]))
        // One patch, two paths, one shared Codex item id — and no Edit/Write lifecycle at all.
        s.fileChange("item_7", "\(Self.root)/src/a.swift")
        s.fileChange("item_7", "\(Self.root)/src/b.swift", .add)
        // A command in the same run: the writes must coalesce with it, not sit apart.
        s.toolStart("c1", "Bash", .object(["command": .string("swift build")]))
        s.toolComplete("c1", "Bash", .object(["command": .string("swift build")]))
        s.result("c1", .string("ok"))
        s.textFinal("m1", "patched")
        s.turn()
        s.user("u1", "ship it")
        s.textFinal("m2", "landing")
        s.turn()
        // The land releases both locks, turns after the cards were sealed.
        s.note("Lock released on src/a.swift, src/b.swift.", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["src/a.swift", "src/b.swift"]))
        s.textFinal("m3", "landed")
        s.turn()
        let projector = assertEquivalent(s.events)
        // Make the claim explicit: both writes are one block, and each card carries the whole
        // waiting → acquired → released trail for its own path.
        let (items, lockLines) = projector.update(events: s.events, worktreeRoot: Self.root)
        let group = items.compactMap { item -> [ToolEntry]? in
            guard case .toolGroup(_, _, let calls) = item, calls.count == 3 else { return nil }
            return calls
        }.first
        guard let group else { Issue.record("expected one 3-call block (2 writes + Bash)"); return }
        #expect(group.map(\.call.name) == ["Edit", "Edit", "Bash"])
        for (entry, path) in zip(group, ["src/a.swift", "src/b.swift"]) {
            #expect(lockLines[entry.call.toolCallID]?.map(\.state) == [.waiting, .acquired, .released])
            #expect(lockLines[entry.call.toolCallID]?.allSatisfy { $0.paths == [path] } == true)
        }
    }

    @Test func multiPathAndUnmatchedLockNotes() {
        let s = Stream()
        s.started()
        s.user("u0", "edit two files")
        s.textFinal("m0", "editing both")
        s.edit("e1", path: "\(Self.root)/src/a.swift")
        s.edit("e2", path: "\(Self.root)/src/b.swift")
        // Multi-path note routes each path to its own card.
        s.note("Lock acquired on src/a.swift, src/b.swift.", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift", "src/b.swift"]))
        // Unmatched path → the whole note stays a standalone row.
        s.note("Waiting for a lock on src/other.swift…", lockEvent: true,
               lock: NoteLock(state: .waiting, paths: ["src/other.swift"]))
        // Lock-flagged note with no structured paths (re-ground) → standalone, never folded.
        s.note("Re-grounding on src/a.swift: the parent advanced.", lockEvent: true)
        s.textFinal("m1", "done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "next")
        s.turn()
        // Cross-turn: a later multi-path release folding onto two *sealed* cards.
        s.note("Lock released on src/a.swift, src/b.swift.", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["src/a.swift", "src/b.swift"]))
        s.textFinal("m3", "landed")
        s.turn()
        assertEquivalent(s.events)
    }

    /// Claude's stream shape: partial deltas for a message, then tool items, then the
    /// whole-message decode re-emits the same messageID's authoritative non-partial text — a
    /// message must not seal while its final chunks can still arrive.
    @Test func messageFinalArrivesAfterToolItems() {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        s.textDelta("m0", "let me ")
        s.textDelta("m0", "check")
        s.toolStart("t1", "Read")
        s.textFinal("m0", "let me check — rephrased")  // authoritative replacement
        s.toolComplete("t1", "Read")
        s.result("t1")
        s.textFinal("m1", "found")
        s.turn()
        s.user("u1", "more")
        s.textFinal("m2", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func interruptedRunLeavesToolUnfinished() {
        let s = Stream()
        s.started()
        s.user("u0", "run forever")
        s.textFinal("m0", "starting")
        s.toolStart("t1", "Bash", .object(["command": .string("sleep 1000")]))
        s.toolComplete("t1", "Bash", .object(["command": .string("sleep 1000")]))
        // No result — the user interrupts.
        s.finished(.interrupted)
        s.turn()
        s.user("u1", "ok stop")
        s.textFinal("m1", "stopped")
        s.turn()
        assertEquivalent(s.events)
    }

    @Test func rawApprovalErrorAndRateLimitRows() {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        s.raw("unknown native payload")
        s.approval("Bash")
        s.add(.approvalResolved(ApprovalResolved(
            id: ApprovalID(rawValue: "appr-1"), decision: .allow(),
            decidedBy: "user", decidedAt: Date(timeIntervalSince1970: 1_750_000_000))))
        s.error("transient API error")
        s.add(.rateLimit(RateLimit(status: "allowed_warning")))
        s.textFinal("m0", "done anyway")
        s.usage()
        s.turn()
        s.user("u1", "…")
        s.textFinal("m1", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    /// Claude's `system/thinking_tokens` pings coalesce into one live meter that stays open
    /// across interleaved thinking deltas — the seam must never split a ping run (a split would
    /// mint a second meter row with a different id).
    @Test func thinkingTokensMeterRuns() {
        let s = Stream()
        s.started()
        s.user("u0", "think hard")
        s.thinkingTokens(100)
        s.thinkingDelta("m0", "pondering ")
        s.thinkingTokens(250)
        s.thinkingDelta("m0", "still pondering")
        s.thinkingTokens(400)
        s.thinkingFinal("m0", "pondering still pondering")
        s.textFinal("m1", "answer")
        s.turn()
        // A second run in a later turn — with a total *below* the first run's (a fresh session),
        // and a tool call closing it mid-turn.
        s.user("u1", "again")
        s.thinkingTokens(50)
        s.thinkingTokens(120)
        s.toolStart("t1", "Bash"); s.toolComplete("t1", "Bash"); s.result("t1")
        s.thinkingTokens(60)
        s.textFinal("m2", "done")
        s.turn()
        s.user("u2", "…")
        s.textFinal("m3", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    /// A VM-control call the backend also narrates as a pretty note: the generic tool card is
    /// dropped in favor of the friendly line, and the seam must never leave the card sealed on
    /// one side with its narration note on the other deciding differently.
    @Test func narratedToolCardDrops() {
        let s = Stream()
        s.started()
        s.user("u0", "shut the vm down")
        s.textFinal("m0", "shutting down")
        s.toolStart("vm1", MCPApprovalServer.qualifiedMacVMControlToolName,
                    .object(["op": .string("shutdown")]))
        s.toolComplete("vm1", MCPApprovalServer.qualifiedMacVMControlToolName,
                       .object(["op": .string("shutdown")]))
        s.result("vm1")
        s.note("Shutting down the macOS VM…", icon: "power", narratesTool: true)
        s.textFinal("m1", "done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "ok")
        s.turn()
        assertEquivalent(s.events)
    }

    /// One long autonomous turn: no turn boundary for hundreds of events. Intra-turn sealing
    /// must still advance the watermark (messages close as the assistant moves on).
    @Test func intraTurnSealingInOneLongTurn() {
        let s = Stream()
        s.started()
        s.user("u0", "autonomous run")
        for i in 0..<30 {
            s.thinkingFinal("th\(i)", "step \(i)")
            s.toolStart("t\(i)", "Bash", .object(["command": .string("step \(i)")]))
            s.toolComplete("t\(i)", "Bash", .object(["command": .string("step \(i)")]))
            s.result("t\(i)")
            s.textFinal("m\(i)", "step \(i) done")
        }
        // Still mid-turn — no turnCompleted yet.
        let projector = assertEquivalent(s.events)
        #expect(projector.sealedEventCountForTesting > s.events.count / 2,
                "intra-turn sealing should keep the live tail small inside one long turn")
    }

    @Test func streamSwitchResets() {
        let a = Stream()
        a.started()
        a.user("u0", "stream A")
        a.textFinal("m0", "hello from A")
        a.turn()
        a.user("u1", "…")
        a.textFinal("m1", "more A")
        a.turn()

        let b = Stream(startSeq: 5000)  // different firstSeq → new identity
        b.started(cwd: "/other/wt")
        b.user("v0", "stream B")
        b.textFinal("n0", "hello from B")
        b.turn()

        let incremental = IncrementalTranscriptProjection()
        for p in 0...a.events.count {
            let prefix = Array(a.events.prefix(p))
            let full = TranscriptProjection.items(prefix, worktreeRoot: Self.root)
            let live = incremental.update(events: prefix, worktreeRoot: Self.root)
            #expect(live.items == full.items && live.lockLines == full.lockLines)
        }
        // Switch sessions on the same instance (the open reset: cleared, then refilled).
        #expect(incremental.update(events: [], worktreeRoot: "/other/wt").items.isEmpty)
        for p in 0...b.events.count {
            let prefix = Array(b.events.prefix(p))
            let full = TranscriptProjection.items(prefix, worktreeRoot: "/other/wt")
            let live = incremental.update(events: prefix, worktreeRoot: "/other/wt")
            #expect(live.items == full.items && live.lockLines == full.lockLines)
        }
    }

    /// A revert (or transcript clear) shrinks history under the watermark: the projector must
    /// notice and refold rather than serve stale sealed items.
    @Test func historyShrinkResets() {
        let s = Stream()
        s.started()
        for t in 0..<3 {
            s.user("u\(t)", "turn \(t)")
            s.textFinal("m\(t)", "reply \(t)")
            s.turn()
        }
        let incremental = IncrementalTranscriptProjection()
        _ = incremental.update(events: s.events, worktreeRoot: Self.root)
        #expect(incremental.sealedEventCountForTesting > 0)

        // Revert to the first turn: fewer events than are sealed.
        let reverted = Array(s.events.prefix(4))
        let live = incremental.update(events: reverted, worktreeRoot: Self.root)
        let full = TranscriptProjection.items(reverted, worktreeRoot: Self.root)
        #expect(live.items == full.items && live.lockLines == full.lockLines)
    }

    /// A backfill merge can rewrite history *under* the watermark (events slot in by seq). The
    /// projector must notice the shifted prefix and reset rather than serve stale sealed items.
    @Test func backfillUnderWatermarkResets() {
        let s = Stream()
        s.started()
        s.user("u2", "late half")   // seqs 1, 2, …
        s.textFinal("m2", "tail history")
        s.turn()
        s.user("u3", "current")
        s.textFinal("m3", "working")
        s.turn()

        let incremental = IncrementalTranscriptProjection()
        _ = incremental.update(events: s.events, worktreeRoot: Self.root)

        // A full-history backfill arrives: older events (lower seq) merge in above the tail.
        let older = Stream(startSeq: 2000)
        older.user("u1", "ancient history")
        older.textFinal("m1", "long ago")
        older.turn()
        let merged = (older.events + s.events.map { $0.withSeq($0.seq + 3000) })
            .sorted { $0.seq < $1.seq }
        let live = incremental.update(events: merged, worktreeRoot: Self.root)
        let full = TranscriptProjection.items(merged, worktreeRoot: Self.root)
        #expect(live.items == full.items && live.lockLines == full.lockLines)
    }

    /// The worktree root is a fold input (lock-path normalization): changing it must refold the
    /// sealed prefix, not keep folds normalized against the old root.
    @Test func worktreeRootChangeRefolds() {
        let s = Stream()
        s.started()
        s.user("u0", "edit")
        s.textFinal("m0", "editing")
        s.edit("e1", path: "\(Self.root)/src/a.swift")
        s.note("Lock acquired on src/a.swift.", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift"]))
        s.textFinal("m1", "done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "next")
        s.turn()

        let incremental = IncrementalTranscriptProjection()
        _ = incremental.update(events: s.events, worktreeRoot: Self.root)
        // Under a different root the edit path no longer strips, so the note must not fold.
        for root in [nil, "/elsewhere"] as [String?] {
            let live = incremental.update(events: s.events, worktreeRoot: root)
            let full = TranscriptProjection.items(s.events, worktreeRoot: root)
            #expect(live.items == full.items && live.lockLines == full.lockLines)
        }
    }

    /// The O(scope²) case the intra-scope sealing exists for: one `Task` runs for hundreds of
    /// events with no result. The outer watermark must stay pinned before the spawn (the card's
    /// children still grow) while (a) the scope's own projector seals most of the closed child
    /// activity, and (b) the pinned fast path skips the full watermark rescan for almost every
    /// child-only prefix.
    @Test func longOpenSubagentRunSealsInsideScope() {
        let s = Stream()
        s.started()
        s.user("u0", "long fan-out")
        s.textFinal("m0", "spawning")
        s.textFinal("m1", "kicking off the agent")  // closes m0; m1 stays the open pin
        s.toolStart("task1", "Task", .object(["prompt": .string("dig in")]))
        s.toolComplete("task1", "Task", .object(["prompt": .string("dig in")]))
        let spawnCount = s.events.count
        for i in 0..<60 {
            s.thinkingFinal("cth\(i)", "child step \(i)", parent: "task1")
            s.toolStart("ct\(i)", "Bash", .object(["command": .string("step \(i)")]), parent: "task1")
            s.toolComplete("ct\(i)", "Bash", .object(["command": .string("step \(i)")]), parent: "task1")
            s.result("ct\(i)")
            s.textFinal("cm\(i)", "child note \(i)", parent: "task1")
        }
        // Still no result for task1 — the run is live.
        let projector = assertEquivalent(s.events, expectSealing: true)
        #expect(projector.sealedEventCountForTesting < spawnCount,
                "the outer seam must not pass an open Task's spawn")
        let scopeSeals = projector.scopeSealedCountsForTesting()
        let scopeEventCount = s.events.count - spawnCount
        #expect((scopeSeals["task1"] ?? 0) > scopeEventCount / 2,
                "the open scope's closed children should seal: \(scopeSeals)")
        // ~5 events per prefix step × 2 reads (items + units) would be ~600 full scans without
        // the pinned fast path; with it, full scans stop shortly after the spawn pins the seam.
        #expect(projector.fullWatermarkScansForTesting < 60,
                "pinned fast path should skip full rescans, ran \(projector.fullWatermarkScansForTesting)")
    }

    /// A fan-out where two Tasks return and a third keeps streaming: the closed siblings sit in
    /// the unsealed tail (the open straggler pins the seam before the whole run of spawn cards),
    /// so their scopes must fold through their own projectors rather than from scratch per read.
    @Test func fanOutStragglerKeepsClosedSiblingsCheap() {
        let s = Stream()
        s.started()
        s.user("u0", "three ways")
        s.textFinal("m0", "spawning three")
        s.textFinal("m1", "here we go")
        for t in ["A", "B", "C"] {
            s.toolStart(t, "Task"); s.toolComplete(t, "Task")
        }
        for t in ["A", "B"] {
            s.textFinal("\(t)m0", "agent \(t) working", parent: t)
            s.toolStart("\(t)t0", "Read", parent: t)
            s.toolComplete("\(t)t0", "Read", parent: t)
            s.result("\(t)t0")
            s.textFinal("\(t)m1", "agent \(t) done", parent: t)
            s.result(t, .string("\(t) done"))
        }
        for i in 0..<25 {
            s.toolStart("Ct\(i)", "Grep", parent: "C")
            s.toolComplete("Ct\(i)", "Grep", parent: "C")
            s.result("Ct\(i)")
            s.textFinal("Cm\(i)", "C step \(i)", parent: "C")
        }
        assertEquivalent(s.events)
    }

    /// A nested scope that keeps streaming: the child Task spawns a grandchild that runs long.
    /// Sealing must advance *inside* the child scope up to the open grandchild's spawn, and the
    /// grandchild's own projector must seal its closed activity — recursion of the same rule.
    @Test func openGrandchildScopeSealsRecursively() {
        let s = Stream()
        s.started()
        s.user("u0", "nest deep")
        s.textFinal("m0", "spawning")
        s.textFinal("m1", "go")
        s.toolStart("task1", "Task"); s.toolComplete("task1", "Task")
        s.textFinal("c0", "child kicking off a helper", parent: "task1")
        s.textFinal("c1", "spawning helper now", parent: "task1")
        s.toolStart("task2", "Task", parent: "task1")
        s.toolComplete("task2", "Task", parent: "task1")
        for i in 0..<30 {
            s.toolStart("gt\(i)", "Read", parent: "task2")
            s.toolComplete("gt\(i)", "Read", parent: "task2")
            s.result("gt\(i)")
            s.textFinal("gm\(i)", "grandchild step \(i)", parent: "task2")
        }
        let projector = assertEquivalent(s.events)
        let scopeSeals = projector.scopeSealedCountsForTesting()
        #expect((scopeSeals["task2"] ?? 0) > 30, "the open grandchild scope should seal internally: \(scopeSeals)")
    }

    /// A closure-premise violation *inside* a scope: a grandchild Task returns, its card seals
    /// into the child scope's prefix (children baked, cursors snapshotted) — and then a late
    /// event arrives for the supposedly-finished grandchild. The cursor check must catch it and
    /// the scope must refold, keeping every prefix byte-identical to the full fold.
    @Test func lateEventIntoBakedScopeSelfHeals() {
        let s = Stream()
        s.started()
        s.user("u0", "nested")
        s.textFinal("m0", "spawning")
        s.textFinal("m1", "go")
        s.toolStart("task1", "Task"); s.toolComplete("task1", "Task")
        s.toolStart("task2", "Task", parent: "task1")
        s.toolComplete("task2", "Task", parent: "task1")
        s.textFinal("g0", "grandchild prose", parent: "task2")
        s.result("task2", .string("inner done"))
        // Plenty of closed child activity so task2's card seals inside task1's scope.
        for i in 0..<20 {
            s.toolStart("ct\(i)", "Bash", parent: "task1")
            s.toolComplete("ct\(i)", "Bash", parent: "task1")
            s.result("ct\(i)")
            s.textFinal("cm\(i)", "child step \(i)", parent: "task1")
        }
        // The violation: task2 was result-fenced, yet another grandchild event lands.
        s.textFinal("gLate", "late grandchild straggler", parent: "task2")
        for i in 20..<28 {
            s.toolStart("ct\(i)", "Bash", parent: "task1")
            s.toolComplete("ct\(i)", "Bash", parent: "task1")
            s.result("ct\(i)")
            s.textFinal("cm\(i)", "child step \(i)", parent: "task1")
        }
        assertEquivalent(s.events)
    }

    /// The store's pattern: sealing advances under display reads alone, then the summary pass
    /// asks for units for the first time mid-session — the units consumer must prime itself
    /// from the already-sealed prefix (fold the gap once) and stay equivalent thereafter.
    @Test func unitsConsumerPrimesLate() {
        let s = Stream()
        s.started()
        for t in 0..<4 {
            s.user("u\(t)", "turn \(t)")
            s.textFinal("m\(t)a", "working")
            s.toolStart("t\(t)", "Bash", .object(["command": .string("cmd \(t)")]))
            s.toolComplete("t\(t)", "Bash", .object(["command": .string("cmd \(t)")]))
            s.result("t\(t)")
            s.textFinal("m\(t)b", "done")
            s.turn()
        }
        let incremental = IncrementalTranscriptProjection()
        let half = s.events.count / 2
        for p in 0...half {
            _ = incremental.update(events: Array(s.events.prefix(p)), worktreeRoot: Self.root)
        }
        #expect(incremental.sealedEventCountForTesting > 0)
        for p in half...s.events.count {
            let prefix = Array(s.events.prefix(p))
            _ = incremental.update(events: prefix, worktreeRoot: Self.root)
            #expect(Self.unitsEqual(incremental.summarizableUnits(events: prefix),
                                    TranscriptProjection.summarizableUnits(prefix)))
        }
    }

    /// A root change refolds the display consumer but must not disturb the units consumer (the
    /// units fold has no root input) — both stay equivalent through the flip, on one instance.
    @Test func rootChangeLeavesUnitsIntact() {
        let s = Stream()
        s.started()
        s.user("u0", "edit")
        s.textFinal("m0", "editing")
        s.edit("e1", path: "\(Self.root)/src/a.swift")
        s.note("Lock acquired on src/a.swift.", lockEvent: true,
               lock: NoteLock(state: .acquired, paths: ["src/a.swift"]))
        s.textFinal("m1", "done")
        s.turn()
        s.user("u1", "…")
        s.textFinal("m2", "next")
        s.turn()

        let incremental = IncrementalTranscriptProjection()
        _ = incremental.update(events: s.events, worktreeRoot: Self.root)
        #expect(Self.unitsEqual(incremental.summarizableUnits(events: s.events),
                                TranscriptProjection.summarizableUnits(s.events)))
        for root in [nil, "/elsewhere", Self.root] as [String?] {
            let live = incremental.update(events: s.events, worktreeRoot: root)
            let full = TranscriptProjection.items(s.events, worktreeRoot: root)
            #expect(live.items == full.items && live.lockLines == full.lockLines)
            #expect(Self.unitsEqual(incremental.summarizableUnits(events: s.events),
                                    TranscriptProjection.summarizableUnits(s.events)))
        }
    }

    // MARK: - Fuzz

    /// Deterministic fuzz: compose random pattern blocks (turns, tool runs, subagents, locks,
    /// interrupts, empty thinking, thinking-tokens pings, input-delta bursts) and assert the
    /// property on every prefix.
    @Test(arguments: [UInt64(1), 7, 42, 1234, 99999])
    func fuzzedStreams(seed: UInt64) {
        var rng = ProjectionFuzzRNG(seed: seed)
        let s = Stream()
        s.started()
        var msg = 0, tool = 0, editPaths: [String] = []

        for turnIndex in 0..<Int(rng.next(in: 3...6)) {
            s.user("u\(turnIndex)", "turn \(turnIndex)")
            for _ in 0..<Int(rng.next(in: 1...6)) {
                switch rng.next(in: 0...10) {
                case 0...2:  // streamed message
                    let id = "m\(msg)"; msg += 1
                    for _ in 0..<Int(rng.next(in: 1...3)) { s.textDelta(id, "word ") }
                    if rng.next(in: 0...1) == 0 { s.textFinal(id, "final text \(id)") }
                case 3:      // thinking (sometimes redacted-empty), sometimes with token pings
                    let id = "th\(msg)"; msg += 1
                    if rng.next(in: 0...3) == 0 { s.thinkingFinal(id, "") }
                    else {
                        if rng.next(in: 0...1) == 0 { s.thinkingTokens(Int(rng.next(in: 10...500))) }
                        s.thinkingDelta(id, "hmm")
                        if rng.next(in: 0...1) == 0 { s.thinkingTokens(Int(rng.next(in: 10...900))) }
                        s.thinkingFinal(id, "hmm indeed")
                    }
                case 4...5:  // tool run, occasionally with an input-delta burst
                    for _ in 0..<Int(rng.next(in: 1...3)) {
                        let id = "t\(tool)"; tool += 1
                        s.toolStart(id, "Bash", .object(["command": .string("cmd \(id)")]))
                        for _ in 0..<Int(rng.next(in: 0...3)) { s.inputDelta(id, "{\"partial\":") }
                        s.toolComplete(id, "Bash", .object(["command": .string("cmd \(id)")]))
                        if rng.next(in: 0...5) > 0 { s.result(id) }  // occasionally unfinished
                    }
                case 6:      // edit + lock chatter
                    let path = "src/f\(tool).swift"
                    let id = "e\(tool)"; tool += 1
                    if rng.next(in: 0...1) == 0 {
                        s.note("Waiting for a lock on \(path)…", lockEvent: true,
                               lock: NoteLock(state: .waiting, paths: [path]))
                    }
                    s.edit(id, path: "\(Self.root)/\(path)")
                    s.note("Lock acquired on \(path).", lockEvent: true,
                           lock: NoteLock(state: .acquired, paths: [path]))
                    editPaths.append(path)
                case 7:      // subagent — occasionally a longer run left open (interrupted, or
                             // still streaming when the turn is cut), so seams and scope sealers
                             // see open scopes too
                    let id = "task\(tool)"; tool += 1
                    s.toolStart(id, "Task"); s.toolComplete(id, "Task")
                    s.textFinal("c\(msg)", "child prose", parent: id); msg += 1
                    for _ in 0..<Int(rng.next(in: 1...5)) {
                        let child = "ct\(tool)"; tool += 1
                        s.toolStart(child, "Read", parent: id)
                        s.toolComplete(child, "Read", parent: id)
                        if rng.next(in: 0...5) > 0 { s.result(child) }
                        s.textFinal("c\(msg)", "child update", parent: id); msg += 1
                    }
                    if rng.next(in: 0...3) > 0 { s.result(id, .string("subagent done")) }
                case 8:      // a long-held lock releases against some sealed edit
                    if let path = editPaths.randomElement(using: &rng.generator) {
                        s.note("Lock released on \(path).", lockEvent: true,
                               lock: NoteLock(state: .released, paths: [path]))
                    }
                case 9:      // approval / error rows
                    if rng.next(in: 0...1) == 0 { s.approval("Bash") } else { s.error("api hiccup") }
                default:     // ambient rows
                    if rng.next(in: 0...1) == 0 { s.usage() } else { s.note("nvrsion: landed edit.") }
                }
            }
            if rng.next(in: 0...7) == 0 { s.finished(.interrupted) }
            s.turn()
        }
        assertEquivalent(s.events, expectSealing: true)
    }
}

/// Small deterministic RNG so fuzz failures reproduce exactly (mirrors the iOS suite's
/// SplitMix64, renamed to avoid a collision if the two suites ever share a target).
struct ProjectionFuzzRNG {
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
    var generator: Generator
    init(seed: UInt64) { generator = Generator(state: seed) }
    mutating func next(in range: ClosedRange<UInt64>) -> UInt64 {
        UInt64.random(in: range, using: &generator)
    }
}

// MARK: - Sealed-prefix boundary (downstream passes keep sealed results, recompute the tail)

extension IncrementalTranscriptProjectionTests {

    /// `turns` finished turns of ~20 events each, with unique ids per turn.
    static func settledHistory(turns: Int, into s: Stream) {
        s.started()
        for t in 0..<turns {
            s.user("u\(t)", "do thing \(t)")
            s.thinkingDelta("th\(t)", "hmm ")
            s.thinkingFinal("th\(t)", "hmm okay")
            for chunk in 0..<3 { s.textDelta("m\(t)", "chunk \(chunk) ") }
            s.toolStart("t\(t)a", "Bash", .object(["command": .string("ls \(t)")]))
            s.inputDelta("t\(t)a", "{\"command\":")
            s.toolComplete("t\(t)a", "Bash", .object(["command": .string("ls \(t)")]))
            s.result("t\(t)a", .string("files \(t)"))
            s.toolStart("t\(t)b", "Read", .object(["file_path": .string("/repo/wt/f\(t).swift")]))
            s.toolComplete("t\(t)b", "Read", .object(["file_path": .string("/repo/wt/f\(t).swift")]))
            s.result("t\(t)b", .string("contents"))
            s.textFinal("m\(t)", "chunk 0 chunk 1 chunk 2 done \(t)")
            s.note("noted \(t)")
            s.usage()
            s.usage()
            s.raw("ambient \(t)")
            s.turn()
            s.finished()
        }
    }

    /// What the transcript worker's post-pass derives, reduced to its essence: the display rows
    /// (advanced detail hidden, so fewer than the projector's rows), a per-row derived value, and
    /// a running count over the events carried across the seam. `rowsTouched`/`eventsTouched`
    /// are the test-only instrumentation: how much of the input each pass actually walked.
    struct ToyPostPass {
        var cursor = TranscriptSealedPrefixCursor()
        /// The cached display prefix: display rows of projected rows `[0..<cursor.rows)`.
        var sealedRowIDs: [String] = []
        /// Projected rows behind `sealedRowIDs` (the cursor's row space, not the display's).
        var sealedProjectedRows = 0
        /// One derived value per cached display row, like the worker's presentation maps.
        var rowCache: [String: Int] = [:]
        var sealedAssistantChunks = 0
        var rowsTouched = 0
        var eventsTouched = 0
        var lastPlan: TranscriptSealedPrefixCursor.Plan?
        /// The worker's lock rule: tool-call ids of the group entries in the cached prefix (the
        /// only cached rows a lock line reaches), and the previous pass's lock lines.
        var groupCallIDs: Set<String> = []
        var lastLockLines: [String: [NoteLock]] = [:]
        /// The worker's `post_pass_reset` for every pass that dropped a held prefix.
        var resets: [String] = []
        /// Last pass's work rows, so a row whose value changed is "cold" — the worker's cold
        /// presentation. Cold rows are committed like any other (only their cost is re-measured).
        var lastWorkRows: [String: TranscriptItem] = [:]
        var coldRowsCommitted = 0

        /// Display rows in the cached prefix: what the worker logs as `sealed_rows`.
        var sealedRows: Int { sealedRowIDs.count }

        private mutating func dropPrefix() {
            sealedRowIDs = []
            sealedProjectedRows = 0
            rowCache = [:]
            sealedAssistantChunks = 0
            groupCallIDs = []
            cursor.invalidate()
        }

        private static func groupEntryIDs(_ rows: [TranscriptItem]) -> [String] {
            rows.flatMap { item -> [String] in
                switch item {
                case .toolGroup(_, _, let entries):
                    return entries.flatMap { [$0.call.toolCallID] + groupEntryIDs($0.children) }
                case .tool(_, _, _, _, let children):
                    return groupEntryIDs(children)
                default:
                    return []
                }
            }
        }

        private static func assistantChunks<S: Sequence>(_ events: S) -> Int
        where S.Element == AgentEvent {
            events.reduce(0) { count, event in
                if case .assistantText = event.kind { return count + 1 }
                return count
            }
        }

        mutating func run(_ projected: TranscriptProjectionResult, events: [AgentEvent])
            -> (rowIDs: [String], assistantChunks: Int)
        {
            let seal = projected.boundary
            var reset: String?
            if projected.lockLines != lastLockLines {
                if groupCallIDs.contains(where: { projected.lockLines[$0] != lastLockLines[$0] }) {
                    dropPrefix()
                    reset = "lock"
                }
                lastLockLines = projected.lockLines
            }
            var plan = cursor.plan(seal, items: projected.items)
            if sealedProjectedRows != plan.reusedRows {   // the cache died with the cursor
                reset = reset ?? plan.rebuildReason.map { "rebuilt:\($0.rawValue)" } ?? "mismatch"
                dropPrefix()
                plan = cursor.plan(seal, items: projected.items)
            }
            if let reset { resets.append(reset) }
            lastPlan = plan
            let newlySealedRows = projected.items[plan.reusedRows..<seal.sealedRows]
            let tailRows = projected.items[seal.sealedRows...]
            rowsTouched += newlySealedRows.count + tailRows.count
            let newlySealedItems = TranscriptProjection.hidingAdvancedDetail(
                in: Array(newlySealedRows))
            let tailItems = TranscriptProjection.hidingAdvancedDetail(in: Array(tailRows))
            coldRowsCommitted += newlySealedItems.filter { lastWorkRows[$0.id] != $0 }.count
            lastWorkRows = Dictionary(
                (newlySealedItems + tailItems).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            groupCallIDs.formUnion(Self.groupEntryIDs(newlySealedItems))
            let newlySealed = newlySealedItems.map(\.id)
            let tail = tailItems.map(\.id)
            let newlySealedEvents = events[plan.reusedEvents..<seal.sealedEvents]
            let tailEvents = events[seal.sealedEvents...]
            eventsTouched += newlySealedEvents.count + tailEvents.count
            let sealedChunks = sealedAssistantChunks + Self.assistantChunks(newlySealedEvents)
            let result = (sealedRowIDs + newlySealed + tail,
                          sealedChunks + Self.assistantChunks(tailEvents))
            for id in newlySealed { rowCache[id] = id.utf8.count }
            sealedRowIDs += newlySealed
            sealedProjectedRows = seal.sealedRows
            sealedAssistantChunks = sealedChunks
            cursor.commit(seal)
            return result
        }
    }

    @Test func sealBoundaryAdvancesMonotonicallyWithAStablePrefix() {
        let s = Stream()
        Self.settledHistory(turns: 10, into: s)
        let projector = IncrementalTranscriptProjection()
        var previous: TranscriptSealBoundary?
        var previousIDs: [String] = []
        for p in 1...s.events.count {
            let prefix = Array(s.events.prefix(p))
            let projected = projector.project(events: prefix, worktreeRoot: Self.root)
            let seal = projected.boundary
            #expect(seal.eventCount == p)
            #expect(seal.sealedEvents <= p)
            #expect(seal.sealedRows <= projected.items.count)
            #expect(seal.tailEvents == p - seal.sealedEvents)
            #expect(seal.lastSealedRowID == (seal.sealedRows > 0 ? projected.items[seal.sealedRows - 1].id : nil))
            if let previous, previous.epoch == seal.epoch {
                #expect(seal.sealedRows >= previous.sealedRows, "prefix shrank at \(p)")
                #expect(seal.sealedEvents >= previous.sealedEvents, "watermark regressed at \(p)")
                // Sealed rows are append-only: the previous prefix is unchanged.
                #expect(
                    Array(projected.items.prefix(previous.sealedRows).map(\.id))
                        == Array(previousIDs.prefix(previous.sealedRows)),
                    "sealed prefix changed at \(p)")
            }
            previous = seal
            previousIDs = projected.items.map(\.id)
        }
        #expect(previous?.sealedRows ?? 0 > 0)
        #expect(previous?.refolds == 0)
    }

    @Test func aRefoldBumpsTheEpochAndTheCursorRebuildsThePrefix() {
        let s = Stream()
        Self.settledHistory(turns: 6, into: s)
        let projector = IncrementalTranscriptProjection()
        var cursor = TranscriptSealedPrefixCursor()

        let first = projector.project(events: s.events, worktreeRoot: Self.root)
        #expect(first.boundary.sealedRows > 0)
        var plan = cursor.plan(first.boundary, items: first.items)
        #expect(plan.reusedRows == 0 && !plan.rebuilt)   // nothing cached yet
        cursor.commit(first.boundary)

        // Appending only extends: the whole sealed prefix is reusable.
        let more = Stream(startSeq: s.events.last!.seq)
        more.user("ux", "more")
        more.textFinal("mx", "more text")
        more.turn()
        let extended = s.events + more.events
        let second = projector.project(events: extended, worktreeRoot: Self.root)
        #expect(second.boundary.epoch == first.boundary.epoch)
        plan = cursor.plan(second.boundary, items: second.items)
        #expect(plan.reusedRows == first.boundary.sealedRows && !plan.rebuilt)
        #expect(plan.reusedEvents == first.boundary.sealedEvents)
        cursor.commit(second.boundary)

        // History shrinking under the watermark refolds from scratch: new epoch, nothing reusable.
        let shrunk = Array(s.events.prefix(second.boundary.sealedEvents / 2))
        let third = projector.project(events: shrunk, worktreeRoot: Self.root)
        #expect(third.boundary.epoch != second.boundary.epoch)
        #expect(third.boundary.refolds > second.boundary.refolds)
        plan = cursor.plan(third.boundary, items: third.items)
        #expect(plan.rebuilt && plan.reusedRows == 0 && plan.reusedEvents == 0)
        cursor.commit(third.boundary)

        // A different worktree root also rebuilds the sealed display rows.
        let fourth = projector.project(events: shrunk, worktreeRoot: "/elsewhere")
        #expect(fourth.boundary.epoch != third.boundary.epoch)
        plan = cursor.plan(fourth.boundary, items: fourth.items)
        #expect(plan.rebuilt && plan.reusedRows == 0)
        cursor.commit(fourth.boundary)

        // And the rebuilt prefix extends again afterwards.
        let fifth = projector.project(events: extended, worktreeRoot: "/elsewhere")
        plan = cursor.plan(fifth.boundary, items: fifth.items)
        #expect(!plan.rebuilt)
        #expect(plan.reusedRows == fourth.boundary.sealedRows)
    }

    @Test func aCursorWhoseSeamRowMovedRebuilds() {
        let s = Stream()
        Self.settledHistory(turns: 4, into: s)
        let projector = IncrementalTranscriptProjection()
        let projected = projector.project(events: s.events, worktreeRoot: Self.root)
        var cursor = TranscriptSealedPrefixCursor()
        _ = cursor.plan(projected.boundary, items: projected.items)
        cursor.commit(projected.boundary)
        // Same epoch and counts, but the row at the seam is a different row.
        var altered = projected.items
        altered.swapAt(projected.boundary.sealedRows - 1, 0)
        let plan = cursor.plan(projected.boundary, items: altered)
        #expect(plan.rebuilt && plan.reusedRows == 0)
    }

    /// A 40,000-event history with 200 appended streaming batches: every batch's post-pass work
    /// is exactly the rows and events past the previous batch's seam (the then-live tail plus
    /// what arrived since), never the history, and the outputs equal the full pass. The cached
    /// display prefix never counts more rows than the display list, and its per-row cache never
    /// holds more entries than that list has rows.
    @Test func postPassWorkIsProportionalToTheTailAndEqualsTheFullPass() {
        let s = Stream()
        Self.settledHistory(turns: 2_000, into: s)
        #expect(s.events.count >= 40_000)
        let projector = IncrementalTranscriptProjection()
        var pass = ToyPostPass()

        var projected = projector.project(events: s.events, worktreeRoot: Self.root)
        var output = pass.run(projected, events: s.events)
        let historyRows = projected.items.count
        let baselineRefolds = projected.boundary.refolds
        #expect(historyRows > 4_000)
        #expect(pass.rowsTouched >= historyRows)   // the first pass is the one full walk
        // The seal boundary counts the projector's rows; the display list hides advanced detail.
        // In this history the projector's sealed rows outnumber every display row, which is why
        // a display-side `sealed_rows` must count the cached display prefix instead.
        #expect(projected.boundary.sealedRows <= projected.items.count)
        #expect(projected.boundary.sealedRows > output.rowIDs.count)
        #expect(pass.sealedRows <= output.rowIDs.count)
        #expect(pass.rowCache.count <= output.rowIDs.count)

        var maxRowsPerBatch = 0
        var maxEventsPerBatch = 0
        var batchesChecked = 0
        s.user("live", "stream something")
        for batch in 0..<200 {
            let rowsBefore = pass.rowsTouched
            let eventsBefore = pass.eventsTouched
            let previousSeal = projected.boundary
            let previousRows = projected.items.count
            let eventsBeforeBatch = previousSeal.eventCount
            if batch % 10 == 9 {
                // Close the message, run a tool, start the next message: the seal advances.
                s.textFinal("live-m\(batch / 10)", "message \(batch / 10) final")
                s.toolStart("live-t\(batch)", "Bash", .object(["command": .string("ls")]))
                s.toolComplete("live-t\(batch)", "Bash", .object(["command": .string("ls")]))
                s.result("live-t\(batch)", .string("ok"))
            } else {
                s.textDelta("live-m\(batch / 10)", "delta \(batch) ")
            }
            projected = projector.project(events: s.events, worktreeRoot: Self.root)
            output = pass.run(projected, events: s.events)
            let rowsWalked = pass.rowsTouched - rowsBefore
            let eventsWalked = pass.eventsTouched - eventsBefore
            maxRowsPerBatch = max(maxRowsPerBatch, rowsWalked)
            maxEventsPerBatch = max(maxEventsPerBatch, eventsWalked)
            #expect(projected.boundary.refolds == baselineRefolds, "a batch refolded the history")
            // Exactly the previous tail plus what arrived: nothing before the last seam.
            #expect(
                rowsWalked == previousRows - previousSeal.sealedRows
                    + (projected.items.count - previousRows),
                "batch \(batch) walked \(rowsWalked) rows")
            #expect(
                eventsWalked == previousSeal.tailEvents + (s.events.count - eventsBeforeBatch),
                "batch \(batch) walked \(eventsWalked) events")
            #expect(pass.sealedRows <= output.rowIDs.count)
            #expect(pass.rowCache.count <= output.rowIDs.count)

            if batch % 25 == 24 || batch == 199 {
                batchesChecked += 1
                let full = TranscriptProjection.items(s.events, worktreeRoot: Self.root)
                #expect(projected.items == full.items)
                #expect(projected.lockLines == full.lockLines)
                #expect(
                    output.rowIDs
                        == TranscriptProjection.hidingAdvancedDetail(in: full.items).map(\.id))
                let fullChunks = s.events.reduce(0) { count, event in
                    if case .assistantText = event.kind { return count + 1 }
                    return count
                }
                #expect(output.assistantChunks == fullChunks)
            }
        }
        #expect(batchesChecked == 8)
        // Per batch: one live message's deltas (at most ten batches of them) and a tool, against
        // a 40,000-event / 4,000-row history.
        #expect(maxRowsPerBatch <= 8, "a batch walked \(maxRowsPerBatch) rows of \(historyRows)")
        #expect(maxEventsPerBatch <= 32, "a batch walked \(maxEventsPerBatch) events")
        // Two hundred batches cost far less than one more full pass over the history.
        let streamingRows = pass.rowsTouched - historyRows
        #expect(streamingRows < historyRows / 4, "streaming walked \(streamingRows) rows")
    }

    /// The cached display prefix and its per-row cache stay within the display list across
    /// refolds: a refold rebuilds them from row 0 rather than appending to what was cached.
    @Test func sealedDisplayPrefixAndItsCacheStayWithinTheDisplayRows() {
        let s = Stream()
        Self.settledHistory(turns: 60, into: s)
        let projector = IncrementalTranscriptProjection()
        var pass = ToyPostPass()
        var events = s.events

        @discardableResult
        func check(_ label: String, root: String = Self.root) -> Int {
            let projected = projector.project(events: events, worktreeRoot: root)
            let output = pass.run(projected, events: events)
            let display = TranscriptProjection.hidingAdvancedDetail(
                in: TranscriptProjection.items(events, worktreeRoot: root).items).map(\.id)
            #expect(output.rowIDs == display, "\(label)")
            #expect(pass.sealedRows <= output.rowIDs.count, "\(label)")
            #expect(pass.rowCache.count <= output.rowIDs.count, "\(label)")
            #expect(pass.rowCache.count == pass.sealedRows, "\(label)")
            #expect(projected.boundary.sealedRows <= projected.items.count, "\(label)")
            return projected.boundary.epoch
        }

        let firstEpoch = check("history")
        let more = Stream(startSeq: events.last!.seq)
        for t in 0..<20 {
            more.user("ux\(t)", "more \(t)")
            more.thinkingFinal("thx\(t)", "hmm")
            more.textFinal("mx\(t)", "more text \(t)")
            more.usage()
            more.turn()
        }
        for cut in stride(from: 5, through: more.events.count, by: 5) {
            events = s.events + more.events.prefix(cut)
            check("append \(cut)")
        }
        // History shrinks under the watermark: a refold, so a new epoch and a rebuilt prefix.
        events = Array(s.events.prefix(s.events.count / 3))
        let shrunkEpoch = check("shrunk")
        #expect(shrunkEpoch != firstEpoch)
        // A different root rebuilds the sealed display rows too.
        #expect(check("root change", root: "/elsewhere") != shrunkEpoch)
        events = s.events + more.events
        check("regrown", root: "/elsewhere")
    }

    /// Live shapes the transcript worker meets in production, beyond the plain streaming message.
    enum LiveShape: String, CaseIterable, Sendable {
        /// The chat's settled seed failed to load (`invalid(corrupt: ...)`): every refresh hands
        /// the projector a nil seed.
        case absentSeed
        /// The same settled seed handed over again on every refresh, as a fresh value.
        case repeatedSeed
        /// Orchestra workers running: a supervise call and a group of edits stay open in the tail
        /// while their lock lines change on every batch.
        case runningOrchestraLocks
        /// A subagent card at the tail whose children change on every batch, closing each cycle
        /// so the seal still advances (a row that is cold when it seals).
        case tailCardChangesEveryBatch
    }

    /// The 40,000-event / 200-batch fixture under each production shape: the first pass — every
    /// row cold, as after opening a chat — commits the whole sealed prefix; after it no batch
    /// drops the prefix, and every batch walks exactly the previous tail plus what arrived.
    @Test(arguments: LiveShape.allCases)
    func postPassWorkStaysBoundedByTheTailInProductionShapes(_ shape: LiveShape) {
        let s = Stream()
        Self.settledHistory(turns: 2_000, into: s)
        #expect(s.events.count >= 40_000)
        let projector = IncrementalTranscriptProjection()
        var pass = ToyPostPass()

        // The seed, when there is one, is the history up to the projector's own seal point; the
        // projector is then handed only the events after its watermark, as the worker does.
        let seedCut = shape == .repeatedSeed
            ? IncrementalTranscriptProjection.stableSealCount(of: s.events) : 0
        let seedEvents = Array(s.events.prefix(seedCut))
        if shape == .repeatedSeed { #expect(seedCut > 30_000) }
        func runPass() -> (TranscriptProjectionResult, [String]) {
            switch shape {
            case .absentSeed:
                projector.setSettledPrefix(nil)
            case .repeatedSeed:
                projector.setSettledPrefix(TranscriptRenderIndex.SettledHistory(
                    events: seedEvents, watermarkSequence: seedEvents.last!.seq,
                    canonicalByteOffset: 4_096, renderIndexByteOffset: 512))
            case .runningOrchestraLocks, .tailCardChangesEveryBatch:
                break
            }
            let events = Array(s.events[seedCut...])
            let projected = projector.project(events: events, worktreeRoot: Self.root)
            return (projected, pass.run(projected, events: events).rowIDs)
        }

        var (projected, rowIDs) = runPass()
        let historyRows = projected.items.count
        let epoch = projected.boundary.epoch
        let refolds = projected.boundary.refolds
        // The first pass commits although every row was cold: nothing is left for pass two.
        #expect(pass.sealedRows > 0)
        #expect(pass.coldRowsCommitted == pass.sealedRows)
        #expect(pass.resets.isEmpty)
        let sealedRowsAfterOpen = pass.sealedRows

        if shape == .runningOrchestraLocks {
            s.toolStart("live-supervise", MCPApprovalServer.qualifiedOrchestraSuperviseToolName)
            s.toolStart("live-e1", "Edit", .object(["file_path": .string("\(Self.root)/A.swift")]))
            s.toolStart("live-e2", "Edit", .object(["file_path": .string("\(Self.root)/B.swift")]))
        }
        s.user("live", "stream something")
        var maxEventsPerBatch = 0
        var lockChanges = 0
        var batchesChecked = 0
        for batch in 0..<200 {
            let rowsBefore = pass.rowsTouched
            let eventsBefore = pass.eventsTouched
            let previousSeal = projected.boundary
            let previousRows = projected.items.count
            let previousLockLines = projected.lockLines
            switch shape {
            case .runningOrchestraLocks:
                // A worker's lock on an open edit, then a supervisor-held one on the open
                // supervise card: tail cards only, so the cached prefix stays.
                let state: NoteLock.State = batch.isMultiple(of: 2) ? .acquired : .released
                s.note("Lock on A.swift.", lockEvent: true,
                       lock: NoteLock(state: state, paths: ["A.swift"]))
                s.note("Lock on Worker\(batch).swift.", lockEvent: true,
                       lock: NoteLock(state: .acquired, paths: ["Worker\(batch).swift"]))
            case .tailCardChangesEveryBatch:
                let task = "live-task\(batch / 10)"
                if batch % 10 == 0 { s.toolStart(task, "Task") }
                s.textFinal("live-child\(batch)", "child \(batch)", parent: task)
                if batch % 10 == 9 { s.result(task, .string("subagent done")) }
            case .absentSeed, .repeatedSeed:
                break
            }
            if batch % 10 == 9 {
                s.textFinal("live-m\(batch / 10)", "message \(batch / 10) final")
                s.toolStart("live-t\(batch)", "Bash", .object(["command": .string("ls")]))
                s.toolComplete("live-t\(batch)", "Bash", .object(["command": .string("ls")]))
                s.result("live-t\(batch)", .string("ok"))
            } else {
                s.textDelta("live-m\(batch / 10)", "delta \(batch) ")
            }
            (projected, rowIDs) = runPass()
            let rowsWalked = pass.rowsTouched - rowsBefore
            let eventsWalked = pass.eventsTouched - eventsBefore
            maxEventsPerBatch = max(maxEventsPerBatch, eventsWalked)
            if projected.lockLines != previousLockLines { lockChanges += 1 }
            #expect(projected.boundary.epoch == epoch, "\(shape) batch \(batch) bumped the epoch")
            #expect(projected.boundary.refolds == refolds, "\(shape) batch \(batch) refolded")
            #expect(pass.resets.isEmpty, "\(shape) batch \(batch) reset: \(pass.resets)")
            #expect(
                rowsWalked == previousRows - previousSeal.sealedRows
                    + (projected.items.count - previousRows),
                "\(shape) batch \(batch) walked \(rowsWalked) rows")
            #expect(
                eventsWalked == previousSeal.tailEvents
                    + (s.events.count - seedCut - previousSeal.eventCount),
                "\(shape) batch \(batch) walked \(eventsWalked) events")

            if batch == 99 || batch == 199 {
                batchesChecked += 1
                let full = TranscriptProjection.items(s.events, worktreeRoot: Self.root)
                #expect(projected.items == full.items, "\(shape) batch \(batch)")
                #expect(projected.lockLines == full.lockLines, "\(shape) batch \(batch)")
                #expect(
                    rowIDs == TranscriptProjection.hidingAdvancedDetail(in: full.items).map(\.id),
                    "\(shape) batch \(batch)")
            }
        }
        #expect(batchesChecked == 2)
        // The open supervise/edits pin the seam for the whole run, so there the tail is every
        // event since it opened; elsewhere it is one cycle's. Never the 40,000-event history.
        let eventBound = shape == .runningOrchestraLocks ? 2_000 : 64
        #expect(maxEventsPerBatch <= eventBound, "\(shape): \(maxEventsPerBatch) events")
        if shape == .runningOrchestraLocks {
            #expect(lockChanges == 200)
        } else {
            // The seal kept advancing, and two hundred batches cost far less than one full pass.
            #expect(pass.sealedRows > sealedRowsAfterOpen)
            #expect(pass.rowsTouched - historyRows < historyRows / 4)
        }
    }

    /// The one lock shape that still drops the prefix, and must say so: a release folding onto an
    /// edit that sits in a cached (sealed) group — its group card changes. The prefix is rebuilt
    /// once, with `post_pass_reset=lock`, and reused again from the next batch.
    @Test func aLockLineOnASealedGroupResetsOnceAndSaysSo() {
        let s = Stream()
        s.started()
        s.user("u0", "edit two files")
        s.edit("e1", path: "\(Self.root)/A.swift")
        s.edit("e2", path: "\(Self.root)/B.swift")
        s.textFinal("m0", "edited")
        s.turn()
        Self.settledHistory(turns: 40, into: s)
        let projector = IncrementalTranscriptProjection()
        var pass = ToyPostPass()
        func runPass() -> TranscriptProjectionResult {
            let projected = projector.project(events: s.events, worktreeRoot: Self.root)
            _ = pass.run(projected, events: s.events)
            return projected
        }
        let first = runPass()
        #expect(pass.groupCallIDs.isSuperset(of: ["e1", "e2"]))
        #expect(pass.resets.isEmpty)

        s.note("Lock released on A.swift.", lockEvent: true,
               lock: NoteLock(state: .released, paths: ["A.swift"]))
        let released = runPass()
        #expect(released.lockLines["e1"]?.map(\.state) == [.released])
        #expect(released.boundary.epoch == first.boundary.epoch)
        #expect(pass.resets == ["lock"])
        #expect(pass.lastPlan?.reusedRows == 0)

        s.user("u-next", "more")
        s.textFinal("m-next", "sure")
        s.turn()
        _ = runPass()
        #expect(pass.resets == ["lock"])
        #expect(pass.lastPlan?.reusedRows ?? 0 > 0)
    }

    /// Each way a held prefix can fail to extend names itself, so the worker's
    /// `post_pass_reset=rebuilt:<reason>` says which.
    @Test func aRebuiltPlanNamesItsReason() {
        let s = Stream()
        Self.settledHistory(turns: 6, into: s)
        let projector = IncrementalTranscriptProjection()
        let projected = projector.project(events: s.events, worktreeRoot: Self.root)
        var cursor = TranscriptSealedPrefixCursor()
        #expect(cursor.plan(projected.boundary, items: projected.items).rebuildReason == nil)
        cursor.commit(projected.boundary)
        #expect(cursor.plan(projected.boundary, items: projected.items).rebuildReason == nil)

        let rooted = projector.project(events: s.events, worktreeRoot: "/elsewhere")
        #expect(cursor.plan(rooted.boundary, items: rooted.items).rebuildReason == .epoch)
        cursor.commit(rooted.boundary)

        var altered = rooted.items
        altered.swapAt(rooted.boundary.sealedRows - 1, 0)
        #expect(cursor.plan(rooted.boundary, items: altered).rebuildReason == .seam)
        cursor.commit(rooted.boundary)

        let shorter = TranscriptSealBoundary(
            epoch: rooted.boundary.epoch, sealedRows: rooted.boundary.sealedRows - 1,
            sealedEvents: rooted.boundary.sealedEvents, eventCount: rooted.boundary.eventCount,
            lastSealedRowID: nil, refolds: rooted.boundary.refolds)
        let plan = cursor.plan(shorter, items: rooted.items)
        #expect(plan.rebuilt && plan.rebuildReason == .shrank)
    }
}
