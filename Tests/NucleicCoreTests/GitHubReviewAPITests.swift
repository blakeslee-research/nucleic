import Foundation
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import NucleicCore

@Suite("GitHub full review API")
struct GitHubReviewAPITests {

    private struct Reply: Sendable {
        var status: Int = 200
        var body: String = "{}"
        var headers: [String: String] = [:]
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
            guard let data = request(index).httpBody else { return [:] }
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
                return (Data(reply.body.utf8), response)
            }
        }
    }

    private static let repo = GitHubRepoID(owner: "o", name: "r")

    private static func client(_ script: Script) -> GitHubAPIClient {
        GitHubAPIClient(
            tokenProvider: { "gho_test" }, transport: script.transport,
            now: { Date(timeIntervalSince1970: 100) }, sleep: { _ in })
    }

    private static func pullJSON(number: Int, updatedAt: String) -> String {
        """
        {"number":\(number),"id":\(number * 100),"node_id":"PR_\(number)",\
        "title":"PR \(number)","state":"closed",\
        "updated_at":"\(updatedAt)",\
        "head":{"ref":"feature-\(number)","sha":"head-\(number)"},\
        "base":{"ref":"main","sha":"base"}}
        """
    }

    private static func reviewCommentJSON(id: Int64, body: String = "note") -> String {
        """
        {"id":\(id),"body":"\(body)","path":"Sources/A.swift","line":12,\
        "created_at":"2026-08-01T10:00:00Z"}
        """
    }

    @Test func allStateListingIsCappedAndSortedByRecency() async throws {
        let first = Self.pullJSON(number: 1, updatedAt: "2026-08-01T10:00:00Z")
        let second = Self.pullJSON(number: 2, updatedAt: "2026-08-03T10:00:00Z")
        let script = Script([
            Reply(
                body: "[\(first)]",
                headers: [
                    "Link": "<https://api.github.com/repos/o/r/pulls?page=2>; rel=\"next\""
                ]),
            Reply(body: "[\(second)]"),
        ])
        let service = GitHubService(
            client: Self.client(script), remoteResolver: { _ in "git@github.com:o/r.git" })

        let pulls = try await service.listPullRequests(root: "/repo", state: .all, pageCap: 2)

        #expect(pulls.map(\.number) == [2, 1])
        #expect(script.requests.count == 2)
        let components = try #require(URLComponents(url: script.request(0).url!, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) })
        #expect(query["state"] == "all")
        #expect(query["sort"] == "updated")
        #expect(query["direction"] == "desc")
        #expect(query["per_page"] == "100")
    }

    @Test func reviewThreadsGraphQLPaginatesAndDecodesCommentIdentities() async throws {
        let script = Script([
            Reply(body: """
                {"data":{"repository":{"pullRequest":{"reviewThreads":{
                  "nodes":[{"id":"THREAD_1","isResolved":false,"isOutdated":false,
                    "path":"Sources/A.swift","line":12,
                    "comments":{"nodes":[{"id":"COMMENT_NODE_1","databaseId":41}]}}],
                  "pageInfo":{"hasNextPage":true,"endCursor":"cursor-1"}
                }}}}}
                """),
            Reply(body: """
                {"data":{"repository":{"pullRequest":{"reviewThreads":{
                  "nodes":[{"id":"THREAD_2","isResolved":true,"isOutdated":true,
                    "path":"Sources/Old.swift","line":null,
                    "comments":{"nodes":[{"id":"COMMENT_NODE_2","databaseId":42}]}}],
                  "pageInfo":{"hasNextPage":false,"endCursor":null}
                }}}}}
                """),
        ])
        let threads = try await Self.client(script).listReviewThreads(
            Self.repo, number: 7, perPage: 25, pageCap: 2)

        #expect(threads.map(\.nodeID) == ["THREAD_1", "THREAD_2"])
        #expect(threads[0].path == "Sources/A.swift")
        #expect(threads[0].line == 12)
        #expect(threads[0].comments[0].nodeID == "COMMENT_NODE_1")
        #expect(threads[0].comments[0].databaseID == 41)
        #expect(threads[1].isResolved)
        #expect(threads[1].isOutdated)

        #expect(script.url(0) == "https://api.github.com/graphql")
        #expect(script.request(0).httpMethod == "POST")
        let firstVariables = try #require(script.body(0)["variables"] as? [String: Any])
        #expect(firstVariables["owner"] as? String == "o")
        #expect(firstVariables["name"] as? String == "r")
        #expect(firstVariables["number"] as? Int == 7)
        #expect(firstVariables["first"] as? Int == 25)
        #expect(firstVariables["after"] == nil)
        let secondVariables = try #require(script.body(1)["variables"] as? [String: Any])
        #expect(secondVariables["after"] as? String == "cursor-1")
    }

    @Test func createAndReplyToReviewCommentsShapeRESTRequests() async throws {
        let script = Script([
            Reply(status: 201, body: Self.reviewCommentJSON(id: 41)),
            Reply(status: 201, body: Self.reviewCommentJSON(id: 42, body: "reply")),
        ])
        let client = Self.client(script)

        _ = try await client.createReviewComment(
            Self.repo, number: 7,
            comment: GitHubReviewCommentCreation(
                body: "note", commitID: "headsha", path: "Sources/A.swift", line: 12,
                side: .right, startLine: 10, startSide: .right))
        _ = try await client.replyToReviewComment(
            Self.repo, number: 7, commentID: 41, body: "reply")

        #expect(script.url(0) == "https://api.github.com/repos/o/r/pulls/7/comments")
        #expect(script.request(0).httpMethod == "POST")
        let create = script.body(0)
        #expect(create["body"] as? String == "note")
        #expect(create["commit_id"] as? String == "headsha")
        #expect(create["path"] as? String == "Sources/A.swift")
        #expect(create["line"] as? Int == 12)
        #expect(create["side"] as? String == "RIGHT")
        #expect(create["start_line"] as? Int == 10)
        #expect(create["start_side"] as? String == "RIGHT")

        #expect(script.url(1) == "https://api.github.com/repos/o/r/pulls/7/comments/41/replies")
        #expect(script.request(1).httpMethod == "POST")
        #expect(script.body(1)["body"] as? String == "reply")
    }

    @Test func submitReviewCarriesLineAndPositionDraftComments() async throws {
        let script = Script(Reply(
            status: 200,
            body: #"{"id":9,"state":"CHANGES_REQUESTED","body":"Needs work"}"#))
        _ = try await Self.client(script).submitReview(
            Self.repo, number: 7, event: .requestChanges, body: "Needs work",
            comments: [
                GitHubReviewCommentInput(
                    body: "range", path: "Sources/A.swift", line: 12, side: .right,
                    startLine: 10, startSide: .right),
                GitHubReviewCommentInput(
                    body: "legacy", path: "Sources/B.swift", position: 6),
            ])

        #expect(script.url(0) == "https://api.github.com/repos/o/r/pulls/7/reviews")
        #expect(script.request(0).httpMethod == "POST")
        let payload = script.body(0)
        #expect(payload["event"] as? String == "REQUEST_CHANGES")
        #expect(payload["body"] as? String == "Needs work")
        let comments = try #require(payload["comments"] as? [[String: Any]])
        #expect(comments.count == 2)
        #expect(comments[0]["line"] as? Int == 12)
        #expect(comments[0]["side"] as? String == "RIGHT")
        #expect(comments[0]["start_line"] as? Int == 10)
        #expect(comments[1]["position"] as? Int == 6)
        #expect(comments[1]["line"] == nil)
    }

    @Test func resolveAndUnresolveReviewThreadsUseGraphQLMutations() async throws {
        let script = Script([
            Reply(body: """
                {"data":{"resolveReviewThread":{"thread":{"id":"THREAD_1","isResolved":true}}}}
                """),
            Reply(body: """
                {"data":{"unresolveReviewThread":{"thread":{"id":"THREAD_1","isResolved":false}}}}
                """),
        ])
        let client = Self.client(script)

        let resolved = try await client.resolveReviewThread(Self.repo, threadNodeID: "THREAD_1")
        let unresolved = try await client.unresolveReviewThread(Self.repo, threadNodeID: "THREAD_1")

        #expect(resolved.nodeID == "THREAD_1")
        #expect(resolved.isResolved)
        #expect(unresolved.nodeID == "THREAD_1")
        #expect(!unresolved.isResolved)
        for index in 0...1 {
            #expect(script.url(index) == "https://api.github.com/graphql")
            #expect(script.request(index).httpMethod == "POST")
            let variables = try #require(script.body(index)["variables"] as? [String: String])
            #expect(variables["threadId"] == "THREAD_1")
        }
        #expect((script.body(0)["query"] as? String)?.contains("resolveReviewThread") == true)
        #expect((script.body(1)["query"] as? String)?.contains("unresolveReviewThread") == true)
    }

    @Test func rerequestReviewAndRerunCheckUseTheirPOSTEndpoints() async throws {
        let pull = Self.pullJSON(number: 7, updatedAt: "2026-08-03T10:00:00Z")
        let script = Script([
            Reply(status: 201, body: pull),
            Reply(status: 201, body: ""),
        ])
        let client = Self.client(script)

        _ = try await client.rerequestReview(Self.repo, number: 7, reviewer: "octocat")
        try await client.rerunCheckRun(Self.repo, checkRunID: 1234)

        #expect(script.url(0) == "https://api.github.com/repos/o/r/pulls/7/requested_reviewers")
        #expect(script.request(0).httpMethod == "POST")
        #expect(script.body(0)["reviewers"] as? [String] == ["octocat"])
        #expect(script.url(1) == "https://api.github.com/repos/o/r/check-runs/1234/rerequest")
        #expect(script.request(1).httpMethod == "POST")
        #expect(script.request(1).httpBody == nil)
    }

    @Test func reviewThreadWireModelsDecodeFromCannedJSON() throws {
        let thread = try GitHubAPIClient.decode(
            GitHubReviewThread.self,
            from: Data("""
                {"id":"THREAD_9","isResolved":true,"isOutdated":false,
                 "path":"README.md","line":4,
                 "comments":{"nodes":[{"id":"COMMENT_NODE_9","databaseId":99}]}}
                """.utf8))
        let resolution = try GitHubAPIClient.decode(
            GitHubReviewThreadResolution.self,
            from: Data(#"{"id":"THREAD_9","isResolved":false}"#.utf8))

        #expect(thread.nodeID == "THREAD_9")
        #expect(thread.comments[0].databaseID == 99)
        #expect(resolution.nodeID == "THREAD_9")
        #expect(!resolution.isResolved)
    }
}
