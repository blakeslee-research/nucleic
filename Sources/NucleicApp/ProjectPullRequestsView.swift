import AppKit
import SwiftUI
import NucleicCore

/// Every pull request on one project's repo — open, closed, and merged — as a full page in the
/// detail pane. The Version tab and the project page's PR card both show only what the poll keeps
/// in `GitHubProjectSnapshot` (the open list, and detail for its ten most recent); this is the
/// place to go when you want the history, or a PR that closed last month.
///
/// Three rules shape it:
///
///  1. **The listing is on-demand.** `AppStore.githubListPullRequests(root:state:)` is fetched by
///     this page while it's visible and owned by it — closed/all results are never folded back into
///     the polling snapshot, so leaving the page costs nothing and nothing here ages in the
///     background.
///  2. **The state rules are the Version tab's.** Grouping and the row chip come from
///     `VersionGrouping` over `VersionPRFacts`, so a PR reads the same here as it does in the
///     sidebar rather than growing a second, subtly different vocabulary.
///  3. **Unknown is never "clean".** Checks and reviews exist only for the PRs the poll fetched
///     detail for (the ten most recently updated *open* ones), so most rows — every closed one, and
///     the tail of a long open list — have `nil` for both. `nil` means "not fetched": the chip
///     falls back to what the PR payload alone can say, and the checks pill is simply absent.
struct ProjectPullRequestsView: View {
    let project: Project

    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    /// Which slice of the repo's history to list. `all` is GitHub's own spelling of "no filter";
    /// merged PRs live inside `closed` (GitHub has no merged state), and the row chip is what
    /// separates the two.
    enum Filter: String, CaseIterable, Identifiable {
        case open = "Open"
        case closed = "Closed"
        case all = "All"

        var id: String { rawValue }

        var listState: GitHubPullRequestListState {
            switch self {
            case .open: .open
            case .closed: .closed
            case .all: .all
            }
        }
    }

    @State private var filter: Filter = .open
    @State private var search = ""
    @State private var pulls: [GitHubPullRequest] = []
    @State private var loading = false
    @State private var errorMessage: String?
    /// When the currently-shown listing came back — the header's freshness line. Distinct from the
    /// snapshot's `fetchedAt`, which is the poll's clock, not this page's.
    @State private var fetchedAt: Date?
    /// Bumped by the refresh button so `.task(id:)` re-runs on the same filter.
    @State private var reloadToken = 0
    /// The filter the rows in `pulls` were fetched for. Switching filters empties the list before
    /// the new one lands (closed rows under a "Open" segment would simply be wrong); a *refresh* of
    /// the same filter keeps them, so a failed re-read leaves the last good picture standing.
    @State private var loadedFilter: Filter?
    /// Same guard `PullRequestDetailView` uses: a response from a filter the user has already left
    /// must not overwrite the newer one, even if it lands second.
    @State private var loadGeneration = 0
    /// The branch/PR-number join for "Open Chat" in each row's context menu — same
    /// newest-first, non-archived semantics as the Version tab's session-link state, loaded
    /// alongside the listing rather than per menu-build.
    @State private var sessionLinks: [String: VersionSessionLink] = [:]
    @State private var sessionNumberLinks: [Int: VersionSessionLink] = [:]

    private var root: String { project.rootPath }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                controls
                content
            }
            .padding(32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("\(project.name) — Pull Requests")
        .task(id: loadKey) { await load() }
    }

    /// Re-runs the listing on a filter change and on the refresh button. The root is in the key
    /// too: the page is rebuilt for a different project without leaving the pane.
    private var loadKey: String { "\(root)|\(filter.rawValue)|\(reloadToken)" }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Text(project.name)
                    .font(.system(size: 34, weight: .bold))
                    .lineLimit(1).truncationMode(.middle)
                Text("Pull Requests")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                } label: {
                    Label("New Pull Request…", systemImage: "arrow.triangle.pull")
                }
                .buttonStyle(.bordered)
                // No sessionless path exists yet: `OpenPullRequestSheet` requires a `Session`, and
                // this page has no session context of its own to hand it one. Disabled rather than
                // routing out to a browser — that would make a core verb leave the app.
                .disabled(true)
                .help("Open a pull request from a chat's Git menu or the push suggestion")
                Button {
                    refresh()
                } label: {
                    if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(loading)
                .help("Re-read this repo's pull requests from GitHub")
                Button {
                    store.closeProjectPullRequests()
                } label: {
                    Label("Close Page", systemImage: "xmark")
                }
                .buttonStyle(.bordered)
                .help("Leave the pull-request list")
            }
            Text(headerCaption)
                .font(.caption).foregroundStyle(AppTheme.softText)
                .lineLimit(1).truncationMode(.middle)
        }
    }

    /// Repo identity, how many rows this listing carried, and when it was read. Deliberately
    /// silent about counts while the first fetch is still out — a "0 pull requests" that turns
    /// into 40 a moment later is worse than saying nothing yet.
    private var headerCaption: String {
        var bits: [String] = []
        if let snapshot = store.githubSnapshot(root: root) {
            bits.append(snapshot.repoID.fullName)
        }
        if let fetchedAt {
            bits.append("\(pulls.count) \(filter.rawValue.lowercased()) · read \(githubRelativeTime(fetchedAt))")
        } else if loading {
            bits.append("Reading pull requests…")
        }
        return bits.isEmpty ? root : bits.joined(separator: " · ")
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Show", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption).foregroundStyle(AppTheme.softTextDim)
                TextField("Filter by title, #number, branch, or author", text: $search)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !search.isEmpty {
                    Button {
                        search = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AppTheme.softTextDim)
                    }
                    .buttonStyle(.borderless)
                    .help("Clear the filter")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(AppTheme.surface, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    // MARK: - Body

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            // Same rule as the project page's GitHub band: when GitHub itself is degraded, say so
            // once, above everything, rather than letting an empty list read as "no pull requests".
            if let snapshot = store.githubSnapshot(root: root),
               let notice = GitHubAvailabilityNotice(snapshot.availability) {
                GitHubAvailabilityBanner(notice: notice)
            }
            // A refresh that failed over rows we already have: say the picture is stale rather
            // than either emptying the page or pretending the re-read worked.
            if let errorMessage, !pulls.isEmpty {
                Label("Couldn’t refresh: \(errorMessage)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(palette.attention)
                    .lineLimit(2)
            }
            if loading && pulls.isEmpty {
                ProgressView("Loading pull requests…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if let errorMessage, pulls.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t Load Pull Requests", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") { refresh() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else if pulls.isEmpty {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: "arrow.triangle.pull")
                } description: {
                    Text(emptyMessage)
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else if visibleRows.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if filter == .open {
                // The open list is the one the Version tab's groups describe — "what does this
                // want from me". Closed history has no such question, so it stays a flat recency
                // list rather than being sorted into groups that would all read the same.
                ForEach(VersionGroup.allCases) { group in
                    let rows = visibleRows.filter { $0.group == group }
                    if !rows.isEmpty {
                        section(title: group.title, help: group.help, rows: rows)
                    }
                }
            } else {
                section(title: nil, help: nil, rows: visibleRows)
            }
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .open: "No Open Pull Requests"
        case .closed: "No Closed Pull Requests"
        case .all: "No Pull Requests"
        }
    }

    private var emptyMessage: String {
        switch filter {
        case .open: "Nothing is open on this repo right now."
        case .closed: "Nothing has been closed or merged on this repo yet."
        case .all: "This repo has never had a pull request."
        }
    }

    @ViewBuilder
    private func section(title: String?, help: String?, rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack(spacing: 6) {
                    Text(title.uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("\(rows.count)")
                        .font(.caption)
                        .foregroundStyle(AppTheme.softTextDim)
                }
                .help(help ?? "")
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider() }
                    pullRequestRow(row)
                }
            }
            .background(AppTheme.surface, in: .rect(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }

    // MARK: - Rows

    /// One resolved row: the PR, the scalar facts the shared rules read, and the two things those
    /// rules produced. Built once per render pass rather than inside the row body so grouping and
    /// drawing can't disagree about a PR's chip.
    struct Row: Identifiable {
        var pull: GitHubPullRequest
        var facts: VersionPRFacts
        var group: VersionGroup
        var chip: VersionStateChip

        var id: Int { pull.number }

        var title: String { pull.title.isEmpty ? pull.head.ref : pull.title }

        /// `head → base · #N · author · updated Xm`, with the pieces the payload didn't carry
        /// simply left out.
        @MainActor var caption: String {
            var bits = ["\(pull.head.ref) → \(pull.base.ref)", "#\(pull.number)"]
            if let login = pull.user?.login, !login.isEmpty { bits.append(login) }
            if let updated = pull.updatedAt { bits.append("updated \(githubRelativeTime(updated))") }
            return bits.joined(separator: " · ")
        }

        func matches(_ query: SearchQuery) -> Bool {
            query.isEmpty
                || query.matches(pull.title)
                || query.matches(pull.head.ref)
                || query.matches(pull.base.ref)
                || query.matches("#\(pull.number)")
                || query.matches(pull.user?.login ?? "")
        }
    }

    /// The fetched listing resolved into rows, newest activity first. The service already sorts by
    /// recency, so this preserves the response order rather than imposing a second one.
    private var rows: [Row] {
        let snapshot = store.githubSnapshot(root: root)
        let viewer = store.githubViewerLogin
        return pulls.map { pull in
            // `nil` for everything outside the poll's detail budget — which is most of this list,
            // and always the closed half. Never read as "no checks" / "no reviews".
            let facts = VersionPRFacts(
                pull: pull,
                checks: snapshot?.checks(forPR: pull.number),
                reviews: snapshot?.reviews(forPR: pull.number),
                matchesLocalSession: false)
            return Row(
                pull: pull,
                facts: facts,
                group: VersionGrouping.group(facts, viewer: viewer),
                chip: VersionGrouping.chip(facts))
        }
    }

    private var visibleRows: [Row] {
        let query = SearchQuery(search)
        return query.isEmpty ? rows : rows.filter { $0.matches(query) }
    }

    private func pullRequestRow(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.triangle.pull")
                .font(.callout)
                .foregroundStyle(roleTint(row.chip.role))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                Text(row.caption)
                    .font(.caption).foregroundStyle(AppTheme.softText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            VersionStateChipView(chip: row.chip)
            if VersionGrouping.showsChecksPill(row.facts, chip: row.chip) {
                GitHubChecksPill(summary: row.facts.checks)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            store.openPullRequestDetail(
                root: root, number: row.pull.number, summary: row.pull, from: project.id)
        }
        .help("#\(row.pull.number) \(row.pull.title)")
        .contextMenu {
            if let url = row.pull.htmlURL.flatMap(URL.init(string:)) {
                Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Branch", systemImage: "doc.on.doc") { copy(row.pull.head.ref) }
            Button("Copy Number", systemImage: "number") { copy("#\(row.pull.number)") }
            if let session = session(for: row.pull) {
                Button("Open Chat", systemImage: "bubble.left.and.bubble.right") {
                    store.openSessionID = session.sessionID
                }
            }
        }
    }

    /// Named `roleTint` for the same reason the Version tab's is: `tint` would shadow SwiftUI's own
    /// `View.tint(_:)`.
    private func roleTint(_ role: VersionStateChip.Role) -> Color {
        switch role {
        case .neutral: AppTheme.softText
        case .attention: palette.attention
        case .success: palette.success
        case .danger: palette.danger
        }
    }

    // MARK: - Data

    /// The Version tab's session-link join, reused here: head branch first, non-archived,
    /// newest-first so the first session to claim a branch or PR number wins.
    private static func joinSessions(
        _ sessions: [Session]
    ) -> (links: [String: VersionSessionLink], numberLinks: [Int: VersionSessionLink]) {
        var links: [String: VersionSessionLink] = [:]
        var numberLinks: [Int: VersionSessionLink] = [:]
        for session in sessions where !session.archived {
            guard let branch = session.branch, !branch.isEmpty else { continue }
            let link = VersionSessionLink(
                sessionID: session.id, title: session.title, branch: branch,
                pullRequestNumber: session.pullRequestNumber)
            if links[branch] == nil { links[branch] = link }
            if let number = session.pullRequestNumber, numberLinks[number] == nil {
                numberLinks[number] = link
            }
        }
        return (links, numberLinks)
    }

    /// Head branch first (the durable fact), then the number a session persisted when it opened
    /// the PR — same precedence `VersionPanelView.session(for:state:)` uses.
    private func session(for pull: GitHubPullRequest) -> VersionSessionLink? {
        if let direct = sessionLinks[pull.head.ref] { return direct }
        return sessionNumberLinks[pull.number]
    }

    private func refresh() {
        reloadToken += 1
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        let requested = filter
        if loadedFilter != requested {
            pulls = []
            fetchedAt = nil
        }
        loading = true
        errorMessage = nil
        do {
            async let sessionsTask = store.sessions(for: project.id)
            let listed = try await store.githubListPullRequests(
                root: root, state: requested.listState)
            let sessions = await sessionsTask
            guard !Task.isCancelled, generation == loadGeneration else { return }
            pulls = listed
            loadedFilter = requested
            fetchedAt = Date()
            (sessionLinks, sessionNumberLinks) = Self.joinSessions(sessions)
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            // A failed refresh keeps the rows it already had; the stale-refresh line above them
            // carries the reason. Only an *empty* page escalates to the full error state.
            errorMessage = error.localizedDescription
        }
        guard generation == loadGeneration else { return }
        loading = false
    }

    private func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
