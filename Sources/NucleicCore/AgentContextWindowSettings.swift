import Foundation

/// Per-model context-window policy shared by every harness that can run the model.
///
/// GPT-6.1 Sol exposes a one-million-token window, but Codex deliberately needs explicit runtime
/// overrides before it will budget that much history. The Claude Code translation harness talks to
/// the same upstream model, so it only needs its own auto-compaction threshold lifted to the same
/// 900K headroom point. Keeping both launch shapes here prevents the Settings toggle from quietly
/// meaning something different depending on the selected harness.
///
/// Claude's own 1M-window models (Fable 5.2, Opus/Sonnet 5.6, Opus/Sonnet/Haiku 5.5, `[1m]` SKUs) are a separate
/// case: Claude Code 2.1.3xx moved their "auto" compaction point from 1M down to 400K to cut cost on
/// long sessions. Nucleic follows that default unless the user opts back into 1M, and Orchestra runs
/// (the supervisor and every spawned worker) always get 1M: a supervisor that compacts away its plan
/// and worker roster at 400K loses track of the fan-out it is conducting.
public enum AgentContextWindowSettings {
    /// Frozen on the GPT-5.6-era spelling on purpose: the SKU was renamed to `gpt-6.1-sol`, but the
    /// defaults key is persisted state, so changing it would silently drop every user's opt-in.
    public static let gpt6SolOneMillionEnabledKey =
        "nucleic.agents.gpt56SolOneMillionContext"

    /// Opt back into Claude Code's former 1M auto-compact window for Claude's 1M-window models.
    public static let claudeOneMillionEnabledKey = "nucleic.agents.claudeOneMillionContext"

    public static let gpt6SolModel = "gpt-6.1-sol"
    public static let oneMillionContextTokens = 1_000_000
    public static let oneMillionAutoCompactTokens = 900_000
    /// Claude Code's own "auto" compaction window for 1M-window Claude models (CLI 2.1.3xx+).
    public static let claudeDefaultAutoCompactTokens = 400_000

    /// True only for the one SKU covered by the opt-in. Keeping the model check here makes it
    /// impossible for a future caller to accidentally apply Sol's budget to Luna, Astra, or an
    /// unrelated model just because the app-wide switch is on.
    public static func usesOneMillionContext(
        for model: String?,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> Bool {
        model == gpt6SolModel && defaults.bool(forKey: gpt6SolOneMillionEnabledKey)
    }

    /// Whether `model` is a Claude SKU with a one-million-token window, i.e. one whose auto-compact
    /// point Claude Code now defaults to 400K. Anything else (Opus 4.8's 256K, Haiku 4.5, a
    /// translated GPT/Grok SKU) is left to the CLI: `--autocompact 1000000` would let a smaller
    /// window overflow instead of compacting.
    public static func isClaudeOneMillionModel(_ model: String?) -> Bool {
        guard let model, model.hasPrefix("claude-") else { return false }
        if model.contains("[1m]") { return true }
        return [
            "claude-fable",
            "claude-opus-5-6", "claude-sonnet-5-6",
            "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5",
        ].contains { model.hasPrefix($0) }
    }

    /// Whether a Claude run of `model` compacts at 1M rather than Claude Code's 400K default:
    /// the user opted in, or the run is part of an Orchestra (which always requires 1M).
    public static func usesClaudeOneMillionContext(
        for model: String?,
        orchestra: Bool,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> Bool {
        isClaudeOneMillionModel(model)
            && (orchestra || defaults.bool(forKey: claudeOneMillionEnabledKey))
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

    /// Claude Code's `--autocompact` for this run. GPT-6.1 Sol (translated) gets its 900K headroom
    /// point when opted in, the Claude-harness equivalent of Codex's two budget overrides. A 1M
    /// Claude model gets 1M when opted in or under Orchestra; otherwise nothing is passed and the
    /// CLI's own 400K "auto" applies. Re-applied every turn because the flag is process-local.
    public static func claudeLaunchArguments(
        for model: String?,
        orchestra: Bool = false,
        defaults: UserDefaults = ContainerServiceSettings.defaults
    ) -> [String] {
        if usesOneMillionContext(for: model, defaults: defaults) {
            return ["--autocompact", String(oneMillionAutoCompactTokens)]
        }
        if usesClaudeOneMillionContext(for: model, orchestra: orchestra, defaults: defaults) {
            return ["--autocompact", String(oneMillionContextTokens)]
        }
        return []
    }
}
