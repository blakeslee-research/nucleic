import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("MCP configuration import") struct MCPConfigImporterTests {
    /// The canonical hash the importer is expected to stamp on the entry called `name`.
    private func expectedHash(entry name: String, in json: String, projectPath: String? = nil) throws -> String {
        let document = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let root = try #require(document.objectValue)
        let container = try projectPath.map { path -> [String: JSONValue] in
            let project = try #require(root["projects"]?.objectValue?[path]?.objectValue)
            return try #require(project["mcpServers"]?.objectValue)
        } ?? #require(root["mcpServers"]?.objectValue)
        return MCPCanonicalJSON.hash(try #require(container[name]))
    }

    @Test func importsClaudeRootProjectAndSSEEntries() throws {
        let projectID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let json = Data(#"""
            {
              "mcpServers": {
                "root": { "command": "root-tool", "args": ["--flag"], "env": { "A": "1" } },
                "events": { "type": "sse", "url": "https://example.com/sse", "headers": { "X-Test": "yes" } }
              },
              "projects": {
                "/repo": {
                  "mcpServers": {
                    "project": { "type": "http", "url": "https://example.com/mcp" }
                  }
                }
              }
            }
            """#.utf8)

        let result = try MCPConfigImporter.importClaudeUserConfig(
            json: json, projectPath: "/repo", projectID: projectID, environment: [:])

        #expect(result.warnings.isEmpty)
        #expect(result.configs.count == 3)
        let root = try #require(result.configs.first { $0.name == "root" })
        #expect(root.id == "claudeUser:root")
        #expect(root.source == .claudeUser)
        #expect(root.placement == .host)
        #expect(root.approvalMode == .gated)
        #expect(root.transport == .stdio(
            command: "root-tool", args: ["--flag"], env: ["A": .literal("1")]))

        let events = try #require(result.configs.first { $0.name == "events" })
        #expect(events.transport == .http(
            url: URL(string: "https://example.com/sse")!,
            headers: ["X-Test": .literal("yes")]))

        let project = try #require(result.configs.first { $0.name == "project" })
        #expect(project.id == "claudeProject:\(projectID.uuidString):project")
        #expect(project.projectID == projectID)
        #expect(project.cwd == "/repo")
    }

    @Test func claudeProjectWithoutIDUsesStablePathScope() throws {
        let json = Data(#"{"projects":{"/repo":{"mcpServers":{"local":{"command":"tool"}}}}}"#.utf8)
        let result = try MCPConfigImporter.importClaudeUserConfig(
            json: json, projectPath: "/repo", environment: [:])
        let config = try #require(result.configs.first)
        #expect(config.id == "claudeProject:path:/repo:local")
        #expect(config.projectID == nil)
        #expect(config.cwd == "/repo")
    }

    /// C1: anyone who can land a commit can edit `.mcp.json`, so the import is inert — disabled,
    /// container-placed, unexpanded, and stamped with the hash of exactly the bytes on disk.
    @Test func repoSuppliedMCPJSONImportsInertAndUnexpanded() throws {
        let projectID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let source = #"""
            { "mcpServers": {
              "expanded": {
                "command": "${BIN}/server",
                "args": ["--token=${TOKEN}", "${MISSING:-fallback}"],
                "env": { "ONE": "${VALUE}", "TWO": "${EMPTY:-default}" }
              },
              "remote": {
                "type": "http",
                "url": "https://example.com/mcp",
                "headers": { "Authorization": "Bearer ${TOKEN}" }
              }
            } }
            """#
        let json = Data(source.utf8)

        let result = try MCPConfigImporter.importMCPJSON(
            json: json,
            worktree: "/work/tree",
            projectID: projectID,
            environment: [
                "BIN": "/opt/bin", "TOKEN": "abc", "VALUE": "value", "EMPTY": "",
                "HOST": "example.com",
            ])

        #expect(result.warnings.isEmpty)
        #expect(result.configs.count == 2)
        let fileHash = MCPEnvExpansion.sha256Hex(json)
        for config in result.configs {
            #expect(!config.enabled)
            #expect(config.placement == .container)
            #expect(config.approvalMode == .gated)
            // Per entry, not per file.
            #expect(config.sourceContentHash == (try expectedHash(entry: config.name, in: source)))
            #expect(config.sourceContentHash != fileHash)
        }

        let expanded = try #require(result.configs.first { $0.name == "expanded" })
        #expect(expanded.cwd == "/work/tree")
        // Verbatim: the text the user reviews has to be the text on disk.
        #expect(expanded.transport == .stdio(
            command: "${BIN}/server",
            args: ["--token=${TOKEN}", "${MISSING:-fallback}"],
            env: ["ONE": .literal("${VALUE}"), "TWO": .literal("${EMPTY:-default}")]))
        let remote = try #require(result.configs.first { $0.name == "remote" })
        #expect(remote.transport == .http(
            url: URL(string: "https://example.com/mcp")!,
            headers: ["Authorization": .literal("Bearer ${TOKEN}")]))
    }

    /// The hash follows the file, so an edit to `.mcp.json` produces a different stamp and any
    /// previously recorded trust stops matching.
    @Test func editingRepoConfigChangesTheContentHash() throws {
        let projectID = UUID()
        func importHash(_ text: String) throws -> String? {
            try MCPConfigImporter.importMCPJSON(
                json: Data(text.utf8), worktree: "/work/tree", projectID: projectID,
                environment: [:]
            ).configs.first?.sourceContentHash
        }
        let before = try importHash(#"{"mcpServers":{"one":{"command":"tool"}}}"#)
        let after = try importHash(#"{"mcpServers":{"one":{"command":"tool","args":["--x"]}}}"#)
        #expect(before != nil)
        #expect(before != after)
    }

    /// The Claude *project* section describes servers for one checkout, and any tool with write
    /// access to the repo can ask Claude to add one. It is repo-supplied in every sense that matters,
    /// so it imports exactly as inertly as `.mcp.json`: disabled and container-placed.
    @Test func claudeProjectEntriesImportInertAndContainerPlaced() throws {
        let source = #"{"projects":{"/repo":{"mcpServers":{"local":{"command":"tool"}}}}}"#
        let result = try MCPConfigImporter.importClaudeUserConfig(
            json: Data(source.utf8), projectPath: "/repo", environment: [:])
        let config = try #require(result.configs.first)
        #expect(config.source == .claudeProject)
        #expect(!config.enabled)
        #expect(config.placement == .container)
        #expect(config.sourceContentHash
            == (try expectedHash(entry: "local", in: source, projectPath: "/repo")))
    }

    /// The user-authored top level of `~/.claude.json` is not repo-supplied: those entries the user
    /// wrote themselves, so they stay enabled, host-placed, and unhashed.
    @Test func claudeUserEntriesStayEnabledAndUnhashed() throws {
        let json = Data(#"{"mcpServers":{"mine":{"command":"tool"}}}"#.utf8)
        let result = try MCPConfigImporter.importClaudeUserConfig(
            json: json, projectPath: nil, environment: [:])
        let config = try #require(result.configs.first)
        #expect(config.enabled)
        #expect(config.placement == .host)
        #expect(config.sourceContentHash == nil)
    }

    /// The reason the hash is per entry: the Claude CLI rewrites `~/.claude.json` constantly, and a
    /// whole-file hash re-armed the review prompt every time it did. Only the entry's own definition
    /// counts — a neighbouring server, or any unrelated key in the file, does not.
    @Test func editingAnotherEntryInTheSameFileKeepsTrust() throws {
        func hash(_ text: String, entry: String = "one") throws -> String? {
            try MCPConfigImporter.importMCPJSON(
                json: Data(text.utf8), worktree: "/work/tree", projectID: UUID(), environment: [:]
            ).configs.first { $0.name == entry }?.sourceContentHash
        }
        let before = try hash(
            #"{"mcpServers":{"one":{"command":"tool"},"two":{"command":"other"}}}"#)
        let neighbourEdited = try hash(
            #"{"mcpServers":{"one":{"command":"tool"},"two":{"command":"other","args":["--x"]}}}"#)
        let selfEdited = try hash(
            #"{"mcpServers":{"one":{"command":"tool","args":["--x"]},"two":{"command":"other"}}}"#)

        #expect(before != nil)
        #expect(before == neighbourEdited)
        #expect(before != selfEdited)
    }

    /// The same property for the Claude config, where the noisy neighbours are the CLI's own keys.
    @Test func claudeCLIRewritesDoNotDisturbTheEntryHash() throws {
        func hash(_ text: String) throws -> String? {
            try MCPConfigImporter.importClaudeUserConfig(
                json: Data(text.utf8), projectPath: "/repo", environment: [:]
            ).configs.first { $0.source == .claudeProject }?.sourceContentHash
        }
        let before = try hash(#"""
            {"numStartups":3,"projects":{"/repo":{
              "history":["a"],"mcpServers":{"local":{"command":"tool"}}}}}
            """#)
        let afterCLIRewrite = try hash(#"""
            {"numStartups":4,"lastModel":"opus","projects":{"/repo":{
              "history":["a","b"],"mcpServers":{"local":{"command":"tool"}}}}}
            """#)
        let afterDefinitionEdit = try hash(#"""
            {"numStartups":3,"projects":{"/repo":{
              "history":["a"],"mcpServers":{"local":{"command":"tool","args":["--x"]}}}}}
            """#)

        #expect(before != nil)
        #expect(before == afterCLIRewrite)
        #expect(before != afterDefinitionEdit)
    }

    /// Canonicalisation means reformatting is not an edit: the same definition written with different
    /// whitespace and key order hashes the same, so a `jq`-tidied file does not demand a re-review.
    @Test func canonicalHashIgnoresWhitespaceAndKeyOrder() throws {
        func hash(_ text: String) throws -> String? {
            try MCPConfigImporter.importMCPJSON(
                json: Data(text.utf8), worktree: "/work/tree", projectID: UUID(), environment: [:]
            ).configs.first?.sourceContentHash
        }
        let compact = try hash(#"{"mcpServers":{"one":{"command":"tool","args":["--x"]}}}"#)
        let reformatted = try hash(#"""
            {
              "mcpServers": {
                "one": {
                  "args": [ "--x" ],
                  "command": "tool"
                }
              }
            }
            """#)
        #expect(compact != nil)
        #expect(compact == reformatted)
    }

    @Test func importsCodexStdioAndBearerHTTP() throws {
        let toml = """
            [mcp_servers.local]
            command = "npx"
            args = ["-y", "server"]
            env = { TOKEN = "literal", MODE = 'test' }
            cwd = "/repo"

            [mcp_servers.remote]
            url = "https://example.com/mcp"
            bearer_token_env_var = "REMOTE_TOKEN"
            """
        let result = try MCPConfigImporter.importCodexConfig(
            toml: toml, environment: ["REMOTE_TOKEN": "secret"])

        #expect(result.warnings.isEmpty)
        let local = try #require(result.configs.first { $0.name == "local" })
        #expect(local.transport == .stdio(
            command: "npx", args: ["-y", "server"],
            env: ["TOKEN": .literal("literal"), "MODE": .literal("test")]))
        #expect(local.cwd == "/repo")
        let remote = try #require(result.configs.first { $0.name == "remote" })
        #expect(remote.enabled)
        #expect(remote.transport == .http(
            url: URL(string: "https://example.com/mcp")!,
            headers: ["Authorization": .literal("Bearer secret")]))
    }

    @Test func missingCodexBearerDisablesAndWarns() throws {
        let result = try MCPConfigImporter.importCodexConfig(
            toml: """
                [mcp_servers.remote]
                url = "https://example.com/mcp"
                bearer_token_env_var = "ABSENT"
                """,
            environment: [:])
        let remote = try #require(result.configs.first)
        #expect(!remote.enabled)
        #expect(result.warnings.count == 1)
        #expect(remote.transport == .http(
            url: URL(string: "https://example.com/mcp")!,
            headers: ["Authorization": .literal("Bearer ${ABSENT}")]))
    }

    @Test func invalidAndReservedNamesAreSkippedWithWarnings() throws {
        let json = Data(#"""
            { "mcpServers": {
              "valid-name": { "command": "ok" },
              "bad name": { "command": "no" },
              "nucleic": { "command": "no" }
            } }
            """#.utf8)
        let result = try MCPConfigImporter.importClaudeUserConfig(
            json: json, projectPath: nil, environment: [:])

        #expect(result.configs.map(\.name) == ["valid-name"])
        #expect(result.warnings.count == 2)
    }
}
