import Foundation
import HydrangeaPluginGrok
import Testing

@testable import NucleicCore

/// The `.grok/config.toml` Nucleic writes to advertise its MCP server to `grok`.
///
/// Unlike the hook — a uniquely-named file Nucleic wholly owns — this is a *shared* file the user
/// may already have config in, so what is under test is mostly the blast radius: the entry has the
/// shape `grok mcp add --transport http` produces, it never duplicates its own table, it never
/// destroys a line the user wrote, and the worktree comes back clean.
@Suite("Grok project MCP config") struct GrokMCPConfigTests {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("grok-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func read(_ worktree: URL) -> String {
        (try? String(
            contentsOf: worktree.appendingPathComponent(".grok/config.toml"), encoding: .utf8))
            ?? ""
    }

    /// The wire shape. A `url` key is what selects the HTTP transport — there is no `type` or
    /// `transport` key — and the bearer rides in a nested `headers` table.
    @Test func writesTheServerEntryGrokExpects() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:8123/mcp", token: "tok-1")
        let toml = read(worktree)

        #expect(toml.contains("[mcp_servers.nucleic]"))
        #expect(toml.contains(#"url = "http://127.0.0.1:8123/mcp""#))
        #expect(toml.contains("enabled = true"))
        #expect(toml.contains("[mcp_servers.nucleic.headers]"))
        #expect(toml.contains(#"Authorization = "Bearer tok-1""#))

        config.cleanup()
        #expect(!FileManager.default.fileExists(atPath: config.configPath.path))
        // Nucleic created `.grok` for this turn, so it takes it away again.
        #expect(!FileManager.default.fileExists(
            atPath: worktree.appendingPathComponent(".grok").path))
    }

    @Test func writesBridgedAndContainerLocalServersWithEscapingAndCWD() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }
        let launch = MCPLaunchSpec(
            bridged: [Self.bridgedServer("team-tools")],
            containerLocal: [
                MCPContainerServer(
                    id: "local-id", name: "local-db", command: #"/opt/tool"bin"#,
                    args: ["--label", "two\nlines"],
                    env: ["TOKEN-VALUE": #"secret"value"#, "PLAIN": #"a\b"#],
                    cwd: "/repo/a path"),
                MCPContainerServer(
                    id: "plain-id", name: "plain_local", command: "/usr/bin/plain",
                    args: ["--stdio"]),
            ])

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path,
            serverURL: "http://127.0.0.1:8123/mcp",
            token: #"tok"en"#,
            launchSpec: launch)
        let toml = read(worktree)

        #expect(toml.contains(#"[mcp_servers."team-tools"]"#))
        #expect(toml.contains(#"url = "http://127.0.0.1:8123/mcp/servers/team-tools""#))
        #expect(toml.contains(#"[mcp_servers."team-tools".headers]"#))
        #expect(toml.contains(#"Authorization = "Bearer tok\"en""#))

        #expect(toml.contains(#"[mcp_servers."local-db"]"#))
        // Grok has no `cwd` field, so the directory rides in the shared `shellLaunch` wrapper every
        // harness now uses rather than a hand-rolled `cd "$0" && exec "$@"` one.
        #expect(toml.contains(#"command = "/bin/sh""#))
        #expect(toml.contains(
            #"args = ["-c", "cd '/repo/a path' || exit 127\nexec '/opt/tool\"bin' '--label' 'two\nlines'"]"#))
        #expect(toml.contains(
            #"env = { PLAIN = "a\\b", "TOKEN-VALUE" = "secret\"value" }"#))
        #expect(toml.contains("[mcp_servers.plain_local]"))
        #expect(toml.contains(#"command = "/usr/bin/plain""#))
        #expect(toml.contains(#"args = ["--stdio"]"#))

        config.cleanup()
    }

    /// A config file the user already had. Their keys survive both the write and the teardown, and
    /// the file itself is not deleted on cleanup just because Nucleic wrote to it.
    @Test func preservesConfigTheUserAlreadyHad() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }
        let grok = worktree.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        let original = """
            [mcp_servers.linear]
            url = "https://linear.example/mcp"

            [permissions]
            allow = ["Bash(ls:*)"]

            """
        try original.write(
            to: grok.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:1/mcp", token: "t")
        let withNucleic = read(worktree)
        #expect(withNucleic.contains("[mcp_servers.linear]"))
        #expect(withNucleic.contains(#"allow = ["Bash(ls:*)"]"#))
        #expect(withNucleic.contains("[mcp_servers.nucleic]"))

        config.cleanup()
        #expect(read(worktree) == original)
        #expect(FileManager.default.fileExists(atPath: config.configPath.path))
        // A directory Nucleic did not create is not Nucleic's to remove.
        #expect(FileManager.default.fileExists(atPath: grok.path))
    }

    /// The self-healing case: a turn killed before teardown leaves a stale block behind. The next
    /// turn must *replace* it — appending a second `[mcp_servers.nucleic]` table is a TOML parse
    /// error, which would take the user's whole config down with it.
    @Test func replacesAStaleBlockInsteadOfDuplicatingTheTable() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }

        _ = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:1111/mcp", token: "stale")
        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:2222/mcp", token: "fresh")

        let toml = read(worktree)
        #expect(toml.components(separatedBy: "[mcp_servers.nucleic]").count == 2)
        #expect(toml.contains("2222"))
        #expect(!toml.contains("1111"))
        #expect(!toml.contains("stale"))

        config.cleanup()
        #expect(!FileManager.default.fileExists(atPath: config.configPath.path))
    }

    /// A block whose end marker never got written (killed mid-write) still has to come out, or the
    /// half-written table breaks the file for `grok` outright.
    @Test func stripsAnUnterminatedBlock() {
        let text = """
            [permissions]
            allow = []

            \(GrokMCPConfig.beginMarker)
            [mcp_servers.nucleic]
            url = "http:/
            """
        let stripped = GrokMCPConfig.stripping(text)
        #expect(stripped.contains("[permissions]"))
        #expect(!stripped.contains("mcp_servers.nucleic"))
    }

    /// TOML basic strings, so a surprising value can never break out of the quotes.
    @Test func escapesValuesIntoTOMLStrings() {
        #expect(GrokMCPConfig.tomlString(#"a"b\c"#) == #""a\"b\\c""#)
        #expect(GrokMCPConfig.tomlString("line\nbreak") == #""line\nbreak""#)
        #expect(GrokMCPConfig.tomlKey("plain_key") == "plain_key")
        #expect(GrokMCPConfig.tomlKey("needs-quotes") == #""needs-quotes""#)
    }

    /// Nucleic's own MCP tools gate themselves inside their handlers, so the PreToolUse hook must
    /// let them through rather than prompting a second time for the same action. Grok reports an
    /// MCP call under its qualified `server__tool` name and carries no `mcp__` prefix.
    @Test func nucleicsOwnMCPToolsSkipTheSecondPrompt() {
        #expect(GrokBuildBackend.concernsNucleicMCP("nucleic__nucleic_knowledge_add"))
        #expect(GrokBuildBackend.concernsNucleicMCP("nucleic__host_exec"))
        #expect(GrokBuildBackend.concernsNucleicMCP("mcp__nucleic__nucleic_ask_user"))
        #expect(GrokBuildBackend.concernsNucleicMCP(
            "linear__create_issue", bridgedServerNames: ["linear"]))
        #expect(GrokBuildBackend.concernsNucleicMCP(
            "mcp__linear__create_issue", bridgedServerNames: ["linear"]))

        // Everything else keeps the ordinary approval path, including container-local servers
        // whose names are deliberately not in the bridged set.
        #expect(!GrokBuildBackend.concernsNucleicMCP("linear__create_issue"))
        #expect(!GrokBuildBackend.concernsNucleicMCP(
            "local__write", bridgedServerNames: ["linear"]))
        #expect(!GrokBuildBackend.concernsNucleicMCP("nucleic_knowledge_add"))
        #expect(!GrokBuildBackend.concernsNucleicMCP("run_terminal_command"))
    }

    /// H2 — this file lives in the user's worktree, so a resolved secret must not reach it. The TOML
    /// only ever names the harness variable the caller merges into `grok`'s own environment.
    @Test func secretsRideInTheHarnessEnvironmentAndNeverInTheTOML() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }
        let launch = MCPLaunchSpec(containerLocal: [
            MCPContainerServer(
                id: "secret-id", name: "secretive", command: "/opt/bin/server",
                args: ["--go"], env: ["PLAIN": "visible"],
                secretEnv: ["API_KEY": "s3cr3t-value"]),
        ])

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:8123/mcp", token: "tok",
            launchSpec: launch)
        let toml = read(worktree)

        // The holder name ends in a hash of the server name (M4), so it is derived here rather than
        // spelled out; the point of the test is that the TOML names it and never the value.
        let holder = MCPContainerServer(
            id: "secret-id", name: "secretive", command: "/opt/bin/server"
        ).harnessSecretEnvPrefix + "_API_KEY"
        #expect(holder.hasPrefix("NUCLEIC_MCP_SECRET_SECRETIVE_"))
        #expect(!toml.contains("s3cr3t-value"))
        #expect(config.harnessEnvironment == [holder: "s3cr3t-value"])
        #expect(toml.contains(#"command = "/bin/sh""#))
        #expect(toml.contains(
            #"args = ["-c", "export API_KEY=\"$\#(holder)\"\nexec '/opt/bin/server' '--go'"]"#))
        // The literal half is still written out plainly; only the secret half is indirected.
        #expect(toml.contains(#"env = { PLAIN = "visible" }"#))

        config.cleanup()
    }

    /// H2 — the block carries this run's bearer token and the worktree is not a private directory,
    /// so a file Nucleic creates is Nucleic's to lock down.
    @Test func aFileNucleicCreatesIsOwnerReadableOnly() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:1/mcp", token: "tok")
        let mode = try FileManager.default
            .attributesOfItem(atPath: config.configPath.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        config.cleanup()
    }

    /// H2 residual — the same token goes into a file the user already had, so the mode is tightened
    /// there too. Scoping the chmod to the turn that created the file left the common case (a
    /// worktree whose `.grok/config.toml` predates this run) writing a bearer token into a
    /// world-readable file.
    @Test func aPreExistingFileIsTightenedBecauseNucleicPutATokenInIt() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }
        let fm = FileManager.default
        let grok = worktree.appendingPathComponent(".grok", isDirectory: true)
        try fm.createDirectory(at: grok, withIntermediateDirectories: true)
        let file = grok.appendingPathComponent("config.toml")
        try "[permissions]\nallow = []\n".write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:1/mcp", token: "tok-secret")
        let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(read(worktree).contains("tok-secret"))
        #expect(read(worktree).contains("[permissions]"))

        config.cleanup()
    }

    /// H2 — the exclude is idempotent, so scoping it to the turn that *creates* the file bought
    /// nothing and lost the case that matters: a previous turn created the file and died before
    /// teardown, which is exactly when a Nucleic-owned block is sitting in `git status`.
    @Test func theGitExcludeIsAddedEvenWhenTheFileAlreadyExists() throws {
        let worktree = try sandbox()
        defer { try? FileManager.default.removeItem(at: worktree) }
        let fm = FileManager.default
        let gitDirectory = worktree.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitDirectory, withIntermediateDirectories: true)
        let grok = worktree.appendingPathComponent(".grok", isDirectory: true)
        try fm.createDirectory(at: grok, withIntermediateDirectories: true)
        try "[permissions]\nallow = []\n".write(
            to: grok.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let config = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:1/mcp", token: "tok")
        let exclude = try String(
            contentsOf: gitDirectory.appendingPathComponent("info/exclude"), encoding: .utf8)
        #expect(exclude.split(separator: "\n").map(String.init).contains(".grok/config.toml"))

        // …and a second turn does not append it again.
        let again = try GrokMCPConfig.generate(
            inWorktree: worktree.path, serverURL: "http://127.0.0.1:2/mcp", token: "tok")
        let reread = try String(
            contentsOf: gitDirectory.appendingPathComponent("info/exclude"), encoding: .utf8)
        #expect(
            reread.split(separator: "\n").map(String.init)
                .filter { $0 == ".grok/config.toml" }.count == 1)

        again.cleanup()
        config.cleanup()
    }

    /// M4 — a server named `git` must not make every tool whose name merely *mentions* it skip the
    /// approval it was configured to get. Grok reports an MCP call under its qualified
    /// `server__tool` name, so `__` is the separator that makes a match an identity rather than prose.
    @Test func aShortServerNameDoesNotSwallowUnrelatedToolNames() {
        let names: Set<String> = ["git"]
        #expect(!GrokBuildBackend.concernsNucleicMCP("git: push", bridgedServerNames: names))
        #expect(!GrokBuildBackend.concernsNucleicMCP("git.push", bridgedServerNames: names))
        #expect(!GrokBuildBackend.concernsNucleicMCP("git", bridgedServerNames: names))
        #expect(!GrokBuildBackend.concernsNucleicMCP("github__push", bridgedServerNames: names))
        #expect(GrokBuildBackend.concernsNucleicMCP("git__push", bridgedServerNames: names))
        #expect(GrokBuildBackend.concernsNucleicMCP("mcp__git__push", bridgedServerNames: names))
    }

    private static func bridgedServer(_ name: String) -> MCPBridgedServer {
        MCPBridgedServer(config: MCPServerConfig(
            id: "\(name)-id", name: name, source: .nucleic,
            transport: .http(url: URL(string: "https://example.com/\(name)")!, headers: [:])))
    }
}
