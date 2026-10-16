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
// token proxy and the approval server compile unchanged; dropped in P9e with the plugin re-exports.
@_exported import HydrangeaPluginKit
// The Codex plugin (A2 P9a): its decoders, decision mapping, step boundary and gate overrides moved
// there while the two backends stay here. Temporary, like the kit's; dropped in P9e.
@_exported import HydrangeaPluginCodex
// The ACP (P9c) and Grok Build (P9b) plugins: decoders, mapping, handshake/command-line rendering
// and the Grok config writers moved there while the backends stay here. Temporary; dropped in P9e.
@_exported import HydrangeaPluginACP
@_exported import HydrangeaPluginGrok
