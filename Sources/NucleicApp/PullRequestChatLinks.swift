import Foundation
import NucleicCore

/// The join between a pull request and the chats working on it — in both directions, and in one
/// place, because every surface that draws the relationship has to agree about it.
///
/// There is no link table: the relationship is *derived* every time it's read, from facts the
/// session already carries. That's what lets a chat opened long before this feature existed show
/// up under its PR, and what keeps a chat linked when the PR is closed and reopened. Three facts
/// tie a chat to a pull request, unioned:
///
/// 1. **The persisted number.** `Session.pullRequestNumber` is set the moment `openPullRequest`
///    succeeds, and by `newChatForPullRequest` for a chat started *for* a PR. Authoritative when
///    present — the user said these belong together.
/// 2. **The handoff.** A chat opened *for* a pull request carries `Session.pullRequestHandoff`,
///    written at creation from the marker on its opening message (see `PullRequestHandoff`). This
///    is what links an "Address in chat…" chat, which is cut onto a fresh branch of its own and
///    never opens a PR, so neither of the other two rules can see it.
/// 3. **The head branch.** A chat checked out on (or shipping into) the PR's head ref is working
///    on that PR whether or not anything was ever persisted.
///
/// Pure and `Session`-only so it can be tested without a store, a database, or a network. The one
/// fact these functions can't know — whether a branch has a live PR that was opened outside
/// Nucleic — is passed in as a lookup closure by the callers that have the store.
enum PullRequestChatLinks {

    // MARK: - Pull request → chats

    /// Chats in `sessions` linked to pull request `number`, whose head branch is `headRef`.
    ///
    /// - Parameters:
    ///   - sessions: the project's sessions. Order is preserved, so passing
    ///     `AppStore.sessions(for:)`'s newest-first array yields a newest-first list.
    ///   - number: the pull request's number.
    ///   - headRef: its head branch, when known. `nil` before the summary lands, which narrows the
    ///     match to the persisted rules rather than guessing.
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
            if numbers(of: session).contains(number) { return true }
            guard let headRef, !headRef.isEmpty else { return false }
            return branches(of: session).contains(headRef)
        }
    }

    // MARK: - Pull request → the one originating chat

    /// The chat a pull-request row points back at, reduced to what a row draws.
    struct Chat: Equatable, Sendable {
        var sessionID: SessionID
        var title: String
    }

    /// A project's chats keyed the two ways a pull request finds one: by a branch it is standing on
    /// or shipping into, and by a PR number it claims.
    ///
    /// Built once per reload rather than scanned per row, and `Equatable` so a view can hold it as
    /// state without redrawing on an identical reload.
    struct Index: Equatable, Sendable {
        /// Keyed by `Session.branch` *and* `Session.shipBranch` — a chat cut for a fork-less PR
        /// sits on its own branch and merges back into the PR's head, so the ship target is as
        /// much a link as the checkout is.
        var byBranch: [String: Chat] = [:]
        /// Keyed by the number the chat's own work opened and by the number it was opened *for*.
        /// Lets a PR whose head branch was renamed still join back to its chat.
        var byNumber: [Int: Chat] = [:]

        init(byBranch: [String: Chat] = [:], byNumber: [Int: Chat] = [:]) {
            self.byBranch = byBranch
            self.byNumber = byNumber
        }
    }

    /// Index `sessions` for `chat(for:in:)`.
    ///
    /// First writer wins for each key, so passing `AppStore.sessions(for:)`'s newest-first array
    /// means the most recent chat claims a branch or a number — and both maps carry the same
    /// precedence, so they can never disagree about which chat won. Archived chats never claim
    /// anything; a chat with no branch at all still claims its numbers, which is how a review chat
    /// whose worktree hasn't been cut yet stays findable.
    static func index(_ sessions: [Session]) -> Index {
        var index = Index()
        for session in sessions where !session.archived {
            let chat = Chat(sessionID: session.id, title: session.title)
            for branch in branches(of: session) where index.byBranch[branch] == nil {
                index.byBranch[branch] = chat
            }
            for number in numbers(of: session) where index.byNumber[number] == nil {
                index.byNumber[number] = chat
            }
        }
        return index
    }

    /// Join a PR back to the chat that produced it: head branch first (the durable fact, and the
    /// same exact-match rule `GitHubProjectSnapshot.pullRequest(forBranch:)` uses), then the number
    /// a chat claims — which survives a branch rename.
    static func chat(for pull: GitHubPullRequest, in index: Index?) -> Chat? {
        guard let index else { return nil }
        if let direct = index.byBranch[pull.head.ref] { return direct }
        return index.byNumber[pull.number]
    }

    // MARK: - Chat → its pull request

    /// The pull request `session` is on, if any — the reverse of `chats(in:number:headRef:)`, and
    /// the single answer behind both `PullRequestPanel` and `SessionPullRequestChip`.
    ///
    /// The live lookup wins because it knows the current state (draft/merged/closed, checks); the
    /// persisted rules are what keep the link when the PR has since closed (snapshots only retain
    /// open ones), when the chat sits on its own branch, or when there is no GitHub poll at all.
    ///
    /// - Parameter live: the PR currently open for a branch, from the store's poll — passed in so
    ///   this stays testable without a store.
    static func pullRequest(
        for session: Session?,
        live: (String) -> GitHubPullRequest?
    ) -> (number: Int, summary: GitHubPullRequest?)? {
        guard let session else { return nil }
        for branch in branches(of: session) {
            if let found = live(branch) { return (found.number, found) }
        }
        if let number = numbers(of: session).first { return (number, nil) }
        return nil
    }

    // MARK: - The facts a session carries

    /// Every branch name that ties `session` to a pull request's head: the branch it is standing on
    /// and, when it ships somewhere other than the project default, the branch it merges into.
    /// Blank names are dropped — they'd match the many sessions that have no branch at all.
    static func branches(of session: Session) -> [String] {
        [session.branch, session.shipBranch]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
    }

    /// Every pull-request number `session` claims: the PR its own work opened, and the PR it was
    /// opened *for*. In that order — a chat that opened a PR is primarily about that PR, even if it
    /// also started life reviewing another one.
    static func numbers(of session: Session) -> [Int] {
        var numbers: [Int] = []
        if let number = session.pullRequestNumber { numbers.append(number) }
        if let handoff = session.pullRequestHandoff, !numbers.contains(handoff.number) {
            numbers.append(handoff.number)
        }
        return numbers
    }
}
