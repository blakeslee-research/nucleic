import Foundation

/// Decoding for Claude Code's built-in `ExitPlanMode` tool.
///
/// Lives in NucleicProtocol (not NucleicCore) so both the Mac app and the iOS remote — which
/// links only NucleicProtocol — can parse the plan, and each renders its own card (Mac
/// `ExitPlanModeCard`, iOS `ExitPlanModeCard`).
///
/// When the agent finishes planning it calls `ExitPlanMode` to present the plan it wrote and
/// ask the user's approval to start coding. The tool input carries the plan as a Markdown
/// string under `plan`, plus an optional `planFilePath` pointing at the plan file the CLI saved
/// on disk. The generic tool card renders that as escaped JSON with an unread Markdown blob, so
/// we parse it out here and render the plan as formatted Markdown instead. The plan lives on the
/// call *input*, so it's available the moment the call streams in — before, and regardless of,
/// the user's approval.
public enum ExitPlanMode {
    public static let toolName = "ExitPlanMode"

    /// A plain rejection keeps Claude in plan mode instead of authorizing the transition to
    /// implementation. This is intentionally more specific than the generic permission denial:
    /// the tool result is Claude's signal to continue planning, not to treat the whole run as
    /// cancelled.
    public static let rejectionReason =
        "The user rejected this plan. Stay in plan mode and ask what they would like changed."

    public struct Plan: Sendable, Equatable {
        /// The plan body, Markdown.
        public let markdown: String
        /// The plan file on disk, when the call carried one (`planFilePath`); nil otherwise.
        public let filePath: String?

        public init(markdown: String, filePath: String?) {
            self.markdown = markdown
            self.filePath = filePath
        }

        /// The plan's stated goal — the body of its explicit `## Goal` section (or `**Goal:** …`
        /// line), when it wrote one. This is what a collapsed transcript card shows in place of
        /// the whole plan, so a plan without a Goal section returns nil and stays fully expanded:
        /// guessing a summary from an arbitrary first paragraph would hide the plan behind a line
        /// the agent never meant as its headline.
        public var goal: String? { ExitPlanMode.goal(inMarkdown: markdown) }
    }

    /// How much of a Goal section a collapsed card shows before eliding. A goal is a headline by
    /// construction; the cap only guards against a "Goal" section that is really the whole plan.
    private static let goalCharacterLimit = 600

    /// Extract the body of a plan's explicit Goal section.
    ///
    /// Two shapes count, since agents write both: a Markdown heading (`## Goal`, any level, with
    /// an optional trailing colon — and the same for `Objective`), whose body runs to the next
    /// heading; and a leading labelled line (`**Goal:** ship X` / `Goal: ship X`), whose body is
    /// the rest of that line. Anything else returns nil.
    public static func goal(inMarkdown markdown: String) -> String? {
        let lines = markdown.components(separatedBy: .newlines)
        var sawHeading = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("#") else {
                // A labelled line counts only in the plan's preamble — above every heading — so a
                // stray "Goal:" inside some later section isn't mistaken for the plan's headline.
                if !sawHeading, let inline = goalLabelBody(trimmed) { return clip(inline) }
                continue
            }
            let heading = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
            // `## Goal: ship X` states the goal on the heading itself; otherwise it's the prose
            // beneath, up to the next heading.
            if let inline = goalLabelBody(heading) { return clip(inline) }
            // A title heading ("# Collapsible plan cards") is skipped, not treated as the goal:
            // the Goal section it introduces is usually the next heading down.
            guard isGoalLabel(stripEmphasis(heading)) else {
                sawHeading = true
                continue
            }
            let body = lines[(index + 1)...]
                .prefix { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return body.isEmpty ? nil : clip(body)
        }
        return nil
    }

    /// The text after a `Goal:` / `**Objective:**` label on one line, or nil when the line isn't
    /// one (or carries the label with nothing after it).
    private static func goalLabelBody(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        guard isGoalLabel(stripEmphasis(String(line[..<colon]))) else { return nil }
        let body = stripEmphasis(String(line[line.index(after: colon)...]))
        return body.isEmpty ? nil : body
    }

    private static func isGoalLabel(_ text: String) -> Bool {
        let name = text.lowercased()
        return name == "goal" || name == "goals" || name == "objective"
    }

    /// Drop the Markdown emphasis a label is usually wrapped in (`**Goal:**`), a trailing colon
    /// (`### Goal:` above its body), and surrounding space — so the label matches and the body
    /// reads as prose.
    private static func stripEmphasis(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_:"))
    }

    private static func clip(_ text: String) -> String {
        guard text.count > goalCharacterLimit else { return text }
        return text.prefix(goalCharacterLimit).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Parse the tool input into a plan, or `nil` when the payload carries no non-empty `plan`
    /// string (i.e. it isn't an `ExitPlanMode` call we can render). Callers should also gate on
    /// `call.name == toolName` so a stray `plan` key on some other tool can't be mistaken for one.
    public static func plan(from input: JSONValue) -> Plan? {
        guard let markdown = input["plan"]?.stringValue,
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let path = input["planFilePath"]?.stringValue
        return Plan(markdown: markdown, filePath: path.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Turn free-form plan feedback into the denial message returned to Claude's permission hook.
    /// Denying `ExitPlanMode` is how a first-party-style revision keeps the agent in plan mode;
    /// carrying the feedback in the denial gives Claude the changes it should make before asking
    /// for approval again. Blank feedback cannot be submitted as a revision.
    public static func revisionReason(feedback: String) -> String? {
        let feedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedback.isEmpty else { return nil }
        return """
            The user requested changes before approving the plan:

            \(feedback)

            Stay in plan mode, revise the plan to address this feedback, and present it for approval again.
            """
    }
}
