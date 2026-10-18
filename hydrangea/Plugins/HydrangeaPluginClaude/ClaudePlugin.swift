import HydrangeaPluginKit
import HydrangeaProtocol

/// The Claude Code agent plugin (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice P9d): the
/// `claude -p` stream-json backend (`.claudeCode`).
///
/// This target holds the pure halves today: the stream decoder, the permission-reply mapping, the A4
/// step boundary (the `PreToolUse` http hook, its `defer` protocol and the A5 resume plan) and the
/// command-line pieces, plus (P10) the sign-in flow, ``ClaudeLoginFlow``, on the manifest. The backend still constructs host-side (it names host approval, workspace,
/// token-proxy and product types the slice could not yet remove), so a host registers its own
/// constructor under ``manifest``.
public enum ClaudePlugin {
    public static let manifest = AgentPluginManifest(
        name: "claude", backends: [.claudeCode], loginFlow: ClaudeLoginFlow())
}
