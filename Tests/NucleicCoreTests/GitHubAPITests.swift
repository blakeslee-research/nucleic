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

    // MARK: - Pull requests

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

}
