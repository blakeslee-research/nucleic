import AppKit
import SwiftUI
import NucleicCore

// The sidebar's **Version** tab (see `SidebarMode`): every project's git picture in one column —
// what's waiting on you, what came back to you, what's ready to land, and what's merely in flight.
//
// Two rules shape the whole file:
//
//  1. **This is a pull-request view.** A project appears only when
//     `AppStore.githubSnapshots` has a snapshot for its root (which is exactly "this remote is
//     github.com"). An availability problem is voiced *only* through
//     `GitHubAvailabilityBanner`, on those roots alone.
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
    /// Sessions with a branch, keyed by branch name; the most recently updated session wins when
    /// two chats share a branch. This joins an open PR back to its originating chat.
    var links: [String: VersionSessionLink] = [:]
    /// The same sessions keyed by the PR number they persisted when they opened one — same
    /// newest-first precedence as `links`, so the two dictionaries never disagree about which
    /// session wins. Lets a PR whose head branch was renamed still join back to its chat.
    var numberLinks: [Int: VersionSessionLink] = [:]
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

// MARK: - The tab

struct VersionPanelView: View {
    /// The sidebar omnisearch query. Filters PR rows by title, number, branch, and linked-chat
    /// title; a project whose *name* matches keeps all of its PRs.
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
    /// The `reloadKey` whose join is running or has landed — see `loadLocalStateIfNeeded()`.
    @State private var loadedKey: String?
    /// Like Sessions ▸ Recent, the cross-project attention feed starts open and can be folded
    /// without changing the per-project PR lists below it.
    @State private var attentionExpanded = true

    var body: some View {
        let projects = store.sidebarProjects.filter(hasGitHub)
        if projects.isEmpty {
            note("empty", "No GitHub pull requests to show yet.")
                .task(id: reloadKey) { await loadLocalStateIfNeeded() }
        } else {
            needsAttentionSection
            ForEach(projects, id: \.rowID) { project in
                projectSection(project)
            }
        }
    }

    // MARK: Loading

    /// Run the async branch/session join once per `reloadKey`, whichever row asks first.
    ///
    /// The load used to hang off the tab's summary header bar — the one row always in this list.
    /// With the bar gone every remaining row is conditional, and a dedicated invisible anchor row
    /// isn't an option: a sidebar `List` floors a row at its minimum height however tall its content
    /// says it is, so a zero-height `Color.clear` still left a band of empty space under the tab
    /// switcher. So the `.task` rides the two rows that between them are always present — the
    /// no-projects note, and every project header — and this guard keeps a tab full of projects from
    /// running the whole cross-project join once per project.
    private func loadLocalStateIfNeeded() async {
        let key = reloadKey
        // Claimed before the first `await`, so the sibling rows starting their task in the same
        // main-actor turn see it and bow out.
        guard loadedKey != key else { return }
        loadedKey = key
        await reloadLocalState()
        // The claiming row can be recycled or filtered away mid-join, and `reloadLocalState` bails
        // on cancellation without publishing. Hand the key back rather than record a load that
        // never landed; whatever churned the rows also moved `reloadKey`, so the survivors re-fire.
        if Task.isCancelled { loadedKey = nil }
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
        .help("Re-read every project's pull requests now")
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
            // The refresh control rides here rather than inside the disclosure button — it was the
            // one thing worth keeping from the removed header bar, and nesting it in the label
            // would make pressing it fold the section.
            HStack(alignment: .bottom, spacing: 4) {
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
                refreshButton.padding(.bottom, 2)
            }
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
        if let full = store.project(project.id) {
            localSection(project, full, q)
        }
    }

    @ViewBuilder
    private func localSection(
        _ project: ProjectSummary, _ full: Project, _ q: SearchQuery
    ) -> some View {
        let root = full.rootPath
        if let snapshot = store.githubSnapshot(root: root) {
            let state = localState[project.id]
            // Matching the project's own name keeps its whole section, so a search can be used to
            // isolate one repo rather than only to find one pull request.
            let wholeProject = !q.isEmpty && q.matches(project.name)
            let prs = pullRequestRows(root: root, snapshot: snapshot, state: state)
                .filter { wholeProject || $0.matches(q) }
            if q.isEmpty || !prs.isEmpty {
                let notice = GitHubAvailabilityNotice(snapshot.availability)
                projectHeaderRow(project, caption: projectCaption(snapshot))
                if let notice {
                    sectionRow("banner-\(root)") {
                        GitHubAvailabilityBanner(notice: notice).padding(.top, 4)
                    }
                }
                // Resolved up front so the first group can be told it's first: it follows the
                // project header rather than another group's rows, and wants the tighter gap.
                let groups = VersionGroup.allCases.compactMap { group -> (VersionGroup, [VersionPRRow])? in
                    let rows = prs.filter { $0.group == group }
                    return rows.isEmpty ? nil : (group, rows)
                }
                ForEach(Array(groups.enumerated()), id: \.element.0) { index, entry in
                    let (group, rows) = entry
                    groupTitle(
                        root: root, id: group.rawValue, title: group.title,
                        count: rows.count, help: group.help,
                        isFirst: index == 0 && notice == nil)
                    ForEach(rows) { pullRequestRow($0) }
                }
                if q.isEmpty, prs.isEmpty {
                    note("empty-\(root)", "No open pull requests.")
                }
            }
        }
    }

    /// The project header's second line: the GitHub repo identity and how fresh its picture is.
    private func projectCaption(_ snapshot: GitHubProjectSnapshot) -> String {
        "\(snapshot.repoID.fullName) · updated \(githubRelativeTime(snapshot.fetchedAt))"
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

    // MARK: Rows

    /// Emitted flush to the list's content edge rather than through `sectionRow`'s 8pt inset: the
    /// project name has to start on the same column as "Needs Attention" above it, which is how the
    /// Sessions tab sets Recent against its own project headers.
    private func projectHeaderRow(_ project: ProjectSummary, caption: String?) -> some View {
        HStack(alignment: .bottom, spacing: 4) {
            projectHeaderButton(project, caption: caption)
            // Only a GitHub root can answer "every pull request" — the browser page lists
            // through the GitHub API, and a snapshot existing is exactly "this remote is
            // github.com" (see rule 1 at the top of this file).
            if hasGitHub(project) { allPullRequestsButton(project) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            if hasGitHub(project) {
                Button("All Pull Requests", systemImage: "arrow.triangle.pull") {
                    store.openProjectPullRequests(project.id)
                }
            }
            Button("Open Project", systemImage: "folder") { store.openProject(project.id) }
            Divider()
            // The tab's only other refresh sits on the attention block, which a machine with no
            // GitHub checkout never shows — this keeps the PR refresh reachable there.
            Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                .disabled(refreshing)
        }
        .sidebarPlainRow()
        .id("version.project-\(project.rowID)")
        // Every project header carries the join; the first one to reach it does the work.
        .task(id: reloadKey) { await loadLocalStateIfNeeded() }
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

    /// Styled to the letter of the Sessions tab's project header (`RootView.projectHeader`) and of
    /// the "Needs Attention" title above it — same title font, same 2pt gap to the caption, same
    /// 6/6 vertical padding — so a project reads identically whichever tab you're on.
    private func projectHeaderButton(_ project: ProjectSummary, caption: String?) -> some View {
        Button {
            store.openProject(project.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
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
                        .font(.caption).foregroundStyle(AppTheme.softText)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6).padding(.bottom, 6)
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
        // Matches the Sessions tab's chat-row inset beneath a project header.
        .padding(.vertical, 4).padding(.horizontal, 8)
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

    private func helpText(_ item: VersionPRRow) -> String {
        var parts = ["#\(item.pull.number) \(item.pull.title)", item.group.help]
        if let session = item.session { parts.insert("Chat: \(session.title)", at: 1) }
        return parts.joined(separator: " — ")
    }

    // MARK: Chrome

    /// A full-width row at the tab's 8pt content inset — banners and notes. Project and group
    /// titles sit outside it, flush to the content edge (see `projectHeaderRow`).
    private func sectionRow(_ id: String, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarPlainRow()
            .id("version.\(id)")
    }

    /// A group's `TITLE n` line. It is flush with the project title, matching the Sessions tab.
    ///
    /// `isFirst` is the group directly under a project header. It takes the same 4pt top padding a
    /// PR row does, so the gap below a project name reads identically to the gap below "Needs
    /// Attention" (which has no group line and goes straight to its rows). Later groups keep the
    /// wider 10pt lead-in, which is separating them from the previous group's rows, not a header.
    private func groupTitle(
        root: String, id: String, title: String, count: Int, help: String, isFirst: Bool = false
    ) -> some View {
        HStack(spacing: 4) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text("\(count)")
                .font(.caption2).foregroundStyle(AppTheme.softTextDim)
            Spacer(minLength: 4)
        }
        .padding(.top, isFirst ? 4 : 10).padding(.bottom, 1)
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
        for summary in store.sidebarProjects where hasGitHub(summary) {
            guard let project = store.project(summary.id) else { continue }
            let sessions = await store.sessions(for: project.id)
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
            next[summary.id] = VersionProjectLocalState(links: links, numberLinks: numberLinks)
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
            // Also re-read session links, so PR rows keep their originating-chat labels current.
            reloadToken += 1
            refreshing = false
        }
    }
}

/// Shared by the tab's PR rows and its branch rows, which are separate views.
private func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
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
