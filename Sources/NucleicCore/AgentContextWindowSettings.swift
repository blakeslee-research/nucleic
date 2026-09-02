import Foundation

/// Per-model context-window policy shared by every harness that can run the model.
///
/// GPT-5.6 Sol exposes a one-million-token window, but Codex deliberately needs explicit runtime
/// overrides before it will budget that much history. The Claude Code translation harness talks to
/// the same upstream model, so it only needs its own auto-compaction threshold lifted to the same
/// 900K headroom point. Keeping both launch shapes here prevents the Settings toggle from quietly
/// meaning something different depending on the selected harness.
public enum AgentContextWindowSettings {
    public static let gpt56SolOneMillionEnabledKey =
        "nucleic.agents.gpt56SolOneMillionContext"

    public static let gpt56SolModel = "gpt-5.6-sol"
    public static let oneMillionContextTokens = 1_000_000
    public static let oneMillionAutoCompactTokens = 900_000

    /// True only for the one SKU covered by the opt-in. Keeping the model check here makes it
    /// impossible for a future caller to accidentally apply Sol's budget to Terra, Luna, or an
    /// unrelated model just because the app-wide switch is on.
    public static func usesOneMillionContext(
        for model: String?,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> Bool {
        model == gpt56SolModel && defaults.bool(forKey: gpt56SolOneMillionEnabledKey)
    }

    /// Global Codex CLI overrides. Callers insert these before `app-server` / `exec`, matching
    /// Codex's `-c key=value` contract and leaving the user's `~/.codex/config.toml` untouched.
    public static func codexLaunchArguments(
        for model: String?,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> [String] {
        guard usesOneMillionContext(for: model, defaults: defaults) else { return [] }
        return [
            "-c", "model_context_window=\(oneMillionContextTokens)",
            "-c", "model_auto_compact_token_limit=\(oneMillionAutoCompactTokens)",
        ]
    }

    /// Claude Code already sends the translated request to GPT-5.6 Sol, whose upstream window is
    /// one million tokens. Raising its local compaction threshold is therefore the Claude-harness
    /// equivalent of Codex's two budget overrides.
    public static func claudeLaunchArguments(
        for model: String?,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> [String] {
        guard usesOneMillionContext(for: model, defaults: defaults) else { return [] }
        return ["--autocompact", String(oneMillionAutoCompactTokens)]
    }
}
