import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

@Suite("GitHub REST client extended endpoints")
struct GitHubAPIExtendedTests {

    // MARK: - Test doubles

    private struct Reply: Sendable {
        var status: Int = 200
        var data: Data = Data("{}".utf8)
        var headers: [String: String] = [:]

        init(status: Int = 200, body: String = "{}", headers: [String: String] = [:]) {
            self.status = status
            self.data = Data(body.utf8)
            self.headers = headers
        }

        init(status: Int = 200, data: Data, headers: [String: String] = [:]) {
            self.status = status
            self.data = data
            self.headers = headers
        }
    }

    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [Reply]
        private var recorded: [URLRequest] = []

        init(_ replies: [Reply]) { self.replies = replies }
        convenience init(_ reply: Reply) { self.init([reply]) }

        var requests: [URLRequest] { lock.withLock { recorded } }
        func request(_ index: Int) -> URLRequest { lock.withLock { recorded[index] } }
        func url(_ index: Int) -> String { request(index).url?.absoluteString ?? "" }
        func body(_ index: Int) -> [String: Any] {
            let data = request(index).httpBody ?? Data()
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }

        var transport: GitHubAPIClient.Transport {
            { [self] request in
                let reply = lock.withLock {
                    recorded.append(request)
                    return replies.isEmpty ? Reply() : replies.removeFirst()
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                    headerFields: reply.headers)!
                return (reply.data, response)
            }
        }
    }

    private static let repo = GitHubRepoID(owner: "o", name: "r")

    private static func client(
        _ script: Script,
        raw: Script? = nil,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 100) }
    ) -> GitHubAPIClient {
        GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: script.transport,
            rawTransport: (raw ?? script).transport, now: now, sleep: { _ in })
    }

    private static let pullJSON = """
        {"number":7,"id":700,"node_id":"PR_node","title":"Ship it","state":"open",\
        "head":{"ref":"feature","sha":"headsha"},"base":{"ref":"main","sha":"basesha"}}
        """

    // MARK: - Pull request depth

    @Test func pullRequestDepthFixturesDecode() async throws {
        let script = Script([
            Reply(body: """
                [{"filename":"Sources/A.swift","status":"modified","additions":8,"deletions":2,\
                "changes":10,"patch":"@@ -1 +1 @@","previous_filename":"Sources/Old.swift",\
                "sha":"blobsha","blob_url":"https://github.com/o/r/blob/blobsha/Sources/A.swift"}]
                """),
            Reply(body: """
                [{"sha":"commitsha","commit":{"message":"Fix it","author":{"name":"Ann",\
                "date":"2026-08-01T10:00:00Z"}},"author":{"login":"ann"},\
                "html_url":"https://github.com/o/r/commit/commitsha"}]
                """),
            Reply(body: """
                [{"id":9007199254740991,"body":"looks good","user":{"login":"ann"},\
                "created_at":"2026-08-01T10:00:00Z","updated_at":"2026-08-01T11:00:00Z",\
                "html_url":"https://github.com/o/r/issues/7#issuecomment-1"}]
                """),
            Reply(body: """
                [{"id":42,"body":"nit","path":"Sources/A.swift","line":12,"original_line":10,\
                "diff_hunk":"@@ -8,4 +8,6 @@","user":{"login":"bob"},\
                "created_at":"2026-08-01T10:00:00Z","in_reply_to_id":40,\
                "html_url":"https://github.com/o/r/pull/7#discussion_r42"}]
                """),
            Reply(body: """
                {"users":[{"login":"ann"}],"teams":[{"name":"Core","slug":"core"}]}
                """),
        ])
        let client = Self.client(script)

        let files = try await client.listPullRequestFiles(Self.repo, number: 7)
        #expect(files[0].filename == "Sources/A.swift")
        #expect(files[0].previousFilename == "Sources/Old.swift")
        #expect(files[0].changes == 10)

        let commits = try await client.listPullRequestCommits(Self.repo, number: 7)
        #expect(commits[0].sha == "commitsha")
        #expect(commits[0].message == "Fix it")
        #expect(commits[0].authorName == "Ann")
        #expect(commits[0].authorLogin == "ann")

        let issueComments = try await client.listIssueComments(Self.repo, number: 7)
        #expect(issueComments[0].id == 9_007_199_254_740_991)
        #expect(issueComments[0].updatedAt != nil)

        let reviewComments = try await client.listReviewComments(Self.repo, number: 7)
        #expect(reviewComments[0].path == "Sources/A.swift")
        #expect(reviewComments[0].originalLine == 10)
        #expect(reviewComments[0].inReplyToID == 40)

        let requested = try await client.listRequestedReviewers(Self.repo, number: 7)
        #expect(requested.users.map(\.login) == ["ann"])
        #expect(requested.teams.map(\.slug) == ["core"])
    }

    @Test func commentAndReviewerMutationsSendExpectedBodies() async throws {
        let issue = """
            {"id":1,"body":"hello","created_at":"2026-08-01T10:00:00Z"}
            """
        let script = Script([
            Reply(status: 201, body: issue),
            Reply(status: 201, body: Self.pullJSON),
        ])
        let client = Self.client(script)
        _ = try await client.createIssueComment(Self.repo, number: 7, body: "hello")
        let pull = try await client.requestReviewers(
            Self.repo, number: 7, reviewers: ["ann", "bob"])

        #expect(script.request(0).httpMethod == "POST")
        #expect(script.body(0)["body"] as? String == "hello")
        #expect(script.request(1).httpMethod == "POST")
        #expect(script.body(1)["reviewers"] as? [String] == ["ann", "bob"])
        #expect(pull.nodeID == "PR_node")
    }

    @Test func submitReviewValidatesCommentAndShapesPayload() async throws {
        let script = Script(
            Reply(status: 200, body: #"{"id":1,"state":"COMMENTED","body":"A note"}"#))
        let client = Self.client(script)
        let review = try await client.submitReview(
            Self.repo, number: 7, event: .comment, body: "A note")
        #expect(review.state == "COMMENTED")
        #expect(script.url(0) == "https://api.github.com/repos/o/r/pulls/7/reviews")
        #expect(script.body(0)["event"] as? String == "COMMENT")
        #expect(script.body(0)["body"] as? String == "A note")

        let untouched = Script(Reply())
        let validating = Self.client(untouched)
        await #expect(throws: GitHubAPIError.http(
            status: 422, message: "A COMMENT review requires a non-empty body.")) {
            _ = try await validating.submitReview(
                Self.repo, number: 7, event: .comment, body: "  \n")
        }
        await #expect(throws: GitHubAPIError.http(
            status: 422, message: "A REQUEST_CHANGES review requires a non-empty body.")) {
            _ = try await validating.submitReview(
                Self.repo, number: 7, event: .requestChanges, body: nil)
        }
        #expect(untouched.requests.isEmpty)
    }

    @Test func draftMutationsUseBothGraphQLDirectionsAndSurfaceErrors() async throws {
        let script = Script([
            Reply(body: #"{"data":{"convertPullRequestToDraft":{"pullRequest":{"id":"PR_node","isDraft":true}}}}"#),
            Reply(body: #"{"data":{"markPullRequestReadyForReview":{"pullRequest":{"id":"PR_node","isDraft":false}}}}"#),
            Reply(body: #"{"errors":[{"message":"Draft conversion denied"}]}"#),
        ])
        let client = Self.client(script)
        try await client.setPullRequestDraft(Self.repo, nodeID: "PR_node", draft: true)
        try await client.setPullRequestDraft(Self.repo, nodeID: "PR_node", draft: false)

        for index in 0...1 {
            #expect(script.url(index) == "https://api.github.com/graphql")
            #expect(script.request(index).httpMethod == "POST")
            let variables = script.body(index)["variables"] as? [String: String]
            #expect(variables?["pullRequestId"] == "PR_node")
        }
        #expect((script.body(0)["query"] as? String)?.contains("convertPullRequestToDraft") == true)
        #expect((script.body(1)["query"] as? String)?.contains("markPullRequestReadyForReview") == true)

        await #expect(throws: GitHubAPIError.http(
            status: 200, message: "Draft conversion denied")) {
            try await client.setPullRequestDraft(Self.repo, nodeID: "PR_node", draft: true)
        }
    }

    // MARK: - Actions depth

    @Test func jobsStepsAndArtifactsDecode() async throws {
        let script = Script([
            Reply(body: """
                {"total_count":1,"jobs":[{"id":11,"run_id":9,"name":"build","status":"completed",\
                "conclusion":"success","started_at":"2026-08-01T10:00:00Z",\
                "completed_at":"2026-08-01T10:05:00Z","html_url":"https://actions/jobs/11",\
                "steps":[{"name":"Compile","status":"completed","conclusion":"success",\
                "number":2,"started_at":"2026-08-01T10:01:00Z",\
                "completed_at":"2026-08-01T10:04:00Z"}]}]}
                """, headers: ["Link":
                    #"<https://api.github.com/repos/o/r/actions/runs/9/jobs?per_page=100&page=2>; rel="next""#]),
            Reply(body: """
                {"total_count":2,"jobs":[{"id":12,"run_id":9,"name":"test",\
                "status":"completed","conclusion":"success","steps":[]}]}
                """),
            Reply(body: """
                {"total_count":1,"artifacts":[{"id":22,"name":"app","size_in_bytes":4096,\
                "expired":false,"created_at":"2026-08-01T10:00:00Z",\
                "archive_download_url":"https://api.github.com/repos/o/r/actions/artifacts/22/zip"}]}
                """, headers: ["Link":
                    #"<https://api.github.com/repos/o/r/actions/runs/9/artifacts?per_page=100&page=2>; rel="next""#]),
            Reply(body: """
                {"total_count":2,"artifacts":[{"id":23,"name":"symbols",\
                "size_in_bytes":1024,"expired":false}]}
                """),
        ])
        let client = Self.client(script)
        let jobs = try await client.listWorkflowRunJobs(Self.repo, runID: 9, perPage: 200)
        #expect(jobs[0].runID == 9)
        #expect(jobs[0].steps[0].name == "Compile")
        #expect(jobs[0].steps[0].number == 2)
        #expect(jobs.map(\.id) == [11, 12])
        #expect(script.url(0).contains("per_page=100"))
        #expect(script.url(1).contains("page=2"))

        let artifacts = try await client.listRunArtifacts(Self.repo, runID: 9, perPage: 200)
        #expect(artifacts[0].name == "app")
        #expect(artifacts[0].sizeInBytes == 4096)
        #expect(artifacts[0].expired == false)
        #expect(artifacts.map(\.id) == [22, 23])
        #expect(script.url(2).contains("per_page=100"))
        #expect(script.url(3).contains("page=2"))
    }

    @Test func rawDownloadsStripAuthAndJobLogsKeepTheTail() async throws {
        let normal = Script(Reply())
        let raw = Script([
            Reply(status: 302, body: "", headers: ["Location": "https://storage.example/job.log"]),
            Reply(data: Data("0123456789".utf8)),
            Reply(status: 302, body: "", headers: ["Location": "https://storage.example/artifact.zip"]),
            Reply(data: Data([0x50, 0x4b, 0x03, 0x04])),
        ])
        let client = Self.client(normal, raw: raw)

        let logs = try await client.jobLogs(Self.repo, jobID: 11, maxBytes: 4)
        #expect(logs == "6789")
        #expect(raw.request(0).value(forHTTPHeaderField: "Authorization") == "Bearer gho_test")
        #expect(raw.request(0).value(forHTTPHeaderField: "Range") == nil)
        #expect(raw.url(0) == "https://api.github.com/repos/o/r/actions/jobs/11/logs")
        #expect(raw.request(1).value(forHTTPHeaderField: "Authorization") == nil)
        #expect(raw.request(1).value(forHTTPHeaderField: "Range") == "bytes=-4")

        let artifact = try await client.downloadArtifact(Self.repo, artifactID: 22)
        #expect(artifact == Data([0x50, 0x4b, 0x03, 0x04]))
        #expect(raw.request(2).value(forHTTPHeaderField: "Authorization") == "Bearer gho_test")
        #expect(raw.request(3).value(forHTTPHeaderField: "Authorization") == nil)
        #expect(raw.request(3).value(forHTTPHeaderField: "Range") == nil)
    }

    @Test func jobLogTailStartsAtACompleteUTF8Scalar() async throws {
        let raw = Script([
            Reply(status: 302, body: "", headers: ["Location": "https://storage.example/job.log"]),
            Reply(status: 206, data: Data("aéz".utf8)),
        ])

        let logs = try await Self.client(Script(Reply()), raw: raw).jobLogs(
            Self.repo, jobID: 11, maxBytes: 2)

        #expect(logs == "z")
        #expect(!logs.contains("�"))
    }

    @Test func rerunFailedJobsUsesTheDedicatedEndpoint() async throws {
        let script = Script(Reply(status: 201, body: ""))
        try await Self.client(script).rerunFailedJobs(Self.repo, runID: 9)
        #expect(script.request(0).httpMethod == "POST")
        #expect(script.url(0).hasSuffix("/actions/runs/9/rerun-failed-jobs"))
    }

    // MARK: - Repository services

    @Test func releasesAndTagsDecodeAndReleasePayloadIsComplete() async throws {
        let release = """
            {"id":1,"tag_name":"v1.0.0","name":"One","body":"Notes","draft":false,\
            "prerelease":true,"created_at":"2026-08-01T10:00:00Z",\
            "published_at":"2026-08-02T10:00:00Z","html_url":"https://github.com/o/r/releases/1",\
            "author":{"login":"ann"}}
            """
        let script = Script([
            Reply(body: "[\(release)]"),
            Reply(status: 201, body: release),
            Reply(body: #"[{"name":"v1.0.0","commit":{"sha":"tagsha"}}]"#),
        ])
        let client = Self.client(script)

        let releases = try await client.listReleases(Self.repo)
        #expect(releases[0].tagName == "v1.0.0")
        #expect(releases[0].authorLogin == "ann")
        #expect(releases[0].prerelease)

        _ = try await client.createRelease(
            Self.repo, tagName: "v1.0.0", targetCommitish: "main", name: "One", body: "Notes",
            draft: false, prerelease: true, generateReleaseNotes: true)
        let payload = script.body(1)
        #expect(payload["tag_name"] as? String == "v1.0.0")
        #expect(payload["target_commitish"] as? String == "main")
        #expect(payload["generate_release_notes"] as? Bool == true)

        let tags = try await client.listTags(Self.repo)
        #expect(tags[0].name == "v1.0.0")
        #expect(tags[0].commitSHA == "tagsha")
    }

    @Test func packagesFallBackToUsersToleratePerTypeFailuresAndStayStrict() async throws {
        let linked = """
            {"id":1,"name":"image","package_type":"container","version_count":3,\
            "visibility":"private","html_url":"https://github.com/o/r/pkgs/container/image",\
            "updated_at":"2026-08-01T10:00:00Z","repository":{"full_name":"O/R"}}
            """
        let unlinked = """
            {"id":2,"name":"other","package_type":"container","repository":null}
            """
        let maven = """
            {"id":3,"name":"library","package_type":"maven","repository":{"full_name":"o/r"}}
            """
        let script = Script([
            // container: owner is a user, so fall back and receive one linked + one unlinked item.
            Reply(status: 404, body: #"{"message":"Not Found"}"#),
            Reply(body: "[\(linked),\(unlinked)]"),
            // docker: legacy registry package type is queried too.
            Reply(body: "[]"),
            // npm: forbidden for this package type is tolerated.
            Reply(status: 403, body: #"{"message":"Forbidden"}"#),
            // maven: organization lookup succeeds.
            Reply(body: "[\(maven)]"),
            // nuget: both organization and user routes lack the type.
            Reply(status: 404, body: #"{"message":"Not Found"}"#),
            Reply(status: 404, body: #"{"message":"Not Found"}"#),
            // rubygems: valid empty result.
            Reply(body: "[]"),
        ])
        let packages = try await Self.client(script).listPackagesForRepository(Self.repo)

        #expect(packages.map(\.name) == ["image", "library"])
        #expect(packages[0].versionCount == 3)
        #expect(packages.allSatisfy { $0.repositoryFullName != nil })
        #expect(script.url(0).contains("/orgs/o/packages?"))
        #expect(script.url(1).contains("/users/o/packages?"))
        #expect(script.url(2).contains("package_type=docker"))
        #expect(script.requests.count == 8)
    }

    @Test func branchMutationsUseGitRefShapes() async throws {
        let script = Script([
            Reply(status: 201, body: "{}"),
            Reply(status: 204, body: ""),
        ])
        let client = Self.client(script)
        try await client.createBranch(Self.repo, name: "feature/x", fromSHA: "abc123")
        try await client.deleteBranch(Self.repo, name: "feature/x")

        #expect(script.request(0).httpMethod == "POST")
        #expect(script.url(0).hasSuffix("/git/refs"))
        #expect(script.body(0)["ref"] as? String == "refs/heads/feature/x")
        #expect(script.body(0)["sha"] as? String == "abc123")
        #expect(script.request(1).httpMethod == "DELETE")
        #expect(script.url(1).hasSuffix("/git/refs/heads/feature/x"))
    }

    // MARK: - Rate-limit observations

    @Test func exhaustionExpiresAtResetAndClearCachesForgetsObservation() async throws {
        let script = Script(
            Reply(
                body: #"{"login":"ann"}"#,
                headers: [
                    "x-ratelimit-limit": "5000",
                    "x-ratelimit-remaining": "0",
                    "x-ratelimit-reset": "200",
                ]))
        let client = Self.client(script)
        _ = try await client.authenticatedUser()

        let limit = try #require(await client.rateLimit)
        #expect(limit.isExhausted(at: Date(timeIntervalSince1970: 199)))
        #expect(!limit.isExhausted(at: Date(timeIntervalSince1970: 200)))
        #expect(!limit.isExhausted(at: Date(timeIntervalSince1970: 201)))

        await client.clearCaches()
        #expect(await client.rateLimit == nil)
    }
}
