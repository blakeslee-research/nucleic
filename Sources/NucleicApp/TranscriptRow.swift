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
    case tool(id: String, call: ToolCall, finished: Bool)

    var id: String {
        switch self {
        case .event(let e): return "seq-\(e.seq)"
        case .assistant(let id, _, _): return "assist-\(id)"
        case .thinking(let id, _, _): return "think-\(id)"
        case .tool(let id, _, _): return "tool-\(id)"
        }
    }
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
                    .tool(id: call.toolCallID, call: call, finished: false)
                } update: { _ in }
            case .toolCallCompleted(let call):
                // Completion carries the authoritative (fully-streamed) input.
                upsert("tool-\(call.toolCallID)") {
                    .tool(id: call.toolCallID, call: call, finished: true)
                } update: { item in
                    item = .tool(id: call.toolCallID, call: call, finished: true)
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
    let item: TranscriptItem

    var body: some View {
        switch item {
        case .assistant(_, let text, _):
            MarkdownText(markdown: text).textSelection(.enabled)
        case .thinking(_, let text, _):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "brain").font(.caption).foregroundStyle(.secondary).frame(width: 16)
                Text(text).font(.callout.italic()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case .tool(_, let call, _):
            let detail = compact(call.input)
            label("wrench.and.screwdriver", detail.isEmpty ? call.name : "\(call.name) \(detail)", .blue)
        case .event(let event):
            rawEventBody(event)
        }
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
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.blue.opacity(0.15), in: .rect(cornerRadius: 10))
                    .frame(alignment: .trailing)
            }
        case .assistantText(let chunk) where !chunk.isPartial:
            // Only reached for replayed transcripts not run through the projection.
            MarkdownText(markdown: chunk.text).textSelection(.enabled)
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta, .toolCallCompleted:
            EmptyView()  // handled by the projection
        case .toolResult(let result):
            label(
                result.isError ? "xmark.octagon" : "checkmark.circle",
                compact(result.content), result.isError ? .red : .secondary)
        case .fileChange(let change):
            label("doc.badge.gearshape", "\(change.kind.rawValue) \(change.path)", .purple)
        case .approvalRequested(let request):
            label("pause.circle", "Approval requested: \(request.title)", .orange)
        case .approvalResolved(let resolved):
            label("arrow.right.circle", "Resolved by \(resolved.decidedBy)", .secondary)
        case .usage(let usage):
            label("chart.bar", usageText(usage), .secondary)
        case .rateLimit(let rl):
            label("hourglass", "Rate limit: \(rl.rateLimitType ?? "?") \(rl.status ?? "")", .secondary)
        case .turnCompleted:
            label("circle.dotted", "Turn completed", .secondary)
        case .runFinished(let finished):
            label("flag.checkered", "Run \(finished.outcome.rawValue)", .green)
        case .error(let error):
            label("exclamationmark.triangle", error.message, .red)
        case .raw(let raw):
            label("questionmark.circle", "[\(event.nativeType ?? "?")] \(compact(raw.native))", .secondary)
        }
    }

    private func label(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.caption).foregroundStyle(color).frame(width: 16)
            Text(text).font(.callout).foregroundStyle(color).lineLimit(3).textSelection(.enabled)
        }
    }

    private func compact(_ value: JSONValue) -> String {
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
