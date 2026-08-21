import Foundation
import NucleicCore

/// The opening prompt for a chat started **for** a pull request.
///
/// Plain Markdown sent as the first message when a user starts a nonblank PR chat. Pure and free
/// of view state, so what the agent is handed can be pinned by a test rather than eyeballed.
enum PullRequestChatPrompt {
    /// What the user said they wanted the chat to do. The intent picks the closing instruction —
    /// the facts above it (which PR, which branches, which files) are the same either way, because
    /// they're what the agent needs whatever it's being asked for.
    enum Intent: String, CaseIterable, Identifiable, Sendable {
        case review
        case addressFeedback
        case blank

        var id: String { rawValue }

        var label: String {
            switch self {
            case .review: "Review This PR"
            case .addressFeedback: "Address Review Feedback"
            case .blank: "Blank Chat"
            }
        }

        var systemImage: String {
            switch self {
            case .review: "eye"
            case .addressFeedback: "bubble.left.and.bubble.right"
            case .blank: "square.dashed"
            }
        }

        /// How the transcript should label a prompt written under this intent. `.blank` writes no
        /// prompt at all, so it has no handoff kind.
        var handoffKind: PullRequestHandoff.Kind? {
            switch self {
            case .review: .review
            case .addressFeedback: .addressFeedback
            case .blank: nil
            }
        }
    }

    /// How many changed files the draft names before it stops listing them. A PR that touches a
    /// hundred files would otherwise bury the instruction under its own manifest; the count that
    /// follows keeps the size of the change honest.
    static let fileListLimit = 20

    /// Build the opening prompt.
    ///
    /// - Parameters:
    ///   - intent: `.blank` returns an empty prompt and starts no turn; every other intent supplies
    ///     the opening instruction for the new chat.
    ///   - pull: the pull request the chat is being started for.
    ///   - files: its changed files, when the caller already has the detail bundle. Empty is fine
    ///     and simply omits the manifest — the PR viewer's list snapshot has no file list, and
    ///     waiting on a fetch to open a composer is a worse trade than a shorter prompt.
    ///   - headAvailableLocally: whether the chat could actually be cut from `pull.head.ref`. False
    ///     for a fork PR whose head branch isn't on `origin` — the chat is standing on the *base*
    ///     branch instead, and the draft has to say so or the agent will look for changes that
    ///     aren't in its worktree.
    static func draft(
        intent: Intent,
        pull: GitHubPullRequest,
        files: [GitHubPullRequestFile] = [],
        headAvailableLocally: Bool = true
    ) -> String {
        guard let handoffKind = intent.handoffKind else { return "" }

        var lines = ["#\(pull.number) \(pull.title)"]
        lines.append("")
        lines.append("Branches: `\(pull.head.ref)` → `\(pull.base.ref)`")
        if let author = pull.user?.login, !author.isEmpty {
            lines.append("Author: @\(author)")
        }
        if let url = pull.htmlURL, !url.isEmpty {
            lines.append("Link: \(url)")
        }

        if let body = pull.body?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
            lines.append(contentsOf: ["", "## Description", "", body])
        }

        if !files.isEmpty {
            lines.append(contentsOf: ["", "## Changed files", ""])
            for file in files.prefix(fileListLimit) {
                lines.append("- `\(file.filename)` (+\(file.additions)/-\(file.deletions))")
            }
            let remaining = files.count - fileListLimit
            if remaining > 0 {
                lines.append("- …and \(remaining) more")
            }
        }

        lines.append(contentsOf: ["", instruction(intent, pull: pull)])

        if !headAvailableLocally {
            lines.append("")
            lines.append(forkNote(pull))
        }

        // The prompt is sent for the user rather than typed by them, so it carries the header that
        // makes the transcript render it as a pull-request card instead of a user bubble.
        return handoff(handoffKind, pull: pull).prefixed(lines.joined(separator: "\n"))
    }

    /// The transcript card's header for a prompt about `pull`.
    static func handoff(
        _ kind: PullRequestHandoff.Kind, pull: GitHubPullRequest,
        location: String? = nil, participants: [String] = []
    ) -> PullRequestHandoff {
        PullRequestHandoff(
            kind: kind,
            number: pull.number,
            title: pull.title,
            headRef: pull.head.ref,
            baseRef: pull.base.ref,
            url: pull.htmlURL.flatMap { $0.isEmpty ? nil : $0 },
            headSHA: pull.head.sha.isEmpty ? nil : pull.head.sha,
            author: pull.user.map(\.login).flatMap { $0.isEmpty ? nil : $0 },
            location: location,
            participants: participants)
    }

    /// The one sentence naming what to do and which branch to do it on.
    private static func instruction(_ intent: Intent, pull: GitHubPullRequest) -> String {
        switch intent {
        case .review:
            return """
                Review this pull request. The work is on branch `\(pull.head.ref)`; compare it \
                against `\(pull.base.ref)` and report what you find. Don't change anything unless \
                I ask.
                """
        case .addressFeedback:
            return """
                Address the review feedback on this pull request. Read its review comments, then \
                make the changes on branch `\(pull.head.ref)`.
                """
        case .blank:
            return ""
        }
    }

    /// Said out loud when the chat could not be cut from the PR's head — the agent is standing on
    /// the base branch and would otherwise hunt for a diff its worktree doesn't contain.
    static func forkNote(_ pull: GitHubPullRequest) -> String {
        """
        Note: `\(pull.head.ref)` isn't available in this checkout (it lives in a fork), so this \
        chat is standing on `\(pull.base.ref)` instead. Read the pull request's diff from GitHub \
        rather than from local branches.
        """
    }
}
