// `ContainerSpec`, `ProcessHandle`, `StdinMode` and the workspace values the exec port names moved
// down into HydrangeaWorkspaces (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1.1, slice W1).
// Re-exported here so every importer of HydrangeaRuntime, and every file of this module, sees them
// unchanged.
@_exported import HydrangeaWorkspaces

/// The guest-side half of the container control plane. These bytes are baked into published sandbox
/// images, so they are the embedding product's guest contract rather than SDK vocabulary: they stay
/// here, outside the brand-gated workspace target, until slice D2 replaces them with
/// `WorkspaceGuestContract` values the host supplies (C1 plan §1.8).
extension ContainerSpec {
    /// Fixed in-guest path the relayed control socket appears at; the in-container control bridge
    /// forwards to it. Paired with ``controlSocketHostPath`` on the host side.
    public static let controlSocketGuestPath = "/run/nucleic/control.sock"

    /// Fixed in-guest loopback port the control bridge listens on. The agent's MCP client and the
    /// git/gh/command interceptor shims target `http://127.0.0.1:<this>` (loopback, inside the VM
    /// netns — invisible to the host); the bridge forwards to ``controlSocketGuestPath``. Must match
    /// the default in `containers/nucleic-sandbox/control-bridge.js`.
    public static let controlBridgePort: UInt16 = 9099

    /// Fixed in-guest path the relayed proxy socket appears at; the bridge forwards to it. Paired
    /// with ``proxySocketHostPath`` on the host side.
    public static let proxySocketGuestPath = "/run/nucleic/proxy.sock"

    /// Fixed in-guest loopback port the bridge exposes for the token proxy (distinct from
    /// ``controlBridgePort``). `ANTHROPIC_BASE_URL` points `claude` at `http://127.0.0.1:<this>`.
    /// Must match the `NUCLEIC_PROXY_BRIDGE_PORT` default in `control-bridge.js`.
    public static let proxyBridgePort: UInt16 = 9098
}
