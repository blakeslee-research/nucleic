import NucleicCore
import SwiftUI

/// The open chat's pull request, docked beside it — the chat-side half of a chat↔PR link.
///
/// Hosts the same `PullRequestDetailView` the Version tab's page and the chip's sheet do, in
/// `.panel` chrome (see `PullRequestDetailView.Chrome`). Everything a PR affords is therefore
/// here: the diff, the discussion, review, merge — without leaving the chat that's working on it.
///
/// Which PR is resolved the same way `SessionPullRequestChip` resolves it, and for the same
/// reason: a chat's branch may have a live PR that was opened outside Nucleic and never persisted
/// on the session, so the live branch lookup has to be tried before falling back to what was
/// stored. Unlike the chip, the *number* is all this panel needs — `PullRequestDetailView` does
/// its own fetch from there.
struct PullRequestPanel: View {
    @Environment(AppStore.self) private var store
    let session: Session?

    private var project: Project? {
        session.flatMap { store.project($0.projectID) }
    }

    /// The pull request this chat is on, if any. The live branch lookup wins because it knows the
    /// current state; the persisted number is what keeps the link when the PR has since closed
    /// (snapshots only retain open ones) or when the chat sits on its own branch and merges into
    /// the PR's head.
    private var resolved: (number: Int, summary: GitHubPullRequest?)? {
        guard let session, let project else { return nil }
        if let branch = session.branch,
           let live = store.githubPullRequest(forBranch: branch, root: project.rootPath) {
            return (live.number, live)
        }
        if let number = session.pullRequestNumber { return (number, nil) }
        return nil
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
