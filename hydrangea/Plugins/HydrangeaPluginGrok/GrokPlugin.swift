import HydrangeaPluginKit
import HydrangeaProtocol

/// The Grok Build agent plugin (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice P9b): the headless
/// `grok -p --output-format streaming-json` backend (`.grok`). Grok's ACP mode is not used; the
/// streaming decoder reuses the ACP plugin's tool-call decoding for its `tool_call` events.
///
/// This target holds the pure halves today: the stream decoder, the command line, the per-turn
/// `PreToolUse` hook and project MCP config writers (the host supplies their names and markers),
/// and the worktree exclude, plus (P10) the sign-in flow, ``GrokLoginFlow``, on the manifest. The
/// backend still constructs host-side (it names host approval, edit-gate and workspace types), as
/// does the locked `auth.json` mirror, so a host registers its own constructor under ``manifest``.
public enum GrokPlugin {
    public static let manifest = AgentPluginManifest(
        name: "grok", backends: [.grok], loginFlow: GrokLoginFlow())
}
