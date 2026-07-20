import Foundation

/// Stable-prefix incremental transcript projector for the macOS app — plan item 4 of
/// docs/MAIN_THREAD_PERFORMANCE_PLAN.md, porting the iOS implementation
/// (docs/TRANSCRIPT_INCREMENTAL_PROJECTION.md) to `NucleicCore`'s richer projection.
///
/// `TranscriptProjection.items(_:worktreeRoot:)` folds the whole stream on every read, so a
/// streaming turn of K deltas over an N-event transcript costs O(N·K) ≈ O(N²) per session. But
/// the stream is immutable except at the tail: everything before the live turn is frozen — its
/// `messageID`s and `toolCallID`s never recur. So this projector **seals** the longest provably
/// stable prefix of the folded item list once, and re-folds only the unstable suffix per update:
/// O(live-tail) instead of O(N).
///
/// The seal point (an index into the raw event stream) is chosen so that
/// `fold(prefix) ++ fold(tail)` is byte-identical to `fold(whole)`:
///
/// 1. **No coalescing key crosses the seam.** Text/thinking/tool items coalesce on
///    `messageID`/`toolCallID` (and a subagent's events name their parent Task). An exact
///    interval check over the current stream forbids any seam inside an id's first→last
///    reference span, so no item can straddle it.
/// 2. **No id can recur after the seam.** Future arrivals are fenced by closure rules read off
///    the stream itself: a tool is closed once its result arrived; a message/thinking block once
///    a different message has started in its scope; everything, once its turn completed. These
///    are the premises of the design doc ("the stream is immutable except at the tail"); if one
///    is ever violated — a tail event referencing a sealed id (a late `fileChange`, a resumed
///    message, a note tagged with a sealed edit) — it is *detected* and the projector resets and
///    re-folds from scratch, so correctness never rests on them.
/// 3. **No tool run is split.** `coalesceToolRuns` merges adjacent `.tool` items, so the seam
///    only falls where the last folded *top-level* item is a hard separator — a visible non-tool
///    row that a future tool call can't merge across. Subagent-owned events create nothing at the
///    top level, so they neither open nor close a run there (partitioning routes them into their
///    Task card's `children`); debug rows, foldable lock notes, and empty redacted-thinking rows
///    are transparent to runs and therefore to this rule too.
/// 4. **No thinking-tokens meter is split.** `flatItems` coalesces a run of
///    `system/thinking_tokens` pings into one live `.thinkingTokens` meter that stays open across
///    interleaved thinking deltas; the whole ping run is kept on one side of the seam (its
///    first→last ping is an interval like an id span, and an open run caps the seam).
/// 5. **Lock notes fold exactly, even across the seam.** A lock's `released` note lands when the
///    file lands in the parent — potentially many turns after the edit it brackets — so sealed
///    edit calls stay reachable through a registry (`TranscriptProjection.PriorEdit`): a tail
///    note that path-matches a sealed edit folds into `lockLines` under that call's id, exactly
///    where a whole-stream fold would put it. No lag heuristic, no divergence. (The macOS
///    projection carries lock lines *beside* the items, so no sealed item ever needs patching.)
/// 6. **`worktreeRoot` is a carried input.** Lock-path normalization bakes the root into sealed
///    folds, so a different root on a later update resets everything.
///
/// Any doubt — the event list shrank, the stream identity changed (`firstSeq`), the prefix under
/// the watermark was rewritten (backfill by seq), seq ordering regressed, or a sealed id is
/// referenced — is answered with a full refold. Correctness over speed, always.
///
/// The equivalence suite (`IncrementalTranscriptProjectionTests`) replays streams and asserts
/// `incremental(prefix) == TranscriptProjection.items(prefix, worktreeRoot:)` — items *and*
/// `lockLines` — for **every** prefix: the whole correctness argument, checked mechanically.
///
/// Pure Foundation + NucleicProtocol with no main-actor requirement; outputs are immutable value
/// types. The instance itself is single-owner mutable state (not thread-safe): hold one per open
/// transcript, like the `ProjectionCache` it is designed to replace, and call it from one
/// isolation domain at a time.
public final class IncrementalTranscriptProjection {

    public init() {}

    // MARK: - Sealed state

    /// Folded output of the stable prefix — appended to at each seal, never re-walked.
    private var sealedItems: [TranscriptItem] = []
    /// Lock lines folded within (or onto) the sealed prefix, keyed by the edit's tool-call id.
    /// The per-update result is a copy of this map with the tail's folds merged in.
    private var sealedLockLines: [String: [NoteLock]] = [:]
    /// Watermark into the raw stream: `events[0..<sealedEventCount]` produced `sealedItems`.
    private var sealedEventCount = 0
    /// `events[sealedEventCount - 1].seq` at seal time — detects a rewritten/merged prefix
    /// (a reconnect backfill slotting events in by seq) that shifts history under the watermark.
    private var sealedLastSeq: UInt64 = 0
    /// The stream's first seq — detects a session switch / stream reset.
    private var streamFirstSeq: UInt64?
    /// The root baked into sealed lock folds; a different value on a later update resets.
    private var worktreeRoot: String?
    /// Whether `worktreeRoot` has been recorded at least once (distinguishes "never updated"
    /// from a legitimately nil root, so the very first update never spuriously resets).
    private var hasWorktreeRoot = false
    /// Every `messageID`/`toolCallID` referenced by a sealed event. A later event referencing one
    /// would mutate sealed output — detected here, answered with a full reset (self-healing).
    private var sealedIDs: Set<String> = []
    /// Sealed edit-class calls in item order, for cross-seam lock-note folding (rule 5).
    private var sealedEdits: [TranscriptProjection.PriorEdit] = []

    // MARK: - Read memo

    /// The view layer re-reads far more often than the stream changes (scroll geometry, hover,
    /// selection); this collapses those redundant reads to a cached return, as the caller's
    /// `ProjectionCache` did. The stream is append-only with strictly increasing seq, so
    /// `(count, firstSeq, lastSeq)` pins it; the root is the only other fold input.
    private struct MemoKey: Equatable {
        var count: Int
        var firstSeq: UInt64
        var lastSeq: UInt64
        var worktreeRoot: String?
    }
    private var memoKey: MemoKey?
    private var memoItems: [TranscriptItem] = []
    private var memoLockLines: [String: [NoteLock]] = [:]

    /// Hold-back from the stream edge: never seal into the newest few events. Decoders emit
    /// tightly-coupled events in one batch (a `toolResult` and its inferred `fileChange`; a
    /// whole-message's final chunks) that delivery may hand over one at a time — holding the edge
    /// back keeps a mid-batch read from sealing an entity whose trailing batch-mates are still in
    /// flight. Cheap insurance on top of the closure rules; violations would only cost a reset.
    private let edgeLag = 4

    /// Test hook: how far the watermark has advanced (the equivalence suite also asserts sealing
    /// actually happens, so a regression to "never seal" can't pass silently).
    var sealedEventCountForTesting: Int { sealedEventCount }

    // MARK: - Read

    /// The projected transcript for `events` — byte-identical to
    /// `TranscriptProjection.items(events, worktreeRoot: worktreeRoot)`, computed by sealing the
    /// stable prefix once and re-folding only the live tail.
    public func update(events: [AgentEvent], worktreeRoot: String?)
        -> (items: [TranscriptItem], lockLines: [String: [NoteLock]])
    {
        let key = MemoKey(count: events.count, firstSeq: events.first?.seq ?? 0,
                          lastSeq: events.last?.seq ?? 0, worktreeRoot: worktreeRoot)
        if memoKey == key { return (memoItems, memoLockLines) }

        if needsReset(events, worktreeRoot: worktreeRoot) { reset() }
        self.worktreeRoot = worktreeRoot
        hasWorktreeRoot = true
        streamFirstSeq = events.first?.seq

        var watermark = chooseWatermark(events)
        if watermark == nil {
            // A tail event referenced a sealed id (a closure premise was violated — late file
            // change, resumed message, post-result subagent child, a note tagged with a sealed
            // edit) or seq ordering regressed. Refold from scratch; with no sealed ids the
            // second pass can only trip on a seq regress, in which case nothing seals and the
            // whole stream is folded as one tail — the full-fold fallback.
            reset()
            self.worktreeRoot = worktreeRoot
            hasWorktreeRoot = true
            streamFirstSeq = events.first?.seq
            watermark = chooseWatermark(events)
        }
        seal(events, upTo: watermark ?? sealedEventCount)

        let result = render(events)
        memoKey = key
        memoItems = result.items
        memoLockLines = result.lockLines
        return result
    }

    // MARK: - Reset / identity

    private func needsReset(_ events: [AgentEvent], worktreeRoot: String?) -> Bool {
        if hasWorktreeRoot, worktreeRoot != self.worktreeRoot { return true }
        if events.count < sealedEventCount { return true }  // history shrank (revert/clear)
        if sealedEventCount > 0 {
            if events.first?.seq != streamFirstSeq { return true }
            if events[sealedEventCount - 1].seq != sealedLastSeq { return true }
        } else if streamFirstSeq != nil, events.first?.seq != streamFirstSeq {
            return true  // nothing sealed, but the identity guard belongs to the old stream
        }
        return false
    }

    private func reset() {
        sealedItems = []
        sealedLockLines = [:]
        sealedEventCount = 0
        sealedLastSeq = 0
        streamFirstSeq = nil
        worktreeRoot = nil
        hasWorktreeRoot = false
        sealedIDs = []
        sealedEdits = []
        memoKey = nil
        memoItems = []
        memoLockLines = [:]
    }

    // MARK: - Watermark selection

    /// The coalescing ids an event mentions: its `messageID` or `toolCallID`, plus the parent
    /// Task id for subagent-owned events. Two events sharing an id must land on the same side of
    /// the seam; the parent link chains a subagent's whole scope (and, transitively, deeper
    /// descendants) to its spawn. A note tagged with the edit it brackets chains to that edit's
    /// id, so a seal seam can't separate them — and a *late* tagged note referencing a sealed
    /// edit trips the self-healing reset instead of folding wrong.
    private static func refs(of event: AgentEvent) -> [String] {
        switch event.kind {
        case .userText(let c), .assistantText(let c), .thinking(let c):
            if let parent = c.parentToolCallID { return [c.messageID, parent] }
            return [c.messageID]
        case .toolCallStarted(let c), .toolCallCompleted(let c):
            if let parent = c.parentToolCallID { return [c.toolCallID, parent] }
            return [c.toolCallID]
        case .toolCallInputDelta(let d): return [d.toolCallID]
        case .toolResult(let r): return [r.toolCallID]
        case .fileChange(let f): return f.toolCallID.map { [$0] } ?? []
        case .note(let note): return note.toolCallID.map { [$0] } ?? []
        default: return []
        }
    }

    /// One id's life within the unsealed region.
    private struct IDSpan {
        var firstRef: Int
        var lastRef: Int
        /// Result arrived → the tool (or Task, with its children) is done.
        var resultSeen = false
        /// A later chunk with a different messageID in the same scope → this message is done
        /// (its authoritative non-partial text can only arrive before the next message starts).
        var closedByChunk = false
        /// For message/thinking ids: the owning subagent scope ("" = top level). The owner
        /// Task's result closes everything inside it.
        var chunkScope: String?
    }

    /// What an event *creates* in the folded **top-level** item list, for the run-split rule (3).
    /// Subagent-owned events create nothing at the top level (they render inside their Task
    /// card's `children`), so they get no creation at all.
    private enum Creation {
        /// A visible, never-dropped, non-tool row — a safe last-item for a seam.
        case separator
        /// A `.tool` row a future adjacent call could merge with.
        case tool
        /// A thinking row: a separator iff its final text is non-empty (an empty redacted block
        /// is dropped by `flatItems`, transparent to run coalescing, so it must be transparent
        /// to the seam rule too).
        case thinking(String)
        /// A row that draws nothing (debug rows: usage, rate limit, turn marker, raw, the
        /// thinking-tokens meter) or that may fold away (a lock note with paths). Dropping or
        /// holding it aside can fuse the runs around it, so it counts as nothing — the seam just
        /// waits for the next hard separator.
        case transparent
    }

    /// The furthest event index the stream can be sealed to right now, or nil when a region event
    /// references an already-sealed id or seq ordering regresses (→ caller resets).
    private func chooseWatermark(_ events: [AgentEvent]) -> Int? {
        let start = sealedEventCount
        let n = events.count - start

        // Seq must stay strictly increasing through the unsealed region — the memo key and the
        // watermark guard both lean on monotonicity. A regress means the stream was rewritten in
        // a way the cheap guards can't localize: full refold.
        var prevSeq: UInt64? = sealedEventCount > 0 ? sealedLastSeq : nil
        for r in 0..<n {
            let seq = events[start + r].seq
            if let prev = prevSeq, seq <= prev { return nil }
            prevSeq = seq
        }

        guard n > edgeLag else {
            // Too little unsealed to advance, but tail refs must still be validated against
            // sealed ids so a violation triggers the reset path.
            for r in 0..<n where Self.refs(of: events[start + r]).contains(where: sealedIDs.contains) {
                return nil
            }
            return start
        }

        // Pass 1 — the region's tool→parent map, so events can be classified top-level vs
        // subagent-owned exactly the way `partition`/`subagentOwner` classify them (a tool
        // result / file change / tagged note inherits its scope from the call it references).
        // Region-local is enough: any linkage crossing the seam names a sealed id and resets.
        var parentOf: [String: String] = [:]
        for r in 0..<n {
            switch events[start + r].kind {
            case .toolCallStarted(let c), .toolCallCompleted(let c):
                if let parent = c.parentToolCallID { parentOf[c.toolCallID] = parent }
            default:
                break
            }
        }

        var spans: [String: IDSpan] = [:]
        var creations: [Creation?] = Array(repeating: nil, count: n)
        var thinkingText: [String: String] = [:]
        var seenMessageItem = Set<String>()   // top-level assistant messageIDs with a row
        var seenThinkingItem = Set<String>()  // top-level thinking messageIDs with a row
        var seenToolItem = Set<String>()      // top-level toolCallIDs with a card
        var lastChunkInScope: [String: String] = [:]
        var lastBoundary = -1  // region index of the latest turnCompleted/runFinished
        // Thinking-tokens meter runs (rule 4): [first ping, last ping] per closed run, plus the
        // still-open run's first ping. A run stays open across thinking deltas and closes on any
        // other top-level event, mirroring `flatItems`' `openTokensIndex` reset — which sees only
        // top-level events, so subagent-owned ones must not close it here either.
        var pingIntervals: [(first: Int, last: Int)] = []
        var openPingFirst: Int?
        var openPingLast = -1

        for r in 0..<n {
            let event = events[start + r]
            for id in Self.refs(of: event) {
                if sealedIDs.contains(id) { return nil }
                if var span = spans[id] {
                    span.lastRef = r
                    spans[id] = span
                } else {
                    spans[id] = IDSpan(firstRef: r, lastRef: r)
                }
            }

            // A thinking-tokens ping extends (or opens) the live meter run and touches nothing
            // else — `flatItems` handles it before its main switch and `continue`s, so mirror
            // that exactly. The meter row itself is a debug row: transparent to the seam.
            if TranscriptProjection.parseThinkingTokens(event) != nil {
                if openPingFirst == nil { openPingFirst = r }
                openPingLast = r
                creations[r] = .transparent
                continue
            }

            // The subagent (if any) whose scope owns this event, mirroring `subagentOwner`.
            // `userText` is always top level (the full fold routes it there unconditionally).
            let owner: String? = {
                switch event.kind {
                case .toolCallStarted(let c), .toolCallCompleted(let c): return c.parentToolCallID
                case .toolResult(let result): return parentOf[result.toolCallID]
                case .fileChange(let change): return change.toolCallID.flatMap { parentOf[$0] }
                case .assistantText(let c), .thinking(let c): return c.parentToolCallID
                case .note(let note): return note.toolCallID.flatMap { parentOf[$0] }
                default: return nil
                }
            }()

            // Close the meter run on any *top-level* non-thinking event (a subagent-owned event
            // never reaches the top-level fold, so it can't close the meter there).
            if owner == nil, !isThinking(event) {
                if let first = openPingFirst {
                    pingIntervals.append((first, openPingLast))
                    openPingFirst = nil
                }
            }

            switch event.kind {
            case .userText(let c):
                trackChunk(c, in: &spans, lastChunkInScope: &lastChunkInScope)
                creations[r] = .separator  // one passthrough `.event` row per event, always top level
            case .assistantText(let c):
                trackChunk(c, in: &spans, lastChunkInScope: &lastChunkInScope)
                if owner == nil, seenMessageItem.insert(c.messageID).inserted {
                    creations[r] = .separator
                }
            case .thinking(let c):
                trackChunk(c, in: &spans, lastChunkInScope: &lastChunkInScope)
                if owner == nil {
                    let existing = thinkingText[c.messageID] ?? ""
                    thinkingText[c.messageID] = c.isPartial ? existing + c.text : c.text
                    if seenThinkingItem.insert(c.messageID).inserted {
                        creations[r] = .thinking(c.messageID)
                    }
                }
            case .toolCallStarted(let c), .toolCallCompleted(let c):
                if owner == nil, seenToolItem.insert(c.toolCallID).inserted { creations[r] = .tool }
            case .toolResult(let result):
                spans[result.toolCallID]?.resultSeen = true
                // A result whose call isn't in view renders as a standalone `.event` row; one
                // that folds into its card creates nothing.
                if owner == nil, !seenToolItem.contains(result.toolCallID) {
                    creations[r] = .separator
                }
            case .fileChange(let change):
                // Folded (dropped) when it belongs to a call in view; a standalone row otherwise.
                if owner == nil {
                    if let id = change.toolCallID, seenToolItem.contains(id) { break }
                    creations[r] = .separator
                }
            case .toolCallInputDelta:
                break  // creates nothing — the completion carries the assembled input
            case .runFinished:
                creations[r] = .separator
                lastBoundary = r
            case .turnCompleted:
                // A debug row (held aside from tool runs by `rendersNothing`, filtered by the
                // view when detail is off) — transparent to the seam, but it still closes the
                // ids of its turn, so keep it as a boundary.
                creations[r] = .transparent
                lastBoundary = r
            case .sessionStarted, .approvalRequested, .approvalResolved, .error:
                creations[r] = .separator
            case .usage, .rateLimit, .codexUsage:
                creations[r] = .transparent  // passthrough debug rows, held aside from runs
            case .note(let note):
                if owner == nil {
                    // A lock note with paths may fold onto an edit card (dropping it can fuse
                    // the runs around it) → transparent; every other note is a hard row.
                    if let lock = note.lock, !lock.paths.isEmpty { creations[r] = .transparent }
                    else { creations[r] = .separator }
                }
            case .raw:
                creations[r] = .transparent  // debug passthrough row (pings handled above)
            }
        }

        // Future-proofing (rule 2): an id wholly before the seam must be *closed* — provably done
        // taking new events. An open id caps the seam at its first reference (it stays whole in
        // the tail). An open thinking-tokens meter run caps the seam the same way (rule 4).
        var cap = n - edgeLag
        for (_, span) in spans where !isClosed(span, spans: spans, lastBoundary: lastBoundary) {
            cap = min(cap, span.firstRef)
        }
        if let first = openPingFirst { cap = min(cap, first) }

        // Interval isolation (rules 1 & 4): no seam inside any id's [firstRef, lastRef] span, nor
        // inside a closed meter run's [first, last] ping interval. maxLastAtFirst feeds a running
        // maximum; a seam at w is isolation-safe iff no interval starting before w reaches w.
        var maxLastAtFirst = [Int](repeating: -1, count: n)
        for span in spans.values {
            maxLastAtFirst[span.firstRef] = max(maxLastAtFirst[span.firstRef], span.lastRef)
        }
        for interval in pingIntervals {
            maxLastAtFirst[interval.first] = max(maxLastAtFirst[interval.first], interval.last)
        }

        // Run-split rule (3): replay top-level creations in item order; a seam is placeable after
        // event r only while the last solid (visible, surviving) item is a hard separator. The
        // replay resolves each thinking row against its *final* region text, which is exactly
        // what the sealed fold will contain (open ids were already excluded by `cap`).
        var separatorOK = [Bool](repeating: false, count: n)
        var lastSolidIsSeparator = true  // sealed prefix is empty or ends with a separator (invariant)
        for r in 0..<n {
            switch creations[r] {
            case .separator: lastSolidIsSeparator = true
            case .tool: lastSolidIsSeparator = false
            case .thinking(let id):
                let text = thinkingText[id] ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lastSolidIsSeparator = true
                }
            case .transparent, nil: break
            }
            separatorOK[r] = lastSolidIsSeparator
        }

        var runningMaxLast = -1
        var best = 0
        if cap >= 1 {
            for w in 1...cap {
                runningMaxLast = max(runningMaxLast, maxLastAtFirst[w - 1])
                if separatorOK[w - 1] && runningMaxLast < w { best = w }
            }
        }
        return start + best
    }

    private func isThinking(_ event: AgentEvent) -> Bool {
        if case .thinking = event.kind { return true }
        return false
    }

    /// Track a text/thinking chunk for message-closure: a new messageID in a scope closes the
    /// previous one (chunks of one message never resume after the next begins — decoder order).
    private func trackChunk(
        _ chunk: TextChunk, in spans: inout [String: IDSpan], lastChunkInScope: inout [String: String]
    ) {
        let scope = chunk.parentToolCallID ?? ""
        spans[chunk.messageID]?.chunkScope = scope
        if let previous = lastChunkInScope[scope], previous != chunk.messageID {
            spans[previous]?.closedByChunk = true
        }
        lastChunkInScope[scope] = chunk.messageID
    }

    private func isClosed(_ span: IDSpan, spans: [String: IDSpan], lastBoundary: Int) -> Bool {
        if span.lastRef < lastBoundary { return true }  // its turn completed; ids don't cross turns
        if span.resultSeen { return true }
        if span.closedByChunk { return true }
        if let scope = span.chunkScope, !scope.isEmpty, spans[scope]?.resultSeen == true {
            return true  // the owning subagent returned; its inner stream is done
        }
        return false
    }

    // MARK: - Sealing

    private func seal(_ events: [AgentEvent], upTo watermark: Int) {
        guard watermark > sealedEventCount else { return }
        let slice = events[sealedEventCount..<watermark]
        let segment = TranscriptProjection.buildSegment(
            slice, worktreeRoot: worktreeRoot, priorEdits: sealedEdits)
        sealedItems.append(contentsOf: segment.items)
        // Lock lines in this segment — including folds onto edits sealed earlier — are now
        // final: merge them in (append order per id matches the whole-stream note order).
        for (id, locks) in segment.lockLines {
            sealedLockLines[id, default: []].append(contentsOf: locks)
        }
        sealedEdits.append(contentsOf: segment.edits)
        for event in slice {
            for id in Self.refs(of: event) { sealedIDs.insert(id) }
        }
        sealedEventCount = watermark
        sealedLastSeq = events[watermark - 1].seq
    }

    // MARK: - Rendering

    private func render(_ events: [AgentEvent])
        -> (items: [TranscriptItem], lockLines: [String: [NoteLock]])
    {
        let tailSlice = events[sealedEventCount...]
        guard !tailSlice.isEmpty else { return (sealedItems, sealedLockLines) }
        let tail = TranscriptProjection.buildSegment(
            tailSlice, worktreeRoot: worktreeRoot, priorEdits: sealedEdits)
        guard !tail.lockLines.isEmpty else { return (sealedItems + tail.items, sealedLockLines) }
        // A live (unsealed) lock note folded — possibly onto a sealed edit: merge into a copy
        // per read (the note may still be re-evaluated until it seals, so the base stays clean).
        var lockLines = sealedLockLines
        for (id, locks) in tail.lockLines {
            lockLines[id, default: []].append(contentsOf: locks)
        }
        return (sealedItems + tail.items, lockLines)
    }
}
