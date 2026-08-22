import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

@Suite("GitHub REST client")
struct GitHubAPITests {

    // MARK: - Test doubles

    /// One canned HTTP reply.
    private struct Canned: Sendable {
        var status: Int = 200
        var body: String = "{}"
        var headers: [String: String] = [:]
    }

    /// A scripted `Transport`: serves the next canned reply per call and records the request that
    /// asked for it, so header construction, pagination and conditional requests are all assertable
    /// without touching GitHub. Modeled on `GitHubOAuthTests.FakeTransport`.
    private final class FakeTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var responses: [Canned]
        private var recorded: [URLRequest] = []

        init(_ responses: [Canned]) { self.responses = responses }
        convenience init(_ single: Canned) { self.init([single]) }

        var requests: [URLRequest] { lock.withLock { recorded } }
        var requestCount: Int { lock.withLock { recorded.count } }
        func request(_ index: Int) -> URLRequest { lock.withLock { recorded[index] } }
        func url(_ index: Int) -> String { request(index).url?.absoluteString ?? "" }
        func body(_ index: Int) -> [String: Any] {
            let data = request(index).httpBody ?? Data()
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }

        var transport: GitHubAPIClient.Transport {
            { [self] request in
                let canned: Canned = lock.withLock {
                    recorded.append(request)
                    return responses.isEmpty ? Canned() : responses.removeFirst()
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: canned.status, httpVersion: "HTTP/1.1",
                    headerFields: canned.headers)!
                return (Data(canned.body.utf8), response)
            }
        }
    }

    private static func client(
        _ fake: FakeTransport,
        token: String? = "gho_test",
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    ) -> GitHubAPIClient {
        GitHubAPIClient(
            tokenProvider: { token }, transport: fake.transport, now: now, sleep: { _ in })
    }

    // MARK: - Fixtures

    private static func pullJSON(
        number: Int = 7, head: String = "nucleic/feature", base: String = "main",
        state: String = "open"
    ) -> String {
        """
        {"number":\(number),"id":\(number * 100),"title":"Ship it","body":"why",\
        "state":"\(state)","draft":false,"merged":false,"mergeable":true,\
        "mergeable_state":"clean","html_url":"https://github.com/o/r/pull/\(number)",\
        "additions":12,"deletions":3,"changed_files":2,\
        "created_at":"2026-08-01T10:00:00Z","updated_at":"2026-08-02T11:30:00Z",\
        "user":{"login":"abkslm","id":1,"avatar_url":"https://avatars/x"},\
        "head":{"ref":"\(head)","sha":"headsha","label":"o:\(head)"},\
        "base":{"ref":"\(base)","sha":"basesha","label":"o:\(base)"}}
        """
    }

    private static let repo = GitHubRepoID(owner: "o", name: "r")

    // MARK: - Request construction

    @Test func everyRequestCarriesAuthAcceptAndVersionHeaders() async throws {
        let fake = FakeTransport(Canned(body: #"{"login":"abkslm","id":1,"name":"A"}"#))
        let user = try await Self.client(fake).authenticatedUser()
        #expect(user.login == "abkslm")

        let request = fake.request(0)
        #expect(request.url?.absoluteString == "https://api.github.com/user")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer gho_test")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
        // GitHub blocks requests without a User-Agent outright.
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Nucleic")
    }

    @Test func missingTokenFailsBeforeAnyRequestGoesOut() async throws {
        for token in [nil, "", "   "] as [String?] {
            let fake = FakeTransport(Canned())
            let client = Self.client(fake, token: token)
            await #expect(throws: GitHubAPIError.notAuthenticated) {
                _ = try await client.authenticatedUser()
            }
            // The point of the typed error is that the caller offers sign-in instead of GitHub
            // handing back an anonymous 60/hour view — so nothing may hit the network first.
            #expect(fake.requestCount == 0)
        }
    }

    @Test func mutatingCallsSendJSONBodies() async throws {
        let fake = FakeTransport(Canned(status: 201, body: Self.pullJSON()))
        let pr = try await Self.client(fake).createPullRequest(
            Self.repo, head: "nucleic/feature", base: "main", title: "Ship it", body: "why",
            draft: true)
        #expect(pr.number == 7)

        #expect(fake.url(0) == "https://api.github.com/repos/o/r/pulls")
        #expect(fake.request(0).httpMethod == "POST")
        #expect(fake.request(0).value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = fake.body(0)
        #expect(body["head"] as? String == "nucleic/feature")
        #expect(body["base"] as? String == "main")
        #expect(body["title"] as? String == "Ship it")
        #expect(body["body"] as? String == "why")
        #expect(body["draft"] as? Bool == true)
    }

    /// Branch names with slashes are the norm here (`nucleic/…`); the ref-addressed check endpoints
    /// need them as real path separators, not `%2F`.
    @Test func refsKeepTheirSlashesInThePath() async throws {
        let fake = FakeTransport([
            Canned(body: #"{"state":"success","statuses":[],"total_count":0}"#),
            Canned(body: #"{"total_count":0,"check_runs":[]}"#),
        ])
        _ = try await Self.client(fake).checkSummary(Self.repo, ref: "nucleic/feature")
        #expect(fake.url(0) == "https://api.github.com/repos/o/r/commits/nucleic/feature/status")
    }

    // MARK: - Repo identity

    @Test func repoIDParsesEveryRemoteForm() throws {
        let expected = GitHubRepoID(owner: "abkslm", name: "nucleic")
        for remote in [
            "https://github.com/abkslm/nucleic",
            "https://github.com/abkslm/nucleic.git",
            "https://github.com/abkslm/nucleic/",
            "https://user@github.com/abkslm/nucleic.git",
            "http://github.com/abkslm/nucleic",
            "git@github.com:abkslm/nucleic.git",
            "git@github.com:abkslm/nucleic",
            "ssh://git@github.com/abkslm/nucleic",
            "ssh://git@github.com/abkslm/nucleic.git",
            "  https://www.github.com/abkslm/nucleic  ",
        ] {
            #expect(GitHubRepoID.from(remoteURL: remote) == expected, "\(remote)")
        }
        #expect(expected.fullName == "abkslm/nucleic")
    }

    /// Case survives the round trip: these strings go back out in API paths and UI labels, unlike
    /// `TransferGitProbe.normalizeRemote`, which lowercases for comparison.
    @Test func repoIDPreservesOwnerAndRepoCase() throws {
        let id = try #require(GitHubRepoID.from(remoteURL: "git@github.com:AbkSLM/Nucleic.git"))
        #expect(id.owner == "AbkSLM")
        #expect(id.name == "Nucleic")
        #expect(id.htmlURL?.absoluteString == "https://github.com/AbkSLM/Nucleic")
    }

    @Test func repoIDRecognizesNonGitHubRemotesWithoutEnablingGitHubAPI() throws {
        for (remote, host) in [
            ("https://gitlab.com/abkslm/nucleic.git", "gitlab.com"),
            ("git@bitbucket.org:abkslm/nucleic.git", "bitbucket.org"),
            ("https://github.example.com/abkslm/nucleic", "github.example.com"),
        ] {
            let id = try #require(GitHubRepoID.from(remoteURL: remote))
            #expect(id.host == host)
            #expect(id.owner == "abkslm")
            #expect(id.name == "nucleic")
            #expect(id.kind == .unknown(host: host))
            #expect(throws: GitHubAPIError.invalidRepoRemote("\(host)/abkslm/nucleic")) {
                _ = try GitHubAPIClient.apiBaseURL(for: id)
            }
        }

        for remote in [
            "https://github.com/abkslm",
            "https://github.com/abkslm/nucleic/tree/main",
            "https://github.com//nucleic",
            "",
            "   ",
        ] {
            #expect(GitHubRepoID.from(remoteURL: remote) == nil, "\(remote)")
        }
    }

    // MARK: - Pagination

    @Test func paginationFollowsLinkHeadersAndConcatenates() async throws {
        let page = { (name: String) in #"[{"name":"\#(name)"}]"# }
        let fake = FakeTransport([
            Canned(
                body: page("one"),
                headers: [
                    "Link": "<https://api.github.com/repos/o/r/branches?per_page=100&page=2>; rel=\"next\", "
                        + "<https://api.github.com/repos/o/r/branches?per_page=100&page=3>; rel=\"last\""
                ]),
            Canned(
                body: page("two"),
                headers: [
                    "Link": "<https://api.github.com/repos/o/r/branches?per_page=100&page=3>; rel=\"next\""
                ]),
            Canned(body: page("three")),
        ])
        let branches = try await Self.client(fake).listBranches(Self.repo)
        #expect(branches.map(\.name) == ["one", "two", "three"])
        #expect(fake.requestCount == 3)
        #expect(fake.url(0) == "https://api.github.com/repos/o/r/branches?per_page=100")
        #expect(fake.url(1).hasSuffix("page=2"))
        #expect(fake.url(2).hasSuffix("page=3"))
    }

    /// The cap is what keeps one call off the whole rate-limit window on a pathological repo.
    @Test func paginationStopsAtThePageCap() async throws {
        let next = ["Link": "<https://api.github.com/repos/o/r/branches?page=9>; rel=\"next\""]
        let fake = FakeTransport(
            Array(repeating: Canned(body: #"[{"name":"b"}]"#, headers: next), count: 10))
        let branches = try await Self.client(fake).listBranches(Self.repo, perPage: 1, pageCap: 3)
        #expect(branches.count == 3)
        #expect(fake.requestCount == 3)
    }

    @Test func linkHeaderParsingIsPure() {
        #expect(GitHubAPIClient.nextPageURL(from: nil) == nil)
        #expect(GitHubAPIClient.nextPageURL(from: "") == nil)
        #expect(
            GitHubAPIClient.nextPageURL(from: "<https://api.github.com/x?page=2>; rel=\"last\"") == nil)
        #expect(
            GitHubAPIClient.nextPageURL(from: "<https://api.github.com/x?page=2>; rel=\"next\"")?
                .absoluteString == "https://api.github.com/x?page=2")
        // Unquoted `rel` and extra parameters are both legal per RFC 8288.
        #expect(
            GitHubAPIClient.nextPageURL(
                from: "<https://api.github.com/x?page=4>; type=text/html; rel=next")?
                .absoluteString == "https://api.github.com/x?page=4")
        // `rel="next"` appearing after a `prev` link must not match the wrong target.
        let mixed = "<https://api.github.com/x?page=1>; rel=\"prev\", "
            + "<https://api.github.com/x?page=3>; rel=\"next\""
        #expect(
            GitHubAPIClient.nextPageURL(from: mixed)?.absoluteString
                == "https://api.github.com/x?page=3")
    }

    // MARK: - Conditional requests

    @Test func etagIsRememberedAndA304ServesTheCachedValue() async throws {
        let fake = FakeTransport([
            Canned(body: Self.pullJSON(number: 7), headers: ["ETag": "W/\"abc123\""]),
            Canned(status: 304, body: ""),
        ])
        let client = Self.client(fake)

        let first = try await client.pullRequest(Self.repo, number: 7)
        #expect(first.number == 7)
        #expect(await client.cachedResponseCount == 1)
        // Nothing to condition on yet, so the first request must not send If-None-Match.
        #expect(fake.request(0).value(forHTTPHeaderField: "If-None-Match") == nil)

        let second = try await client.pullRequest(Self.repo, number: 7)
        #expect(fake.request(1).value(forHTTPHeaderField: "If-None-Match") == "W/\"abc123\"")
        // A 304 has no body — this value can only have come from the cache.
        #expect(second == first)
        #expect(second.title == "Ship it")
    }

    @Test func successfulRepoWriteDropsConditionalReadsBeforeImmediateRefresh() async throws {
        let comment = #"{"id":91,"body":"ship it","created_at":"2026-08-21T08:00:00Z"}"#
        let fake = FakeTransport([
            Canned(body: "[]", headers: ["ETag": "\"comments-before-write\""]),
            Canned(status: 201, body: comment),
            Canned(body: "[\(comment)]", headers: ["ETag": "\"comments-after-write\""]),
        ])
        let client = Self.client(fake)

        #expect(try await client.listIssueComments(Self.repo, number: 7).isEmpty)
        #expect(await client.cachedResponseCount == 1)
        _ = try await client.createIssueComment(Self.repo, number: 7, body: "ship it")
        #expect(await client.cachedResponseCount == 0)

        let refreshed = try await client.listIssueComments(Self.repo, number: 7)
        #expect(refreshed.map(\.id) == [91])
        #expect(fake.request(2).value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    @Test func clearCachesDropsConditionalStateAndScopes() async throws {
        let fake = FakeTransport([
            Canned(
                body: Self.pullJSON(), headers: ["ETag": "\"e\"", "x-oauth-scopes": "repo, workflow"]),
            Canned(body: Self.pullJSON(), headers: ["ETag": "\"e\""]),
        ])
        let client = Self.client(fake)
        _ = try await client.pullRequest(Self.repo, number: 7)
        #expect(await client.grantedScopes == ["repo", "workflow"])

        await client.clearCaches()
        #expect(await client.cachedResponseCount == 0)
        #expect(await client.grantedScopes == nil)

        _ = try await client.pullRequest(Self.repo, number: 7)
        // A signed-out/signed-in client must not condition a new token's request on the old
        // token's ETag.
        #expect(fake.request(1).value(forHTTPHeaderField: "If-None-Match") == nil)
    }

    // MARK: - Rate limit and scopes

    @Test func rateLimitAndScopeHeadersAreCaptured() async throws {
        let fake = FakeTransport(
            Canned(
                body: #"{"login":"abkslm"}"#,
                headers: [
                    "x-ratelimit-limit": "5000",
                    "x-ratelimit-remaining": "4987",
                    "x-ratelimit-reset": "1700003600",
                    "x-oauth-scopes": "repo, workflow, read:org, read:packages",
                ]))
        let client = Self.client(fake)
        _ = try await client.authenticatedUser()

        let limit = try #require(await client.rateLimit)
        #expect(limit.limit == 5000)
        #expect(limit.remaining == 4987)
        #expect(limit.resetAt == Date(timeIntervalSince1970: 1_700_003_600))
        #expect(limit.observedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(limit.isExhausted(at: Date(timeIntervalSince1970: 1_700_000_000)) == false)
        #expect(await client.grantedScopes == ["repo", "workflow", "read:org", "read:packages"])
    }

    /// The three ways GitHub says "slow down", all of which must arrive as `.rateLimited` — never
    /// as a sleep inside the client, which is the polling layer's decision to make.
    @Test func rateLimitResponsesMapToRateLimited() async throws {
        // 403 with the primary limit spent.
        let exhausted = FakeTransport(
            Canned(
                status: 403,
                body: #"{"message":"API rate limit exceeded for user ID 1."}"#,
                headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1700003600"]))
        await #expect(throws: GitHubAPIError.rateLimited(
            resetAt: Date(timeIntervalSince1970: 1_700_003_600))) {
            _ = try await Self.client(exhausted).authenticatedUser()
        }

        // 403 secondary limit, which answers with Retry-After seconds instead.
        let secondary = FakeTransport(
            Canned(
                status: 403,
                body: #"{"message":"You have exceeded a secondary rate limit."}"#,
                headers: ["Retry-After": "60", "x-ratelimit-remaining": "42"]))
        await #expect(throws: GitHubAPIError.rateLimited(
            resetAt: Date(timeIntervalSince1970: 1_700_000_060))) {
            _ = try await Self.client(secondary).authenticatedUser()
        }

        // 429.
        let tooMany = FakeTransport(
            Canned(status: 429, body: #"{"message":"Too many requests"}"#,
                   headers: ["x-ratelimit-reset": "1700003600"]))
        await #expect(throws: GitHubAPIError.rateLimited(
            resetAt: Date(timeIntervalSince1970: 1_700_003_600))) {
            _ = try await Self.client(tooMany).authenticatedUser()
        }
    }

    /// A 403 that isn't a rate limit but a missing scope — the actionable difference being "sign in
    /// again for more access" rather than "come back in 40 minutes".
    @Test func missingScopeMapsToInsufficientScopes() async throws {
        let fake = FakeTransport(
            Canned(
                status: 403,
                body: #"{"message":"Resource not accessible by personal access token"}"#,
                headers: [
                    "x-accepted-oauth-scopes": "workflow",
                    "x-oauth-scopes": "repo, read:org",
                    "x-ratelimit-remaining": "4900",
                ]))
        await #expect(throws: GitHubAPIError.insufficientScopes(
            needed: ["workflow"], granted: ["repo", "read:org"])) {
            try await Self.client(fake).dispatchWorkflow(
                Self.repo, workflowID: "ci.yml", ref: "main")
        }
    }

    /// 401 is its own case so a caller can clear the dead credential rather than retry with it.
    @Test func unauthorizedIsDistinctFromNotAuthenticated() async throws {
        let fake = FakeTransport(Canned(status: 401, body: #"{"message":"Bad credentials"}"#))
        await #expect(throws: GitHubAPIError.unauthorized("Bad credentials")) {
            _ = try await Self.client(fake).authenticatedUser()
        }
    }

    @Test func notFoundAndOtherStatusesCarryGitHubsMessage() async throws {
        let missing = FakeTransport(Canned(status: 404, body: #"{"message":"Not Found"}"#))
        await #expect(throws: GitHubAPIError.notFound("Not Found")) {
            _ = try await Self.client(missing).repository(Self.repo)
        }

        let server = FakeTransport(Canned(status: 500, body: #"{"message":"Server Error"}"#))
        await #expect(throws: GitHubAPIError.http(status: 500, message: "Server Error")) {
            _ = try await Self.client(server).repository(Self.repo)
        }
    }

    @Test func errorMessageExtractionCombinesMessageAndErrorDetails() {
        #expect(
            GitHubAPIClient.errorMessage(from: Data(#"{"message":"Bad credentials"}"#.utf8))
                == "Bad credentials")
        // The top-level message on a 422 is generic; the detail is the part worth showing.
        let validation = """
            {"message":"Validation Failed","errors":[{"resource":"PullRequest","code":"custom",\
            "message":"A pull request already exists for o:nucleic/feature."}]}
            """
        #expect(
            GitHubAPIClient.errorMessage(from: Data(validation.utf8))
                == "Validation Failed: A pull request already exists for o:nucleic/feature.")
        // Field/code-only errors still say something.
        let fieldOnly = #"{"message":"Validation Failed","errors":[{"field":"base","code":"invalid"}]}"#
        #expect(
            GitHubAPIClient.errorMessage(from: Data(fieldOnly.utf8))
                == "Validation Failed: base: invalid")
        // A non-JSON body (an HTML error page) is truncated, not pasted whole into an alert.
        let html = String(repeating: "x", count: 400)
        #expect(GitHubAPIClient.errorMessage(from: Data(html.utf8)).count == 201)
    }

    @Test func transportFailuresAreWrapped() async throws {
        struct Offline: Error {}
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: { _ in throw Offline() })
        await #expect(throws: GitHubAPIError.self) {
            _ = try await client.authenticatedUser()
        }
    }

    // MARK: - Pull requests

    @Test func pullRequestDecodesTheFieldsTheDetailViewNeeds() async throws {
        let fake = FakeTransport(Canned(body: Self.pullJSON()))
        let pr = try await Self.client(fake).pullRequest(Self.repo, number: 7)
        #expect(pr.number == 7)
        #expect(pr.title == "Ship it")
        #expect(pr.pullState == .open)
        #expect(pr.isOpen)
        #expect(pr.draft == false)
        #expect(pr.mergeable == true)
        #expect(pr.mergeableState == "clean")
        #expect(pr.head.ref == "nucleic/feature")
        #expect(pr.head.sha == "headsha")
        #expect(pr.base.ref == "main")
        #expect(pr.user?.login == "abkslm")
        #expect(pr.additions == 12)
        #expect(pr.changedFiles == 2)
        #expect(pr.htmlURL == "https://github.com/o/r/pull/7")
        // ISO-8601, not `deferredToDate` — the default strategy would land these in 2001.
        #expect(pr.createdAt == ISO8601DateFormatter().date(from: "2026-08-01T10:00:00Z"))
    }

    /// "Ship it" must be safe to press twice, and a retry after a lost response must not fail: a
    /// 422 saying the PR already exists is answered by returning the PR that exists.
    @Test func createPullRequestIsIdempotentOnAlreadyExists() async throws {
        let alreadyExists = """
            {"message":"Validation Failed","errors":[{"resource":"PullRequest","code":"custom",\
            "message":"A pull request already exists for o:nucleic/feature."}]}
            """
        let fake = FakeTransport([
            Canned(status: 422, body: alreadyExists),
            Canned(body: "[\(Self.pullJSON(number: 42))]"),
        ])
        let pr = try await Self.client(fake).createPullRequest(
            Self.repo, head: "nucleic/feature", base: "main", title: "Ship it")
        #expect(pr.number == 42)

        // The lookup is filtered to exactly this head/base, qualified `owner:branch` the way
        // GitHub's filter requires — an unqualified head silently returns every open PR.
        #expect(fake.requestCount == 2)
        let lookup = fake.url(1)
        #expect(lookup.hasPrefix("https://api.github.com/repos/o/r/pulls?"))
        #expect(lookup.contains("head=o:nucleic/feature") || lookup.contains("head=o%3Anucleic/feature"))
        #expect(lookup.contains("base=main"))
        #expect(lookup.contains("state=open"))
    }

    /// A 422 that isn't the duplicate case is a real failure and must surface as one.
    @Test func createPullRequestPropagatesOtherValidationFailures() async throws {
        let noCommits = """
            {"message":"Validation Failed","errors":[{"resource":"PullRequest","code":"custom",\
            "message":"No commits between main and nucleic/feature"}]}
            """
        let fake = FakeTransport(Canned(status: 422, body: noCommits))
        await #expect(throws: GitHubAPIError.http(
            status: 422,
            message: "Validation Failed: No commits between main and nucleic/feature")) {
            _ = try await Self.client(fake).createPullRequest(
                Self.repo, head: "nucleic/feature", base: "main", title: "Ship it")
        }
        // No lookup: nothing exists to find.
        #expect(fake.requestCount == 1)
    }

    /// And if GitHub says it exists but the lookup finds nothing, the original error stands rather
    /// than being swallowed into a silent no-op.
    @Test func createPullRequestRethrowsWhenTheExistingPRCannotBeFound() async throws {
        let fake = FakeTransport([
            Canned(status: 422, body: #"{"message":"Validation Failed","errors":[{"message":"already exists"}]}"#),
            Canned(body: "[]"),
        ])
        await #expect(throws: GitHubAPIError.self) {
            _ = try await Self.client(fake).createPullRequest(
                Self.repo, head: "nucleic/feature", base: "main", title: "Ship it")
        }
    }

    @Test func updatePullRequestSendsOnlyTheFieldsGiven() async throws {
        let fake = FakeTransport(Canned(body: Self.pullJSON(state: "closed")))
        let pr = try await Self.client(fake).updatePullRequest(
            Self.repo, number: 7, state: .closed)
        #expect(pr.pullState == .closed)
        #expect(fake.request(0).httpMethod == "PATCH")
        #expect(fake.url(0) == "https://api.github.com/repos/o/r/pulls/7")
        let body = fake.body(0)
        #expect(body["state"] as? String == "closed")
        #expect(body["title"] == nil)
        #expect(body["base"] == nil)
    }

    @Test func mergePullRequestPostsTheChosenMethod() async throws {
        let fake = FakeTransport(
            Canned(body: #"{"sha":"mergedsha","merged":true,"message":"Pull Request successfully merged"}"#))
        let result = try await Self.client(fake).mergePullRequest(
            Self.repo, number: 7, method: .squash, commitTitle: "Ship it (#7)")
        #expect(result.merged == true)
        #expect(result.sha == "mergedsha")
        #expect(fake.request(0).httpMethod == "PUT")
        #expect(fake.url(0) == "https://api.github.com/repos/o/r/pulls/7/merge")
        #expect(fake.body(0)["merge_method"] as? String == "squash")
        #expect(fake.body(0)["commit_title"] as? String == "Ship it (#7)")
    }

    /// 405 and 409 are UI states — a blocked merge and a moved head — not errors to retry.
    @Test func mergeRefusalsMapToNotMergeable() async throws {
        let blocked = FakeTransport(
            Canned(status: 405, body: #"{"message":"Pull Request is not mergeable"}"#))
        await #expect(throws: GitHubAPIError.notMergeable(reason: "Pull Request is not mergeable")) {
            _ = try await Self.client(blocked).mergePullRequest(Self.repo, number: 7)
        }

        let conflict = FakeTransport(
            Canned(status: 409, body: #"{"message":"Head branch was modified. Review and try the merge again."}"#))
        await #expect(throws: GitHubAPIError.notMergeable(
            reason: "Head branch was modified. Review and try the merge again.")) {
            _ = try await Self.client(conflict).mergePullRequest(Self.repo, number: 7)
        }
    }

    // MARK: - Reviews

    @Test func reviewSummaryKeepsOnlyEachReviewersLatestVerdict() {
        let reviews = Self.decodeReviews(
            """
            [{"id":1,"state":"CHANGES_REQUESTED","submitted_at":"2026-08-01T10:00:00Z",
              "user":{"login":"ann"}},
             {"id":2,"state":"APPROVED","submitted_at":"2026-08-02T10:00:00Z",
              "user":{"login":"ann"}},
             {"id":3,"state":"COMMENTED","submitted_at":"2026-08-01T09:00:00Z",
              "user":{"login":"bob"}},
             {"id":4,"state":"CHANGES_REQUESTED","submitted_at":"2026-08-03T10:00:00Z",
              "user":{"login":"bob"}},
             {"id":5,"state":"APPROVED","submitted_at":"2026-08-01T08:00:00Z",
              "user":{"login":"cat"}}]
            """)
        let summary = GitHubReviewSummary.from(reviews: reviews)
        // ann: approved (superseding her earlier block), bob: changes requested, cat: approved.
        #expect(summary.approved == 2)
        #expect(summary.changesRequested == 1)
        #expect(summary.commented == 0)
        #expect(summary.isBlocked)
    }

    @Test func reviewSummaryIgnoresPendingAndDismissedAndHandlesEmpty() {
        #expect(GitHubReviewSummary.from(reviews: []) == .empty)
        let reviews = Self.decodeReviews(
            """
            [{"id":1,"state":"APPROVED","submitted_at":"2026-08-01T10:00:00Z","user":{"login":"ann"}},
             {"id":2,"state":"DISMISSED","submitted_at":"2026-08-02T10:00:00Z","user":{"login":"ann"}},
             {"id":3,"state":"PENDING","user":{"login":"bob"}},
             {"id":4,"state":"COMMENTED","submitted_at":"2026-08-02T10:00:00Z","user":{"login":"cat"}}]
            """)
        let summary = GitHubReviewSummary.from(reviews: reviews)
        // ann's approval survives her dismissal record; bob's unsubmitted draft counts for nothing.
        #expect(summary == GitHubReviewSummary(approved: 1, changesRequested: 0, commented: 1))
        #expect(!summary.isBlocked)
    }

    /// Same timestamp on two reviews — the id breaks the tie, so the reduction is deterministic.
    @Test func reviewSummaryBreaksTimestampTiesByID() {
        let reviews = Self.decodeReviews(
            """
            [{"id":9,"state":"APPROVED","submitted_at":"2026-08-01T10:00:00Z","user":{"login":"ann"}},
             {"id":10,"state":"CHANGES_REQUESTED","submitted_at":"2026-08-01T10:00:00Z",
              "user":{"login":"ann"}}]
            """)
        #expect(
            GitHubReviewSummary.from(reviews: reviews)
                == GitHubReviewSummary(approved: 0, changesRequested: 1, commented: 0))
    }

    @Test func listReviewsHitsTheReviewsEndpoint() async throws {
        let fake = FakeTransport(
            Canned(body: #"[{"id":1,"state":"APPROVED","user":{"login":"ann"}}]"#))
        let reviews = try await Self.client(fake).listReviews(Self.repo, number: 7)
        #expect(reviews.count == 1)
        #expect(reviews[0].user?.login == "ann")
        #expect(fake.url(0).hasPrefix("https://api.github.com/repos/o/r/pulls/7/reviews"))
    }

    private static func decodeReviews(_ json: String) -> [GitHubReview] {
        (try? GitHubAPIClient.decode([GitHubReview].self, from: Data(json.utf8))) ?? []
    }

    // MARK: - Checks

    @Test func checkSummaryCombinesBothSurfaces() async throws {
        let fake = FakeTransport([
            Canned(
                body: """
                    {"state":"success","total_count":1,"statuses":[\
                    {"state":"success","context":"license/cla","target_url":"https://cla"}]}
                    """),
            Canned(
                body: """
                    {"total_count":1,"check_runs":[{"id":1,"name":"build","status":"completed",\
                    "conclusion":"success","details_url":"https://actions/1"}]}
                    """),
        ])
        let summary = try await Self.client(fake).checkSummary(Self.repo, ref: "headsha")
        #expect(summary.state == .passing)
        #expect(summary.entries.map(\.name) == ["license/cla", "build"])
        #expect(summary.entries[0].detailsURL == "https://cla")
        #expect(summary.entries[1].conclusion == "success")
        // Both surfaces, because a repo can report through either — reading one shows a green tick
        // on CI that's failing in the other.
        #expect(fake.url(0).contains("/commits/headsha/status"))
        #expect(fake.url(1).contains("/commits/headsha/check-runs"))
    }

    @Test func checkSummaryDerivesEveryOverallState() {
        let passing = GitHubCheckSummary.from(
            status: Self.combinedStatus([("success", "cla")]),
            checkRuns: [Self.checkRun(name: "build", status: "completed", conclusion: "success")])
        #expect(passing.state == .passing)

        // Pending beats failing: while anything is still running the picture isn't in yet.
        let pending = GitHubCheckSummary.from(
            status: Self.combinedStatus([("failure", "cla")]),
            checkRuns: [Self.checkRun(name: "build", status: "in_progress", conclusion: nil)])
        #expect(pending.state == .pending)

        // A pending status *context* counts too, not just a running check run.
        let pendingContext = GitHubCheckSummary.from(
            status: Self.combinedStatus([("pending", "cla")]), checkRuns: [])
        #expect(pendingContext.state == .pending)
        #expect(pendingContext.entries[0].status == "pending")
        #expect(pendingContext.entries[0].conclusion == nil)

        let failing = GitHubCheckSummary.from(
            status: Self.combinedStatus([("success", "cla")]),
            checkRuns: [Self.checkRun(name: "build", status: "completed", conclusion: "failure")])
        #expect(failing.state == .failing)

        // A failing *status context* alone fails the roll-up.
        let failingContext = GitHubCheckSummary.from(
            status: Self.combinedStatus([("error", "cla")]), checkRuns: [])
        #expect(failingContext.state == .failing)

        // Cancelled and timed-out didn't pass, whatever else they are.
        for conclusion in ["cancelled", "timed_out", "action_required"] {
            #expect(
                GitHubCheckSummary.from(
                    status: nil,
                    checkRuns: [Self.checkRun(name: "b", status: "completed", conclusion: conclusion)]
                ).state == .failing, "\(conclusion)")
        }
        // Neutral and skipped are satisfied, per GitHub's own merge gating.
        for conclusion in ["neutral", "skipped", "success"] {
            #expect(
                GitHubCheckSummary.from(
                    status: nil,
                    checkRuns: [Self.checkRun(name: "b", status: "completed", conclusion: conclusion)]
                ).state == .passing, "\(conclusion)")
        }
    }

    /// No CI at all is its own state — rendering it as "pending" leaves a spinner up forever.
    @Test func checkSummaryReportsNoneWhenNothingReported() async throws {
        #expect(GitHubCheckSummary.from(status: nil, checkRuns: []).state == .none)
        #expect(
            GitHubCheckSummary.from(status: Self.combinedStatus([]), checkRuns: []) == .none)

        let fake = FakeTransport([
            Canned(body: #"{"state":"pending","total_count":0,"statuses":[]}"#),
            Canned(body: #"{"total_count":0,"check_runs":[]}"#),
        ])
        let summary = try await Self.client(fake).checkSummary(Self.repo, ref: "headsha")
        // GitHub reports a bare commit's combined state as "pending" even with zero contexts.
        #expect(summary.state == .none)
        #expect(summary.entries.isEmpty)
    }

    private static func combinedStatus(_ contexts: [(String, String)]) -> GitHubCombinedStatus {
        let statuses = contexts.map { #"{"state":"\#($0.0)","context":"\#($0.1)"}"# }
            .joined(separator: ",")
        let json = #"{"state":"x","total_count":\#(contexts.count),"statuses":[\#(statuses)]}"#
        return try! GitHubAPIClient.decode(GitHubCombinedStatus.self, from: Data(json.utf8))
    }

    private static func checkRun(name: String, status: String, conclusion: String?) -> GitHubCheckRun {
        let concl = conclusion.map { "\"\($0)\"" } ?? "null"
        let json = #"{"id":1,"name":"\#(name)","status":"\#(status)","conclusion":\#(concl)}"#
        return try! GitHubAPIClient.decode(GitHubCheckRun.self, from: Data(json.utf8))
    }

    // MARK: - Actions

    @Test func dispatchWorkflowPostsRefAndInputsAndAcceptsA204() async throws {
        let fake = FakeTransport(Canned(status: 204, body: ""))
        try await Self.client(fake).dispatchWorkflow(
            Self.repo, workflowID: "ci.yml", ref: "main", inputs: ["target": "release"])

        #expect(fake.request(0).httpMethod == "POST")
        #expect(
            fake.url(0)
                == "https://api.github.com/repos/o/r/actions/workflows/ci.yml/dispatches")
        let body = fake.body(0)
        #expect(body["ref"] as? String == "main")
        #expect((body["inputs"] as? [String: String]) == ["target": "release"])
    }

    @Test func dispatchWorkflowOmitsEmptyInputs() async throws {
        let fake = FakeTransport(Canned(status: 204, body: ""))
        try await Self.client(fake).dispatchWorkflow(Self.repo, workflowID: "42", ref: "main")
        #expect(fake.body(0)["inputs"] == nil)
    }

    @Test func workflowRunListingAndControls() async throws {
        let runsBody = """
            {"total_count":1,"workflow_runs":[{"id":99,"name":"CI","head_branch":"nucleic/feature",\
            "head_sha":"headsha","status":"completed","conclusion":"success",\
            "html_url":"https://github.com/o/r/actions/runs/99","run_number":12,"event":"push",\
            "workflow_id":7,"created_at":"2026-08-01T10:00:00Z"}]}
            """
        let fake = FakeTransport([
            Canned(body: #"{"total_count":1,"workflows":[{"id":7,"name":"CI","path":".github/workflows/ci.yml","state":"active"}]}"#),
            Canned(body: runsBody),
            Canned(body: #"{"id":99,"status":"in_progress"}"#),
            Canned(status: 201, body: ""),
            Canned(status: 202, body: ""),
        ])
        let client = Self.client(fake)

        let workflows = try await client.listWorkflows(Self.repo)
        #expect(workflows.map(\.name) == ["CI"])
        #expect(workflows[0].fileName == "ci.yml")

        let runs = try await client.listWorkflowRuns(Self.repo, branch: "nucleic/feature", perPage: 5)
        #expect(runs.count == 1)
        #expect(runs[0].id == 99)
        #expect(runs[0].headBranch == "nucleic/feature")
        #expect(runs[0].isFinished)
        #expect(fake.url(1).contains("branch=nucleic/feature"))
        #expect(fake.url(1).contains("per_page=5"))

        let run = try await client.workflowRun(Self.repo, runID: 99)
        #expect(run.isFinished == false)

        try await client.rerunWorkflowRun(Self.repo, runID: 99)
        try await client.cancelWorkflowRun(Self.repo, runID: 99)
        #expect(fake.url(3) == "https://api.github.com/repos/o/r/actions/runs/99/rerun")
        #expect(fake.url(4) == "https://api.github.com/repos/o/r/actions/runs/99/cancel")
    }

    // MARK: - Repositories

    @Test func repositoryDecodesPermissionsAndDefaultBranch() async throws {
        let fake = FakeTransport(
            Canned(
                body: """
                    {"id":1,"name":"r","full_name":"o/r","private":true,"default_branch":"main",\
                    "html_url":"https://github.com/o/r","description":"d",\
                    "owner":{"login":"o","id":2},"permissions":{"admin":false,"push":true,"pull":true}}
                    """))
        let repo = try await Self.client(fake).repository(Self.repo)
        #expect(repo.fullName == "o/r")
        #expect(repo.isPrivate == true)
        #expect(repo.defaultBranch == "main")
        #expect(repo.permissions?.canPush == true)
        #expect(repo.repoID == Self.repo)
    }

    @Test func createRepositoryDefaultsToPrivate() async throws {
        let fake = FakeTransport(
            Canned(status: 201, body: #"{"name":"new","full_name":"o/new","private":true}"#))
        let repo = try await Self.client(fake).createRepository(name: "new", description: "d")
        #expect(repo.name == "new")
        #expect(fake.url(0) == "https://api.github.com/user/repos")
        #expect(fake.body(0)["private"] as? Bool == true)
        #expect(fake.body(0)["description"] as? String == "d")
    }

    @Test func listUserRepositoriesSendsPickerFriendlyDefaults() async throws {
        let fake = FakeTransport(Canned(body: #"[{"name":"r","full_name":"o/r"}]"#))
        _ = try await Self.client(fake).listUserRepositories()
        let url = fake.url(0)
        #expect(url.hasPrefix("https://api.github.com/user/repos?"))
        #expect(url.contains("sort=updated"))
        #expect(url.contains("affiliation="))
        #expect(url.contains("per_page=100"))
    }
}
