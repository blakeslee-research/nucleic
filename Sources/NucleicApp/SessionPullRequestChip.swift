import SwiftUI
import NucleicCore

/// Compact "#N" pull-request chip shown once a session has an open PR — either persisted on
/// the session (`pullRequestURL`, set the moment `AppStore.openPullRequest` succeeds) or
/// discovered live for its branch via `GitHubService`'s poll. Mirrors `StatusFeedIndicator`'s
/// calm/attention coloring: click opens the in-app PR inspector; GitHub remains available from
/// the secondary-click menu.
struct SessionPullRequestChip: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    @Environment(\.openURL) private var openURL
    @Environment(PanelLayoutStore.self) private var panels

    let session: Session
    let project: Project

    @State private var fetchedSummary: GitHubPullRequest?
    @State private var fetchedPersistedSummary = false
    @State private var showingDetail = false

    private enum PRState { case open, draft, merged, closed, unknown }

    private struct PRInfo {
        let url: URL
        let number: Int?
        let state: PRState
    }

    var body: some View {
        Group {
            if let info = resolvedInfo {
                Button {
                    if info.number == nil {
                        openURL(info.url)
                    } else {
                        showingDetail = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(info.number.map { "#\($0)" } ?? "PR")
                        if let dot = checksTint(info.number) {
                            Circle().fill(dot).frame(width: 6, height: 6)
                        }
                    }
                }
                .buttonStyle(.plain)
                .font(.caption.monospaced())
                .foregroundStyle(tint(for: info.state))
                .help(help(for: info))
                .contextMenu {
                    // The panel is the same view this chip's click puts up as a sheet, docked
                    // beside the chat instead of over it — for reading a PR while working on it
                    // rather than glancing at it. Only offered when we have a number, since
                    // `PullRequestPanel` resolves by number.
                    if info.number != nil {
                        Button("Show in Panel", systemImage: "arrow.triangle.pull") {
                            panels.revealPullRequest()
                        }
                    }
                    Button("Open on GitHub", systemImage: "arrow.up.forward.app") {
                        openURL(info.url)
                    }
                }
                .sheet(isPresented: $showingDetail) {
                    if let number = info.number {
                        PullRequestDetailView(root: project.rootPath, number: number, summary: fetchedSummary)
                    }
                }
            }
        }
        .onAppear { fetchPersistedSummaryIfNeeded() }
    }

    /// Prefers the live-polled PR for this branch (richer state: draft/merged/closed); falls
    /// back to what the session persisted at the moment it was opened, with a neutral tint
    /// since we don't yet know whether it's still open.
    private var resolvedInfo: PRInfo? {
        if let branch = session.branch,
           let live = store.githubPullRequest(forBranch: branch, root: project.rootPath),
           let url = live.htmlURL.flatMap(URL.init(string:)) {
            let state: PRState
            if live.merged == true { state = .merged }
            else if live.draft == true { state = .draft }
            else if live.isOpen { state = .open }
            else { state = .closed }
            return PRInfo(url: url, number: live.number, state: state)
        }
        if let fetchedSummary,
           let url = fetchedSummary.htmlURL.flatMap(URL.init(string:)) {
            let state: PRState
            if fetchedSummary.merged == true { state = .merged }
            else if fetchedSummary.draft == true { state = .draft }
            else if fetchedSummary.isOpen { state = .open }
            else { state = .closed }
            return PRInfo(url: url, number: fetchedSummary.number, state: state)
        }
        guard let urlString = session.pullRequestURL, let url = URL(string: urlString) else { return nil }
        return PRInfo(url: url, number: session.pullRequestNumber, state: .unknown)
    }

    /// Snapshots only retain open PRs. A persisted PR therefore needs one small fetch to learn
    /// that it merged or closed, but never starts a second polling stream for a session row.
    private func fetchPersistedSummaryIfNeeded() {
        guard !fetchedPersistedSummary,
              session.pullRequestNumber != nil,
              !(session.branch.flatMap { store.githubPullRequest(forBranch: $0, root: project.rootPath) } != nil)
        else { return }
        fetchedPersistedSummary = true
        let number = session.pullRequestNumber!
        Task {
            fetchedSummary = try? await store.githubPullRequestSummary(
                root: project.rootPath, number: number)
        }
    }

    private func tint(for state: PRState) -> Color {
        switch state {
        case .open: return palette.success
        case .draft: return .secondary
        case .merged: return palette.accent
        case .closed: return palette.danger
        case .unknown: return .secondary
        }
    }

    /// CI dot color — only rendered once checks have actually been fetched for this PR
    /// (`GitHubProjectSnapshot.checks(forPR:)` returns `nil` until then, distinct from
    /// `.none` meaning "fetched, no CI configured").
    private func checksTint(_ number: Int?) -> Color? {
        guard let number, let summary = store.githubSnapshot(root: project.rootPath)?.checks(forPR: number) else {
            return nil
        }
        switch summary.state {
        case .passing: return palette.success
        case .failing: return palette.danger
        case .pending: return palette.attention
        case .none: return nil
        }
    }

    private func help(for info: PRInfo) -> String {
        switch info.state {
        case .open: return "Pull request is open — click to inspect"
        case .draft: return "Draft pull request — click to inspect"
        case .merged: return "Pull request merged — click to inspect"
        case .closed: return "Pull request closed — click to inspect"
        case .unknown:
            return info.number == nil
                ? "Pull request opened — click to view on GitHub"
                : "Pull request opened — click to inspect"
        }
    }
}
