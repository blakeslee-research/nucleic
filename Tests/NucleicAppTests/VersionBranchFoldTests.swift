import Testing

@testable import NucleicApp

/// The Version tab's branch-list fold. The list arrives collapsed, so what survives the fold is the
/// whole of what most users ever see of a repo's branches — worth pinning rather than eyeballing.
@Suite("Version branch fold")
struct VersionBranchFoldTests {
    /// Git's `--sort=-committerdate` order: newest tip first, with the default branch stale.
    private let recency = ["feature-e", "feature-d", "feature-c", "feature-b", "feature-a",
                           "old-one", "old-two", "dev"]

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

    @Test("Collapsed keeps the default branch and the five most recently changed")
    func collapsedHeadIsDefaultPlusFive() {
        let shown = Array(
            VersionBranchFold.order(recency, defaultBranch: "dev")
                .prefix(VersionBranchFold.collapsedLimit))
        #expect(shown == ["dev", "feature-e", "feature-d", "feature-c", "feature-b", "feature-a"])
        // The stale branches are exactly what the fold hides — the toggle's "Show 2 more".
        #expect(recency.count - shown.count == 2)
    }

    @Test("A short list is unchanged by the fold")
    func shortListIsWhollyVisible() {
        let few = ["dev", "spike"]
        let ordered = VersionBranchFold.order(few, defaultBranch: "dev")
        #expect(Array(ordered.prefix(VersionBranchFold.collapsedLimit)) == ordered)
    }
}
