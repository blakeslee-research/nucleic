import Foundation

/// Launch overrides that hand gate ownership to Nucleic for a *containerized* Codex run, so Codex's
/// own approval/review layer stops shadowing gates Nucleic already owns.
///
/// Codex ships a "guardian" review layer (`features.guardian_approval`, **stable and ON by default**
/// — validated against codex-cli 0.146.0) that assesses actions including `mcp_tool_call`, and can
/// deny one outright or demand a permission grant over `permissions/requestApproval`. Nucleic's own
/// MCP tools (`host_exec`, the VM tools, `linux_container`, …) are already gated by
/// `ApprovalCoordinator` and Nucleic's UI, so for them that layer is pure interference: it fails
/// closed under `codex exec --ask-for-approval never` (no channel can grant it), and the tool comes
/// back as a bare failed `mcp_tool_call` item — no result, no reason — which the model reports to the
/// user as not being "authorized". Turning it off makes Nucleic the single gate, matching how the
/// Claude backend runs. No permission is bypassed: every tool still passes Nucleic's own gate.
///
/// Deliberately scoped to containerized runs. On a *host* run Codex's native command/file approvals
/// are not interference — they are the seam Nucleic gates commands through (`interactiveApprovals`),
/// and the container is anyway the isolation boundary that makes trusting our own gate reasonable.
public enum CodexGateOwnership {
    /// The env var carrying the per-session MCP bearer token, so it stays out of any config file.
    public static let tokenEnvVar = "NUCLEIC_MCP_TOKEN"

    /// Codex has no literal "disabled" value for an MCP server's per-call timeout. Pin it to the
    /// signed 32-bit maximum (about 68 years), the same effectively-unbounded value Nucleic uses
    /// for Claude's `MCP_TOOL_TIMEOUT`. Nucleic-owned tools include human approvals and long-running
    /// host/VM/container commands; their lifetime is controlled by Nucleic and the user, not by the
    /// agent client's default timeout.
    public static let toolTimeoutSeconds = 2_147_483_647

    /// Global `codex` args (before the `exec`/`app-server` subcommand) that strip Codex's review
    /// layer for a containerized run. `-c features.<name>=<bool>` is Codex's documented feature
    /// override (the same thing `--disable <FEATURE>` writes).
    public static let launchArgs: [String] = ["-c", "features.guardian_approval=false"]

    /// Global `codex` args pointing Codex at Nucleic's per-container MCP endpoint: streamable HTTP
    /// over the in-guest control bridge, authenticated by the bearer token read from
    /// ``tokenEnvVar``, with the server's tools pre-approved.
    ///
    /// `default_tools_approval_mode` (`auto | prompt | writes | approve`) defaults to `auto`, which
    /// routes every call on this server back through the approval layer above — the second half of
    /// the same interference, and the half that survives even when the guardian is off. `approve`
    /// pre-approves the `nucleic` server specifically; nothing else is affected. `tool_timeout_sec`
    /// is effectively unbounded because these calls may legitimately wait on a person or a lengthy
    /// build; the tool implementations retain their own operation-specific bounds where needed.
    public static func nucleicMCPArgs(port: UInt16) -> [String] {
        [
            "-c", "mcp_servers.nucleic.url=\"http://127.0.0.1:\(port)/mcp\"",
            "-c", "mcp_servers.nucleic.bearer_token_env_var=\"\(tokenEnvVar)\"",
            "-c", "mcp_servers.nucleic.default_tools_approval_mode=\"approve\"",
            "-c", "mcp_servers.nucleic.tool_timeout_sec=\(toolTimeoutSeconds)",
        ]
    }

    /// Codex config overrides for user MCP servers resolved for this run.
    ///
    /// Host-placed servers are exposed through Nucleic's authenticated loopback proxy. Because the
    /// proxy already applies the server's Nucleic approval policy, Codex must pre-approve that MCP
    /// server and leave the approval decision to Nucleic. Container-local stdio servers remain on
    /// Codex's ordinary app-server approval path; only `codex exec`, which has no approval channel,
    /// pre-approves them to match that backend's existing bypass posture.
    ///
    /// Returns the `-c` overrides *and* the environment the caller must merge into the `codex` child
    /// process: a container-local server carrying resolved secrets is launched through a `/bin/sh -c`
    /// wrapper that reads each secret out of a prefixed harness variable, because a `-c` override is
    /// argv and argv is world-readable.
    ///
    /// `warnings` reports any harness variable two servers both wanted. That is a collision the
    /// caller cannot paper over: the harness environment is flat, so one of the two servers has to go
    /// without its credential, and which one it is must not depend on iteration order.
    public static func mcpServerArgs(
        spec: MCPLaunchSpec,
        port: UInt16,
        tokenEnvVar: String,
        exec: Bool
    ) -> (args: [String], harnessEnv: [String: String], warnings: [String]) {
        var result: [String] = []
        var harnessMerge = MCPHarnessEnvMerge()

        for server in spec.bridged {
            let key = mcpServerKey(server.name)
            let url = "http://127.0.0.1:\(port)\(MCPLaunchSpec.bridgedPath(for: server.name))"
            result += [
                "-c", "\(key).url=\(tomlString(url))",
                "-c", "\(key).bearer_token_env_var=\(tomlString(tokenEnvVar))",
                "-c", "\(key).default_tools_approval_mode=\"approve\"",
                "-c", "\(key).tool_timeout_sec=\(toolTimeoutSeconds)",
            ]
        }

        for server in spec.containerLocal {
            let key = mcpServerKey(server.name)
            // Only a server with resolved secrets needs the wrapper. Codex has a native `cwd` key,
            // so there is nothing to gain from wrapping a plain server — and the wrapper's `exec`
            // line would only make the rendered argv harder to read.
            let wrapped = !server.secretEnv.isEmpty
            let launch: (command: String, args: [String], harnessEnv: [String: String]) = wrapped
                ? server.harnessLaunch()
                : (server.command, server.args, [:])
            harnessMerge.add(launch.harnessEnv, server: server.name)
            let renderedArgs = launch.args.map { tomlString($0) }.joined(separator: ", ")
            // Literal env only. `secretEnv` rides in `harnessEnv` and is dereferenced by the
            // wrapper inside the container.
            let renderedEnv = server.env.keys.sorted().map { envKey in
                "\(tomlString(envKey))=\(tomlString(server.env[envKey] ?? ""))"
            }.joined(separator: ", ")
            result += [
                "-c", "\(key).command=\(tomlString(launch.command))",
                "-c", "\(key).args=[\(renderedArgs)]",
                "-c", "\(key).env={\(renderedEnv)}",
            ]
            if let cwd = server.cwd, !wrapped {
                result += ["-c", "\(key).cwd=\(tomlString(cwd))"]
            }
            if exec {
                result += ["-c", "\(key).default_tools_approval_mode=\"approve\""]
            }
        }

        return (result, harnessMerge.env, harnessMerge.warnings)
    }

    /// A bare TOML key when the name is one, a quoted basic string otherwise. Codex parses the
    /// override's left-hand side as a dotted TOML key, so anything outside `[A-Za-z0-9_]` — a dot,
    /// a space, a quote — has to be quoted or it reads as further path components (or fails to
    /// parse). Mirrors `GrokMCPConfig.tomlKey`.
    private static func mcpServerKey(_ name: String) -> String {
        let isBareKey = !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 95
        }
        return "mcp_servers.\(isBareKey ? name : tomlString(name))"
    }

    /// Render a TOML basic string suitable for a `codex -c key=<value>` override.
    private static func tomlString(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x08: result += "\\b"
            case 0x09: result += "\\t"
            case 0x0A: result += "\\n"
            case 0x0C: result += "\\f"
            case 0x0D: result += "\\r"
            case 0x22: result += "\\\""
            case 0x5C: result += "\\\\"
            case 0x00...0x1F, 0x7F:
                result += String(format: "\\u%04X", scalar.value)
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        result += "\""
        return result
    }
}
