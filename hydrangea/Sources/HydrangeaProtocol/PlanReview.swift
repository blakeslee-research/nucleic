import Foundation

/// Nucleic's provider-neutral plan-review contract.
///
/// Every agent receives the `nucleic_review_plan` MCP tool. The agent supplies a
/// Markdown plan and the call blocks while Nucleic presents the same Accept / Revise / Deny
/// interface on every client. Claude's native `ExitPlanMode` remains supported as a legacy wire
/// shape; UI code can use ``isPlanTool(_:)`` and ``plan(from:)`` for either source.
public enum PlanReview {
    public static let toolName = "nucleic_review_plan"
    public static let qualifiedToolName = "mcp__nucleic__nucleic_review_plan"

    public typealias Plan = ExitPlanMode.Plan

    /// Whether a tool name denotes either Nucleic's cross-provider review tool or Claude's
    /// built-in compatibility path.
    public static func isPlanTool(_ toolName: String) -> Bool {
        toolName == Self.toolName || toolName == Self.qualifiedToolName
            || toolName == ExitPlanMode.toolName
    }

    public static func plan(from input: JSONValue) -> Plan? {
        ExitPlanMode.plan(from: input)
    }

    /// The denial returned by the Plan popup when the user does not authorize implementation.
    public static let rejectionReason =
        "The user denied this plan. Do not implement it. Ask what they would like to do next."

    /// A stable prefix lets the MCP bridge distinguish a revision request from a final denial
    /// while still carrying useful prose through Nucleic's ordinary `Decision.deny(reason:)` wire.
    private static let revisionPrefix = "The user requested changes to the plan:"

    public static func revisionReason(feedback: String) -> String? {
        let feedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedback.isEmpty else { return nil }
        return """
            \(revisionPrefix)

            \(feedback)

            Revise the plan to address this feedback and submit it for approval again before implementing.
            """
    }

    /// Recover the user's requested changes from the internal denial reason emitted above.
    public static func revisionFeedback(from reason: String?) -> String? {
        guard let reason, reason.hasPrefix(revisionPrefix) else { return nil }
        let body = reason.dropFirst(revisionPrefix.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix =
            "Revise the plan to address this feedback and submit it for approval again before implementing."
        let feedback = body.hasSuffix(suffix)
            ? body.dropLast(suffix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            : body
        return feedback.isEmpty ? nil : String(feedback)
    }
}
