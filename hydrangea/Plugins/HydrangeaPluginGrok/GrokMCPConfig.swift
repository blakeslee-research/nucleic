import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol

/// Per-turn MCP entries in the worktree's `.grok/config.toml`, which is how the Grok CLI is told
/// about the host's own server and the run's user-configured servers.
///
/// Unlike Claude (`--mcp-config`) or ACP (`mcpServers` in `session/new`), `grok` has no CLI flag
/// for MCP: the only discovery paths are the user config (`~/.grok/config.toml`) and the
/// project config (`<cwd>/.grok/config.toml`). The host owns the worktree, so the project file is
/// the one that stays scoped to this run — but it is a *shared* file, not a uniquely-named one
/// like the hook, so the entry is written inside sentinel markers and removed again at teardown.
///
/// Two consequences of the marker design, both deliberate:
///
/// * **Self-healing.** `generate` strips any pre-existing host block before appending, so a
///   turn killed before `cleanup` leaves a stale block that the *next* turn silently replaces
///   rather than duplicating (a duplicate `[mcp_servers.<name>]` table is a TOML parse error and
///   would take the user's whole config down with it).
/// * **Concurrent turns in one worktree.** The last writer wins the file, but `grok` reads its
///   config once at startup, so an already-running turn keeps the connection it opened. What a
///   racing turn cannot do is corrupt the file or strand a half-written table.
///
/// Note that project MCP config is *not* trust-gated the way project hooks are — it loads with or
/// without `GROK_FOLDER_TRUST=0` — so this carries no environment of its own.
///
/// The marker lines are the host's spelling (``Markers``); the tables come from the plugin kit's
/// ``MCPClientConfig/grokSections(_:)``.
public struct GrokMCPConfig: Sendable {
    /// The sentinel lines around the host's block. Each must be a whole TOML comment line.
    public struct Markers: Sendable, Equatable {
        public let begin: String
        public let end: String

        public init(begin: String, end: String) {
            self.begin = begin
            self.end = end
        }
    }

    public let configPath: URL
    /// Harness variables holding the resolved secrets of this run's container-local servers. The
    /// TOML only ever *names* them; the caller must merge this into the `grok` child environment or
    /// those servers start without their credentials.
    public let harnessEnvironment: [String: String]
    private let markers: Markers
    private let createdGrokDirectory: Bool
    private let createdConfigFile: Bool

    /// Write the tables the plugin kit rendered from a leased endpoint
    /// (``MCPClientConfig/grokSections(_:)``) into the project config, inside `markers`.
    public static func generate(
        inWorktree worktreePath: String, sections: MCPClientConfig.GrokSections, markers: Markers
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
        // exactly the case where a host-owned block is sitting in `git status`.
        GrokWorktreeExclude.add(worktreePath: worktreePath, pattern: ".grok/config.toml")

        let rendered = block(sections: sections, markers: markers)
        var text = stripping(existing ?? "", markers: markers)
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        if !text.isEmpty { text += "\n" }
        text += rendered.text

        let config = GrokMCPConfig(
            configPath: configPath, harnessEnvironment: rendered.harnessEnv, markers: markers,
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
                // The file was the user's, but the host's block has just put a bearer token in it, so
                // the mode is tightened unconditionally — not only on the turn that created the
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
        let remaining = (try? String(contentsOf: configPath, encoding: .utf8)).map {
            Self.stripping($0, markers: markers)
        }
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

    /// The marker-delimited block around a set of rendered tables, and the harness environment they
    /// depend on. A `url` key selects HTTP; `command` selects stdio. Grok has neither a `cwd` field nor
    /// any way to reference an environment variable, so a server that needs a working directory or
    /// carries secrets is launched through the kit's shared launch wrapper.
    public static func block(
        sections: MCPClientConfig.GrokSections, markers: Markers
    ) -> (text: String, harnessEnv: [String: String]) {
        (([markers.begin] + sections.sections + [markers.end, ""]).joined(separator: "\n"),
            sections.harnessEnv)
    }

    /// Remove every host-owned block. An unterminated block (a turn killed mid-write) takes the
    /// rest of the file with it — our block is always appended last, so there is nothing after it
    /// to lose, and leaving a half-written table behind would break the file for `grok` outright.
    public static func stripping(_ text: String, markers: Markers) -> String {
        var kept: [Substring] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if skipping {
                if trimmed == markers.end { skipping = false }
                continue
            }
            if trimmed == markers.begin {
                skipping = true
                continue
            }
            kept.append(line)
        }
        var result = kept.joined(separator: "\n")
        while result.hasSuffix("\n\n") { result.removeLast() }
        return result
    }
}

/// Keeps the host's ephemeral `.grok` files out of `git status` for both the hook and the MCP
/// config. Worktree-aware: a linked worktree's `.git` is a file pointing at the common dir, and
/// `info/exclude` lives with the common dir, not the per-worktree one.
public enum GrokWorktreeExclude {
    public static func add(worktreePath: String, pattern: String) {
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
