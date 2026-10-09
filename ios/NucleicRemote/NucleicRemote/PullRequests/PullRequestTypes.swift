import Foundation
import NucleicProtocol  // JSONValue — becomes `import HydrangeaProtocol` at the Phase 8 cutover.

// iOS-local, decode-only copies of the Mac app's `PullRequestHandoff` and `PullRequestReview`.
//
// The Mac declares the real types (today `Sources/NucleicProtocol`, after the Hydrangea Phase 8
// cutover `Sources/NucleicCore`). They are app-domain, so they cannot live in the SDK's
// HydrangeaProtocol (purity gate), and the phone must not link NucleicCore — so the phone keeps its
// own copy. Neither is a sync-envelope message kind; both ride as opaque payloads the phone already
// receives:
//   * `PullRequestHandoff` is JSON in an HTML-comment marker on the first line of a user message's
//     text (`<!-- nucleic:pr-handoff {…} -->`), written by the Mac's `markerLine()`.
//   * `PullRequestReview` is the `input` of the `nucleic_pull_request_review` tool call, parsed
//     leniently from a `JSONValue`.
//
// KEEP IN SYNC with the Mac declarations: the JSON spellings and the lenient-parse rules must match
// exactly, because the Mac is the only writer. The encode side (`markerLine`, `prefixed`,
// `commentBody`) is deliberately not copied — the phone never produces these.

/// The structured header on a prompt the Mac wrote for the user when it handed a pull request to a
/// chat. Decoded from the first-line marker of a user message; see `split`.
struct PullRequestHandoff: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case review
        case addressFeedback
        case reviewThread
    }

    var kind: Kind
    var number: Int
    var title: String
    var headRef: String
    var baseRef: String
    var url: String?
    var headSHA: String?
    var author: String?
    /// `path:line` (or bare `path`) — `.reviewThread` only.
    var location: String?
    /// Logins quoted in a `.reviewThread` handoff. Required on the wire (the Mac always writes it).
    var participants: [String]

    // Explicit so the wire spellings are pinned in source, not inferred from property names.
    private enum CodingKeys: String, CodingKey {
        case kind, number, title, headRef, baseRef, url, headSHA, author, location, participants
    }

    private static let markerPrefix = "<!-- nucleic:pr-handoff "
    private static let markerSuffix = " -->"

    /// Split a message into its handoff header and the prompt below it, or `nil` when it isn't a
    /// handoff. The marker only counts on the **first** line.
    static func split(_ message: String) -> (handoff: PullRequestHandoff, body: String)? {
        let firstLineEnd = message.firstIndex(of: "\n") ?? message.endIndex
        let firstLine = message[..<firstLineEnd].trimmingCharacters(in: .whitespaces)
        guard firstLine.hasPrefix(markerPrefix), firstLine.hasSuffix(markerSuffix) else {
            return nil
        }
        let json = firstLine.dropFirst(markerPrefix.count).dropLast(markerSuffix.count)
        guard let data = json.data(using: .utf8),
              let handoff = try? JSONDecoder().decode(PullRequestHandoff.self, from: data)
        else { return nil }
        let rest = firstLineEnd == message.endIndex
            ? "" : String(message[message.index(after: firstLineEnd)...])
        return (handoff, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The message with any handoff marker removed. Identity for an ordinary message.
    static func strip(_ message: String) -> String {
        split(message)?.body ?? message
    }
}

/// The structured review an agent files from a pull-request chat (`nucleic_pull_request_review`).
struct PullRequestReview: Codable, Equatable, Sendable {
    static let toolName = "nucleic_pull_request_review"
    static let qualifiedToolName = "mcp__nucleic__nucleic_pull_request_review"

    enum Verdict: String, Codable, Sendable, CaseIterable {
        case approve
        case requestChanges = "request_changes"
        case comment

        var label: String {
            switch self {
            case .approve: "Approve"
            case .requestChanges: "Request changes"
            case .comment: "Comment"
            }
        }
    }

    /// Ordered most to least severe, which is also the order findings are presented in.
    enum Severity: String, Codable, Sendable, CaseIterable {
        case blocker
        case concern
        case nit
        case praise

        var label: String {
            switch self {
            case .blocker: "Blocker"
            case .concern: "Concern"
            case .nit: "Nit"
            case .praise: "Praise"
            }
        }
    }

    struct Finding: Codable, Equatable, Sendable {
        var file: String?
        /// 1-based line on the head side of the diff.
        var line: Int?
        var severity: Severity
        var title: String
        /// Markdown. May be empty.
        var detail: String

        init(
            file: String? = nil, line: Int? = nil, severity: Severity = .concern,
            title: String, detail: String = ""
        ) {
            self.file = file
            self.line = line
            self.severity = severity
            self.title = title
            self.detail = detail
        }

        /// Whether this finding can be pinned to a line of the diff.
        var anchor: (path: String, line: Int)? {
            guard let file, !file.isEmpty, let line, line > 0 else { return nil }
            return (file, line)
        }
    }

    var summary: String
    var verdict: Verdict
    var findings: [Finding]

    init(summary: String, verdict: Verdict, findings: [Finding] = []) {
        self.summary = summary
        self.verdict = verdict
        self.findings = findings
    }

    /// The findings that can become review comments, in severity order.
    var anchoredFindings: [Finding] {
        findings.filter { $0.anchor != nil }
    }

    static func isReviewTool(_ toolName: String) -> Bool {
        toolName == Self.toolName || toolName == Self.qualifiedToolName
    }

    /// Parse the tool input, or `nil` when it carries no usable review. Lenient exactly like the
    /// Mac: an unknown verdict falls back to `.comment`, an unknown severity to `.concern`.
    static func review(from input: JSONValue) -> PullRequestReview? {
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
