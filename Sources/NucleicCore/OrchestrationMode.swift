import Foundation

/// "Ultracode" — Nucleic's orchestration mode, modeled on Claude Code's ultracode.
///
/// Ultracode is *not* an API effort level. It pairs the documented `xhigh` effort with
/// standing consent for the agent to fan work out to parallel subagents (the `Task` /
/// `Workflow` tools) by default. The user selects it in the effort menu like any other
/// level, but it never reaches a backend verbatim:
///
/// - `resolvedEffort` maps the `ultracode` sentinel to its real effort, `xhigh`, so the
///   `claude --effort` (and Codex) flag only ever sees a level the API accepts.
/// - `combinedSystemPrompt` rides the standing-consent text in on `--append-system-prompt`.
///   The CLI doesn't persist that flag, so `SessionController` re-applies it every turn —
///   which is exactly the per-turn "mode reminder" the orchestration design calls for, so
///   no separate refresher counter is needed here.
///
/// Keeping the sentinel, the effort mapping, and the consent text in one place lets the UI,
/// the core, and the tests agree on what "ultracode" means.
public enum OrchestrationMode {
    /// The sentinel stored in `Session.effort` when the user picks Ultracode. Chosen so it
    /// never collides with a real API effort level and is obvious in the persisted store.
    public static let effortSentinel = "ultracode"

    /// The real effort level ultracode runs at. The xhigh ceiling is the most thorough the
    /// API documents; ultracode adds the fan-out consent on top, not a hidden higher level.
    public static let resolvedUltracodeEffort = "xhigh"

    /// Whether `effort` selects ultracode (case-insensitive, whitespace-tolerant).
    public static func isUltracode(_ effort: String?) -> Bool {
        effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == effortSentinel
    }

    /// The effort actually handed to a backend: `ultracode` resolves to `xhigh`; everything
    /// else passes through untouched. One-way — the resolved value never flows back into
    /// `Session.effort`, so the UI keeps showing "Ultracode".
    public static func resolvedEffort(_ effort: String?) -> String? {
        isUltracode(effort) ? resolvedUltracodeEffort : effort
    }

    /// The standing-consent instruction appended to the system prompt while ultracode is on.
    /// It grants the agent blanket permission to orchestrate multi-agent workflows for the
    /// session and points at the fan-out / verification patterns to reach for. Re-sent every
    /// turn by the caller, so it doubles as the mode's recurring reminder.
    public static let consentPrompt = """
        Ultracode (orchestration mode) is on: optimize for the most exhaustive, correct \
        answer rather than the fastest one, and put maximum thoroughness behind every \
        substantive request. Standing consent: you may fan work out to parallel subagents \
        (the Task tool, or a Workflow/orchestration tool when available) on every substantive \
        task without asking first — scout the task yourself, then decompose it into \
        independent subtasks sized to the problem's natural structure and run them \
        concurrently, reading their results between phases. Lean on the quality patterns that \
        fit: adversarial verification (a second wave that tries to refute the first wave's \
        findings against the source), a completeness critic (one agent hunting for what the \
        others missed), and multi-phase sequencing (understand, design, implement, review as \
        separate fan-outs). Work solo only on conversational or trivial turns. The fan-out \
        multiplies token usage, so keep each subtask scoped to a distinct concern rather than \
        splitting per line or file.
        """

    /// The system prompt appended for a run: the caller's environment guidance (sandbox build
    /// instructions, etc.) plus, when `effort` selects ultracode, the orchestration consent.
    /// Returns `nil` when neither applies so the backend flag is omitted entirely; joins the
    /// two with a blank line when both are present, so the consent reads as its own paragraph.
    public static func combinedSystemPrompt(environment: String?, effort: String?) -> String? {
        let parts = [environment, isUltracode(effort) ? consentPrompt : nil]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}
