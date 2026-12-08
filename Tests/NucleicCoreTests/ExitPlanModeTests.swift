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

    @Test func explicitDecisionToolsBypassAutoApproval() {
        #expect(NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: ExitPlanMode.toolName))
        #expect(NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: AskUserQuestion.toolName))
        #expect(!NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: "Read"))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: true, risk: .readOnly, requiresExplicitUserDecision: true))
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

}
