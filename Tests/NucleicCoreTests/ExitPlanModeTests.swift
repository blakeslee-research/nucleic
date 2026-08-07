import Foundation
import Testing

@testable import NucleicCore

/// `ExitPlanMode` parsing: the agent presents the plan it wrote (Markdown) under `plan`, plus an
/// optional `planFilePath`. The transcript + approval cards render that Markdown instead of the
/// escaped-JSON blob the generic tool row would show, so the parser must pull the plan out and
/// tolerate a missing/empty file path.
@Suite struct ExitPlanModeTests {
    @Test func parsesPlanAndFilePath() {
        let input: JSONValue = [
            "plan": "# Plan\n\n- Step one\n- Step two",
            "planFilePath": "/tmp/plans/dapper-singing-reef.md",
        ]
        let plan = ExitPlanMode.plan(from: input)
        #expect(plan?.markdown == "# Plan\n\n- Step one\n- Step two")
        #expect(plan?.filePath == "/tmp/plans/dapper-singing-reef.md")
    }

    @Test func planWithoutFilePathParses() {
        let plan = ExitPlanMode.plan(from: ["plan": "Just do it."])
        #expect(plan?.markdown == "Just do it.")
        #expect(plan?.filePath == nil)
    }

    @Test func emptyFilePathIsNil() {
        let plan = ExitPlanMode.plan(from: ["plan": "Do the thing.", "planFilePath": ""])
        #expect(plan?.filePath == nil)
    }

    @Test func missingOrBlankPlanReturnsNil() {
        #expect(ExitPlanMode.plan(from: ["command": "ls"]) == nil)
        #expect(ExitPlanMode.plan(from: ["plan": ""]) == nil)
        #expect(ExitPlanMode.plan(from: ["plan": "   \n  "]) == nil)
    }

    @Test func toolNameMatchesClaudeWire() {
        #expect(ExitPlanMode.toolName == "ExitPlanMode")
    }

    @Test func explicitDecisionToolsBypassAutoApproval() {
        #expect(NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: ExitPlanMode.toolName))
        #expect(NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: AskUserQuestion.toolName))
        #expect(!NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: "Read"))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: true, risk: .readOnly, requiresExplicitUserDecision: true))
    }

    @Test func rejectionKeepsClaudeInPlanMode() {
        #expect(ExitPlanMode.rejectionReason.contains("Stay in plan mode"))
    }

    // MARK: - Goal

    /// The transcript card collapses to the plan's Goal section, so extraction has to find the
    /// section wherever the agent put it — and return nil (card stays fully expanded) when the
    /// plan states no goal at all.

    @Test func goalHeadingBodyRunsToTheNextHeading() {
        let plan = ExitPlanMode.Plan(
            markdown: """
                ## Goal

                Make plan cards collapsible so only the goal shows.

                ## Steps

                1. Parse the goal.
                """,
            filePath: nil)
        #expect(plan.goal == "Make plan cards collapsible so only the goal shows.")
    }

    @Test func titleHeadingIsSkippedRatherThanTreatedAsTheGoal() {
        let markdown = """
            # Collapsible plan cards

            Some preamble prose.

            ### Goal:
            Ship the card.

            ### Risks
            None.
            """
        #expect(ExitPlanMode.goal(inMarkdown: markdown) == "Ship the card.")
    }

    @Test func goalStatedOnTheHeadingOrAsALabelledLine() {
        #expect(ExitPlanMode.goal(inMarkdown: "## Goal: ship the card\n\nDetails.") == "ship the card")
        #expect(ExitPlanMode.goal(inMarkdown: "**Goal:** ship the card\n\n## Steps") == "ship the card")
        #expect(ExitPlanMode.goal(inMarkdown: "Objective: ship the card") == "ship the card")
    }

    @Test func planWithoutAGoalSectionHasNoGoal() {
        #expect(ExitPlanMode.goal(inMarkdown: "# Plan\n\n- Step one\n- Step two") == nil)
        // An empty section states nothing, and a "Goal:" line buried under a later heading is
        // that section's prose, not the plan's headline.
        #expect(ExitPlanMode.goal(inMarkdown: "## Goal\n\n## Steps\n\n- Step one") == nil)
        #expect(ExitPlanMode.goal(inMarkdown: "## Steps\n\nGoal: finish step one") == nil)
    }

    @Test func longGoalIsClippedForTheCollapsedCard() {
        let goal = ExitPlanMode.goal(inMarkdown: "## Goal\n\n" + String(repeating: "a", count: 900))
        #expect(goal?.count == 601)
        #expect(goal?.hasSuffix("…") == true)
    }

    @Test func revisionCarriesTrimmedFeedbackAndKeepsPlanning() {
        let reason = ExitPlanMode.revisionReason(feedback: "  Add rollback steps. \n")
        #expect(reason?.contains("Add rollback steps.") == true)
        #expect(reason?.contains("Stay in plan mode") == true)
        #expect(ExitPlanMode.revisionReason(feedback: "  \n ") == nil)
    }
}
