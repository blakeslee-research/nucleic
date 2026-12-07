import HydrangeaPluginKit
import HydrangeaProtocol

/// The Agent Client Protocol plugin (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice P9c): one
/// generic ACP client serving every ACP agent — OpenCode, OpenClaw, Hermes, Cursor Agent, and the
/// user-configured custom agent (`.acp`).
///
/// This target holds the pure halves today: the `session/update` decoder, the permission-outcome
/// mapping, the handshake and prompt rendering, and the tool-name table the decoder applies to an
/// agent's native `toolName`. The backend and the per-agent profiles still live host-side (the
/// backend names host approval and workspace types; the profiles carry host settings keys), so a
/// host registers its own constructor under ``manifest``.
public enum ACPPlugin {
    public static let manifest = AgentPluginManifest(
        name: "acp", backends: [.opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp])
}
