import SwiftUI
import NucleicCore

/// A PR-level comment Nucleic knows was requested but has not yet read back from GitHub's timeline.
/// It intentionally has no synthetic GitHub id: the real model replaces this row once the detail
/// endpoint returns a matching server comment.
struct PullRequestPendingIssueComment: Identifiable, Equatable {
    let mutationID: UUID
    let body: String
    let author: String?
    let startedAt: Date

    var id: UUID { mutationID }

    func isConfirmed(by comments: [GitHubIssueComment], viewerLogin: String?) -> Bool {
        // Intercepted `gh` events arrive after the process exits and do not carry its start time.
        // Leave enough room for a slow network request without letting an old same-body comment
        // from earlier work falsely retire this row.
        let earliest = startedAt.addingTimeInterval(-60)
        return comments.contains { comment in
            guard comment.body == body, comment.createdAt >= earliest else { return false }
            guard let viewerLogin else { return true }
            return comment.user?.login.caseInsensitiveCompare(viewerLogin) == .orderedSame
        }
    }
}

/// Retry pacing for GitHub's eventually-consistent PR read endpoints. The delays are incremental:
/// the final attempt lands at about one minute, while the first three cover the normal fast path.
enum PullRequestMutationRefreshPolicy {
    static let retryDelays: [TimeInterval] = [0, 1, 2, 4, 8, 15, 30]

    static func isRelevant(
        _ event: GitHubPullRequestMutationEvent, root: String, number: Int
    ) -> Bool {
        event.root == root && (event.number == nil || event.number == number)
    }
}

/// The complete, on-demand GitHub view for one pull request. List snapshots stay deliberately
/// light; this view asks for comments, files, commits, reviews, and the authoritative merge
/// state only when someone opens it.
///
/// One view, three hostings (``Chrome``). The in-chat PR chip and the project card still put it up
/// as a fixed-size sheet with the segmented Overview/Conversation/Commits/Files layout; the
/// Version tab shows it as a page in the detail pane, where the tabs are gone (they hid review
/// state behind a click) in favour of one continuous scroll beside a status rail. The loads,
/// the state, and the store intents are shared — only the chrome differs.
struct PullRequestDetailView: View {
    /// Where this view is hosted.
    enum Chrome {
        /// A modal over a chat or a project page: fixed size, segmented sections, action footer.
        case sheet
        /// A page in the window's detail pane: fills the pane, actions pinned in a header strip,
        /// everything in one scroll with a trailing status rail.
        case pane
        /// A panel beside the chat: the pane layout minus its own title band, because
        /// `PanelContainer` already draws one and two stacked headers in a 300pt column is most of
        /// the column. The rail folds itself below `railBreakpoint`, so nothing else changes.
        case panel

        /// Whether this hosting draws the tall title band over the content.
        var drawsOwnHeader: Bool { self != .panel }
    }

    @Environment(AppStore.self) private var store
    @Environment(\.appPalette) private var palette
    /// Only meaningful in `.sheet` chrome: handing a review thread to a chat navigates the window
    /// behind this view, so the sheet has to get out of the way (see `addressInChat`).
    @Environment(\.dismiss) private var dismiss
    /// Only used to auto-dock the Pull Request panel on the chat this view just created — the
    /// one place the PR side reaches into the chat side's arrangement.
    @Environment(PanelLayoutStore.self) private var panels

    let root: String
    let number: Int
    let summary: GitHubPullRequest?
    let chrome: Chrome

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
    @State private var pendingReviews = PendingReviewStore.shared
    @State private var threadFilter = PRThreadFilter.all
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
    /// Cursor into `AppStore.githubPullRequestMutationEvents`. Optional until the view's task has
    /// deliberately skipped historical writes that happened before this page opened.
    @State private var lastMutationSequence: UInt64?
    @State private var pendingIssueComments: [PullRequestPendingIssueComment] = []
    @State private var mutationRefreshTask: Task<Void, Never>?
    /// A thread handoff in flight ("Address in chat…") — creating the chat cuts a worktree, so the
    /// action is held down until it lands rather than inviting a second click.
    @State private var addressingThread = false
    /// The chats working on this pull request, newest-first — see `PullRequestChatLinks`. Loaded
    /// beside the bundle and again once the bundle lands, because the head-ref half of the join
    /// isn't answerable until we know the head ref.
    @State private var linkedChats: [Session] = []
    /// A "New chat for this PR" in flight. Same reason as `addressingThread`: it cuts a worktree.
    @State private var startingChat = false
    // Pane-only disclosure state. Commits stay closed (a long list nobody scrolled for), checks
    // open (the rail's whole job is telling you whether this can ship), and the collapsed rail
    // opens on the narrow layout because otherwise its contents have nowhere else to be.
    @State private var commitsExpanded = false
    @State private var checksExpanded = true
    @State private var statusExpanded = true

    /// Below this pane width the status rail stops being a column and folds into the main scroll
    /// as a collapsible section — a rail plus a diff in less than this reads as two cramped strips.
    private static let railBreakpoint: CGFloat = 700
    private static let railWidth: CGFloat = 300

    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case conversation = "Conversation"
        case commits = "Commits"
        case files = "Files"

        var id: String { rawValue }
    }

    init(root: String, number: Int, summary: GitHubPullRequest? = nil, chrome: Chrome = .sheet) {
        self.root = root
        self.number = number
        self.summary = summary
        self.chrome = chrome
    }

    /// The detail pane's entry point: the selection `AppStore.openPullRequestDetail(root:number:)`
    /// recorded, carrying the list snapshot the opener already had (if any).
    init(selection: AppStore.PullRequestSelection, chrome: Chrome = .pane) {
        self.init(
            root: selection.root, number: selection.number, summary: selection.summary,
            chrome: chrome)
    }

    var body: some View {
        hosted
            .task(id: "\(root)#\(number)") {
                mutationRefreshTask?.cancel()
                pendingIssueComments = []
                lastMutationSequence = store.githubPullRequestMutationSequence
                load()
            }
            .onChange(of: store.githubPullRequestMutationSequence) { _, sequence in
                consumePullRequestMutationEvents(through: sequence)
            }
            .onDisappear {
                loadGeneration += 1
                loadTask?.cancel()
                loadTask = nil
                mutationRefreshTask?.cancel()
                mutationRefreshTask = nil
            }
            .sheet(isPresented: $showingReviewComposer) {
                if let pull = bundle?.pullRequest ?? summary {
                    PendingReviewSubmitSheet(
                        pendingReviews: pendingReviews,
                        root: root,
                        number: number,
                        currentHeadSHA: pull.head.sha,
                        initialEvent: reviewAction ?? .comment,
                        submit: submitPendingReview)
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
                Button("Close pull request", role: .destructive) {
                    mutate { await store.githubClosePullRequest(root: root, number: number) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This closes the pull request without merging it. You can reopen it later.")
            }
    }

    @ViewBuilder private var hosted: some View {
        switch chrome {
        case .sheet: sheetChrome
        case .pane, .panel: paneChrome
        }
    }

    // MARK: Sheet chrome

    private var sheetChrome: some View {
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
    }

    // MARK: Pane chrome

    private var paneChrome: some View {
        VStack(spacing: 0) {
            // The one PR we know about, even before the bundle lands: the list snapshot. Keeps the
            // page from opening on a bare spinner when the opener had a row to hand.
            if let pull = bundle?.pullRequest ?? summary, chrome.drawsOwnHeader {
                paneHeader(pull)
                Divider()
            } else if let pull = bundle?.pullRequest ?? summary {
                panelActionStrip(pull)
                Divider()
            }
            if let bundle {
                paneContent(bundle)
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Couldn’t Load Pull Request", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") { load() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Loading pull request…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A panel is not a page: the window's title belongs to whatever the detail pane is
        // showing behind the chat, and a docked PR panel must not rename it.
        .navigationTitle(chrome == .panel ? "" : paneNavigationTitle)
    }

    /// The panel's stand-in for `paneHeader`: `PanelContainer` already writes "Pull Request" and
    /// `#N · Open` above this, so only the *actions* are missing. Horizontally scrollable because
    /// a docked column is often narrower than merge + review + refresh, and a clipped Review… is
    /// worse than one the user nudges into view.
    private func panelActionStrip(_ pull: GitHubPullRequest) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            paneActions(pull).padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(AppTheme.surface)
    }

    private var paneNavigationTitle: String {
        guard let title = (bundle?.pullRequest ?? summary)?.title else {
            return "Pull Request #\(number)"
        }
        return "Pull Request #\(number) — \(title)"
    }

    /// The scrolling body: description → discussion → commits → files, with the status rail
    /// alongside it when there's room and folded into the top of the scroll when there isn't.
    private func paneContent(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= Self.railBreakpoint
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        // Same semantics as the project page's banner: when GitHub itself is
                        // degraded (signed out, token rejected, rate-limited) say so once, above
                        // everything, rather than letting each section render an empty state that
                        // looks like "nothing to show".
                        if let notice = availabilityNotice {
                            GitHubAvailabilityBanner(notice: notice)
                        }
                        if !wide { collapsedStatus(bundle) }
                        descriptionSection(bundle)
                        discussionSection(bundle)
                        commitsSection(bundle)
                        filesSection(bundle: bundle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                if wide {
                    Divider()
                    ScrollView {
                        statusRail(bundle).padding(16)
                    }
                    .frame(width: Self.railWidth)
                }
            }
        }
    }

    /// GitHub-wide degradation for this repo, if the poller has recorded any.
    private var availabilityNotice: GitHubAvailabilityNotice? {
        guard let snapshot = store.githubSnapshot(root: root) else { return nil }
        return GitHubAvailabilityNotice(snapshot.availability)
    }

    // MARK: Pane header

    private func paneHeader(_ pull: GitHubPullRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(pull.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                Text("#\(pull.number)")
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(.secondary)
                statePill(pull)
                GitHubChecksPill(summary: bundle?.checks)
                Spacer(minLength: 12)
                paneActions(pull)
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
                Text("·")
                HStack(spacing: 8) {
                    stat("+\(pull.additions ?? 0)", tint: palette.success)
                    stat("−\(pull.deletions ?? 0)", tint: palette.danger)
                    stat("\(pull.changedFiles ?? 0) files", tint: .secondary)
                }
                if bundle?.incomplete == true {
                    Label("Some data unavailable", systemImage: "exclamationmark.circle")
                        .help("GitHub didn’t return every part of this pull request — refresh to try again.")
                }
                Spacer(minLength: 0)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface)
    }

    /// The pinned actions. Deliberately *not* hoisted into the window toolbar: the detail pane's
    /// toolbar is the window's (sidebar, home, add-project, activity), and pushing per-page items
    /// into it reflows that cluster every time the page changes.
    @ViewBuilder private func paneActions(_ pull: GitHubPullRequest) -> some View {
        HStack(spacing: 8) {
            if pull.isOpen {
                // Nothing pending is not a review in progress, so there is nothing to finish —
                // the button disappears rather than offering "Finish Review · 0", and the
                // Review… menu takes over the one prominent slot in this cluster.
                let pendingCount = pendingReviews.count(root: root, number: number)
                if pendingCount > 0 {
                    Button {
                        presentReview(.comment)
                    } label: {
                        Label(
                            "Finish Review · \(pendingCount)",
                            systemImage: "checkmark.seal")
                    }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .disabled(working)
                }

                Menu {
                    ForEach(GitHubMergeMethod.allCases, id: \.self) { method in
                        Button(method.actionTitle) { selectedMergeMethod = method }
                    }
                } label: {
                    Label(mergeButtonTitle, systemImage: "arrow.triangle.merge")
                } primaryAction: {
                    showMergeConfirmation = true
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .disabled(mergeBlocked || working)
                .help(mergeBlockReason ?? "Merge this pull request")

                if pendingCount > 0 {
                    reviewEntryMenu
                        .menuStyle(.borderedButton)
                        .fixedSize()
                        .disabled(working)
                } else {
                    reviewEntryMenu
                        .menuStyle(.button)
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .disabled(working)
                }

                newChatMenu(pull)
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .disabled(startingChat)
            }

            // A refresh of an already-loaded page keeps the content on screen, so this is the
            // only sign anything is happening.
            if loading && bundle != nil {
                ProgressView().controlSize(.mini)
            }

            Button { load() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(loading || working)
                .help("Refresh")

            if let url = pull.htmlURL.flatMap(URL.init(string:)) {
                Link(destination: url) { Image(systemName: "arrow.up.forward.app") }
                    .help("Open on GitHub")
            }

            Menu {
                if pull.isOpen {
                    Button("Close pull request", role: .destructive) { showCloseConfirmation = true }
                } else if pull.merged != true {
                    Button("Reopen") {
                        mutate { await store.githubReopenPullRequest(root: root, number: number) }
                    }
                }
                if let url = pull.htmlURL.flatMap(URL.init(string:)) {
                    Link("Open on GitHub", destination: url)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { load() }
                if chrome == .pane {
                    // Leaves the page without picking anything else — the detail pane falls back
                    // to the home dashboard, which is where the other selections already are.
                    // A panel closes from its own header instead, and closing the *page* from a
                    // panel would dismiss something the user isn't even looking at.
                    Button("Close page", systemImage: "xmark") { store.closePullRequestDetail() }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("More pull request actions")
        }
        .controlSize(.small)
    }

    /// The entry point into a review, shared by the pane header and the sheet's comment box.
    /// `checkmark.seal` belongs to *finishing* a review (the Finish Review button and the submit
    /// sheet); starting one is composing, which is what `text.bubble` means everywhere else on
    /// this surface (the inline composer's own header, the per-file thread count).
    private var reviewEntryMenu: some View {
        Menu {
            Button("Approve") { presentReview(.approve) }
            Button("Request changes") { presentReview(.requestChanges) }
            Button("Comment") { presentReview(.comment) }
        } label: {
            Label("Review…", systemImage: "text.bubble")
        }
    }

    private var mergeButtonTitle: String { selectedMergeMethod.actionTitle }

    /// The block reason for whatever we currently know about the PR — `nil` both when nothing
    /// blocks the merge and when the bundle hasn't landed yet (the button is disabled anyway).
    private var mergeBlockReason: String? {
        guard let bundle else { return nil }
        return PullRequestPresentation.mergeBlockReason(
            pull: bundle.pullRequest, checks: bundle.checks)
    }

    private var mergeBlocked: Bool { bundle == nil || mergeBlockReason != nil }

    // MARK: Status rail

    /// Review state, checks, and mergeability — everything the segmented layout used to hide
    /// behind the Overview tab, kept in view while you read the diff.
    private func statusRail(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            mergeCard(bundle)
            chatsCard(bundle.pullRequest)
            reviewCard(bundle)
            checksCard(bundle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Chats

    /// The chats working on this pull request, and the way to start another.
    ///
    /// Nucleic's own half of the linkage: nothing here is written to GitHub, so this card *is* the
    /// PR-side link. Rows open the chat; the menu starts a new one already standing on the head
    /// branch. See `PullRequestChatLinks` for what counts as linked.
    private func chatsCard(_ pull: GitHubPullRequest) -> some View {
        railCard("Chats") {
            if linkedChats.isEmpty {
                Text("No chats on this pull request yet.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(linkedChats, id: \.id) { session in
                    chatRow(session, pull: pull)
                }
            }
            newChatMenu(pull)
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
                .disabled(startingChat)
        }
    }

    private func chatRow(_ session: Session, pull: GitHubPullRequest) -> some View {
        Button {
            store.openSessionID = session.id
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.title).font(.callout).lineLimit(1)
                    if let branch = session.branch {
                        Text(branch)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 6)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Open this chat")
    }

    /// "New Chat" and its three intents. The chat is cut from the pull request's head branch and
    /// ships back into it; a nonblank intent starts its generated prompt immediately.
    private func newChatMenu(_ pull: GitHubPullRequest) -> some View {
        Menu {
            ForEach(PullRequestChatPrompt.Intent.allCases) { intent in
                Button(intent.label, systemImage: intent.systemImage) {
                    startChat(intent, pull: pull)
                }
            }
        } label: {
            Label("New Chat", systemImage: "plus.bubble")
        }
        .help("Start a chat on \(pull.head.ref) linked to this pull request")
    }

    /// Hand the pull request to a fresh chat. The prompt is built here (in the view that has the
    /// file list) and handed to the store, which owns the git facts — including whether the head
    /// branch was reachable at all, which changes what the draft has to say.
    private func startChat(_ intent: PullRequestChatPrompt.Intent, pull: GitHubPullRequest) {
        let files = bundle?.files ?? []
        startingChat = true
        Task {
            let opened = await store.newChatForPullRequest(root: root, pull: pull) { headAvailable in
                PullRequestChatPrompt.draft(
                    intent: intent, pull: pull, files: files,
                    headAvailableLocally: headAvailable)
            }
            startingChat = false
            guard opened != nil else { return }
            await reloadLinkedChats()
            // The panel is the chat's link back to this pull request, so the chat it just created
            // opens with it already docked. Once.
            panels.revealPullRequest()
            // The pane hostings navigate under this page; the sheet is over a chat that just
            // changed behind it, so it has to close for the handoff to be visible at all.
            if chrome == .sheet { dismiss() }
        }
    }

    /// The narrow-window form of the rail: the same cards, folded into the top of the scroll.
    private func collapsedStatus(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        DisclosureGroup(isExpanded: $statusExpanded) {
            statusRail(bundle).padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Text("Status").font(.headline)
                GitHubChecksPill(summary: bundle.checks)
            }
        }
    }

    private func mergeCard(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        let pull = bundle.pullRequest
        let reason = PullRequestPresentation.mergeBlockReason(pull: pull, checks: bundle.checks)
        return railCard("Mergeability") {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: reason == nil ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(reason == nil ? palette.success : palette.attention)
                Text(PullRequestPresentation.mergeabilityHeadline(pull: pull, checks: bundle.checks))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = PullRequestPresentation.mergeableStateDescription(pull) {
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if pull.isOpen {
                // The merge commit's title/message live here rather than in the header: they're
                // optional, rarely touched, and the confirmation dialog can't host text fields.
                if selectedMergeMethod != .rebase {
                    VStack(spacing: 6) {
                        TextField("Commit title (optional)", text: $mergeTitle)
                        TextField("Message (optional)", text: $mergeMessage)
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .controlSize(.small)
                }
                Button(pull.draft == true ? "Ready for review" : "Convert to draft") {
                    mutate {
                        await store.githubSetPRDraft(
                            root: root, number: number, nodeID: pull.nodeID, draft: pull.draft != true)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(working)
            }
        }
    }

    private func reviewCard(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        let latest = PullRequestPresentation.latestReviews(bundle.reviews)
        let requested = PullRequestPresentation.requestedReviewerNames(bundle.requestedReviewers)
        return railCard("Reviews") {
            if latest.isEmpty {
                Text("No reviews yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(latest, id: \.id) { review in
                    HStack(spacing: 8) {
                        Image(systemName: PullRequestPresentation.reviewGlyph(review.state))
                            .foregroundStyle(
                                PullRequestPresentation.reviewTint(review.state, palette: palette))
                            .frame(width: 14)
                        Text(review.user?.login ?? "Deleted user").font(.callout).lineLimit(1)
                        Spacer(minLength: 6)
                        Text(PullRequestPresentation.reviewLabel(review.state))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            Text(requested.isEmpty ? "No reviewers requested." : requested.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if bundle.pullRequest.isOpen {
                Button("Request reviewers…") { showReviewerPopover = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(working)
                    .popover(isPresented: $showReviewerPopover) { reviewerPopover }
            }
        }
    }

    private func checksCard(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        railCard("Checks") {
            if let checks = bundle.checks, !checks.entries.isEmpty {
                DisclosureGroup(isExpanded: $checksExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(checks.entries.enumerated()), id: \.offset) { _, entry in
                            checkRow(entry)
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    GitHubChecksPill(summary: checks)
                }
            } else if bundle.checks != nil {
                Text("No checks reported.").font(.callout).foregroundStyle(.secondary)
            } else {
                // A missing summary means "not fetched", never "green" — say so rather than
                // rendering a reassuring blank.
                Text("Checks not fetched for this pull request.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func checkRow(_ entry: GitHubCheckEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: GitHubRunPresentation.glyph(status: entry.status, conclusion: entry.conclusion))
                .foregroundStyle(
                    GitHubRunPresentation.tint(
                        status: entry.status, conclusion: entry.conclusion, palette: palette))
                .frame(width: 14)
            Text(entry.name).font(.caption).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Text(GitHubRunPresentation.label(status: entry.status, conclusion: entry.conclusion))
                .font(.caption2).foregroundStyle(.secondary)
            if let url = entry.detailsURL.flatMap(URL.init(string:)) {
                Link("Details", destination: url).font(.caption2)
            }
        }
    }

    private func railCard<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(AppTheme.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    // MARK: Pane sections

    private func paneSection<Content: View>(
        _ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content
    ) -> some View {
        paneSection(title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }

    private func paneSection<Accessory: View, Content: View>(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.headline)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                accessory()
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func descriptionSection(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        paneSection("Description") {
            editToggle(bundle)
        } content: {
            descriptionBody(bundle)
        }
    }

    /// PR-level discussion: issue comments followed by server-side review threads rendered in
    /// place. A thread stays useful here even when its line is outdated or absent from the patch.
    private func discussionSection(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        let comments = bundle.issueComments.sorted { $0.createdAt < $1.createdAt }
        return paneSection("Discussion", subtitle: discussionCountLabel(bundle)) {
            VStack(alignment: .leading, spacing: 14) {
                if comments.isEmpty && pendingIssueComments.isEmpty && bundle.reviewThreads.isEmpty {
                    Text("No conversation yet.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(comments, id: \.id) { comment in
                    commentCard(author: comment.user?.login, date: comment.createdAt, body: comment.body)
                }
                ForEach(pendingIssueComments) { comment in
                    commentCard(author: comment.author, body: comment.body, pending: true)
                }
                if !bundle.reviewThreads.isEmpty { threadDiscussion(bundle) }
                commentComposer
            }
        }
    }

    private func commitsSection(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        DisclosureGroup(isExpanded: $commitsExpanded) {
            commits(bundle.commits).padding(.top, 6)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Commits").font(.headline)
                Text("\(bundle.commits.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    /// **Seam** — the changed-files section in both hostings. The renderer owns its heading,
    /// viewed count, layout control, parsing cache, and file cards; this builder only selects the
    /// hosting-appropriate initial layout.
    private func filesSection(bundle: GitHubPullRequestDetailBundle) -> some View {
        let initialLayout: PRDiffLayout = switch chrome {
        case .pane: .sideBySide
        // A docked column has no room for two gutters side by side.
        case .sheet, .panel: .unified
        }
        return VStack(alignment: .leading, spacing: 10) {
            if pendingReviews.isStale(
                root: root, number: number, currentHeadSHA: bundle.pullRequest.head.sha)
            {
                PRReviewStaleHeadBanner()
            }
            PullRequestDiffView(
                files: bundle.files,
                initialLayout: initialLayout,
                threads: bundle.reviewThreads,
                reviewComments: bundle.reviewComments,
                pendingReviews: pendingReviews,
                root: root,
                number: number,
                headSHA: bundle.pullRequest.head.sha,
                postNow: postReviewComment,
                reply: replyToReviewComment,
                setResolved: setReviewThreadResolved,
                additionalThreadActions: addressInChatAction(bundle))
        }
    }

    private func discussionCountLabel(_ bundle: GitHubPullRequestDetailBundle) -> String? {
        let total = bundle.issueComments.count + pendingIssueComments.count
            + bundle.reviewThreads.count
        return total == 0 ? nil : "\(total) conversation\(total == 1 ? "" : "s")"
    }

    // MARK: Sheet header

    private func header(_ pull: GitHubPullRequest) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("#\(pull.number) \(pull.title)")
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                statePill(pull)
                Spacer(minLength: 8)
                Menu {
                    // Also in the Overview's Chats card, but the sheet's other three sections
                    // would otherwise hide it behind a tab switch.
                    Menu("New Chat for This PR") {
                        ForEach(PullRequestChatPrompt.Intent.allCases) { intent in
                            Button(intent.label, systemImage: intent.systemImage) {
                                startChat(intent, pull: pull)
                            }
                        }
                    }
                    .disabled(startingChat)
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
        let state = PullRequestPresentation.lifecycle(pull)
        let tint = PullRequestPresentation.tint(state, palette: palette)
        return Text(state.rawValue)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }

    // MARK: Sheet sections

    @ViewBuilder private func sectionContent(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        switch section {
        case .overview: overview(bundle)
        case .conversation: conversation(bundle)
        case .commits: commits(bundle.commits)
        case .files: filesSection(bundle: bundle)
        }
    }

    private func overview(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeading("Description") { editToggle(bundle) }
            descriptionBody(bundle)

            // Carries its own heading (`railCard`), so unlike its neighbours here it needs no
            // `sectionHeading` above it.
            chatsCard(bundle.pullRequest)

            if let checks = bundle.checks { checksList(checks) }
            reviewList(bundle.reviews)
            requestedReviewers(bundle.requestedReviewers)
        }
    }

    /// The Edit/Cancel affordance over the description, shared by both hostings.
    private func editToggle(_ bundle: GitHubPullRequestDetailBundle) -> some View {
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

    /// The description itself — the editor when editing, the rendered body otherwise.
    @ViewBuilder private func descriptionBody(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        if editing {
            VStack(alignment: .leading, spacing: 10) {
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
            }
        } else if let body = bundle.pullRequest.body?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !body.isEmpty {
            MarkdownText(markdown: body, bodySize: 13)
                .textSelection(.enabled)
        } else {
            Text("No description.").font(.callout).foregroundStyle(.secondary)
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
            let latest = PullRequestPresentation.latestReviews(reviews)
            if latest.isEmpty {
                Text("No reviews yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(latest, id: \.id) { review in
                    HStack(spacing: 8) {
                        Image(systemName: PullRequestPresentation.reviewGlyph(review.state))
                            .foregroundStyle(
                                PullRequestPresentation.reviewTint(review.state, palette: palette))
                            .frame(width: 14)
                        Text(review.user?.login ?? "Deleted user").font(.callout)
                        Text(PullRequestPresentation.reviewLabel(review.state))
                            .font(.caption2).foregroundStyle(.secondary)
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
            let names = PullRequestPresentation.requestedReviewerNames(reviewers)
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
            if comments.isEmpty && pendingIssueComments.isEmpty && bundle.reviewThreads.isEmpty {
                Text("No conversation yet.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(comments, id: \.id) { comment in
                commentCard(author: comment.user?.login, date: comment.createdAt, body: comment.body)
            }
            ForEach(pendingIssueComments) { comment in
                commentCard(author: comment.author, body: comment.body, pending: true)
            }
            if !bundle.reviewThreads.isEmpty { threadDiscussion(bundle) }
            Divider()
            commentComposer
        }
    }

    private func threadDiscussion(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        PRDiscussionThreadsView(
            threads: bundle.reviewThreads,
            reviewComments: reviewCommentLookup(bundle),
            filter: $threadFilter,
            reply: replyToReviewComment,
            setResolved: setReviewThreadResolved,
            additionalActions: addressInChatAction(bundle))
    }

    /// The comment box. In the sheet it carries the Review… menu too; in the pane those actions
    /// are pinned in the header, so the box is just a box.
    private var commentComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $commentDraft)
                .font(.system(size: 13))
                .frame(minHeight: 74)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
            HStack {
                if chrome == .sheet {
                    reviewEntryMenu.menuStyle(.borderedButton)
                }
                Spacer()
                Text("⌘↵ comment").font(.caption2).foregroundStyle(.tertiary)
                Button("Comment") {
                    let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    mutate({
                        await store.githubAddPRComment(root: root, number: number, body: text)
                    }) { succeeded in
                        if succeeded { commentDraft = "" }
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || working)
            }
        }
    }

    private func commentCard(
        author: String?, date: Date? = nil, body: String, pending: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(author ?? "Deleted user").font(.caption.weight(.semibold))
                if pending {
                    ProgressView()
                        .controlSize(.mini)
                        .help("Waiting for GitHub to include this comment in the discussion")
                } else if let date {
                    Text(githubRelativeTime(date)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            MarkdownText(markdown: body, bodySize: 13).textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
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

    // MARK: Footer actions

    private func footer(_ bundle: GitHubPullRequestDetailBundle) -> some View {
        let pull = bundle.pullRequest
        let blockReason = PullRequestPresentation.mergeBlockReason(pull: pull, checks: bundle.checks)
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
                    Label(mergeButtonTitle, systemImage: "arrow.triangle.merge")
                }
                .menuStyle(.borderedButton)
                .disabled(blockReason != nil || working || !pull.isOpen)
                .help(blockReason ?? "Merge this pull request")
                Button("Merge") { showMergeConfirmation = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(blockReason != nil || working || !pull.isOpen)
                    .help(blockReason ?? "Merge this pull request")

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

    private func reviewCommentLookup(
        _ bundle: GitHubPullRequestDetailBundle
    ) -> [Int64: GitHubReviewComment] {
        Dictionary(
            bundle.reviewComments.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
    }

    // MARK: Address in chat

    /// **Seam** — the per-thread action both thread hostings render through
    /// `PRReviewThreadView.additionalActions` (the Discussion list and the inline threads in the
    /// diff). Nucleic's answer to leaving for github.com: the conversation becomes a prompt in a
    /// chat that is already standing on the branch under review.
    ///
    /// Built once per bundle — the REST/GraphQL comment join is per-bundle work, not per-thread.
    private func addressInChatAction(
        _ bundle: GitHubPullRequestDetailBundle
    ) -> @MainActor (GitHubReviewThread) -> AnyView {
        let comments = reviewCommentLookup(bundle)
        let pull = bundle.pullRequest
        return { thread in
            AnyView(
                Button("Address in chat…", systemImage: "bubble.left.and.bubble.right") {
                    self.addressInChat(thread: thread, pull: pull, comments: comments)
                }
                .buttonStyle(.bordered)
                .disabled(self.addressingThread)
                .help("Quote this thread into the chat on \(pull.head.ref)")
            )
        }
    }

    /// Hand `thread` to a chat: the local, non-archived chat already checked out on the pull
    /// request's head branch, else a new chat in the project cut from that head. The quote is
    /// *sent*, not parked: the thread is already the instruction, so the agent starts on it the way
    /// the "New Chat" intents do, and the transcript renders it as a pull-request card rather than
    /// a bubble of words the user never typed (`PullRequestHandoffCard`). Reverting on that card is
    /// what takes it back.
    ///
    /// The head-ref join is the Version tab's rule (`VersionPanelView`'s branch → chat link):
    /// exact match on `Session.branch`, archived chats excluded, and — because `sessions(for:)` is
    /// newest-first — the most recently updated chat wins a branch two of them share.
    private func addressInChat(
        thread: GitHubReviewThread,
        pull: GitHubPullRequest,
        comments: [Int64: GitHubReviewComment]
    ) {
        // `errorMessage` is the *load* failure surface (it renders only while there is no bundle,
        // behind a Retry), so a handoff failure goes to the store's transient bubble — the same
        // place `openChat` reports a chat it couldn't create.
        guard let project = store.projects.first(where: { $0.rootPath == root }) else {
            store.lastError = "This pull request's repository isn't one of Nucleic's projects."
            return
        }
        let quote = Self.chatHandoffQuote(thread: thread, pull: pull, comments: comments)
        addressingThread = true
        Task {
            let existing = await store.sessions(for: project.id)
                .first { !$0.archived && $0.branch == pull.head.ref }
            let opened = await store.openChat(
                existing?.id, orNewIn: project, base: GitRef(pull.head.ref), message: quote)
            addressingThread = false
            // The pane hostings navigate under this page; the sheet is over a chat that just
            // changed behind it, so it has to close for the handoff to be visible at all.
            if opened != nil, chrome == .sheet { dismiss() }
        }
    }

    /// The handoff prompt: where the comment sits, the diff it sits on, who said what, and the one
    /// instruction naming the branch. Markdown under a `PullRequestHandoff` marker line — it is
    /// sent as the chat's next message and renders as a card, so the header carries the facts that
    /// card's chrome needs (which thread, which PR, who is in it).
    ///
    /// The anchor is a single line: GitHub's REST review comment carries no multi-line start, so a
    /// range comment is quoted at its last line (the line GitHub itself anchors it to) with the
    /// hunk supplying the surrounding span.
    static func chatHandoffQuote(
        thread: GitHubReviewThread,
        pull: GitHubPullRequest,
        comments: [Int64: GitHubReviewComment]
    ) -> String {
        let bodies = thread.comments.compactMap { identity in
            identity.databaseID.flatMap { comments[$0] }
        }
        let anchor = thread.line ?? bodies.first?.line ?? bodies.first?.originalLine
        let location = anchor.map { "\(thread.path):\($0)" } ?? thread.path
        var lines = ["Review feedback on `\(location)` in #\(pull.number) \(pull.title)"]
        if let hunk = bodies.first?.diffHunk, !hunk.isEmpty {
            lines.append(contentsOf: ["", "```diff", hunk, "```"])
        }
        for comment in bodies {
            lines.append("")
            lines.append("@\(comment.user?.login ?? "unknown"): \(comment.body)")
        }
        lines.append(contentsOf: [
            "", "Address this review feedback on branch `\(pull.head.ref)`.",
        ])
        // Deduplicated in order: a thread is usually one person answering themselves, and the card
        // names participants rather than counting comments.
        var seen = Set<String>()
        let participants = bodies.compactMap { $0.user?.login }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let handoff = PullRequestChatPrompt.handoff(
            .reviewThread, pull: pull, location: location, participants: participants)
        return handoff.prefixed(lines.joined(separator: "\n"))
    }

    private func postReviewComment(
        anchor: PendingReviewAnchor,
        body: String
    ) async -> String? {
        guard let headSHA = bundle?.pullRequest.head.sha else {
            return "The pull request head is not available yet."
        }
        let succeeded = await store.githubCreateReviewComment(
            root: root,
            number: number,
            body: body,
            commitID: headSHA,
            path: anchor.path,
            line: anchor.line,
            side: anchor.side.githubSide,
            startLine: anchor.startLine,
            startSide: anchor.startSide?.githubSide)
        guard succeeded else {
            return store.lastError ?? "GitHub couldn’t post this review comment."
        }
        return nil
    }

    private func replyToReviewComment(commentID: Int64, body: String) async -> String? {
        let succeeded = await store.githubReplyToReviewComment(
            root: root, number: number, commentID: commentID, body: body)
        guard succeeded else {
            return store.lastError ?? "GitHub couldn’t post this reply."
        }
        return nil
    }

    private func setReviewThreadResolved(threadNodeID: String, resolved: Bool) async -> String? {
        let succeeded = await store.githubSetReviewThreadResolved(
            root: root, number: number, threadNodeID: threadNodeID, resolved: resolved)
        guard succeeded else {
            return store.lastError ?? "GitHub couldn’t update this thread."
        }
        return nil
    }

    private func submitPendingReview(
        event: GitHubReviewEvent,
        body: String?,
        drafts: [PendingReviewDraft]
    ) async -> String? {
        let succeeded = await store.githubSubmitReview(
            root: root,
            number: number,
            event: event,
            body: body,
            comments: drafts.map(\.githubInput))
        pendingReviews.completeSubmission(
            root: root, number: number, succeeded: succeeded)
        guard succeeded else {
            return store.lastError ?? "GitHub couldn’t submit this review. Your drafts are still saved."
        }
        reviewAction = nil
        showingReviewComposer = false
        return nil
    }

    /// Consume every publication after our cursor. Observation may coalesce a native mutation's
    /// start and success into one view update, so reading only the latest event would lose the
    /// optimistic row entirely.
    private func consumePullRequestMutationEvents(through sequence: UInt64) {
        guard let previous = lastMutationSequence else {
            lastMutationSequence = sequence
            return
        }
        let events = store.githubPullRequestMutationEvents
            .filter { $0.sequence > previous && $0.sequence <= sequence }
            .sorted { $0.sequence < $1.sequence }
        lastMutationSequence = sequence

        for event in events where PullRequestMutationRefreshPolicy.isRelevant(
            event, root: root, number: number)
        {
            let trimmedBody = event.issueCommentBody?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            switch event.phase {
            case .started:
                if event.number == number, event.kind == "pr.comment",
                   let trimmedBody, !trimmedBody.isEmpty
                {
                    appendPendingIssueComment(for: event, body: trimmedBody)
                }
            case .succeeded:
                // An intercepted `gh` command has no started phase. If it named this PR and gave
                // us a literal body, create the same optimistic row native actions already have.
                if event.number == number, event.kind == "pr.comment",
                   let trimmedBody, !trimmedBody.isEmpty
                {
                    appendPendingIssueComment(for: event, body: trimmedBody)
                }
                beginMutationCatchUp()
            case .failed:
                pendingIssueComments.removeAll { $0.mutationID == event.mutationID }
            }
        }
    }

    private func appendPendingIssueComment(
        for event: GitHubPullRequestMutationEvent, body: String
    ) {
        guard !pendingIssueComments.contains(where: { $0.mutationID == event.mutationID }) else {
            return
        }
        pendingIssueComments.append(PullRequestPendingIssueComment(
            mutationID: event.mutationID,
            body: body,
            author: store.githubViewerLogin ?? "You",
            startedAt: event.startedAt))
    }

    /// Refresh immediately, then back off across GitHub's observed ~30-second propagation window.
    /// A newer action restarts the window; the existing pending rows remain and reconcile together.
    private func beginMutationCatchUp() {
        mutationRefreshTask?.cancel()
        mutationRefreshTask = Task {
            for delay in PullRequestMutationRefreshPolicy.retryDelays {
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                load()
            }
            mutationRefreshTask = nil
        }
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
            pendingIssueComments.removeAll {
                $0.isConfirmed(
                    by: loadedBundle.issueComments, viewerLogin: store.githubViewerLogin)
            }
            bundle = loadedBundle
            if !editing {
                titleDraft = loadedBundle.pullRequest.title
                bodyDraft = loadedBundle.pullRequest.body ?? ""
            }
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            errorMessage = error.localizedDescription
        }
        guard generation == loadGeneration else { return }
        loading = false
        loadTask = nil
        await reloadLinkedChats()
    }

    /// Re-derive the chats on this pull request. Cheap (one database read per call, no network)
    /// and always current, which is the point of deriving the join rather than storing it.
    private func reloadLinkedChats() async {
        guard let project = store.projects.first(where: { $0.rootPath == root }) else {
            linkedChats = []
            return
        }
        let sessions = await store.sessions(for: project.id)
        linkedChats = PullRequestChatLinks.chats(
            in: sessions, number: number, headRef: (bundle?.pullRequest ?? summary)?.head.ref)
    }

    private func mutate(
        _ operation: @escaping @MainActor () async -> Bool,
        onCompletion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        working = true
        Task {
            let succeeded = await operation()
            onCompletion(succeeded)
            working = false
        }
    }

    private func presentReview(_ action: GitHubReviewEvent) {
        reviewAction = action
        showingReviewComposer = true
    }
}

/// The pure derivations behind the PR views' chips and merge affordances — no view state, no
/// environment (a palette is passed in, never read), so each is a plain function that can be
/// checked without a window.
enum PullRequestPresentation {
    /// The one composite state a PR is in, in the order the UI resolves it: a draft reads as a
    /// draft even though GitHub also calls it open, and a merged PR reads as merged even though
    /// GitHub also calls it closed.
    enum Lifecycle: String {
        case draft = "Draft"
        case merged = "Merged"
        case open = "Open"
        case closed = "Closed"
    }

    static func lifecycle(_ pull: GitHubPullRequest) -> Lifecycle {
        if pull.draft == true { return .draft }
        if pull.merged == true { return .merged }
        return pull.isOpen ? .open : .closed
    }

    static func tint(_ state: Lifecycle, palette: AppPalette) -> Color {
        switch state {
        case .draft: .secondary
        case .merged: palette.accent
        case .open: palette.success
        case .closed: palette.danger
        }
    }

    /// Why merging is refused right now, or `nil` when nothing we can see blocks it. This is what
    /// disables the merge control and what its tooltip says.
    static func mergeBlockReason(pull: GitHubPullRequest, checks: GitHubCheckSummary?) -> String? {
        if pull.draft == true { return "This pull request is still a draft." }
        if pull.mergeable == false { return "GitHub reports this branch can’t be merged cleanly." }
        if checks?.state == .failing { return "Checks are failing on this branch." }
        return nil
    }

    /// The rail's one-line verdict.
    static func mergeabilityHeadline(pull: GitHubPullRequest, checks: GitHubCheckSummary?) -> String {
        if pull.merged == true { return "Merged." }
        if !pull.isOpen { return "Closed without merging." }
        return mergeBlockReason(pull: pull, checks: checks) ?? "Ready to merge."
    }

    /// GitHub's own `mergeable_state` word, spelled out; `nil` when GitHub didn't send one (it
    /// only computes this for the single-PR endpoint, and asynchronously at that), or when the PR
    /// is closed. GitHub commonly reports `unknown` for a merged PR because there is no longer a
    /// live mergeability calculation to display.
    static func mergeableStateDescription(_ pull: GitHubPullRequest) -> String? {
        guard pull.merged != true, pull.isOpen,
              let state = pull.mergeableState?.lowercased(), !state.isEmpty else { return nil }
        switch state {
        case "clean": return "GitHub: clean — no conflicts, requirements met."
        case "dirty": return "GitHub: conflicts with the base branch."
        case "blocked": return "GitHub: blocked by a branch requirement."
        case "behind": return "GitHub: behind the base branch."
        case "unstable": return "GitHub: mergeable, but a check failed or is still running."
        case "draft": return "GitHub: still a draft."
        case "unknown": return "GitHub is still working out whether this can merge."
        default: return "GitHub: \(state)."
        }
    }

    /// Each reviewer's *latest* verdict, name-sorted.
    ///
    /// GitHub returns every review event, so a reviewer who requested changes and then approved
    /// appears twice; showing both would read as one person blocking and approving at once.
    /// `PENDING` and `DISMISSED` are dropped — neither is a live verdict.
    static func latestReviews(_ reviews: [GitHubReview]) -> [GitHubReview] {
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

    /// Requested reviewers as display names — users by login, teams prefixed `@`.
    static func requestedReviewerNames(_ reviewers: GitHubRequestedReviewers?) -> [String] {
        (reviewers?.users.map(\.login) ?? []) + (reviewers?.teams.map { "@\($0.slug)" } ?? [])
    }

    static func reviewGlyph(_ state: String) -> String {
        switch state.uppercased() {
        case "APPROVED": "checkmark.circle.fill"
        case "CHANGES_REQUESTED": "xmark.circle.fill"
        case "COMMENTED": "text.bubble.fill"
        default: "circle"
        }
    }

    static func reviewTint(_ state: String, palette: AppPalette) -> Color {
        switch state.uppercased() {
        case "APPROVED": palette.success
        case "CHANGES_REQUESTED": palette.danger
        default: palette.attention
        }
    }

    static func reviewLabel(_ state: String) -> String {
        switch state.uppercased() {
        case "APPROVED": "approved"
        case "CHANGES_REQUESTED": "requested changes"
        case "COMMENTED": "commented"
        default: state.lowercased()
        }
    }
}
