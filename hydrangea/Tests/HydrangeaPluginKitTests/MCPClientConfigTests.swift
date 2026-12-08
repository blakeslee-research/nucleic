import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// The kit renders a leased endpoint into Codex's `-c` overrides, Grok's project-file tables and ACP's
/// `mcpServers` array. The expectations are the bytes the app-side goldens (`CodexMCPArgsTests`,
/// `GrokMCPConfigTests`, `ACPMCPServersTests`) pin, so the move into the kit changes no output.
@Suite("MCPClientConfig") struct MCPClientConfigTests {
    static let wrapper = "/bin/sh"

    static func bridged(_ name: String, port: Int = 43123) -> AdvertisedServer {
        AdvertisedServer(
            name: name,
            transport: .http(url: "http://127.0.0.1:\(port)/mcp/servers/\(name)", bearerEnv: nil),
            autoApprove: true)
    }

    static func lease(
        servers: [AdvertisedServer] = [], serverName: String = "host", tokenEnvVar: String = "HOST_TOKEN",
        port: Int = 43123
    ) -> ToolEndpointLease {
        ToolEndpointLease(
            token: "tok-1", url: "http://127.0.0.1:\(port)/mcp", mcpConfigJSON: "{}", tools: [],
            serverName: serverName, tokenEnvVar: tokenEnvVar, servers: servers)
    }

    // MARK: Codex

    @Test func codexWorkspaceServerRendersEscapedCommandArgsEnvAndNativeCwd() {
        let local = AdvertisedServer(
            name: "local_tools", transport: .stdio(command: Self.wrapper, args: ["-c", "wrapped"], env: [:]),
            workspace: WorkspaceServerLaunch(
                command: "/opt/bin/server\"\\",
                args: ["plain", "line\nnext", "tab\tvalue", "control\u{7F}"],
                cwd: "/work/\"quoted\"\\tree",
                env: ["Z-KEY": "slash\\quote\"", "A_KEY": "line\rnext"]))
        let args = MCPClientConfig.codexServerArgs([local], tokenEnvVar: "UNUSED", exec: false).args
        #expect(args == [
            "-c", "mcp_servers.local_tools.command=\"/opt/bin/server\\\"\\\\\"",
            "-c", "mcp_servers.local_tools.args=[\"plain\", \"line\\nnext\", \"tab\\tvalue\", \"control\\u007F\"]",
            "-c", "mcp_servers.local_tools.env={\"A_KEY\"=\"line\\rnext\", \"Z-KEY\"=\"slash\\\\quote\\\"\"}",
            "-c", "mcp_servers.local_tools.cwd=\"/work/\\\"quoted\\\"\\\\tree\"",
        ])
    }

    @Test func secretsTravelInTheHarnessEnvironmentAndNeverInOverrides() {
        let holder = "HOLDER_SECRETIVE_API_KEY"
        let secretive = AdvertisedServer(
            name: "secretive",
            transport: .stdio(command: "/bin/sh", args: ["-c", "export API_KEY=\"$\(holder)\"\nexec '/opt/bin/server'"],
                env: [holder: "s3cr3t-value"]),
            workspace: WorkspaceServerLaunch(
                command: "/opt/bin/server", args: ["--flag"], cwd: "/work", env: ["PLAIN": "visible"],
                secretsPresent: true))
        let rendered = MCPClientConfig.codexServerArgs([secretive], tokenEnvVar: "TOKEN", exec: true)
        #expect(!rendered.args.contains { $0.contains("s3cr3t-value") })
        #expect(rendered.harnessEnv == [holder: "s3cr3t-value"])
        #expect(rendered.warnings.isEmpty)
        // The wrapper replaces the command, so `cwd` rides in its script and not in the native key.
        #expect(rendered.args.contains("mcp_servers.secretive.command=\"/bin/sh\""))
        #expect(rendered.args.contains { $0.contains(holder) })
        #expect(!rendered.args.contains { $0.hasPrefix("mcp_servers.secretive.cwd=") })
        #expect(rendered.args.contains("mcp_servers.secretive.env={\"PLAIN\"=\"visible\"}"))
    }

    // MARK: Grok

    // MARK: ACP

}
