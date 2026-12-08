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

}
