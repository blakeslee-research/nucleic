import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A one-shot session delegate used by raw downloads. GitHub's API responds with a signed storage
/// URL, and following that redirect with the API's Authorization header makes storage reject it.
private final class GitHubNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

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

    /// A round-trip that must not automatically follow redirects. Used for signed storage
    /// downloads so the second request can be rebuilt without GitHub authentication headers.
    public typealias RawTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public static let baseURL = URL(string: "https://api.github.com")!

    /// Resolve the REST/GraphQL origin for a recognized forge identity. This is the single seam a
    /// future forge implementation extends (for example Gitea's `/api/v1` or GHES's `/api/v3`).
    /// Until then, refusing unsupported kinds here guarantees no repo-scoped call can silently hit
    /// api.github.com with an identity parsed from another host.
    public static func apiBaseURL(for id: GitHubRepoID) throws -> URL {
        switch id.kind {
        case .github:
            return baseURL
        case .unknown:
            throw GitHubAPIError.invalidRepoRemote("\(id.host)/\(id.fullName)")
        }
    }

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

    private let tokenProvider: @Sendable () async -> String?
    private let transport: Transport
    private let rawTransport: RawTransport
    private let now: @Sendable () -> Date
    /// Injected wait. The client itself never retries (see the note above); this is here so a
    /// caller-supplied backoff and the client share one clock in tests.
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        tokenProvider: @escaping @Sendable () async -> String? = {
            await GitHubCredentialStore.resolveToken().token
        },
        transport: @escaping Transport = GitHubAPIClient.liveTransport,
        rawTransport: @escaping RawTransport = GitHubAPIClient.liveRawTransport,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = GitHubAPIClient.liveSleep
    ) {
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.rawTransport = rawTransport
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
        rateLimit = nil
    }

    // MARK: - User

    /// The account the stored token belongs to — the "signed in as" line, and the check that a
    /// token still works.
    public func authenticatedUser() async throws -> GitHubUser {
        try await get(GitHubUser.self, path: "/user")
    }

    // MARK: - Repositories

    public func repository(_ id: GitHubRepoID) async throws -> GitHubRepository {
        try await get(
            GitHubRepository.self, path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))",
            repoID: id)
    }

    public func listBranches(
        _ id: GitHubRepoID,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubBranch] {
        try await getPaged(
            GitHubBranch.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/branches",
            perPage: perPage, pageCap: pageCap, repoID: id)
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

    /// Delete a branch ref. Slashes remain path separators, matching GitHub's ref routes.
    public func deleteBranch(_ id: GitHubRepoID, name: String) async throws {
        try await sendVoid(
            "DELETE",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/git/refs/heads/\(Self.escapeRef(name))",
            repoID: id)
    }

    public func createBranch(_ id: GitHubRepoID, name: String, fromSHA: String) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/git/refs",
            body: ["ref": "refs/heads/\(name)", "sha": fromSHA], repoID: id)
    }

    public func listReleases(
        _ id: GitHubRepoID,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubRelease] {
        try await getPaged(
            GitHubRelease.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/releases",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    public func createRelease(
        _ id: GitHubRepoID,
        tagName: String,
        targetCommitish: String?,
        name: String?,
        body: String?,
        draft: Bool,
        prerelease: Bool,
        generateReleaseNotes: Bool
    ) async throws -> GitHubRelease {
        var payload: [String: Any] = [
            "tag_name": tagName,
            "draft": draft,
            "prerelease": prerelease,
            "generate_release_notes": generateReleaseNotes,
        ]
        if let targetCommitish { payload["target_commitish"] = targetCommitish }
        if let name { payload["name"] = name }
        if let body { payload["body"] = body }
        return try await send(
            GitHubRelease.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/releases",
            body: payload, repoID: id)
    }

    public func listTags(
        _ id: GitHubRepoID,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubTag] {
        try await getPaged(
            GitHubTag.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/tags",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    /// Packages are owner-scoped in GitHub's API. Query each package ecosystem and retain only
    /// entries explicitly linked to this repository; an unlinked owner package must never be
    /// guessed into the result.
    public func listPackagesForRepository(_ id: GitHubRepoID) async throws -> [GitHubPackage] {
        let types = ["container", "docker", "npm", "maven", "nuget", "rubygems"]
        var packages: [GitHubPackage] = []
        for type in types {
            let query = [URLQueryItem(name: "package_type", value: type)]
            do {
                packages += try await getPaged(
                    GitHubPackage.self, path: "/orgs/\(Self.escape(id.owner))/packages",
                    query: query, repoID: id)
            } catch let error as GitHubAPIError {
                guard case .notFound = error else {
                    if Self.isToleratedPackageAccessError(error) { continue }
                    throw error
                }
                do {
                    packages += try await getPaged(
                        GitHubPackage.self, path: "/users/\(Self.escape(id.owner))/packages",
                        query: query, repoID: id)
                } catch let fallback as GitHubAPIError {
                    if Self.isToleratedPackageAccessError(fallback) { continue }
                    throw fallback
                }
            }
        }
        return packages.filter {
            $0.repositoryFullName?.caseInsensitiveCompare(id.fullName) == .orderedSame
        }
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
            query: [
                URLQueryItem(name: "state", value: state.rawValue),
                URLQueryItem(name: "sort", value: "updated"),
                URLQueryItem(name: "direction", value: "desc"),
            ],
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    /// One PR in full. Unlike the list endpoint this carries `mergeable`/`mergeable_state` and the
    /// diff counts — GitHub computes mergeability lazily, so a `nil` there means "asking started,
    /// ask again", not "can't merge".
    public func pullRequest(_ id: GitHubRepoID, number: Int) async throws -> GitHubPullRequest {
        try await get(
            GitHubPullRequest.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)",
            repoID: id)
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
                body: payload, repoID: id)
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
            perPage: 10, pageCap: 1, repoID: id)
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
            body: payload, repoID: id)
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
                body: payload, repoID: id)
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
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    public func listPullRequestFiles(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubPullRequestFile] {
        try await getPaged(
            GitHubPullRequestFile.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/files",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    public func listPullRequestCommits(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubPullRequestCommit] {
        try await getPaged(
            GitHubPullRequestCommit.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/commits",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    public func listIssueComments(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubIssueComment] {
        try await getPaged(
            GitHubIssueComment.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/issues/\(number)/comments",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    public func createIssueComment(
        _ id: GitHubRepoID, number: Int, body: String
    ) async throws -> GitHubIssueComment {
        try await send(
            GitHubIssueComment.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/issues/\(number)/comments",
            body: ["body": body], repoID: id)
    }

    public func listReviewComments(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubReviewComment] {
        try await getPaged(
            GitHubReviewComment.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/comments",
            perPage: perPage, pageCap: pageCap, repoID: id)
    }

    /// Review conversations, including resolution state, are only exposed by GraphQL. Pages are
    /// cursor-capped just like REST lists so opening an unusually large PR cannot consume an
    /// unbounded rate-limit budget.
    public func listReviewThreads(
        _ id: GitHubRepoID,
        number: Int,
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubReviewThread] {
        let query = """
            query PullRequestReviewThreads(
              $owner: String!, $name: String!, $number: Int!, $first: Int!, $after: String
            ) {
              repository(owner: $owner, name: $name) {
                pullRequest(number: $number) {
                  reviewThreads(first: $first, after: $after) {
                    nodes {
                      id
                      isResolved
                      isOutdated
                      path
                      line
                      comments(first: 100) { nodes { id databaseId } }
                    }
                    pageInfo { hasNextPage endCursor }
                  }
                }
              }
            }
            """
        let url = try Self.url(path: "/graphql", query: [], repoID: id)
        var threads: [GitHubReviewThread] = []
        var cursor: String?
        var pages = 0
        while pages < max(1, pageCap) {
            var variables: [String: Any] = [
                "owner": id.owner,
                "name": id.name,
                "number": number,
                "first": min(100, max(1, perPage)),
            ]
            if let cursor { variables["after"] = cursor }
            let (data, response) = try await perform(
                "POST", url: url,
                body: try Self.encode(["query": query, "variables": variables]))
            let result = try Self.decode(ReviewThreadsGraphQLResponse.self, from: data)
            if let errors = result.errors, !errors.isEmpty {
                throw GitHubAPIError.http(
                    status: response.statusCode,
                    message: errors.map(\.message).joined(separator: " "))
            }
            guard let connection = result.data?.repository?.pullRequest?.reviewThreads else {
                throw GitHubAPIError.decoding(
                    "GraphQL reviewThreads response did not contain pull request \(number)")
            }
            threads += connection.nodes.compactMap { $0 }
            pages += 1
            guard connection.pageInfo.hasNextPage else { break }
            guard let endCursor = connection.pageInfo.endCursor, !endCursor.isEmpty else {
                throw GitHubAPIError.decoding(
                    "GraphQL reviewThreads page had no end cursor")
            }
            cursor = endCursor
        }
        return threads
    }

    public func createReviewComment(
        _ id: GitHubRepoID,
        number: Int,
        comment: GitHubReviewCommentCreation
    ) async throws -> GitHubReviewComment {
        guard !comment.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !comment.commitID.isEmpty, !comment.path.isEmpty, comment.line > 0
        else {
            throw GitHubAPIError.http(
                status: 422, message: "A review comment requires a body, commit, path, and line.")
        }
        guard (comment.startLine == nil) == (comment.startSide == nil) else {
            throw GitHubAPIError.http(
                status: 422, message: "A multi-line review comment requires start line and side.")
        }
        var payload: [String: Any] = [
            "body": comment.body,
            "commit_id": comment.commitID,
            "path": comment.path,
            "line": comment.line,
            "side": comment.side.rawValue,
        ]
        if let startLine = comment.startLine { payload["start_line"] = startLine }
        if let startSide = comment.startSide { payload["start_side"] = startSide.rawValue }
        return try await send(
            GitHubReviewComment.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/comments",
            body: payload, repoID: id)
    }

    public func createReviewComment(
        _ id: GitHubRepoID,
        number: Int,
        body: String,
        commitID: String,
        path: String,
        line: Int,
        side: GitHubReviewCommentSide,
        startLine: Int? = nil,
        startSide: GitHubReviewCommentSide? = nil
    ) async throws -> GitHubReviewComment {
        try await createReviewComment(
            id, number: number,
            comment: GitHubReviewCommentCreation(
                body: body, commitID: commitID, path: path, line: line, side: side,
                startLine: startLine, startSide: startSide))
    }

    public func replyToReviewComment(
        _ id: GitHubRepoID,
        number: Int,
        commentID: Int64,
        body: String
    ) async throws -> GitHubReviewComment {
        try await send(
            GitHubReviewComment.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)"
                + "/comments/\(commentID)/replies",
            body: ["body": body], repoID: id)
    }

    public func submitReview(
        _ id: GitHubRepoID,
        number: Int,
        event: GitHubReviewEvent,
        body: String?,
        comments: [GitHubReviewCommentInput] = []
    ) async throws -> GitHubReview {
        if event == .comment || event == .requestChanges,
           body?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw GitHubAPIError.http(
                status: 422, message: "A \(event.rawValue) review requires a non-empty body.")
        }
        var payload: [String: Any] = ["event": event.rawValue]
        if let body { payload["body"] = body }
        if !comments.isEmpty {
            payload["comments"] = try comments.map(Self.reviewCommentPayload)
        }
        return try await send(
            GitHubReview.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/reviews",
            body: payload, repoID: id)
    }

    public func listRequestedReviewers(
        _ id: GitHubRepoID, number: Int
    ) async throws -> GitHubRequestedReviewers {
        try await get(
            GitHubRequestedReviewers.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/requested_reviewers",
            repoID: id)
    }

    public func requestReviewers(
        _ id: GitHubRepoID, number: Int, reviewers: [String]
    ) async throws -> GitHubPullRequest {
        try await send(
            GitHubPullRequest.self, "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/pulls/\(number)/requested_reviewers",
            body: ["reviewers": reviewers], repoID: id)
    }

    /// GitHub uses the ordinary review-request endpoint for re-requests too; keeping this semantic
    /// spelling prevents callers from needing to know that transport detail.
    public func rerequestReview(
        _ id: GitHubRepoID, number: Int, reviewer: String
    ) async throws -> GitHubPullRequest {
        try await requestReviewers(id, number: number, reviewers: [reviewer])
    }

    public func setReviewThreadResolved(
        _ id: GitHubRepoID, threadNodeID: String, resolved: Bool
    ) async throws -> GitHubReviewThreadResolution {
        let mutationName = resolved ? "resolveReviewThread" : "unresolveReviewThread"
        let mutation = """
            mutation SetReviewThreadResolved($threadId: ID!) {
              \(mutationName)(input: {threadId: $threadId}) {
                thread { id isResolved }
              }
            }
            """
        let url = try Self.url(path: "/graphql", query: [], repoID: id)
        let (data, response) = try await perform(
            "POST", url: url,
            body: try Self.encode([
                "query": mutation,
                "variables": ["threadId": threadNodeID],
            ]))
        let result = try Self.decode(ReviewThreadMutationGraphQLResponse.self, from: data)
        if let errors = result.errors, !errors.isEmpty {
            throw GitHubAPIError.http(
                status: response.statusCode,
                message: errors.map(\.message).joined(separator: " "))
        }
        let mutationResult = resolved
            ? result.data?.resolveReviewThread : result.data?.unresolveReviewThread
        guard let thread = mutationResult?.thread else {
            throw GitHubAPIError.decoding(
                "GraphQL \(mutationName) response did not contain a thread")
        }
        invalidateConditionalReads(for: id)
        return thread
    }

    public func resolveReviewThread(
        _ id: GitHubRepoID, threadNodeID: String
    ) async throws -> GitHubReviewThreadResolution {
        try await setReviewThreadResolved(id, threadNodeID: threadNodeID, resolved: true)
    }

    public func unresolveReviewThread(
        _ id: GitHubRepoID, threadNodeID: String
    ) async throws -> GitHubReviewThreadResolution {
        try await setReviewThreadResolved(id, threadNodeID: threadNodeID, resolved: false)
    }

    /// REST cannot change a PR's draft state, so this uses the corresponding GraphQL mutation and
    /// the PR's global `node_id`.
    public func setPullRequestDraft(
        _ id: GitHubRepoID, nodeID: String, draft: Bool
    ) async throws {
        let mutationName = draft ? "convertPullRequestToDraft" : "markPullRequestReadyForReview"
        let mutation = """
            mutation SetPullRequestDraft($pullRequestId: ID!) {
              \(mutationName)(input: {pullRequestId: $pullRequestId}) {
                pullRequest { id isDraft }
              }
            }
            """
        let url = try Self.url(path: "/graphql", query: [], repoID: id)
        let (data, response) = try await perform(
            "POST", url: url,
            body: try Self.encode([
                "query": mutation,
                "variables": ["pullRequestId": nodeID],
            ]))
        let result = try Self.decode(GraphQLResponse.self, from: data)
        if let errors = result.errors, !errors.isEmpty {
            throw GitHubAPIError.http(
                status: response.statusCode,
                message: errors.map(\.message).joined(separator: " "))
        }
        invalidateConditionalReads(for: id)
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
            GitHubCombinedStatus.self, path: "\(repo)/commits/\(escapedRef)/status", repoID: id)
        let runs = try await get(
            GitHubCheckRunList.self,
            path: "\(repo)/commits/\(escapedRef)/check-runs",
            query: [URLQueryItem(name: "per_page", value: String(Self.defaultPerPage))],
            repoID: id)
        return GitHubCheckSummary.from(status: status, checkRuns: runs.checkRuns)
    }

    public func rerunCheckRun(_ id: GitHubRepoID, checkRunID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/check-runs/\(checkRunID)/rerequest",
            repoID: id)
    }

    public func rerequestCheckRun(_ id: GitHubRepoID, checkRunID: Int) async throws {
        try await rerunCheckRun(id, checkRunID: checkRunID)
    }

    // MARK: - Actions

    public func listWorkflows(_ id: GitHubRepoID) async throws -> [GitHubWorkflow] {
        let list = try await get(
            GitHubWorkflowList.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/workflows",
            query: [URLQueryItem(name: "per_page", value: String(Self.defaultPerPage))],
            repoID: id)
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
            query: query, repoID: id)
        return list.workflowRuns
    }

    public func workflowRun(_ id: GitHubRepoID, runID: Int) async throws -> GitHubWorkflowRun {
        try await get(
            GitHubWorkflowRun.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)",
            repoID: id)
    }

    public func listWorkflowRunJobs(
        _ id: GitHubRepoID, runID: Int, perPage: Int = 100,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubWorkflowJob] {
        try await getWrappedPaged(
            GitHubWorkflowJobList.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/jobs",
            perPage: perPage, pageCap: pageCap, repoID: id, elements: { $0.jobs })
    }

    /// Download a job log from GitHub's signed storage URL and keep the tail, where failures and
    /// summaries normally live.
    public func jobLogs(
        _ id: GitHubRepoID, jobID: Int, maxBytes: Int = 2_000_000
    ) async throws -> String {
        let data = try await rawDownload(
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/jobs/\(jobID)/logs",
            rangeSuffixBytes: maxBytes, repoID: id)
        var tail = Data(data.suffix(max(0, maxBytes)))
        while let first = tail.first, first & 0b1100_0000 == 0b1000_0000 {
            tail.removeFirst()
        }
        return String(decoding: tail, as: UTF8.self)
    }

    public func rerunFailedJobs(_ id: GitHubRepoID, runID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/rerun-failed-jobs",
            repoID: id)
    }

    public func listRunArtifacts(
        _ id: GitHubRepoID, runID: Int, perPage: Int = 100,
        pageCap: Int = GitHubAPIClient.defaultPageCap
    ) async throws -> [GitHubArtifact] {
        try await getWrappedPaged(
            GitHubArtifactList.self,
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/artifacts",
            perPage: perPage, pageCap: pageCap, repoID: id, elements: { $0.artifacts })
    }

    public func downloadArtifact(_ id: GitHubRepoID, artifactID: Int) async throws -> Data {
        try await rawDownload(
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/artifacts/\(artifactID)/zip",
            repoID: id)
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
            body: payload, repoID: id)
    }

    /// Re-run every job in a finished run. 201 with no useful body.
    public func rerunWorkflowRun(_ id: GitHubRepoID, runID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/rerun",
            repoID: id)
    }

    /// Cancel an in-flight run. 202 — cancellation is asynchronous, so poll the run for the result.
    public func cancelWorkflowRun(_ id: GitHubRepoID, runID: Int) async throws {
        try await sendVoid(
            "POST",
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))/actions/runs/\(runID)/cancel",
            repoID: id)
    }

    // MARK: - Request plumbing

    private struct GraphQLResponse: Decodable, Sendable {
        let errors: [GraphQLError]?
    }

    private struct ReviewThreadsGraphQLResponse: Decodable, Sendable {
        let data: Payload?
        let errors: [GraphQLError]?

        struct Payload: Decodable, Sendable {
            let repository: Repository?
        }

        struct Repository: Decodable, Sendable {
            let pullRequest: PullRequest?
        }

        struct PullRequest: Decodable, Sendable {
            let reviewThreads: Connection
        }

        struct Connection: Decodable, Sendable {
            let nodes: [GitHubReviewThread?]
            let pageInfo: PageInfo
        }

        struct PageInfo: Decodable, Sendable {
            let hasNextPage: Bool
            let endCursor: String?
        }
    }

    private struct ReviewThreadMutationGraphQLResponse: Decodable, Sendable {
        let data: Payload?
        let errors: [GraphQLError]?

        struct Payload: Decodable, Sendable {
            let resolveReviewThread: Result?
            let unresolveReviewThread: Result?
        }

        struct Result: Decodable, Sendable {
            let thread: GitHubReviewThreadResolution?
        }
    }

    private struct GraphQLError: Decodable, Sendable {
        let message: String
    }

    private static func reviewCommentPayload(
        _ comment: GitHubReviewCommentInput
    ) throws -> [String: Any] {
        guard !comment.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !comment.path.isEmpty
        else {
            throw GitHubAPIError.http(
                status: 422, message: "Each review comment requires a body and path.")
        }
        let usesPosition = comment.position.map { $0 > 0 } == true
        let usesLine = comment.line.map { $0 > 0 } == true && comment.side != nil
        guard usesPosition != usesLine else {
            throw GitHubAPIError.http(
                status: 422, message: "Each review comment requires either position or line and side.")
        }
        guard (comment.startLine == nil) == (comment.startSide == nil) else {
            throw GitHubAPIError.http(
                status: 422, message: "A multi-line review comment requires start line and side.")
        }
        var payload: [String: Any] = ["body": comment.body, "path": comment.path]
        if let position = comment.position { payload["position"] = position }
        if let line = comment.line { payload["line"] = line }
        if let side = comment.side { payload["side"] = side.rawValue }
        if let startLine = comment.startLine { payload["start_line"] = startLine }
        if let startSide = comment.startSide { payload["start_side"] = startSide.rawValue }
        return payload
    }

    private func get<T: Decodable & Sendable>(
        _ type: T.Type, path: String, query: [URLQueryItem] = [],
        repoID: GitHubRepoID? = nil
    ) async throws -> T {
        let url = try Self.url(path: path, query: query, repoID: repoID)
        let (data, _) = try await perform("GET", url: url, body: nil)
        return try Self.decode(type, from: data)
    }

    private func send<T: Decodable & Sendable>(
        _ type: T.Type, _ method: String, path: String, query: [URLQueryItem] = [],
        body: [String: Any]? = nil, repoID: GitHubRepoID? = nil
    ) async throws -> T {
        let url = try Self.url(path: path, query: query, repoID: repoID)
        let (data, _) = try await perform(method, url: url, body: try Self.encode(body))
        return try Self.decode(type, from: data)
    }

    /// A mutating call whose success carries no body worth decoding (204/202/201-empty).
    private func sendVoid(
        _ method: String, path: String, body: [String: Any]? = nil,
        repoID: GitHubRepoID? = nil
    ) async throws {
        let url = try Self.url(path: path, query: [], repoID: repoID)
        _ = try await perform(method, url: url, body: try Self.encode(body))
    }

    /// Download through GitHub's redirect without ever forwarding API authentication to storage.
    /// `rawTransport` deliberately stops redirects, making both hops observable in tests and
    /// allowing each redirected request to be rebuilt from an empty `URLRequest`.
    private func rawDownload(
        path: String, rangeSuffixBytes: Int? = nil, repoID: GitHubRepoID? = nil
    ) async throws -> Data {
        let apiURL = try Self.url(path: path, query: [], repoID: repoID)
        guard let token = (await tokenProvider())?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else { throw GitHubAPIError.notAuthenticated }

        var request = URLRequest(url: apiURL)
        request.httpMethod = "GET"
        request.setValue(Self.acceptHeader, forHTTPHeaderField: "Accept")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

        for hop in 0...5 {
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await rawTransport(request)
            } catch {
                throw GitHubAPIError.transport(String(describing: error))
            }
            if hop == 0 { ingest(response) }
            if (200..<300).contains(response.statusCode) { return data }
            if (300..<400).contains(response.statusCode),
               let location = Self.header("Location", in: response),
               let redirected = URL(string: location, relativeTo: response.url ?? request.url)?.absoluteURL {
                // Intentionally plain: the signed URL is its own credential, and storage rejects
                // GitHub's Authorization header. This also drops API-specific Accept/version data.
                request = URLRequest(url: redirected)
                request.httpMethod = "GET"
                if let rangeSuffixBytes, rangeSuffixBytes > 0 {
                    request.setValue("bytes=-\(rangeSuffixBytes)", forHTTPHeaderField: "Range")
                }
                continue
            }
            throw mapError(status: response.statusCode, data: data, response: response)
        }
        throw GitHubAPIError.transport("too many redirects while downloading from GitHub")
    }

    /// Fetch every page of a list endpoint, following `Link: rel="next"` up to `pageCap`.
    ///
    /// Stopping at the cap is silent by design at this layer — the caller picked the cap, and the
    /// alternative (throwing on a repo with 4,000 branches) turns a long list into no list.
    private func getPaged<T: Decodable & Sendable>(
        _ type: T.Type, path: String, query: [URLQueryItem] = [],
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap,
        repoID: GitHubRepoID? = nil
    ) async throws -> [T] {
        var url = try Self.url(
            path: path,
            query: query + [URLQueryItem(name: "per_page", value: String(max(1, perPage)))],
            repoID: repoID)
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

    /// Fetch every page of an endpoint whose items live inside a top-level response object.
    private func getWrappedPaged<Page: Decodable & Sendable, Element: Sendable>(
        _ type: Page.Type, path: String, query: [URLQueryItem] = [],
        perPage: Int = GitHubAPIClient.defaultPerPage,
        pageCap: Int = GitHubAPIClient.defaultPageCap,
        repoID: GitHubRepoID? = nil,
        elements: (Page) -> [Element]
    ) async throws -> [Element] {
        var url = try Self.url(
            path: path,
            query: query + [URLQueryItem(
                name: "per_page", value: String(min(100, max(1, perPage))))],
            repoID: repoID)
        var results: [Element] = []
        var pages = 0
        while pages < max(1, pageCap) {
            let (data, response) = try await perform("GET", url: url, body: nil)
            results += elements(try Self.decode(type, from: data))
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
        guard let token = (await tokenProvider())?.trimmingCharacters(in: .whitespacesAndNewlines),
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
        } else if method != "GET" {
            // A successful write makes every cached read for that repository suspect. GitHub's
            // ETag invalidation can trail its write response, so immediately conditioning the
            // detail refresh on the old tag can produce a 304 and preserve the pre-action page.
            // Drop only this repo's entries; unrelated projects keep their polling benefit.
            invalidateConditionalReads(relatedTo: url)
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

    /// Invalidate cached REST reads for the repo addressed by a successful REST mutation URL.
    private func invalidateConditionalReads(relatedTo url: URL) {
        guard let identity = Self.repoCacheIdentity(url) else { return }
        etagCache = etagCache.filter { key, _ in
            guard let cachedURL = URL(string: key) else { return false }
            return Self.repoCacheIdentity(cachedURL) != identity
        }
    }

    /// GraphQL mutations do not carry `/repos/{owner}/{name}` in their URL, so their callers use
    /// the repo identity they already have to invalidate the same conditional reads explicitly.
    private func invalidateConditionalReads(for id: GitHubRepoID) {
        guard let url = try? Self.url(
            path: "/repos/\(Self.escape(id.owner))/\(Self.escape(id.name))",
            query: [], repoID: id)
        else { return }
        invalidateConditionalReads(relatedTo: url)
    }

    /// Origin + the two path components after `repos`. Locating the marker rather than assuming
    /// it is the first component keeps GitHub Enterprise-style API base paths correct.
    private static func repoCacheIdentity(_ url: URL) -> String? {
        let components = url.path.split(separator: "/", omittingEmptySubsequences: true)
        guard let repos = components.lastIndex(of: "repos"),
              components.indices.contains(repos + 1),
              components.indices.contains(repos + 2)
        else { return nil }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(url.scheme ?? "")://\(url.host ?? "")\(port)/"
            + "\(components[repos + 1])/\(components[repos + 2])"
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

    /// Build an API URL. Repo-scoped requests derive their base from the parsed forge kind; account
    /// requests have no repo identity and continue to use public GitHub's base URL.
    /// `path` is already-escaped (see ``escape(_:)``).
    static func url(
        path: String, query: [URLQueryItem], repoID: GitHubRepoID? = nil
    ) throws -> URL {
        let resolvedBaseURL = try repoID.map(Self.apiBaseURL(for:)) ?? baseURL
        var components = URLComponents()
        components.scheme = resolvedBaseURL.scheme
        components.host = resolvedBaseURL.host
        components.port = resolvedBaseURL.port
        let basePath = resolvedBaseURL.path == "/" ? "" : resolvedBaseURL.path
        components.percentEncodedPath = path.hasPrefix("/") ? path : "/" + path
        components.percentEncodedPath = basePath + components.percentEncodedPath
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

    /// Package endpoints commonly hide an unavailable owner/type combination behind 403 or 404.
    /// A real rate-limit response remains fatal rather than looking like an empty package list.
    static func isToleratedPackageAccessError(_ error: GitHubAPIError) -> Bool {
        switch error {
        case .notFound, .insufficientScopes:
            return true
        case .http(let status, _):
            return status == 403 || status == 404
        default:
            return false
        }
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

    /// The raw transport stops at redirects. The caller then creates a fresh request for the
    /// signed storage URL, which is the only reliable way to guarantee Authorization is absent.
    public static let liveRawTransport: RawTransport = { request in
        try await withCheckedThrowingContinuation { continuation in
            let delegate = GitHubNoRedirectDelegate()
            let session = URLSession(
                configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            let task = session.dataTask(with: request) { data, response, error in
                defer { session.finishTasksAndInvalidate() }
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
