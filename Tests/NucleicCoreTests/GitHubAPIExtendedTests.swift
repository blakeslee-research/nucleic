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

    // MARK: - Repository services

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
