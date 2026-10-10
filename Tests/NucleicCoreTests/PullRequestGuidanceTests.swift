import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The per-turn briefing a chat opened *from* a pull request gets. The two kinds pull in opposite
/// directions on the first turn — a review chat files findings and stops; an "Address in chat…"
/// chat investigates and hands the fix-or-reply choice back — and the bug this covers is the
/// second one silently editing and committing a branch the user hadn't decided to touch.
///
/// The choice itself goes through the question tool, so the user clicks one option (or both) rather
/// than typing an answer to a paragraph of prose; the prose form survives only where there is no
/// user on the other end.
@Suite("Pull-request chat briefing")
struct PullRequestGuidanceTests {

    private func handoff(
        _ kind: PullRequestHandoff.Kind, location: String? = nil
    ) -> PullRequestHandoff {
        PullRequestHandoff(
            kind: kind, number: 42, title: "Fix the thing",
            headRef: "feature/x", baseRef: "dev", location: location)
    }

    @Test("A review chat is told to file findings and not to touch the branch")
    func reviewChatFilesFindings() {
        let text = SessionController.pullRequestGuidance(
            handoff: handoff(.review), reviewToolAvailable: true)
        #expect(text.contains("#42"))
        #expect(text.contains("Don't edit, commit, or push"))
        #expect(text.contains(PullRequestReview.toolName))
        // A review chat's turn ends when the findings do — no fix-or-reply question.
        #expect(!text.contains("two concrete paths"))
        #expect(!text.contains(AskUserQuestion.nucleicToolName))
    }

    @Test("An address chat is told to investigate, not to commit, and to end on the choice")
    func addressChatInvestigatesFirst() {
        for kind in [PullRequestHandoff.Kind.addressFeedback, .reviewThread] {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: true)
            #expect(text.contains("Do not edit, commit, or push before the user has picked"), "\(kind)")
            #expect(text.contains("two concrete paths"), "\(kind)")
            // The reply has a standardized shape, and the briefing has to name it — the whole
            // reason the tool went unused was that this branch never mentioned it.
            #expect(text.contains(PullRequestReview.toolName), "\(kind)")
            #expect(text.contains("verdict `comment`"), "\(kind)")
        }
    }

    @Test("The fix-or-reply choice is asked with the clickable question tool, not in prose")
    func addressChatAsksWithTheQuestionTool() {
        for kind in [PullRequestHandoff.Kind.addressFeedback, .reviewThread] {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: true)
            #expect(text.contains(AskUserQuestion.nucleicToolName), "\(kind)")
            // Both paths clickable at once — the user can want the fix *and* the reply.
            #expect(text.contains("`multiSelect` true"), "\(kind)")
            #expect(text.contains("\"\(SessionController.changeTheCodeChoice)\""), "\(kind)")
            #expect(text.contains("\"\(SessionController.replyToTheReviewerChoice)\""), "\(kind)")
            // The blocking call is the point: the turn continues on the answer rather than ending
            // on a question the user has to type back.
            #expect(text.contains("same turn"), "\(kind)")
            #expect(!text.contains("stop there for the user to pick one"), "\(kind)")
        }
    }

    /// An agent that thinks a commit is free will commit every few minutes and be surprised by the
    /// card; one told the write pauses on the user writes a message worth reading and waits there.
    @Test("An address chat is warned that committing and pushing stop for approval")
    func addressChatIsToldCommitsAndPushesAreGated() {
        for kind in [PullRequestHandoff.Kind.addressFeedback, .reviewThread] {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: true)
            #expect(text.contains("stops for the user's approval"), "\(kind)")
            // Waiting on the card is the same turn continuing, not a reason to skip the commit.
            #expect(text.contains("waiting there, not skipping it"), "\(kind)")
            #expect(text.contains("willing to have read on the pull request"), "\(kind)")
        }
        // A review chat is told not to commit at all, so the gate is not its business.
        let review = SessionController.pullRequestGuidance(
            handoff: handoff(.review), reviewToolAvailable: true)
        #expect(!review.contains("waiting there, not skipping it"))
    }

    @Test("A worker, which has no user to click, keeps the prose fallback")
    func workerFallsBackToProse() {
        for kind in [PullRequestHandoff.Kind.addressFeedback, .reviewThread] {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: true, questionToolAvailable: false)
            #expect(!text.contains(AskUserQuestion.nucleicToolName), "\(kind)")
            #expect(text.contains("stop there for the user to pick one"), "\(kind)")
            // Naming the two paths survives whichever way the choice is put.
            #expect(text.contains("change the code"), "\(kind)")
            #expect(text.contains("reply to the reviewer"), "\(kind)")
        }
    }

    @Test("The thread's location is named, so the reply is pinned where the comment is")
    func addressChatCarriesTheThreadLocation() {
        let text = SessionController.pullRequestGuidance(
            handoff: handoff(.reviewThread, location: "Sources/App/Store.swift:120"),
            reviewToolAvailable: true)
        #expect(text.contains("`Sources/App/Store.swift:120`"))

        // A thread with no resolvable line still reads as a sentence.
        let unlocated = SessionController.pullRequestGuidance(
            handoff: handoff(.reviewThread), reviewToolAvailable: true)
        #expect(unlocated.contains("Work out what the feedback is asking for before doing anything about it."))
    }

    @Test("With no review bridge the briefing promises no tool")
    func noToolWhenTheBridgeIsAbsent() {
        for kind in PullRequestHandoff.Kind.allCases {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: false)
            #expect(!text.contains(PullRequestReview.toolName), "\(kind)")
            // The behavioural rules survive without it — the don't-commit rule is not the tool's,
            // and neither is the clickable choice.
            if kind != .review {
                #expect(text.contains("Do not edit, commit, or push"), "\(kind)")
                #expect(text.contains(AskUserQuestion.nucleicToolName), "\(kind)")
            }
        }
    }

    @Test("Every chat is told to skip the generic sign-off")
    func everyKindDropsTheSignOff() {
        for kind in PullRequestHandoff.Kind.allCases {
            let text = SessionController.pullRequestGuidance(
                handoff: handoff(kind), reviewToolAvailable: true)
            #expect(text.contains("sign-off") || text.contains("let me know if you'd like me to"),
                "\(kind)")
        }
    }
}
