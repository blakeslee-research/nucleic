import Foundation

/// The per-run bridge for `nucleic_pull_request_review`, threaded AppStore → SessionController →
/// backend → MCP server on `RunSpec`, in the same closure-bundle style as ``KnowledgeToolHandlers``.
///
/// Nil on a `RunSpec` means the tool is not exposed to that run at all — which is the whole gate:
/// only a chat that was opened *for* a pull request (one with a `pullRequestHandoff` on its
/// `Session`) gets a bundle, so an ordinary chat cannot file a review against a pull request it has
/// nothing to do with.
public struct PullRequestReviewHandlers: Sendable {
    /// Record the review and return the one-line confirmation the agent reads back: what was
    /// recorded, and how much of it became draft review comments. Never throws and never blocks on
    /// the user — nothing is sent to GitHub, so there is nothing to wait for.
    public let submit: @Sendable (PullRequestReview) async -> String

    public init(submit: @escaping @Sendable (PullRequestReview) async -> String) {
        self.submit = submit
    }
}
