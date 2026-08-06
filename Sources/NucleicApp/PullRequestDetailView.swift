import SwiftUI
import NucleicCore

/// The complete, on-demand GitHub view for one pull request. List snapshots stay deliberately
/// light; this sheet asks for comments, files, commits, reviews, and the authoritative merge
/// state only when someone opens it.
struct PullRequestDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette

    let root: String
    let number: Int
    let summary: GitHubPullRequest?

    @State private var bundle: GitHubPullRequestDetailBundle?
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var section = Section.overview
    @State private var editing = false
    @State private var titleDraft = ""
    @State private var bodyDraft = ""
    @State private var commentDraft = ""
    @State private var reviewAction: GitHubReviewEvent?
    @State private var showingReviewComposer = false
    @State private var reviewBody = ""
    @State private var selectedMergeMethod = GitHubMergeMethod.squash
    @State private var mergeTitle = ""
    @State private var mergeMessage = ""
    @State private var showMergeConfirmation = false
    @State private var showCloseConfirmation = false
    @State private var showReviewerPopover = false
    @State private var reviewerDraft = ""
    @State private var working = false
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration = 0

    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case conversation = "Conversation"
        case commits = "Commits"
        case files = "Files"

        var id: String { rawValue }
    }

    init(root: String, number: Int, summary: GitHubPullRequest? = nil) {
        self.root = root
        self.number = number
        self.summary = summary
    }

    var body: some View {
        VStack(spacing: 0) {
            if loading && bundle == nil {
                ProgressView("Loading pull request…")
                    .frame(width: 520, height: 280)
            } else if let errorMessage, bundle == nil {
                ContentUnavailableView {
                    Label("Couldn’t Load Pull Request", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") { load() }.buttonStyle(.borderedProminent)
                }
                .frame(width: 520, height: 280)
            } else if let bundle {
                header(bundle.pullRequest)
                Picker("Section", selection: $section) {
                    ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                Divider()
                ScrollView {
                    sectionContent(bundle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                Divider()
                footer(bundle)
            } else if let summary {
                // Preserve the familiar row identity while the richer fan-out request begins.
                header(summary)
                ProgressView("Loading pull request…")
                    .frame(width: 520, height: 250)
            } else {
                ProgressView("Loading pull request…")
                    .frame(width: 520, height: 280)
            }
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 650)
        .task(id: "\(root)#\(number)") { load() }
        .onDisappear {
            loadGeneration += 1
            loadTask?.cancel()
            loadTask = nil
        }
        .sheet(isPresented: $showingReviewComposer) {
            if let action = reviewAction {
                ReviewComposer(action: action, reviewBody: $reviewBody) {
                    mutate({
                        await store.githubSubmitReview(
                            root: root, number: number, event: action, body: reviewBody)
                    }) { succeeded in
                        guard succeeded else { return }
                        reviewAction = nil
                        reviewBody = ""
                        showingReviewComposer = false
                    }
                }
            }
        }
        .confirmationDialog(
            "\(selectedMergeMethod.actionTitle) #\(number)?",
            isPresented: $showMergeConfirmation,
            titleVisibility: .visible
        ) {
            Button(selectedMergeMethod.actionTitle) {
                let title = mergeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = mergeMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                mutate {
                    await store.githubMergePullRequest(
                        root: root, number: number, method: selectedMergeMethod,
                        commitTitle: title.isEmpty ? nil : title,
                        commitMessage: message.isEmpty ? nil : message)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This merges the pull request on GitHub.")
        }
        .confirmationDialog(
            "Close #\(number)?",
            isPresented: $showCloseConfirmation,
            titleVisibility: .visible
        ) {
            Button("Close Pull Request", role: .destructive) {
                mutate { await store.githubClosePullRequest(root: root, number: number) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This closes the pull request without merging it. You can reopen it later.")
        }
    }

    // MARK: Header

    private func header(_ pull: GitHubPullRequest) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("#\(pull.number) \(pull.title)")
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                statePill(pull)
                Spacer(minLength: 8)
                Menu {
                    if let url = pull.htmlURL.flatMap(URL.init(string:)) {
                        Link("Open on GitHub", destination: url)
                    }
                    Button("Refresh", systemImage: "arrow.clockwise") { load() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .help("Pull request actions")
            }
            HStack(spacing: 7) {
                Text(pull.user?.login ?? "Unknown author")
                Text("·")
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
            HStack(spacing: 10) {
                stat("+\(pull.additions ?? 0)", tint: palette.success)
                stat("−\(pull.deletions ?? 0)", tint: palette.danger)
                stat("\(pull.changedFiles ?? 0) files", tint: .secondary)
                if bundle?.incomplete == true {
                    Label("Some data unavailable", systemImage: "exclamationmark.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(AppTheme.surface)
    }

    private func stat(_ text: String, tint: Color) -> some View {
        Text(text).font(.caption.monospacedDigit()).foregroundStyle(tint)
    }

    private func statePill(_ pull: GitHubPullRequest) -> some View {
        let state: String
        let tint: Color
        if pull.draft == true { state = "Draft"; tint = .secondary }
        else if pull.merged == true { state = "Merged"; tint = palette.accent }
        else if pull.isOpen { state = "Open"; tint = palette.success }
        else { state = "Closed"; tint = palette.danger }
        return Text(state)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    // MARK: Sections

    @ViewBuilder private func sectionContent(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        switch section {
        case .overview: overview(bundle)
        case .conversation: conversation(bundle)
        case .commits: commits(bundle.commits)
        case .files: files(bundle.files)
        }
    }

    private func overview(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeading("Description") {
                Button(editing ? "Cancel" : "Edit", systemImage: editing ? "xmark" : "pencil") {
                    if editing { editing = false }
                    else {
                        titleDraft = bundle.pullRequest.title
                        bodyDraft = bundle.pullRequest.body ?? ""
                        editing = true
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }
            if editing {
                TextField("Title", text: $titleDraft)
                    .textFieldStyle(.roundedBorder)
                TextEditor(text: $bodyDraft)
                    .font(.system(size: 13))
                    .frame(minHeight: 120)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
                HStack {
                    Spacer()
                    Button("Save") {
                        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        mutate({
                            await store.githubUpdatePullRequest(
                                root: root, number: number, title: title,
                                body: bodyDraft)
                        }) { succeeded in
                            if succeeded { editing = false }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
                }
            } else if let body = bundle.pullRequest.body?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !body.isEmpty {
                MarkdownText(markdown: body, bodySize: 13)
                    .textSelection(.enabled)
            } else {
                Text("No description.").font(.callout).foregroundStyle(.secondary)
            }

            if let checks = bundle.checks { checksList(checks) }
            reviewList(bundle.reviews)
            requestedReviewers(bundle.requestedReviewers)
        }
    }

    private func sectionHeading<Accessory: View>(_ title: String, @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            accessory()
        }
    }

    private func checksList(_ checks: GitHubCheckSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Checks").font(.headline)
            if checks.entries.isEmpty {
                Text("No checks reported.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(Array(checks.entries.enumerated()), id: \.offset) { _, entry in
                    HStack(spacing: 8) {
                        Image(systemName: GitHubRunPresentation.glyph(status: entry.status, conclusion: entry.conclusion))
                            .foregroundStyle(GitHubRunPresentation.tint(status: entry.status, conclusion: entry.conclusion, palette: palette))
                            .frame(width: 14)
                        Text(entry.name).font(.callout).lineLimit(1)
                        Spacer()
                        Text(GitHubRunPresentation.label(status: entry.status, conclusion: entry.conclusion))
                            .font(.caption2).foregroundStyle(.secondary)
                        if let url = entry.detailsURL.flatMap(URL.init(string:)) {
                            Link("Details", destination: url).font(.caption)
                        }
                    }
                }
            }
        }
    }

    private func reviewList(_ reviews: [GitHubReview]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reviews").font(.headline)
            let latest = latestReviews(reviews)
            if latest.isEmpty {
                Text("No reviews yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(latest, id: \.id) { review in
                    HStack(spacing: 8) {
                        Image(systemName: reviewGlyph(review.state))
                            .foregroundStyle(reviewTint(review.state))
                            .frame(width: 14)
                        Text(review.user?.login ?? "Deleted user").font(.callout)
                        Text(reviewLabel(review.state)).font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        if let date = review.submittedAt { Text(githubRelativeTime(date)).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private func requestedReviewers(_ reviewers: GitHubRequestedReviewers?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Requested reviewers").font(.headline)
            let names = (reviewers?.users.map(\.login) ?? []) + (reviewers?.teams.map { "@\($0.slug)" } ?? [])
            if names.isEmpty {
                Text("No reviewers requested.").font(.callout).foregroundStyle(.secondary)
            } else {
                Text(names.joined(separator: " · ")).font(.callout)
            }
        }
    }

    private func conversation(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Conversation").font(.headline)
            let comments = bundle.issueComments.sorted { $0.createdAt < $1.createdAt }
            if comments.isEmpty && bundle.reviewComments.isEmpty {
                Text("No conversation yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(comments, id: \.id) { comment in
                commentCard(author: comment.user?.login, date: comment.createdAt, body: comment.body)
            }
            if !bundle.reviewComments.isEmpty {
                Text("Review comments").font(.headline)
                ForEach(bundle.reviewComments.groupedByPath, id: \.path) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                        ForEach(group.comments, id: \.id) { comment in
                            if let hunk = comment.diffHunk, !hunk.isEmpty {
                                Text(hunk)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                            }
                            commentCard(author: comment.user?.login, date: comment.createdAt, body: comment.body)
                        }
                    }
                }
            }
            Divider()
            TextEditor(text: $commentDraft)
                .font(.system(size: 13))
                .frame(minHeight: 74)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
            HStack {
                Menu {
                    Button("Approve") { presentReview(.approve) }
                    Button("Request changes") { presentReview(.requestChanges) }
                    Button("Comment") { presentReview(.comment) }
                } label: {
                    Label("Review…", systemImage: "checkmark.seal")
                }
                .menuStyle(.borderedButton)
                Spacer()
                Button("Comment") {
                    let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    mutate({
                        await store.githubAddPRComment(root: root, number: number, body: text)
                    }) { succeeded in
                        if succeeded { commentDraft = "" }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
            }
        }
    }

    private func commentCard(author: String?, date: Date, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(author ?? "Deleted user").font(.caption.weight(.semibold))
                Text(githubRelativeTime(date)).font(.caption2).foregroundStyle(.secondary)
            }
            MarkdownText(markdown: body, bodySize: 13).textSelection(.enabled)
        }
        .padding(10)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline))
    }

    private func commits(_ commits: [GitHubPullRequestCommit]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if commits.isEmpty { Text("No commits available.").foregroundStyle(.secondary) }
            ForEach(Array(commits.enumerated()), id: \.element.sha) { index, commit in
                if index > 0 { Divider() }
                HStack(spacing: 9) {
                    Text(String(commit.sha.prefix(7))).font(.caption.monospaced())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(commit.message.split(separator: "\n").first.map(String.init) ?? "").font(.callout)
                        Text([commit.authorLogin ?? commit.authorName, commit.authorDate.map(githubRelativeTime)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let url = commit.htmlURL.flatMap(URL.init(string:)) { Link("Open", destination: url).font(.caption) }
                }
                .padding(.vertical, 9)
            }
        }
    }

    private func files(_ files: [GitHubPullRequestFile]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if files.isEmpty { Text("No changed files available.").foregroundStyle(.secondary) }
            ForEach(Array(files.enumerated()), id: \.element.filename) { index, file in
                if index > 0 { Divider() }
                PullRequestFileRow(file: file)
            }
        }
    }

    // MARK: Footer actions

    private func footer(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        let pull = bundle.pullRequest
        return VStack(alignment: .leading, spacing: 8) {
            if selectedMergeMethod != .rebase && pull.isOpen {
                HStack(spacing: 8) {
                    TextField("Commit title (optional)", text: $mergeTitle)
                    TextField("Message (optional)", text: $mergeMessage)
                }
                .textFieldStyle(.roundedBorder)
                .font(.caption)
            }
            HStack(spacing: 8) {
                Menu {
                    ForEach(GitHubMergeMethod.allCases, id: \.self) { method in
                        Button(method.actionTitle) { selectedMergeMethod = method }
                    }
                } label: {
                    Label(selectedMergeMethod == .squash ? "Squash and Merge" : selectedMergeMethod.actionTitle, systemImage: "arrow.triangle.merge")
                }
                .menuStyle(.borderedButton)
                .disabled(mergeBlockReason(bundle) != nil || working || !pull.isOpen)
                .help(mergeBlockReason(bundle) ?? "Merge this pull request")
                Button("Merge") { showMergeConfirmation = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(mergeBlockReason(bundle) != nil || working || !pull.isOpen)
                    .help(mergeBlockReason(bundle) ?? "Merge this pull request")

                if pull.isOpen {
                    Button("Close", role: .destructive) { showCloseConfirmation = true }
                    .buttonStyle(.bordered)
                    .disabled(working)
                } else if pull.merged != true {
                    Button("Reopen") { mutate { await store.githubReopenPullRequest(root: root, number: number) } }
                        .buttonStyle(.bordered).disabled(working)
                }

                if pull.isOpen {
                    Button(pull.draft == true ? "Ready for review" : "Convert to draft") {
                        mutate {
                            await store.githubSetPRDraft(
                                root: root, number: number, nodeID: pull.nodeID, draft: pull.draft != true)
                        }
                    }
                    .buttonStyle(.bordered).disabled(working)
                    Button("Request reviewers…") { showReviewerPopover = true }
                        .buttonStyle(.bordered).disabled(working)
                        .popover(isPresented: $showReviewerPopover) { reviewerPopover }
                }
                Spacer(minLength: 0)
                Button { load() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(loading || working).help("Refresh")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private var reviewerPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Request reviewers").font(.headline)
            TextField("logins, separated by spaces or commas", text: $reviewerDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
            HStack {
                Spacer()
                Button("Request") {
                    let reviewers = reviewerDraft.split { $0 == "," || $0.isWhitespace }.map(String.init)
                    mutate({
                        await store.githubRequestReviewers(
                            root: root, number: number, reviewers: reviewers)
                    }) { succeeded in
                        guard succeeded else { return }
                        reviewerDraft = ""
                        showReviewerPopover = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(reviewerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
            }
        }
        .padding(20)
    }

    private func mergeBlockReason(_ bundle: GitHubPullRequestDetailBundle) -> String? {
        let pull = bundle.pullRequest
        if pull.draft == true { return "This pull request is still a draft." }
        if pull.mergeable == false { return "GitHub reports this branch can’t be merged cleanly." }
        if bundle.checks?.state == .failing { return "Checks are failing on this branch." }
        return nil
    }

    private func load() {
        loadTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        loadTask = Task { await load(generation: generation) }
    }

    private func load(generation: Int) async {
        guard generation == loadGeneration else { return }
        loading = true
        errorMessage = nil
        do {
            let loadedBundle = try await store.githubPullRequestDetail(root: root, number: number)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            bundle = loadedBundle
            if !editing {
                titleDraft = loadedBundle.pullRequest.title
                bodyDraft = loadedBundle.pullRequest.body ?? ""
            }
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            errorMessage = String(describing: error)
        }
        guard generation == loadGeneration else { return }
        loading = false
        loadTask = nil
    }

    private func mutate(
        _ operation: @escaping @MainActor () async -> Bool,
        onCompletion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        working = true
        Task {
            let succeeded = await operation()
            onCompletion(succeeded)
            load()
            working = false
        }
    }

    private func presentReview(_ action: GitHubReviewEvent) {
        reviewAction = action
        showingReviewComposer = true
    }

    private func latestReviews(_ reviews: [GitHubReview]) -> [GitHubReview] {
        var latest: [String: GitHubReview] = [:]
        for review in reviews where ["APPROVED", "CHANGES_REQUESTED", "COMMENTED"].contains(review.state.uppercased()) {
            let key = review.user?.login ?? "anonymous-\(review.id)"
            if let old = latest[key] {
                let oldDate = old.submittedAt ?? .distantPast
                let newDate = review.submittedAt ?? .distantPast
                if newDate > oldDate || (newDate == oldDate && review.id > old.id) { latest[key] = review }
            } else { latest[key] = review }
        }
        return latest.values.sorted { ($0.user?.login ?? "") < ($1.user?.login ?? "") }
    }

    private func reviewGlyph(_ state: String) -> String {
        switch state.uppercased() {
        case "APPROVED": "checkmark.circle.fill"
        case "CHANGES_REQUESTED": "xmark.circle.fill"
        case "COMMENTED": "text.bubble.fill"
        default: "circle"
        }
    }

    private func reviewTint(_ state: String) -> Color {
        switch state.uppercased() {
        case "APPROVED": palette.success
        case "CHANGES_REQUESTED": palette.danger
        default: palette.attention
        }
    }

    private func reviewLabel(_ state: String) -> String {
        switch state.uppercased() {
        case "APPROVED": "approved"
        case "CHANGES_REQUESTED": "requested changes"
        case "COMMENTED": "commented"
        default: state.lowercased()
        }
    }
}

private struct PullRequestFileRow: View {
    @Environment(\.appPalette) private var palette
    let file: GitHubPullRequestFile
    @State private var expanded = false
    @State private var showAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                    Text(file.filename).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    statusBadge
                    Spacer()
                    Text("+\(file.additions)").font(.caption.monospacedDigit()).foregroundStyle(palette.success)
                    Text("−\(file.deletions)").font(.caption.monospacedDigit()).foregroundStyle(palette.danger)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                if let patch = file.patch, !patch.isEmpty {
                    let lines = patch.components(separatedBy: .newlines)
                    let visible = showAll ? lines : Array(lines.prefix(220))
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visible.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(patchTint(line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(8)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                    if !showAll && lines.count > visible.count {
                        Button("Show \(lines.count - visible.count) more lines") { showAll = true }
                            .buttonStyle(.borderless).font(.caption)
                    }
                } else {
                    Text("GitHub did not provide a patch for this file.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 9)
    }

    private var statusBadge: some View {
        Text(file.status)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }

    private func patchTint(_ line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .secondary }
        if line.hasPrefix("+") { return palette.success }
        if line.hasPrefix("-") { return palette.danger }
        return AppTheme.primaryText
    }
}

private struct ReviewCommentPathGroup {
    let path: String
    let comments: [GitHubReviewComment]
}

private extension Array where Element == GitHubReviewComment {
    var groupedByPath: [ReviewCommentPathGroup] {
        Dictionary(grouping: self, by: \.path)
            .map { ReviewCommentPathGroup(path: $0.key, comments: $0.value.sorted { $0.createdAt < $1.createdAt }) }
            .sorted { $0.path < $1.path }
    }
}

private struct ReviewComposer: View {
    let action: GitHubReviewEvent
    @Binding var reviewBody: String
    let submit: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextEditor(text: $reviewBody)
                .font(.system(size: 13))
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button(title) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(requiresBody
                        && reviewBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var title: String {
        switch action {
        case .approve: "Approve"
        case .requestChanges: "Request changes"
        case .comment: "Submit review comment"
        }
    }

    private var requiresBody: Bool {
        switch action {
        case .approve: false
        case .requestChanges, .comment: true
        }
    }
}
