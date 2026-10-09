import Foundation
import HydrangeaProtocol

/// The structured review an agent files from a pull-request chat — Nucleic's `nucleic_pull_request_review`
/// MCP tool.
///
/// A chat opened *from* a pull request ends with findings, and prose is the wrong container for
/// them: the user's next move is a GitHub review, so every finding they want to send has to be
/// re-typed by hand into the review composer. This is the standardized shape instead. The transcript
/// renders it as a findings card, and each finding that names a file and line is seeded into
/// `PendingReviewStore` as a draft review comment, so the pull-request viewer shows the review ready
/// to submit.
///
/// App-domain, so it lives in NucleicCore rather than in the Hydrangea SDK's protocol module (since
/// the Phase 8 cutover). The iOS remote keeps its own decode-only copy
/// (`ios/NucleicRemote/NucleicRemote/PullRequests/PullRequestTypes.swift`) and renders its own card;
/// keep the two in sync by hand.
///
/// Unlike `PlanReview`, this tool does **not** block: nothing waits on the user, and nothing is sent
/// to GitHub. Filing a review only fills in drafts the user still has to submit.
public struct PullRequestReview: Codable, Equatable, Sendable {
    public static let toolName = "nucleic_pull_request_review"
    public static let qualifiedToolName = "mcp__nucleic__nucleic_pull_request_review"

    /// What the review concludes, mirroring GitHub's own three review events.
    public enum Verdict: String, Codable, Sendable, CaseIterable {
        case approve
        case requestChanges = "request_changes"
        case comment

        public var label: String {
            switch self {
            case .approve: "Approve"
            case .requestChanges: "Request changes"
            case .comment: "Comment"
            }
        }
    }

    /// How much a finding matters. Ordered most to least severe, which is also the order findings
    /// are presented in.
    public enum Severity: String, Codable, Sendable, CaseIterable {
        case blocker
        case concern
        case nit
        case praise

        public var label: String {
            switch self {
            case .blocker: "Blocker"
            case .concern: "Concern"
            case .nit: "Nit"
            case .praise: "Praise"
            }
        }
    }

    public struct Finding: Codable, Equatable, Sendable {
        /// Repo-relative path, when the finding is about a specific file. A finding with no
        /// `file`+`line` still renders on the card — it just can't become a review comment, since
        /// GitHub has nowhere to hang it.
        public var file: String?
        /// 1-based line on the head side of the diff.
        public var line: Int?
        public var severity: Severity
        /// One line: what is wrong.
        public var title: String
        /// The explanation, Markdown. May be empty.
        public var detail: String

        public init(
            file: String? = nil, line: Int? = nil, severity: Severity = .concern,
            title: String, detail: String = ""
        ) {
            self.file = file
            self.line = line
            self.severity = severity
            self.title = title
            self.detail = detail
        }

        /// Whether this finding can be pinned to a line of the diff as a review comment.
        public var anchor: (path: String, line: Int)? {
            guard let file, !file.isEmpty, let line, line > 0 else { return nil }
            return (file, line)
        }

        /// The finding as the user would send it to GitHub. The severity is folded into the lead
        /// line rather than left as a field, so a submitted comment reads as prose written by a
        /// reviewer and not as a serialized struct.
        public var commentBody: String {
            let lead = severity == .concern ? title : "\(severity.label): \(title)"
            let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "**\(lead)**" : "**\(lead)**\n\n\(detail)"
        }
    }

    /// The review's own words — what was looked at and what the verdict rests on.
    public var summary: String
    public var verdict: Verdict
    public var findings: [Finding]

    public init(summary: String, verdict: Verdict, findings: [Finding] = []) {
        self.summary = summary
        self.verdict = verdict
        self.findings = findings
    }

    /// The findings that can become review comments, in severity order.
    public var anchoredFindings: [Finding] {
        findings.filter { $0.anchor != nil }
    }

    public static func isReviewTool(_ toolName: String) -> Bool {
        toolName == Self.toolName || toolName == Self.qualifiedToolName
    }

    /// Parse the tool input, or `nil` when it carries no usable review.
    ///
    /// Lenient in the same spirit as `ExitPlanMode.plan(from:)`: only `summary` is truly required
    /// (a review with neither a summary nor a finding says nothing). An unrecognized verdict falls
    /// back to `.comment` and an unrecognized severity to `.concern`, because a model that invents
    /// a word should still have its findings recorded rather than dropped on the floor.
    public static func review(from input: JSONValue) -> PullRequestReview? {
        let summary = (input["summary"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let findings = (input["findings"]?.arrayValue ?? []).compactMap(finding(from:))
        guard !summary.isEmpty || !findings.isEmpty else { return nil }
        let verdict = input["verdict"]?.stringValue
            .flatMap { Verdict(rawValue: $0.lowercased()) } ?? .comment
        return PullRequestReview(summary: summary, verdict: verdict, findings: findings)
    }

    private static func finding(from value: JSONValue) -> Finding? {
        let title = (value["title"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (value["detail"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A finding with no words at all is noise; one with only a detail keeps the detail as its
        // title so the card has something to show.
        guard !title.isEmpty || !detail.isEmpty else { return nil }
        let file = value["file"]?.stringValue
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let severity = value["severity"]?.stringValue
            .flatMap { Severity(rawValue: $0.lowercased()) } ?? .concern
        return Finding(
            file: file, line: value["line"]?.intValue, severity: severity,
            title: title.isEmpty ? detail : title,
            detail: title.isEmpty ? "" : detail)
    }
}
