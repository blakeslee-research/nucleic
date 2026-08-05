import Foundation

/// The read model over ``GitHubAPIClient``: one coherent, cached, per-project picture of what
/// GitHub says about a checkout, plus the handful of mutations the UI can perform on it.
///
/// ``GitHubAPIClient`` is deliberately thin — one endpoint per method, no retries, no schedule, no
/// memory of what a *project* looks like. Everything above that line lives here:
///
///   • **Resolution.** A project is a path on disk; GitHub is addressed by `owner/name`. This is
///     the one place that walks from one to the other (origin remote → ``GitHubRepoID``), and the
///     one place that remembers the answer so the poll doesn't shell out to git every minute.
///   • **Assembly.** A useful snapshot is five endpoints deep (repo, PRs, checks, reviews, runs).
///     Fetching them is a budget problem — ``GitHubAPIClient/checkSummary(_:ref:)`` alone costs two
///     requests per PR — so the fan-out is capped (see ``pullRequestsNeedingDetail(_:limit:)``) and
///     the cap is a pure function, testable without a transport.
///   • **Degradation.** Any of those calls can fail independently. A snapshot keeps whatever
///     succeeded and falls back to the previous value for whatever didn't, so one flaky endpoint
///     never blanks a project's PR list. The *reason* it degraded is carried explicitly in
///     ``GitHubAvailability`` rather than as a string, because "sign in", "your token was revoked",
///     "come back at 14:32" and "something went wrong" are four different pieces of UI.
///
/// It never sleeps and never schedules: `AppStore.startGitHubPolling` owns the cadence, exactly as
/// the client leaves rate-limit backoff to its caller.
public actor GitHubService {

    // MARK: - Configuration

    /// Resolves a checkout's `origin` remote URL. Injectable so tests assemble snapshots without a
    /// git repo on disk.
    public typealias RemoteResolver = @Sendable (String) async -> String?

    /// How many open PRs get their checks and reviews fetched per refresh.
    ///
    /// The cap exists because detail is the expensive part: a check summary is *two* requests
    /// (commit statuses + check runs) and reviews a third, so an uncapped repo with 40 open PRs
    /// would spend 120 requests a minute — 2.4× a user token's hourly budget — to populate rows
    /// nobody scrolled to. Ten covers what a PR list shows before it needs scrolling.
    public static let detailFetchLimit = 10

    /// How many recent workflow runs a snapshot carries. One page, newest-first.
    public static let workflowRunLimit = 20

    // MARK: - Dependencies

    private let client: GitHubAPIClient
    private let remoteResolver: RemoteResolver
    private let now: @Sendable () -> Date

    public init(
        client: GitHubAPIClient = GitHubAPIClient(),
        remoteResolver: @escaping RemoteResolver = GitHubService.liveRemoteResolver,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.remoteResolver = remoteResolver
        self.now = now
    }

    /// The default resolver: the same `origin` probe session transfer uses.
    ///
    /// Note that ``TransferGitProbe/repoIdentity(rootPath:)`` returns the *normalized* remote, which
    /// is lowercased — so a resolved ``GitHubRepoID`` may not match GitHub's canonical casing. That
    /// is fine for addressing (GitHub's API is case-insensitive on owner/repo) and the canonical
    /// spelling comes back on the fetched ``GitHubRepository`` for anything user-visible.
    public static let liveRemoteResolver: RemoteResolver = { root in
        (try? await TransferGitProbe().repoIdentity(rootPath: root))?.normalizedRemote
    }

    // MARK: - Cache

    /// The most recent snapshot per checkout root — the value a UI renders between polls, and the
    /// fallback a partially-failed refresh keeps.
    private var snapshots: [String: GitHubProjectSnapshot] = [:]
    /// Resolved identities, so the poll doesn't shell out to git for every project every minute.
    private var repoIDs: [String: GitHubRepoID] = [:]
    /// Roots whose origin isn't a github.com repo. Remembered so they're skipped for free rather
    /// than re-probed on each pass.
    private var nonGitHubRoots: Set<String> = []

    /// The last snapshot fetched for `root`, if any.
    public func lastGood(root: String) -> GitHubProjectSnapshot? { snapshots[root] }

    /// Every cached snapshot, keyed by checkout root.
    public func allSnapshots() -> [String: GitHubProjectSnapshot] { snapshots }

    /// The rate-limit headers from the client's most recent response.
    public func rateLimit() async -> GitHubRateLimit? { await client.rateLimit }

    /// Forget everything read under the current token — snapshots, resolved identities, and the
    /// client's conditional-request cache. Call on sign-out or a token change so a new credential
    /// never reads a body fetched under the old one.
    public func clearCaches() async {
        snapshots.removeAll()
        repoIDs.removeAll()
        nonGitHubRoots.removeAll()
        await client.clearCaches()
    }

    /// Drop one checkout's cached state (project removed, repo relocated).
    public func forget(root: String) {
        snapshots.removeValue(forKey: root)
        repoIDs.removeValue(forKey: root)
        nonGitHubRoots.remove(root)
    }

    // MARK: - Identity

    /// The GitHub identity of the repo checked out at `root`, or `nil` when its origin isn't a
    /// github.com repo (no remote, a GitLab remote, an Enterprise host). Memoized both ways.
    public func repoID(root: String) async -> GitHubRepoID? {
        if let cached = repoIDs[root] { return cached }
        if nonGitHubRoots.contains(root) { return nil }
        guard let remote = await remoteResolver(root),
              let id = GitHubRepoID.from(remoteURL: remote)
        else {
            nonGitHubRoots.insert(root)
            return nil
        }
        repoIDs[root] = id
        return id
    }

    // MARK: - Refresh

    /// Fetch everything a project's GitHub panel renders, and cache it.
    ///
    /// Returns `nil` — and caches nothing — when `root` isn't a GitHub checkout; that's "this
    /// project has no GitHub", not a failure state. Otherwise a snapshot always comes back, even
    /// when every call failed: the ``GitHubProjectSnapshot/availability`` says why, and the payload
    /// is whatever survived (this refresh's successes, the previous snapshot's values for the rest).
    ///
    /// The order is deliberate. The repository fetch goes first because it is the cheapest probe of
    /// whether GitHub will talk to us at all: a `notAuthenticated`/`unauthorized`/`rateLimited`
    /// there means the remaining ~30 requests would fail identically, so they're skipped rather
    /// than spent proving the same point.
    @discardableResult
    public func refreshSnapshot(root: String) async -> GitHubProjectSnapshot? {
        guard let id = await repoID(root: root) else { return nil }
        let previous = snapshots[root]

        // Pre-flight: the client would throw `.rateLimited` on every one of these calls, and each
        // 403 still costs a round trip. If the window is spent, say so without touching the network.
        if let limit = await client.rateLimit, limit.isExhausted {
            let snapshot = GitHubProjectSnapshot(
                repoID: id, previous: previous, fetchedAt: now(),
                availability: .rateLimited(until: limit.resetAt))
            snapshots[root] = snapshot
            return snapshot
        }

        var repository = previous?.repository
        var openPullRequests = previous?.openPullRequests ?? []
        var checks = previous?.checksByPRNumber ?? [:]
        var reviews = previous?.reviewsByPRNumber ?? [:]
        var runs = previous?.recentWorkflowRuns ?? []
        var availability = GitHubAvailability.ready

        /// Record the first non-ready reason seen; a later success doesn't erase it, and a later
        /// failure doesn't overwrite the more specific earlier one.
        func note(_ error: any Error) {
            let mapped = GitHubService.availability(for: error)
            if availability == .ready { availability = mapped }
        }

        do {
            repository = try await client.repository(id)
        } catch {
            note(error)
            if GitHubService.blocksFurtherRequests(availability) {
                let snapshot = GitHubProjectSnapshot(
                    repoID: id, previous: previous, fetchedAt: now(), availability: availability)
                snapshots[root] = snapshot
                return snapshot
            }
        }

        do {
            let fetched = try await client.listPullRequests(id, state: .open)
            openPullRequests = GitHubService.sortedByRecency(fetched)
            // Drop detail for PRs that closed since the last pass, so the maps don't grow without
            // bound over an app's lifetime.
            let live = Set(openPullRequests.map(\.number))
            checks = checks.filter { live.contains($0.key) }
            reviews = reviews.filter { live.contains($0.key) }
        } catch {
            note(error)
        }

        if !GitHubService.blocksFurtherRequests(availability) {
            for pull in GitHubService.pullRequestsNeedingDetail(openPullRequests) {
                do {
                    checks[pull.number] = try await client.checkSummary(id, ref: pull.head.sha)
                } catch {
                    note(error)
                }
                do {
                    reviews[pull.number] = GitHubReviewSummary.from(
                        reviews: try await client.listReviews(id, number: pull.number))
                } catch {
                    note(error)
                }
                if GitHubService.blocksFurtherRequests(availability) { break }
            }
        }

        if !GitHubService.blocksFurtherRequests(availability) {
            do {
                runs = try await client.listWorkflowRuns(id, perPage: Self.workflowRunLimit)
            } catch {
                note(error)
            }
        }

        let snapshot = GitHubProjectSnapshot(
            repoID: id, repository: repository, openPullRequests: openPullRequests,
            checksByPRNumber: checks, reviewsByPRNumber: reviews, recentWorkflowRuns: runs,
            fetchedAt: now(), availability: availability)
        snapshots[root] = snapshot
        return snapshot
    }

    // MARK: - Mutations
    //
    // Each is a thin passthrough that refreshes the affected snapshot on success, so the caller
    // never has to remember to. Errors propagate untouched — `AppStore` maps them to its error
    // surface, and `.notMergeable` in particular is a UI state its caller renders rather than an
    // alert.

    public func mergePullRequest(
        root: String, number: Int, method: GitHubMergeMethod = .squash,
        commitTitle: String? = nil, commitMessage: String? = nil
    ) async throws -> GitHubMergeResult {
        let id = try await requireRepoID(root: root)
        let result = try await client.mergePullRequest(
            id, number: number, method: method,
            commitTitle: commitTitle, commitMessage: commitMessage)
        await refreshSnapshot(root: root)
        return result
    }

    public func closePullRequest(root: String, number: Int) async throws -> GitHubPullRequest {
        let id = try await requireRepoID(root: root)
        let pull = try await client.updatePullRequest(id, number: number, state: .closed)
        await refreshSnapshot(root: root)
        return pull
    }

    public func reopenPullRequest(root: String, number: Int) async throws -> GitHubPullRequest {
        let id = try await requireRepoID(root: root)
        let pull = try await client.updatePullRequest(id, number: number, state: .open)
        await refreshSnapshot(root: root)
        return pull
    }

    public func dispatchWorkflow(
        root: String, workflowID: String, ref: String, inputs: [String: String] = [:]
    ) async throws {
        let id = try await requireRepoID(root: root)
        try await client.dispatchWorkflow(id, workflowID: workflowID, ref: ref, inputs: inputs)
        await refreshSnapshot(root: root)
    }

    public func rerunWorkflowRun(root: String, runID: Int) async throws {
        let id = try await requireRepoID(root: root)
        try await client.rerunWorkflowRun(id, runID: runID)
        await refreshSnapshot(root: root)
    }

    public func cancelWorkflowRun(root: String, runID: Int) async throws {
        let id = try await requireRepoID(root: root)
        try await client.cancelWorkflowRun(id, runID: runID)
        await refreshSnapshot(root: root)
    }

    /// The workflows defined in a project's repo — for a "run workflow" picker. Not part of the
    /// snapshot: it changes only when someone edits `.github/workflows`, so polling it every minute
    /// would be a request spent on nothing.
    public func listWorkflows(root: String) async throws -> [GitHubWorkflow] {
        try await client.listWorkflows(try await requireRepoID(root: root))
    }

    private func requireRepoID(root: String) async throws -> GitHubRepoID {
        guard let id = await repoID(root: root) else {
            throw GitHubAPIError.invalidRepoRemote(root)
        }
        return id
    }

    // MARK: - Repos (picker / publish)

    /// The signed-in user's repositories, most recently updated first — for a "browse GitHub" repo
    /// picker. A thin passthrough: the API already sorts by `updated`, so no re-sort is needed here.
    public func listUserRepositories() async throws -> [GitHubRepository] {
        try await client.listUserRepositories()
    }

    /// Create a new repository under the signed-in user's account — the first step of "publish this
    /// project to GitHub". Does not touch `root`'s git state; the caller wires the local checkout to
    /// the result.
    public func createRepository(
        name: String, isPrivate: Bool = true, description: String? = nil
    ) async throws -> GitHubRepository {
        try await client.createRepository(name: name, isPrivate: isPrivate, description: description)
    }

    /// Whether `root`'s origin already resolves to a GitHub repo — the publish-safety probe: a
    /// project that already has a GitHub origin must not be silently re-pointed at a new one.
    public func hasGitHubOrigin(root: String) async -> Bool {
        await repoID(root: root) != nil
    }

    // MARK: - Pure helpers
    //
    // Side-effect free and `static`, so the decisions that shape a refresh (what degrades to which
    // state, which PRs are worth spending requests on) are testable without a transport or a clock.

    /// How a failed call reads to the UI.
    ///
    /// The three that get their own state are the three with a *different remedy*: sign in, sign in
    /// again (the stored token is dead), wait. Everything else is a message.
    public static func availability(for error: any Error) -> GitHubAvailability {
        guard let api = error as? GitHubAPIError else {
            return .error(String(describing: error))
        }
        switch api {
        case .notAuthenticated: return .notAuthenticated
        case .unauthorized: return .tokenRevoked
        case .rateLimited(let resetAt): return .rateLimited(until: resetAt)
        default: return .error(api.description)
        }
    }

    /// Whether a state makes the rest of a refresh pointless. No token, a dead token, or a spent
    /// window fails *every* subsequent call identically — continuing just burns round trips (and,
    /// for a rate limit, digs the hole deeper). A `.error` doesn't qualify: a 404 on one PR's checks
    /// says nothing about the next call.
    public static func blocksFurtherRequests(_ availability: GitHubAvailability) -> Bool {
        switch availability {
        case .notAuthenticated, .tokenRevoked, .rateLimited: return true
        case .ready, .error: return false
        }
    }

    /// Most-recently-updated first — the order a PR list shows, and the order detail is budgeted in.
    /// PRs without an `updated_at` sort last, then by descending number, so the result is stable.
    public static func sortedByRecency(_ pulls: [GitHubPullRequest]) -> [GitHubPullRequest] {
        pulls.sorted { lhs, rhs in
            let l = lhs.updatedAt ?? .distantPast
            let r = rhs.updatedAt ?? .distantPast
            return l == r ? lhs.number > rhs.number : l > r
        }
    }

    /// The PRs whose checks and reviews are worth fetching this pass: the `limit` most recently
    /// updated. Assumes nothing about input order — it sorts — so a caller can't accidentally spend
    /// its budget on the oldest PRs by handing over GitHub's default ordering.
    public static func pullRequestsNeedingDetail(
        _ pulls: [GitHubPullRequest], limit: Int = GitHubService.detailFetchLimit
    ) -> [GitHubPullRequest] {
        guard limit > 0 else { return [] }
        return Array(sortedByRecency(pulls).prefix(limit))
    }

    /// The open PR whose head branch is `branch` — how a session's branch lights up as a PR without
    /// the session model knowing GitHub exists. Exact match: a PR's head ref is the branch name,
    /// and a prefix match would attach `feature/x`'s PR to `feature/x-2`.
    public static func pullRequest(
        forBranch branch: String, in pulls: [GitHubPullRequest]
    ) -> GitHubPullRequest? {
        guard !branch.isEmpty else { return nil }
        return pulls.first { $0.head.ref == branch && $0.isOpen }
    }
}

// MARK: - Snapshot

/// Why a snapshot's contents are (or aren't) trustworthy right now.
///
/// Separate from the payload because the four cases drive four different affordances: render,
/// offer sign-in, offer *re*-sign-in, or show a countdown. Collapsing them into an optional error
/// string would make "signed out" and "GitHub 500'd" the same banner.
public enum GitHubAvailability: Sendable, Equatable {
    /// Everything this refresh asked for arrived.
    case ready
    /// No token stored — the UI offers sign-in. Not an error; the common state before setup.
    case notAuthenticated
    /// A token *was* sent and GitHub rejected it (401): revoked, expired, or from a deleted OAuth
    /// App. The UI must prompt for re-auth — retrying with the same credential never recovers.
    case tokenRevoked
    /// The rate-limit window is spent. `until` is when it lifts, `nil` when GitHub didn't say.
    case rateLimited(until: Date?)
    /// Anything else, carrying GitHub's own wording where it had any.
    case error(String)

    /// True when the payload is complete and current.
    public var isReady: Bool { self == .ready }

    /// True when the remedy is a credential, not a retry — the two states that should surface a
    /// sign-in affordance rather than a spinner.
    public var needsAuthentication: Bool {
        self == .notAuthenticated || self == .tokenRevoked
    }
}

/// One project's GitHub picture at a moment in time.
///
/// `Equatable` on purpose: `AppStore` publishes it only on change, so a poll that finds nothing new
/// (the common case — most minutes nothing happens on a repo) costs zero SwiftUI invalidations.
public struct GitHubProjectSnapshot: Sendable, Equatable {
    public let repoID: GitHubRepoID
    /// `nil` before the first successful repository fetch.
    public let repository: GitHubRepository?
    /// Open PRs, most recently updated first.
    public let openPullRequests: [GitHubPullRequest]
    /// CI verdicts, keyed by PR number. Populated only for the PRs in
    /// ``GitHubService/pullRequestsNeedingDetail(_:limit:)`` — a missing entry means "not fetched",
    /// not "no checks" (which is ``GitHubCheckState/none``).
    public let checksByPRNumber: [Int: GitHubCheckSummary]
    /// Review tallies, keyed by PR number. Same coverage caveat as `checksByPRNumber`.
    public let reviewsByPRNumber: [Int: GitHubReviewSummary]
    /// Recent Actions runs across the repo, newest first.
    public let recentWorkflowRuns: [GitHubWorkflowRun]
    /// When this refresh ran — updated even on a failed pass, so "last checked" is honest.
    public let fetchedAt: Date
    public let availability: GitHubAvailability

    public init(
        repoID: GitHubRepoID,
        repository: GitHubRepository? = nil,
        openPullRequests: [GitHubPullRequest] = [],
        checksByPRNumber: [Int: GitHubCheckSummary] = [:],
        reviewsByPRNumber: [Int: GitHubReviewSummary] = [:],
        recentWorkflowRuns: [GitHubWorkflowRun] = [],
        fetchedAt: Date,
        availability: GitHubAvailability = .ready
    ) {
        self.repoID = repoID
        self.repository = repository
        self.openPullRequests = openPullRequests
        self.checksByPRNumber = checksByPRNumber
        self.reviewsByPRNumber = reviewsByPRNumber
        self.recentWorkflowRuns = recentWorkflowRuns
        self.fetchedAt = fetchedAt
        self.availability = availability
    }

    /// Carry a previous snapshot's payload forward under a new availability + timestamp — how a
    /// refresh that couldn't start (no token, spent window) keeps showing what it last knew instead
    /// of blanking the panel.
    public init(
        repoID: GitHubRepoID, previous: GitHubProjectSnapshot?, fetchedAt: Date,
        availability: GitHubAvailability
    ) {
        self.init(
            repoID: repoID,
            repository: previous?.repository,
            openPullRequests: previous?.openPullRequests ?? [],
            checksByPRNumber: previous?.checksByPRNumber ?? [:],
            reviewsByPRNumber: previous?.reviewsByPRNumber ?? [:],
            recentWorkflowRuns: previous?.recentWorkflowRuns ?? [],
            fetchedAt: fetchedAt,
            availability: availability)
    }

    /// The open PR for a branch, if one is open.
    public func pullRequest(forBranch branch: String) -> GitHubPullRequest? {
        GitHubService.pullRequest(forBranch: branch, in: openPullRequests)
    }

    public func checks(forPR number: Int) -> GitHubCheckSummary? { checksByPRNumber[number] }
    public func reviews(forPR number: Int) -> GitHubReviewSummary? { reviewsByPRNumber[number] }

    /// True before anything has ever been fetched successfully — the state that warrants a
    /// placeholder rather than an empty list ("no open pull requests" is a lie if we never asked).
    public var isEmpty: Bool {
        repository == nil && openPullRequests.isEmpty && recentWorkflowRuns.isEmpty
    }
}
