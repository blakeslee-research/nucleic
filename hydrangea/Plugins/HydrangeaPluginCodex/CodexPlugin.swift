import HydrangeaPluginKit
import HydrangeaProtocol

/// The Codex agent plugin (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, slice P9a): the app-server
/// (`.codex`) and `codex exec` (`.codexExec`) backends.
///
/// This target holds the pure halves today: the two wire decoders, the decision mapping, the A4 step
/// boundary and the gate-ownership overrides. The two backends still construct host-side (they name
/// host approval, edit-gate and workspace types the slice could not yet remove), so a host registers
/// its own constructors under ``manifest``.
public enum CodexPlugin {
    public static let manifest = AgentPluginManifest(
        name: "codex", backends: [.codex, .codexExec], loginFlow: CodexLoginFlow())
}
