import NucleicCore
import NucleicProjection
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
///
/// A chat owned by a peer Mac has only a stand-in `Session` and usually no local project; its owner
/// resolves the PR the same way and publishes it in the session facet (`NucleicSessionFacet.pullRequest`). When this Mac has a
/// checkout of the same repo, the full detail opens through this Mac's own GitHub access; otherwise
/// the panel shows the published summary and a link to GitHub. The diff and discussion are never
/// proxied through the owner.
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

    /// The pull request the chat's owner published. Read when the local resolution finds nothing,
    /// which is always the case for a peer's chat: its `Session` is a stand-in built from the
    /// summary, and its project usually isn't on this Mac.
    private var published: NucleicPullRequestFacet? {
        guard let session, store.openProjection?.row.sessionID == session.id else { return nil }
        return store.openProjection?.row.facet?.pullRequest
    }

    var body: some View {
        Group {
            if let project, let resolved {
                PullRequestDetailView(
                    root: project.rootPath, number: resolved.number, summary: resolved.summary,
                    chrome: .panel)
            } else if let published {
                if let root = PullRequestRemoteLink.localRoot(for: published, in: store) {
                    PullRequestDetailView(
                        root: root, number: published.number,
                        summary: store.githubSnapshot(root: root)?.openPullRequests
                            .first { $0.number == published.number },
                        chrome: .panel)
                } else {
                    PublishedPullRequestCard(pullRequest: published)
                }
            } else {
                ContentUnavailableView(
                    "No Pull Request",
                    systemImage: "arrow.triangle.pull",
                    description: Text(
                        session == nil
                            ?"Open a chat to see the pull request it's working on."
                            : "This chat isn't linked to a pull request. Open one from the chat's "
                                + "menu, or start a chat from a pull request in the Version tab."))
            }
        }
        .background(DetailSurface(layer: .inner))
    }
}

/// Joins a pull request a peer published to a project on this Mac.
enum PullRequestRemoteLink {
    /// A local project whose GitHub remote is the published PR's repo, so this Mac can open the
    /// full detail with its own access. Matched on the last poll's repo identity (host plus
    /// `owner/name`, case-insensitively, as GitHub treats them).
    @MainActor
    static func localRoot(for pullRequest: NucleicPullRequestFacet, in store: AppStore) -> String? {
        guard let repo = pullRequest.repo?.lowercased() else { return nil }
        let host = pullRequest.host?.lowercased() ?? "github.com"
        return store.projects.first { project in
            guard let id = store.githubSnapshot(root: project.rootPath)?.repoID else { return false }
            return id.fullName.lowercased() == repo && id.host == host
        }?.rootPath
    }

    /// The published state as the local chips name it.
    static func lifecycle(_ pullRequest: NucleicPullRequestFacet)
        -> PullRequestPresentation.Lifecycle?
    {
        pullRequest.state.flatMap { PullRequestPresentation.Lifecycle(rawValue: $0.capitalized) }
    }
}

/// A peer's pull request when this Mac has no checkout of its repo: what the owner published, and
/// a way to open it on GitHub.
private struct PublishedPullRequestCard: View {
    @Environment(\.appPalette) private var palette
    let pullRequest: NucleicPullRequestFacet

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundStyle(AppTheme.softText)
                Text("#\(pullRequest.number)")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                if let lifecycle = PullRequestRemoteLink.lifecycle(pullRequest) {
                    Text(lifecycle.rawValue)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(PullRequestPresentation.tint(lifecycle, palette: palette))
                        .background(
                            Capsule().fill(
                                PullRequestPresentation.tint(lifecycle, palette: palette)
                                    .opacity(0.15)))
                }
                Spacer(minLength: 0)
            }
            if let title = pullRequest.title {
                Text(title)
                    .font(.body)
                    .textSelection(.enabled)
            }
            if let checks = checksLabel {
                Label(checks.text, systemImage: checks.icon)
                    .font(.caption)
                    .foregroundStyle(checks.tint)
            }
            if let repo = pullRequest.repo {
                Text(repo)
                    .font(.caption.monospaced())
                    .foregroundStyle(AppTheme.softText)
            }
            if let url = pullRequest.url.flatMap(URL.init(string:)) {
                Link(destination: url) {
                    Label("Open on GitHub", systemImage: "arrow.up.right.square")
                }
                .font(.callout)
            }
            Text("This chat runs on another Mac. Add a project for this repository here to review "
                + "and merge from this panel.")
                .font(.caption)
                .foregroundStyle(AppTheme.softText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var checksLabel: (text: String, icon: String, tint: Color)? {
        switch pullRequest.checks {
        case "pass": ("Checks passing", "checkmark.circle.fill", palette.success)
        case "fail": ("Checks failing", "xmark.octagon.fill", palette.danger)
        case "pending": ("Checks running", "clock", AppTheme.softText)
        default: nil
        }
    }
}
