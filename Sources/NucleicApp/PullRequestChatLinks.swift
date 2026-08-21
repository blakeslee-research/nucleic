import Foundation
import NucleicCore

/// The join between a pull request and the chats working on it.
///
/// There is no link table: the relationship is *derived* every time it's read, from facts the
/// session already carries. That's what lets a chat opened long before this feature existed show
/// up under its PR, and what keeps a chat linked when the PR is closed and reopened. Two rules,
/// unioned:
///
/// 1. **The persisted number.** `Session.pullRequestNumber` is set the moment `openPullRequest`
///    succeeds, and by `newChatForPullRequest` for a chat started *for* a PR. Authoritative when
///    present — the user said these belong together.
/// 2. **The head branch.** A chat checked out on (or shipping into) the PR's head ref is working
///    on that PR whether or not anything was ever persisted. This is the same branch-keyed rule
///    the Version tab and `PullRequestDetailView.addressInChat` already run on.
///
/// Pure and `Session`-only so it can be tested without a store, a database, or a network.
enum PullRequestChatLinks {
    /// Chats in `sessions` linked to pull request `number`, whose head branch is `headRef`.
    ///
    /// - Parameters:
    ///   - sessions: the project's sessions. Order is preserved, so passing
    ///     `AppStore.sessions(for:)`'s newest-first array yields a newest-first list.
    ///   - number: the pull request's number.
    ///   - headRef: its head branch, when known. `nil` before the summary lands, which narrows the
    ///     match to rule 1 rather than guessing.
    ///   - includeArchived: archived chats are hidden by default — the section is for work you can
    ///     still pick up, and an archived chat's worktree is gone.
    static func chats(
        in sessions: [Session],
        number: Int,
        headRef: String?,
        includeArchived: Bool = false
    ) -> [Session] {
        sessions.filter { session in
            guard includeArchived || !session.archived else { return false }
            if session.pullRequestNumber == number { return true }
            guard let headRef, !headRef.isEmpty else { return false }
            // `shipBranch` counts because that's how a chat started *for* a fork-less PR is wired:
            // it sits on its own fresh branch and merges back into the PR's head.
            return session.branch == headRef || session.shipBranch == headRef
        }
    }
}
