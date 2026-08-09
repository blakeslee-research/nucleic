import Foundation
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
    }

    /// Nucleic's own MCP tools gate themselves inside their handlers, so the PreToolUse hook must
    /// let them through rather than prompting a second time for the same action. Grok reports an
    /// MCP call under its qualified `server__tool` name and carries no `mcp__` prefix.
    @Test func nucleicsOwnMCPToolsSkipTheSecondPrompt() {
        #expect(GrokBuildBackend.concernsNucleicMCP("nucleic__nucleic_knowledge_add"))
        #expect(GrokBuildBackend.concernsNucleicMCP("nucleic__host_exec"))
        #expect(GrokBuildBackend.concernsNucleicMCP("mcp__nucleic__nucleic_ask_user"))

        // Everything else keeps the ordinary approval path — including a differently-named
        // server whose own tools Nucleic does not gate.
        #expect(!GrokBuildBackend.concernsNucleicMCP("linear__create_issue"))
        #expect(!GrokBuildBackend.concernsNucleicMCP("nucleic_knowledge_add"))
        #expect(!GrokBuildBackend.concernsNucleicMCP("run_terminal_command"))
    }
}
