import Foundation
import Testing

@testable import NucleicApp

/// The Version tab's branch-list fold. The list arrives collapsed, so what survives the fold is the
/// whole of what most users ever see of a repo's branches — worth pinning rather than eyeballing.
@Suite("Version branch fold")
struct VersionBranchFoldTests {
    /// Git's `--sort=-committerdate` order: newest tip first, with the default branch stale.
    private let recency = ["feature-e", "feature-d", "feature-c", "feature-b", "feature-a",
                           "old-one", "old-two", "dev"]

    private let now = Date(timeIntervalSince1970: 1_770_000_000)

    private func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    /// Every branch above the fold touched within the day; the two `old-*` ones long stale.
    private var freshActivity: [String: Date] {
        ["feature-e": ago(1), "feature-d": ago(2), "feature-c": ago(3),
         "feature-b": ago(4), "feature-a": ago(5),
         "old-one": ago(400), "old-two": ago(900), "dev": ago(500)]
    }

    @Test("The default branch leads, then git's recency order is left alone")
    func defaultBranchLeads() {
        let ordered = VersionBranchFold.order(recency, defaultBranch: "dev")
        #expect(ordered.first == "dev")
        #expect(ordered == ["dev", "feature-e", "feature-d", "feature-c", "feature-b",
                            "feature-a", "old-one", "old-two"])
        #expect(ordered.count == recency.count)
    }

    @Test("A default branch that isn't checked out here leaves the order untouched")
    func missingDefaultBranchChangesNothing() {
        #expect(VersionBranchFold.order(recency, defaultBranch: "main") == recency)
        #expect(VersionBranchFold.order([], defaultBranch: "dev").isEmpty)
    }

    @Test("Collapsed keeps the default branch and the branches worked on in the last day")
    func collapsedHeadIsDefaultPlusTheDaysWork() {
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", lastActivity: freshActivity, now: now)
        #expect(shown == ["dev", "feature-e", "feature-d", "feature-c", "feature-b", "feature-a"])
        // The stale branches are exactly what the fold hides — the toggle's "Show 2 more".
        #expect(recency.count - shown.count == 2)
    }

    @Test("A quiet repo collapses to its default branch alone")
    func nothingRecentLeavesOnlyTheDefaultBranch() {
        let stale = freshActivity.mapValues { _ in self.ago(72) }
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", lastActivity: stale, now: now)
        #expect(shown == ["dev"])
    }

    @Test("Fewer than five active branches means fewer than six rows")
    func onlyTheActiveOnesSurvive() {
        let activity = ["feature-d": ago(2), "feature-a": ago(20), "old-one": ago(30)]
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", lastActivity: activity, now: now)
        #expect(shown == ["dev", "feature-d", "feature-a"])
    }

    @Test("The cap still holds when everything is active")
    func sixRowsIsTheCeiling() {
        let everything = Dictionary(uniqueKeysWithValues: recency.map { ($0, ago(1)) })
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", lastActivity: everything, now: now)
        #expect(shown.count == VersionBranchFold.collapsedLimit)
        #expect(shown == ["dev", "feature-e", "feature-d", "feature-c", "feature-b", "feature-a"])
    }

    @Test("A branch dated exactly a day ago is still inside the window")
    func theBoundaryIsInclusive() {
        let edge = ["feature-e": ago(24), "feature-d": ago(24.5)]
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", lastActivity: edge, now: now)
        #expect(shown == ["dev", "feature-e"])
    }

    @Test("A checkout without its default branch keeps its newest rather than nothing")
    func noDefaultBranchAndNoActivityStillShowsARow() {
        let shown = VersionBranchFold.collapsedHead(
            VersionBranchFold.order(recency, defaultBranch: "main"),
            defaultBranch: "main", lastActivity: [:], now: now)
        #expect(shown == ["feature-e"])
    }

    @Test("A short list is unchanged by the fold")
    func shortListIsWhollyVisible() {
        let few = ["dev", "spike"]
        let ordered = VersionBranchFold.order(few, defaultBranch: "dev")
        let shown = VersionBranchFold.collapsedHead(
            ordered, defaultBranch: "dev", lastActivity: ["spike": ago(1)], now: now)
        #expect(shown == ordered)
    }
}
