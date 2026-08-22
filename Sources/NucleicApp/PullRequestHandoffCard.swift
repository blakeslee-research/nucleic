import AppKit
import NucleicCore
import SwiftUI

/// Pretty rendering of a prompt Nucleic sent *for* the user when it handed a pull request to this
/// chat — "New Chat → Review This PR" / "Address Review Feedback", and "Address in chat…" on a
/// review thread.
///
/// Those prompts are generated, automatically sent, and long (a diff hunk, a file manifest, a
/// thread's worth of quoted comments). As an ordinary right-aligned `UserMessageBubble` they read
/// as a wall of words the user never typed and bury the turns around them. So the transcript shows
/// what the handoff *was* — which pull request, which thread, who is in it — and keeps the prompt
/// itself one click away.
///
/// Detection is `PullRequestHandoff.split` on the message's marker line, so an ordinary message
/// that merely talks about a pull request is never mistaken for one. Mirrors `ExitPlanModeCard`'s
/// accent-tinted card, and the iOS remote's `PullRequestHandoffCard` mirrors this.
struct PullRequestHandoffCard: View {
    @Environment(\.appPalette) private var palette
    let handoff: PullRequestHandoff
    /// The prompt below the marker, Markdown.
    let prompt: String
    /// Same verb the user bubble offers, so the handoff can be taken back: delete this and every
    /// later message. `nil` while a turn is running.
    let onRevert: (() -> Void)?

    @State private var expanded = false
    @State private var hovering = false

    init(handoff: PullRequestHandoff, body: String, onRevert: (() -> Void)?) {
        self.handoff = handoff
        self.prompt = body
        self.onRevert = onRevert
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            subtitle
            if expanded, !prompt.isEmpty {
                MarkdownText(markdown: prompt, bodySize: 13)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Neutral rather than accent-tinted: a handoff is context for the turn below it, not a
        // moment of its own. A mid-gray at low opacity reads as near-black over the dark
        // transcript and as the faintest gray over the light one.
        .background(Color.gray.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.gray.opacity(0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }

    /// Title row: what the handoff was, then the pull request it was about. The whole row toggles
    /// the prompt, matching `ExitPlanModeCard` and the tool rows.
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            Text(title)
                .font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
            Text("#\(handoff.number)")
                .font(.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let onRevert {
                Button(action: onRevert) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Revert to here: delete this and all later messages. The agent forgets the "
                    + "reverted turns; your files are left as-is.")
                .opacity(hovering ? 1 : 0)
            }
            if let url = handoff.url.flatMap(URL.init(string:)) {
                Button { NSWorkspace.shared.open(url) } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open #\(handoff.number) in the browser")
            }
            if !prompt.isEmpty {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        // Un-animated: a height-changing disclosure inside the transcript (see ToolCallRow's tap
        // handler for the full rationale).
        .onTapGesture { if !prompt.isEmpty { expanded.toggle() } }
        .help(expanded ? "Hide the prompt" : "Show the prompt")
    }

    /// The one quiet line under the title: the PR's own title, then where the handoff came from —
    /// the thread's file and line, or the branches the work sits between.
    private var subtitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(handoff.title)
                .font(.caption).foregroundStyle(AppTheme.primaryText)
                .lineLimit(2)
            Text(provenance)
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var provenance: String {
        var parts: [String] = []
        if let location = handoff.location, !location.isEmpty { parts.append(location) }
        parts.append("\(handoff.headRef) → \(handoff.baseRef)")
        // Who is being answered matters on a thread handoff; on a whole-PR one the author does.
        if handoff.kind == .reviewThread, !handoff.participants.isEmpty {
            parts.append(handoff.participants.map { "@\($0)" }.joined(separator: ", "))
        } else if let author = handoff.author, !author.isEmpty {
            parts.append("@\(author)")
        }
        return parts.joined(separator: " · ")
    }

    private var title: String {
        switch handoff.kind {
        case .review: "Review this pull request"
        case .addressFeedback: "Address review feedback"
        case .reviewThread: "Review feedback"
        }
    }

    private var symbol: String {
        switch handoff.kind {
        case .review: "eye"
        case .addressFeedback, .reviewThread: "bubble.left.and.bubble.right"
        }
    }
}
