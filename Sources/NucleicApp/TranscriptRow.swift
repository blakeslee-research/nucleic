import SwiftUI
import NucleicCore

/// One normalized event rendered for the transcript. Collapses tool calls/results
/// to a compact line; assistant text reads as prose (UX_MACOS "Session detail").
struct TranscriptRow: View {
    let event: AgentEvent

    var body: some View {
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
            MarkdownText(markdown: chunk.text).textSelection(.enabled)
        case .assistantText:
            EmptyView()  // partial deltas: the finalized message renders instead
        case .thinking:
            EmptyView()
        case .toolCallCompleted(let call):
            label("wrench.and.screwdriver", "\(call.name) \(compact(call.input))", .blue)
        case .toolCallStarted, .toolCallInputDelta:
            EmptyView()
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
        String(value.canonicalString().prefix(160))
    }

    private func usageText(_ usage: Usage) -> String {
        var parts: [String] = []
        if let i = usage.inputTokens { parts.append("in \(i)") }
        if let o = usage.outputTokens { parts.append("out \(o)") }
        if let cost = usage.costUSD { parts.append(String(format: "$%.4f", cost)) }
        return parts.joined(separator: " · ")
    }
}
