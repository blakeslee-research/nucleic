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

    @Test("A refresh preserves requested reviewers from the pull list")
    func preservesRequestedReviewers() async throws {
        let recorder = Recorder()
        let pull = Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z")
            .replacingOccurrences(
                of: #""head""#, with: #""requested_reviewers":[{"login":"me"}],"head""#)
        let service = Self.service(recorder, Self.router(pulls: Self.pullsJSON([pull])))

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.openPullRequests.first?.requestedReviewers?.map(\.login) == ["me"])
    }

    /// The exact payload shape the Version tab's attention feed reads: GitHub's pull *list* carries
    /// `assignees` alongside an empty `requested_reviewers`, so an assignment is knowable without a
    /// per-PR request. Dropping it on the floor is what left "Needs Attention" empty.
    @Test("A refresh preserves assignees from the pull list")
    func preservesAssignees() async throws {
        let recorder = Recorder()
        let pull = Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z")
            .replacingOccurrences(
                of: #""head""#,
                with: #""assignees":[{"login":"me"}],"requested_reviewers":[],"head""#)
        let service = Self.service(recorder, Self.router(pulls: Self.pullsJSON([pull])))

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.openPullRequests.first?.assignees?.map(\.login) == ["me"])
        #expect(snapshot.openPullRequests.first?.requestedReviewers?.isEmpty == true)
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

    @Test("pullRequestsNeedingDetail picks the newest, whatever order it's handed")
    func detailSelectionIsPure() {
        let decoder = GitHubAPIClient.makeDecoder()
        let pulls = try! decoder.decode(
            [GitHubPullRequest].self,
            from: Data(Self.pullsJSON([
                Self.pullJSON(number: 1, updated: "2026-08-01T00:00:00Z"),
                Self.pullJSON(number: 2, updated: "2026-08-05T00:00:00Z"),
                Self.pullJSON(number: 3, updated: "2026-08-03T00:00:00Z"),
            ]).utf8))

        #expect(GitHubService.sortedByRecency(pulls).map(\.number) == [2, 3, 1])
        #expect(GitHubService.pullRequestsNeedingDetail(pulls, limit: 2).map(\.number) == [2, 3])
        #expect(GitHubService.pullRequestsNeedingDetail(pulls, limit: 0).isEmpty)
        #expect(GitHubService.pullRequestsNeedingDetail([]).isEmpty)
        // The branch lookup that lights a session up as a PR.
        #expect(GitHubService.pullRequest(forBranch: "nucleic/feature-3", in: pulls)?.number == 3)
        #expect(GitHubService.pullRequest(forBranch: "nucleic/feature", in: pulls) == nil)
        #expect(GitHubService.pullRequest(forBranch: "", in: pulls) == nil)
    }

    // MARK: - Availability mapping

    @Test("No stored token reads as notAuthenticated, without spending requests on the rest")
    func noTokenIsNotAuthenticated() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, token: nil, Self.router(pulls: "[]"))

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.availability == .notAuthenticated)
        #expect(snapshot.availability.needsAuthentication)
        #expect(recorder.count == 0)  // the client refuses before the transport
    }

    @Test("A 401 reads as tokenRevoked and stops the refresh")
    func unauthorizedIsTokenRevoked() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { _ in
            Reply(status: 401, body: #"{"message":"Bad credentials"}"#)
        })

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.availability == .tokenRevoked)
        #expect(snapshot.availability.needsAuthentication)
        // One request proved the token is dead; the other ~30 would have proved it again.
        #expect(recorder.count == 1)
    }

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

    @Test("Other failures degrade to .error without claiming a credential problem")
    func otherFailuresAreErrors() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            url.contains("/pulls")
                ? Reply(status: 500, body: #"{"message":"Server Error"}"#)
                : Reply(body: Self.repoJSON)
        })

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        guard case .error(let message) = snapshot.availability else {
            Issue.record("expected .error, got \(snapshot.availability)")
            return
        }
        #expect(message.contains("Server Error"))
        #expect(!snapshot.availability.needsAuthentication)
        // The repository fetch succeeded, so it's kept — a partial failure isn't a blank panel.
        #expect(snapshot.repository?.fullName == "o/r")
    }

    @Test("Availability mapping is a pure function of the error")
    func availabilityMappingIsPure() {
        #expect(GitHubService.availability(for: GitHubAPIError.notAuthenticated) == .notAuthenticated)
        #expect(GitHubService.availability(for: GitHubAPIError.unauthorized("dead")) == .tokenRevoked)
        let at = Date(timeIntervalSince1970: 100)
        #expect(
            GitHubService.availability(for: GitHubAPIError.rateLimited(resetAt: at))
                == .rateLimited(until: at))
        #expect(
            GitHubService.availability(for: GitHubAPIError.notFound("gone"))
                == .error("gone"))

        #expect(GitHubService.blocksFurtherRequests(.notAuthenticated))
        #expect(GitHubService.blocksFurtherRequests(.tokenRevoked))
        #expect(GitHubService.blocksFurtherRequests(.rateLimited(until: nil)))
        #expect(!GitHubService.blocksFurtherRequests(.ready))
        #expect(!GitHubService.blocksFurtherRequests(.error("boom")))
    }

    @Test("A specific availability overrides an earlier generic error and stops the pass")
    func specificAvailabilityOverridesGenericError() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            url.hasSuffix("/repos/o/r")
                ? Reply(status: 500, body: #"{"message":"Server Error"}"#)
                : Reply(status: 401, body: #"{"message":"Bad credentials"}"#)
        })

        let snapshot = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(snapshot.availability == .tokenRevoked)
        #expect(recorder.count == 2)
    }

    @Test("A rate-limit preflight expires when the injected clock passes its reset")
    func rateLimitPreflightExpiresAtReset() async throws {
        let reset = Date(timeIntervalSince1970: 1_700_003_600)
        let clock = DateBox(Date(timeIntervalSince1970: 1_700_000_000))
        let limited = FlagBox()
        limited.set()
        let recorder = Recorder()
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: Self.transport(recorder) { url in
                if limited.isSet {
                    return Reply(
                        status: 403, body: #"{"message":"API rate limit exceeded"}"#,
                        headers: [
                            "x-ratelimit-limit": "5000", "x-ratelimit-remaining": "0",
                            "x-ratelimit-reset": String(reset.timeIntervalSince1970),
                        ])
                }
                return Self.router(pulls: "[]")(url)
            }, now: { clock.value }, sleep: { _ in })
        let service = GitHubService(
            client: client, remoteResolver: { _ in "github.com/o/r" }, now: { clock.value })

        _ = try #require(await service.refreshSnapshot(root: "/tmp/proj"))
        #expect(recorder.count == 1)

        clock.set(reset.addingTimeInterval(1))
        limited.set(false)
        let afterReset = try #require(await service.refreshSnapshot(root: "/tmp/proj"))

        #expect(afterReset.availability == .ready)
        #expect(recorder.count > 1)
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

    @Test("PR detail propagates cancellation from a supporting endpoint")
    func pullRequestDetailPropagatesCancellation() async {
        let recorder = Recorder()
        let supportingRequestStarted = FlagBox()
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: { request in
                let url = request.url?.absoluteString ?? ""
                recorder.record(request)
                if url.hasSuffix("/pulls/7") {
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: nil)!
                    return (Data(Self.pullJSON(
                        number: 7, updated: "2026-08-02T00:00:00Z").utf8), response)
                }
                supportingRequestStarted.set()
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw CancellationError()
            }, sleep: { _ in })
        let service = GitHubService(
            client: client, remoteResolver: { _ in "github.com/o/r" })
        let detail = Task {
            try await service.pullRequestDetail(root: "/tmp/proj", number: 7)
        }
        while !supportingRequestStarted.isSet { await Task.yield() }

        detail.cancel()

        do {
            _ = try await detail.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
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

    @Test("Close and reopen send the state PATCH and refresh")
    func closeAndReopen() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            url.hasSuffix("/pulls/7")
                ? Reply(body: Self.pullJSON(number: 7, updated: "2026-08-02T00:00:00Z"))
                : Self.router(pulls: "[]")(url)
        })

        _ = try await service.closePullRequest(root: "/tmp/proj", number: 7)
        _ = try await service.reopenPullRequest(root: "/tmp/proj", number: 7)

        #expect(recorder.count(containing: "/pulls/7") == 2)
        #expect(await service.lastGood(root: "/tmp/proj") != nil)
    }

    @Test("Workflow dispatch, rerun and cancel hit their endpoints")
    func workflowMutations() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, Self.router(pulls: "[]"))

        try await service.dispatchWorkflow(
            root: "/tmp/proj", workflowID: "ci.yml", ref: "release",
            inputs: ["environment": "staging"])
        try await service.rerunWorkflowRun(root: "/tmp/proj", runID: 11)
        try await service.cancelWorkflowRun(root: "/tmp/proj", runID: 11)

        #expect(recorder.count(containing: "/actions/workflows/ci.yml/dispatches") == 1)
        #expect(recorder.count(containing: "/actions/runs/11/rerun") == 1)
        #expect(recorder.count(containing: "/actions/runs/11/cancel") == 1)
        #expect(recorder.allBodies.contains { $0.contains("release") && $0.contains("environment") })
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

    @Test("clearCaches drops snapshots and resolved identities")
    func clearCachesForgetsEverything() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, Self.router(pulls: "[]"))

        _ = await service.refreshSnapshot(root: "/tmp/proj")
        #expect(await service.lastGood(root: "/tmp/proj") != nil)

        await service.clearCaches()
        #expect(await service.lastGood(root: "/tmp/proj") == nil)
        #expect(await service.allSnapshots().isEmpty)
    }

    @Test("A snapshot carried forward keeps its payload under a new availability")
    func carryForwardInitializer() {
        let id = GitHubRepoID(owner: "o", name: "r")
        let base = GitHubProjectSnapshot(
            repoID: id, checksByPRNumber: [7: .none],
            fetchedAt: Date(timeIntervalSince1970: 1), availability: .ready)
        let carried = GitHubProjectSnapshot(
            repoID: id, previous: base, fetchedAt: Date(timeIntervalSince1970: 2),
            availability: .notAuthenticated)

        #expect(carried.checksByPRNumber == base.checksByPRNumber)
        #expect(carried.availability == .notAuthenticated)
        #expect(carried.fetchedAt == Date(timeIntervalSince1970: 2))
        #expect(GitHubProjectSnapshot(repoID: id, fetchedAt: Date()).isEmpty)
    }

    /// A one-way latch the routing closures flip to change what the fake serves mid-test.
    final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set(_ value: Bool = true) { lock.withLock { self.value = value } }
    }

    final class DateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var value: Date { lock.withLock { date } }
        func set(_ date: Date) { lock.withLock { self.date = date } }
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

    @Test("listUserRepositories throws notAuthenticated without a token, spending no request")
    func listUserRepositoriesRequiresToken() async {
        let recorder = Recorder()
        let service = Self.service(recorder, token: nil, { _ in Reply(body: "[]") })

        await #expect(throws: GitHubAPIError.notAuthenticated) {
            _ = try await service.listUserRepositories()
        }
        #expect(recorder.count == 0)
    }

    @Test("createRepository POSTs to /user/repos and returns the created repo")
    func createRepositoryPostsToUserRepos() async throws {
        let recorder = Recorder()
        let service = Self.service(recorder, { url in
            url.contains("/user/repos") ? Reply(body: Self.repoJSON) : Reply(body: "{}")
        })

        let repo = try await service.createRepository(name: "r", isPrivate: true)

        #expect(repo.fullName == "o/r")
        #expect(recorder.count(containing: "/user/repos") == 1)
    }

    @Test("hasGitHubOrigin is true only when the origin resolves to a github.com repo")
    func hasGitHubOriginReflectsRemoteResolution() async {
        let recorder = Recorder()
        let githubService = Self.service(recorder, remote: "github.com/o/r", Self.router(pulls: "[]"))
        #expect(await githubService.hasGitHubOrigin(root: "/tmp/proj"))

        let noOriginService = Self.service(recorder, remote: nil, Self.router(pulls: "[]"))
        #expect(await noOriginService.hasGitHubOrigin(root: "/tmp/proj") == false)

        let nonGitHubService = Self.service(recorder, remote: "gitlab.com/o/r", Self.router(pulls: "[]"))
        #expect(await nonGitHubService.hasGitHubOrigin(root: "/tmp/proj") == false)
    }

    @Test("A publish's repo-create argv classifies into the activity-feed event AppStore emits")
    func repoCreateArgvClassifiesForActivityFeed() throws {
        let op = try #require(GhCommandSummary.classify(argv: ["repo", "create", "my-project"]))

        #expect(op.kind == "repo.create")
        #expect(op.label == "Create repository my-project")
        #expect(op.isMerge == false)
    }
}
