import Foundation
import Testing
import HydrangeaTestSupport

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

/// `GitHubService` — snapshot assembly, the request budget, how failures read to the UI, and the
/// mutation passthroughs. Everything runs through a routed fake transport (the `GitHubAPITests`
/// pattern, keyed by path rather than call order because a refresh fans out across five endpoints)
/// and a fake remote resolver, so no test touches git or the network.
@Suite("GitHub service")
struct GitHubServiceTests {

    // MARK: - Test doubles

    /// One canned HTTP reply.
    struct Reply: Sendable {
        var status: Int = 200
        var body: String = "{}"
        var headers: [String: String] = [:]
    }

    /// Records the paths a refresh actually requested, so request *budget* is assertable — the
    /// whole point of the detail cap is that it doesn't issue the requests.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private var bodies: [String] = []

        func record(_ request: URLRequest) {
            lock.withLock {
                paths.append(request.url?.absoluteString ?? "")
                if let body = request.httpBody { bodies.append(String(decoding: body, as: UTF8.self)) }
            }
        }
        var all: [String] { lock.withLock { paths } }
        var allBodies: [String] { lock.withLock { bodies } }
        var count: Int { all.count }
        func count(containing needle: String) -> Int {
            all.filter { $0.contains(needle) }.count
        }
    }

    /// A transport that answers by URL rather than by call order.
    static func transport(
        _ recorder: Recorder, _ route: @escaping @Sendable (String) -> Reply
    ) -> GitHubAPIClient.Transport {
        { request in
            let url = request.url?.absoluteString ?? ""
            recorder.record(request)
            let reply = route(url)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: reply.headers)!
            return (Data(reply.body.utf8), response)
        }
    }

    static func service(
        _ recorder: Recorder,
        token: String? = "gho_test",
        remote: String? = "github.com/o/r",
        at instant: Date = Date(timeIntervalSince1970: 1_700_000_000),
        _ route: @escaping @Sendable (String) -> Reply
    ) -> GitHubService {
        let client = GitHubAPIClient(
            tokenProvider: { token }, transport: transport(recorder, route),
            now: { instant }, sleep: { _ in })
        return GitHubService(
            client: client, remoteResolver: { _ in remote }, now: { instant })
    }

    // MARK: - Fixtures

    static let repoJSON = """
        {"id":1,"name":"r","full_name":"o/r","owner":{"login":"o","id":9},\
        "private":false,"default_branch":"main","html_url":"https://github.com/o/r"}
        """

    static func pullJSON(number: Int, updated: String, head: String? = nil) -> String {
        let ref = head ?? "nucleic/feature-\(number)"
        return """
            {"number":\(number),"id":\(number * 100),"title":"PR \(number)","state":"open",\
            "draft":false,"merged":false,"html_url":"https://github.com/o/r/pull/\(number)",\
            "updated_at":"\(updated)","created_at":"2026-07-01T00:00:00Z",\
            "head":{"ref":"\(ref)","sha":"sha\(number)","label":"o:\(ref)"},\
            "base":{"ref":"main","sha":"basesha","label":"o:main"}}
            """
    }

    static func pullsJSON(_ pulls: [String]) -> String { "[\(pulls.joined(separator: ","))]" }

    static let statusJSON = """
        {"state":"success","total_count":1,"sha":"sha1",\
        "statuses":[{"state":"success","context":"legacy-ci","target_url":"https://ci"}]}
        """
    static let checkRunsJSON = """
        {"total_count":1,"check_runs":[{"id":5,"name":"build","status":"completed",\
        "conclusion":"success","details_url":"https://actions"}]}
        """
    static let reviewsJSON = """
        [{"id":1,"user":{"login":"reviewer"},"state":"APPROVED",\
        "submitted_at":"2026-08-01T10:00:00Z"}]
        """
    static let runsJSON = """
        {"total_count":1,"workflow_runs":[{"id":11,"name":"CI","head_branch":"main",\
        "head_sha":"sha1","status":"completed","conclusion":"success","run_number":3,\
        "workflow_id":9,"event":"push"}]}
        """

    /// The happy-path router. `pulls` is the PR list body.
    static func router(pulls: String) -> @Sendable (String) -> Reply {
        { url in
            if url.contains("/reviews") { return Reply(body: reviewsJSON) }
            if url.contains("/check-runs") { return Reply(body: checkRunsJSON) }
            if url.contains("/commits/") && url.contains("/status") {
                return Reply(body: statusJSON)
            }
            if url.contains("/actions/runs") { return Reply(body: runsJSON) }
            if url.contains("/pulls") { return Reply(body: pulls) }
            return Reply(body: repoJSON)
        }
    }

    // MARK: - Snapshot assembly

    @Test("A refresh assembles repository, open PRs, checks, reviews and workflow runs")
    func assemblesSnapshot() async throws {
        let recorder = Recorder()
        let service = Self.service(
            recorder,
            Self.router(pulls: Self.pullsJSON([Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z")])))

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.availability == .ready)
        #expect(snapshot.repoID == GitHubRepoID(owner: "o", name: "r"))
        #expect(snapshot.repository?.fullName == "o/r")
        #expect(snapshot.openPullRequests.map(\.number) == [7])
        // Both check surfaces rolled up — a legacy status context and an Actions run.
        #expect(snapshot.checks(forPR: 7)?.state == .passing)
        #expect(snapshot.checks(forPR: 7)?.entries.count == 2)
        #expect(snapshot.reviews(forPR: 7)?.approved == 1)
        #expect(snapshot.recentWorkflowRuns.map(\.id) == [11])
        #expect(snapshot.fetchedAt == Date(timeIntervalSince1970: 1_700_000_000))
        // And it's cached for the poll to fall back on.
        #expect(await service.lastGood(root: "/tmp/proj") == snapshot)
    }

    @Test("An older suspended refresh cannot replace a newer completed snapshot")
    func staleRefreshCannotOverwriteNewerSnapshot() async throws {
        let recorder = Recorder()
        let gate = RefreshGate()
        let firstRequest = FirstRequestBox()
        let staleRepository = Self.repoJSON.replacingOccurrences(
            of: #""default_branch":"main""#, with: #""default_branch":"stale""#)
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: { request in
                let url = request.url?.absoluteString ?? ""
                recorder.record(request)
                let reply: Reply
                if firstRequest.take(), url.hasSuffix("/repos/o/r") {
                    await gate.suspend()
                    reply = Reply(body: staleRepository)
                } else {
                    reply = Self.router(pulls: "[]")(url)
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                    headerFields: reply.headers)!
                return (Data(reply.body.utf8), response)
            }, sleep: { _ in })
        let service = GitHubService(
            client: client, remoteResolver: { _ in "github.com/o/r" })

        let older = Task { await service.refreshSnapshot(root: "/tmp/proj") }
        await gate.waitUntilSuspended()
        let newer = try #require(await service.refreshSnapshot(root: "/tmp/proj"))
        #expect(newer.repository?.defaultBranch == "main")

        await gate.release()
        let obsoleteResult = try #require(await older.value)

        #expect(obsoleteResult == newer)
        #expect(await service.lastGood(root: "/tmp/proj") == newer)
        #expect(await service.lastGood(root: "/tmp/proj")?.repository?.defaultBranch == "main")
    }

    @Test("A non-GitHub remote yields no snapshot and no requests")
    func nonGitHubRemoteIsSkipped() async {
        let recorder = Recorder()
        let service = Self.service(recorder, remote: "gitlab.com/o/r", Self.router(pulls: "[]"))

        #expect(await service.refreshSnapshot(root: "/tmp/proj") == nil)
        #expect(recorder.count == 0)
        #expect(await service.repoID(root: "/tmp/proj") == nil)
    }

    // MARK: - Request budget

    @Test("Detail fetches are capped at the ten most recently updated PRs")
    func detailFetchIsCapped() async throws {
        let bodies = (1...15).map { n in
            // Older numbers are *more* recently updated, so a cap that just took the first ten of
            // GitHub's order would pick the wrong set.
            Self.pullJSON(number: n, updated: String(format: "2026-08-%02dT00:00:00Z", 16 - n))
        }
        let recorder = Recorder()
        let service = Self.service(recorder, Self.router(pulls: Self.pullsJSON(bodies)))

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.openPullRequests.count == 15)
        #expect(snapshot.checksByPRNumber.count == GitHubService.detailFetchLimit)
        #expect(snapshot.reviewsByPRNumber.count == GitHubService.detailFetchLimit)
        // The budget is what's actually being defended: one reviews call and two check calls each.
        #expect(recorder.count(containing: "/reviews") == 10)
        #expect(recorder.count(containing: "/check-runs") == 10)
        // The ten *newest*, not the first ten GitHub listed.
        #expect(Set(snapshot.checksByPRNumber.keys) == Set(1...10))
    }

    // MARK: - Availability mapping

    @Test("A spent rate-limit window reads as rateLimited, and the next pass skips the network")
    func rateLimitIsCarriedAndPreFlighted() async throws {
        let reset = Date(timeIntervalSince1970: 1_700_003_600)
        let recorder = Recorder()
        let service = Self.service(recorder, { _ in
            Reply(
                status: 403, body: #"{"message":"API rate limit exceeded"}"#,
                headers: [
                    "x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0",
                    "x-ratelimit-reset": String(reset.timeIntervalSince1970),
                ])
        })

        let first = try #require(await service.refreshSnapshot(root: "/tmp/proj"))
        #expect(first.availability == .rateLimited(until: reset))
        #expect(recorder.count == 1)

        // The client's observed limit is now exhausted, so the next refresh answers from state.
        let second = try #require(await service.refreshSnapshot(root: "/tmp/proj"))
        #expect(second.availability == .rateLimited(until: reset))
        #expect(recorder.count == 1)
    }

    @Test("PR detail keeps successful resources when one supporting endpoint fails")
    func pullRequestDetailDegradesPartially() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            if url.contains("/pulls/7/files") {
                return Reply(status: 500, body: #"{"message":"Server Error"}"#)
            }
            if url.hasSuffix("/pulls/7") {
                return Reply(body: Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"))
            }
            if url.contains("/requested_reviewers") { return Reply(body: #"{"users":[],"teams":[]}"#) }
            if url.contains("/commits") && url.contains("/status") { return Reply(body: Self.statusJSON) }
            if url.contains("/check-runs") { return Reply(body: Self.checkRunsJSON) }
            if url.contains("/reviews") { return Reply(body: Self.reviewsJSON) }
            return Reply(body: "[]")
        })

        let detail = try await service.pullRequestDetail(root: "/tmp/proj", number: 7)

        #expect(detail.pullRequest.number == 7)
        #expect(detail.files.isEmpty)
        #expect(detail.reviews.count == 1)
        #expect(detail.requestedReviewers?.users.isEmpty == true)
        #expect(detail.checks?.state == .passing)
        #expect(detail.incomplete)
    }

    // MARK: - Retain last good

    @Test("A failed refresh keeps the previous payload and only changes the availability")
    func failedRefreshRetainsLastGood() async throws {
        let failing = FlagBox()
        let recorder = Recorder()
        let good = Self.router(pulls: Self.pullsJSON([
            Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"),
        ]))
        let service = Self.service(recorder, { url in
            failing.isSet
                ? Reply(status: 500, body: #"{"message":"Server Error"}"#)
                : good(url)
        })

        let first = try #require(await service.refreshSnapshot(root: "/tmp/proj"))
        #expect(first.availability == .ready)

        failing.set()
        let second = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(second.openPullRequests.map(\.number) == [7])
        #expect(second.repository?.fullName == "o/r")
        #expect(second.checks(forPR: 7)?.state == .passing)
        #expect(second.reviews(forPR: 7)?.approved == 1)
        #expect(second.recentWorkflowRuns.map(\.id) == [11])
        if case .error = second.availability {} else {
            Issue.record("expected .error, got \(second.availability)")
        }
    }

    @Test("A PR that closed between passes drops out of the detail maps")
    func closedPullRequestsAreEvicted() async throws {
        let emptied = FlagBox()
        let recorder = Recorder()
        let withPull = Self.router(pulls: Self.pullsJSON([
            Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"),
        ]))
        let service = Self.service(recorder, { url in
            if emptied.isSet, url.contains("/pulls") { return Reply(body: "[]") }
            return withPull(url)
        })

        _ = await service.refreshSnapshot(root: "/tmp/proj")
        emptied.set()
        let after = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(after.openPullRequests.isEmpty)
        #expect(after.checksByPRNumber.isEmpty)
        #expect(after.reviewsByPRNumber.isEmpty)
    }

    // MARK: - Mutations

    @Test("Merging a PR refreshes the snapshot it affected")
    func mergeRefreshesSnapshot() async throws {
        let merged = FlagBox()
        let recorder = Recorder()
        let withPull = Self.router(pulls: Self.pullsJSON([
            Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"),
        ]))
        let service = Self.service(recorder, { url in
            if url.hasSuffix("/pulls/7/merge") {
                return Reply(body: #"{"sha":"mergedsha","merged":true,"message":"Merged"}"#)
            }
            if merged.isSet, url.contains("/pulls") { return Reply(body: "[]") }
            return withPull(url)
        })

        _ = try await service.refreshSnapshot(root: "/tmp/proj")
        #expect(await service.lastGood(root: "/tmp/proj")?.openPullRequests.count == 1)

        merged.set()
        let result = try await service.mergePullRequest(
            root: "/tmp/proj", number: 7, method: .squash,
            commitTitle: "Ship the feature", commitMessage: "Reviewed and ready.")

        #expect(result.merged == true)
        #expect(recorder.allBodies.contains { $0.contains("commit_title") && $0.contains("Ship the feature") })
        #expect(recorder.allBodies.contains { $0.contains("commit_message") && $0.contains("Reviewed and ready.") })
        // The refresh is the service's job, not the caller's.
        #expect(await service.lastGood(root: "/tmp/proj")?.openPullRequests.isEmpty == true)
    }

    @Test("A refused merge propagates .notMergeable and leaves the snapshot alone")
    func refusedMergePropagates() async throws {
        let recorder = Recorder()
        let withPull = Self.router(pulls: Self.pullsJSON([
            Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"),
        ]))
        let service = Self.service(recorder, { url in
            url.hasSuffix("/pulls/7/merge")
                ? Reply(status: 405, body: #"{"message":"Pull Request is not mergeable"}"#)
                : withPull(url)
        })
        _ = await service.refreshSnapshot(root: "/tmp/proj")

        await #expect(throws: GitHubAPIError.self) {
            _ = try await service.mergePullRequest(root: "/tmp/proj", number: 7)
        }
        #expect(await service.lastGood(root: "/tmp/proj")?.openPullRequests.count == 1)
    }

    @Test("A mutation on a non-GitHub checkout throws instead of addressing nothing")
    func mutationWithoutRepoIDThrows() async {
        let recorder = Recorder()
        let service = Self.service(recorder, remote: nil, Self.router(pulls: "[]"))

        await #expect(throws: GitHubAPIError.self) {
            _ = try await service.mergePullRequest(root: "/tmp/proj", number: 7)
        }
    }

    // MARK: - Cache lifecycle

    /// A one-way latch the routing closures flip to change what the fake serves mid-test.
    final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set(_ value: Bool = true) { lock.withLock { self.value = value } }
    }

    final class FirstRequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var isFirst = true
        func take() -> Bool {
            lock.withLock {
                defer { isFirst = false }
                return isFirst
            }
        }
    }

    actor RefreshGate {
        private var suspended = false
        private var continuation: CheckedContinuation<Void, Never>?

        func suspend() async {
            suspended = true
            await withCheckedContinuation { continuation = $0 }
        }

        func waitUntilSuspended() async {
            while !suspended { await Task.yield() }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    // MARK: - Repos (picker / publish)

    @Test("listUserRepositories fetches /user/repos and decodes the page")
    func listUserRepositoriesFetchesUserRepos() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            url.contains("/user/repos") ? Reply(body: "[\(Self.repoJSON)]") : Reply(body: "[]")
        })

        let repos = try await service.listUserRepositories()

        #expect(repos.map(\.fullName) == ["o/r"])
        #expect(recorder.count(containing: "/user/repos") == 1)
    }

}
