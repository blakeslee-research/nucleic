import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Pull request mutation refresh")
struct PullRequestMutationRefreshTests {
    @Test func relevantMutationTargetsExactPRAndRepoWideFallback() {
        let exact = Self.event(root: "/repo", number: 139)
        let other = Self.event(root: "/repo", number: 140)
        let repoWide = Self.event(root: "/repo", number: nil)

        #expect(PullRequestMutationRefreshPolicy.isRelevant(exact, root: "/repo", number: 139))
        #expect(!PullRequestMutationRefreshPolicy.isRelevant(other, root: "/repo", number: 139))
        #expect(PullRequestMutationRefreshPolicy.isRelevant(repoWide, root: "/repo", number: 139))
        #expect(!PullRequestMutationRefreshPolicy.isRelevant(exact, root: "/another", number: 139))
    }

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

    @Test func retryWindowStartsImmediatelyAndReachesPastThirtySeconds() {
        #expect(PullRequestMutationRefreshPolicy.retryDelays.first == 0)
        #expect(PullRequestMutationRefreshPolicy.retryDelays.reduce(0, +) >= 30)
    }

    private static func event(root: String, number: Int?) -> GitHubPullRequestMutationEvent {
        GitHubPullRequestMutationEvent(
            mutationID: UUID(), sequence: 1, root: root, number: number,
            kind: "pr.comment", phase: .succeeded, startedAt: .now)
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
