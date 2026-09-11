import Foundation

/// Per-turn MCP entries in the worktree's `.grok/config.toml`, which is how the Grok CLI is told
/// about Nucleic's own server and the run's user-configured servers.
///
/// Unlike Claude (`--mcp-config`) or ACP (`mcpServers` in `session/new`), `grok` has no CLI flag
/// for MCP: the only discovery paths are the user config (`~/.grok/config.toml`) and the
/// project config (`<cwd>/.grok/config.toml`). Nucleic owns the worktree, so the project file is
/// the one that stays scoped to this run — but it is a *shared* file, not a uniquely-named one
/// like the hook, so the entry is written inside sentinel markers and removed again at teardown.
///
/// Two consequences of the marker design, both deliberate:
///
/// * **Self-healing.** `generate` strips any pre-existing Nucleic block before appending, so a
///   turn killed before `cleanup` leaves a stale block that the *next* turn silently replaces
///   rather than duplicating (a duplicate `[mcp_servers.nucleic]` table is a TOML parse error and
///   would take the user's whole config down with it).
/// * **Concurrent turns in one worktree.** The last writer wins the file, but `grok` reads its
///   config once at startup, so an already-running turn keeps the connection it opened. What a
///   racing turn cannot do is corrupt the file or strand a half-written table.
///
/// Note that project MCP config is *not* trust-gated the way project hooks are — it loads with or
/// without `GROK_FOLDER_TRUST=0` — so this carries no environment of its own.
public struct GrokMCPConfig: Sendable {
    /// The MCP server name Grok will qualify tool names with (`nucleic__nucleic_knowledge_add`).
    public static let serverName = "nucleic"

    static let beginMarker = "# >>> nucleic (managed by Nucleic; do not edit) >>>"
    static let endMarker = "# <<< nucleic <<<"

    public let configPath: URL
    /// Harness variables holding the resolved secrets of this run's container-local servers. The
    /// TOML only ever *names* them; the caller must merge this into the `grok` child environment or
    /// those servers start without their credentials.
    public let harnessEnvironment: [String: String]
    private let createdGrokDirectory: Bool
    private let createdConfigFile: Bool

    public static func generate(
        inWorktree worktreePath: String,
        serverURL: String,
        token: String,
        launchSpec: MCPLaunchSpec? = nil
    ) throws -> GrokMCPConfig {
        let fm = FileManager.default
        let grokDirectory = URL(fileURLWithPath: worktreePath, isDirectory: true)
            .appendingPathComponent(".grok", isDirectory: true)
        let createdGrokDirectory = !fm.fileExists(atPath: grokDirectory.path)
        try fm.createDirectory(at: grokDirectory, withIntermediateDirectories: true)

        let configPath = grokDirectory.appendingPathComponent("config.toml")
        let existing = (try? String(contentsOf: configPath, encoding: .utf8))
        let createdConfigFile = existing == nil

        // Unconditional and idempotent. Scoping this to the turn that *creates* the file left the
        // pattern unexcluded whenever a previous turn had created it and died before teardown —
        // exactly the case where a Nucleic-owned block is sitting in `git status`.
        GrokWorktreeExclude.add(worktreePath: worktreePath, pattern: ".grok/config.toml")

        let rendered = block(serverURL: serverURL, token: token, launchSpec: launchSpec)
        var text = stripping(existing ?? "")
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        text += rendered.text

        let config = GrokMCPConfig(
            configPath: configPath, harnessEnvironment: rendered.harnessEnv,
            createdGrokDirectory: createdGrokDirectory, createdConfigFile: createdConfigFile)
        do {
            if createdConfigFile {
                // Created *with* the mode rather than chmod'ed after: the block carries this run's
                // bearer token, and a write-then-chmod leaves it readable by every account on the
                // machine for the window in between.
                guard fm.createFile(
                    atPath: configPath.path,
                    contents: Data(text.utf8),
                    attributes: [.posixPermissions: 0o600])
                else {
                    throw CocoaError(
                        .fileWriteUnknown, userInfo: [NSFilePathErrorKey: configPath.path])
                }
            } else {
                try text.write(to: configPath, atomically: true, encoding: .utf8)
                // The file was the user's, but Nucleic's block has just put a bearer token in it, so
                // Nucleic tightens the mode unconditionally — not only on the turn that created the
                // file. This is deliberate and does change a mode the user may have chosen: an
                // atomic write replaces the inode anyway, so the previous mode is already gone, and
                // leaving a token in a worktree file at 0644 is not an option. Failing to tighten it
                // is treated as a failed write.
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
            }
        } catch {
            // A failed write leaves nothing of ours in the file, but the `.grok` directory may
            // still be ours — tear down what we did create rather than stranding it.
            config.cleanup()
            throw error
        }
        return config
    }

    public func cleanup() {
        let fm = FileManager.default
        let remaining = (try? String(contentsOf: configPath, encoding: .utf8)).map(Self.stripping)
        if let remaining, !remaining.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The user had config of their own in this file; leave it exactly as they wrote it.
            try? remaining.write(to: configPath, atomically: true, encoding: .utf8)
        } else {
            try? fm.removeItem(at: configPath)
        }
        let grokDirectory = configPath.deletingLastPathComponent()
        if createdGrokDirectory,
            (try? fm.contentsOfDirectory(atPath: grokDirectory.path))?.isEmpty == true
        {
            try? fm.removeItem(at: grokDirectory)
        }
    }

    /// The marker-delimited tables, and the harness environment they depend on. A `url` key selects
    /// HTTP; `command` selects stdio. Grok has neither a `cwd` field nor any way to reference an
    /// environment variable, so a server that needs a working directory or carries secrets is
    /// launched through ``MCPContainerServer/shellLaunch(secretEnvPrefix:)``.
    static func block(
        serverURL: String, token: String, launchSpec: MCPLaunchSpec? = nil
    ) -> (text: String, harnessEnv: [String: String]) {
        var sections = [httpSection(name: serverName, url: serverURL, token: token)]
        var harnessEnv: [String: String] = [:]
        var seen = Set([serverName])
        if let launchSpec {
            for server in launchSpec.bridged where seen.insert(server.name).inserted {
                sections.append(httpSection(
                    name: server.name,
                    url: bridgedServerURL(serverURL: serverURL, name: server.name),
                    token: token))
            }
            for server in launchSpec.containerLocal where seen.insert(server.name).inserted {
                let section = stdioSection(server)
                sections.append(section.text)
                harnessEnv.merge(section.harnessEnv) { _, new in new }
            }
        }
        let text = ([beginMarker] + sections + [endMarker, ""]).joined(separator: "\n")
        return (text, harnessEnv)
    }

    static func bridgedServerURL(serverURL: String, name: String) -> String {
        let trimmed = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        let baseURL = trimmed.hasSuffix("/mcp") ? String(trimmed.dropLast(4)) : trimmed
        return baseURL + MCPLaunchSpec.bridgedPath(for: name)
    }

    private static func httpSection(name: String, url: String, token: String) -> String {
        let key = tomlKey(name)
        return """
        [mcp_servers.\(key)]
        url = \(tomlString(url))
        enabled = true

        [mcp_servers.\(key).headers]
        Authorization = \(tomlString("Bearer \(token)"))
        """
    }

    private static func stdioSection(
        _ server: MCPContainerServer
    ) -> (text: String, harnessEnv: [String: String]) {
        let launch = server.harnessLaunch()
        var lines = [
            "[mcp_servers.\(tomlKey(server.name))]",
            "command = \(tomlString(launch.command))",
            "args = \(tomlArray(launch.args))",
        ]
        if !server.env.isEmpty {
            // Literal env only. A resolved secret never enters a file in the worktree: its value
            // rides in `launch.harnessEnv` — merged into `grok`'s own environment — and the
            // wrapper re-exports it under the real name just before `exec`.
            let entries = server.env.keys.sorted().map {
                "\(tomlKey($0)) = \(tomlString(server.env[$0] ?? ""))"
            }
            lines.append("env = { \(entries.joined(separator: ", ")) }")
        }
        lines.append("enabled = true")
        return (lines.joined(separator: "\n"), launch.harnessEnv)
    }

    /// Remove every Nucleic-owned block. An unterminated block (a turn killed mid-write) takes the
    /// rest of the file with it — our block is always appended last, so there is nothing after it
    /// to lose, and leaving a half-written table behind would break the file for `grok` outright.
    static func stripping(_ text: String) -> String {
        var kept: [Substring] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if skipping {
                if trimmed == endMarker { skipping = false }
                continue
            }
            if trimmed == beginMarker {
                skipping = true
                continue
            }
            kept.append(line)
        }
        var result = kept.joined(separator: "\n")
        while result.hasSuffix("\n\n") { result.removeLast() }
        return result
    }

    /// A TOML basic string. The values here are a loopback URL and a UUID bearer, but they are
    /// escaped rather than trusted so a surprising one can never break out of the quotes.
    static func tomlString(_ value: String) -> String {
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

    static func tomlKey(_ value: String) -> String {
        guard !value.isEmpty,
            value.unicodeScalars.allSatisfy({ scalar in
                (scalar.value >= 48 && scalar.value <= 57)
                    || (scalar.value >= 65 && scalar.value <= 90)
                    || (scalar.value >= 97 && scalar.value <= 122)
                    || scalar == "_"
            })
        else { return tomlString(value) }
        return value
    }

    static func tomlArray(_ values: [String]) -> String {
        "[" + values.map(tomlString).joined(separator: ", ") + "]"
    }
}

/// Keeps Nucleic's ephemeral `.grok` files out of `git status` for both the hook and the MCP
/// config. Worktree-aware: a linked worktree's `.git` is a file pointing at the common dir, and
/// `info/exclude` lives with the common dir, not the per-worktree one.
enum GrokWorktreeExclude {
    static func add(worktreePath: String, pattern: String) {
        let fm = FileManager.default
        let dotGit = URL(fileURLWithPath: worktreePath).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return }

        let infoDirectory: URL
        if isDirectory.boolValue {
            infoDirectory = dotGit.appendingPathComponent("info", isDirectory: true)
        } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
            let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        {
            let gitDirectory = line.dropFirst("gitdir:".count)
                .trimmingCharacters(in: .whitespaces)
            let common = gitDirectory.range(of: "/worktrees/").map {
                String(gitDirectory[..<$0.lowerBound])
            } ?? gitDirectory
            infoDirectory = URL(fileURLWithPath: common).appendingPathComponent("info")
        } else {
            return
        }

        try? fm.createDirectory(at: infoDirectory, withIntermediateDirectories: true)
        let exclude = infoDirectory.appendingPathComponent("exclude")
        let existing = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        guard !existing.split(separator: "\n").contains(where: {
            $0.trimmingCharacters(in: .whitespaces) == pattern
        }) else { return }
        let updated = existing + (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n")
            + pattern + "\n"
        try? updated.write(to: exclude, atomically: true, encoding: .utf8)
    }
}
