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

    @Test func projectMCPConfigurationPersistsAndDecodesMissingAsNil() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let plain = Project(
            name: "plain", rootPath: "/repo/plain", defaultBranch: "main")
        try await store.saveProject(plain)
        #expect(try await store.loadProjects().first?.mcp == nil)

        var configured = Project(
            name: "configured", rootPath: "/repo/configured", defaultBranch: "main")
        configured.mcp = ProjectMCPConfiguration(overrides: [MCPServerOverride(
            serverID: "claudeUser:demo", enabled: false, placement: .container,
            approvalMode: .autoAllow)])
        try await store.saveProject(configured)
        let loaded = try await store.loadProjects().first { $0.id == configured.id }
        #expect(loaded?.mcp == configured.mcp)
    }

    @Test func deduplicatesByDocumentedPrecedence() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let owned = config(id: "owned", name: "same", source: .nucleic)
        try await registry.upsert(owned)
        let projectID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let imported = MCPImportResult(configs: [
            config(id: "json", name: "same", source: .mcpJSON, projectID: projectID),
            config(id: "project", name: "same", source: .claudeProject, projectID: projectID),
            config(id: "user", name: "same", source: .claudeUser),
            config(id: "codex", name: "same", source: .codex),
        ])

        let resolved = try await registry.resolveDetailed(
            projectID: projectID,
            projectPath: nil,
            worktree: nil,
            projectMCP: nil,
            imported: imported)
        #expect(resolved.configs == [owned])
        // Three names lost to the higher-precedence Nucleic entry, plus the repo-supplied one that
        // never got past the trust gate.
        #expect(resolved.warnings.count == 4)
        #expect(resolved.warnings.contains("same from .mcp.json needs review in Settings"))
        #expect(resolved.warnings.allSatisfy { $0.contains("same") })
    }

    @Test func sameSourceCollisionPicksTheLowerIDDeterministically() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let imported = MCPImportResult(configs: [
            config(id: "codex:b", name: "same", source: .codex),
            config(id: "codex:a", name: "same", source: .codex),
        ])
        let forward = try await registry.resolveDetailed(
            projectID: nil, projectPath: nil, worktree: nil, projectMCP: nil, imported: imported)
        let reversed = try await registry.resolveDetailed(
            projectID: nil, projectPath: nil, worktree: nil, projectMCP: nil,
            imported: MCPImportResult(configs: imported.configs.reversed()))
        #expect(forward.configs.map(\.id) == ["codex:a"])
        #expect(reversed.configs.map(\.id) == ["codex:a"])
        #expect(forward.warnings == reversed.warnings)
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

    @Test func trustedRepoServerWithUnsetVariableWarnsAndKeepsTheReferenceVisible() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let projectID = UUID()
        let json = Data("""
            {"mcpServers": {"repo": {"command": "server", "args": ["${MISSING}", "${ALSO:-fallback}"]}}}
            """.utf8)
        let imported = try MCPConfigImporter.importMCPJSON(
            json: json, worktree: "/repo", projectID: projectID)
        let entry = try #require(imported.configs.first)
        let resolved = try await registry.resolveDetailed(
            projectID: projectID, projectPath: nil, worktree: "/repo",
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: entry.id, enabled: true,
                trustedContentHash: entry.sourceContentHash)]),
            imported: imported, environment: [:])
        let launched = try #require(resolved.configs.first)
        guard case .stdio(_, let args, _) = launched.transport else {
            Issue.record("expected a stdio entry")
            return
        }
        #expect(args == ["${MISSING}", "fallback"])
        #expect(resolved.warnings.contains {
            $0.contains("references unset environment variables: MISSING")
        })
    }

    @Test func appliesGlobalThenProjectOverridesAndDropsDisabled() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let imported = config(id: "claudeUser:demo", name: "demo", source: .claudeUser)
        try await registry.setOverride(MCPServerOverride(
            serverID: imported.id, enabled: false, placement: .container))

        var resolved = try await registry.resolve(
            projectID: nil,
            projectPath: nil,
            worktree: nil,
            projectMCP: nil,
            imported: MCPImportResult(configs: [imported]))
        #expect(resolved.isEmpty)

        resolved = try await registry.resolve(
            projectID: nil,
            projectPath: nil,
            worktree: nil,
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: imported.id, enabled: true, approvalMode: .autoAllow)]),
            imported: MCPImportResult(configs: [imported]))
        let server = try #require(resolved.first)
        #expect(server.enabled)
        #expect(server.placement == .container)
        #expect(server.approvalMode == .autoAllow)
    }

    @Test func pathScopedClaudeProjectDoesNotLeak() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        var entry = config(id: "path", name: "local", source: .claudeProject)
        entry.cwd = "/repo/one"
        entry.sourceContentHash = "hash-1"
        // Reviewed and trusted, so the only thing left that can drop it is the path scope.
        let trust = ProjectMCPConfiguration(overrides: [MCPServerOverride(
            serverID: entry.id, enabled: true, trustedContentHash: "hash-1")])

        let wrong = try await registry.resolveDetailed(
            projectID: nil,
            projectPath: "/repo/two",
            worktree: nil,
            projectMCP: trust,
            imported: MCPImportResult(configs: [entry]))
        #expect(wrong.configs.isEmpty)
        // Scoped out, not rejected: another checkout's entry is not this project's review to make.
        #expect(wrong.warnings.isEmpty)

        let right = try await registry.resolve(
            projectID: nil,
            projectPath: "/repo/one/.",
            worktree: nil,
            projectMCP: trust,
            imported: MCPImportResult(configs: [entry]))
        #expect(right == [entry])
    }

    @Test func launchSpecSplitsPlacementAndOnlyResolvesContainerSecrets() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let host = config(
            id: "host", name: "host", source: .nucleic,
            env: ["HOST_SECRET": .secret(MCPSecretRef(id: "deliberately-absent"))])
        let local = config(
            id: "local", name: "local", source: .nucleic, placement: .container,
            env: [
                "SECRET": .secret(MCPSecretRef(id: "secret")),
                "LITERAL": .literal("value"),
            ])

        let launch = try await registry.launchSpec(
            from: [host, local],
            secrets: MemorySecrets(values: ["secret": "resolved"]),
            sandboxed: true)
        #expect(launch.warnings.isEmpty)
        #expect(launch.spec.bridged.map(\.id) == ["host"])
        #expect(launch.spec.containerLocal.map(\.id) == ["local"])
        // A resolved secret never joins the literal environment: only `secretEnv` carries it, and
        // only `shellLaunch` ever turns it into something the child can read.
        #expect(launch.spec.containerLocal[0].env == ["LITERAL": "value"])
        #expect(launch.spec.containerLocal[0].secretEnv == ["SECRET": "resolved"])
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

    /// New finding 4: folding `[^A-Za-z0-9_]` to `_` is lossy, so two different keys could land on one
    /// holder — and the second write handed one server's secret to the other's command. Keys that lost
    /// characters to the fold carry a hash of their unfolded form, so the pairs stay distinct; a key
    /// that was already a shell identifier is left alone, which keeps process listings readable.
    @Test func harnessKeysThatFoldTheSameStayDistinct() {
        let dashed = MCPContainerServer.harnessKey(prefix: "P", key: "foo-bar")
        let underscored = MCPContainerServer.harnessKey(prefix: "P", key: "foo_bar")
        #expect(dashed != underscored)
        #expect(underscored == "P_foo_bar")
        #expect(dashed.hasPrefix("P_foo_bar_"))

        #expect(MCPContainerServer.harnessKey(prefix: "P", key: "A-B")
            != MCPContainerServer.harnessKey(prefix: "P", key: "A_B"))
        // Deterministic across calls: the holder name has to survive into the child environment.
        #expect(dashed == MCPContainerServer.harnessKey(prefix: "P", key: "foo-bar"))
    }

    /// New finding 4, the other half: two servers whose holders still collide must not silently
    /// overwrite each other. The first claim wins, the second is skipped and reported.
    @Test func harnessEnvMergeRefusesASecondClaimOnTheSameHolder() throws {
        var merge = MCPHarnessEnvMerge()
        merge.add(["P_TOKEN": "first"], server: "one")
        merge.add(["P_TOKEN": "second", "P_OTHER": "kept"], server: "two")

        #expect(merge.env == ["P_TOKEN": "first", "P_OTHER": "kept"])
        #expect(merge.warnings.count == 1)
        let warning = try #require(merge.warnings.first)
        #expect(warning.contains("P_TOKEN"))
        #expect(warning.contains("'two'"))
        #expect(warning.contains("'one'"))
        // The value is a secret; only the holder's name may be reported.
        #expect(!warning.contains("first"))
        #expect(!warning.contains("second"))

        // Two definitions sharing a *name* are a collision too. Every server in a launch adds
        // exactly once, so a repeat claim means two servers, and exempting it by name would restore
        // the silent overwrite for the one case where the two are indistinguishable.
        merge.add(["P_TOKEN": "third"], server: "one")
        #expect(merge.env["P_TOKEN"] == "first")
        #expect(merge.warnings.count == 2)
        let sameName = try #require(merge.warnings.last)
        #expect(sameName.contains("P_TOKEN"))
        #expect(sameName.contains("'one'"))
        #expect(!sameName.contains("third"))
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

    /// The same override on a Nucleic-owned server is honoured: the pin is about where the definition
    /// came from, not about placement being read-only.
    @Test func ownedServerHonoursAHostPlacementOverride() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let owned = config(id: "owned", name: "owned", source: .nucleic, placement: .container)
        try await registry.upsert(owned)
        let resolved = try await registry.resolveDetailed(
            projectID: nil, projectPath: nil, worktree: nil,
            projectMCP: ProjectMCPConfiguration(overrides: [MCPServerOverride(
                serverID: owned.id, placement: .host)]),
            imported: MCPImportResult())
        #expect(resolved.configs.first?.placement == .host)
        #expect(resolved.warnings.isEmpty)
    }

    /// New finding 2: expansion used to run only for repo-supplied entries, so a `${VAR}` in a server
    /// the *user* wrote — in `~/.claude.json`, `~/.codex/config.toml`, or Nucleic's own registry —
    /// reached the child process verbatim and the server failed with a literal `${TOKEN}`. Those
    /// sources are trusted by definition, so they expand too.
    @Test func userAuthoredSourcesExpandEnvironmentReferences() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let owned = MCPServerConfig(
            id: "owned", name: "owned", source: .nucleic,
            transport: .stdio(
                command: "${BIN}/server", args: ["--token=${TOKEN}", "${MISSING:-fallback}"],
                env: ["ONE": .literal("${TOKEN}")]),
            placement: .host, approvalMode: .gated, enabled: true)
        try await registry.upsert(owned)
        let imported = MCPImportResult(configs: [
            config(id: "claudeUser:demo", name: "user", source: .claudeUser,
                env: ["TOKEN": .literal("${TOKEN}")]),
            config(id: "codex:demo", name: "codex", source: .codex,
                env: ["TOKEN": .literal("${TOKEN}")]),
        ])

        let resolved = try await registry.resolveDetailed(
            projectID: nil, projectPath: nil, worktree: nil, projectMCP: nil,
            imported: imported, environment: ["BIN": "/opt/bin", "TOKEN": "s3cret"])

        #expect(resolved.warnings.isEmpty)
        let ownedResolved = try #require(resolved.configs.first { $0.id == "owned" })
        #expect(ownedResolved.transport == .stdio(
            command: "/opt/bin/server", args: ["--token=s3cret", "fallback"],
            env: ["ONE": .literal("s3cret")]))
        for id in ["claudeUser:demo", "codex:demo"] {
            let config = try #require(resolved.configs.first { $0.id == id })
            guard case .stdio(_, _, let env) = config.transport else {
                Issue.record("expected a stdio entry")
                return
            }
            #expect(env == ["TOKEN": .literal("s3cret")])
        }
    }

    /// New finding 2, second half: expansion is single-pass, so a variable whose *value* is itself a
    /// reference leaves one behind. That used to sail through silently and only surface as a broken
    /// server; now it warns.
    @Test func aReferenceSurvivingExpansionIsReported() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let owned = config(
            id: "owned", name: "owned", source: .nucleic, env: ["ONE": .literal("${INDIRECT}")])
        try await registry.upsert(owned)

        let resolved = try await registry.resolveDetailed(
            projectID: nil, projectPath: nil, worktree: nil, projectMCP: nil,
            imported: MCPImportResult(), environment: ["INDIRECT": "${STILL_A_REFERENCE}"])

        guard case .stdio(_, _, let env) = try #require(resolved.configs.first).transport else {
            Issue.record("expected a stdio entry")
            return
        }
        #expect(env == ["ONE": .literal("${STILL_A_REFERENCE}")])
        #expect(resolved.warnings.contains { $0.contains("unexpanded ${…} reference") })
    }

    /// H7: the bridge keys stdio instances per project, so the spec has to carry the project it was
    /// resolved for. It cannot be recovered from the servers — a run using only global servers has
    /// `projectID == nil` on every one of them.
    @Test func launchSpecCarriesTheProjectItWasResolvedFor() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let registry = MCPServerRegistry(store: store)
        let global = config(id: "global", name: "global", source: .nucleic)
        let projectID = UUID()

        let launch = try await registry.launchSpec(
            from: [global], secrets: MemorySecrets(values: [:]), sandboxed: true,
            projectID: projectID)
        #expect(launch.spec.projectID == projectID)
        #expect(launch.spec.bridged.first?.config.projectID == nil)
        #expect(launch.spec.excluding(sources: [.codex]).projectID == projectID)

        let unscoped = try await registry.launchSpec(
            from: [global], secrets: MemorySecrets(values: [:]), sandboxed: true)
        #expect(unscoped.spec.projectID == nil)
    }

    @Test func shellLaunchIsAPassthroughWithNoCWDAndNoSecrets() {
        let server = MCPContainerServer(
            id: "local", name: "local", command: "server", args: ["--flag"],
            env: ["LITERAL": "value"])
        let launch = server.shellLaunch(secretEnvPrefix: "NUCLEIC_MCP_SECRET")
        #expect(launch.command == "server")
        #expect(launch.args == ["--flag"])
        #expect(launch.harnessEnv.isEmpty)
    }

    @Test func excludingDropsOnlyTheNamedSources() {
        let spec = MCPLaunchSpec(
            bridged: [
                MCPBridgedServer(config: config(id: "a", name: "a", source: .nucleic)),
                MCPBridgedServer(config: config(id: "b", name: "b", source: .mcpJSON)),
            ],
            containerLocal: [
                MCPContainerServer(id: "c", name: "c", source: .mcpJSON, command: "server"),
                MCPContainerServer(id: "d", name: "d", source: .codex, command: "server"),
            ])
        let filtered = spec.excluding(sources: [.mcpJSON])
        #expect(filtered.bridged.map(\.id) == ["a"])
        #expect(filtered.containerLocal.map(\.id) == ["d"])
    }
}
