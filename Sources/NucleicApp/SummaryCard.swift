import SwiftUI
import NucleicCore

/// A glanceable "what just happened" card floated in the corner of a conversation,
/// for quickly re-orienting when bouncing between sessions. The text is produced by
/// the selected Apple Foundation Models model (or the local heuristic when off).
struct ConversationSummaryCard: View {
    let text: String
    let summarizing: Bool
    let onRefresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles").foregroundStyle(.purple)
                Text("Summary").font(.caption.bold())
                Spacer()
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise").font(.caption2)
                }
                .buttonStyle(.plain)
                .help("Regenerate summary")
            }
            if summarizing && text.isEmpty {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.small)
                    Text("Summarizing…").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(text.isEmpty ? "No summary yet." : text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(width: 240, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }
}
