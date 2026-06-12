import SwiftUI
import NucleicCore

/// A glanceable "what just happened" card floated in the corner of a conversation,
/// for quickly re-orienting when bouncing between sessions.
///
/// The text is a MOCK for now (assembled from the transcript locally); it's meant
/// to be replaced by a model-generated summary — `ConversationSummaryCard` only
/// renders whatever string it's handed.
struct ConversationSummaryCard: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").foregroundStyle(.purple)
                Text("Summary").font(.caption.bold())
                Spacer()
                Text("mock").font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(width: 240, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }
}

/// Placeholder summary generator — a stand-in until a model produces these.
/// Assembles a short blurb from the transcript, emphasizing the latest activity.
enum MockConversationSummary {
    static func text(session: Session?, events: [AgentEvent]) -> String {
        guard let session else { return "No chat open." }

        let userTurns = events.reduce(into: 0) { count, event in
            if case .userText = event.kind { count += 1 }
        }
        if userTurns == 0 {
            return "New chat on \(session.branch ?? "a fresh worktree"). Send a message to get started."
        }

        var lines: [String] = [
            "\(userTurns) message\(userTurns == 1 ? "" : "s") · \(session.status.label.lowercased())."
        ]
        let lastAssistant = events.reversed().compactMap { event -> String? in
            if case .assistantText(let chunk) = event.kind, !chunk.isPartial { return chunk.text }
            return nil
        }.first
        if let last = lastAssistant {
            let snippet = last.replacingOccurrences(of: "\n", with: " ").prefix(140)
            lines.append("Last: “\(snippet)\(last.count > 140 ? "…" : "")”")
        }
        if let diff = session.diffStat, diff.filesChanged > 0 {
            lines.append("\(diff.filesChanged) file\(diff.filesChanged == 1 ? "" : "s") changed (+\(diff.added) −\(diff.removed)).")
        }
        return lines.joined(separator: "\n")
    }
}
