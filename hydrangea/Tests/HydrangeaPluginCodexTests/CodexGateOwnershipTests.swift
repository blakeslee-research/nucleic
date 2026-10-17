import Testing

import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// `CodexGateOwnership`: the launch overrides that stop Codex's own review layer from shadowing
/// gates the host already owns. Codex's guardian is stable and ON by default and assesses
/// `mcp_tool_call`, so a containerized run's host-exec/VM/container calls came back as a bare failed
/// item — no result, no reason — which the model reported as not being "authorized". The host's own
/// spellings (server name, token variable) are pinned app-side.
@Suite struct CodexGateOwnershipTests {
    @Test func launchArgsDisableCodexReviewLayer() {
        #expect(CodexGateOwnership.launchArgs == ["-c", "features.guardian_approval=false"])
    }

    /// The host's server must be pre-approved and effectively unbounded: approval waits and
    /// host/VM/container calls may legitimately run beyond Codex's default MCP tool timeout.
    @Test func hostServerIsPreApprovedUnboundedAndPointedAtTheControlBridge() {
        let args = CodexGateOwnership.hostMCPArgs(
            serverName: "host", port: 8765, tokenEnvVar: "HOST_MCP_TOKEN")
        #expect(args == [
            "-c", "mcp_servers.host.url=\"http://127.0.0.1:8765/mcp\"",
            "-c", "mcp_servers.host.bearer_token_env_var=\"HOST_MCP_TOKEN\"",
            "-c", "mcp_servers.host.default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.host.tool_timeout_sec=2147483647",
        ])
        #expect(CodexGateOwnership.toolTimeoutSeconds == 2_147_483_647)
        // The token rides in an env var so it never lands in a config file on disk.
        #expect(!args.contains { $0.contains("bearer_token=") })
    }

    /// The other servers come from the lease as `AdvertisedServer`s: a host-served one goes through
    /// the authenticated proxy pre-approved; a workspace one keeps Codex's own approval path except
    /// under `codex exec`. Same expected strings as the app's `CodexMCPArgsTests`.
    @Test func leasedServersRenderTheSameOverridesTheAppPins() {
        let servers = [
            AdvertisedServer(
                name: "host-tools",
                transport: .http(
                    url: "http://127.0.0.1:43123/mcp/servers/host-tools", bearerEnv: nil),
                autoApprove: true),
            AdvertisedServer(
                name: "local",
                transport: .stdio(command: "server", args: [], env: [:]),
                workspace: WorkspaceServerLaunch(command: "server")),
        ]
        let appServer = CodexGateOwnership.mcpServerArgs(
            servers: servers, tokenEnvVar: "TOKEN\"NAME", exec: false)
        #expect(appServer.args == [
            "-c", "mcp_servers.\"host-tools\".url=\"http://127.0.0.1:43123/mcp/servers/host-tools\"",
            "-c", "mcp_servers.\"host-tools\".bearer_token_env_var=\"TOKEN\\\"NAME\"",
            "-c", "mcp_servers.\"host-tools\".default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.\"host-tools\".tool_timeout_sec=2147483647",
            "-c", "mcp_servers.local.command=\"server\"",
            "-c", "mcp_servers.local.args=[]",
            "-c", "mcp_servers.local.env={}",
        ])
        #expect(appServer.harnessEnv.isEmpty)
        #expect(appServer.warnings.isEmpty)

        let exec = CodexGateOwnership.mcpServerArgs(
            servers: servers, tokenEnvVar: "TOKEN\"NAME", exec: true)
        #expect(exec.args.suffix(2) == [
            "-c", "mcp_servers.local.default_tools_approval_mode=\"approve\"",
        ])
    }
}
