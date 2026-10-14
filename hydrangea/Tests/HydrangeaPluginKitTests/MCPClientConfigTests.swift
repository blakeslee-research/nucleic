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

    @Test func codexHostServerReadsTheLeaseNamesAndPreApprovesIt() {
        let args = MCPClientConfig.codexHostServerArgs(Self.lease(port: 8777))
        #expect(args == [
            "-c", "mcp_servers.host.url=\"http://127.0.0.1:8777/mcp\"",
            "-c", "mcp_servers.host.bearer_token_env_var=\"HOST_TOKEN\"",
            "-c", "mcp_servers.host.default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.host.tool_timeout_sec=2147483647",
        ])
    }

    @Test func codexBridgedServerUsesTheProxyAndHostOwnedApproval() {
        let args = MCPClientConfig.codexServerArgs(
            [Self.bridged("host-tools")], tokenEnvVar: "TOKEN\"NAME", exec: false
        ).args
        #expect(args == [
            "-c", "mcp_servers.\"host-tools\".url=\"http://127.0.0.1:43123/mcp/servers/host-tools\"",
            "-c", "mcp_servers.\"host-tools\".bearer_token_env_var=\"TOKEN\\\"NAME\"",
            "-c", "mcp_servers.\"host-tools\".default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.\"host-tools\".tool_timeout_sec=2147483647",
        ])
    }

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

    @Test func execPreApprovesWorkspaceServersWhileAppServerUsesTheClientDefault() {
        let local = AdvertisedServer(
            name: "local", transport: .stdio(command: "server", args: [], env: [:]),
            workspace: WorkspaceServerLaunch(command: "server"))
        let appServer = MCPClientConfig.codexServerArgs([local], tokenEnvVar: "T", exec: false).args
        let exec = MCPClientConfig.codexServerArgs([local], tokenEnvVar: "T", exec: true).args
        #expect(!appServer.contains { $0.contains("default_tools_approval_mode") })
        #expect(exec.suffix(2) == ["-c", "mcp_servers.local.default_tools_approval_mode=\"approve\""])
    }

    @Test func codexHostServerComesBeforeBridgedAndWorkspaceServers() {
        let local = AdvertisedServer(
            name: "local", transport: .stdio(command: "server", args: [], env: [:]),
            workspace: WorkspaceServerLaunch(command: "server"))
        let lease = Self.lease(servers: [local, Self.bridged("bridge")])
        let args = ["-c", "mcp_servers={}"] + MCPClientConfig.codexArgs(
            lease, hostServer: true, exec: false).args
        let reset = args.firstIndex(of: "mcp_servers={}")
        let host = args.firstIndex { $0.hasPrefix("mcp_servers.host.url=") }
        let bridged = args.firstIndex { $0.hasPrefix("mcp_servers.bridge.url=") }
        let workspace = args.firstIndex { $0.hasPrefix("mcp_servers.local.command=") }
        #expect(reset != nil && host != nil && bridged != nil && workspace != nil)
        #expect(reset! < host!)
        #expect(host! < bridged!)
        // Servers the host serves come before the ones the agent launches, whatever the lease order.
        #expect(bridged! < workspace!)
    }

    @Test func hostPlacedRunLeavesOutWorkspaceServersAndTheHostServer() {
        let local = AdvertisedServer(
            name: "local", transport: .stdio(command: "server", args: [], env: [:]),
            workspace: WorkspaceServerLaunch(command: "server"))
        let rendered = MCPClientConfig.codexArgs(
            Self.lease(servers: [Self.bridged("bridge"), local]), hostServer: false,
            workspaceServers: false, exec: true)
        #expect(!rendered.args.contains { $0.contains("mcp_servers.host.") })
        #expect(!rendered.args.contains { $0.contains("local") })
        #expect(rendered.args.contains { $0.hasPrefix("mcp_servers.bridge.url=") })
    }

    @Test func codexQuotesServerNamesOutsideBareKeyCharacters() {
        let local = AdvertisedServer(
            name: "my.local", transport: .stdio(command: "server", args: [], env: [:]),
            workspace: WorkspaceServerLaunch(command: "server"))
        let rendered = MCPClientConfig.codexServerArgs(
            [Self.bridged("my.server"), local], tokenEnvVar: "TOKEN", exec: false)
        let keys = rendered.args.filter { $0 != "-c" }.map { String($0.prefix(while: { $0 != "=" })) }
        #expect(keys.allSatisfy {
            $0.hasPrefix("mcp_servers.\"my.server\".") || $0.hasPrefix("mcp_servers.\"my.local\".")
        })
        #expect(!keys.contains { $0.hasPrefix("mcp_servers.my.") })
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

    @Test func aHolderTwoServersClaimKeepsTheFirstValueAndWarnsWithoutValues() {
        func server(_ name: String, _ value: String) -> AdvertisedServer {
            AdvertisedServer(
                name: name, transport: .stdio(command: "/bin/sh", args: [], env: ["HOLDER_TOKEN": value]),
                workspace: WorkspaceServerLaunch(command: "x", secretsPresent: true))
        }
        let rendered = MCPClientConfig.codexServerArgs(
            [server("a", "value-a"), server("b", "value-b")], tokenEnvVar: "T", exec: true)
        #expect(rendered.harnessEnv == ["HOLDER_TOKEN": "value-a"])
        #expect(rendered.warnings.count == 1)
        #expect(rendered.warnings[0].contains("HOLDER_TOKEN"))
        #expect(!rendered.warnings[0].contains("value-a"))
        #expect(!rendered.warnings[0].contains("value-b"))
        let viaHelper = MCPClientConfig.harnessEnvironment(of: [server("a", "value-a"), server("b", "value-b")])
        #expect(viaHelper.env == ["HOLDER_TOKEN": "value-a"])
        #expect(viaHelper.warnings == rendered.warnings)
    }

    // MARK: Grok

    @Test func grokWritesTheHostTableAndBridgedAndWorkspaceServers() {
        let local = AdvertisedServer(
            name: "local-db",
            transport: .stdio(command: "/bin/sh", args: ["-c", "cd '/repo/a path' || exit 127\nexec '/opt/tool\"bin'"], env: [:]),
            workspace: WorkspaceServerLaunch(
                command: "/opt/tool\"bin", cwd: "/repo/a path",
                env: ["TOKEN-VALUE": "secret\"value", "PLAIN": "a\\b"]))
        let plain = AdvertisedServer(
            name: "plain_local", transport: .stdio(command: "/usr/bin/plain", args: ["--stdio"], env: [:]),
            workspace: WorkspaceServerLaunch(command: "/usr/bin/plain", args: ["--stdio"]))
        let rendered = MCPClientConfig.grokSections(
            serverName: "host", serverURL: "http://127.0.0.1:8123/mcp", token: "tok\"en",
            servers: [Self.bridged("team-tools", port: 8123), local, plain])
        let toml = rendered.sections.joined(separator: "\n")

        #expect(rendered.sections[0] == """
            [mcp_servers.host]
            url = "http://127.0.0.1:8123/mcp"
            enabled = true

            [mcp_servers.host.headers]
            Authorization = "Bearer tok\\"en"
            """)
        #expect(toml.contains(#"[mcp_servers."team-tools"]"#))
        #expect(toml.contains(#"url = "http://127.0.0.1:8123/mcp/servers/team-tools""#))
        #expect(toml.contains(#"Authorization = "Bearer tok\"en""#))
        #expect(toml.contains(#"[mcp_servers."local-db"]"#))
        #expect(toml.contains(#"command = "/bin/sh""#))
        #expect(toml.contains(#"env = { PLAIN = "a\\b", "TOKEN-VALUE" = "secret\"value" }"#))
        #expect(toml.contains("[mcp_servers.plain_local]"))
        #expect(toml.contains(#"args = ["--stdio"]"#))
        #expect(rendered.harnessEnv.isEmpty)
    }

    @Test func grokRendersAServerNameOnceAndSkipsTheHostName() {
        let rendered = MCPClientConfig.grokSections(
            serverName: "host", serverURL: "http://127.0.0.1:1/mcp", token: "t",
            servers: [Self.bridged("host"), Self.bridged("dup"), Self.bridged("dup")])
        #expect(rendered.sections.count == 2)
        #expect(rendered.sections[1].hasPrefix("[mcp_servers.dup]"))
    }

    @Test func grokAndCodexEscapeControlCharactersTheirOwnWay() {
        #expect(MCPClientConfig.grokString("a\u{08}b") == "\"a\\u0008b\"")
        #expect(MCPClientConfig.tomlString("a\u{08}b") == "\"a\\bb\"")
        #expect(MCPClientConfig.grokString(#"a"b\c"#) == #""a\"b\\c""#)
        #expect(MCPClientConfig.grokKey("plain_key") == "plain_key")
        #expect(MCPClientConfig.grokKey("needs-quotes") == #""needs-quotes""#)
    }

    // MARK: ACP

    @Test func acpDescribesTheHostBridgedAndWorkspaceServers() throws {
        let local = AdvertisedServer(
            name: "local-db",
            transport: .stdio(command: "/usr/bin/local-mcp", args: ["--stdio", "two words"], env: [:]),
            workspace: WorkspaceServerLaunch(
                command: "/usr/bin/local-mcp", args: ["--stdio", "two words"], env: ["TOKEN": "secret"]))
        let value = MCPClientConfig.acpServers(
            endpoint: .init(name: "host", url: "http://127.0.0.1:9099/mcp", token: "token"),
            servers: [Self.bridged("team-tools", port: 9099), local])
        let entries = try #require(value.arrayValue)
        let byName = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry["name"]?.stringValue.map { ($0, entry) }
        })
        #expect(Set(byName.keys) == ["host", "team-tools", "local-db"])
        #expect(byName["host"]?["type"]?.stringValue == "http")
        #expect(byName["host"]?["url"]?.stringValue == "http://127.0.0.1:9099/mcp")
        #expect(byName["host"]?["headers"]?.arrayValue?.first?["value"]?.stringValue == "Bearer token")
        #expect(byName["team-tools"]?["url"]?.stringValue == "http://127.0.0.1:9099/mcp/servers/team-tools")
        #expect(byName["team-tools"]?["headers"]?.arrayValue?.first?["value"]?.stringValue == "Bearer token")
        #expect(byName["local-db"]?["type"] == nil)
        #expect(byName["local-db"]?["command"]?.stringValue == "/usr/bin/local-mcp")
        #expect(byName["local-db"]?["args"]?.arrayValue?.compactMap(\.stringValue) == ["--stdio", "two words"])
        let env = byName["local-db"]?["env"]?.arrayValue?.first
        #expect(env?["name"]?.stringValue == "TOKEN")
        #expect(env?["value"]?.stringValue == "secret")
    }

    @Test func acpWithoutAnEndpointKeepsOnlyWorkspaceServers() throws {
        let local = AdvertisedServer(
            name: "local", transport: .stdio(command: "local-mcp", args: [], env: [:]),
            workspace: WorkspaceServerLaunch(command: "local-mcp"))
        let entries = try #require(
            MCPClientConfig.acpServers(endpoint: nil, servers: [Self.bridged("x"), local]).arrayValue)
        #expect(entries.count == 1)
        #expect(entries[0]["name"]?.stringValue == "local")
    }

    @Test func acpLeaseOverloadUsesTheLeasesServerNameUrlAndToken() throws {
        let entries = try #require(MCPClientConfig.acpServers(Self.lease(port: 5)).arrayValue)
        #expect(entries.count == 1)
        #expect(entries[0]["name"]?.stringValue == "host")
        #expect(entries[0]["url"]?.stringValue == "http://127.0.0.1:5/mcp")
    }
}
