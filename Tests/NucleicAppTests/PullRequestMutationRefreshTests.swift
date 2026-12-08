import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Pull request mutation refresh")
struct PullRequestMutationRefreshTests {

    @Test func optimisticCommentWaitsForMatchingGitHubTimelineEntry() throws {
        let startedAt = Date(timeIntervalSince1970: 1_777_000_000)
        let pending = PullRequestPendingIssueComment(
            mutationID: UUID(), body: "this is a suggestion", author: "abkslm",
            startedAt: startedAt)

        #expect(!pending.isConfirmed(
            by: [try Self.comment(body: "different", author: "abkslm", at: startedAt)],
            viewerLogin: "abkslm"))
        #expect(!pending.isConfirmed(
            by: [try Self.comment(
                body: pending.body, author: "somebody-else", at: startedAt)],
            viewerLogin: "abkslm"))
        #expect(pending.isConfirmed(
            by: [try Self.comment(body: pending.body, author: "abkslm", at: startedAt)],
            viewerLogin: "abkslm"))
    }

    private static func comment(body: String, author: String, at date: Date) throws
        -> GitHubIssueComment
    {
        let timestamp = ISO8601DateFormatter().string(from: date)
        let encodedBody = String(data: try JSONEncoder().encode(body), encoding: .utf8)!
        let encodedAuthor = String(data: try JSONEncoder().encode(author), encoding: .utf8)!
        let data = Data(
            "{\"id\":1,\"body\":\(encodedBody),\"created_at\":\"\(timestamp)\","
                .appending("\"user\":{\"login\":\(encodedAuthor)}}").utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GitHubIssueComment.self, from: data)
    }
}
