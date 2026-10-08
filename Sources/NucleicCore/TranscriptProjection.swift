import Foundation

/// A coalesced, display-ready transcript row. Streaming deltas (assistant text,
/// thinking, and tool calls) are merged by message / tool id into a single
/// live-updating item, so they render as the model produces them rather than only
/// once the whole message is finalized.
///
/// Pure data (no SwiftUI), so it lives in Core: the view renders it, and the store
/// reuses the same coalescing to enumerate tool-call groups for AFM summarization —
/// one source of truth, so the group boundaries and signatures always agree.
public enum TranscriptItem: Identifiable, Sendable {
    /// A pass-through event rendered as-is (everything that isn't streamed prose).
    case event(AgentEvent)
    case assistant(id: String, text: String, partial: Bool)
    case thinking(id: String, text: String, partial: Bool)
    /// A single tool call. `children` is the subagent's own activity — the calls, thinking,
    /// and prose it produced — projected the same way and nested here, so the card can show
    /// its live Read/Bash/Edit stream. Empty for every ordinary (non-subagent) tool.
    case tool(id: String, call: ToolCall, result: ToolResult?, finished: Bool, children: [TranscriptItem])
    /// A run of ≥2 consecutive tool calls coalesced into one contiguous block. The
    /// `signature` content-addresses the calls (the AppStore's AFM-summary cache key);
    /// `id` is stable across streaming since runs only ever append.
    case toolGroup(id: String, signature: Int, calls: [ToolEntry])
    /// A live "thinking tokens" meter: Claude's `system/thinking_tokens` progress pings —
    /// each a cumulative token estimate (`totalTokens`) plus the per-ping change
    /// (`deltaTokens`) — coalesced into one row that updates as the model reasons, with the
    /// `elapsed` time since the run's first ping. Debug-level: shown only with "advanced
    /// detail" on (the pings arrive only then). `id` is stable across the run so it updates
    /// in place rather than re-appearing.
    case thinkingTokens(id: String, totalTokens: Int, deltaTokens: Int, elapsed: TimeInterval)

    public var id: String {
        switch self {
        case .event(let e): return "seq-\(e.seq)"
        case .assistant(let id, _, _): return "assist-\(id)"
        case .thinking(let id, _, _): return "think-\(id)"
        case .tool(let id, _, _, _, _): return "tool-\(id)"
        case .toolGroup(let id, _, _): return id
        case .thinkingTokens(let id, _, _, _): return id
        }
    }

    /// Advanced-detail rows: model thought traces, rate-limit notices, token-usage
    /// tallies, turn markers, and unrecognized raw passthrough events. Hidden by
    /// default to keep the transcript focused on the conversation; shown when
    /// "advanced detail" is enabled. Prose, tool calls, results, file changes,
    /// approvals, and errors are never treated as debug.
    public var isDebug: Bool {
        switch self {
        // Thought traces and their token meter are surfaced only with advanced detail.
        case .thinking, .thinkingTokens: return true
        case .event(let event):
            switch event.kind {
            case .usage, .rateLimit, .codexUsage, .turnCompleted, .raw: return true
            default: return false
            }
        default: return false
        }
    }

    /// A file-lock lifecycle note (waiting/acquired/released). Hidden when the "Show lock
    /// events" setting is off, so the contention trail can be muted without losing other notes.
    public var isLockEvent: Bool {
        guard case .event(let event) = self, case .note(let note) = event.kind else { return false }
        return note.lockEvent
    }

    /// A `.thinking` block whose text is empty/whitespace: Claude streams a finalized empty
    /// thinking item whenever the reasoning itself is redacted. Unlike a debug row — which
    /// draws nothing only while "advanced detail" is off, and is *filtered out* of the item
    /// list then — this one can never draw anything under any setting, so `flatItems` drops
    /// it outright rather than carrying a phantom row into the transcript.
    ///
    /// It has to be dropped, not merely rendered as an empty view: the transcript is a
    /// `VStack(spacing: 6)` over `TranscriptRow`s, and a row whose body resolves to nothing
    /// is still a *child* of that stack — SwiftUI can't elide an opaque `View` struct the way
    /// it elides a literal `EmptyView`, so it still claims its 6pt inter-row gap. A long tool
    /// run interleaved with redacted thinking (one empty block per call) held them all aside
    /// and re-emitted them after the group, stacking one gap each into a large band of blank
    /// space between the card and the next row.
    var isEmptyThinking: Bool {
        guard case .thinking(_, let text, _) = self else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A clean turn end that only paused for an armed background watch (`nucleic_monitor`) — the
    /// agent ended its turn to be re-invoked when the watch fires, not because the work was done.
    ///
    /// It draws no row. "Run completed" is a lie here: nothing completed, and a checkered flag every
    /// time a watch is armed turns one ongoing task into a scrollback full of false endings. The
    /// state it *does* represent is live rather than historical — the chat is monitoring *now* — so
    /// it belongs in the composer's glass (the "Monitoring…" card), where it can retire the moment
    /// the watch does, instead of as a permanent line in the record.
    ///
    /// Only a *clean* end is dropped. An errored or interrupted turn keeps its row: what happened to
    /// that turn is the news, and an armed watch doesn't make it less so.
    var isBackgroundWaitEnd: Bool {
        guard case .event(let event) = self, case .runFinished(let finished) = event.kind,
              finished.waitingOnBackground
        else { return false }
        return finished.outcome == .completed || finished.outcome == .maxTurns
    }

    /// Items that draw no visible row in the default conversation: advanced-detail events, an empty
    /// `.thinking` block, and a turn end that only paused for a background watch.
    /// These must not break a run of tool calls when coalescing: an invisible row
    /// sitting between two calls would otherwise split them into two cards with a gap.
    var rendersNothing: Bool { isDebug || isEmptyThinking || isBackgroundWaitEnd }
}

/// One tool call within a coalesced group (or a subagent's child list): the call, its result,
/// whether it has finished, and — for a subagent spawn — the nested activity it produced.
public typealias ToolEntry = (call: ToolCall, result: ToolResult?, finished: Bool, children: [TranscriptItem])

// Manual conformance: `ToolEntry` is a tuple, and `[ToolEntry]` blocks synthesis (tuples
// don't conform to Equatable). Equality lets the transcript view compare a row's item
// across re-renders and skip the (closure-carrying, so otherwise never-equal) row body —
// on a long chat, that's every settled row skipped on every streaming update.
extension TranscriptItem: Equatable {
    public static func == (lhs: TranscriptItem, rhs: TranscriptItem) -> Bool {
        switch (lhs, rhs) {
        case (.event(let a), .event(let b)):
            return a == b
        case (.assistant(let idA, let textA, let partialA), .assistant(let idB, let textB, let partialB)),
             (.thinking(let idA, let textA, let partialA), .thinking(let idB, let textB, let partialB)):
            return idA == idB && partialA == partialB && textA == textB
        case (.tool(let idA, let callA, let resultA, let finishedA, let childrenA),
              .tool(let idB, let callB, let resultB, let finishedB, let childrenB)):
            return idA == idB && finishedA == finishedB && callA == callB
                && resultA == resultB && childrenA == childrenB
        case (.toolGroup(let idA, let sigA, let callsA), .toolGroup(let idB, let sigB, let callsB)):
            return idA == idB && sigA == sigB && Self.entriesEqual(callsA, callsB)
        case (.thinkingTokens(let idA, let totalA, let deltaA, let elapsedA),
              .thinkingTokens(let idB, let totalB, let deltaB, let elapsedB)):
            return idA == idB && totalA == totalB && deltaA == deltaB && elapsedA == elapsedB
        default:
            return false
        }
    }

    private static func entriesEqual(_ a: [ToolEntry], _ b: [ToolEntry]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            guard x.call == y.call, x.result == y.result, x.finished == y.finished,
                  x.children == y.children else { return false }
        }
        return true
    }
}

extension TranscriptItem {
    /// SwiftUI-facing comparison that deliberately excludes recursive tool payloads and child
    /// arrays. Views pair this with the off-main card presentation revision, which is derived from
    /// the canonical input/result event sequences. `Equatable` above stays lossless for projection
    /// correctness tests and canonical consumers.
    public func hasSameViewIdentityAndText(as other: TranscriptItem) -> Bool {
        switch (self, other) {
        case (.event(let a), .event(let b)):
            // Canonical sequence identifies an immutable event within a revert epoch — except an
            // activity note, whose row the projection rewrites to past tense in place, so a note's
            // content is part of its identity too.
            guard a.seq == b.seq else { return false }
            if case .note(let noteA) = a.kind, case .note(let noteB) = b.kind { return noteA == noteB }
            return true
        case (.assistant(let idA, let textA, let partialA),
              .assistant(let idB, let textB, let partialB)),
             (.thinking(let idA, let textA, let partialA),
              .thinking(let idB, let textB, let partialB)):
            return idA == idB && partialA == partialB && textA == textB
        case (.tool(let idA, _, _, _, _), .tool(let idB, _, _, _, _)):
            return idA == idB
        case (.toolGroup(let idA, let signatureA, _),
              .toolGroup(let idB, let signatureB, _)):
            return idA == idB && signatureA == signatureB
        case (.thinkingTokens(let idA, let totalA, let deltaA, let elapsedA),
              .thinkingTokens(let idB, let totalB, let deltaB, let elapsedB)):
            return idA == idB && totalA == totalB && deltaA == deltaB && elapsedA == elapsedB
        default:
            return false
        }
    }
}

/// Collapses the raw canonical event stream into live, display-ready items: partial
/// assistant/thinking deltas accumulate into one growing row (replaced by the
/// finalized text when it arrives), and a tool call shows the moment it starts
/// (`toolCallStarted`), with its full input filled in on completion.
public enum TranscriptProjection {
    /// How deep subagent nesting is followed before deeper descendants are left unattached —
    /// a safety bound on the recursion (a subagent spawning a subagent spawning a subagent …),
    /// far past any real fan-out depth. Internal: `IncrementalTranscriptProjection`'s per-scope
    /// sealers must stop attaching (and snapshotting) descendants at exactly this depth.
    static let maxSubagentDepth = 4

    /// Display items for the main conversation, with each subagent spawn carrying its own
    /// inner activity as nested `children`.
    ///
    /// Work that happens *inside* a spawned subagent arrives in this same event stream tagged
    /// with the parent `Task`'s id (Claude's `parent_tool_use_id`, Grok's `parent_id`) — tool
    /// calls, their results, inferred file changes, and the subagent's own prose/thinking. We
    /// partition events by which subagent (if any) owns them, project the main agent's own
    /// events at the top level, and recursively project each subagent's events into the
    /// `children` of its spawn. So a subagent's Read/Bash/Edit/thinking nests under its card
    /// instead of leaking into the main transcript (and interleaving there, which would break
    /// the run of all-subagent calls that the orchestration card is built from).
    public static func items(_ events: [AgentEvent]) -> [TranscriptItem] {
        let (topLevel, byParent) = partition(events)
        return project(topLevel, byParent: byParent, depth: 0)
    }

    /// Display projection: like `items(_:)` but additionally **folds lock-lifecycle notes onto the
    /// edit's tool card they bracket** (LOCKING §4). Each lock note (`NoteEvent.lock`) is matched to
    /// the nearest *preceding* top-level edit tool call whose edited paths overlap the note's paths,
    /// and returned in `lockLines` keyed by that call's id — so the view renders the lock as part of
    /// the card rather than as a free-floating row that, because the card anchors at the tool-use
    /// *start* (before the permission-gate acquire), always sorts after the call. A note matching no
    /// card (a lock reconstructed at launch, a release whose edit isn't in view) stays a standalone
    /// row in `items`, exactly as before. `worktreeRoot` lets a tool call's absolute `file_path` be
    /// made repo-relative to compare against the note's repo-relative paths.
    ///
    /// One-shot form: folds the whole stream in one pass. The live transcript can instead use
    /// `IncrementalTranscriptProjection`, which folds the stream as seam-delimited segments via
    /// `buildSegment` — this wrapper is the `priorEdits: []` whole-stream case of that.
    public static func items(_ events: [AgentEvent], worktreeRoot: String?)
        -> (items: [TranscriptItem], lockLines: [String: [NoteLock]])
    {
        let fold = buildSegment(events[...], worktreeRoot: worktreeRoot, priorEdits: [])
        return (fold.items, fold.lockLines)
    }

    /// Removes every advanced-detail row from a display projection, including thought traces
    /// nested inside subagent cards. The canonical projection remains intact so enabling the
    /// toggle can reveal the exact same content without re-decoding the transcript.
    public static func hidingAdvancedDetail(in items: [TranscriptItem]) -> [TranscriptItem] {
        items.compactMap { item in
            guard !item.isDebug else { return nil }
            switch item {
            case .tool(let id, let call, let result, let finished, let children):
                return .tool(
                    id: id, call: call, result: result, finished: finished,
                    children: hidingAdvancedDetail(in: children))
            case .toolGroup(let id, let signature, let calls):
                let filtered: [ToolEntry] = calls.map { entry in
                    (
                        call: entry.call,
                        result: entry.result,
                        finished: entry.finished,
                        children: hidingAdvancedDetail(in: entry.children)
                    )
                }
                return .toolGroup(id: id, signature: signature, calls: filtered)
            default:
                return item
            }
        }
    }

    /// An edit-class tool call folded in an *earlier* segment, carried forward so a later
    /// segment's lock notes can still fold onto it across the seam (a lock's `released` note
    /// lands when the file *lands* in the parent — potentially many turns after the edit).
    struct PriorEdit: Equatable {
        let toolCallID: String
        /// Repo-relative, normalized paths this call writes (`editedPaths` ∘ `normalizeForLock`).
        /// An empty list is the sentinel for an Orchestra `nucleic_supervise` card: unmatched
        /// supervisor-held worker locks fold there instead of becoming standalone transcript rows.
        let paths: [String]
    }

    /// The folded output of one contiguous slice of the stream.
    struct SegmentFold {
        var items: [TranscriptItem]
        /// Lock lines folded in this segment, keyed by the edit's tool-call id — including hits
        /// whose backward path-match crossed the seam onto a `priorEdits` entry. Because the
        /// macOS projection carries lock lines *beside* the items (rather than inside them), the
        /// caller just merges this map into its accumulated one, in segment order — that's what
        /// keeps `fold(prefix) ++ fold(tail)` byte-identical to `fold(whole)` even for a lock
        /// note released turns after its edit.
        var lockLines: [String: [NoteLock]]
        /// This segment's own edit-class calls (in item order), for the caller's registry.
        var edits: [PriorEdit]
    }

    /// Fold one contiguous slice of the stream. The slice must be seam-delimited — no coalescing
    /// key, subagent scope, open tool run, or open thinking-tokens meter straddling either end —
    /// which is exactly what `IncrementalTranscriptProjection` guarantees before calling. The
    /// `priorEdits: []` whole-stream case is `items(_:worktreeRoot:)`.
    static func buildSegment(
        _ slice: ArraySlice<AgentEvent>, worktreeRoot: String?, priorEdits: [PriorEdit]
    ) -> SegmentFold {
        let events = Array(slice)
        let (topLevel, byParent) = partition(events)
        let flat = dropNarratedToolCards(flatItems(topLevel))
        let (folded, lockLines) = foldLockNotes(flat, worktreeRoot: worktreeRoot, priorEdits: priorEdits)
        let items = coalesceToolRuns(folded).map { attachSubagentChildren($0, byParent: byParent, depth: 0) }
        let edits = flat.compactMap { item -> PriorEdit? in
            guard case .tool(_, let call, _, _, _) = item else { return nil }
            if isOrchestraSupervise(call) {
                return PriorEdit(toolCallID: call.toolCallID, paths: [])
            }
            let paths = RiskClassifier.editedPaths(toolName: call.name, input: call.input)
                .map { normalizeForLock($0, worktreeRoot: worktreeRoot) }
                .filter { !$0.isEmpty }
            return paths.isEmpty ? nil : PriorEdit(toolCallID: call.toolCallID, paths: paths)
        }
        return SegmentFold(items: items, lockLines: lockLines, edits: edits)
    }

    /// Split a scope's events into the main agent's own (`topLevel`) and each subagent's, keyed by
    /// the spawning `Task`'s id — the partition both `items` overloads build on.
    private static func partition(_ events: [AgentEvent])
        -> (topLevel: [AgentEvent], byParent: [String: [AgentEvent]])
    {
        let parentOf = toolParentMap(events)
        var topLevel: [AgentEvent] = []
        var byParent: [String: [AgentEvent]] = [:]
        for event in events {
            // Builds before mesh deliveries became silent persisted them as synthetic userText.
            // Hide those legacy rows at the display boundary too, so opening an existing session
            // cannot resurrect backend coordination as a user-authored bubble.
            if isLegacyMeshCoordinationInput(event) { continue }
            if let owner = subagentOwner(of: event, parentOf: parentOf) {
                byParent[owner, default: []].append(event)
            } else {
                topLevel.append(event)
            }
        }
        return (topLevel, byParent)
    }

    private static func isLegacyMeshCoordinationInput(_ event: AgentEvent) -> Bool {
        guard case .userText(let chunk) = event.kind,
              let lineBreak = chunk.text.firstIndex(of: "\n") else { return false }
        let header = chunk.text[..<lineBreak]
        return header.hasPrefix("[Mesh message from ") && header.hasSuffix("]")
    }

    /// Match each lock-lifecycle note in `flat` to the nearest preceding tool item whose edited
    /// paths overlap, returning the list with matched notes removed and a `toolCallID → [NoteLock]`
    /// map of what was folded (in transcript order). Overlap is directory-aware
    /// (`ConflictDetector.pathsOverlap`); a tool call's `file_path` is stripped of `worktreeRoot`
    /// and normalized so it compares against the note's repo-relative paths. A note overlapping no
    /// preceding tool item is left untouched in the list (it renders standalone).
    ///
    /// The backward scan continues past the front of `flat` into `priorEdits` — the edits of
    /// already-folded earlier segments, oldest first — so a note whose edit was sealed in a prior
    /// segment (a lock released turns later) still folds under the same tool-call id a
    /// whole-stream fold would put it under. Whole-stream callers pass the default `[]`, which
    /// leaves the behavior exactly as before.
    ///
    /// **Cards that anchor after their lock.** Backward-only matching assumes the edit's card is
    /// already in view when its lock note lands — true for Claude and Grok, whose card anchors at
    /// the tool-use *start*, before the permission gate acquires. A Codex write has no such start:
    /// its card is synthesized from the `fileChange` the patch emits *after* it applies, while the
    /// `PreToolUse` edit gate (LOCKING §4.6) takes the lock before it — so `waiting`/`acquired`
    /// always precede the card and a backward scan finds nothing. A path that misses backward
    /// therefore also scans *forward*, and only onto file-change cards (``isFileChangeCard``) —
    /// the ones that anchor late by construction — stopping at the first row that is neither such
    /// a card, another foldable lock note, nor an invisible row. A Claude note that precedes its
    /// card (a lock reconstructed at launch) keeps its existing standalone rendering.
    static func foldLockNotes(
        _ flat: [TranscriptItem], worktreeRoot: String?, priorEdits: [PriorEdit] = []
    ) -> (items: [TranscriptItem], lockLines: [String: [NoteLock]]) {
        // Each tool item's repo-relative edited paths (only edit-class tools have any), by index.
        var editsByIndex: [Int: (id: String, paths: [String])] = [:]
        var superviseByIndex: [Int: String] = [:]
        for (i, item) in flat.enumerated() {
            guard case .tool(_, let call, _, _, _) = item else { continue }
            if isOrchestraSupervise(call) { superviseByIndex[i] = call.toolCallID }
            let paths = RiskClassifier.editedPaths(toolName: call.name, input: call.input)
                .map { normalizeForLock($0, worktreeRoot: worktreeRoot) }
                .filter { !$0.isEmpty }
            if !paths.isEmpty { editsByIndex[i] = (call.toolCallID, paths) }
        }
        guard !editsByIndex.isEmpty || !superviseByIndex.isEmpty || !priorEdits.isEmpty
        else { return (flat, [:]) }

        var lockLines: [String: [NoteLock]] = [:]
        var folded = Set<Int>()
        for (i, item) in flat.enumerated() {
            guard case .event(let event) = item, case .note(let note) = event.kind,
                  let lock = note.lock, !lock.paths.isEmpty else { continue }
            // Route each path to the nearest preceding edit card that touches it, so a multi-file
            // note brackets each file's own card. Fold only when *every* path lands on a card; a
            // partial match (e.g. a path from a launch-reconstructed lock with no edit in view)
            // stays a single standalone row rather than splitting across cards and the trail.
            var perCard: [(id: String, paths: [String])] = []
            var indexByID: [String: Int] = [:]
            var matchedAll = true
            for path in lock.paths {
                var hitID: String?
                for j in stride(from: i - 1, through: 0, by: -1) {
                    guard let edit = editsByIndex[j] else { continue }
                    if edit.paths.contains(where: { ConflictDetector.pathsOverlap($0, path) }) {
                        hitID = edit.id; break
                    }
                }
                if hitID == nil {
                    // Nothing in this segment — keep scanning backward across the seam, newest
                    // prior edit first, exactly where a whole-stream scan would look next.
                    for prior in priorEdits.reversed()
                    where prior.paths.contains(where: { ConflictDetector.pathsOverlap($0, path) }) {
                        hitID = prior.toolCallID
                        break
                    }
                }
                if hitID == nil {
                    // Still nothing behind: the edit may be one whose card anchors *after* its
                    // lock (a Codex write — see the doc comment). Scan forward across this note's
                    // sibling lock notes and any invisible row, and stop at the first row that
                    // isn't a file-change card, so the match stays inside the adjacent run of
                    // writes the lock was taken for.
                    forward: for j in (i + 1)..<flat.count {
                        if flat[j].rendersNothing || isFoldableLockNote(flat[j]) { continue }
                        guard let edit = editsByIndex[j], isFileChangeCard(edit.id) else {
                            break forward
                        }
                        if edit.paths.contains(where: { ConflictDetector.pathsOverlap($0, path) }) {
                            hitID = edit.id
                            break forward
                        }
                    }
                }
                if hitID == nil {
                    // Orchestra workers write in the supervisor's checkout and the supervisor is
                    // the lock holder. Their edit cards live in separate worker transcripts, so a
                    // lock note in the supervisor chat has no path-matching edit here. Keep that
                    // lifecycle inside the conversation's `Supervising workers` card: prefer the
                    // supervise call already in flight, then a following call in the same live
                    // tail, then the latest one sealed in an earlier segment.
                    for j in stride(from: i - 1, through: 0, by: -1) {
                        if let supervise = superviseByIndex[j] { hitID = supervise; break }
                    }
                    if hitID == nil {
                        for j in (i + 1)..<flat.count {
                            if let supervise = superviseByIndex[j] { hitID = supervise; break }
                        }
                    }
                    if hitID == nil {
                        hitID = priorEdits.reversed().first(where: { $0.paths.isEmpty })?.toolCallID
                    }
                }
                guard let hitID else { matchedAll = false; break }
                if let k = indexByID[hitID] { perCard[k].paths.append(path) }
                else { indexByID[hitID] = perCard.count; perCard.append((hitID, [path])) }
            }
            guard matchedAll, !perCard.isEmpty else { continue }
            for card in perCard {
                lockLines[card.id, default: []].append(NoteLock(state: lock.state, paths: card.paths))
            }
            folded.insert(i)
        }
        guard !folded.isEmpty else { return (flat, lockLines) }
        let remaining = flat.enumerated().filter { !folded.contains($0.offset) }.map(\.element)
        return (remaining, lockLines)
    }

    /// Whether `item` is a lock-lifecycle note that ``foldLockNotes`` itself considers — the rows a
    /// forward scan steps over, since the notes bracketing one edit (waiting, then acquired) arrive
    /// back to back and must all reach the same card.
    static func isFoldableLockNote(_ item: TranscriptItem) -> Bool {
        guard case .event(let event) = item, case .note(let note) = event.kind else { return false }
        return !(note.lock?.paths.isEmpty ?? true)
    }

    /// The supervisor's blocking drain tool. Transcripts can contain the qualified MCP wire name
    /// or the bare name (tests/replayed legacy events), so accept both.
    private static func isOrchestraSupervise(_ call: ToolCall) -> Bool {
        call.name == MCPApprovalServer.qualifiedOrchestraSuperviseToolName
            || call.name == MCPApprovalServer.orchestraSuperviseToolName
    }

    /// Make a raw tool-call path comparable to a lock note's repo-relative path: strip the worktree
    /// root prefix (as the arbiter does before locking) and normalize. A path that isn't under the
    /// root is left as-is — it simply won't overlap, so its note stays standalone.
    private static func normalizeForLock(_ path: String, worktreeRoot: String?) -> String {
        var p = path
        if let root = worktreeRoot, !root.isEmpty, p.hasPrefix(root) {
            p = String(p.dropFirst(root.count))
        }
        return ConflictDetector.normalize(p)
    }

    /// The tools whose calls the backend also narrates as a pretty inline note (a
    /// `NoteEvent.narratesTool` line — e.g. `mac_vm_control` → "Shutting down the macOS VM…", or
    /// `linux_container` → "Creating the Linux container…"). Their generic tool card just repeats the
    /// call, so `dropNarratedToolCards` removes it in favor of the friendly line. The `linux_container`
    /// tool carries multiple ops under one name, but only its lifecycle ops (create/stop/remove) emit a
    /// narration note — an `exec` card, which shows the command and its output, has no note and so is
    /// never dropped. Names are fully qualified, matching the `ToolCall.name` the MCP tools carry.
    private static let narratedToolNames: Set<String> = [
        MCPApprovalServer.qualifiedMacVMControlToolName,
        MCPApprovalServer.qualifiedLinuxVMControlToolName,
        MCPApprovalServer.qualifiedLinuxContainerToolName,
    ]

    /// Drop the generic tool card for a VM-control call the backend also narrated as a pretty inline
    /// note, so the transcript shows the friendly line ("Shutting down the macOS VM…") instead of a
    /// redundant `mcp__nucleic__mac_vm_control` card. Each narration note (`NoteEvent.narratesTool`)
    /// is matched to the nearest *preceding* narrated-tool card — the op that emitted it, since the
    /// note is dropped mid-handler right after the call's card anchors — skipping rows that draw
    /// nothing; that card is removed and the note keeps rendering as the standalone row it already
    /// is. A narration note with no matching card in view (a replayed transcript missing the call, or
    /// the nearest card being some other tool) is left untouched — the line still shows, exactly as
    /// before, and no unrelated card is ever removed. Runs on the flat items, before coalescing, so a
    /// dropped card can't first be folded into a `.toolGroup`.
    static func dropNarratedToolCards(_ flat: [TranscriptItem]) -> [TranscriptItem] {
        var drop = Set<Int>()
        for (i, item) in flat.enumerated() {
            guard case .event(let event) = item, case .note(let note) = event.kind,
                  note.narratesTool else { continue }
            for j in stride(from: i - 1, through: 0, by: -1) {
                if flat[j].rendersNothing { continue }
                if case .tool(_, let call, _, _, _) = flat[j],
                   narratedToolNames.contains(call.name), !drop.contains(j) {
                    drop.insert(j)
                }
                break  // only the nearest rendered row can be this note's card
            }
        }
        guard !drop.isEmpty else { return flat }
        return flat.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }

    /// Projects one scope's events into items, then nests each subagent spawn's own activity
    /// (drawn from `byParent`) as its `children`, recursing for subagents-within-subagents.
    private static func project(
        _ events: [AgentEvent], byParent: [String: [AgentEvent]], depth: Int
    ) -> [TranscriptItem] {
        let items = coalesceToolRuns(dropNarratedToolCards(flatItems(events)))
        guard depth < maxSubagentDepth else { return items }
        return items.map { attachSubagentChildren($0, byParent: byParent, depth: depth) }
    }

    /// For a subagent spawn (`Task`/`Agent`) — lone or inside a fan-out group — projects the
    /// events it owns into its `children`. Leaves every ordinary tool untouched.
    private static func attachSubagentChildren(
        _ item: TranscriptItem, byParent: [String: [AgentEvent]], depth: Int
    ) -> TranscriptItem {
        switch item {
        case .tool(let id, let call, let result, let finished, _):
            guard isSubagentSpawn(call) else { return item }
            let children = project(byParent[call.toolCallID] ?? [], byParent: byParent, depth: depth + 1)
            return .tool(id: id, call: call, result: result, finished: finished, children: children)
        case .toolGroup(let id, let signature, let calls):
            let nested = calls.map { entry -> ToolEntry in
                guard isSubagentSpawn(entry.call) else { return entry }
                let children = project(
                    byParent[entry.call.toolCallID] ?? [], byParent: byParent, depth: depth + 1)
                return (entry.call, entry.result, entry.finished, children)
            }
            return .toolGroup(id: id, signature: signature, calls: nested)
        default:
            return item
        }
    }

    /// Prefix of the tool-call id given to the synthetic card a standalone `fileChange` projects
    /// to (see ``fileChangeCall(_:seq:)``). Namespaced so `isFileChangeCard` can recognize such a
    /// card downstream — a backend's own tool-call id never looks like this.
    static let fileChangeCardIDPrefix = "file-change-"

    /// Whether `id` belongs to a card synthesized from a standalone `fileChange` rather than to a
    /// real tool lifecycle. The distinction matters exactly once — in ``foldLockNotes``, where such
    /// a card anchors *after* the lock it took rather than before it.
    static func isFileChangeCard(_ id: String) -> Bool { id.hasPrefix(fileChangeCardIDPrefix) }

    /// The synthetic tool call a standalone `fileChange` renders as: an `Edit` on the changed path.
    /// Codex has no Claude-style Edit/Write lifecycle for its native writes, so normalizing them to
    /// the same call shape is what lets one set of card, grouping, lock-folding, and summary rules
    /// serve both backends; the canonical event keeps the precise mutation kind (add/delete/rename).
    ///
    /// Keyed by the event's canonical sequence rather than by `FileChange.toolCallID`: one Codex
    /// patch reports every path it writes as a separate `fileChange` sharing ONE item id, so keying
    /// on that id would collapse a multi-file patch into a single card and hand the transcript
    /// duplicate row identities.
    public static func fileChangeCall(_ change: FileChange, seq: UInt64) -> ToolCall {
        ToolCall(
            toolCallID: "\(fileChangeCardIDPrefix)\(seq)", name: "Edit",
            input: .object(["file_path": .string(change.path)]))
    }

    /// Whether `call` spawns a subagent — Claude Code's `Task` tool (and its `Agent` alias).
    /// These carry their inner work as nested `children` and get the dedicated subagent /
    /// orchestration cards instead of a generic tool row.
    public static func isSubagentSpawn(_ call: ToolCall) -> Bool {
        call.name == "Task" || call.name == "Agent"
    }

    /// Whether `call` renders as delegation — a `Task`/`Agent` subagent spawn *or* Nucleic's own
    /// `nucleic_worker` spawn. This is the run-boundary predicate `coalesceToolRuns` uses so a
    /// delegation card never coalesces into a mixed group, and it mirrors the view's fan-out gate
    /// (`TranscriptRow.isSubagentCall`) exactly — worker spawns included — so the two never
    /// disagree on what counts as orchestration.
    static func groupsAsSubagent(_ call: ToolCall) -> Bool {
        isSubagentSpawn(call) || MCPApprovalServer.isQualifiedOrchestraWorkerTool(call.name)
    }

    /// Worker/supervisor channel calls have structured transcript cards (question, answer, and a
    /// worker-session link). Keep each one as its own row: a generic coalesced tool block would
    /// otherwise hide that conversation under its disclosure affordance.
    static func requiresStandaloneCard(_ call: ToolCall) -> Bool {
        switch SandboxToolDisplay.bareName(call.name) {
        case MCPApprovalServer.orchestraAskSupervisorToolName,
             MCPApprovalServer.orchestraReplyToWorkerToolName,
             MCPApprovalServer.orchestraSuperviseToolName:
            true
        default:
            false
        }
    }

    /// Maps each tool-call id to its parent subagent's id, built from the call start/complete
    /// events. A tool *result* or *file change* names only a tool id, so it inherits its
    /// subagent scope from the call it belongs to via this map.
    private static func toolParentMap(_ events: [AgentEvent]) -> [String: String] {
        var map: [String: String] = [:]
        for event in events {
            switch event.kind {
            case .toolCallStarted(let call), .toolCallCompleted(let call):
                if let parent = call.parentToolCallID { map[call.toolCallID] = parent }
            default:
                break
            }
        }
        return map
    }

    /// The id of the subagent whose scope this event belongs to, or nil for the main agent's
    /// own turn. Tool calls and the subagent's prose/thinking carry the parent link directly;
    /// a tool result or file change inherits it from the call it references.
    static func subagentOwner(of event: AgentEvent, parentOf: [String: String]) -> String? {
        switch event.kind {
        case .toolCallStarted(let call), .toolCallCompleted(let call):
            return call.parentToolCallID
        case .toolResult(let result):
            return parentOf[result.toolCallID]
        case .fileChange(let change):
            return change.toolCallID.flatMap { parentOf[$0] }
        case .assistantText(let chunk), .thinking(let chunk):
            return chunk.parentToolCallID
        case .note(let note):
            // A lock/nvrsion note tagged with the edit it brackets inherits that edit's subagent
            // scope — the same way a `.toolResult`/`.fileChange` inherits it — so a subagent's
            // lock-acquire or nvrsion-land note nests in its card instead of leaking to the main
            // transcript. An untagged note (a turn-end release, a user git note) has no owner.
            return note.toolCallID.flatMap { parentOf[$0] }
        default:
            return nil
        }
    }

    /// The main agent's own events — everything not owned by a subagent — for the store's
    /// summary cache, which only summarizes the top-level conversation (a subagent's inner
    /// calls render in its card as literal lines, not AFM-rephrased ones).
    private static func topLevelEvents(_ events: [AgentEvent]) -> [AgentEvent] {
        let parentOf = toolParentMap(events)
        return events.filter { subagentOwner(of: $0, parentOf: parentOf) == nil }
    }

    /// Coalesces maximal runs of adjacent `.tool` items (length ≥2) into `.toolGroup`.
    ///
    /// Items that draw nothing (hidden debug events, empty `.thinking` blocks — see
    /// `rendersNothing`) never break a run: an invisible row landing between two tool
    /// calls must not split them into two cards with a gap where it used to be. Such
    /// items are held aside and re-emitted right after the group, so they still render
    /// in place when shown (e.g. "advanced detail" on) while the calls stay one block.
    ///
    /// A subagent call only groups with *other* subagent calls: a run of them is a
    /// multi-agent fan-out (the gold orchestration card), which the view gates on
    /// `calls.allSatisfy(isSubagentCall)`. So a subagent-ness switch breaks the run — a
    /// wave of `Task`s followed by the agent's own `Bash` calls yields a fan-out card
    /// *and* a tool block, not one generic group titled by the first `Task` (which would
    /// silently swallow the fan-out into a plain tool card). `groupsAsSubagent` mirrors the
    /// view's gate exactly (worker spawns included), so no mixed group can ever reach it.
    public static func coalesceToolRuns(_ flat: [TranscriptItem]) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var run: [ToolEntry] = []
        var held: [TranscriptItem] = []  // non-rendering rows seen mid-run, held so they don't split it
        func flush() {
            if run.count == 1 {
                let only = run[0]
                out.append(.tool(id: only.call.toolCallID, call: only.call,
                                 result: only.result, finished: only.finished, children: only.children))
            } else if run.count >= 2 {
                let calls = run.map(\.call)
                let firstID = run[0].call.toolCallID
                out.append(.toolGroup(id: "toolgroup-\(firstID)",
                                      signature: toolGroupSignature(calls), calls: run))
            }
            run.removeAll(keepingCapacity: true)
            out.append(contentsOf: held)
            held.removeAll(keepingCapacity: true)
        }
        for item in flat {
            if case .tool(_, let call, let result, let finished, let children) = item {
                // These calls render their result as a conversation card, not generic tool
                // output; never bury one in a neighbouring tool block.
                if requiresStandaloneCard(call) {
                    flush()
                    out.append(.tool(
                        id: call.toolCallID, call: call, result: result,
                        finished: finished, children: children))
                    continue
                }
                // A subagent call and an ordinary tool call never share a run (see above):
                // switching kind flushes the run in progress so each side forms its own card.
                if let first = run.first, groupsAsSubagent(first.call) != groupsAsSubagent(call) {
                    flush()
                }
                run.append((call, result, finished, children))
            } else if item.rendersNothing, !run.isEmpty {
                held.append(item)  // inside a run: hold so it doesn't break the group
            } else {
                flush()
                out.append(item)
            }
        }
        flush()
        return out
    }

    /// A stable content hash of a run's tool calls (name + input per call), used as the
    /// AFM-summary cache key. Stable once the calls' inputs are final, so a finished group
    /// is summarized exactly once; the store and the view derive it identically from the
    /// same calls.
    ///
    /// The input is hashed STRUCTURALLY (`JSONValue` is `Hashable`), not via
    /// `canonicalString()`: the summary pass re-derives signatures for every call in the
    /// open transcript on each affecting display tick, and a `JSONEncoder` encode of every
    /// tool input (a big `Write` is one input) was megabytes of MainActor encoding per pass
    /// on long sessions. Signatures are in-process values by construction — `Hasher` is
    /// per-launch seeded, and every durable cache keys by `toolCallID` instead — so the
    /// hash's composition is free to change.
    public static func toolGroupSignature(_ calls: [ToolCall]) -> Int {
        var hasher = Hasher()
        for call in calls {
            hasher.combine(call.name)
            hasher.combine(call.input)
        }
        return hasher.finalize()
    }

    /// One unit of the summary pass: a coalesced run (or lone call) at the top level, its
    /// content signature, and whether every call in it has finished.
    public typealias SummarizableUnit = (signature: Int, calls: [ToolCall], allFinished: Bool)

    /// The coalesced tool-call groups of the *main* conversation, for the store's summary
    /// cache: each group's signature, its calls, and whether every call has finished (only
    /// then is it stable enough to summarize). Scoped to the top level — a subagent's inner
    /// calls render literally in its card, so they aren't summarized.
    public static func toolGroups(_ events: [AgentEvent]) -> [SummarizableUnit] {
        coalesceToolRuns(flatItems(topLevelEvents(events))).compactMap { item in
            guard case .toolGroup(_, let signature, let calls) = item else { return nil }
            return (signature, calls.map(\.call), calls.allSatisfy(\.finished))
        }
    }

    /// Every unit the AI summarizer considers: each coalesced `.toolGroup` AND each lone
    /// `.tool`. A single tool call summarizes exactly like a one-call group would — a lone
    /// call renders in its own card purely for display, not because its headline is produced
    /// differently — so Bash summarization must reach lone calls too, not just runs of ≥2.
    /// A lone call's signature is `toolGroupSignature([call])`, matching what the view and
    /// the per-block cache derive for it. Scoped to the top level (see `toolGroups`).
    ///
    /// One-shot form: refolds the whole stream. The store's throttled summary pass uses
    /// `IncrementalTranscriptProjection.summarizableUnits(events:)` instead, which seals the
    /// stable prefix's units once and refolds only the live tail — this function stays the
    /// reference the incremental path is test-equated against.
    public static func summarizableUnits(_ events: [AgentEvent]) -> [SummarizableUnit] {
        unitsFromCoalesced(coalesceToolRuns(flatItems(topLevelEvents(events))))
    }

    /// Map already-coalesced top-level items to their summarizable units — the shared tail of
    /// `summarizableUnits` and the incremental projector's per-segment units fold, so the two
    /// can never disagree on what counts as a unit.
    static func unitsFromCoalesced(_ items: [TranscriptItem]) -> [SummarizableUnit] {
        items.compactMap { item in
            switch item {
            case .toolGroup(_, let signature, let calls):
                return (signature, calls.map(\.call), calls.allSatisfy(\.finished))
            case .tool(_, let call, _, let finished, _):
                return (toolGroupSignature([call]), [call], finished)
            default:
                return nil
            }
        }
    }

    static func flatItems(_ events: [AgentEvent]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var indexByKey: [String: Int] = [:]
        // Streaming text/thinking deltas per message key, joined once at the end (see the
        // assistantText case). A non-nil entry means partial deltas arrived after the
        // item's base text, so the joined item renders as still-streaming.
        var streamedParts: [String: [String]] = [:]
        // The in-flight thinking-tokens meter (if a run is still open) and the time of its
        // first ping, so each later ping updates that one row and reports elapsed time.
        var openTokensIndex: Int?
        var tokensRunStart = Date.distantPast
        // Started activity lines (`NoteActivity`) by id → their row and original started event, so
        // the finished note (or the turn boundary) can rewrite the row in place to past tense — a
        // late finished note even after a boundary already settled it. `liveActivities` is the
        // subset still reading present-tense.
        var activityRows: [String: (index: Int, started: AgentEvent)] = [:]
        var liveActivities: [String] = []

        /// Rewrite activity `id`'s started row to its settled form.
        func settleActivity(_ id: String, by finished: NoteEvent?) {
            guard let row = activityRows[id], case .note(let note) = row.started.kind else { return }
            items[row.index] = .event(row.started.replacingKind(.note(note.settled(by: finished))))
        }
        /// A turn boundary ends every activity its turn started: settle any still live.
        func settleLiveActivities() {
            for id in liveActivities { settleActivity(id, by: nil) }
            liveActivities.removeAll()
        }

        func upsert(_ key: String, make: () -> TranscriptItem, update: (inout TranscriptItem) -> Void) {
            if let i = indexByKey[key] {
                update(&items[i])
            } else {
                indexByKey[key] = items.count
                items.append(make())
            }
        }

        // Fold a `system/thinking_tokens` ping into one live meter. The cumulative estimate
        // climbs within a thinking session, so a ping at or above the open row's total just
        // updates it (refreshing the delta and elapsed); a ping that drops below — a fresh
        // thinking session — starts a new meter.
        func updateThinkingTokens(total: Int, delta: Int, at when: Date, seq: UInt64) {
            if let i = openTokensIndex, case .thinkingTokens(let id, let prior, _, _) = items[i],
               total >= prior {
                items[i] = .thinkingTokens(
                    id: id, totalTokens: total, deltaTokens: delta,
                    elapsed: when.timeIntervalSince(tokensRunStart))
            } else {
                tokensRunStart = when
                openTokensIndex = items.count
                items.append(.thinkingTokens(
                    id: "thinktok-\(seq)", totalTokens: total, deltaTokens: delta, elapsed: 0))
            }
        }

        for event in events {
            // Thinking-tokens pings coalesce into the open meter; an interleaved thinking
            // delta keeps the run alive (it updates an existing row, appending nothing).
            // Any other event is a boundary that ends the run, so a later ping opens a new
            // meter in place rather than extending a stale one across a tool call or reply.
            if let tokens = parseThinkingTokens(event) {
                updateThinkingTokens(
                    total: tokens.total, delta: tokens.delta, at: event.at, seq: event.seq)
                continue
            }
            if case .thinking = event.kind {} else { openTokensIndex = nil }

            switch event.kind {
            case .assistantText(let chunk):
                let key = "assist-\(chunk.messageID)"
                upsert(key) {
                    .assistant(id: chunk.messageID, text: chunk.text, partial: chunk.isPartial)
                } update: { item in
                    guard case .assistant(let id, let existing, _) = item else { return }
                    // A delta appends to the running text; the finalized block is
                    // authoritative and replaces whatever streamed before it. Deltas
                    // accumulate in `streamedParts` and are joined ONCE at the end —
                    // appending to the item's string per chunk re-copied the whole prefix
                    // every delta, O(len²) per message per fold, and this fold runs on
                    // every display tick.
                    if chunk.isPartial {
                        streamedParts[key, default: []].append(chunk.text)
                    } else {
                        streamedParts[key] = nil
                        item = .assistant(id: id, text: chunk.text, partial: false)
                    }
                }
            case .thinking(let chunk):
                let key = "think-\(chunk.messageID)"
                upsert(key) {
                    .thinking(id: chunk.messageID, text: chunk.text, partial: chunk.isPartial)
                } update: { item in
                    guard case .thinking(let id, _, _) = item else { return }
                    if chunk.isPartial {
                        streamedParts[key, default: []].append(chunk.text)
                    } else {
                        streamedParts[key] = nil
                        item = .thinking(id: id, text: chunk.text, partial: false)
                    }
                }
            case .toolCallStarted(let call):
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: false, children: [])
                } update: { _ in }
            case .toolCallCompleted(let call):
                // Completion carries the authoritative (fully-streamed) input;
                // preserve any result that already landed.
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: true, children: [])
                } update: { item in
                    let existing: ToolResult? = { if case .tool(_, _, let r, _, _) = item { return r }; return nil }()
                    item = .tool(id: call.toolCallID, call: call, result: existing, finished: true, children: [])
                }
            case .toolResult(let result):
                // Fold the result into its tool call so it renders inside that
                // call's collapsible row. If the call isn't in view (e.g. a
                // replayed transcript), fall back to a standalone row.
                if let i = indexByKey["tool-\(result.toolCallID)"],
                   case .tool(let id, let call, _, let finished, let children) = items[i] {
                    items[i] = .tool(id: id, call: call, result: result, finished: finished, children: children)
                } else {
                    items.append(.event(event))
                }
            case .fileChange(let change):
                // An edit tool's inferred file change just repeats the path already on
                // that tool's row — fold it in (drop the separate purple "Update <path>"
                // line) when it belongs to a call in view.
                if let id = change.toolCallID, indexByKey["tool-\(id)"] != nil { break }
                // No call in view: Codex reports its native writes this way — an authoritative
                // `fileChange` with no tool lifecycle at all (a replayed transcript missing its
                // call looks the same). Project it as a synthetic `Edit` **tool item**, not a
                // passthrough event row, so it takes exactly the path a Claude edit takes from
                // here on: coalescing into a `.toolGroup` with its neighbors, folding its
                // lock-lifecycle lines onto the card, a prepared presentation, and AI summary.
                let call = fileChangeCall(change, seq: event.seq)
                items.append(
                    .tool(id: call.toolCallID, call: call, result: nil, finished: true, children: []))
            case .toolCallInputDelta:
                break  // tool name shows on start; full input fills in on completion
            case .note(let note) where note.activity != nil:
                let activity = note.activity!
                switch activity.phase {
                case .started:
                    activityRows[activity.id] = (items.count, event)
                    liveActivities.append(activity.id)
                    items.append(.event(event))
                case .finished:
                    // The outcome replaces the started line where it stands; with no started line
                    // in view (a replayed slice missing it) the outcome shows as its own row.
                    if activityRows[activity.id] != nil {
                        settleActivity(activity.id, by: note)
                        liveActivities.removeAll { $0 == activity.id }
                    } else {
                        items.append(.event(event))
                    }
                }
            case .userText, .turnCompleted, .runFinished:
                settleLiveActivities()
                items.append(.event(event))
            default:
                items.append(.event(event))
            }
        }
        // Materialize the accumulated streaming deltas: one join per message instead of a
        // whole-prefix copy per delta. Trailing partial deltas mean the item is mid-stream.
        for (key, parts) in streamedParts {
            guard let i = indexByKey[key], !parts.isEmpty else { continue }
            switch items[i] {
            case .assistant(let id, let base, _):
                items[i] = .assistant(id: id, text: base + parts.joined(), partial: true)
            case .thinking(let id, let base, _):
                items[i] = .thinking(id: id, text: base + parts.joined(), partial: true)
            default:
                break
            }
        }
        // A redacted (empty) thinking block draws no row but would still cost one inter-row
        // gap in the transcript's spaced VStack — see `isEmptyThinking`. Drop it here, after
        // the upserts, so a *streaming* thinking item is judged on its accumulated text
        // rather than on the empty first delta. Debug rows stay: they're real rows under
        // "advanced detail", and the view filters them out when it hides them.
        // A turn that ended only to wait on an armed watch goes with it, and for the same reason:
        // it draws nothing (see `isBackgroundWaitEnd`), so leaving it in would spend a gap saying
        // "Run completed" invisibly. The live version of that state is the composer's card.
        return items.filter { !$0.isEmptyThinking && !$0.isBackgroundWaitEnd }
    }

    /// The cumulative + per-ping token estimate of a Claude `system/thinking_tokens`
    /// progress ping (`estimated_tokens` / `estimated_tokens_delta`), or nil for any other
    /// event. These passthrough pings arrive — frequently — only with "advanced detail" on;
    /// `flatItems` coalesces a run of them into one live `.thinkingTokens` meter.
    public static func parseThinkingTokens(_ event: AgentEvent) -> (total: Int, delta: Int)? {
        guard case .raw(let raw) = event.kind,
              event.nativeType == "system/thinking_tokens"
                || raw.native["subtype"]?.stringValue == "thinking_tokens",
              let total = raw.native["estimated_tokens"]?.intValue
        else { return nil }
        return (total, raw.native["estimated_tokens_delta"]?.intValue ?? 0)
    }
}
