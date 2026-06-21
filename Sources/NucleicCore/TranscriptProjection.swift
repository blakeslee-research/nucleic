import Foundation

/// A coalesced, display-ready transcript row. Streaming deltas (assistant text,
/// thinking, and tool calls) are merged by message / tool id into a single
/// live-updating item, so they render as the model produces them rather than only
/// once the whole message is finalized.
///
/// Pure data (no SwiftUI), so it lives in Core: the view renders it, and the store
/// reuses the same coalescing to enumerate tool-call groups for AFM summarization —
/// one source of truth, so the group boundaries and signatures always agree.
public enum TranscriptItem: Identifiable {
    /// A pass-through event rendered as-is (everything that isn't streamed prose).
    case event(AgentEvent)
    case assistant(id: String, text: String, partial: Bool)
    case thinking(id: String, text: String, partial: Bool)
    case tool(id: String, call: ToolCall, result: ToolResult?, finished: Bool)
    /// A run of ≥2 consecutive tool calls coalesced into one contiguous block. The
    /// `signature` content-addresses the calls (the AppStore's AFM-summary cache key);
    /// `id` is stable across streaming since runs only ever append.
    case toolGroup(id: String, signature: Int, calls: [(call: ToolCall, result: ToolResult?, finished: Bool)])

    public var id: String {
        switch self {
        case .event(let e): return "seq-\(e.seq)"
        case .assistant(let id, _, _): return "assist-\(id)"
        case .thinking(let id, _, _): return "think-\(id)"
        case .tool(let id, _, _, _): return "tool-\(id)"
        case .toolGroup(let id, _, _): return id
        }
    }

    /// Diagnostic, debug-level rows: rate-limit notices, token-usage tallies, turn
    /// markers, and unrecognized raw passthrough events. Hidden by default to keep
    /// the transcript clean; shown when "advanced detail" is enabled. Prose,
    /// thinking, tool calls, results, file changes, approvals, and errors are never
    /// treated as debug.
    public var isDebug: Bool {
        guard case .event(let event) = self else { return false }
        switch event.kind {
        case .usage, .rateLimit, .turnCompleted, .raw: return true
        default: return false
        }
    }

    /// A file-lock lifecycle note (waiting/acquired/released). Hidden when the "Show lock
    /// events" setting is off, so the contention trail can be muted without losing other notes.
    public var isLockEvent: Bool {
        guard case .event(let event) = self, case .note(let note) = event.kind else { return false }
        return note.lockEvent
    }

    /// Items that draw no visible row: hidden debug events, and a `.thinking` block
    /// whose text is empty/whitespace (Claude streams a finalized empty thinking item
    /// whenever the reasoning itself is redacted — the view renders nothing for it).
    /// These must not break a run of tool calls when coalescing: an invisible row
    /// sitting between two calls would otherwise split them into two cards with a gap.
    var rendersNothing: Bool {
        if isDebug { return true }
        if case .thinking(_, let text, _) = self {
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }
}

/// Collapses the raw canonical event stream into live, display-ready items: partial
/// assistant/thinking deltas accumulate into one growing row (replaced by the
/// finalized text when it arrives), and a tool call shows the moment it starts
/// (`toolCallStarted`), with its full input filled in on completion.
public enum TranscriptProjection {
    /// Display items with runs of ≥2 consecutive tool calls coalesced into a single
    /// `.toolGroup` block. A lone tool call stays a `.tool` so its single-card look is
    /// untouched; any non-tool item between two calls breaks the run. Whether the
    /// block's headline is an AFM summary or the plain per-call text is a display
    /// choice the view makes (the "summarize tool calls" setting) — the grouping is
    /// the same either way.
    public static func items(_ events: [AgentEvent]) -> [TranscriptItem] {
        coalesceToolRuns(flatItems(events))
    }

    /// Coalesces maximal runs of adjacent `.tool` items (length ≥2) into `.toolGroup`.
    ///
    /// Items that draw nothing (hidden debug events, empty `.thinking` blocks — see
    /// `rendersNothing`) never break a run: an invisible row landing between two tool
    /// calls must not split them into two cards with a gap where it used to be. Such
    /// items are held aside and re-emitted right after the group, so they still render
    /// in place when shown (e.g. "advanced detail" on) while the calls stay one block.
    public static func coalesceToolRuns(_ flat: [TranscriptItem]) -> [TranscriptItem] {
        var out: [TranscriptItem] = []
        var run: [(call: ToolCall, result: ToolResult?, finished: Bool)] = []
        var held: [TranscriptItem] = []  // non-rendering rows seen mid-run, held so they don't split it
        func flush() {
            if run.count == 1 {
                let only = run[0]
                out.append(.tool(id: only.call.toolCallID, call: only.call,
                                 result: only.result, finished: only.finished))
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
            if case .tool(_, let call, let result, let finished) = item {
                run.append((call, result, finished))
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

    /// A stable content hash of a run's tool calls (name + canonical input per call),
    /// used as the AFM-summary cache key. Stable once the calls' inputs are final, so a
    /// finished group is summarized exactly once; the store and the view derive it
    /// identically from the same calls.
    public static func toolGroupSignature(_ calls: [ToolCall]) -> Int {
        var hasher = Hasher()
        for call in calls {
            hasher.combine(call.name)
            hasher.combine(call.input.canonicalString())
        }
        return hasher.finalize()
    }

    /// The coalesced tool-call groups of a transcript, for the store's summary cache:
    /// each group's signature, its calls, and whether every call has finished (only
    /// then is it stable enough to summarize).
    public static func toolGroups(_ events: [AgentEvent]) -> [(signature: Int, calls: [ToolCall], allFinished: Bool)] {
        coalesceToolRuns(flatItems(events)).compactMap { item in
            guard case .toolGroup(_, let signature, let calls) = item else { return nil }
            return (signature, calls.map(\.call), calls.allSatisfy(\.finished))
        }
    }

    /// Every unit the AI summarizer considers: each coalesced `.toolGroup` AND each lone
    /// `.tool`. A single tool call summarizes exactly like a one-call group would — a lone
    /// call renders in its own card purely for display, not because its headline is produced
    /// differently — so Bash summarization must reach lone calls too, not just runs of ≥2.
    /// A lone call's signature is `toolGroupSignature([call])`, matching what the view and
    /// the per-block cache derive for it.
    public static func summarizableUnits(_ events: [AgentEvent]) -> [(signature: Int, calls: [ToolCall], allFinished: Bool)] {
        coalesceToolRuns(flatItems(events)).compactMap { item in
            switch item {
            case .toolGroup(_, let signature, let calls):
                return (signature, calls.map(\.call), calls.allSatisfy(\.finished))
            case .tool(_, let call, _, let finished):
                return (toolGroupSignature([call]), [call], finished)
            default:
                return nil
            }
        }
    }

    private static func flatItems(_ events: [AgentEvent]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var indexByKey: [String: Int] = [:]
        // Tool calls made *inside* a spawned subagent arrive in this same stream tagged with a
        // `parentToolCallID` (Claude's `parent_tool_use_id`, Grok's `parent_id`). They're the
        // subagent's own work, not the main agent's turn: rendering them as top-level rows both
        // clutters the transcript and — by interleaving with the parent `Task` spawns — breaks
        // the run of all-subagent calls that drives the orchestration card, dropping it back to a
        // generic tool block. Hold their ids here so the call, its result, and any inferred file
        // change are all dropped, leaving the subagent/orchestration cards to form from the
        // `Task` spawns alone (each spawn's own result still lands — it carries no parent).
        var subagentInnerToolIDs: Set<String> = []

        func upsert(_ key: String, make: () -> TranscriptItem, update: (inout TranscriptItem) -> Void) {
            if let i = indexByKey[key] {
                update(&items[i])
            } else {
                indexByKey[key] = items.count
                items.append(make())
            }
        }

        for event in events {
            switch event.kind {
            case .assistantText(let chunk):
                upsert("assist-\(chunk.messageID)") {
                    .assistant(id: chunk.messageID, text: chunk.text, partial: chunk.isPartial)
                } update: { item in
                    guard case .assistant(let id, let existing, _) = item else { return }
                    // A delta appends to the running text; the finalized block is
                    // authoritative and replaces whatever streamed before it.
                    item = chunk.isPartial
                        ? .assistant(id: id, text: existing + chunk.text, partial: true)
                        : .assistant(id: id, text: chunk.text, partial: false)
                }
            case .thinking(let chunk):
                upsert("think-\(chunk.messageID)") {
                    .thinking(id: chunk.messageID, text: chunk.text, partial: chunk.isPartial)
                } update: { item in
                    guard case .thinking(let id, let existing, _) = item else { return }
                    item = chunk.isPartial
                        ? .thinking(id: id, text: existing + chunk.text, partial: true)
                        : .thinking(id: id, text: chunk.text, partial: false)
                }
            case .toolCallStarted(let call):
                if call.parentToolCallID != nil {
                    subagentInnerToolIDs.insert(call.toolCallID)
                    break  // subagent-internal — hidden from the top-level transcript
                }
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: false)
                } update: { _ in }
            case .toolCallCompleted(let call):
                if call.parentToolCallID != nil {
                    subagentInnerToolIDs.insert(call.toolCallID)
                    break  // subagent-internal — hidden from the top-level transcript
                }
                // Completion carries the authoritative (fully-streamed) input;
                // preserve any result that already landed.
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: true)
                } update: { item in
                    let existing: ToolResult? = { if case .tool(_, _, let r, _) = item { return r }; return nil }()
                    item = .tool(id: call.toolCallID, call: call, result: existing, finished: true)
                }
            case .toolResult(let result):
                // A subagent's internal tool result has no top-level row to fold into (its
                // call was hidden), so drop it too — otherwise it would fall through to a
                // standalone result row.
                if subagentInnerToolIDs.contains(result.toolCallID) { break }
                // Fold the result into its tool call so it renders inside that
                // call's collapsible row. If the call isn't in view (e.g. a
                // replayed transcript), fall back to a standalone row.
                if let i = indexByKey["tool-\(result.toolCallID)"],
                   case .tool(let id, let call, _, let finished) = items[i] {
                    items[i] = .tool(id: id, call: call, result: result, finished: finished)
                } else {
                    items.append(.event(event))
                }
            case .fileChange(let change):
                // An edit tool's inferred file change just repeats the path already on
                // that tool's row — fold it in (drop the separate purple "Update <path>"
                // line) when it belongs to a call in view. A change from inside a subagent
                // is hidden with the rest of its inner work; one with no matching call
                // (other backends, or a replayed transcript) stays a standalone row.
                if let id = change.toolCallID {
                    if subagentInnerToolIDs.contains(id) { break }
                    if indexByKey["tool-\(id)"] != nil { break }
                }
                items.append(.event(event))
            case .toolCallInputDelta:
                break  // tool name shows on start; full input fills in on completion
            default:
                items.append(.event(event))
            }
        }
        return items
    }
}
