import SwiftUI
import NucleicCore

/// The detail pane for the second or two between sending a new chat and its session existing.
///
/// Creating a chat cuts a git worktree, and on a large repo `git worktree add` takes seconds — long
/// enough that the window used to sit on whatever was previously on screen, so the send looked like
/// it had gone nowhere. This renders the chat's shell from `PendingNewChat` the instant Send is
/// pressed: the same header (same reserved title, same project), and the message already sitting
/// where the transcript will put it, under a "Preparing…" line.
///
/// It is deliberately a *shell*, not a fake chat — nothing here is interactive, because there is
/// nothing yet to interact with. Its whole job is to be laid out like `SessionDetailView` so that
/// when the real view replaces it (the moment `AppStore.openSessionID` lands) the title, the
/// message, and the geometry around them are already where the eye left them, and only the live
/// parts fade in.
struct NewChatPreparingView: View {
    let pending: PendingNewChat
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    private var projectName: String {
        store.projectSummary(pending.projectID)?.name ?? "Project"
    }

    private var failed: Bool { pending.failure != nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                messageBubble
                status
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Matches `SessionDetailView.header` — same fonts, same 12pt padding, same inner surface — so
    /// the swap into the real chat doesn't shift the title or the pane's top edge.
    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(pending.title).font(.headline)
                HStack(spacing: 6) {
                    Circle()
                        .fill(failed ? palette.attention : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(failed ? "Couldn’t start" : "Preparing")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("· \(projectName)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(12)
        .background(DetailSurface(layer: .inner))
    }

    /// The user's own words, styled as the transcript's user bubble (`UserMessageBubble`) so the
    /// message doesn't visibly re-render when the real transcript takes over.
    @ViewBuilder
    private var messageBubble: some View {
        if !pending.message.isEmpty {
            HStack {
                Spacer(minLength: 40)
                Text(pending.message)
                    .lineSpacing(4)
                    .foregroundStyle(AppTheme.primaryText)
                    .lineLimit(12)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(palette.accent.opacity(0.22), in: .rect(cornerRadius: 10))
            }
        }
        if pending.attachmentCount > 0 {
            // Only the count: the previews resolve against a worktree that doesn't exist yet.
            HStack {
                Spacer(minLength: 40)
                Text(pending.attachmentCount == 1
                    ? "1 attachment" : "\(pending.attachmentCount) attachments")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 3)
        }
    }

    @ViewBuilder
    private var status: some View {
        if let failure = pending.failure {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.attention)
                Text(failure)
                    .font(.callout).foregroundStyle(.secondary)
                Button("Dismiss") { store.clearPendingNewChat() }
                    .buttonStyle(.link)
            }
        } else {
            WorkingIndicator(text: "Preparing the worktree…")
        }
    }
}
