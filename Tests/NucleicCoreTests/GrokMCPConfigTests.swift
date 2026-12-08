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

}
