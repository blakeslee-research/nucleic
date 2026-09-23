import Foundation
import Testing

@testable import NucleicApp
import NucleicCore

@Suite("MCP settings status merge")
struct MCPStatusMergeTests {
    private static func status(
        id: String,
        serverID: String,
        state: MCPServerStatus.State,
        name: String = "docs"
    ) -> MCPServerStatus {
        MCPServerStatus(
            id: id, serverID: serverID, name: name, placement: .container, state: state)
    }

    /// The regression this guards: two sessions attaching the same container server produce two
    /// statuses with the same `serverID`, which used to trap the settings pane on
    /// `Dictionary(uniqueKeysWithValues:)`.
    @Test func duplicateServerIDsMergeInsteadOfTrapping() {
        let merged = MCPStatusMerge.byServerID([
            Self.status(id: "docs#a", serverID: "nucleic:docs", state: .failed),
            Self.status(id: "docs#b", serverID: "nucleic:docs", state: .running),
            Self.status(id: "api#a", serverID: "nucleic:api", state: .idle, name: "api"),
        ])

        #expect(merged.count == 2)
        #expect(merged["nucleic:docs"]?.state == .running)
        #expect(merged["nucleic:api"]?.state == .idle)
    }

    @Test func emptyInputMergesToEmpty() {
        #expect(MCPStatusMerge.byServerID([]).isEmpty)
    }

    /// A server running for one session is working; a stale failure from a torn-down session must
    /// not be what the dot reports.
    @Test func liveStatesOutrankTerminalOnes() {
        #expect(MCPStatusMerge.rank(.running) > MCPStatusMerge.rank(.starting))
        #expect(MCPStatusMerge.rank(.starting) > MCPStatusMerge.rank(.failed))
        #expect(MCPStatusMerge.rank(.failed) > MCPStatusMerge.rank(.missingRuntime))
        #expect(MCPStatusMerge.rank(.missingRuntime) > MCPStatusMerge.rank(.stopped))
        #expect(MCPStatusMerge.rank(.stopped) > MCPStatusMerge.rank(.idle))
    }

    @Test func failureBeatsACleanStop() {
        let merged = MCPStatusMerge.byServerID([
            Self.status(id: "docs#a", serverID: "nucleic:docs", state: .stopped),
            Self.status(id: "docs#b", serverID: "nucleic:docs", state: .failed),
        ])

        #expect(merged["nucleic:docs"]?.state == .failed)
        #expect(merged["nucleic:docs"]?.id == "docs#b")
    }

    /// Equal states resolve by id so the dot picks the same row every refresh instead of flickering
    /// between two equally-ranked sessions.
    @Test func equalStatesPickAStableWinnerRegardlessOfOrder() {
        let first = Self.status(id: "docs#a", serverID: "nucleic:docs", state: .running)
        let second = Self.status(id: "docs#b", serverID: "nucleic:docs", state: .running)

        #expect(MCPStatusMerge.byServerID([first, second])["nucleic:docs"]?.id == "docs#a")
        #expect(MCPStatusMerge.byServerID([second, first])["nucleic:docs"]?.id == "docs#a")
        #expect(MCPStatusMerge.preferred(first, second).id == "docs#a")
        #expect(MCPStatusMerge.preferred(second, first).id == "docs#a")
    }

    // MARK: - Repo-sourced review-and-enable

    private static func repoConfig(
        source: MCPServerSource = .mcpJSON,
        hash: String? = "hash-1",
        projectID: UUID? = nil,
        name: String = "docs",
        cwd: String? = "/repo"
    ) -> MCPServerConfig {
        MCPServerConfig(
            id: "\(source.rawValue):\(name)", name: name, source: source,
            transport: .stdio(
                command: "npx", args: ["-y", "docs-server"],
                env: ["TOKEN": .literal("super-secret"), "MODE": .literal("read")]),
            placement: .container, enabled: false, projectID: projectID, cwd: cwd,
            sourceContentHash: hash)
    }

    @Test func repoSourcedEntryWithoutAnOverrideAsksForReview() {
        let config = Self.repoConfig()

        #expect(MCPRepoSourced.trust(config: config, override: nil) == .notEnabled)
        #expect(
            MCPRepoSourced.statusText(config: config, override: nil)
                == "Found in /repo/.mcp.json — review and enable")
    }

    @Test func enablingWithTheReviewedHashReadsAsTrusted() {
        let config = Self.repoConfig()
        let override = MCPServerOverride(
            serverID: config.id, enabled: true, trustedContentHash: "hash-1")

        #expect(MCPRepoSourced.trust(config: config, override: override) == .trusted)
        #expect(
            MCPRepoSourced.statusText(config: config, override: override)
                == "Enabled from /repo/.mcp.json")
    }

    /// The point of the trust hash: a commit that edits `.mcp.json` re-arms the review gate rather
    /// than silently changing what an already-enabled entry executes.
    @Test func aChangedFileDemandsAnotherReview() {
        let config = Self.repoConfig(hash: "hash-2")
        let override = MCPServerOverride(
            serverID: config.id, enabled: true, trustedContentHash: "hash-1")

        #expect(MCPRepoSourced.trust(config: config, override: override) == .changed)
        #expect(
            MCPRepoSourced.statusText(config: config, override: override)
                == "/repo/.mcp.json changed since trusted — review again")
    }

    @Test func disablingDropsTrustEvenIfTheHashStillMatches() {
        let config = Self.repoConfig()
        let override = MCPServerOverride(
            serverID: config.id, enabled: false, trustedContentHash: "hash-1")

        #expect(MCPRepoSourced.trust(config: config, override: override) == .notEnabled)
    }

    @Test func claudeProjectEntriesNameTheirSourceFile() {
        let config = Self.repoConfig(source: .claudeProject)

        #expect(MCPRepoSourced.foundIn(config) == "~/.claude.json (/repo)")
        #expect(MCPRepoSourced.sources.contains(.claudeProject))
        #expect(MCPRepoSourced.sources.contains(.mcpJSON))
        #expect(!MCPRepoSourced.sources.contains(.claudeUser))
    }

    /// The review detail shows what would run and *which* variables get set — never their values,
    /// because a repo file can inline a token and this pane is not where it should be displayed.
    @Test func reviewDetailShowsVariableNamesButNotValues() {
        let detail = MCPRepoSourced.reviewDetail(Self.repoConfig())

        #expect(detail.contains("npx"))
        #expect(detail.contains("docs-server"))
        #expect(detail.contains("env: MODE, TOKEN"))
        #expect(!detail.contains("super-secret"))
    }

    @Test func httpReviewDetailShowsHeaderNamesOnly() throws {
        let url = try #require(URL(string: "https://example.com/mcp"))
        let config = MCPServerConfig(
            id: "mcpJSON:api", name: "api", source: .mcpJSON,
            transport: .http(
                url: url, headers: ["Authorization": .literal("Bearer super-secret")]),
            cwd: "/repo", sourceContentHash: "hash-1")

        let detail = MCPRepoSourced.reviewDetail(config)

        #expect(detail == "HTTP · https://example.com/mcp · headers: Authorization")
        #expect(!detail.contains("super-secret"))
    }

    @Test func repoSourcedEntriesGroupByProjectAndDropNonRepoSources() {
        let alpha = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
        let beta = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
        let unknown = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!
        let configs = [
            Self.repoConfig(projectID: beta, name: "beta"),
            Self.repoConfig(source: .claudeProject, projectID: alpha, name: "alphaTwo"),
            Self.repoConfig(projectID: alpha, name: "alphaOne"),
            Self.repoConfig(projectID: unknown, name: "orphan"),
            MCPServerConfig(
                id: "claudeUser:global", name: "global", source: .claudeUser,
                transport: .stdio(command: "global", args: [], env: [:])),
        ]

        let groups = MCPRepoSourced.grouped(configs, projectNames: [alpha: "Alpha", beta: "Beta"])

        #expect(groups.map(\.title) == ["Alpha", "Beta", "Other repositories"])
        #expect(groups[0].servers.map(\.name) == ["alphaOne", "alphaTwo"])
        #expect(groups[1].servers.map(\.name) == ["beta"])
        #expect(groups[2].servers.map(\.name) == ["orphan"])
        #expect(!groups.flatMap(\.servers).contains(where: { $0.name == "global" }))
    }

    @Test func placementCopyWarnsAboutSandboxAndSecrets() {
        #expect(
            MCPPlacementCopy.requiresSandbox
                == "Container placement requires a sandboxed project; this server will be skipped.")
        #expect(MCPPlacementCopy.secretsCaveat.contains("secrets"))
        #expect(MCPPlacementCopy.secretsCaveat.contains("host placement"))
    }
}
