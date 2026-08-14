import SwiftUI
import NucleicCore

/// Changed-file renderer shared by the pull-request pane and legacy detail sheet.
/// Parsed patches live in `@State` and are rebuilt only when the input key changes, never during
/// ordinary SwiftUI body updates. File sections are direct children of a pinned `LazyVStack`, so
/// the active file header (including Viewed) stays reachable while its diff scrolls.
struct PullRequestDiffView: View {
    let files: [GitHubPullRequestFile]
    let initialLayout: PRDiffLayout
    let threads: [GitHubReviewThread]
    let reviewComments: [GitHubReviewComment]
    let pendingReviews: PendingReviewStore
    let root: String
    let number: Int
    let headSHA: String
    let postNow: @MainActor (PendingReviewAnchor, String) async -> String?
    let reply: @MainActor (Int64, String) async -> String?
    let setResolved: @MainActor (String, Bool) async -> String?
    let additionalThreadActions: (@MainActor (GitHubReviewThread) -> AnyView)?

    @State private var layout: PRDiffLayout
    @State private var userSelectedLayout = false
    @State private var models: [PRDiffFileModel]?
    @State private var parsedKey: PRDiffInputKey?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var expandedFiles: Set<String> = []
    @State private var viewedFiles = ViewedFileStore.shared
    @State private var knownFiles: Set<String> = []
    @State private var expandedThreadIDs: Set<String> = []

    init(
        files: [GitHubPullRequestFile],
        initialLayout: PRDiffLayout,
        threads: [GitHubReviewThread],
        reviewComments: [GitHubReviewComment],
        pendingReviews: PendingReviewStore,
        root: String,
        number: Int,
        headSHA: String,
        postNow: @escaping @MainActor (PendingReviewAnchor, String) async -> String?,
        reply: @escaping @MainActor (Int64, String) async -> String?,
        setResolved: @escaping @MainActor (String, Bool) async -> String?,
        additionalThreadActions: (@MainActor (GitHubReviewThread) -> AnyView)? = nil
    ) {
        self.files = files
        self.initialLayout = initialLayout
        self.threads = threads
        self.reviewComments = reviewComments
        self.pendingReviews = pendingReviews
        self.root = root
        self.number = number
        self.headSHA = headSHA
        self.postNow = postNow
        self.reply = reply
        self.setResolved = setResolved
        self.additionalThreadActions = additionalThreadActions
        _layout = State(initialValue: initialLayout)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader
            if files.isEmpty {
                Text("No changed files available.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let models {
                LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                    ForEach(models) { model in
                        Section {
                            if expandedFiles.contains(model.id) {
                                PRDiffFileBody(
                                    model: model,
                                    layout: layout,
                                    review: reviewContext(for: model.file.filename))
                            }
                        } header: {
                            PRDiffFileHeader(
                                file: model.file,
                                threadCount: threads.filter { $0.path == model.file.filename }.count,
                                pendingCount: pendingReviews.drafts(root: root, number: number)
                                    .filter { $0.anchor.path == model.file.filename }.count,
                                isExpanded: expansionBinding(for: model.id),
                                isViewed: viewedBinding(for: model.id))
                        }
                    }
                }
            } else {
                ProgressView("Preparing diffs…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: inputKey) {
            await parseFiles(for: inputKey)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard !userSelectedLayout else { return }
            layout = initialLayout == .unified || width < 760 ? .unified : .sideBySide
        }
    }

    private var sectionHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Files").font(.headline)
            Text("\(files.count) changed")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(viewedFiles.count(root: root, number: number, headSHA: headSHA))/\(files.count) viewed")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if !threads.isEmpty {
                Button(allThreadsExpanded ? "Collapse threads" : "Expand threads") {
                    withAnimation(ComposerMotion.layout(reduceMotion)) {
                        if allThreadsExpanded { expandedThreadIDs.removeAll() }
                        else { expandedThreadIDs = Set(threads.map(\.nodeID)) }
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Picker("Diff layout", selection: layoutBinding) {
                ForEach(PRDiffLayout.allCases) { option in
                    Label(option.label, systemImage: option.glyph).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
            .help("Choose split or unified diff layout")
        }
    }

    private var layoutBinding: Binding<PRDiffLayout> {
        Binding(
            get: { layout },
            set: {
                userSelectedLayout = true
                layout = $0
            })
    }

    private var inputKey: PRDiffInputKey { PRDiffInputKey(files) }

    private var allThreadsExpanded: Bool {
        !threads.isEmpty && Set(threads.map(\.nodeID)).isSubset(of: expandedThreadIDs)
    }

    private var reviewCommentLookup: [Int64: GitHubReviewComment] {
        Dictionary(reviewComments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func reviewContext(for filename: String) -> PRDiffReviewContext {
        PRDiffReviewContext(
            pendingReviews: pendingReviews,
            root: root,
            number: number,
            headSHA: headSHA,
            threads: threads.filter { $0.path == filename },
            reviewComments: reviewCommentLookup,
            expandedThreadIDs: $expandedThreadIDs,
            postNow: postNow,
            reply: reply,
            setResolved: setResolved,
            additionalActions: additionalThreadActions)
    }

    private func expansionBinding(for filename: String) -> Binding<Bool> {
        Binding(
            get: { expandedFiles.contains(filename) },
            set: { expanded in
                if expanded { expandedFiles.insert(filename) }
                else { expandedFiles.remove(filename) }
            })
    }

    private func viewedBinding(for filename: String) -> Binding<Bool> {
        Binding(
            get: {
                viewedFiles.isViewed(
                    root: root, number: number, headSHA: headSHA, path: filename)
            },
            set: { viewed in
                viewedFiles.setViewed(
                    viewed, root: root, number: number, headSHA: headSHA, path: filename)
            })
    }

    private func parseFiles(for key: PRDiffInputKey) async {
        guard parsedKey != key || models == nil else { return }
        let inputs = files
        models = nil
        let parsed = await Task.detached(priority: .userInitiated) {
            inputs.map(PRDiffFileModel.init(file:))
        }.value
        guard !Task.isCancelled else { return }

        let names = Set(parsed.map(\.id))
        let newlyAdded = names.subtracting(knownFiles)
        expandedFiles = expandedFiles.intersection(names).union(newlyAdded)
        viewedFiles.prune(root: root, number: number, headSHA: headSHA, keeping: names)
        knownFiles = names
        models = parsed
        parsedKey = key
    }
}
