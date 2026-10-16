// HydrangeaPluginKit: the code every agent plugin shares (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md,
// platform plan A2).
//
// A plugin is a backend (Claude, Codex, Grok, ACP) that reaches its host only through
// `HydrangeaRuntimeHost`. This module holds what two or more plugins need and no single plugin owns:
//
// - `JSONRPC/`: the line-framed JSON-RPC connection Codex app-server and ACP speak over stdio.
// - `Endpoint/`: the NIO control-socket listener (the Claude token proxy binds it; the host tool
//   endpoint reuses it later).
// - `MCPClientConfig/`: rendering a tool-endpoint lease into each client's MCP configuration.
// - `Spawn/`, `Gates/`, `Diagnostics/`: spawn supervision, native-gate helpers over the approvals and
//   edit-gate ports, and generic exit diagnosis text.
//
// Layering. This module depends on `HydrangeaRuntime` and `HydrangeaProtocol` (and, once the
// control-socket listener lands, swift-nio) and on nothing else: no mesh, no node, no Continuity, no
// Nucleic module. The purity gate (tools/hydrangea-purity) scans `hydrangea/Plugins` with the
// design's product-vocabulary stems plus the brand word, so a plugin cannot spell a host tool name,
// an interceptor environment name or an MCP server name; those arrive as data in the host's
// `ToolEndpointLease`.
//
// SwiftPM note. The monorepo root's `Plugins/` folder holds a build-tool plugin, so this directory
// is reached only through an explicit `path:` on an ordinary `.target`, and the targets here must
// never be `.plugin`s.
