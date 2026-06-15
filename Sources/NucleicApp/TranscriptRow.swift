import SwiftUI
import NucleicCore

/// Transcript display preferences.
enum TranscriptDisplay {
    /// When `false` (default), debug-level rows are hidden for a clean transcript;
    /// when `true`, advanced diagnostic detail is shown inline.
    static let showDebugKey = "nucleic.showDebugLines"
    /// When `true` (default), runs of consecutive tool calls coalesce into one
    /// summarized block; when `false`, every tool call shows as its own card.
    static let summarizeToolCallsKey = "nucleic.summarizeToolCalls"

    /// Which tool-call families the AI rewrites when summarization is on (Bash only, or
    /// every non-Read family). Read is always a plain deterministic merge.
    static let toolSummaryScopeKey = "nucleic.toolSummaryScope"

    /// The persisted "summarize tool calls" preference, defaulting to `true` when
    /// unset (so the store mirrors `@AppStorage`'s default before Settings is opened).
    static var storedSummarizeToolCalls: Bool {
        UserDefaults.standard.object(forKey: summarizeToolCallsKey) as? Bool ?? true
    }

    /// The persisted tool-summary scope, defaulting to `.bashOnly` when unset (mirrors
    /// the `@AppStorage` default so the store agrees before Settings is opened). Bash-only
    /// is the safe default: the "all tool calls" scope drives the on-device model much
    /// harder and only suits strong chips (see `DeviceCapability`).
    static var storedToolSummaryScope: ToolSummaryScope {
        UserDefaults.standard.string(forKey: toolSummaryScopeKey)
            .flatMap(ToolSummaryScope.init(rawValue:)) ?? .bashOnly
    }
}

/// One transcript item rendered. Collapses tool calls/results to a compact line;
/// assistant text reads as prose; thinking shows muted/italic (UX_MACOS "Session detail").
struct TranscriptRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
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
            ToolCallRow(call: call, result: result, finished: finished,
                        worktreeRoot: store.openSession?.worktreePath).modifier(NonResponsePadding())
        case .toolGroup(_, let signature, let calls):
            // The block supplies the single rounded container + padding; its inner
            // rows render chrome-less so they read as one contiguous card.
            ToolGroupRow(signature: signature, calls: calls).modifier(NonResponsePadding())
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

    /// The single most informative argument of a tool call, for the compact row. File
    /// paths render relative to `root` (the project working directory) when given.
    static func toolDetail(_ call: ToolCall, relativeTo root: String? = nil) -> String? {
        func arg(_ key: String) -> String? { call.input[key]?.stringValue }
        let detail: String? = switch call.name {
        case "Bash": arg("command")
        case "Read", "Edit", "MultiEdit", "Write": arg("file_path").map { HeuristicSummary.displayPath($0, relativeTo: root) }
        case "NotebookEdit": arg("notebook_path").map { HeuristicSummary.displayPath($0, relativeTo: root) }
        case "Grep", "Glob": arg("pattern")
        case "WebFetch": arg("url")
        case "WebSearch": arg("query")
        case "Task", "Agent": arg("description")
        default: nil
        }
        // Trim any worktree path mentioned anywhere in the detail (commands, patterns,
        // the JSON fallback), not just the dedicated file-path argument.
        if let detail { return HeuristicSummary.relativizePaths(detail, relativeTo: root) }
        let compacted = compact(call.input)
        return compacted.isEmpty ? nil : HeuristicSummary.relativizePaths(compacted, relativeTo: root)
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
        case .note(let note):
            label(note.icon ?? "arrow.triangle.branch", note.text, .secondary)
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
        if let r = usage.cachedInputTokens, r > 0 { parts.append("cache-read \(r)") }
        if let w = usage.cacheCreationInputTokens, w > 0 { parts.append("cache-write \(w)") }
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
    /// The project working directory, so the header's file path renders relative to it.
    var worktreeRoot: String? = nil
    /// When true, the row renders flush (no card background/border) because an
    /// enclosing `ToolGroupRow` supplies the single contiguous container.
    var inGroup: Bool = false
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
        let content = VStack(alignment: .leading, spacing: 0) {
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
        if inGroup {
            content  // the block draws the card; rows stay flush so they read as one
        } else {
            content
                .background(palette.accent.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func header(hasOutput: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: TranscriptRow.toolIcon(call.name))
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            Text(call.name).font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
            if let detail = TranscriptRow.toolDetail(call, relativeTo: worktreeRoot) {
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

    @ViewBuilder
    private func resultBody(_ output: String) -> some View {
        let isError = result?.isError == true
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                .frame(width: 15)
            if !isError, output.contains("```") {
                // Tool output that comes back as Markdown (fenced code blocks, tables)
                // renders formatted rather than as one flat monospaced blob.
                MarkdownText(markdown: output, bodySize: 12)
            } else {
                Text(output)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// A run of consecutive tool calls rendered as ONE contiguous rounded card. The
/// always-visible headline is the AFM-merged summary of what the whole run did
/// (redundant actions folded into one line); tapping the block reveals the
/// individual calls — each still expandable to its own output. Until the summary
/// lands, the headline shows the deterministic heuristic lines, so the block reads
/// coherently the instant it appears and then refines in place.
private struct ToolGroupRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    let signature: Int
    let calls: [(call: ToolCall, result: ToolResult?, finished: Bool)]
    @State private var blockExpanded = false

    private var allFinished: Bool { calls.allSatisfy(\.finished) }

    /// The block's headline. With summaries on, the AFM-merged lines once cached, else
    /// the heuristic lines (also the live placeholder until a streaming group settles).
    /// With summaries off, the plain per-call text — one line per call, naming the tool
    /// and its primary argument, just as a standalone card would.
    private var worktreeRoot: String? { store.openSession?.worktreePath }

    private var summaryLines: [String] {
        let root = worktreeRoot
        guard summarizeToolCalls else { return calls.map { Self.plainLine($0.call, relativeTo: root) } }
        if let cached = store.toolGroupSummary(signature), !cached.isEmpty { return cached }
        return HeuristicSummary.toolGroupLines(calls.map(\.call), relativeTo: root)
    }

    /// One call's "normal" one-line text: its name and most informative argument — the
    /// same content a lone `ToolCallRow` header shows, flattened to a single string.
    private static func plainLine(_ call: ToolCall, relativeTo root: String?) -> String {
        guard let detail = TranscriptRow.toolDetail(call, relativeTo: root) else { return call.name }
        return "\(call.name)  \(detail)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.15)) { blockExpanded.toggle() }
                }
            if blockExpanded {
                ForEach(Array(calls.enumerated()), id: \.element.call.toolCallID) { _, entry in
                    Divider().overlay(palette.accent.opacity(0.14))
                    ToolCallRow(call: entry.call, result: entry.result,
                                finished: entry.finished, worktreeRoot: worktreeRoot, inGroup: true)
                }
            }
        }
        .background(palette.accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "square.stack.3d.up")
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(summaryLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(AppTheme.primaryText)
                        // Summary lines wrap (they're prose); plain per-call lines stay
                        // single-line and middle-truncate, like a standalone tool card.
                        .lineLimit(summarizeToolCalls ? nil : 1)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: summarizeToolCalls)
                }
            }
            Spacer(minLength: 0)
            // The call count makes the block's collapsed scope obvious at a glance.
            Text("\(calls.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            if !allFinished {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(blockExpanded ? 90 : 0))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        // Cross-fade the headline when the heuristic lines are replaced by the AFM summary.
        .animation(.easeInOut(duration: 0.2), value: summaryLines)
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
