// HydrangeaToolServer: the SDK's generic MCP tool-endpoint server (platform plan D1,
// hydrangea/docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md; owner decision 2026-10-09 on the tool endpoint).
//
// A host that runs agent plugins needs an endpoint their MCP clients reach for the host's tools and
// gates. This module is that endpoint, with no product code in it:
//
// - `Server/`: `ToolEndpointServer`, the `HydrangeaToolEndpointPort` itself. Streamable-HTTP MCP
//   (JSON-RPC over POST, SSE for calls that can block) on loopback TCP and on Unix sockets, every
//   listener multiplexed by the lease's bearer token. A lease binds a token to one session and its
//   callbacks; release revokes it.
// - `Tools/`: the registry the host fills (`HostTool`). The SDK provides exactly one tool, the
//   permission prompt (`approve`), served only when the plugin hands a `permissionPrompt` callback.
//   Every other tool is the host's, and arrives in `lease.tools` as data.
// - `Approvals/`: the approval round-trip: an in-memory broker, the permission-prompt bridge a
//   plugin's callback can be built from, and the gate the server runs before an approval-gated host
//   tool.
// - `Binding/`: the `WorkspaceEndpointBinder` over the server, so a workspace's relayed control
//   socket lands on the same token-multiplexed endpoint.
// - `Lease/`: the lease's canonical JSON (the golden corpus `hydrangea/fixtures/tool-endpoint-lease/v1`
//   and a daemon's control API both read it) and the MCP client config document.
//
// Layering: HydrangeaRuntime (the port and its DTOs), HydrangeaWorkspaces (the binder protocol),
// HydrangeaProtocol, and HydrangeaPluginKit for the shared NIO control-socket listener. No mesh, no
// node. The MCP server name, the token env var and the implementation name are host-supplied
// (`ToolServerIdentity`); this module never spells a product's.
