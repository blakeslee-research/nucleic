import Foundation

/// Per-turn `[mcp_servers.nucleic]` entry in the worktree's `.grok/config.toml`, which is how the
/// Grok CLI is told about Nucleic's MCP server.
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
    private let createdGrokDirectory: Bool
    private let createdConfigFile: Bool

    public static func generate(
        inWorktree worktreePath: String, serverURL: String, token: String
    ) throws -> GrokMCPConfig {
        let fm = FileManager.default
        let grokDirectory = URL(fileURLWithPath: worktreePath, isDirectory: true)
            .appendingPathComponent(".grok", isDirectory: true)
        let createdGrokDirectory = !fm.fileExists(atPath: grokDirectory.path)
        try fm.createDirectory(at: grokDirectory, withIntermediateDirectories: true)

        let configPath = grokDirectory.appendingPathComponent("config.toml")
        let existing = (try? String(contentsOf: configPath, encoding: .utf8))
        let createdConfigFile = existing == nil

        var text = stripping(existing ?? "")
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        text += block(serverURL: serverURL, token: token)
        try text.write(to: configPath, atomically: true, encoding: .utf8)

        if createdConfigFile {
            GrokWorktreeExclude.add(worktreePath: worktreePath, pattern: ".grok/config.toml")
        }
        return GrokMCPConfig(
            configPath: configPath, createdGrokDirectory: createdGrokDirectory,
            createdConfigFile: createdConfigFile)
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

    /// The marker-delimited table pair. `grok mcp add --transport http` writes exactly this shape:
    /// a `url` key (which is what selects the HTTP transport — there is no `type`/`transport` key)
    /// plus a nested `headers` table carrying the bearer the approval server requires.
    static func block(serverURL: String, token: String) -> String {
        """
        \(beginMarker)
        [mcp_servers.\(serverName)]
        url = \(tomlString(serverURL))
        enabled = true

        [mcp_servers.\(serverName).headers]
        Authorization = \(tomlString("Bearer \(token)"))
        \(endMarker)

        """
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
