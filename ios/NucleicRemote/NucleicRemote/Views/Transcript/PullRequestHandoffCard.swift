import SwiftUI
import HydrangeaProtocol

/// Pretty rendering of a prompt Nucleic sent *for* the user when it handed a pull request to a chat
/// — the phone echo of the Mac's `PullRequestHandoffCard`. Those prompts are generated and long (a
/// file manifest, a thread's worth of quoted comments); as an ordinary user bubble they read as a
/// wall of words the user never typed. So the card names what was handed over — which pull request,
/// which thread, who is in it — and keeps the prompt one tap away.
///
/// Detection is `PullRequestHandoff.split` on the message's marker line, so a message that merely
/// talks about a pull request is never mistaken for one.
struct PullRequestHandoffCard: View {
    let handoff: PullRequestHandoff
    /// The prompt below the marker, Markdown.
    let prompt: String

    @State private var expanded = false

    private var accent: Color { Palette.accent }

    init(handoff: PullRequestHandoff, body: String) {
        self.handoff = handoff
        self.prompt = body
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            subtitle
            if expanded, !prompt.isEmpty {
                MarkdownText(markdown: prompt)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Neutral rather than accent-tinted, matching the Mac card: a mid-gray at low opacity reads
        // as near-black over the dark transcript and as the faintest gray over the light one.
        .background(Color.gray.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.gray.opacity(0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // The whole card is the disclosure target — a chevron-sized tap area is too small here.
        .contentShape(Rectangle())
        .onTapGesture { if !prompt.isEmpty { expanded.toggle() } }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.caption).foregroundStyle(accent).frame(width: 15)
            Text(title)
                .font(.callout.weight(.medium))
            Text("#\(handoff.number)")
                .font(.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !prompt.isEmpty {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// The one quiet line under the title: the PR's own title, then where the handoff came from —
    /// the thread's file and line, or the branches the work sits between.
    private var subtitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(handoff.title)
                .font(.caption).foregroundStyle(Palette.primaryText)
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
