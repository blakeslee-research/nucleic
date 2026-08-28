import SwiftUI
import NucleicCore

struct PRInlineCommentComposer: View {
    @Environment(\.appPalette) private var palette
    @Bindable var pendingReviews: PendingReviewStore

    let root: String
    let number: Int
    let headSHA: String
    let anchor: PendingReviewAnchor
    let rangeLowerBound: Int
    let postNow: @MainActor (PendingReviewAnchor, String) async -> String?
    let dismiss: () -> Void

    @State private var bodyDraft = ""
    @State private var usesRange = false
    @State private var startLine: Int
    @State private var posting = false
    @State private var errorMessage: String?

    init(
        pendingReviews: PendingReviewStore,
        root: String,
        number: Int,
        headSHA: String,
        anchor: PendingReviewAnchor,
        rangeLowerBound: Int,
        postNow: @escaping @MainActor (PendingReviewAnchor, String) async -> String?,
        dismiss: @escaping () -> Void
    ) {
        self.pendingReviews = pendingReviews
        self.root = root
        self.number = number
        self.headSHA = headSHA
        self.anchor = anchor
        self.rangeLowerBound = min(rangeLowerBound, anchor.line)
        self.postNow = postNow
        self.dismiss = dismiss
        _startLine = State(initialValue: max(min(rangeLowerBound, anchor.line), anchor.line - 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Label(anchor.contextLabel, systemImage: "text.bubble")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Close composer")
            }

            TextEditor(text: $bodyDraft)
                .font(.system(size: 13))
                .frame(minHeight: 76)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))

            if rangeLowerBound < anchor.line {
                HStack(spacing: 10) {
                    Toggle("Comment on a range", isOn: $usesRange)
                        .toggleStyle(.checkbox)
                    if usesRange {
                        Stepper(
                            "From line \(startLine)", value: $startLine,
                            in: rangeLowerBound...anchor.line)
                            .font(.caption.monospacedDigit())
                    }
                }
                .font(.caption)
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            }

            HStack(spacing: 8) {
                Text("⌘↵ add to review")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Post now") { submitImmediately() }
                    .buttonStyle(.bordered)
                    .disabled(!canSubmit || posting)
                Button("Add to review") { addToReview() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit || posting)
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.055))
        .overlay(alignment: .leading) { Rectangle().fill(palette.accent).frame(width: 2) }
    }

    private var canSubmit: Bool {
        !bodyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedAnchor: PendingReviewAnchor {
        var selected = anchor
        if usesRange, startLine < anchor.line {
            selected.startLine = startLine
            selected.startSide = anchor.side
        } else {
            selected.startLine = nil
            selected.startSide = nil
        }
        return selected
    }

    private func addToReview() {
        guard pendingReviews.add(
            root: root, number: number, anchor: selectedAnchor,
            body: bodyDraft, headSHA: headSHA) != nil
        else {
            errorMessage = pendingReviews.persistenceError ?? "Enter a review comment."
            return
        }
        dismiss()
    }

    private func submitImmediately() {
        let text = bodyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        posting = true
        errorMessage = nil
        let selected = selectedAnchor
        Task {
            let failure = await postNow(selected, text)
            posting = false
            if let failure { errorMessage = failure }
            else { dismiss() }
        }
    }
}

struct PRPendingDraftView: View {
    @Environment(\.appPalette) private var palette
    @Bindable var pendingReviews: PendingReviewStore
    let root: String
    let number: Int
    let draft: PendingReviewDraft
    var showsContext = true

    @State private var editing = false
    @State private var bodyDraft = ""
    @State private var showingDeleteConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Label("Pending", systemImage: "clock.badge")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.attention)
                if showsContext {
                    Text(draft.anchor.contextLabel)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(editing ? "Cancel" : "Edit") {
                    bodyDraft = draft.body
                    editing.toggle()
                }
                .buttonStyle(.borderless)
                // A pending comment is unsent, unrecoverable work, and this button sits one row
                // away from Edit — the same reason "Abandon review" asks first.
                Button("Delete", role: .destructive) { showingDeleteConfirmation = true }
                .buttonStyle(.borderless)
            }
            if editing {
                TextEditor(text: $bodyDraft)
                    .font(.system(size: 13))
                    .frame(minHeight: 64)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
                HStack {
                    Spacer()
                    Button("Save") {
                        if pendingReviews.update(
                            root: root, number: number, id: draft.id, body: bodyDraft)
                        { editing = false }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(bodyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                MarkdownText(markdown: draft.body, bodySize: 12)
                    .textSelection(.enabled)
            }
            if let persistenceError = pendingReviews.persistenceError {
                Label(persistenceError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.attention.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.attention.opacity(0.24)))
        .confirmationDialog(
            "Delete this pending comment?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Comment", role: .destructive) {
                pendingReviews.delete(root: root, number: number, id: draft.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This comment on \(draft.anchor.contextLabel) has not been submitted to GitHub yet.")
        }
    }
}

/// Shared thread renderer for inline diff placement and the Discussion list. The optional
/// `additionalActions` closure is the deliberate per-thread extension seam for future actions
/// (including thread-to-chat handoff) without changing the thread's mutation plumbing.
struct PRReviewThreadView: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let thread: GitHubReviewThread
    let reviewComments: [Int64: GitHubReviewComment]
    @Binding var isExpanded: Bool
    var showsDisclosure = true
    let reply: @MainActor (Int64, String) async -> String?
    let setResolved: @MainActor (String, Bool) async -> String?
    var additionalActions: (@MainActor (GitHubReviewThread) -> AnyView)? = nil

    @State private var replyDraft = ""
    @State private var working = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsDisclosure {
                Button {
                    withAnimation(ComposerMotion.layout(reduceMotion)) { isExpanded.toggle() }
                } label: {
                    threadHeader
                }
                .buttonStyle(.plain)
            } else {
                threadHeader
            }

            if isExpanded || !showsDisclosure {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(thread.comments) { identity in
                        if let databaseID = identity.databaseID,
                           let comment = reviewComments[databaseID] {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(comment.user?.login ?? "Deleted user")
                                        .font(.caption.weight(.semibold))
                                    Text(githubRelativeTime(comment.createdAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                MarkdownText(markdown: comment.body, bodySize: 12)
                                    .textSelection(.enabled)
                            }
                        } else {
                            Text("This comment is unavailable.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                    }

                    if !thread.isResolved, rootCommentID != nil {
                        TextEditor(text: $replyDraft)
                            .font(.system(size: 12))
                            .frame(minHeight: 54)
                            .scrollContentBackground(.hidden)
                            .padding(4)
                            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
                            .transition(.verticalExpandCollapse)
                    }
                    HStack(spacing: 8) {
                        Button(thread.isResolved ? "Unresolve" : "Resolve") {
                            changeResolution()
                        }
                        .buttonStyle(.bordered)
                        .disabled(working)
                        if !thread.isResolved, let additionalActions { additionalActions(thread) }
                        Spacer()
                        if !thread.isResolved, let rootCommentID {
                            Text("⌘↵ reply").font(.caption2).foregroundStyle(.tertiary)
                            Button("Reply") { submitReply(commentID: rootCommentID) }
                                .keyboardShortcut(.return, modifiers: .command)
                                .buttonStyle(.borderedProminent)
                                .disabled(
                                    working || replyDraft.trimmingCharacters(
                                        in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.top, 9)
                .transition(.verticalExpandCollapse)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 8))
        // The card's height animates while the departing body still renders at full size; without
        // this clip the collapsing comments spill past the card and draw over whatever sits above.
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline))
        .opacity(thread.isResolved ? 0.68 : 1)
        .animation(ComposerMotion.layout(reduceMotion), value: thread.isResolved)
    }

    private var threadHeader: some View {
        HStack(spacing: 7) {
            if showsDisclosure {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2)
            }
            Image(systemName: thread.isResolved ? "checkmark.circle.fill" : "text.bubble.fill")
                .foregroundStyle(thread.isResolved ? palette.success : palette.accent)
            Text(countLabel)
                .font(.caption.weight(.medium))
            if thread.isResolved {
                Text("Resolved").font(.caption2).foregroundStyle(.secondary)
            }
            if thread.isOutdated {
                Text("Outdated").font(.caption2).foregroundStyle(palette.attention)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var countLabel: String {
        "\(thread.comments.count) comment\(thread.comments.count == 1 ? "" : "s")"
    }

    private var rootCommentID: Int64? {
        thread.comments.compactMap(\.databaseID).first
    }

    private func submitReply(commentID: Int64) {
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        working = true
        errorMessage = nil
        Task {
            let failure = await reply(commentID, text)
            working = false
            if let failure { errorMessage = failure }
            else { replyDraft = "" }
        }
    }

    private func changeResolution() {
        working = true
        errorMessage = nil
        Task {
            let failure = await setResolved(thread.nodeID, !thread.isResolved)
            working = false
            if let failure { errorMessage = failure }
        }
    }
}

private extension AnyTransition {
    /// Keeps content attached to the thread while its height opens and closes, instead of sliding
    /// the full-size subtree over whatever sits above it. The collapsed scale is deliberately not
    /// zero — see `VerticalExpandCollapseModifier.minimumScale`.
    static var verticalExpandCollapse: AnyTransition {
        .modifier(
            active: VerticalExpandCollapseModifier(
                verticalScale: VerticalExpandCollapseModifier.minimumScale, opacity: 0),
            identity: VerticalExpandCollapseModifier(verticalScale: 1, opacity: 1))
    }
}

private struct VerticalExpandCollapseModifier: ViewModifier {
    /// The collapsed edge keeps a hair of height rather than none. A thread body holds real AppKit
    /// views — the reply `TextEditor`'s `NSTextView`, and any inside `MarkdownText` — and when one
    /// of those converts a rect through a zero-scaled ancestor, AppKit aborts the process on
    /// `Assertion failed: (!CGAffineTransformIsSingular(descendantToAncestor))`
    /// (`NSViewGetTransformToDescendant`, NSView.m). `scaleEffect(y: 0)` is exactly that singular
    /// transform, so expanding or collapsing a thread crashed the app. Both endpoints sit at
    /// opacity 0, so nothing about the animation reads differently.
    ///
    /// `nonisolated` because `ViewModifier` carries main-actor isolation while the `AnyTransition`
    /// extension that reads this does not.
    nonisolated static let minimumScale: CGFloat = 0.001

    let verticalScale: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 1, y: max(verticalScale, Self.minimumScale), anchor: .top)
            .opacity(opacity)
            .clipped()
    }
}

enum PRThreadFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case unresolved = "Unresolved"
    var id: Self { self }
}

struct PRDiscussionThreadsView: View {
    let threads: [GitHubReviewThread]
    let reviewComments: [Int64: GitHubReviewComment]
    @Binding var filter: PRThreadFilter
    let reply: @MainActor (Int64, String) async -> String?
    let setResolved: @MainActor (String, Bool) async -> String?
    var additionalActions: (@MainActor (GitHubReviewThread) -> AnyView)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Review threads").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("Thread filter", selection: $filter) {
                    ForEach(PRThreadFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
            }
            if visibleThreads.isEmpty {
                Text(filter == .unresolved ? "No unresolved threads." : "No review threads.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(visibleThreads) { thread in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(location(thread))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        PRDiscussionThreadRow(
                            thread: thread,
                            reviewComments: reviewComments,
                            reply: reply,
                            setResolved: setResolved,
                            additionalActions: additionalActions)
                    }
                }
            }
        }
    }

    private var visibleThreads: [GitHubReviewThread] {
        threads
            .filter { filter == .all || !$0.isResolved }
            .sorted {
                if $0.path != $1.path { return $0.path < $1.path }
                return ($0.line ?? .max) < ($1.line ?? .max)
            }
    }

    private func location(_ thread: GitHubReviewThread) -> String {
        thread.line.map { "\(thread.path):\($0)" } ?? thread.path
    }
}

private struct PRDiscussionThreadRow: View {
    let thread: GitHubReviewThread
    let reviewComments: [Int64: GitHubReviewComment]
    let reply: @MainActor (Int64, String) async -> String?
    let setResolved: @MainActor (String, Bool) async -> String?
    var additionalActions: (@MainActor (GitHubReviewThread) -> AnyView)?
    @State private var expanded = true

    var body: some View {
        PRReviewThreadView(
            thread: thread,
            reviewComments: reviewComments,
            isExpanded: $expanded,
            showsDisclosure: false,
            reply: reply,
            setResolved: setResolved,
            additionalActions: additionalActions)
    }
}

struct PendingReviewSubmitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appPalette) private var palette
    @Bindable var pendingReviews: PendingReviewStore

    let root: String
    let number: Int
    let currentHeadSHA: String
    let submit: @MainActor (GitHubReviewEvent, String?, [PendingReviewDraft]) async -> String?

    @State private var event: GitHubReviewEvent
    @State private var summary = ""
    @State private var submitting = false
    @State private var errorMessage: String?
    @State private var showingAbandonConfirmation = false

    init(
        pendingReviews: PendingReviewStore,
        root: String,
        number: Int,
        currentHeadSHA: String,
        initialEvent: GitHubReviewEvent = .comment,
        submit: @escaping @MainActor (GitHubReviewEvent, String?, [PendingReviewDraft]) async -> String?
    ) {
        self.pendingReviews = pendingReviews
        self.root = root
        self.number = number
        self.currentHeadSHA = currentHeadSHA
        self.submit = submit
        _event = State(initialValue: initialEvent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Finish Review").font(.headline)
                Spacer()
                Text("\(drafts.count) pending")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if pendingReviews.isStale(
                root: root, number: number, currentHeadSHA: currentHeadSHA)
            {
                PRReviewStaleHeadBanner()
            }

            Picker("Review decision", selection: $event) {
                Text("Comment").tag(GitHubReviewEvent.comment)
                Text("Approve").tag(GitHubReviewEvent.approve)
                Text("Request changes").tag(GitHubReviewEvent.requestChanges)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if drafts.isEmpty {
                        Text("No pending inline comments. You can still submit a summary review.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                    }
                    ForEach(drafts) { draft in
                        PRPendingDraftView(
                            pendingReviews: pendingReviews,
                            root: root,
                            number: number,
                            draft: draft)
                    }
                }
            }
            .frame(maxHeight: 290)

            VStack(alignment: .leading, spacing: 5) {
                Text("Summary").font(.subheadline.weight(.semibold))
                TextEditor(text: $summary)
                    .font(.system(size: 13))
                    .frame(minHeight: 100)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppTheme.hairline))
            }

            if let message = errorMessage ?? pendingReviews.persistenceError ?? disabledReason {
                let isError = errorMessage != nil || pendingReviews.persistenceError != nil
                Label(message, systemImage: isError ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(isError ? palette.danger : Color.secondary)
            }

            HStack(spacing: 8) {
                Button("Abandon review", role: .destructive) {
                    showingAbandonConfirmation = true
                }
                .disabled(drafts.isEmpty || submitting)
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Text("⌘↵ submit").font(.caption2).foregroundStyle(.tertiary)
                Button(submitTitle) { submitReview() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(disabledReason != nil || submitting)
            }
            .controlSize(.small)
        }
        .padding(20)
        .frame(width: 620)
        .confirmationDialog(
            "Abandon this pending review?",
            isPresented: $showingAbandonConfirmation,
            titleVisibility: .visible
        ) {
            Button("Abandon Review", role: .destructive) {
                pendingReviews.clear(root: root, number: number)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All locally saved inline comments for this pull request will be deleted.")
        }
    }

    private var drafts: [PendingReviewDraft] {
        pendingReviews.drafts(root: root, number: number)
    }

    private var trimmedSummary: String {
        summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// GitHub rejects a COMMENT or REQUEST_CHANGES review with an empty body outright (422), even
    /// when the review carries inline comments — so inline drafts cannot stand in for the summary
    /// the way they can for an approval, which is the one event that may be submitted bare.
    private var disabledReason: String? {
        guard trimmedSummary.isEmpty else { return nil }
        switch event {
        case .approve: return nil
        case .requestChanges: return "Request changes requires a summary."
        case .comment: return "A comment review requires a summary."
        }
    }

    private var submitTitle: String {
        switch event {
        case .approve: "Approve"
        case .requestChanges: "Request changes"
        case .comment: "Submit review"
        }
    }

    private func submitReview() {
        guard disabledReason == nil else { return }
        submitting = true
        errorMessage = nil
        let submittedDrafts = drafts
        let submittedSummary = trimmedSummary.isEmpty ? nil : trimmedSummary
        Task {
            let failure = await submit(event, submittedSummary, submittedDrafts)
            submitting = false
            if let failure { errorMessage = failure }
            else { dismiss() }
        }
    }
}

struct PRReviewStaleHeadBanner: View {
    @Environment(\.appPalette) private var palette

    var body: some View {
        Label(
            "New commits were pushed since you started this review",
            systemImage: "exclamationmark.triangle.fill")
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.attention)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.attention.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(palette.attention.opacity(0.28)))
    }
}
