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
                backendSessionID: "native", model: "claude-fable-5-2", cwd: cwd, toolNames: [])))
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

}
