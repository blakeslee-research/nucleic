import Foundation
import Testing

@testable import NucleicCore

@Suite("Pending review store")
@MainActor
struct PendingReviewStoreTests {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 10_000)
        func advance() { now += 1 }
    }

    private func fixture() -> (PendingReviewStore, URL, Clock) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingReviewStoreTests-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("pending-reviews.json")
        let clock = Clock()
        return (PendingReviewStore(fileURL: url, clock: { clock.now }), url, clock)
    }

    private func anchor(
        path: String = "Sources/Example.swift",
        line: Int = 42,
        side: PendingReviewSide = .right,
        startLine: Int? = nil
    ) -> PendingReviewAnchor {
        PendingReviewAnchor(
            path: path,
            line: line,
            side: side,
            startLine: startLine,
            startSide: startLine == nil ? nil : side)
    }

    @Test func roundTripsAllDraftFieldsThroughDisk() throws {
        let (store, url, clock) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let created = store.add(
            root: "/repo/one",
            number: 17,
            anchor: anchor(line: 45, startLine: 42),
            body: "Range feedback",
            headSHA: "abc123")
        #expect(created?.createdAt == clock.now)

        let restored = PendingReviewStore(fileURL: url, clock: { clock.now })
        #expect(restored.drafts(root: "/repo/one", number: 17) == [created].compactMap { $0 })
        #expect(restored.persistenceError == nil)
    }

    @Test func clearsOnlyAfterSuccessfulSubmission() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = store.add(
            root: "/repo", number: 11, anchor: anchor(), body: "do not lose", headSHA: "head")
        _ = store.add(
            root: "/repo", number: 12, anchor: anchor(), body: "another PR", headSHA: "head")

        store.completeSubmission(root: "/repo", number: 11, succeeded: false)
        #expect(store.count(root: "/repo", number: 11) == 1)
        #expect(PendingReviewStore(fileURL: url).count(root: "/repo", number: 11) == 1)

        store.completeSubmission(root: "/repo", number: 11, succeeded: true)
        #expect(store.count(root: "/repo", number: 11) == 0)
        #expect(store.count(root: "/repo", number: 12) == 1)
        let restored = PendingReviewStore(fileURL: url)
        #expect(restored.count(root: "/repo", number: 11) == 0)
        #expect(restored.count(root: "/repo", number: 12) == 1)
    }

    // MARK: - Seeding an agent-filed review

    private func review(_ findings: [PullRequestReview.Finding]) -> PullRequestReview {
        PullRequestReview(summary: "Looked at the diff.", verdict: .comment, findings: findings)
    }

}
