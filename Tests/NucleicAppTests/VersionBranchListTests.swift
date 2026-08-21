import Foundation
import Testing

@testable import NucleicApp

/// The Version tab's branch list: which of a checkout's branches get a row, and in what order.
/// What survives the filter is the whole of what the tab ever says about a repo's branches, so it's
/// worth pinning rather than eyeballing.
@Suite("Version branch list")
struct VersionBranchListTests {
    /// Git's `--sort=-committerdate` order: newest tip first, with the default branch stale.
    private let recency = ["feature-e", "feature-d", "feature-c", "feature-b", "feature-a",
                           "old-one", "old-two", "dev"]

    @Test("The default branch leads, then git's recency order is left alone")
    func defaultBranchLeads() {
        let ordered = VersionBranchList.order(recency, defaultBranch: "dev")
        #expect(ordered.first == "dev")
        #expect(ordered == ["dev", "feature-e", "feature-d", "feature-c", "feature-b",
                            "feature-a", "old-one", "old-two"])
        #expect(ordered.count == recency.count)
    }

    @Test("A default branch that isn't checked out here leaves the order untouched")
    func missingDefaultBranchChangesNothing() {
        #expect(VersionBranchList.order(recency, defaultBranch: "main") == recency)
        #expect(VersionBranchList.order([], defaultBranch: "dev").isEmpty)
    }

    @Test("Only the default branch and the branches with a chat get a row")
    func chatBranchesAndTheDefaultSurvive() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", withChats: ["feature-d", "old-two"])
        #expect(shown == ["dev", "feature-d", "old-two"])
    }

    @Test("A repo nobody has a chat in shows its default branch alone")
    func noChatsLeavesOnlyTheDefaultBranch() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", withChats: [])
        #expect(shown == ["dev"])
    }

    @Test("A stale default branch is kept however old it is")
    func theDefaultBranchIsNeverFilteredOut() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", withChats: ["feature-e"])
        #expect(shown.first == "dev")
    }

    @Test("Surviving rows keep git's recency order")
    func orderIsPreserved() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev",
            withChats: ["feature-a", "feature-e", "feature-c"])
        #expect(shown == ["dev", "feature-e", "feature-c", "feature-a"])
    }

    @Test("A chat on a branch this checkout doesn't have adds nothing")
    func unknownChatBranchesAreIgnored() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "dev"),
            defaultBranch: "dev", withChats: ["a-branch-from-another-machine"])
        #expect(shown == ["dev"])
    }

    @Test("A checkout without its default branch shows its chat branches only")
    func missingDefaultBranchLeavesTheChatBranches() {
        let shown = VersionBranchList.visible(
            VersionBranchList.order(recency, defaultBranch: "main"),
            defaultBranch: "main", withChats: ["feature-b"])
        #expect(shown == ["feature-b"])
        // Nothing local to anchor on and no chats: the section is empty rather than arbitrary.
        #expect(VersionBranchList.visible(recency, defaultBranch: "main", withChats: []).isEmpty)
    }
}
