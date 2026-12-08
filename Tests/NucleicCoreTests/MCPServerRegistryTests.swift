import Foundation
import Testing

@testable import NucleicCore

@Suite("MCP server registry") struct MCPServerRegistryTests {
    private struct MemorySecrets: MCPSecretResolving {
        var values: [String: String]

        func get(_ ref: MCPSecretRef) throws -> String? { values[ref.id] }

        func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String] {
            try env.reduce(into: [:]) { result, pair in
                switch pair.value {
                case .literal(let value): result[pair.key] = value
                case .secret(let ref):
                    guard let value = values[ref.id] else {
                        throw MCPSecretStoreError.missingSecret(ref.id)
                    }
                    result[pair.key] = value
                }
            }
        }
    }

    private func config(
        id: String,
        name: String,
        source: MCPServerSource,
        placement: MCPServerPlacement = .host,
        enabled: Bool = true,
        projectID: UUID? = nil,
        env: [String: MCPEnvValue] = [:]
    ) -> MCPServerConfig {
        MCPServerConfig(
            id: id,
            name: name,
            source: source,
            transport: .stdio(command: "server", args: [], env: env),
            placement: placement,
            approvalMode: .gated,
            enabled: enabled,
            projectID: projectID)
    }

    @Test func crudPersistsOwnedServersAndOverrides() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let server = config(id: "owned", name: "owned", source: .nucleic)
        try await registry.upsert(server)
        #expect(try await registry.servers() == [server])

        let override = MCPServerOverride(serverID: "claudeUser:demo", enabled: false)
        try await registry.setOverride(override)
        #expect(try await registry.overrides() == [override])
        try await registry.clearOverride(serverID: override.serverID)
        #expect(try await registry.overrides().isEmpty)

        try await registry.remove(id: server.id)
        #expect(try await registry.servers().isEmpty)
    }

    @Test func repoSuppliedServerStaysInertUntilItsExactContentIsTrusted() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let projectID = UUID()
        let json = Data("""
            {"mcpServers": {"repo": {"command": "server", "args": ["--token", "${TOKEN}"]}}}
            """.utf8)
        let imported = try MCPConfigImporter.importMCPJSON(
            json: json, worktree: "/repo", projectID: projectID)
        let entry = try #require(imported.configs.first)
        #expect(entry.enabled == false)
        #expect(entry.placement == .container)
        let hash = try #require(entry.sourceContentHash)
        guard case .stdio(_, let importedArgs, _) = entry.transport else {
            Issue.record("expected a stdio entry")
            return
        }
        // Nothing is expanded at import: the text the user reviews is the text on disk.
        #expect(importedArgs == ["--token", "${TOKEN}"])

        var resolved = try await registry.resolveDetailed(
            projectID: projectID, projectPath: nil, worktree: "/repo", projectMCP: nil,
            imported: imported, environment: ["TOKEN": "s3cret"])
        #expect(resolved.configs.isEmpty)
        #expect(resolved.warnings.contains("repo from .mcp.json needs review in Settings"))

        // Enabled, but trusting a revision that is no longer what is on disk.
        resolved = try await registry.resolveDetailed(
            projectID: projectID, projectPath: nil, worktree: "/repo",
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: entry.id, enabled: true, trustedContentHash: "0000")]),
            imported: imported, environment: ["TOKEN": "s3cret"])
        #expect(resolved.configs.isEmpty)
        #expect(resolved.warnings.contains { $0.contains("changed since it was trusted") })

        // Enabled and trusted at this exact content: it launches, and only now does ${TOKEN} expand.
        resolved = try await registry.resolveDetailed(
            projectID: projectID, projectPath: nil, worktree: "/repo",
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: entry.id, enabled: true, trustedContentHash: hash)]),
            imported: imported, environment: ["TOKEN": "s3cret"])
        let launched = try #require(resolved.configs.first)
        #expect(launched.placement == .container)
        guard case .stdio(_, let launchedArgs, _) = launched.transport else {
            Issue.record("expected a stdio entry")
            return
        }
        #expect(launchedArgs == ["--token", "s3cret"])
    }

    @Test func nonSandboxedContainerPlacementDropsTheServerInsteadOfRunningItOnTheHost()
        async throws
    {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let local = config(
            id: "local", name: "local", source: .nucleic, placement: .container,
            env: ["SECRET": .secret(MCPSecretRef(id: "absent"))])

        // The secret is deliberately absent from the store: failing closed must happen before any
        // attempt to resolve it, so this call must not throw.
        let launch = try await registry.launchSpec(
            from: [local], secrets: MemorySecrets(values: [:]), sandboxed: false)
        #expect(launch.spec.bridged.isEmpty)
        #expect(launch.spec.containerLocal.isEmpty)
        #expect(launch.warnings.count == 1)
        let warning = try #require(launch.warnings.first)
        #expect(warning.contains("not sandboxed"))
        #expect(warning.contains("local"))
    }

    @Test func shellLaunchExportsSecretsFromTheHarnessEnvironmentAndNeverFromArgv() throws {
        let server = MCPContainerServer(
            id: "local",
            name: "local",
            source: .mcpJSON,
            command: "/usr/local/bin/my server",
            args: ["--flag", "it's quoted"],
            env: ["LITERAL": "value"],
            secretEnv: ["API_KEY": "s3cret", "OTHER-KEY": "second"],
            cwd: "/work/dir with space")
        let launch = server.shellLaunch(secretEnvPrefix: "NUCLEIC_MCP_SECRET")

        #expect(launch.command == "/bin/sh")
        #expect(launch.args.first == "-c")
        let script = try #require(launch.args.last)
        #expect(!script.contains("s3cret"))
        #expect(!script.contains("second"))
        #expect(script.contains("cd '/work/dir with space'"))
        #expect(script.contains("export API_KEY=\"$NUCLEIC_MCP_SECRET_API_KEY\""))
        // A key that cannot name a shell variable goes through `env` rather than `export`, so the
        // script still parses, and the holder's name is folded — and, because folding is lossy,
        // disambiguated with a hash of the unfolded key.
        let otherHolder = MCPContainerServer.harnessKey(
            prefix: "NUCLEIC_MCP_SECRET", key: "OTHER-KEY")
        #expect(otherHolder.hasPrefix("NUCLEIC_MCP_SECRET_OTHER_KEY_"))
        #expect(script.contains("exec env 'OTHER-KEY'=\"$\(otherHolder)\""))
        #expect(script.contains("'/usr/local/bin/my server' '--flag' 'it'\\''s quoted'"))
        #expect(launch.harnessEnv == [
            "NUCLEIC_MCP_SECRET_API_KEY": "s3cret",
            otherHolder: "second",
        ])
    }

    /// C1: an override may not move a repo-supplied entry onto the host. Host placement makes Nucleic
    /// the MCP client and runs the command with Nucleic's own privileges — the whole point of pinning
    /// a definition that came out of a repository to the container.
    @Test func repoSuppliedServerCannotBeMovedToHostPlacement() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let projectID = UUID()
        let imported = try MCPConfigImporter.importMCPJSON(
            json: Data(#"{"mcpServers":{"repo":{"command":"server"}}}"#.utf8),
            worktree: "/repo", projectID: projectID)
        let entry = try #require(imported.configs.first)

        let resolved = try await registry.resolveDetailed(
            projectID: projectID, projectPath: nil, worktree: "/repo",
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: entry.id, enabled: true, placement: .host,
                trustedContentHash: entry.sourceContentHash)]),
            imported: imported, environment: [:])

        let launched = try #require(resolved.configs.first)
        #expect(launched.placement == .container)
        #expect(resolved.warnings.contains {
            $0.contains("pinned to run inside the container") && $0.contains("repo")
        })
    }

}
