import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Nucleic's GitHub REST client — the read/write half of first-class GitHub integration, next to
/// ``GitHubOAuth`` (which gets the token) and ``GitHubCredentialStore`` (which holds it).
///
/// Shaped like the rest of NucleicCore's network code: an `actor` (so the ETag/rate-limit/scope
/// state it accumulates needs no lock), an injectable ``Transport`` so every test runs without
/// touching GitHub, and an injectable clock. The default transport wraps `URLSession.dataTask` in a
/// continuation rather than calling `data(for:)` — deliberate, and the same call ``GitHubOAuth``
/// makes: NucleicCore builds for the Linux runner, whose `FoundationNetworking` lacks that async
/// overload on some toolchains.
///
/// Three behaviors are worth knowing before calling it:
///
///   • **The token is required.** Some of these endpoints would work anonymously against a public
///     repo, but a client that silently degrades to 60 requests/hour and a partial view of a repo
///     is worse than one that says "sign in": no token → ``GitHubAPIError/notAuthenticated``, every
///     time, so the caller can put the sign-in affordance up.
///   • **It never sleeps.** A rate limit throws ``GitHubAPIError/rateLimited(resetAt:)`` with the
///     reset time and returns immediately. Retry scheduling belongs to the polling layer, which
///     knows what else is in flight and whether anyone is still looking at the window; a client
///     that blocks an actor for 40 minutes inside a request is a deadlock waiting to be filed as a
///     hang.
///   • **It caches conditionally.** Every GET remembers its `ETag`; a 304 costs no rate-limit quota
///     and returns the previously decoded body. That is what makes polling a PR list every few
///     seconds affordable.
public actor GitHubAPIClient {

    // MARK: - Configuration

    /// A single HTTP round-trip: request in, `(body, response)` out. Same shape as
    /// ``GitHubOAuth/Transport`` so a test double can serve both.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public static let baseURL = URL(string: "https://api.github.com")!

    /// The media type that pins responses to GitHub's current REST shape.
    public static let acceptHeader = "application/vnd.github+json"
    /// GitHub's dated API version. Pinned rather than tracking "latest" so a server-side rollout
    /// can't reshape a response under a shipped build.
    public static let apiVersion = "2022-11-28"
    /// GitHub requires a User-Agent and blocks requests without one.
    public static let userAgent = "Nucleic"

    /// Default page size — GitHub's maximum, so a repo's branches or open PRs almost always arrive
    /// in one request.
    public static let defaultPerPage = 100
    /// How many `rel="next"` hops a paginated call will follow before stopping. At 100/page that's
    /// 1,000 items: past the point where any of these lists is being read rather than searched, and
    /// a hard stop against a pathological repo burning the whole rate-limit window in one call.
    public static let defaultPageCap = 10

    /// Maximum number of URLs the ETag cache tracks. See ``etagCache``.
    public static let etagCacheLimit = 256

    // MARK: - Dependencies

    private let tokenProvider: @Sendable () -> String?
    private let transport: Transport
    private let now: @Sendable () -> Date
    /// Injected wait. The client itself never retries (see the note above); this is here so a
    /// caller-supplied backoff and the client share one clock in tests.
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        tokenProvider: @escaping @Sendable () -> String? = { GitHubCredentialStore.loadToken() },
        transport: @escaping Transport = GitHubAPIClient.liveTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = GitHubAPIClient.liveSleep
    ) {
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    // MARK: - Observed state

    /// The rate-limit headers from the most recent response, or `nil` before the first request.
    public private(set) var rateLimit: GitHubRateLimit?

    /// The scopes GitHub says this token actually carries (`x-oauth-scopes`), or `nil` until a
    /// response has been seen. An empty array is meaningful and different from `nil`: it's what a
    /// fine-grained PAT (which has no OAuth scopes at all) reports.
    public private(set) var grantedScopes: [String]?

    /// Per-URL conditional-request state: the `ETag` GitHub last returned and the body it went
    /// with, so a 304 can be answered from memory.
    ///
    /// Bounded by ``etagCacheLimit`` and cleared **wholesale** when it's exceeded, rather than
    /// evicting least-recently-used. The cost of being wrong is one uncached request per URL, the
    /// working set (the open projects' PR lists and check summaries) is an order of magnitude under
    /// the cap, and an LRU here would be more bookkeeping than the thing it optimizes.
    private var etagCache: [String: (etag: String, body: Data)] = [:]

    /// The cached body count — for tests and diagnostics.
    public var cachedResponseCount: Int { etagCache.count }

    /// Forget every cached ETag. Call after a sign-out/sign-in so a new token never reads a body
    /// fetched under the old one.
    public func clearCaches() {
        etagCache.removeAll()
        grantedScopes = nil
    }

    // MARK: - User

    /// The account the stored token belongs to — the "signed in as" line, and the check that a
    /// token still works.
    public func authenticatedUser() async throws -> GitHubUser {
        try await get(GitHubUser.self, path: "/user")
    }

    // MARK: - Repositories

    public func repository(_ id: GitHubRepoID) async throws -> GitHubRepository {
        try await get(GitHubRepository.self, path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))")
    }

    public func listBranches(
        _ id: GitHubRepoID,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubBranch] {
        try await getPaged(
            GitHubBranch.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/branches",
            perPage: perPage, pageCap: pageCap)
    }

    /// The repos this token can see, for a repo picker.
    ///
    /// `affiliation` defaults to everything the user has any standing in (owned, collaborating on,
    /// or org-member), and `sort` to `updated` so the repos someone is actually working in are on
    /// the first page.
    public func listUserRepositories(
        affiliation: String = "owner,collaborator,organization_member",
        sort: String = "updated",
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubRepository] {
        try await getPaged(
            GitHubRepository.self,
            path: "/user/repos",
            query: [
                URLQueryItem(name: "affiliation", value: affiliation),
                URLQueryItem(name: "sort", value: sort),
            ],
            perPage: perPage, pageCap: pageCap)
    }

    /// Create a repo under the authenticated user. Private by default — a repo Nucleic creates on
    /// someone's behalf shouldn't be public because a default was.
    public func createRepository(
        name: String, isPrivate: Bool = true, description: String? = nil
    ) async throws -> GitHubRepository {
        var body: [String: Any] = ["name": name, "private": isPrivate]
        if let description, !description.isEmpty { body["description"] = description }
        return try await send(GitHubRepository.self, "POST", path: "/user/repos", body: body)
    }

    // MARK: - Pull requests

    public func listPullRequests(
        _ id: GitHubRepoID,
        state: GitHubPullRequestListState = .open,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubPullRequest] {
        try await getPaged(
            GitHubPullRequest.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls",
            query: [URLQueryItem(name: "state", value: state.rawValue)],
            perPage: perPage, pageCap: pageCap)
    }

    /// One PR in full. Unlike the list endpoint this carries `mergeable`/`mergeable_state` and the
    /// diff counts — GitHub computes mergeability lazily, so a `nil` there means "asking started,
    /// ask again", not "can't merge".
    public func pullRequest(_ id: GitHubRepoID, number: Int) async throws -> GitHubPullRequest {
        try await get(
            GitHubPullRequest.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)")
    }

    /// Open a PR — **idempotently**.
    ///
    /// GitHub answers a second create for the same head/base with `422 Validation Failed` and
    /// "A pull request already exists for owner:branch." That is not a failure from Nucleic's point
    /// of view: the caller asked for a PR to exist and one does. So a 422 that says so is followed
    /// by a lookup of the open PR for that exact head/base, which is returned as if this call had
    /// created it. Any other 422 (a base branch that doesn't exist, an empty diff) propagates.
    ///
    /// This is what lets "ship it" be safe to press twice, and what a retry after a flaky network
    /// depends on — the push may have landed and the PR opened before the response was lost.
    public func createPullRequest(
        _ id: GitHubRepoID,
        head: String,
        base: String,
        title: String,
        body: String? = nil,
        draft: Bool = false
    ) async throws -> GitHubPullRequest {
        var payload: [String: Any] = [
            "head": head, "base": base, "title": title, "draft": draft,
        ]
        if let body, !body.isEmpty { payload["body"] = body }
        do {
            return try await send(
                GitHubPullRequest.self, "POST",
                path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls",
                body: payload)
        } catch let error as GitHubAPIError {
            guard case .http(let status, let message) = error,
                  status == 422, Self.indicatesPullRequestExists(message)
            else { throw error }
            guard let existing = try await existingPullRequest(id, head: head, base: base) else {
                throw error
            }
            return existing
        }
    }

    /// Find the open PR for a head/base pair. `head` is qualified as `owner:branch` when the caller
    /// didn't already qualify it — GitHub's filter requires that form, and silently returns
    /// everything when it's a bare branch name.
    private func existingPullRequest(
        _ id: GitHubRepoID, head: String, base: String
    ) async throws -> GitHubPullRequest? {
        let qualified = head.contains(":") ? head : "\(id.owner):\(head)"
        let matches: [GitHubPullRequest] = try await getPaged(
            GitHubPullRequest.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls",
            query: [
                URLQueryItem(name: "state", value: GitHubPullRequestListState.open.rawValue),
                URLQueryItem(name: "head", value: qualified),
                URLQueryItem(name: "base", value: base),
            ],
            perPage: 10, pageCap: 1)
        // Belt and braces: GitHub's `head` filter has been known to ignore a malformed value, so
        // confirm the branch actually matches rather than returning someone else's PR.
        let branch = qualified.split(separator: ":").last.map(String.init) ?? qualified
        return matches.first { $0.head.ref == branch && $0.base.ref == base } ?? matches.first
    }

    /// Edit a PR. Every parameter is optional; `nil` leaves that field alone. `state` is how a PR is
    /// closed (`.closed`) or reopened (`.open`).
    public func updatePullRequest(
        _ id: GitHubRepoID,
        number: Int,
        title: String? = nil,
        body: String? = nil,
        state: GitHubPullRequestState? = nil,
        base: String? = nil
    ) async throws -> GitHubPullRequest {
        var payload: [String: Any] = [:]
        if let title { payload["title"] = title }
        if let body { payload["body"] = body }
        if let state { payload["state"] = state.rawValue }
        if let base { payload["base"] = base }
        return try await send(
            GitHubPullRequest.self, "PATCH",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)",
            body: payload)
    }

    /// Merge a PR.
    ///
    /// GitHub's two refusals — `405` ("Pull Request is not mergeable": conflicts, a failing required
    /// check, an unsatisfied review requirement) and `409` (the head moved since the caller looked)
    /// — both become ``GitHubAPIError/notMergeable(reason:)`` carrying GitHub's own wording. They're
    /// states to show, not errors to retry, and the distinction matters: a caller that retries a 405
    /// is asking a merge-blocked PR to merge again every few seconds.
    public func mergePullRequest(
        _ id: GitHubRepoID,
        number: Int,
        method: GitHubMergeMethod = .squash,
        commitTitle: String? = nil,
        commitMessage: String? = nil
    ) async throws -> GitHubMergeResult {
        var payload: [String: Any] = ["merge_method": method.rawValue]
        if let commitTitle, !commitTitle.isEmpty { payload["commit_title"] = commitTitle }
        if let commitMessage, !commitMessage.isEmpty { payload["commit_message"] = commitMessage }
        do {
            return try await send(
                GitHubMergeResult.self, "PUT",
                path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/merge",
                body: payload)
        } catch let error as GitHubAPIError {
            guard case .http(let status, let message) = error, status == 405 || status == 409
            else { throw error }
            throw GitHubAPIError.notMergeable(reason: message)
        }
    }

    public func listReviews(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubReview] {
        try await getPaged(
            GitHubReview.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/reviews",
            perPage: perPage, pageCap: pageCap)
    }

    // MARK: - Checks

    /// The CI verdict for a ref, from **both** of GitHub's check surfaces.
    ///
    /// There is no single endpoint for this: GitHub Actions and the Checks API report through
    /// `/commits/{ref}/check-runs`, while older integrations and most bots post commit *statuses* to
    /// `/commits/{ref}/status`. A UI that reads only one shows a green tick on a repo whose CI is
    /// failing in the other. Both are fetched and rolled up by
    /// ``GitHubCheckSummary/from(status:checkRuns:)``; both empty is reported as
    /// ``GitHubCheckState/none`` (no CI configured) rather than a perpetual "pending".
    public func checkSummary(_ id: GitHubRepoID, ref: String) async throws -> GitHubCheckSummary {
        let repo = "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))"
        let escapedRef = Self.escapeRef(ref)
        let status = try await get(
            GitHubCombinedStatus.self, path: "\(repo)/commits/\(escapedRef)/status")
        let runs = try await get(
            GitHubCheckRunList.self,
            path: "\(repo)/commits/\(escapedRef)/check-runs",
            query: [URLQueryItem(name: "per_page", value: String(Self.defaultPerPage))])
        return GitHubCheckSummary.from(status: status, checkRuns: runs.checkRuns)
    }

    // MARK: - Actions

    public func listWorkflows(_ id: GitHubRepoID) async throws -> [GitHubWorkflow] {
        let list = try await get(
            GitHubWorkflowList.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/workflows",
            query: [URLQueryItem(name: "per_page", value: String(Self.defaultPerPage))])
        return list.workflows
    }

    /// Recent workflow runs, newest first (GitHub's own order), optionally narrowed to one branch.
    ///
    /// Single page by design: this backs a "recent runs" list, and the runs anyone cares about are
    /// the newest handful. `perPage` is the whole budget.
    public func listWorkflowRuns(
        _ id: GitHubRepoID, branch: String? = nil, perPage: Int = 30
    ) async throws -> [GitHubWorkflowRun] {
        var query = [URLQueryItem(name: "per_page", value: String(max(1, perPage)))]
        if let branch, !branch.isEmpty {
            query.append(URLQueryItem(name: "branch", value: branch))
        }
        let list = try await get(
            GitHubWorkflowRunList.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs",
            query: query)
        return list.workflowRuns
    }

    public func workflowRun(_ id: GitHubRepoID, runID: Int) async throws -> GitHubWorkflowRun {
        try await get(
            GitHubWorkflowRun.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)")
    }

    /// Trigger a `workflow_dispatch` workflow. `workflowID` is either the numeric id or the file
    /// name (`ci.yml`) — GitHub accepts both in the path. Answers 204 with no body on success.
    ///
    /// Requires the `workflow` scope, and the workflow must already declare a `workflow_dispatch`
    /// trigger on the default branch; without it GitHub answers 404, not 422.
    public func dispatchWorkflow(
        _ id: GitHubRepoID, workflowID: String, ref: String, inputs: [String: String] = [:]
    ) async throws {
        var payload: [String: Any] = ["ref": ref]
        if !inputs.isEmpty { payload["inputs"] = inputs }
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))"
                + "/actions/workflows/\(Self.escape(workflowID))/dispatches",
            body: payload)
    }

    /// Re-run every job in a finished run. 201 with no useful body.
    public func rerunWorkflowRun(_ id: GitHubRepoID, runID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/rerun")
    }

    /// Cancel an in-flight run. 202 — cancellation is asynchronous, so poll the run for the result.
    public func cancelWorkflowRun(_ id: GitHubRepoID, runID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/cancel")
    }

    // MARK: - Request plumbing

    private func get<T: Decodable & Sendable>(
        _ type: T.Type, path: String, query: [URLQueryItem] = []
    ) async throws -> T {
        let url = try Self.url(path: path, query: query)
        let (data, _) = try await perform("GET", url: url, body: nil)
        return try Self.decode(type, from: data)
    }

    private func send<T: Decodable & Sendable>(
        _ type: T.Type, _ method: String, path: String, query: [URLQueryItem] = [],
        body: [String: Any]? = nil
    ) async throws -> T {
        let url = try Self.url(path: path, query: query)
        let (data, _) = try await perform(method, url: url, body: try Self.encode(body))
        return try Self.decode(type, from: data)
    }

    /// A mutating call whose success carries no body worth decoding (204/202/201-empty).
    private func sendVoid(
        _ method: String, path: String, body: [String: Any]? = nil
    ) async throws {
        let url = try Self.url(path: path, query: [])
        _ = try await perform(method, url: url, body: try Self.encode(body))
    }

    /// Fetch every page of a list endpoint, following `Link: rel="next"` up to `pageCap`.
    ///
    /// Stopping at the cap is silent by design at this layer — the caller picked the cap, and the
    /// alternative (throwing on a repo with 4,000 branches) turns a long list into no list.
    private func getPaged<T: Decodable & Sendable>(
        _ type: T.Type, path: String, query: [URLQueryItem] = [],
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [T] {
        var url = try Self.url(
            path: path,
            query: query + [URLQueryItem(name: "per_page", value: String(max(1, perPage)))])
        var results: [T] = []
        var pages = 0
        while pages < max(1, pageCap) {
            let (data, response) = try await perform("GET", url: url, body: nil)
            results += try Self.decode([T].self, from: data)
            pages += 1
            guard let next = Self.nextPageURL(from: Self.header("Link", in: response)) else { break }
            url = next
        }
        return results
    }

    /// The one place a request is built, sent, and classified.
    ///
    /// Handles, in order: the token requirement, the conditional-request header, header ingestion
    /// (rate limit + granted scopes, recorded even on a failure — a 403's headers are exactly the
    /// ones worth having), the 304 short-circuit, and error mapping.
    private func perform(
        _ method: String, url: URL, body: Data?
    ) async throws -> (Data, HTTPURLResponse) {
        guard let token = tokenProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else { throw GitHubAPIError.notAuthenticated }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(Self.acceptHeader, forHTTPHeaderField: "Accept")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let cacheKey = url.absoluteString
        let cached = method == "GET" ? etagCache[cacheKey] : nil
        if let cached {
            request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
        }

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            throw GitHubAPIError.transport(String(describing: error))
        }
        ingest(response)

        // 304: GitHub charged no rate-limit quota and sent no body — answer from the cache.
        if response.statusCode == 304, let cached {
            return (cached.body, response)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw mapError(status: response.statusCode, data: data, response: response)
        }
        if method == "GET", let etag = Self.header("ETag", in: response), !etag.isEmpty {
            store(etag: etag, body: data, for: cacheKey)
        }
        return (data, response)
    }

    private func store(etag: String, body: Data, for key: String) {
        // Wholesale reset rather than LRU eviction — see `etagCache`.
        if etagCache.count >= Self.etagCacheLimit, etagCache[key] == nil {
            etagCache.removeAll(keepingCapacity: true)
        }
        etagCache[key] = (etag: etag, body: body)
    }

    /// Record the rate-limit and scope headers every response carries.
    private func ingest(_ response: HTTPURLResponse) {
        let limit = Self.header("x-ratelimit-limit", in: response).flatMap(Int.init)
        let remaining = Self.header("x-ratelimit-remaining", in: response).flatMap(Int.init)
        let reset = Self.header("x-ratelimit-reset", in: response)
            .flatMap(Double.init)
            .map { Date(timeIntervalSince1970: $0) }
        if limit != nil || remaining != nil || reset != nil {
            rateLimit = GitHubRateLimit(
                limit: limit, remaining: remaining, resetAt: reset, observedAt: now())
        }
        if let scopes = Self.header("x-oauth-scopes", in: response) {
            grantedScopes = Self.parseScopes(scopes)
        }
    }

    /// Turn a non-2xx into the typed error a caller can act on.
    private func mapError(status: Int, data: Data, response: HTTPURLResponse) -> GitHubAPIError {
        let message = Self.errorMessage(from: data)
        switch status {
        case 401:
            // The token itself was rejected. Distinct from `.notAuthenticated` so the caller knows
            // the stored credential is dead rather than absent.
            return .unauthorized(message)
        case 403, 429:
            // 403 is overloaded: rate limit, secondary limit, or a missing scope. Retry-After or an
            // exhausted primary limit means the former.
            if let retryAfter = Self.header("retry-after", in: response).flatMap(Double.init) {
                return .rateLimited(resetAt: now().addingTimeInterval(retryAfter))
            }
            let remaining = Self.header("x-ratelimit-remaining", in: response).flatMap(Int.init)
            if remaining == 0 || status == 429 {
                let reset = Self.header("x-ratelimit-reset", in: response)
                    .flatMap(Double.init)
                    .map { Date(timeIntervalSince1970: $0) }
                return .rateLimited(resetAt: reset)
            }
            if let accepted = Self.header("x-accepted-oauth-scopes", in: response) {
                let needed = Self.parseScopes(accepted)
                let granted = Self.parseScopes(Self.header("x-oauth-scopes", in: response) ?? "")
                if !needed.isEmpty, !needed.contains(where: granted.contains) {
                    return .insufficientScopes(needed: needed, granted: granted)
                }
            }
            return .http(status: status, message: message)
        case 404:
            return .notFound(message)
        default:
            return .http(status: status, message: message)
        }
    }

    // MARK: - Pure helpers
    //
    // Everything below is `static` and side-effect free, so the parsing that decides how a response
    // is read is unit-testable without a transport, a token, or an actor hop.

    /// Build an api.github.com URL. `path` is already-escaped (see ``escape(_:)``).
    static func url(path: String, query: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.percentEncodedPath = path.hasPrefix("/") ? path : "/" + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw GitHubAPIError.invalidRepoRemote(path)
        }
        return url
    }

    /// Percent-encode one path segment. Owner/repo/ref names allow characters (`/` in a ref, `.` in
    /// a repo) that would otherwise reshape the path.
    static func escape(_ segment: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    /// Escape a **ref** for a path segment, leaving `/` intact.
    ///
    /// Branch names routinely contain slashes (`nucleic/feature`), and GitHub's ref-addressed
    /// endpoints expect them as real path separators — percent-encoding them to `%2F` gets a 404
    /// from some of these routes. Everything else is escaped as usual.
    static func escapeRef(_ ref: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~/")
        return ref.addingPercentEncoding(withAllowedCharacters: allowed) ?? ref
    }

    static func encode(_ body: [String: Any]?) throws -> Data? {
        guard let body else { return nil }
        do {
            return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            throw GitHubAPIError.decoding(String(describing: error))
        }
    }

    /// The decoder every DTO is read with. `.iso8601` matches GitHub's `2024-01-02T03:04:05Z`
    /// timestamps; the default `.deferredToDate` would read them as seconds-since-2001 and silently
    /// produce dates in the wrong century.
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try makeDecoder().decode(type, from: data)
        } catch {
            throw GitHubAPIError.decoding(String(describing: error))
        }
    }

    /// Case-insensitive header lookup.
    ///
    /// `HTTPURLResponse.value(forHTTPHeaderField:)` exists on both platforms but has differed in
    /// case-folding behavior across corelibs-foundation releases, and HTTP header names are
    /// case-insensitive by definition — so this reads `allHeaderFields` directly and folds the
    /// comparison itself. That also makes it drivable from a test that constructs a response with
    /// whatever casing it likes.
    static func header(_ name: String, in response: HTTPURLResponse) -> String? {
        let wanted = name.lowercased()
        for (key, value) in response.allHeaderFields {
            if String(describing: key).lowercased() == wanted {
                let string = String(describing: value).trimmingCharacters(in: .whitespaces)
                return string.isEmpty ? nil : string
            }
        }
        return nil
    }

    /// GitHub reports scopes as a comma-separated list, sometimes with spaces, sometimes empty
    /// (a fine-grained PAT has no OAuth scopes at all).
    static func parseScopes(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Pull the `rel="next"` URL out of a `Link` header.
    ///
    /// Format: `<https://api.github.com/...?page=2>; rel="next", <...>; rel="last"`. Parsed by hand
    /// rather than with a regex — the grammar is two delimiters deep and the failure mode of a
    /// regex here (matching `rel="next"` inside a *different* link's parameters) is a pagination
    /// loop.
    static func nextPageURL(from linkHeader: String?) -> URL? {
        guard let linkHeader, !linkHeader.isEmpty else { return nil }
        for link in linkHeader.split(separator: ",") {
            let parts = link.split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let target = parts.first,
                  target.hasPrefix("<"), target.hasSuffix(">")
            else { continue }
            let isNext = parts.dropFirst().contains { param in
                let normalized = param.replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "\"", with: "")
                    .replacingOccurrences(of: "'", with: "")
                return normalized == "rel=next"
            }
            guard isNext else { continue }
            return URL(string: String(target.dropFirst().dropLast()))
        }
        return nil
    }

    /// Extract GitHub's own wording from an error body.
    ///
    /// The top-level `message` is usually generic ("Validation Failed"); the actionable part lives
    /// in `errors[].message` (or `errors[].field`/`code` for a machine-readable one). Both are
    /// combined, because the 422 idempotency check in ``createPullRequest(_:head:base:title:body:draft:)``
    /// keys off the detail and a caller showing an error deserves the detail too.
    static func errorMessage(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // A non-JSON body is an HTML error page or a proxy's text; truncate rather than paste a
            // page into an alert.
            return raw.count > 200 ? String(raw.prefix(200)) + "…" : raw
        }
        let message = (obj["message"] as? String) ?? ""
        var details: [String] = []
        for error in (obj["errors"] as? [[String: Any]]) ?? [] {
            if let detail = error["message"] as? String, !detail.isEmpty {
                details.append(detail)
            } else if let field = error["field"] as? String, let code = error["code"] as? String {
                details.append("\(field): \(code)")
            }
        }
        if details.isEmpty { return message }
        return message.isEmpty ? details.joined(separator: " ") : message + ": " + details.joined(separator: " ")
    }

    /// Whether a 422 body is GitHub saying "that PR already exists" rather than a real validation
    /// failure. Matched on wording because GitHub gives the case no distinct code — its `errors[]`
    /// entry carries `"message": "A pull request already exists for owner:branch."` with a
    /// `custom` code shared by half a dozen unrelated validations.
    static func indicatesPullRequestExists(_ message: String) -> Bool {
        message.lowercased().contains("already exists")
    }

    // MARK: - Live defaults

    /// The default `Transport`: a `URLSession` round-trip wrapped in a continuation so it compiles
    /// identically on macOS and on the Linux runner (whose `FoundationNetworking` lacks the async
    /// `data(for:)` overload in some toolchains). Mirrors ``GitHubOAuth/liveTransport``.
    public static let liveTransport: Transport = { request in
        try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(
                        throwing: GitHubAPIError.transport("no HTTP response"))
                    return
                }
                continuation.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }

    public static let liveSleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }
}
