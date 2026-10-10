import SwiftUI
import HydrangeaProtocol

/// The findings an agent filed with `nucleic_pull_request_review`, rendered as a review rather than
/// as a tool call — the phone echo of the Mac's `PullRequestReviewCard`.
///
/// Read-only here: the anchored findings are already sitting as draft comments in the Mac's
/// pull-request viewer, which is the only place a review is submitted from. The phone shows what
/// was found and says where the drafts are waiting.
struct PullRequestReviewCard: View {
    let review: PullRequestReview

    @State private var expanded: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !review.summary.isEmpty {
                MarkdownText(markdown: review.summary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !review.findings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(sortedFindings.enumerated()), id: \.offset) { index, finding in
                        findingRow(finding, index: index)
                    }
                }
            }
            if !review.anchoredFindings.isEmpty {
                Text(draftNote)
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Same neutral treatment as the handoff card that opens these chats.
        .background(Color.gray.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.gray.opacity(0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: verdictSymbol)
                .font(.caption).foregroundStyle(verdictColor).frame(width: 15)
            Text(review.verdict.label)
                .font(.callout.weight(.medium))
            Spacer(minLength: 0)
            if !review.findings.isEmpty {
                Text(countLabel).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Blockers first, praise last — the order the user wants to read them in, not the order the
    /// agent happened to emit them.
    private var sortedFindings: [PullRequestReview.Finding] {
        let rank: [PullRequestReview.Severity: Int] = [
            .blocker: 0, .concern: 1, .nit: 2, .praise: 3,
        ]
        return review.findings.enumerated().sorted { lhs, rhs in
            let left = rank[lhs.element.severity] ?? 1
            let right = rank[rhs.element.severity] ?? 1
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    @ViewBuilder
    private func findingRow(_ finding: PullRequestReview.Finding, index: Int) -> some View {
        let isExpanded = expanded.contains(index)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(color(for: finding.severity))
                    .frame(width: 6, height: 6)
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(finding.title)
                        .font(.caption).foregroundStyle(Palette.primaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let anchor = finding.anchor {
                        Text("\(anchor.path):\(anchor.line)")
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if !finding.detail.isEmpty {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard !finding.detail.isEmpty else { return }
                if isExpanded { expanded.remove(index) } else { expanded.insert(index) }
            }
            if isExpanded, !finding.detail.isEmpty {
                MarkdownText(markdown: finding.detail)
                    .textSelection(.enabled)
                    .padding(.leading, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var countLabel: String {
        let count = review.findings.count
        return count == 1 ? "1 finding" : "\(count) findings"
    }

    private var draftNote: String {
        let count = review.anchoredFindings.count
        let noun = count == 1 ? "1 draft comment" : "\(count) draft comments"
        return "\(noun) waiting in the pull request — nothing has been sent to GitHub."
    }

    private func color(for severity: PullRequestReview.Severity) -> Color {
        switch severity {
        case .blocker: Palette.danger
        case .concern: Palette.attention
        case .nit: .secondary
        case .praise: .green
        }
    }

    private var verdictColor: Color {
        switch review.verdict {
        case .approve: .green
        case .requestChanges: Palette.attention
        case .comment: Palette.accent
        }
    }

    private var verdictSymbol: String {
        switch review.verdict {
        case .approve: "checkmark.seal"
        case .requestChanges: "exclamationmark.bubble"
        case .comment: "text.bubble"
        }
    }
}
