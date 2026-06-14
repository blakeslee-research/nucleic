import SwiftUI
import NucleicCore

/// A coalesced, display-ready transcript row. Streaming deltas (assistant text,
/// thinking, and tool calls) are merged by message / tool id into a single
/// live-updating item, so they render as the model produces them rather than only
/// once the whole message is finalized.
enum TranscriptItem: Identifiable {
    /// A pass-through event rendered as-is (everything that isn't streamed prose).
    case event(AgentEvent)
    case assistant(id: String, text: String, partial: Bool)
    case thinking(id: String, text: String, partial: Bool)
    case tool(id: String, call: ToolCall, result: ToolResult?, finished: Bool)

    var id: String {
        switch self {
        case .event(let e): return "seq-\(e.seq)"
        case .assistant(let id, _, _): return "assist-\(id)"
        case .thinking(let id, _, _): return "think-\(id)"
        case .tool(let id, _, _, _): return "tool-\(id)"
        }
    }

    /// Diagnostic, debug-level rows: rate-limit notices, token-usage tallies, turn
    /// markers, and unrecognized raw passthrough events. Hidden by default to keep
    /// the transcript clean; shown when "advanced detail" is enabled. Prose,
    /// thinking, tool calls, results, file changes, approvals, and errors are never
    /// treated as debug.
    var isDebug: Bool {
        guard case .event(let event) = self else { return false }
        switch event.kind {
        case .usage, .rateLimit, .turnCompleted, .raw: return true
        default: return false
        }
    }
}

/// Transcript display preferences.
enum TranscriptDisplay {
    /// When `false` (default), debug-level rows are hidden for a clean transcript;
    /// when `true`, advanced diagnostic detail is shown inline.
    static let showDebugKey = "nucleic.showDebugLines"
}

/// Collapses the raw canonical event stream into live, display-ready items: partial
/// assistant/thinking deltas accumulate into one growing row (replaced by the
/// finalized text when it arrives), and a tool call shows the moment it starts
/// (`toolCallStarted`), with its full input filled in on completion.
enum TranscriptProjection {
    static func items(_ events: [AgentEvent]) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var indexByKey: [String: Int] = [:]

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
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: false)
                } update: { _ in }
            case .toolCallCompleted(let call):
                // Completion carries the authoritative (fully-streamed) input;
                // preserve any result that already landed.
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, result: nil, finished: true)
                } update: { item in
                    let existing: ToolResult? = { if case .tool(_, _, let r, _) = item { return r }; return nil }()
                    item = .tool(id: call.toolCallID, call: call, result: existing, finished: true)
                }
            case .toolResult(let result):
                // Fold the result into its tool call so it renders inside that
                // call's collapsible row. If the call isn't in view (e.g. a
                // replayed transcript), fall back to a standalone row.
                if let i = indexByKey["tool-\(result.toolCallID)"],
                   case .tool(let id, let call, _, let finished) = items[i] {
                    items[i] = .tool(id: id, call: call, result: result, finished: finished)
                } else {
                    items.append(.event(event))
                }
            case .toolCallInputDelta:
                break  // tool name shows on start; full input fills in on completion
            default:
                items.append(.event(event))
            }
        }
        return items
    }
}

/// One transcript item rendered. Collapses tool calls/results to a compact line;
/// assistant text reads as prose; thinking shows muted/italic (UX_MACOS "Session detail").
struct TranscriptRow: View {
    @Environment(\.appPalette) private var palette
    let item: TranscriptItem

    var body: some View {
        switch item {
        case .assistant(_, let text, _):
            // Actual agent prose renders tight, with no extra padding — it's the
            // baseline the non-response rows are set apart from.
            MarkdownText(markdown: text).textSelection(.enabled)
        case .thinking(_, let text, _):
            thinkingRow(text).modifier(NonResponsePadding())
        case .tool(_, let call, let result, let finished):
            ToolCallRow(call: call, result: result, finished: finished).modifier(NonResponsePadding())
        case .event(let event):
            rawEventBody(event).modifier(NonResponsePadding())
        }
    }

    // MARK: - Thinking

    @ViewBuilder
    private func thinkingRow(_ text: String) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(.quaternary).frame(width: 2).cornerRadius(1)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "sparkles").font(.caption2).foregroundStyle(.tertiary)
                    Text(trimmed)
                        .font(.callout).italic().foregroundStyle(.secondary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: - Tool call / result

    private func toolResultRow(_ result: ToolResult) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: result.isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(result.isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                .frame(width: 15)
            Text(Self.resultText(result.content))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(result.isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                .lineLimit(4)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
    }

    static func toolIcon(_ name: String) -> String {
        switch name {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "Task", "Agent": "person.2"
        case "WebFetch", "WebSearch": "globe"
        case "TodoWrite", "TaskCreate", "TaskUpdate": "checklist"
        default: "wrench.and.screwdriver"
        }
    }

    /// The single most informative argument of a tool call, for the compact row.
    static func toolDetail(_ call: ToolCall) -> String? {
        func arg(_ key: String) -> String? { call.input[key]?.stringValue }
        let detail: String? = switch call.name {
        case "Bash": arg("command")
        case "Read", "Edit", "MultiEdit", "Write": arg("file_path")
        case "NotebookEdit": arg("notebook_path")
        case "Grep", "Glob": arg("pattern")
        case "WebFetch": arg("url")
        case "WebSearch": arg("query")
        case "Task", "Agent": arg("description")
        default: nil
        }
        if let detail { return detail }
        let compacted = compact(call.input)
        return compacted.isEmpty ? nil : compacted
    }

    /// Human-readable tool-result text: a plain string, the joined text of an MCP
    /// content array, or the canonical JSON as a last resort.
    static func resultText(_ value: JSONValue) -> String {
        if let string = value.stringValue { return string }
        if let array = value.arrayValue {
            let texts = array.compactMap { $0["text"]?.stringValue }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        let canonical = value.canonicalString()
        return canonical == "null" ? "" : canonical
    }

    @ViewBuilder
    private func rawEventBody(_ event: AgentEvent) -> some View {
        switch event.kind {
        case .sessionStarted(let s):
            label("play.circle", "Session started · \(s.model)", .secondary)
        case .userText(let chunk):
            HStack {
                Spacer(minLength: 40)
                Text(chunk.text)
                    .lineSpacing(4)
                    .foregroundStyle(AppTheme.primaryText)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(palette.accent.opacity(0.22), in: .rect(cornerRadius: 10))
                    .frame(alignment: .trailing)
            }
            // Set the user's message apart from the surrounding turn with extra
            // breathing room above and below the bubble. (NonResponsePadding adds
            // the rest, since the user turn is also non-response text.)
            .padding(.vertical, 4)
        case .assistantText(let chunk) where !chunk.isPartial:
            // Only reached for replayed transcripts not run through the projection.
            MarkdownText(markdown: chunk.text).textSelection(.enabled)
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta, .toolCallCompleted:
            EmptyView()  // handled by the projection
        case .toolResult(let result):
            toolResultRow(result)
        case .fileChange(let change):
            label("doc.badge.gearshape", "\(change.kind.rawValue) \(change.path)", palette.paused)
        case .approvalRequested(let request):
            label("pause.circle", "Approval requested: \(request.title)", palette.attention)
        case .approvalResolved(let resolved):
            label("arrow.right.circle", "Resolved by \(resolved.decidedBy)", .secondary)
        case .usage(let usage):
            label("chart.bar", usageText(usage), .secondary)
        case .rateLimit(let rl):
            label("hourglass", "Rate limit: \(rl.rateLimitType ?? "?") \(rl.status ?? "")", .secondary)
        case .turnCompleted:
            label("circle.dotted", "Turn completed", .secondary)
        case .runFinished(let finished):
            label("flag.checkered", "Run \(finished.outcome.rawValue)", palette.success)
        case .error(let error):
            label("exclamationmark.triangle", error.message, palette.danger)
        case .raw(let raw):
            label("questionmark.circle", "[\(event.nativeType ?? "?")] \(Self.compact(raw.native))", .secondary)
        }
    }

    private func label(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.caption).foregroundStyle(color).frame(width: 16)
            Text(text).font(.callout).foregroundStyle(color).lineLimit(3).textSelection(.enabled)
        }
    }

    static func compact(_ value: JSONValue) -> String {
        let string = value.canonicalString()
        if string == "{}" || string == "null" { return "" }
        return String(string.prefix(160))
    }

    private func usageText(_ usage: Usage) -> String {
        var parts: [String] = []
        if let i = usage.inputTokens { parts.append("in \(i)") }
        if let o = usage.outputTokens { parts.append("out \(o)") }
        if let cost = usage.costUSD { parts.append(String(format: "$%.4f", cost)) }
        return parts.joined(separator: " · ")
    }
}

/// A tool call rendered as a self-contained rounded "card". The header (icon,
/// tool name, and the most informative argument) is always visible; the tool's
/// output is tucked inside and revealed on tap. Collapsed by default to keep the
/// transcript uncluttered — the output is opt-in detail, not baseline reading.
private struct ToolCallRow: View {
    @Environment(\.appPalette) private var palette
    let call: ToolCall
    let result: ToolResult?
    let finished: Bool
    @State private var expanded = false

    /// The output text to reveal, or `nil` when there's nothing worth showing
    /// (no result yet, or an empty non-error result) — in which case the row
    /// isn't expandable and shows no disclosure chevron.
    private var outputText: String? {
        guard let result else { return nil }
        let text = TranscriptRow.resultText(result.content)
        if text.isEmpty && !result.isError { return nil }
        return text
    }

    var body: some View {
        let output = outputText
        VStack(alignment: .leading, spacing: 0) {
            header(hasOutput: output != nil)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard output != nil else { return }
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                }
            if expanded, let output {
                Divider().overlay(palette.accent.opacity(0.14))
                resultBody(output)
            }
        }
        .background(palette.accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func header(hasOutput: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: TranscriptRow.toolIcon(call.name))
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            Text(call.name).font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
            if let detail = TranscriptRow.toolDetail(call) {
                Text(detail)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if !finished {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
            if hasOutput {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func resultBody(_ output: String) -> some View {
        let isError = result?.isError == true
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                .frame(width: 15)
            Text(output)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// Extra vertical breathing room around non-response rows (tool calls, thinking,
/// and pass-through events). It sets these apart from the agent's actual prose,
/// which renders tight, so real responses are visually obvious in the transcript.
private struct NonResponsePadding: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.vertical, 8)
    }
}
