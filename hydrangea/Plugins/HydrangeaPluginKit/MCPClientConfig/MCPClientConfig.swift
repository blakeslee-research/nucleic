import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// Renders a host's leased tool endpoint (``ToolEndpointLease``) into each agent client's MCP
/// configuration: Codex's `-c mcp_servers.<name>…` overrides, the TOML tables Grok reads from a project
/// file, and the `mcpServers` array an ACP agent receives in `session/new`.
///
/// Everything is rendered from the lease alone. The host server's name comes from
/// ``ToolEndpointLease/serverName`` and its bearer env var from ``ToolEndpointLease/tokenEnvVar``, so a
/// plugin never spells either. Values here are `Sendable` and pure: no file or process access.
public enum MCPClientConfig {
    /// Codex has no literal "disabled" value for an MCP server's per-call timeout. Pin it to the signed
    /// 32-bit maximum (about 68 years). The host's tools include human approvals and long-running
    /// commands whose lifetime the host and the user control, not the client's default timeout.
    public static let toolTimeoutSeconds = 2_147_483_647

    /// The variable-environment a client's launch carries, and anything worth telling the user about it.
    public struct HarnessEnvironment: Sendable, Equatable {
        public var env: [String: String]
        public var warnings: [String]
    }

    // MARK: - Harness environment

    /// The holder variables the workspace servers' launch wrappers read their secrets from, merged
    /// across `servers`. The environment is flat, so two servers wanting the same holder means one of
    /// them would hand its credential to the other's command: the first claim keeps the value, the
    /// second server is reported (by holder name, never by value) and starts without it.
    public static func harnessEnvironment(of servers: [AdvertisedServer]) -> HarnessEnvironment {
        var merge = HarnessEnvMerge()
        for server in servers {
            guard case .stdio(_, _, let env) = server.transport else { continue }
            merge.add(env, server: server.name)
        }
        return HarnessEnvironment(env: merge.env, warnings: merge.warnings)
    }

    // MARK: - Codex

    /// Global `codex` arguments and the environment the caller must merge into the `codex` process.
    public struct CodexArguments: Sendable, Equatable {
        public var args: [String]
        public var harnessEnv: [String: String]
        public var warnings: [String]
    }

    /// The `-c` overrides for the host's own server: streamable HTTP, authenticated by the bearer
    /// token read from the lease's ``ToolEndpointLease/tokenEnvVar`` (so it stays out of any config
    /// file), with the server's tools pre-approved. The host gates these tools itself, so the client's
    /// own review layer would only interfere. `tool_timeout_sec` is effectively unbounded because calls
    /// may wait on a person or a lengthy build.
    public static func codexHostServerArgs(_ lease: ToolEndpointLease) -> [String] {
        codexHostServerArgs(name: lease.serverName, url: lease.url, tokenEnvVar: lease.tokenEnvVar)
    }

    /// The same overrides for a host server named `name` at `url`, for a caller that has no lease.
    public static func codexHostServerArgs(name: String, url: String, tokenEnvVar: String) -> [String] {
        let key = codexServerKey(name)
        return [
            "-c", "\(key).url=\(tomlString(url))",
            "-c", "\(key).bearer_token_env_var=\(tomlString(tokenEnvVar))",
            "-c", "\(key).default_tools_approval_mode=\"approve\"",
            "-c", "\(key).tool_timeout_sec=\(toolTimeoutSeconds)",
        ]
    }

    /// Codex overrides for the lease's other servers: first the ones the host serves (pre-approved,
    /// authenticated with the lease's token), then the ones the agent launches in its workspace.
    ///
    /// A workspace server that carries secrets is launched through the host's wrapper, which reads each
    /// secret out of a holder variable (`harnessEnv`), because a `-c` override is argv and argv is
    /// world-readable. One without secrets is launched directly with Codex's native `cwd`. Codex's own
    /// approval path covers workspace servers; only `codex exec`, which has no approval channel,
    /// pre-approves them.
    public static func codexServerArgs(
        _ servers: [AdvertisedServer], tokenEnvVar: String, exec: Bool
    ) -> CodexArguments {
        var args: [String] = []
        var merge = HarnessEnvMerge()

        for server in servers {
            guard case .http(let url, _) = server.transport else { continue }
            let key = codexServerKey(server.name)
            args += [
                "-c", "\(key).url=\(tomlString(url))",
                "-c", "\(key).bearer_token_env_var=\(tomlString(tokenEnvVar))",
                "-c", "\(key).default_tools_approval_mode=\"approve\"",
                "-c", "\(key).tool_timeout_sec=\(toolTimeoutSeconds)",
            ]
        }

        for server in servers {
            guard case .stdio(let wrapperCommand, let wrapperArgs, let holderEnv) = server.transport
            else { continue }
            let key = codexServerKey(server.name)
            let wrapped = server.workspace?.secretsPresent ?? !holderEnv.isEmpty
            let command: String
            let commandArgs: [String]
            if wrapped || server.workspace == nil {
                command = wrapperCommand
                commandArgs = wrapperArgs
                merge.add(holderEnv, server: server.name)
            } else {
                command = server.workspace?.command ?? wrapperCommand
                commandArgs = server.workspace?.args ?? wrapperArgs
            }
            let renderedArgs = commandArgs.map { tomlString($0) }.joined(separator: ", ")
            // Literal env only. Secrets ride in `harnessEnv` and are dereferenced by the wrapper.
            let literalEnv = server.workspace?.env ?? [:]
            let renderedEnv = literalEnv.keys.sorted().map { envKey in
                "\(tomlString(envKey))=\(tomlString(literalEnv[envKey] ?? ""))"
            }.joined(separator: ", ")
            args += [
                "-c", "\(key).command=\(tomlString(command))",
                "-c", "\(key).args=[\(renderedArgs)]",
                "-c", "\(key).env={\(renderedEnv)}",
            ]
            if let cwd = server.workspace?.cwd, !wrapped {
                args += ["-c", "\(key).cwd=\(tomlString(cwd))"]
            }
            if exec {
                args += ["-c", "\(key).default_tools_approval_mode=\"approve\""]
            }
        }

        return CodexArguments(args: args, harnessEnv: merge.env, warnings: merge.warnings)
    }

    /// Codex overrides for a lease: optionally the host's own server, then its other servers.
    /// `workspaceServers: false` leaves out the servers the agent launches itself, for a host-placed run
    /// that only reaches the host's proxied servers.
    public static func codexArgs(
        _ lease: ToolEndpointLease, hostServer: Bool, workspaceServers: Bool = true, exec: Bool
    ) -> CodexArguments {
        let servers = lease.servers.filter { server in
            if case .stdio = server.transport { return workspaceServers }
            return true
        }
        var rendered = codexServerArgs(servers, tokenEnvVar: lease.tokenEnvVar, exec: exec)
        if hostServer { rendered.args = codexHostServerArgs(lease) + rendered.args }
        return rendered
    }

    /// A bare TOML key when the name is one, a quoted basic string otherwise. Codex parses the
    /// override's left-hand side as a dotted TOML key, so a dot, a space or a quote has to be quoted or
    /// it reads as further path components (or fails to parse).
    static func codexServerKey(_ name: String) -> String {
        "mcp_servers.\(tomlKey(name))"
    }

    // MARK: - Grok

    /// The MCP tables for a Grok project config file, without the markers the caller wraps them in.
    public struct GrokSections: Sendable, Equatable {
        public var sections: [String]
        public var harnessEnv: [String: String]
    }

    /// Grok has no CLI flag for MCP: it reads `[mcp_servers.<name>]` tables from a config file. A `url`
    /// key selects HTTP and `command` selects stdio. Grok has neither a `cwd` field nor a way to
    /// reference an environment variable, so a workspace server is launched through the host's wrapper
    /// and only its literal env is written; the holder variables ride in `harnessEnv`.
    ///
    /// The host's own server comes first, then the servers the host serves, then the workspace servers.
    /// A name is rendered once.
    public static func grokSections(
        serverName: String, serverURL: String, token: String, servers: [AdvertisedServer]
    ) -> GrokSections {
        var sections = [grokHTTPSection(name: serverName, url: serverURL, token: token)]
        var harnessEnv: [String: String] = [:]
        var seen = Set([serverName])
        for server in servers {
            guard case .http(let url, _) = server.transport, seen.insert(server.name).inserted
            else { continue }
            sections.append(grokHTTPSection(name: server.name, url: url, token: token))
        }
        for server in servers {
            guard case .stdio(let command, let args, let holderEnv) = server.transport,
                seen.insert(server.name).inserted
            else { continue }
            var lines = [
                "[mcp_servers.\(grokKey(server.name))]",
                "command = \(grokString(command))",
                "args = \(grokArray(args))",
            ]
            let literalEnv = server.workspace?.env ?? [:]
            if !literalEnv.isEmpty {
                let entries = literalEnv.keys.sorted().map {
                    "\(grokKey($0)) = \(grokString(literalEnv[$0] ?? ""))"
                }
                lines.append("env = { \(entries.joined(separator: ", ")) }")
            }
            lines.append("enabled = true")
            sections.append(lines.joined(separator: "\n"))
            harnessEnv.merge(holderEnv) { _, new in new }
        }
        return GrokSections(sections: sections, harnessEnv: harnessEnv)
    }

    /// The tables for a lease: its own server at the lease's URL, then everything the lease lists.
    public static func grokSections(_ lease: ToolEndpointLease) -> GrokSections {
        grokSections(
            serverName: lease.serverName, serverURL: lease.url, token: lease.token,
            servers: lease.servers)
    }

    /// Grok's flavor of a TOML basic string: only the escapes the format requires, with every other
    /// control character as `\uXXXX` (Codex's flavor, ``tomlString(_:)``, also uses the short forms).
    public static func grokString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    public static func grokKey(_ value: String) -> String {
        isBareKey(value) ? value : grokString(value)
    }

    public static func grokArray(_ values: [String]) -> String {
        "[" + values.map(grokString).joined(separator: ", ") + "]"
    }

    private static func isBareKey(_ value: String) -> Bool {
        !value.isEmpty
            && value.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 48 && scalar.value <= 57)
                    || (scalar.value >= 65 && scalar.value <= 90)
                    || (scalar.value >= 97 && scalar.value <= 122)
                    || scalar.value == 95
            }
    }

    private static func grokHTTPSection(name: String, url: String, token: String) -> String {
        let key = grokKey(name)
        return """
            [mcp_servers.\(key)]
            url = \(grokString(url))
            enabled = true

            [mcp_servers.\(key).headers]
            Authorization = \(grokString("Bearer \(token)"))
            """
    }

    // MARK: - ACP

    /// The host's own endpoint as an ACP agent connects to it.
    public struct Endpoint: Sendable, Equatable {
        public var name: String
        public var url: String
        public var token: String

        public init(name: String, url: String, token: String) {
            self.name = name
            self.url = url
            self.token = token
        }

        public init(_ lease: ToolEndpointLease) {
            self.init(name: lease.serverName, url: lease.url, token: lease.token)
        }
    }

    /// The `mcpServers` array for `session/new` and `session/load`: the host's own server and the
    /// servers it serves as HTTP entries (bearer header), and each workspace server as a command entry.
    /// ACP has no stdio `cwd` field and no way to reference a variable in an `env` value, so a
    /// workspace server is launched through the host's wrapper; only its literal env appears here, and
    /// the holder variables belong in the agent's own environment (``harnessEnvironment(of:)``).
    /// Without an `endpoint` only the workspace servers are rendered.
    public static func acpServers(endpoint: Endpoint?, servers: [AdvertisedServer]) -> JSONValue {
        var entries: [JSONValue] = []
        var seen: Set<String> = []
        func bearer(_ token: String) -> JSONValue {
            .array([.object(["name": .string("Authorization"), "value": .string("Bearer \(token)")])])
        }
        if let endpoint {
            entries.append(.object([
                "type": .string("http"), "name": .string(endpoint.name),
                "url": .string(endpoint.url), "headers": bearer(endpoint.token),
            ]))
            seen.insert(endpoint.name)
            for server in servers {
                guard case .http(let url, _) = server.transport,
                    seen.insert(server.name).inserted
                else { continue }
                entries.append(.object([
                    "type": .string("http"), "name": .string(server.name),
                    "url": .string(url), "headers": bearer(endpoint.token),
                ]))
            }
        }
        for server in servers {
            guard case .stdio(let command, let args, _) = server.transport,
                seen.insert(server.name).inserted
            else { continue }
            let literalEnv = server.workspace?.env ?? [:]
            let env = literalEnv.keys.sorted().map { key in
                JSONValue.object(["name": .string(key), "value": .string(literalEnv[key] ?? "")])
            }
            entries.append(.object([
                "name": .string(server.name), "command": .string(command),
                "args": .array(args.map(JSONValue.string)), "env": .array(env),
            ]))
        }
        return .array(entries)
    }

    /// The `mcpServers` array for a lease.
    public static func acpServers(_ lease: ToolEndpointLease) -> JSONValue {
        acpServers(endpoint: Endpoint(lease), servers: lease.servers)
    }

    // MARK: - TOML

    /// A TOML basic string. The values are loopback URLs, tokens and user-chosen command lines, so they
    /// are escaped rather than trusted: a surprising one can never break out of the quotes.
    public static func tomlString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x00...0x1F, 0x7F:
                out += String(format: "\\u%04X", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// A bare TOML key when the name is one (`[A-Za-z0-9_]+`), a quoted basic string otherwise.
    public static func tomlKey(_ value: String) -> String {
        isBareKey(value) ? value : tomlString(value)
    }

    public static func tomlArray(_ values: [String]) -> String {
        "[" + values.map(tomlString).joined(separator: ", ") + "]"
    }
}

/// Accumulates holder variables from several servers' launch wrappers. A holder claimed twice keeps
/// the first claimant's value and adds a warning that names the holder and the servers, never a value.
struct HarnessEnvMerge: Sendable {
    private(set) var env: [String: String] = [:]
    private(set) var warnings: [String] = []
    private var owners: [String: String] = [:]

    mutating func add(_ addition: [String: String], server: String) {
        for key in addition.keys.sorted() {
            if let owner = owners[key] {
                warnings.append(
                    owner == server
                        ? "Two MCP servers named '\(server)' both need harness environment variable '\(key)'. The first definition's value was kept, so the second starts without it — rename one of the two servers."
                        : "MCP server '\(server)' needs harness environment variable '\(key)', which MCP server '\(owner)' already uses. It was not overwritten, so '\(server)' starts without that value — rename one of the two servers.")
                continue
            }
            owners[key] = server
            env[key] = addition[key]
        }
    }
}
