import AppKit
import SwiftUI
import NucleicCore

// The sidebar's **Version** tab (see `SidebarMode`): every project's git picture in one column —
// what's waiting on you, what came back to you, what's ready to land, and what's merely in flight,
// over the local branch list underneath — folded to the default branch plus whatever has been
// worked on in the last day, and opened on request (`VersionBranchFold`).
//
// Two rules shape the whole file:
//
//  1. **A repo without GitHub is a first-class citizen.** The tab's floor is the local branch
//     list, which needs nothing but a checkout. A project only grows pull-request groups when
//     `AppStore.githubSnapshots` actually has a snapshot for its root (which is exactly "this
//     remote is github.com"), and an availability problem is voiced *only* through
//     `GitHubAvailabilityBanner`, on those roots alone. No empty "Pull Requests" header, no
//     standing "connect GitHub" nag on a Gitea or remote-less checkout.
//
//  2. **The state logic is pure.** Grouping and chip derivation live in `VersionGrouping` over the
//     scalar `VersionPRFacts`, not in a view body — the view only decides what to draw. That keeps
//     the interesting half testable without a `GitHubPullRequest` (which is `Decodable`-only and
//     has no public memberwise init) and lets `RootView` reuse the same rule for the tab badge.
//     The grouping half of that lives in `NucleicCore/Git/VersionGrouping.swift`, because
//     `AppStore` computes the badge from it; the chip half — the part that needs a glyph and a
//     role — stays here.
//
// Like the other tabs, this one owns the whole column and emits ordinary List rows into its own
// carousel list (`RootView.tabList(_:)`) — never its own ScrollView — and prefixes every row
// identity with `version` so nothing collides with the Sessions or Control rows beside it.

// MARK: - Row state chip

/// The single composite state mark a row carries. One chip per row, never a row of competing
/// badges — the group header already says what the PR wants, and the checks pill (when shown) adds
/// the count. `role` is palette-free so the rules stay testable without an `AppPalette`.
struct VersionStateChip: Equatable, Sendable {
    enum Role: String, Sendable { case neutral, attention, success, danger }
    /// Which of `chip()`'s precedence branches produced this chip. Compared instead of `title` by
    /// `showsChecksPill`, so suppression logic doesn't depend on display text staying in sync with
    /// the rule that generated it.
    enum Kind: String, Sendable { case merged, draft, conflicts, changesRequested, checksFailing, approved, needsReview }

    var title: String
    var icon: String
    var role: Role
    var kind: Kind
}

/// The Version tab's chip rules. The grouping half of `VersionGrouping` lives in NucleicCore, where
/// `AppStore` can reach it for the sidebar badge; these two need a glyph and a role, which nothing
/// outside the app has any use for.
extension VersionGrouping {
    /// The one composite chip for a row. Precedence — merged, draft, conflicts, changes requested,
    /// checks failing, approved, then plain "Needs review". A blocking human verdict outranks CI
    /// (a red build on a PR someone already sent back is the smaller news), and draft outranks both
    /// because nothing else is actionable until it's marked ready.
    static func chip(_ facts: VersionPRFacts) -> VersionStateChip {
        if facts.isMerged {
            return VersionStateChip(
                title: "Merged", icon: "arrow.triangle.merge", role: .neutral, kind: .merged)
        }
        if facts.isDraft {
            return VersionStateChip(
                title: "Draft", icon: "circle.dotted", role: .neutral, kind: .draft)
        }
        if facts.hasConflicts {
            return VersionStateChip(
                title: "Conflicts", icon: "exclamationmark.triangle.fill", role: .danger,
                kind: .conflicts)
        }
        if facts.changesRequested {
            // Attention, not danger: this is feedback to act on, not a broken build or a conflict
            // — the softer of the two "returned to you" reasons.
            return VersionStateChip(
                title: "Changes requested", icon: "exclamationmark.bubble.fill", role: .attention,
                kind: .changesRequested)
        }
        if facts.checksFailing {
            return VersionStateChip(
                title: "Checks failing", icon: "xmark.circle.fill", role: .danger,
                kind: .checksFailing)
        }
        if facts.isApproved {
            return VersionStateChip(
                title: "Approved", icon: "checkmark.seal.fill", role: .success, kind: .approved)
        }
        return VersionStateChip(title: "Needs review", icon: "eye", role: .neutral, kind: .needsReview)
    }

    /// Whether the row should also carry `GitHubChecksPill`. Suppressed when the chip already *is*
    /// the CI verdict, so a failing build is stated once rather than twice.
    static func showsChecksPill(_ facts: VersionPRFacts, chip: VersionStateChip) -> Bool {
        guard facts.checks != nil else { return false }
        return chip.kind != .checksFailing
    }
}

// MARK: - Row models

/// A session that has a branch checked out, joined to a pull request by branch name (or by the
/// number the session persisted when it opened one).
struct VersionSessionLink: Equatable, Sendable {
    var sessionID: SessionID
    var title: String
    var branch: String
    var pullRequestNumber: Int?
}

/// The per-project facts that only git and the session store know — loaded asynchronously, unlike
/// the GitHub snapshot the store polls for us.
struct VersionProjectLocalState: Equatable, Sendable {
    /// Local branch names, most recently committed-to first (`AppStore.branchTips(in:)`).
    /// The order matters: it's what `VersionBranchFold` folds against.
    var branches: [String] = []
    /// When each branch's tip commit landed, from the same read. Half of the fold's activity
    /// signal (pull-request updates are the other half, and come from the GitHub snapshot);
    /// a branch missing here is one whose date git didn't give us.
    var lastCommits: [String: Date] = [:]
    /// Sessions with a branch, keyed by branch name; the most recently updated session wins a
    /// branch two chats share.
    var links: [String: VersionSessionLink] = [:]
    /// The same sessions keyed by the PR number they persisted when they opened one — same
    /// newest-first precedence as `links`, so the two dictionaries never disagree about which
    /// session wins. Lets a PR whose head branch was renamed still join back to its chat.
    var numberLinks: [Int: VersionSessionLink] = [:]
    var defaultBranch: String = ""
    /// The checkout's forge identity, fetched alongside branches/sessions — `nil` for a remote-less
    /// checkout, and read only when there's no GitHub snapshot (see `projectCaption`).
    var forgeRepoID: ForgeRepoID? = nil
}

/// One pull-request row, resolved down to exactly what the view draws.
struct VersionPRRow: Identifiable {
    var root: String
    var pull: GitHubPullRequest
    var facts: VersionPRFacts
    var group: VersionGroup
    var chip: VersionStateChip
    /// The local session on this PR's head branch, when there is one.
    var session: VersionSessionLink?

    var id: String { "version.pr.\(root).\(pull.number)" }

    /// The session's title when a local chat owns this branch — that's the name the user thinks in
    /// — otherwise the PR's own title, falling back to the head branch for a title-less PR.
    var title: String {
        if let session, !session.title.isEmpty { return session.title }
        return pull.title.isEmpty ? pull.head.ref : pull.title
    }

    var caption: String { "\(pull.head.ref) → \(pull.base.ref) · #\(pull.number)" }

    func matches(_ query: SearchQuery) -> Bool {
        query.isEmpty
            || query.matches(title)
            || query.matches(pull.title)
            || query.matches(pull.head.ref)
            || query.matches(pull.base.ref)
            || query.matches("#\(pull.number)")
    }
}

/// A pull-request row repeated in the Version tab's cross-project attention feed. It carries the
/// project name because, unlike the rows below each project header, it has no local context.
private struct VersionAttentionRow: Identifiable {
    var projectName: String
    var pullRequest: VersionPRRow

    var id: String { "version.attention.\(pullRequest.root).\(pullRequest.pull.number)" }
}

/// One local-branch row. Present for every checkout, GitHub or not — this is the tab's floor.
struct VersionBranchRow: Identifiable {
    var root: String
    /// The project this branch lives in — what the row's Delete action needs to reach git.
    var projectID: ProjectID
    var name: String
    var isDefault: Bool
    var session: VersionSessionLink?

    var id: String { "version.br.\(root).\(name)" }

    func matches(_ query: SearchQuery) -> Bool {
        query.isEmpty || query.matches(name) || query.matches(session?.title ?? "")
    }
}

/// How the branch list folds. Pure, like the grouping rules above, so the collapsed head can be
/// checked without a checkout.
///
/// A long-lived repo accumulates dozens of branches nobody is thinking about, and the tab's whole
/// job is to show what's live — so the list arrives collapsed and opens on request.
enum VersionBranchFold {
    /// Rows a collapsed list shows at most: the default branch plus five recently-active branches.
    static let collapsedLimit = 6

    /// How recent a branch's last activity has to be to survive the fold. A day is the span the
    /// list is trying to answer for — "what am I working on" — and it forgives an overnight gap.
    static let activityWindow: TimeInterval = 24 * 60 * 60

    /// Default branch first, then git's recency order untouched.
    ///
    /// The default is lifted out of the list rather than sorted against it: it anchors the section
    /// (it's what every new worktree branches from), and on a repo where all the work happens on
    /// side branches its own commit date would otherwise bury it past the fold.
    static func order(_ recencyOrdered: [String], defaultBranch: String) -> [String] {
        guard recencyOrdered.contains(defaultBranch) else { return recencyOrdered }
        return [defaultBranch] + recencyOrdered.filter { $0 != defaultBranch }
    }
}

extension VersionBranchFold {
    /// What a collapsed list shows, given each branch's last activity: the default branch, which is
    /// always the section's anchor however stale it is, then every branch touched inside
    /// `activityWindow` in the order handed in, capped at `collapsedLimit`.
    ///
    /// A count alone was the wrong rule. "The five most recent" is five branches whether or not
    /// anyone has touched the repo this month, so a checkout left alone for a week still opened on
    /// a list of branches presented as live work. Keying on recency instead means a quiet repo
    /// collapses to its default branch and nothing else, and a busy one still stops at six rows.
    ///
    /// `lastActivity` is a branch name → the newest of its tip commit and any pull-request update on
    /// it; a branch missing from it has no activity we can date, which is never "recent".
    static func collapsedHead(
        _ ordered: [String],
        defaultBranch: String,
        lastActivity: [String: Date],
        now: Date
    ) -> [String] {
        let cutoff = now.addingTimeInterval(-activityWindow)
        var head: [String] = []
        for name in ordered {
            guard head.count < collapsedLimit else { break }
            if name == defaultBranch {
                head.append(name)
            } else if let at = lastActivity[name], at >= cutoff {
                head.append(name)
            }
        }
        // A checkout that doesn't have its default branch and hasn't been touched today would
        // otherwise collapse to nothing under a header counting branches — keep its newest.
        if head.isEmpty, let newest = ordered.first { head = [newest] }
        return head
    }
}

// MARK: - The tab

struct VersionPanelView: View {
    /// The sidebar omnisearch query. Filters rows by branch name, PR title, PR number, and the
    /// title of the session on a branch; a project whose *name* matches keeps all of its rows.
    var query: String = ""

    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// Only used to dock the Pull Request panel on a chat this tab just started for a PR.
    @Environment(PanelLayoutStore.self) private var panels

    /// Branch + session joins per project. Async (git and the session store), so it lands a beat
    /// after the GitHub snapshot the store already has.
    @State private var localState: [ProjectID: VersionProjectLocalState] = [:]
    /// Bumped by the refresh button to re-run the async join alongside the GitHub refresh.
    @State private var reloadToken = 0
    @State private var refreshing = false
    /// Bumped at the start of every `reloadLocalState()` and re-checked immediately before
    /// `localState` is assigned — same guard `ProjectPullRequestsView.load()` uses, so a slow join
    /// that's already been superseded by a newer one can never clobber it landing second.
    @State private var loadGeneration = 0
    /// Roots whose branch list the user has opened past `VersionBranchFold.collapsedLimit`.
    /// Absent means collapsed, so every project starts folded and nothing ever folds itself back.
    @State private var expandedBranches: Set<String> = []
    /// Like Sessions ▸ Recent, the cross-project attention feed starts open and can be folded
    /// without changing the per-project PR lists below it.
    @State private var attentionExpanded = true

    var body: some View {
        headerRow
        if store.sidebarProjects.isEmpty {
            note("empty", "No projects yet. Add one and its branches and pull requests "
                + "appear here.")
        } else {
            needsAttentionSection
            ForEach(store.sidebarProjects, id: \.rowID) { project in
                projectSection(project)
            }
        }
    }

    // MARK: Header

    private var headerRow: some View {
        SidebarPaneHeader(icon: "arrow.triangle.branch", summary: headerSummary) { refreshButton }
            .sidebarPlainRow()
            .id("version.header")
            // Hung on the header alone — on the section group every project row would carry its
            // own copy of the load.
            .task(id: reloadKey) { await reloadLocalState() }
    }

    /// One honest line: PR counts only when some project actually is a GitHub repo, otherwise the
    /// branch-level truth. "No open pull requests" on a machine with no GitHub repo would be a
    /// claim about a thing that doesn't exist here.
    private var headerSummary: String {
        let locals = localProjects
        guard !locals.isEmpty else {
            return store.sidebarProjects.isEmpty ? "No projects" : "No local repositories"
        }
        let snapshots = locals.compactMap { store.githubSnapshot(root: $0.project.rootPath) }
        guard !snapshots.isEmpty else {
            return "Branches in \(locals.count) project\(locals.count == 1 ? "" : "s")"
        }
        let open = snapshots.reduce(0) { $0 + $1.openPullRequests.count }
        var bits = ["\(open) open PR\(open == 1 ? "" : "s")"]
        let needs = Self.needsAttentionCount(store)
        if needs > 0 { bits.append("\(needs) need\(needs == 1 ? "s" : "") you") }
        if let newest = snapshots.map(\.fetchedAt).max() {
            bits.append("updated \(githubRelativeTime(newest))")
        }
        return bits.joined(separator: " · ")
    }

    @ViewBuilder
    private var refreshButton: some View {
        Button {
            refresh()
        } label: {
            if refreshing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .buttonStyle(.borderless).font(.caption).controlSize(.small)
        .disabled(refreshing)
        .help("Re-read every project's branches and pull requests now")
    }

    // MARK: Sections

    /// The Version tab's analogue of Sessions ▸ Recent: active PRs from every local GitHub
    /// checkout that have a clear next action. They deliberately remain in their normal project
    /// groups too; the top block is a cross-project inbox, not a different source of truth.
    ///
    /// Shown whenever some project actually is a GitHub repo, empty or not. It used to disappear
    /// with its rows, which made an empty inbox indistinguishable from a broken one — the section
    /// simply wasn't there, and nothing on screen said whether that meant "you're clear" or "this
    /// never ran". An empty state here is not the nag rule 1 forbids: it appears only on machines
    /// that have a GitHub root, and it says something true about one.
    @ViewBuilder
    private var needsAttentionSection: some View {
        let q = SearchQuery(query)
        let allRows = attentionRows()
        let rows = q.isEmpty ? allRows : allRows.filter {
            q.matches($0.projectName) || $0.pullRequest.matches(q)
        }
        if !allRows.isEmpty || hasGitHubProject {
            // A search is an explicit request to see matching PRs, just as it opens Sessions ▸ Recent.
            let showingRows = attentionExpanded || !q.isEmpty
            Button {
                withAnimation(.easeInOut(duration: 0.22)) { attentionExpanded.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Needs Attention")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                            .textCase(nil)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.softTextDim)
                            .rotationEffect(.degrees(showingRows ? 90 : 0))
                        Spacer(minLength: 0)
                    }
                    Text(attentionSummary(allRows))
                        .font(.caption)
                        .foregroundStyle(AppTheme.softText)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 6).padding(.bottom, 6)
            .sidebarPlainRow()
            .id("version.attention.header")
            if showingRows {
                if rows.isEmpty {
                    sectionRow("attention.empty") {
                        Text(attentionEmptyText(searching: !q.isEmpty))
                            .font(.caption).foregroundStyle(AppTheme.softText)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 4)
                    }
                } else {
                    ForEach(rows) { row in
                        pullRequestRow(row.pullRequest, projectName: row.projectName)
                            .transition(.opacity)
                    }
                }
            }
            Rectangle()
                .fill(AppTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .sidebarPlainRow()
                .id("version.attention.divider")
        }
    }

    @ViewBuilder
    private func projectSection(_ project: ProjectSummary) -> some View {
        let q = SearchQuery(query)
        if project.isRemote {
            // A peer Mac's project has no checkout on this machine, so there is no git state to
            // show — say where it lives rather than rendering an empty, broken-looking section.
            if q.isEmpty || q.matches(project.name) {
                projectHeaderRow(
                    project,
                    caption: "Synced from \(project.hostLabel ?? "another Mac")")
            }
        } else if let full = store.project(project.id) {
            localSection(project, full, q)
        }
    }

    @ViewBuilder
    private func localSection(
        _ project: ProjectSummary, _ full: Project, _ q: SearchQuery
    ) -> some View {
        let root = full.rootPath
        // A snapshot exists only for a root whose remote resolved to github.com, so its presence —
        // and nothing else — is what grows the pull-request half of the section.
        let snapshot = store.githubSnapshot(root: root)
        let state = localState[project.id]
        // Matching the project's own name keeps its whole section, so a search can be used to
        // isolate one repo rather than only to find one branch.
        let wholeProject = !q.isEmpty && q.matches(project.name)
        let prs = pullRequestRows(root: root, snapshot: snapshot, state: state)
            .filter { wholeProject || $0.matches(q) }
        let branches = branchRows(root: root, project: full, state: state)
            .filter { wholeProject || $0.matches(q) }
        if q.isEmpty || !prs.isEmpty || !branches.isEmpty {
            projectHeaderRow(project, caption: projectCaption(snapshot: snapshot, state: state))
            if let snapshot, let notice = GitHubAvailabilityNotice(snapshot.availability) {
                sectionRow("banner-\(root)") {
                    GitHubAvailabilityBanner(notice: notice).padding(.top, 4)
                }
            }
            ForEach(VersionGroup.allCases) { group in
                let rows = prs.filter { $0.group == group }
                if !rows.isEmpty {
                    groupTitle(
                        root: root, id: group.rawValue, title: group.title,
                        count: rows.count, help: group.help)
                    ForEach(rows) { pullRequestRow($0) }
                }
            }
            if !branches.isEmpty {
                // A search overrides the fold entirely, the same way the Sessions tab's per-project
                // collapse does: a query is a request to see the matches, not a subset of them.
                let head = q.isEmpty
                    ? Set(VersionBranchFold.collapsedHead(
                        branches.map(\.name),
                        defaultBranch: branches.first(where: \.isDefault)?.name ?? "",
                        lastActivity: branchActivity(state: state, snapshot: snapshot),
                        now: Date()))
                    : []
                // `collapsedHead` walks `branches` in order, so filtering by it keeps that order.
                let collapsed = q.isEmpty && !expandedBranches.contains(root)
                let shown = collapsed ? branches.filter { head.contains($0.name) } : branches
                let foldable = q.isEmpty && head.count < branches.count
                groupTitle(
                    root: root, id: "branches", title: "Local branches", count: branches.count,
                    help: "Every branch in this checkout, default first then most recently changed"
                ) {
                    // An opened list can run past a screenful, which puts the footer's "Show less"
                    // below the fold it would undo. The header is the one row that stays in view,
                    // so it carries the way back — and only while there is something to close.
                    if foldable, !collapsed { branchCollapseButton(root: root) }
                }
                ForEach(shown) { branchRow($0) }
                if foldable {
                    branchFoldToggle(
                        root: root, hidden: branches.count - shown.count, collapsed: collapsed)
                }
            }
            if q.isEmpty, prs.isEmpty, branches.isEmpty {
                note(
                    "loading-\(root)",
                    state == nil ? "Reading branches…" : "No branches in this checkout yet.")
            }
        }
    }

    /// The project header's second line: the repo identity and how fresh the picture is, for a
    /// GitHub root. A non-GitHub checkout with a resolved forge identity (Gitea, GitLab, …) gets a
    /// quiet `owner/repo · host` line instead — no nagging, no CTA, just the same fact a GitHub
    /// root shows. A checkout with no remote at all still gets nothing to say.
    private func projectCaption(
        snapshot: GitHubProjectSnapshot?, state: VersionProjectLocalState?
    ) -> String? {
        if let snapshot {
            return "\(snapshot.repoID.fullName) · updated \(githubRelativeTime(snapshot.fetchedAt))"
        }
        guard let id = state?.forgeRepoID, !id.kind.supportsGitHubAPI else { return nil }
        return "\(id.fullName) · \(id.host)"
    }

    // MARK: Row construction

    /// The open pull requests for a root, resolved into rows. Empty (so the whole PR half of the
    /// section disappears) when the root isn't a GitHub repo.
    private func pullRequestRows(
        root: String, snapshot: GitHubProjectSnapshot?, state: VersionProjectLocalState?
    ) -> [VersionPRRow] {
        guard let snapshot else { return [] }
        let viewer = store.githubViewerLogin
        return snapshot.openPullRequests.map { pull in
            let session = session(for: pull, state: state)
            let facts = VersionPRFacts(
                pull: pull,
                checks: snapshot.checks(forPR: pull.number),
                reviews: snapshot.reviews(forPR: pull.number),
                matchesLocalSession: session != nil)
            return VersionPRRow(
                root: root, pull: pull, facts: facts,
                group: VersionGrouping.group(facts, viewer: viewer),
                chip: VersionGrouping.chip(facts),
                session: session)
        }
    }

    /// Cross-project PRs with an actionable state. `localState` joins the row back to its chat
    /// when available; loading it later enriches this row exactly as it enriches the project list.
    private func attentionRows() -> [VersionAttentionRow] {
        let viewer = store.githubViewerLogin
        return store.sidebarProjects.flatMap { project -> [VersionAttentionRow] in
            guard !project.isRemote,
                  let full = store.project(project.id),
                  let snapshot = store.githubSnapshot(root: full.rootPath)
            else { return [] }
            let rows = pullRequestRows(
                root: full.rootPath, snapshot: snapshot, state: localState[project.id])
                .filter { VersionGrouping.requiresAttention($0.facts, viewer: viewer) }
            return rows.map { VersionAttentionRow(projectName: project.name, pullRequest: $0) }
        }
        // Keep the same action priority as the project groups, then GitHub's freshness signal.
        // Without this pass a cross-project inbox would be ordered by project name, which is not
        // a meaningful order for work that needs a response.
        .sorted { lhs, rhs in
            let leftPriority = VersionGroup.allCases.firstIndex(of: lhs.pullRequest.group) ?? .max
            let rightPriority = VersionGroup.allCases.firstIndex(of: rhs.pullRequest.group) ?? .max
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            return (lhs.pullRequest.pull.updatedAt ?? .distantPast)
                > (rhs.pullRequest.pull.updatedAt ?? .distantPast)
        }
    }

    private func attentionSummary(_ rows: [VersionAttentionRow]) -> String {
        guard !rows.isEmpty else {
            // "0 pull requests in 0 projects" is arithmetic, not news. Say the state instead.
            return store.githubViewerLogin == nil ? "GitHub account not resolved" : "You're all clear"
        }
        let projects = Set(rows.map(\.projectName)).count
        let requestWord = rows.count == 1 ? "pull request" : "pull requests"
        let projectWord = projects == 1 ? "project" : "projects"
        return "\(rows.count) \(requestWord) in \(projects) \(projectWord)"
    }

    /// Why the block is empty. The signed-out case is the one worth naming: every rule that puts a
    /// PR here — review requested, assigned to you, returned to you — is keyed on the viewer's
    /// login, so with no login resolved the inbox is empty by construction rather than by fact,
    /// and saying "you're all clear" would be a claim the app can't make.
    private func attentionEmptyText(searching: Bool) -> String {
        if searching { return "No matching pull requests need attention." }
        if store.githubViewerLogin == nil {
            return "Sign in to GitHub in Settings ▸ Git to see the pull requests waiting on you."
        }
        return "Nothing is waiting on you right now."
    }

    /// Whether any project on this machine is a GitHub checkout — a snapshot existing is exactly
    /// that (see rule 1 at the top of this file), and it's what decides whether the attention block
    /// has anything it could ever say.
    private var hasGitHubProject: Bool {
        localProjects.contains { store.githubSnapshot(root: $0.project.rootPath) != nil }
    }

    /// Join a PR back to the chat that produced it: head branch first (the durable fact, and the
    /// same exact-match rule `GitHubProjectSnapshot.pullRequest(forBranch:)` uses), then the number
    /// a session persisted when it opened the PR — which survives a branch rename. Both maps carry
    /// the same newest-first precedence (see `reloadLocalState`), so this is deterministic rather
    /// than an arbitrary pick from `Dictionary`'s unordered storage.
    private func session(
        for pull: GitHubPullRequest, state: VersionProjectLocalState?
    ) -> VersionSessionLink? {
        guard let state else { return nil }
        if let direct = state.links[pull.head.ref] { return direct }
        return state.numberLinks[pull.number]
    }

    /// Local branches, default first then most recently changed (`VersionBranchFold.order`). The
    /// floor of the tab: available from git alone, so a checkout with no forge at all still has
    /// something true to show.
    ///
    /// Deliberately no ahead/behind counts — `AppStore.branchTips(in:)` reads names and commit
    /// dates only, and a per-branch upstream walk is not something to run on every sidebar
    /// render. An "Unpushed" group would be a claim this data can't support.
    private func branchRows(
        root: String, project: Project, state: VersionProjectLocalState?
    ) -> [VersionBranchRow] {
        guard let state, !state.branches.isEmpty else { return [] }
        let fallback = project.defaultBranch.value
        let defaultBranch = state.defaultBranch.isEmpty ? fallback : state.defaultBranch
        return VersionBranchFold.order(state.branches, defaultBranch: defaultBranch)
            .map {
                VersionBranchRow(
                    root: root, projectID: project.id, name: $0, isDefault: $0 == defaultBranch,
                    session: state.links[$0])
            }
    }

    /// When each branch was last touched, for `VersionBranchFold.collapsedHead`: the newer of its
    /// tip commit and the last update to an open pull request whose head is that branch.
    ///
    /// A PR counts because review traffic is work on a branch as much as a push is — a branch
    /// someone re-reviewed this morning is live even if nobody has committed to it since. Only the
    /// snapshot's *open* PRs are available here, which is the right set anyway: activity on a
    /// merged or closed PR isn't a reason to keep its branch in front of you.
    private func branchActivity(
        state: VersionProjectLocalState?, snapshot: GitHubProjectSnapshot?
    ) -> [String: Date] {
        var activity = state?.lastCommits ?? [:]
        for pull in snapshot?.openPullRequests ?? [] {
            guard let updated = pull.updatedAt else { continue }
            if let known = activity[pull.head.ref], known >= updated { continue }
            activity[pull.head.ref] = updated
        }
        return activity
    }

    // MARK: Rows

    private func projectHeaderRow(_ project: ProjectSummary, caption: String?) -> some View {
        sectionRow("project-\(project.rowID)") {
            HStack(alignment: .bottom, spacing: 4) {
                projectHeaderButton(project, caption: caption)
                // Only a GitHub root can answer "every pull request" — the browser page lists
                // through the GitHub API, and a snapshot existing is exactly "this remote is
                // github.com" (see rule 1 at the top of this file).
                if hasGitHub(project) { allPullRequestsButton(project) }
            }
            .contextMenu {
                if hasGitHub(project) {
                    Button("All Pull Requests", systemImage: "arrow.triangle.pull") {
                        store.openProjectPullRequests(project.id)
                    }
                }
                Button("Open Project", systemImage: "folder") { store.openProject(project.id) }
            }
        }
    }

    /// Whether this project's checkout resolved to a github.com remote — a peer Mac's project has
    /// no checkout here at all, so it never qualifies.
    private func hasGitHub(_ project: ProjectSummary) -> Bool {
        guard !project.isRemote, let full = store.project(project.id) else { return false }
        return store.githubSnapshot(root: full.rootPath) != nil
    }

    /// The sidebar's way into the full pull-request page: open, closed, and merged, which this tab
    /// deliberately doesn't carry (it shows the poll's open snapshot only).
    private func allPullRequestsButton(_ project: ProjectSummary) -> some View {
        Button {
            store.openProjectPullRequests(project.id)
        } label: {
            Image(systemName: "arrow.triangle.pull")
        }
        .buttonStyle(.borderless).font(.caption).controlSize(.small)
        .foregroundStyle(AppTheme.softText)
        .padding(.bottom, 2)
        .help("All pull requests for \(project.name) — open, closed, and merged")
    }

    private func projectHeaderButton(_ project: ProjectSummary, caption: String?) -> some View {
        Button {
            store.openProject(project.id)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(project.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                        .lineLimit(1)
                    // Same globe the Sessions tab's project header uses for a peer Mac's
                    // project — the one mark that separates it from a local one.
                    if project.isRemote {
                        Image(systemName: "globe")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AppTheme.softText)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.softTextDim)
                    Spacer(minLength: 0)
                }
                if let caption {
                    Text(caption)
                        .font(.caption2).foregroundStyle(AppTheme.softText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 12).padding(.bottom, 2)
        .help("Open \(project.name)")
    }

    private func pullRequestRow(_ item: VersionPRRow, projectName: String? = nil) -> some View {
        // Annotated so the name resolves to the selection property rather than the same-named
        // `openPullRequestDetail(root:number:summary:)` intent below.
        let selection: AppStore.PullRequestSelection? = store.openPullRequestDetail
        let selected = selection?.root == item.root && selection?.number == item.pull.number
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.triangle.pull")
                .font(.caption)
                .foregroundStyle(roleTint(item.chip.role))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.callout).lineLimit(1)
                HStack(spacing: 4) {
                    Text(projectName.map { "\(item.caption) · \($0)" } ?? item.caption)
                        .font(.caption2).foregroundStyle(AppTheme.softText)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    VersionStateChipView(chip: item.chip)
                    if VersionGrouping.showsChecksPill(item.facts, chip: item.chip) {
                        GitHubChecksPill(summary: item.facts.checks)
                    }
                }
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            // Drawn to the cell rect so the fill sits inside the right-click ring rather than
            // floating in it — same as `SessionRow` (see `SidebarRowMetrics`).
            SidebarRowMetrics.expandToCell(
                RoundedRectangle(
                    cornerRadius: SidebarRowMetrics.highlightCornerRadius, style: .continuous)
                    .fill(selected ? palette.accent.opacity(0.18) : .clear),
                verticalGap: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.openPullRequestDetail(
                root: item.root, number: item.pull.number, summary: item.pull)
        }
        .help(helpText(item))
        .contextMenu {
            if let url = item.pull.htmlURL.flatMap(URL.init(string:)) {
                Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(url) }
            }
            Button("Copy Branch Name", systemImage: "doc.on.doc") {
                copyToPasteboard(item.pull.head.ref)
            }
            if let session = item.session {
                Button("Open Chat", systemImage: "bubble.left.and.bubble.right") {
                    store.openSessionID = session.sessionID
                }
            }
            // The sidebar's entry into a chat *for* this pull request: the chat is cut from
            // `head.ref` and ships back into it, and a nonblank intent starts its generated prompt
            // immediately. See `AppStore.newChatForPullRequest`.
            Menu("New Chat for This PR") {
                ForEach(PullRequestChatPrompt.Intent.allCases) { intent in
                    Button(intent.label, systemImage: intent.systemImage) {
                        startChat(intent, for: item)
                    }
                }
            }
            Divider()
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await store.refreshGitHub(root: item.root) }
            }
        }
        .sidebarPlainRow()
        .id(projectName == nil ? item.id : "version.attention.\(item.root).\(item.pull.number)")
    }

    /// Start a chat for `item`'s pull request and dock the Pull Request panel on it.
    ///
    /// The sidebar has only the list snapshot — no file list — so the draft here omits the changed
    /// files manifest that the PR viewer's version includes. That's the intended trade: the row is
    /// a shortcut, and waiting on a detail fetch to open a composer would cost more than the
    /// manifest is worth.
    private func startChat(_ intent: PullRequestChatPrompt.Intent, for item: VersionPRRow) {
        let pull = item.pull
        Task {
            let opened = await store.newChatForPullRequest(root: item.root, pull: pull) {
                headAvailable in
                PullRequestChatPrompt.draft(
                    intent: intent, pull: pull, headAvailableLocally: headAvailable)
            }
            guard opened != nil else { return }
            panels.revealPullRequest()
            reloadToken += 1
        }
    }

    private func branchRow(_ item: VersionBranchRow) -> some View {
        VersionBranchRowView(item: item, onDeleted: { reloadToken += 1 })
            .sidebarPlainRow()
            .id(item.id)
    }

    /// The header's counterpart to `branchFoldToggle`'s "Show less": it only ever closes the list,
    /// so it is a plain up-chevron caption rather than a rotating disclosure — nothing about it
    /// should suggest it toggles.
    private func branchCollapseButton(root: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) { expandedBranches.remove(root) }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 8, weight: .semibold))
                Text("Collapse").font(.caption2)
            }
            .foregroundStyle(AppTheme.softText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Keep only the default branch and what's been worked on in the last day")
    }

    /// Footer disclosure that opens a project's branch list past the fold (and closes it again).
    /// Mirrors the Sessions tab's `collapseToggle` chevron-and-caption styling — same gesture, same
    /// wording — so the two tabs' folds read as one idea.
    private func branchFoldToggle(root: String, hidden: Int, collapsed: Bool) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) {
                if collapsed { expandedBranches.insert(root) } else { expandedBranches.remove(root) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppTheme.softText)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                    .frame(width: 8, alignment: .leading)
                Text(collapsed ? "Show \(hidden) more" : "Show less")
                    .font(.caption)
                    .foregroundStyle(AppTheme.softText)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .help(collapsed
            ? "Show every local branch in this checkout"
            : "Keep only the default branch and what's been worked on in the last day")
        .sidebarPlainRow()
        .id("version.branches.more.\(root)")
    }

    private func helpText(_ item: VersionPRRow) -> String {
        var parts = ["#\(item.pull.number) \(item.pull.title)", item.group.help]
        if let session = item.session { parts.insert("Chat: \(session.title)", at: 1) }
        return parts.joined(separator: " — ")
    }

    // MARK: Chrome

    /// A full-width row at the tab's 8pt content inset — headers, banners, and notes.
    private func sectionRow(_ id: String, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarPlainRow()
            .id("version.\(id)")
    }

    private func groupTitle(
        root: String, id: String, title: String, count: Int, help: String
    ) -> some View {
        groupTitle(root: root, id: id, title: title, count: count, help: help) { EmptyView() }
    }

    /// A group's `TITLE n` line, with an optional control parked at its right edge — the same shape
    /// `SidebarPaneHeader` uses for its own trailing slot. Only the branch list fills it today.
    private func groupTitle<Trailing: View>(
        root: String, id: String, title: String, count: Int, help: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 4) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text("\(count)")
                .font(.caption2).foregroundStyle(AppTheme.softTextDim)
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.horizontal, 8)
        .padding(.top, 10).padding(.bottom, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(help)
        .sidebarPlainRow()
        .id("version.group.\(root).\(id)")
    }

    private func note(_ id: String, _ text: String) -> some View {
        sectionRow(id) {
            Text(text)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4).padding(.bottom, 8)
        }
    }

    /// Named `roleTint` rather than `tint` so nothing shadows SwiftUI's own `View.tint(_:)`.
    private func roleTint(_ role: VersionStateChip.Role) -> Color {
        switch role {
        case .neutral: AppTheme.softText
        case .attention: palette.attention
        case .success: palette.success
        case .danger: palette.danger
        }
    }

    // MARK: Data

    /// Local projects paired with their full record — a peer Mac's project has no checkout here.
    private var localProjects: [(summary: ProjectSummary, project: Project)] {
        store.sidebarProjects.compactMap { summary in
            guard !summary.isRemote, let project = store.project(summary.id) else { return nil }
            return (summary, project)
        }
    }

    /// Re-run the async join when the project list changes, when a session is added or removed, or
    /// when the refresh button asks.
    private var reloadKey: String {
        let projects = store.sidebarProjects.map(\.rowID).joined(separator: ",")
        return "\(projects)|\(store.summaries.count)|\(reloadToken)"
    }

    private func reloadLocalState() async {
        loadGeneration += 1
        let generation = loadGeneration
        // The tab badge and the "Needs your review" group both need the signed-in login, which
        // otherwise only resolves when Settings ▸ Git is visited. Self-guards on a stored token,
        // so this costs nothing when signed out.
        if store.githubViewerLogin == nil { await store.refreshGitHubViewer() }
        var next: [ProjectID: VersionProjectLocalState] = [:]
        for summary in store.sidebarProjects where !summary.isRemote {
            guard let project = store.project(summary.id) else { continue }
            let tips = await store.branchTips(in: project)
            let sessions = await store.sessions(for: project.id)
            let forgeID = await store.forgeRepoID(root: project.rootPath)
            if Task.isCancelled { return }
            var links: [String: VersionSessionLink] = [:]
            var numberLinks: [Int: VersionSessionLink] = [:]
            // `sessions(for:)` is newest-first, so the first chat to claim a branch — or a PR
            // number — is the most recent one; an old archived chat never gets to name either.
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
            var lastCommits: [String: Date] = [:]
            for tip in tips { lastCommits[tip.name] = tip.committedAt }
            next[summary.id] = VersionProjectLocalState(
                branches: tips.map(\.name), lastCommits: lastCommits,
                links: links, numberLinks: numberLinks,
                defaultBranch: project.defaultBranch.value, forgeRepoID: forgeID)
        }
        guard generation == loadGeneration else { return }
        localState = next
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            // Sequential on purpose: `refreshGitHub(root:)` coalesces per root and each pass is a
            // burst of rate-limited API calls, so a handful of projects is not worth fanning out.
            let roots = localProjects
                .map(\.project.rootPath)
                .filter { store.githubIsAvailable(root: $0) }
            for root in roots { await store.refreshGitHub(root: root) }
            // Bumped even with no GitHub root — this button also re-reads branches and sessions.
            reloadToken += 1
            refreshing = false
        }
    }

    /// How many pull requests are waiting on the signed-in user across every local project — the
    /// count `RootView` puts on the Version segment, and the same rows the "Needs Attention" block
    /// above lists.
    ///
    /// The store computes it (`AppStore.needsAttentionBadgeCount`) from the same
    /// `VersionGrouping.requiresAttention` verdict this tab groups by, cached against its GitHub
    /// inputs rather than rescanned from a view body. Named here so the header line and the badge
    /// read one number through one door, and zero whenever the viewer identity is unresolved: the
    /// badge never guesses.
    static func needsAttentionCount(_ store: AppStore) -> Int {
        store.needsAttentionBadgeCount
    }

}

/// Shared by the tab's PR rows and its branch rows, which are separate views.
private func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}

/// One local-branch row.
///
/// Its own view rather than another builder on the tab because the delete confirmation is per-row
/// state: a single dialog hoisted onto `VersionPanelView` would be evaluated by every branch row at
/// once, and hanging it on the header row instead would put it on a row the sidebar List is free to
/// recycle away the moment the user scrolls to the branch they right-clicked.
private struct VersionBranchRowView: View {
    let item: VersionBranchRow
    /// Bumps the tab's reload token so the list re-reads git after a branch goes.
    let onDeleted: @MainActor () -> Void

    @Environment(AppStore.self) private var store

    /// Which question is on screen. Two steps rather than one: `git branch -d` refuses a branch
    /// whose commits aren't merged anywhere, and only then is the user asked to force it — so
    /// nobody is offered "this destroys commits" for the ordinary case where it doesn't.
    private enum Confirmation { case delete, force }

    @State private var confirming: Confirmation?
    @State private var deleting = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.caption).foregroundStyle(AppTheme.softText)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(item.name)
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                    if item.isDefault { GitHubPill(text: "default") }
                    Spacer(minLength: 0)
                }
                if let session = item.session {
                    Text(session.title)
                        .font(.caption2).foregroundStyle(AppTheme.softText).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            // A branch with a chat on it opens that chat; a bare branch has nothing to open, so
            // the tap does nothing rather than navigating somewhere arbitrary.
            if let session = item.session { store.openSessionID = session.sessionID }
        }
        .contextMenu {
            Button("Copy Branch Name", systemImage: "doc.on.doc") { copyToPasteboard(item.name) }
            if !item.isDefault {
                Divider()
                Button(role: .destructive) {
                    // Straight from the menu the dialog would never appear — see
                    // `afterContextMenuDismissal`.
                    afterContextMenuDismissal { confirming = .delete }
                } label: {
                    Label("Delete Branch…", systemImage: "trash")
                }
                .disabled(deleting)
            }
        }
        .confirmationDialog(
            confirming == .force
                ? "“\(item.name)” isn't fully merged. Delete it anyway?"
                : "Delete branch “\(item.name)”?",
            isPresented: .init(
                get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible
        ) {
            let force = confirming == .force
            Button(force ? "Delete Anyway" : "Delete Branch", role: .destructive) {
                confirming = nil
                delete(force: force)
            }
            Button("Cancel", role: .cancel) { confirming = nil }
        } message: {
            if confirming == .force {
                Text("Its commits aren't on any other branch, so deleting it drops them.")
            } else if let session = item.session {
                Text("Deletes the local branch only — the remote copy is untouched. “\(session.title)” is on this branch, so git refuses while its worktree is checked out.")
            } else {
                Text("Deletes the local branch from this checkout. The remote copy, if there is one, is untouched.")
            }
        }
    }

    private func delete(force: Bool) {
        guard !deleting, let project = store.project(item.projectID) else { return }
        deleting = true
        Task {
            switch await store.deleteLocalBranch(item.name, in: project, force: force) {
            case .deleted:
                onDeleted()
            case .notMerged:
                // Ask again with the honest stakes. The dialog re-presents cleanly here because
                // this lands a turn after the first one closed, not inside its dismissal.
                confirming = .force
            case .failed(let message):
                store.lastError = message
            }
            deleting = false
        }
    }
}

/// The row's single composite state mark, in the same capsule metrics `GitHubChecksPill` and
/// `GitHubPill` use so the two sit level next to each other.
struct VersionStateChipView: View {
    let chip: VersionStateChip
    @Environment(\.appPalette) private var palette

    var body: some View {
        Label(chip.title, systemImage: chip.icon)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: .capsule)
            .foregroundStyle(tint)
    }

    private var tint: Color {
        switch chip.role {
        case .neutral: AppTheme.softText
        case .attention: palette.attention
        case .success: palette.success
        case .danger: palette.danger
        }
    }
}
