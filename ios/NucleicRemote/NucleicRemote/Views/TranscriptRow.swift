import SwiftUI
import NucleicProtocol

/// Read-friendly rendering of one transcript event (UX_IOS §4). Assistant/user text as
/// bubbles; tool calls as collapsible rows; everything else compact.
struct TranscriptRow: View {
    let event: AgentEvent
    @State private var expanded = false

    var body: some View {
        switch event.kind {
        case .userText(let chunk):
            bubble(chunk.text, role: .user)
        case .assistantText(let chunk):
            bubble(chunk.text, role: .assistant)
        case .thinking(let chunk):
            Text(chunk.text)
                .font(.callout.italic())
                .foregroundStyle(.secondary)
        case .toolCallStarted(let call), .toolCallCompleted(let call):
            toolRow(name: call.name, detail: call.input.compactSummary)
        case .toolResult(let result):
            DisclosureGroup("Result") {
                Text(result.content.compactSummary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        case .approvalRequested(let req):
            Label("Approval requested: \(req.toolName)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        case .runFinished(let finished):
            Label("Run \(finished.outcome.rawValue)", systemImage: "flag.checkered")
                .font(.caption).foregroundStyle(.secondary)
        case .error(let err):
            Label(err.message, systemImage: "xmark.octagon.fill")
                .font(.caption).foregroundStyle(.red)
        case .note(let note):
            Label(note.text, systemImage: note.icon ?? "arrow.triangle.branch")
                .font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private enum Role { case user, assistant }

    @ViewBuilder
    private func bubble(_ text: String, role: Role) -> some View {
        HStack {
            if role == .user { Spacer(minLength: 40) }
            Text(text)
                .padding(10)
                .background(role == .user ? Color.accentColor.opacity(0.15) : Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, alignment: role == .user ? .trailing : .leading)
            if role == .assistant { Spacer(minLength: 40) }
        }
    }

    private func toolRow(name: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver").font(.caption).foregroundStyle(.secondary)
            Text(name).font(.caption.weight(.semibold))
            Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

extension JSONValue {
    /// A one-line gist of a tool input/result for the collapsed row.
    var compactSummary: String {
        switch self {
        case .string(let s): return s
        case .object(let o):
            if let cmd = o["command"]?.stringValue { return cmd }
            if let path = o["file_path"]?.stringValue ?? o["path"]?.stringValue { return path }
            return o.keys.sorted().joined(separator: ", ")
        case .array(let a): return "[\(a.count) items]"
        case .number(let n): return String(n)
        case .bool(let b): return String(b)
        case .null: return "null"
        }
    }
}
