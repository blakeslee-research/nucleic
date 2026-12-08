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

    /// The review detail shows what would run and *which* variables get set — never their values,
    /// because a repo file can inline a token and this pane is not where it should be displayed.
    @Test func reviewDetailShowsVariableNamesButNotValues() {
        let detail = MCPRepoSourced.reviewDetail(Self.repoConfig())

        #expect(detail.contains("npx"))
        #expect(detail.contains("docs-server"))
        #expect(detail.contains("env: MODE, TOKEN"))
        #expect(!detail.contains("super-secret"))
    }

}
