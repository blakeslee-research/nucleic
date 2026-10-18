import Foundation
import HydrangeaPluginCodex
import Testing

@testable import NucleicCore

@Suite("Codex MCP launch arguments") struct CodexMCPArgsTests {
    private func bridged(name: String = "host-tools") -> MCPBridgedServer {
        MCPBridgedServer(config: MCPServerConfig(
            id: "host-id",
            name: name,
            source: .nucleic,
            transport: .stdio(command: "unused", args: [], env: [:]),
            placement: .host))
    }

    @Test func bridgedServerUsesAuthenticatedProxyAndNucleicOwnedApproval() {
        let args = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(bridged: [bridged()]),
            port: 43123,
            tokenEnvVar: "TOKEN\"NAME",
            exec: false
        ).args

        #expect(args == [
            "-c", "mcp_servers.\"host-tools\".url=\"http://127.0.0.1:43123/mcp/servers/host-tools\"",
            "-c", "mcp_servers.\"host-tools\".bearer_token_env_var=\"TOKEN\\\"NAME\"",
            "-c", "mcp_servers.\"host-tools\".default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.\"host-tools\".tool_timeout_sec=2147483647",
        ])
    }

    @Test func containerLocalRendersEscapedCommandArgsEnvAndNativeCwd() {
        let local = MCPContainerServer(
            id: "local-id",
            name: "local_tools",
            command: "/opt/bin/server\"\\",
            args: ["plain", "line\nnext", "tab\tvalue", "control\u{7F}"],
            env: ["Z-KEY": "slash\\quote\"", "A_KEY": "line\rnext"],
            cwd: "/work/\"quoted\"\\tree")

        let args = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(containerLocal: [local]),
            port: 1,
            tokenEnvVar: "UNUSED",
            exec: false
        ).args

        #expect(args == [
            "-c", "mcp_servers.local_tools.command=\"/opt/bin/server\\\"\\\\\"",
            "-c", "mcp_servers.local_tools.args=[\"plain\", \"line\\nnext\", \"tab\\tvalue\", \"control\\u007F\"]",
            "-c", "mcp_servers.local_tools.env={\"A_KEY\"=\"line\\rnext\", \"Z-KEY\"=\"slash\\\\quote\\\"\"}",
            "-c", "mcp_servers.local_tools.cwd=\"/work/\\\"quoted\\\"\\\\tree\"",
        ])
        #expect(!args.contains { $0.contains("default_tools_approval_mode") })
    }

    @Test func execPreApprovesContainerLocalWhileAppServerUsesCodexDefault() {
        let local = MCPContainerServer(
            id: "local-id", name: "local", command: "server", approvalMode: .gated)
        let spec = MCPLaunchSpec(containerLocal: [local])

        let appServer = CodexGateOwnership.mcpServerArgs(
            spec: spec, port: 1, tokenEnvVar: "TOKEN", exec: false).args
        let exec = CodexGateOwnership.mcpServerArgs(
            spec: spec, port: 1, tokenEnvVar: "TOKEN", exec: true).args

        #expect(!appServer.contains { $0.contains("default_tools_approval_mode") })
        #expect(exec.suffix(2) == [
            "-c", "mcp_servers.local.default_tools_approval_mode=\"approve\"",
        ])
    }

    @Test func injectedServersFollowExternalResetAndNucleicServer() {
        let externalMCPArgs = ["-c", "mcp_servers={}"]
        let spec = MCPLaunchSpec(
            bridged: [bridged(name: "bridge")],
            containerLocal: [MCPContainerServer(id: "local-id", name: "local", command: "server")])
        let args = externalMCPArgs
            + CodexGateOwnership.launchArgs
            + CodexGateOwnership.nucleicMCPArgs(port: 8777)
            + CodexGateOwnership.mcpServerArgs(
                spec: spec, port: 8777, tokenEnvVar: CodexGateOwnership.tokenEnvVar, exec: false
            ).args

        let reset = args.firstIndex(of: "mcp_servers={}")
        let nucleic = args.firstIndex { $0.hasPrefix("mcp_servers.nucleic.url=") }
        let bridged = args.firstIndex { $0.hasPrefix("mcp_servers.bridge.url=") }
        let local = args.firstIndex { $0.hasPrefix("mcp_servers.local.command=") }
        #expect(reset != nil && nucleic != nil && bridged != nil && local != nil)
        #expect(reset! < nucleic!)
        #expect(nucleic! < bridged!)
        #expect(bridged! < local!)
    }

    /// 2.8 — the left-hand side of `-c` is a *dotted TOML key*, so a server name with a dot in it
    /// would otherwise read as two more path components and land under `mcp_servers.my.server`.
    @Test func serverNameOutsideBareKeyCharactersIsQuotedInEveryOverride() {
        let rendered = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(
                bridged: [bridged(name: "my.server")],
                containerLocal: [
                    MCPContainerServer(id: "local-id", name: "my.local", command: "server")
                ]),
            port: 9000,
            tokenEnvVar: "TOKEN",
            exec: false)

        let keys = rendered.args.filter { $0 != "-c" }.map { String($0.prefix(while: { $0 != "=" })) }
        #expect(keys.allSatisfy { $0.hasPrefix("mcp_servers.\"my.server\".")
            || $0.hasPrefix("mcp_servers.\"my.local\".") })
        #expect(!keys.contains { $0.hasPrefix("mcp_servers.my.") })
    }

    /// H1 — a resolved secret is never an argv token. It travels in the harness environment the
    /// caller merges into `codex`'s own environment, and the wrapper re-exports it before `exec`.
    @Test func secretsTravelInTheHarnessEnvironmentAndNeverInOverrides() {
        let local = MCPContainerServer(
            id: "local-id",
            name: "secretive",
            command: "/opt/bin/server",
            args: ["--flag"],
            env: ["PLAIN": "visible"],
            secretEnv: ["API_KEY": "s3cr3t-value"],
            cwd: "/work")

        let rendered = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(containerLocal: [local]),
            port: 1,
            tokenEnvVar: "TOKEN",
            exec: true)

        // The holder name ends in a hash of the server name (M4), so it is derived rather than
        // spelled out; what the test pins down is that exactly one holder carries the value.
        let holder = local.harnessSecretEnvPrefix + "_API_KEY"
        #expect(holder.hasPrefix("NUCLEIC_MCP_SECRET_SECRETIVE_"))
        #expect(!rendered.args.contains { $0.contains("s3cr3t-value") })
        #expect(rendered.harnessEnv == [holder: "s3cr3t-value"])
        #expect(rendered.warnings.isEmpty)
        // The wrapper replaces the command, so `cwd` rides in the script rather than in the native
        // key — and the override only ever names the holder variable.
        #expect(rendered.args.contains("mcp_servers.secretive.command=\"/bin/sh\""))
        #expect(rendered.args.contains { $0.contains(holder) })
        #expect(!rendered.args.contains { $0.hasPrefix("mcp_servers.secretive.cwd=") })
        #expect(rendered.args.contains("mcp_servers.secretive.env={\"PLAIN\"=\"visible\"}"))
    }

    /// 2.5 — with no control server there is no proxy endpoint and no bearer token, so the backends
    /// compose overrides from the container-local half of the spec alone. A bridged entry pointing at
    /// a server that does not exist would give the agent tools whose every call 404s.
    @Test func withoutAControlServerOnlyContainerLocalEntriesAreEmitted() {
        let spec = MCPLaunchSpec(
            bridged: [bridged(name: "host-tools")],
            containerLocal: [MCPContainerServer(id: "local-id", name: "local", command: "server")])

        // Exactly what CodexExecBackend / CodexAppServerBackend emit on the `else if` branch.
        let rendered = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(containerLocal: spec.containerLocal),
            port: WorkspaceGuestContract.nucleicControl.bridgePort,
            tokenEnvVar: CodexGateOwnership.tokenEnvVar,
            exec: true)

        #expect(!rendered.args.contains { $0.contains("host-tools") })
        #expect(!rendered.args.contains { $0.contains("/mcp/servers/") })
        #expect(!rendered.args.contains { $0.contains("bearer_token_env_var") })
        #expect(!rendered.args.contains { $0.contains(CodexGateOwnership.tokenEnvVar) })
        #expect(rendered.harnessEnv.isEmpty)
        #expect(rendered.args.contains("mcp_servers.local.command=\"server\""))
    }

    /// M4 — two servers whose names fold to the same shell identifier used to quietly share one
    /// harness variable, so whichever the loop reached last handed its credential to both commands.
    /// The holders are distinct now; a genuine clash (the same server added twice under different
    /// definitions) is reported rather than silently resolved by iteration order.
    @Test func collidingServerNamesGetDistinctHarnessHoldersAndACollisionIsReported() {
        let first = MCPContainerServer(
            id: "a", name: "github-api", command: "/opt/a", secretEnv: ["TOKEN": "value-a"])
        let second = MCPContainerServer(
            id: "b", name: "github_api", command: "/opt/b", secretEnv: ["TOKEN": "value-b"])

        let rendered = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(containerLocal: [first, second]),
            port: 1, tokenEnvVar: "TOKEN", exec: true)

        #expect(rendered.warnings.isEmpty)
        #expect(rendered.harnessEnv.count == 2)
        #expect(rendered.harnessEnv[first.harnessSecretEnvPrefix + "_TOKEN"] == "value-a")
        #expect(rendered.harnessEnv[second.harnessSecretEnvPrefix + "_TOKEN"] == "value-b")
        #expect(!rendered.args.contains { $0.contains("value-a") || $0.contains("value-b") })

        // Same name twice: one holder, and the caller is told rather than left to guess which value
        // the server it launches will see.
        let duplicate = CodexGateOwnership.mcpServerArgs(
            spec: MCPLaunchSpec(containerLocal: [
                first,
                MCPContainerServer(
                    id: "c", name: "github-api", command: "/opt/c",
                    secretEnv: ["TOKEN": "value-c"]),
            ]),
            port: 1, tokenEnvVar: "TOKEN", exec: true)

        #expect(duplicate.harnessEnv == [first.harnessSecretEnvPrefix + "_TOKEN": "value-a"])
        #expect(duplicate.warnings.count == 1)
        let warning = duplicate.warnings.first
        #expect(warning?.contains(first.harnessSecretEnvPrefix + "_TOKEN") == true)
        // The warning names the collision, never the values in it.
        #expect(warning?.contains("value-a") == false)
        #expect(warning?.contains("value-c") == false)
    }

    @Test func bridgedApprovalIdentityIsAutoAllowedButContainerLocalIsNot() {
        func request(connector: String, tool: String) -> JSONRPCConnection.InboundRequest {
            JSONRPCConnection.InboundRequest(
                id: .string("1"),
                method: "permissions/requestApproval",
                params: .object(["permissions": .array([.object([
                    "mcpToolCall": .object([
                        "connectorName": .string(connector),
                        "toolName": .string(tool),
                    ])
                ])])]))
        }

        let bridgedNames: Set<String> = ["host-tools"]
        #expect(CodexAppServerBackend.concernsNucleicMCP(
            request(connector: "host-tools", tool: "mcp__host-tools__write"),
            bridgedServerNames: bridgedNames))
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(connector: "local", tool: "mcp__local__write"),
            bridgedServerNames: bridgedNames))
    }

    /// M4 — a short server name is a word that appears in ordinary prose, so a *free-form* field
    /// (`toolTitle`) only counts when it carries the unambiguous qualified prefix. A server named
    /// `git` must not make every `git: push` title skip its approval, while the machine-written
    /// tool-identity field still matches the bare `<name>__` form Codex sometimes reports.
    @Test func shortServerNameDoesNotSwallowUnrelatedTitles() {
        func request(_ fields: [String: String]) -> JSONRPCConnection.InboundRequest {
            JSONRPCConnection.InboundRequest(
                id: .string("1"),
                method: "permissions/requestApproval",
                params: .object(["permissions": .array([
                    .object(fields.mapValues(JSONValue.string))
                ])]))
        }

        let names: Set<String> = ["git"]
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(["toolTitle": "git: push"]), bridgedServerNames: names))
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(["toolTitle": "git.push"]), bridgedServerNames: names))
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(["toolName": "git.push"]), bridgedServerNames: names))
        // A bare server name on a generic key is not an identity either.
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(["name": "git"]), bridgedServerNames: names))
        #expect(CodexAppServerBackend.concernsNucleicMCP(
            request(["toolName": "git__push"]), bridgedServerNames: names))
        #expect(CodexAppServerBackend.concernsNucleicMCP(
            request(["toolTitle": "mcp__git__push"]), bridgedServerNames: names))
        // The server field is exact equality, so a near-miss name does not match.
        #expect(!CodexAppServerBackend.concernsNucleicMCP(
            request(["serverName": "github"]), bridgedServerNames: names))
        #expect(CodexAppServerBackend.concernsNucleicMCP(
            request(["serverName": "git"]), bridgedServerNames: names))
    }
}
