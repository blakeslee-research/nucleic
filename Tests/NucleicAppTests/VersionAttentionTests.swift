import Testing

@testable import NucleicApp
import NucleicCore

@Suite("Version attention")
struct VersionAttentionTests {
    @Test("Includes every PR state with a concrete next action")
    func includesActionableStates() {
        let awaitingReview = VersionPRFacts(number: 1, authorLogin: "teammate")
        let returned = VersionPRFacts(
            number: 2, authorLogin: "me",
            reviews: GitHubReviewSummary(approved: 0, changesRequested: 1, commented: 0))
        let ready = VersionPRFacts(
            number: 3, authorLogin: "me",
            reviews: GitHubReviewSummary(approved: 1, changesRequested: 0, commented: 0),
            checks: GitHubCheckSummary.none)

        #expect(VersionGrouping.requiresAttention(awaitingReview, viewer: "me"))
        #expect(VersionGrouping.requiresAttention(returned, viewer: "me"))
        #expect(VersionGrouping.requiresAttention(ready, viewer: "me"))
    }

    @Test("Includes an explicit GitHub review assignment")
    func includesRequestedReviewer() {
        let assigned = VersionPRFacts(
            number: 4, authorLogin: "teammate", requestedReviewerLogins: ["Me"])

        #expect(VersionGrouping.group(assigned, viewer: "me") == .needsYourReview)
        #expect(VersionGrouping.requiresAttention(assigned, viewer: "me"))
    }

    @Test("Leaves waiting and non-actionable PRs in their project groups")
    func excludesInFlightStates() {
        let draft = VersionPRFacts(number: 1, isDraft: true, authorLogin: "me")
        let pendingChecks = VersionPRFacts(
            number: 2, authorLogin: "me",
            reviews: GitHubReviewSummary(approved: 1, changesRequested: 0, commented: 0),
            checks: GitHubCheckSummary(state: .pending, entries: []))
        let merged = VersionPRFacts(number: 3, isMerged: true, authorLogin: "me")

        #expect(!VersionGrouping.requiresAttention(draft, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(pendingChecks, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(merged, viewer: "me"))
    }
}
