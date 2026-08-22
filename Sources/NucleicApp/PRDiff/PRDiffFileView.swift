import SwiftUI
import NucleicCore

struct PRDiffFileHeader: View {
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let file: GitHubPullRequestFile
    let threadCount: Int
    let pendingCount: Int
    @Binding var isExpanded: Bool
    @Binding var isViewed: Bool

    var body: some View {
        HStack(spacing: 9) {
            Button {
                withAnimation(ComposerMotion.layout(reduceMotion)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .frame(width: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.filename)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let previous = file.previousFilename, previous != file.filename {
                            Text("from \(previous)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    statusCapsule
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)
            if threadCount > 0 {
                Label("\(threadCount)", systemImage: "text.bubble")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("\(threadCount) review thread\(threadCount == 1 ? "" : "s")")
            }
            if pendingCount > 0 {
                Label("\(pendingCount)", systemImage: "clock.badge")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.attention)
                    .help("\(pendingCount) pending review comment\(pendingCount == 1 ? "" : "s")")
            }
            Text("+\(file.additions)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(palette.success)
            Text("−\(file.deletions)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(palette.danger)
            Divider().frame(height: 16)
            Button {
                isViewed.toggle()
            } label: {
                Label(
                    "Viewed",
                    systemImage: isViewed ? "checkmark.circle.fill" : "circle")
                    .font(.caption)
                    .foregroundStyle(isViewed ? palette.success : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help(isViewed ? "Mark file as not viewed" : "Mark file as viewed")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .zIndex(1)
    }

    private var statusCapsule: some View {
        Text(file.status)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.12), in: Capsule())
    }
}

struct PRDiffReviewContext {
    let pendingReviews: PendingReviewStore
    let root: String
    let number: Int
    let headSHA: String
    let threads: [GitHubReviewThread]
    let reviewComments: [Int64: GitHubReviewComment]
    let expandedThreadIDs: Binding<Set<String>>
    let postNow: @MainActor (PendingReviewAnchor, String) async -> String?
    let reply: @MainActor (Int64, String) async -> String?
    let setResolved: @MainActor (String, Bool) async -> String?
    let additionalActions: (@MainActor (GitHubReviewThread) -> AnyView)?
}

struct PRDiffFileBody: View {
    private static let initialLineLimit = 800

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appPalette) private var palette

    let model: PRDiffFileModel
    let layout: PRDiffLayout
    let review: PRDiffReviewContext
    @State private var showAll = false
    @State private var activeComposer: PRDiffLineAnchor?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let patch = model.patch {
                ScrollView(.horizontal) {
                    switch layout {
                    case .unified:
                        unifiedPatch(patch)
                    case .sideBySide:
                        sideBySidePatch(patch)
                    }
                }
                .scrollIndicators(.visible)
                .frame(maxWidth: .infinity, alignment: .leading)

                if !showAll, model.lineCount > Self.initialLineLimit {
                    Divider()
                    Button("Show remaining \(model.lineCount - Self.initialLineLimit) lines") {
                        showAll = true
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("GitHub did not provide a patch for this file.")
                    Text("+\(model.file.additions) additions · −\(model.file.deletions) deletions")
                        .font(.caption2.monospacedDigit())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.hairline))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(.top, 2)
    }

    private var visibleLineLimit: Int {
        showAll ? .max : Self.initialLineLimit
    }

    private var language: LanguageSyntax {
        LanguageSyntax.forFile(URL(fileURLWithPath: model.file.filename))
    }

    private func unifiedPatch(_ patch: UnifiedPatch) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            preamble(patch, minimumWidth: 700)
            ForEach(model.hunks) { hunk in
                if hunk.sourceOffset < visibleLineLimit {
                    hunkSeparator(hunk.hunk.header, minimumWidth: 700)
                    ForEach(hunk.hunk.lines.indices, id: \.self) { index in
                        if hunk.sourceOffset + index < visibleLineLimit {
                            reviewableLine(
                                hunk.hunk.lines[index], gutterStyle: .unified,
                                hunk: hunk.hunk, minimumWidth: 700)
                        }
                    }
                }
            }
        }
    }

    private func sideBySidePatch(_ patch: UnifiedPatch) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            preamble(patch, minimumWidth: 860)
            ForEach(model.hunks) { hunk in
                if hunk.sourceOffset < visibleLineLimit {
                    hunkSeparator(hunk.hunk.header, minimumWidth: 860)
                    ForEach(hunk.sideRows) { row in
                        if row.sourceOffset < visibleLineLimit {
                            if let spanning = row.spanning {
                                reviewableLine(
                                    spanning, gutterStyle: .unified,
                                    hunk: hunk.hunk, minimumWidth: 860)
                            } else {
                                HStack(alignment: .top, spacing: 0) {
                                    reviewableLine(
                                        row.left, gutterStyle: .old,
                                        hunk: hunk.hunk, minimumWidth: 430)
                                    Rectangle().fill(AppTheme.hairline).frame(width: 1)
                                    reviewableLine(
                                        row.right, gutterStyle: .new,
                                        hunk: hunk.hunk, minimumWidth: 430)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func reviewableLine(
        _ line: UnifiedPatch.Line?,
        gutterStyle: PRDiffGutterStyle,
        hunk: UnifiedPatch.Hunk,
        minimumWidth: CGFloat
    ) -> some View {
        let anchors = PRDiffLineAnchors.make(
            filename: model.file.filename, line: line, gutterStyle: gutterStyle)
        return VStack(alignment: .leading, spacing: 0) {
            PRDiffLineRow(
                filename: model.file.filename,
                line: line,
                gutterStyle: gutterStyle,
                language: language
            ) { anchors in
                Group {
                    if let anchor = anchors.primary {
                        Button {
                            withAnimation(ComposerMotion.layout(reduceMotion)) {
                                activeComposer = activeComposer == anchor ? nil : anchor
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption2.weight(.semibold))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(reviewColor(for: anchor))
                        .help("Add a review comment on line \(anchor.lineNumber)")
                    }
                }
                .frame(width: 19, height: 19)
            } trailingAffordance: { _ in
                EmptyView()
            }
            .frame(minWidth: minimumWidth, alignment: .leading)

            anchorContent(anchors, hunk: hunk)
                .frame(minWidth: minimumWidth, alignment: .leading)
        }
    }

    @ViewBuilder private func anchorContent(
        _ anchors: PRDiffLineAnchors,
        hunk: UnifiedPatch.Hunk
    ) -> some View {
        let pending = pendingDrafts(for: anchors)
        let threads = reviewThreads(for: anchors)
        if !pending.isEmpty || !threads.isEmpty || activeComposer.map(anchors.available.contains) == true {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(pending) { draft in
                    PRPendingDraftView(
                        pendingReviews: review.pendingReviews,
                        root: review.root,
                        number: review.number,
                        draft: draft,
                        showsContext: false)
                }
                ForEach(threads) { thread in
                    PRReviewThreadView(
                        thread: thread,
                        reviewComments: review.reviewComments,
                        isExpanded: threadExpansionBinding(thread.nodeID),
                        reply: review.reply,
                        setResolved: review.setResolved,
                        additionalActions: review.additionalActions)
                }
                if let activeComposer, anchors.available.contains(activeComposer) {
                    let anchor = pendingAnchor(activeComposer)
                    PRInlineCommentComposer(
                        pendingReviews: review.pendingReviews,
                        root: review.root,
                        number: review.number,
                        headSHA: review.headSHA,
                        anchor: anchor,
                        rangeLowerBound: lowerBound(for: activeComposer, in: hunk),
                        postNow: review.postNow,
                        dismiss: { self.activeComposer = nil })
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.035))
            // Anything opening or closing in here animates against a changing block height, so keep
            // it inside the block rather than letting it paint over the diff rows above.
            .clipped()
        }
    }

    private func pendingDrafts(for anchors: PRDiffLineAnchors) -> [PendingReviewDraft] {
        let keys = Set(anchors.available.map { pendingAnchor($0) })
        return review.pendingReviews.drafts(root: review.root, number: review.number)
            .filter { draft in
                keys.contains(PendingReviewAnchor(
                    path: draft.anchor.path,
                    line: draft.anchor.line,
                    side: draft.anchor.side,
                    startLine: nil,
                    startSide: nil))
            }
    }

    private func reviewThreads(for anchors: PRDiffLineAnchors) -> [GitHubReviewThread] {
        guard let line = anchors.new?.lineNumber ?? anchors.old?.lineNumber else { return [] }
        return review.threads.filter { $0.path == model.file.filename && $0.line == line }
    }

    private func pendingAnchor(_ anchor: PRDiffLineAnchor) -> PendingReviewAnchor {
        PendingReviewAnchor(
            path: anchor.filename,
            line: anchor.lineNumber,
            side: anchor.side == .old ? .left : .right,
            startLine: nil,
            startSide: nil)
    }

    private func lowerBound(
        for anchor: PRDiffLineAnchor,
        in hunk: UnifiedPatch.Hunk
    ) -> Int {
        let numbers = hunk.lines.compactMap { line in
            anchor.side == .old ? line.oldLineNumber : line.newLineNumber
        }.filter { $0 <= anchor.lineNumber }
        return numbers.min() ?? anchor.lineNumber
    }

    private func threadExpansionBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { review.expandedThreadIDs.wrappedValue.contains(id) },
            set: { expanded in
                if expanded { review.expandedThreadIDs.wrappedValue.insert(id) }
                else { review.expandedThreadIDs.wrappedValue.remove(id) }
            })
    }

    private func reviewColor(for anchor: PRDiffLineAnchor) -> Color {
        activeComposer == anchor ? palette.accent : AppTheme.softText
    }

    @ViewBuilder private func preamble(_ patch: UnifiedPatch, minimumWidth: CGFloat) -> some View {
        ForEach(patch.preamble.indices, id: \.self) { index in
            if index < visibleLineLimit {
                Text(patch.preamble[index].isEmpty ? " " : patch.preamble[index])
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .frame(minWidth: minimumWidth, minHeight: 20, alignment: .leading)
                    .background(Color.secondary.opacity(0.045))
                    .textSelection(.enabled)
            }
        }
    }

    private func hunkSeparator(_ header: String, minimumWidth: CGFloat) -> some View {
        Text(header)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .frame(minWidth: minimumWidth, minHeight: 25, alignment: .leading)
            .background(Color.secondary.opacity(0.085))
            .overlay(alignment: .bottom) { Rectangle().fill(AppTheme.hairline).frame(height: 1) }
            .textSelection(.enabled)
    }
}
