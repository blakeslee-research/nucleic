import Testing

import NucleicCore

/// The Version tab's grouping rules. They live in Core (see `Git/VersionGrouping.swift`) because
/// `AppStore` computes the sidebar badge from the same verdict the tab draws with — so this one
/// suite covers the badge and the tab at once, without pulling in the SwiftUI layer to do it.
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

    /// The regression this suite exists for. GitHub's pull list reports `requested_reviewers: []`
    /// and `assignees: ["me"]` for a PR you opened and assigned to yourself — the single most
    /// common shape on a one-person account. With assignees unread it fell through every branch to
    /// `.inFlight`, and because the whole "Needs Attention" block was hidden when it had no rows,
    /// the section vanished from the tab entirely.
    @Test("A PR assigned to the viewer is actionable, even when they opened it")
    func includesAssignedToViewer() {
        let mine = VersionPRFacts(
            number: 5, authorLogin: "me", requestedReviewerLogins: [], assigneeLogins: ["Me"])

        #expect(VersionGrouping.group(mine, viewer: "me") == .assignedToYou)
        #expect(VersionGrouping.requiresAttention(mine, viewer: "me"))
    }

    @Test("Assignment never outranks a state that says what to do")
    func assignmentYieldsToSpecificStates() {
        let returned = VersionPRFacts(
            number: 6, authorLogin: "teammate", assigneeLogins: ["me"],
            reviews: GitHubReviewSummary(approved: 0, changesRequested: 1, commented: 0))
        let ready = VersionPRFacts(
            number: 7, authorLogin: "me", assigneeLogins: ["me"],
            reviews: GitHubReviewSummary(approved: 1, changesRequested: 0, commented: 0),
            checks: GitHubCheckSummary.none)
        let toReview = VersionPRFacts(
            number: 8, authorLogin: "teammate", requestedReviewerLogins: ["me"],
            assigneeLogins: ["me"])

        #expect(VersionGrouping.group(returned, viewer: "me") == .returnedToYou)
        #expect(VersionGrouping.group(ready, viewer: "me") == .readyToMerge)
        #expect(VersionGrouping.group(toReview, viewer: "me") == .needsYourReview)
    }

    /// `requestedReviewerLogins: []` is the real list-payload shape — GitHub reported the field and
    /// it was empty, so the legacy "no field at all" fallback (which would call this a review
    /// waiting on you) correctly stays out of the way and the assignment decides ownership.
    @Test("Assignment claims a teammate's blocked PR as your own work")
    func assignmentMakesAPRYours() {
        let theirs = VersionPRFacts(
            number: 9, authorLogin: "teammate", requestedReviewerLogins: [],
            assigneeLogins: ["me"],
            checks: GitHubCheckSummary(state: .failing, entries: []))

        #expect(VersionGrouping.isOwn(theirs, viewer: "me"))
        #expect(VersionGrouping.group(theirs, viewer: "me") == .returnedToYou)
    }

    @Test("Someone else's assignment is not yours, and an unknown viewer never matches")
    func excludesOtherPeoplesAssignments() {
        let theirs = VersionPRFacts(
            number: 10, authorLogin: "teammate", requestedReviewerLogins: [],
            assigneeLogins: ["teammate"])
        let unassigned = VersionPRFacts(
            number: 11, authorLogin: "me", requestedReviewerLogins: [], assigneeLogins: [])

        #expect(VersionGrouping.group(theirs, viewer: "me") == .inFlight)
        #expect(!VersionGrouping.requiresAttention(theirs, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(unassigned, viewer: "me"))
        // No resolved login means no assignment can match — the tab never guesses whose PR it is.
        #expect(!VersionGrouping.requiresAttention(
            VersionPRFacts(number: 12, assigneeLogins: ["me"]), viewer: nil))
    }

    @Test("Leaves waiting and non-actionable PRs in their project groups")
    func excludesInFlightStates() {
        let draft = VersionPRFacts(number: 1, isDraft: true, authorLogin: "me")
        let pendingChecks = VersionPRFacts(
            number: 2, authorLogin: "me",
            reviews: GitHubReviewSummary(approved: 1, changesRequested: 0, commented: 0),
            checks: GitHubCheckSummary(state: .pending, entries: []))
        let merged = VersionPRFacts(number: 3, isMerged: true, authorLogin: "me")
        // Assignment doesn't rescue either: nothing is actionable until a draft is marked ready,
        // and a merged PR has no next action left at all.
        let assignedDraft = VersionPRFacts(
            number: 4, isDraft: true, authorLogin: "me", assigneeLogins: ["me"])
        let assignedMerged = VersionPRFacts(
            number: 5, isMerged: true, authorLogin: "me", assigneeLogins: ["me"])

        #expect(!VersionGrouping.requiresAttention(draft, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(pendingChecks, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(merged, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(assignedDraft, viewer: "me"))
        #expect(!VersionGrouping.requiresAttention(assignedMerged, viewer: "me"))
    }
}
