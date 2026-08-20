import SwiftUI
import NucleicCore

/// The open pull requests on a project's repo, one row each, in the card shape the rest of
/// ``ProjectView`` uses. A row is a summary line you can skim (draft, number, title, author,
/// branches, checks, reviews) that opens — `GitBlockCard`-style — onto the description, the
/// individual checks behind the pill, and the actions worth having here rather than in a browser.
struct GitHubPullRequestCard: View {
    let root: String
    let snapshot: GitHubProjectSnapshot

    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Pull requests")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                // This card is the *open* snapshot the poll keeps. "View all" is the way to the
                // full history — closed and merged included — which nothing on this page carries.
                // Hidden when no project record owns this root: a control that can't resolve a
                // destination is worse than no control.
                if let projectID = store.projects.first(where: { $0.rootPath == root })?.id {
                    Button("View all") { store.openProjectPullRequests(projectID) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Every pull request on this repo — open, closed, and merged")
                }
            }
            if snapshot.openPullRequests.isEmpty {
                Text("No open pull requests.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(
                        Array(snapshot.openPullRequests.enumerated()), id: \.element.number
                    ) { index, pull in
                        if index > 0 { Divider() }
                        GitHubPullRequestRow(
                            root: root,
                            pull: pull,
                            checks: snapshot.checks(forPR: pull.number),
                            reviews: snapshot.reviews(forPR: pull.number))
                    }
                }
                .background(AppTheme.surface, in: .rect(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
        }
    }
}

/// One pull request: the always-visible summary, and the disclosure beneath it.
private struct GitHubPullRequestRow: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let pull: GitHubPullRequest
    /// `nil` when this PR fell outside the detail-fetch budget — not "no checks".
    let checks: GitHubCheckSummary?
    let reviews: GitHubReviewSummary?

    @State private var expanded = false
    @State private var showingDetail = false
    @State private var pending: PendingAction?
    @State private var working = false

    /// The two actions worth a confirmation. Reopen isn't one of them (it undoes a close), and
    /// they share one dialog because two `confirmationDialog` modifiers on a single view fight
    /// over presentation.
    private enum PendingAction: Equatable {
        case merge(GitHubMergeMethod)
        case close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
                } label: {
                    summary
                }
                .buttonStyle(.plain)
                Button { showingDetail = true } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help("Open the full pull request")
            }
            if expanded { detail }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .confirmationDialog(
            confirmTitle,
            isPresented: .init(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let pending {
                switch pending {
                case .merge(let method):
                    Button(method.actionTitle) { perform(pending) }
                case .close:
                    Button("Close Pull Request", role: .destructive) { perform(pending) }
                }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(confirmMessage)
        }
        .sheet(isPresented: $showingDetail) {
            PullRequestDetailView(root: root, number: pull.number, summary: pull)
        }
    }

    // MARK: - Summary

    private var summary: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .foregroundStyle(.tertiary)
                .frame(width: 10)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if pull.draft == true { GitHubPill(text: "Draft") }
                    Text("#\(pull.number)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(pull.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    GitHubChecksPill(summary: checks)
                    GitHubReviewChips(summary: reviews)
                }
                metaRow
            }
        }
        .contentShape(Rectangle())
    }

    /// author · head → base · updated — the at-a-glance line, matching the session rows above it.
    private var metaRow: some View {
        HStack(spacing: 8) {
            if let login = pull.user?.login {
                Text(login)
                Text("·")
            }
            Image(systemName: "arrow.triangle.branch")
            Text("\(pull.head.ref) → \(pull.base.ref)")
                .lineLimit(1).truncationMode(.middle)
            if let updatedAt = pull.updatedAt {
                Text("·")
                Text("updated \(githubRelativeTime(updatedAt))")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    // MARK: - Disclosure

    private var detail: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let body = pull.body?.trimmingCharacters(in: .whitespacesAndNewlines),
               !body.isEmpty {
                // A PR description is real Markdown and can run very long; cap it and let the
                // remainder scroll rather than pushing the whole overview page down.
                ScrollView(.vertical) {
                    MarkdownText(markdown: body, bodySize: 12)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
            }
            if let checks, !checks.entries.isEmpty { checkList(checks) }
            actions
        }
        .padding(.leading, 19)
    }

    /// The individual checks behind the pill: verdict glyph, name, wording, and a link to whatever
    /// reported it.
    private func checkList(_ checks: GitHubCheckSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().overlay(AppTheme.hairline)
            ForEach(Array(checks.entries.enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 8) {
                    Image(
                        systemName: GitHubRunPresentation.glyph(
                            status: entry.status, conclusion: entry.conclusion)
                    )
                    .font(.caption2)
                    .foregroundStyle(
                        GitHubRunPresentation.tint(
                            status: entry.status, conclusion: entry.conclusion, palette: palette)
                    )
                    .frame(width: 14)
                    Text(entry.name)
                        .font(.caption)
                        .lineLimit(1).truncationMode(.middle)
                    Text(
                        GitHubRunPresentation.label(
                            status: entry.status, conclusion: entry.conclusion)
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if let url = entry.detailsURL.flatMap(URL.init(string:)) {
                        Link("Details", destination: url).font(.caption2)
                    }
                }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(GitHubMergeMethod.allCases, id: \.self) { method in
                    Button(method.actionTitle) { pending = .merge(method) }
                }
            } label: {
                Label("Merge", systemImage: "arrow.triangle.merge")
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(mergeBlockReason != nil || working)
            .help(mergeBlockReason ?? mergeHelp)

            if pull.isOpen {
                Button("Close") { pending = .close }
                    .buttonStyle(.bordered)
                    .disabled(working)
                    .help("Close #\(pull.number) without merging")
            } else {
                Button("Reopen") {
                    run { await store.githubReopenPullRequest(root: root, number: pull.number) }
                }
                .buttonStyle(.bordered)
                .disabled(working)
            }

            if let url = pull.htmlURL.flatMap(URL.init(string:)) {
                Link(destination: url) {
                    Label("Open on GitHub", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.bordered)
            }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .font(.caption)
    }

    // MARK: - Merge gating

    /// Why Merge is disabled, or `nil` when it's available — doubles as the button's tooltip, so a
    /// disabled control always explains itself on hover.
    ///
    /// `mergeable` is only populated by the single-PR endpoint, so it's `nil` in a list snapshot;
    /// that's "GitHub hasn't said", not "no", and it doesn't block. A requested change doesn't block
    /// either (GitHub itself only blocks when branch protection says so) — it's a caution in the
    /// enabled tooltip instead.
    private var mergeBlockReason: String? {
        if pull.draft == true { return "This pull request is still a draft." }
        if pull.mergeable == false { return "GitHub reports this branch can't be merged cleanly." }
        if checks?.state == .failing { return "Checks are failing on this branch." }
        return nil
    }

    /// The enabled tooltip — the place a requested change gets said out loud.
    private var mergeHelp: String {
        reviews?.isBlocked == true
            ? "Merge this pull request — note a reviewer requested changes."
            : "Merge this pull request"
    }

    // MARK: - Confirmation

    private var confirmTitle: String {
        switch pending {
        case .merge: "Merge #\(pull.number)?"
        case .close: "Close #\(pull.number)?"
        case nil: ""
        }
    }

    private var confirmMessage: String {
        switch pending {
        case .merge(let method):
            "\(method.actionTitle) “\(pull.title)” into \(pull.base.ref) on GitHub."
        case .close:
            "Closes “\(pull.title)” without merging. You can reopen it afterwards."
        case nil:
            ""
        }
    }

    private func perform(_ action: PendingAction) {
        pending = nil
        switch action {
        case .merge(let method):
            run {
                await store.githubMergePullRequest(
                    root: root, number: pull.number, method: method)
            }
        case .close:
            run { await store.githubClosePullRequest(root: root, number: pull.number) }
        }
    }

    /// Run an intent with the row's controls held disabled. The store republishes the snapshot
    /// itself once the mutation lands, so there's nothing to refresh here.
    private func run(_ work: @escaping @MainActor () async -> Void) {
        working = true
        Task {
            await work()
            working = false
        }
    }
}

extension GitHubMergeMethod {
    /// The verb GitHub's own merge menu uses.
    var actionTitle: String {
        switch self {
        case .squash: "Squash and merge"
        case .merge: "Create a merge commit"
        case .rebase: "Rebase and merge"
        }
    }
}
