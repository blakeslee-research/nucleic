import Foundation

// The pull-request state rules the Version tab is built on, as pure functions over scalar facts.
//
// They live in Core rather than beside the view for one reason: `AppStore` needs the same verdict
// for the tab badge that the tab itself draws with. It used to keep a hand-ported copy of a single
// branch of `group(_:viewer:)`, and the copy quietly drifted — the rule below is delicate (see the
// `nil`-versus-`[]` distinction throughout), so one implementation with one set of tests is the
// only arrangement that stays true. Everything that needs a palette, an icon, or a view stays in
// `VersionPanelView`; this file knows nothing about AppKit.

/// Where one pull request sits in the Version tab, in the order the groups are shown. The order is
/// "what does this want from me": something to review, something handed back, something to land,
/// then everything else still moving.
public enum VersionGroup: String, CaseIterable, Identifiable, Sendable {
    case needsYourReview
    case returnedToYou
    case readyToMerge
    case assignedToYou
    case inFlight

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .needsYourReview: "Needs your review"
        case .returnedToYou: "Returned to you"
        case .readyToMerge: "Ready to merge"
        case .assignedToYou: "Assigned to you"
        case .inFlight: "In flight"
        }
    }

    public var help: String {
        switch self {
        case .needsYourReview:
            return "Open pull requests someone else opened that nobody has reviewed yet"
        case .returnedToYou:
            return "Your pull requests with changes requested, failing checks, or conflicts"
        case .readyToMerge:
            return "Approved, no conflicts, and checks are green (or the repo has none)"
        case .assignedToYou:
            return "Open pull requests GitHub has assigned to your account"
        case .inFlight:
            return "Everything else still open — drafts, checks running, waiting on others"
        }
    }
}

/// The scalar facts about one pull request that the grouping and chip rules actually read.
///
/// Deliberately a plain value rather than the API model: `GitHubPullRequest` decodes from the wire
/// and exposes no memberwise init, so a test could never build the interesting cases. Everything
/// here is either a `Bool` or a publicly-constructible summary, so the rules below can be exercised
/// directly.
///
/// The two optionals carry a real distinction: the poll fetches checks and reviews only for the ten
/// most recently updated PRs, so `nil` means **not fetched**, never "none". No rule may read `nil`
/// as a verdict.
public struct VersionPRFacts: Equatable, Sendable {
    public var number: Int
    public var isDraft: Bool
    public var isMerged: Bool
    /// The PR author's login, when the list carried a user.
    public var authorLogin: String?
    /// GitHub accounts explicitly requested to review this PR. `nil` means an older or incomplete
    /// list payload did not include the field; an empty array means GitHub reported no requests.
    public var requestedReviewerLogins: [String]?
    /// GitHub accounts this PR is assigned to. Same `nil` vs `[]` distinction as the reviewers
    /// above: `nil` is "the payload didn't say", `[]` is "GitHub says nobody".
    public var assigneeLogins: [String]?
    /// Latest-verdict-per-reviewer tallies, or `nil` when this PR's reviews weren't fetched.
    public var reviews: GitHubReviewSummary?
    /// CI rollup, or `nil` when this PR's checks weren't fetched.
    public var checks: GitHubCheckSummary?
    /// GitHub's `mergeable_state` — only `dirty` is read here, as the conflict signal.
    public var mergeableState: String?
    /// Whether this PR's head branch is checked out by one of the project's local sessions.
    public var matchesLocalSession: Bool

    /// Spelled out rather than left implicit: the type is `public`, and Swift's synthesized
    /// memberwise init is not — without this neither the app nor its tests could build one.
    public init(
        number: Int,
        isDraft: Bool = false,
        isMerged: Bool = false,
        authorLogin: String? = nil,
        requestedReviewerLogins: [String]? = nil,
        assigneeLogins: [String]? = nil,
        reviews: GitHubReviewSummary? = nil,
        checks: GitHubCheckSummary? = nil,
        mergeableState: String? = nil,
        matchesLocalSession: Bool = false
    ) {
        self.number = number
        self.isDraft = isDraft
        self.isMerged = isMerged
        self.authorLogin = authorLogin
        self.requestedReviewerLogins = requestedReviewerLogins
        self.assigneeLogins = assigneeLogins
        self.reviews = reviews
        self.checks = checks
        self.mergeableState = mergeableState
        self.matchesLocalSession = matchesLocalSession
    }

    /// Fold a list PR plus its (possibly missing) checks/reviews into the scalar facts.
    public init(
        pull: GitHubPullRequest,
        checks: GitHubCheckSummary?,
        reviews: GitHubReviewSummary?,
        matchesLocalSession: Bool
    ) {
        self.init(
            number: pull.number,
            isDraft: pull.draft ?? false,
            isMerged: pull.merged ?? false,
            authorLogin: pull.user?.login,
            requestedReviewerLogins: pull.requestedReviewers?.map(\.login),
            assigneeLogins: pull.assignees?.map(\.login),
            reviews: reviews,
            checks: checks,
            mergeableState: pull.mergeableState,
            matchesLocalSession: matchesLocalSession)
    }

    /// A merge conflict against the base branch.
    public var hasConflicts: Bool { mergeableState?.lowercased() == "dirty" }
    /// CI reported a failure. `nil` checks (not fetched) are never "failing".
    public var checksFailing: Bool { checks?.state == .failing }
    /// Someone is blocking the merge.
    public var changesRequested: Bool { (reviews?.changesRequested ?? 0) > 0 }
    /// Approved and nobody blocking.
    public var isApproved: Bool { (reviews?.approved ?? 0) > 0 && !changesRequested }
    /// Whether anyone has recorded a real verdict (approval or block) yet. `false` when reviews
    /// weren't fetched — an unknown review state is not "reviewed".
    public var hasVerdict: Bool {
        guard let reviews else { return false }
        return reviews.approved > 0 || reviews.changesRequested > 0
    }

    /// Whether GitHub has assigned this PR to `viewer`. False when the viewer is unknown or the
    /// payload carried no assignees — like every other rule here, an absent field is never a claim.
    public func isAssigned(to viewer: String?) -> Bool {
        guard let viewer, !viewer.isEmpty, let assigneeLogins else { return false }
        return assigneeLogins.contains { $0.caseInsensitiveCompare(viewer) == .orderedSame }
    }
}

/// The Version tab's state rules, as pure functions over `VersionPRFacts`. The chip rules — the
/// half that picks a glyph and a role — are an extension over in `VersionPanelView`.
public enum VersionGrouping {
    /// Which group a pull request belongs in, given the signed-in GitHub login (`nil` when the
    /// viewer identity hasn't resolved).
    ///
    /// Precedence, first match wins:
    ///
    ///  1. **Needs your review** — the viewer is known, the PR is open, not a draft, GitHub
    ///     explicitly requested the viewer as a reviewer, and no reviewer has recorded a verdict.
    ///     Older or incomplete list payloads lack requested reviewers, so only in that `nil` case
    ///     does the tab retain the conservative fallback: an untouched PR opened by someone else.
    ///     With no viewer identity the group is suppressed entirely and the tab never guesses that
    ///     something is waiting on you.
    ///  2. **Returned to you** — yours (see `isOwn`), not a draft, and blocked: changes requested,
    ///     checks failing, or a conflict with the base.
    ///  3. **Ready to merge** — not a draft, approved with nobody blocking, no conflict, and checks
    ///     are *known* to be green or absent. Unknown checks (outside the poll's detail budget)
    ///     never read as ready.
    ///  4. **Assigned to you** — not a draft, and GitHub lists the viewer among the PR's assignees.
    ///     Last of the actionable branches because it says nothing about *what* to do: if the PR is
    ///     also blocked or approved, those branches above describe it better. It exists because an
    ///     assignment is the plainest statement GitHub has that a change is yours to carry, and
    ///     without it the single most common shape — you opened it, you're assigned to it, nobody
    ///     has reviewed it yet — fell all the way through to "In flight" and left the whole
    ///     cross-project attention feed empty.
    ///  5. **In flight** — everything else: drafts, checks still running, others' PRs already under
    ///     review, and approved PRs whose CI we haven't fetched.
    public static func group(_ facts: VersionPRFacts, viewer: String?) -> VersionGroup {
        // A PR that just merged is never actionable — the group rules below all describe
        // something the viewer might still do, and none of them apply once the merge landed.
        if facts.isMerged { return .inFlight }
        if let viewer, !viewer.isEmpty, !facts.isDraft, !facts.isMerged, !facts.hasVerdict {
            if let requested = facts.requestedReviewerLogins {
                if requested.contains(where: {
                    $0.caseInsensitiveCompare(viewer) == .orderedSame
                }) {
                    return .needsYourReview
                }
            } else if let author = facts.authorLogin,
                      author.caseInsensitiveCompare(viewer) != .orderedSame {
                return .needsYourReview
            }
        }
        if isOwn(facts, viewer: viewer), !facts.isDraft,
           facts.changesRequested || facts.checksFailing || facts.hasConflicts {
            return .returnedToYou
        }
        if !facts.isDraft, facts.isApproved, !facts.hasConflicts,
           let state = facts.checks?.state, state == .passing || state == .none {
            return .readyToMerge
        }
        if !facts.isDraft, facts.isAssigned(to: viewer) { return .assignedToYou }
        return .inFlight
    }

    /// Whether this PR belongs in the Version tab's cross-project "Needs Attention" block — and,
    /// through ``AppStore/needsAttentionBadgeCount``, in the sidebar tab's badge.
    ///
    /// These are the four states with a concrete next action for the signed-in user: review a
    /// teammate's untouched PR, respond to a PR that came back, merge an approved PR, or carry a
    /// PR GitHub put your name on. Drafts, pending CI, and other waiting states remain visible
    /// under their project without competing for attention in the cross-project feed.
    public static func requiresAttention(_ facts: VersionPRFacts, viewer: String?) -> Bool {
        switch group(facts, viewer: viewer) {
        case .needsYourReview, .returnedToYou, .readyToMerge, .assignedToYou:
            return true
        case .inFlight:
            return false
        }
    }

    /// Whether this PR counts as the user's own work. True when a local session is on its head
    /// branch, the viewer opened it, or GitHub assigned it to the viewer — and, when the viewer
    /// identity hasn't resolved at all, true by default: on a single-user machine treating the
    /// repo's PRs as yours is the useful reading, and it's the same assumption that suppresses
    /// "Needs your review" in that state.
    public static func isOwn(_ facts: VersionPRFacts, viewer: String?) -> Bool {
        if facts.matchesLocalSession { return true }
        if facts.isAssigned(to: viewer) { return true }
        guard let viewer, !viewer.isEmpty else { return true }
        guard let author = facts.authorLogin else { return true }
        return author.caseInsensitiveCompare(viewer) == .orderedSame
    }
}
