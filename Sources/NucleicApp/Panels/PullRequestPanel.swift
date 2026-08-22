import NucleicCore
import SwiftUI

/// The open chat's pull request, docked beside it — the chat-side half of a chat↔PR link.
///
/// Hosts the same `PullRequestDetailView` the Version tab's page and the chip's sheet do, in
/// `.panel` chrome (see `PullRequestDetailView.Chrome`). Everything a PR affords is therefore
/// here: the diff, the discussion, review, merge — without leaving the chat that's working on it.
///
/// Which PR is `PullRequestChatLinks.pullRequest(for:live:)` — the one resolver behind this panel,
/// the header above it, and `SessionPullRequestChip`, so no two of them can name different pull
/// requests for the same chat. Unlike the chip, the *number* is all this panel needs —
/// `PullRequestDetailView` does its own fetch from there.
struct PullRequestPanel: View {
    @Environment(AppStore.self) private var store
    let session: Session?

    private var project: Project? {
        session.flatMap { store.project($0.projectID) }
    }

    /// The pull request this chat is on, if any — `PullRequestChatLinks.pullRequest(for:live:)`,
    /// the exact reverse of the join the PR viewer's Chats section runs, so the two can never
    /// disagree about whether this chat and that PR are linked.
    private var resolved: (number: Int, summary: GitHubPullRequest?)? {
        guard let project else { return nil }
        return PullRequestChatLinks.pullRequest(for: session) {
            store.githubPullRequest(forBranch: $0, root: project.rootPath)
        }
    }

    var body: some View {
        Group {
            if let project, let resolved {
                PullRequestDetailView(
                    root: project.rootPath, number: resolved.number, summary: resolved.summary,
                    chrome: .panel)
            } else {
                ContentUnavailableView(
                    "No Pull Request",
                    systemImage: "arrow.triangle.pull",
                    description: Text(
                        session == nil
                            ? "Open a chat to see the pull request it's working on."
                            : "This chat isn't linked to a pull request. Open one from the chat's "
                                + "menu, or start a chat from a pull request in the Version tab."))
            }
        }
        .background(DetailSurface(layer: .inner))
    }
}
