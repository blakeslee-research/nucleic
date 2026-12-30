import Foundation
import HydrangeaProtocol

/// Claude Code's fast mode: the same model quality served up to 2.5x faster at a higher price per
/// token, billed to usage credits on a subscription rather than to the plan.
///
/// The per-chat choice is `Session.fastMode`. This is the one place that says which models have a
/// fast tier, so the composer's caption, the launch and the tests cannot disagree.
///
/// Opus 5.6 has none on the Anthropic API: the CLI accepts the flag and quietly runs it at standard
/// speed. Claude Code itself answers that by running Opus 5.5 while fast mode is on, and Nucleic does
/// the same. Only the launch is redirected. `Session.model` keeps the user's pick, so turning fast
/// mode off returns to it, and `ModelSuccession` (which retires a *stored* Opus 5.5) is not involved.
public enum FastMode {
    /// The SKU that serves `model` in fast mode: itself when it has a fast tier, its stand-in when a
    /// sibling does, nil when fast mode does nothing for it (every other Claude lane, and every
    /// other provider).
    public static func servingModel(for model: String?) -> String? {
        switch model {
        case "claude-fable-5-2", "claude-opus-5-5", "claude-opus-5": model
        case "claude-opus-5-6": "claude-opus-5-5"
        default: nil
        }
    }

    /// The SKU a turn runs at, given the chat's speed.
    public static func runModel(for model: String?, fastMode: Bool) -> String? {
        (fastMode ? servingModel(for: model) : nil) ?? model
    }
}
