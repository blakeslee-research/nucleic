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

}
