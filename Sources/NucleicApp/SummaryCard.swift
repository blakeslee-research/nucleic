import SwiftUI
import NucleicCore

/// A glanceable "what just happened" card floated in the corner of a conversation,
/// for quickly re-orienting when bouncing between sessions. The text is produced by
/// the selected Apple Foundation Models model (or the local heuristic when off).
struct ConversationSummaryCard: View {
    let text: String
    let summarizing: Bool
    /// The session's agent finished its task — the card becomes a "Done" recap.
    var completed: Bool = false
    @Binding var isExpanded: Bool
    let onRefresh: () -> Void
    @Environment(\.appPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: completed ? "checkmark.circle.fill" : "sparkles")
                        .foregroundStyle(completed ? palette.success : palette.accent)
                    Text(completed ? "Done" : "Summary").font(.caption.bold())
                    if summarizing { ProgressView().controlSize(.small) }
                    Spacer()
                    if isExpanded {
                        Button(action: onRefresh) {
                            Image(systemName: "arrow.clockwise").font(.caption2)
                        }
                        .buttonStyle(.plain).help("Regenerate summary")
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Group {
                    if summarizing && text.isEmpty {
                        Text("Summarizing…").font(.caption).foregroundStyle(.secondary)
                    } else if text.isEmpty {
                        Text("No summary yet.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        // A finished session collapses to a flat recap: merged Done/Just-now
                        // bullets, no "Next", no section headings (the "Done" header above
                        // stands in for them).
                        MarkdownText(markdown: completed ? HeuristicSummary.completedRecap(text) : text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // The card grows (frame width + intrinsic height) over 0.15s; hold the
                // text back until there's a backing behind it, then fade it in. On collapse
                // the text fades out first so it never floats outside the shrinking card.
                .transition(.asymmetric(
                    insertion: .opacity.animation(.easeInOut(duration: 0.2).delay(0.15)),
                    removal: .opacity.animation(.easeInOut(duration: 0.1))
                ))
            }
        }
        .padding(10)
        .frame(width: isExpanded ? 240 : 150, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
    }
}
