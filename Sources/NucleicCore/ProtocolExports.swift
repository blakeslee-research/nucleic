// NucleicCore builds on the shared, platform-agnostic value types in NucleicProtocol
// (the sync wire layer, plus the identifiers/event model it projects). Re-export them so
// the rest of NucleicCore — and anything importing NucleicCore — keeps referencing
// AgentEvent, SessionID, Decision, DiffStat, SessionStatus, the wire messages, etc.
// unqualified, exactly as before the NucleicProtocol split.
@_exported import HydrangeaProtocol
// The agent-runtime port (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md): `AgentBackend`, `RunSpec`,
// `ProcessHandle` and the rest of the backend vocabulary moved into the SDK. Re-exported for the
// same reason, so every file that names them compiles unchanged. Drop this once the backends
// leave NucleicCore (platform plan A2).
@_exported import HydrangeaRuntime
// The code every agent plugin shares (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md, P1): the JSON-RPC
// connection and the control-socket listener moved there. Re-exported so NucleicCore's backends, the
// token proxy and the approval server compile unchanged. The per-backend plugins
// (HydrangeaPlugin{Claude,Codex,Grok,ACP}) are not re-exported (A2 P9e): a file naming a plugin type
// imports that plugin.
@_exported import HydrangeaPluginKit
