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

    @Test func keysDraftsByRepositoryAndPullRequest() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = store.add(
            root: "/repo/one", number: 8, anchor: anchor(), body: "one", headSHA: "a")
        _ = store.add(
            root: "/repo/one", number: 9, anchor: anchor(), body: "two", headSHA: "b")
        _ = store.add(
            root: "/repo/two", number: 8, anchor: anchor(), body: "three", headSHA: "c")

        #expect(store.drafts(root: "/repo/one", number: 8).map(\.body) == ["one"])
        #expect(store.drafts(root: "/repo/one", number: 9).map(\.body) == ["two"])
        #expect(store.drafts(root: "/repo/two", number: 8).map(\.body) == ["three"])
        let restored = PendingReviewStore(fileURL: url)
        #expect(restored.drafts(root: "/repo/one", number: 8).map(\.body) == ["one"])
        #expect(restored.drafts(root: "/repo/one", number: 9).map(\.body) == ["two"])
        #expect(restored.drafts(root: "/repo/two", number: 8).map(\.body) == ["three"])
    }

    @Test func detectsDraftsCapturedAgainstAnOlderHead() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = store.add(
            root: "/repo", number: 3, anchor: anchor(), body: "note", headSHA: "old-head")

        #expect(!store.isStale(root: "/repo", number: 3, currentHeadSHA: "old-head"))
        #expect(store.isStale(root: "/repo", number: 3, currentHeadSHA: "new-head"))
        #expect(!store.isStale(root: "/repo", number: 4, currentHeadSHA: "new-head"))
    }

    @Test func editsAndDeletesDraftsWithoutTouchingTheirNeighbors() {
        let (store, url, clock) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = store.add(
            root: "/repo", number: 5, anchor: anchor(), body: "before", headSHA: "head")!
        clock.advance()
        let second = store.add(
            root: "/repo", number: 5, anchor: anchor(line: 50), body: "keep", headSHA: "head")!

        #expect(store.update(
            root: "/repo", number: 5, id: first.id, body: "after",
            anchor: anchor(line: 46, startLine: 44)))
        let edited = store.drafts(root: "/repo", number: 5)[0]
        #expect(edited.body == "after")
        #expect(edited.anchor.line == 46)
        #expect(edited.createdAt == first.createdAt)

        store.delete(root: "/repo", number: 5, id: first.id)
        #expect(store.drafts(root: "/repo", number: 5) == [second])
        let restored = PendingReviewStore(fileURL: url)
        #expect(restored.drafts(root: "/repo", number: 5) == [second])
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

    @Test func seedsOnlyTheFindingsThatNameAFileAndLine() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let message = store.seed(
            review: review([
                .init(file: "a.swift", line: 12, severity: .blocker, title: "Leaks", detail: "why"),
                .init(severity: .nit, title: "Whole-diff thought"),
                .init(file: "b.swift", severity: .concern, title: "No line, no pin"),
            ]),
            root: "/repo", number: 7, headSHA: "head")

        let drafts = store.drafts(root: "/repo", number: 7)
        #expect(drafts.map(\.anchor.path) == ["a.swift"])
        #expect(drafts[0].anchor.line == 12)
        #expect(drafts[0].anchor.side == .right)
        #expect(drafts[0].headSHA == "head")
        // The severity is folded into the lead line so the submitted comment reads as prose.
        #expect(drafts[0].body == "**Blocker: Leaks**\n\nwhy")
        #expect(message.contains("3 findings"))
        #expect(message.contains("1 draft comment"))
    }

    @Test func seedingTheSameFindingTwiceDoesNotDuplicateTheDraft() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let finding = PullRequestReview.Finding(
            file: "a.swift", line: 3, severity: .concern, title: "Same", detail: "again")
        _ = store.seed(review: review([finding]), root: "/repo", number: 7, headSHA: "head")
        let second = store.seed(
            review: review([finding, .init(file: "a.swift", line: 4, title: "New")]),
            root: "/repo", number: 7, headSHA: "head")

        #expect(store.drafts(root: "/repo", number: 7).map(\.anchor.line) == [3, 4])
        #expect(second.contains("1 draft comment"))
    }

    @Test func seedsNothingWhenThereIsNoHeadToPinDraftsTo() {
        let (store, url, _) = fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let message = store.seed(
            review: review([.init(file: "a.swift", line: 1, title: "Something")]),
            root: "/repo", number: 7, headSHA: nil)

        #expect(store.drafts(root: "/repo", number: 7).isEmpty)
        #expect(message.contains("No draft comments"))
    }
}
