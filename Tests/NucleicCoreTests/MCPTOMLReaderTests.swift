import Foundation
import Testing

@testable import NucleicCore

@Suite("MCP TOML subset reader") struct MCPTOMLReaderTests {
    @Test func parsesHeadersDottedAndQuotedKeys() throws {
        let parsed = try MCPTOMLReader.parse("""
            [mcp_servers."my server"]
            command = "tool"

            [mcp_servers.plain.env]
            TOKEN = 'literal'
            "dotted.key" = "kept together"
            """)

        #expect(parsed["mcp_servers"]?["my server"]?["command"] == "tool")
        #expect(parsed["mcp_servers"]?["plain"]?["env"]?["TOKEN"] == "literal")
        #expect(parsed["mcp_servers"]?["plain"]?["env"]?["dotted.key"] == "kept together")
    }

    @Test func parsesStringsEscapesIntegersAndBooleans() throws {
        let parsed = try MCPTOMLReader.parse(#"""
            [values]
            basic = "line\nquote: \"yes\" slash: \\ tab:\t unicode:\u0041"
            literal = 'C:\Users\name'
            count = 1_024
            enabled = true
            disabled = false # trailing comment
            """#)

        #expect(parsed["values"]?["basic"] == .string("line\nquote: \"yes\" slash: \\ tab:\t unicode:A"))
        #expect(parsed["values"]?["literal"] == .string(#"C:\Users\name"#))
        #expect(parsed["values"]?["count"] == .number(1024))
        #expect(parsed["values"]?["enabled"] == true)
        #expect(parsed["values"]?["disabled"] == false)
    }

    @Test func parsesArraysInlineTablesAndComments() throws {
        let parsed = try MCPTOMLReader.parse("""
            # leading comment
            [mcp_servers.demo]
            args = ["one", 'two', "three#still-value",]
            env = { A = "a", B = 'b' } # comment

            [[ignored.entries]]
            command = "not-visible"

            [visible]
            value = 7
            """)

        #expect(parsed["mcp_servers"]?["demo"]?["args"] == ["one", "two", "three#still-value"])
        #expect(parsed["mcp_servers"]?["demo"]?["env"]?["A"] == "a")
        #expect(parsed["mcp_servers"]?["demo"]?["env"]?["B"] == "b")
        #expect(parsed["ignored"] == nil)
        #expect(parsed["visible"]?["value"] == 7)
    }

    /// M6: `~/.codex/config.toml` is Codex's file. It is full of TOML this reader does not model,
    /// and none of it may cost the user the MCP servers defined alongside it.
    @Test func unmodelledCodexConfigurationNeverCostsTheMCPServers() {
        let document = MCPTOMLReader.parseLenient(#"""
            model = "gpt-5-codex"
            approval_policy = "on-request"
            temperature = 0.35
            last_run = 1979-05-27T07:32:00Z
            notice = """
            multi-line
            banner text
            """

            [tui]
            theme = "dark"
            ratio = 1.5e3

            [[profiles]]
            name = "work"
            command = "should-not-leak"

            [[profiles]]
            name = "home"

            [mcp_servers.local]
            command = "npx"
            args = [
              "-y",
              "some-server",
            ]
            env = { TOKEN = "literal" }

            [mcp_servers.remote]
            url = "https://example.com/mcp"
            startup_timeout_sec = 20.0
            """#)

        // Everything the importer actually needs survived.
        #expect(document.values["mcp_servers"]?["local"]?["command"] == "npx")
        #expect(document.values["mcp_servers"]?["local"]?["args"] == ["-y", "some-server"])
        #expect(document.values["mcp_servers"]?["local"]?["env"]?["TOKEN"] == "literal")
        #expect(document.values["mcp_servers"]?["remote"]?["url"] == "https://example.com/mcp")

        // Unmodelled scalars are kept rather than thrown, and the array tables did not fold their
        // keys into whatever table happened to precede them.
        #expect(document.values["temperature"] == .number(0.35))
        #expect(document.values["last_run"] == .string("1979-05-27T07:32:00Z"))
        #expect(document.values["notice"] == .string("multi-line\nbanner text\n"))
        #expect(document.values["tui"]?["ratio"] == .number(1500))
        #expect(document.values["profiles"] == nil)
        #expect(document.values["tui"]?["command"] == nil)
        #expect(document.values["mcp_servers"]?["remote"]?["command"] == nil)

        // None of that is actionable from Nucleic, so none of it is reported.
        #expect(document.warnings.isEmpty)
    }

    /// A drop that *does* affect an MCP server is reported, with the line it happened on.
    @Test func dropsThatAffectMCPServersAreReportedWithTheirLineNumber() {
        let document = MCPTOMLReader.parseLenient("""
            [tui]
            broken line without an equals sign

            [mcp_servers.good]
            command = "tool"

            [mcp_servers.bad
            command = "never-runs"

            [mcp_servers.other]
            args = ["unterminated
            """)

        #expect(document.values["mcp_servers"]?["good"]?["command"] == "tool")
        #expect(document.values["mcp_servers"]?["bad"] == nil)
        // The keys under the malformed header are dropped, not filed under the previous server.
        #expect(document.values["mcp_servers"]?["good"]?["command"] == "tool")
        #expect(document.values["mcp_servers"]?["other"]?["args"] == nil)

        #expect(document.warnings.count == 2)
        #expect(document.warnings[0]
            == "Malformed TOML table header on line 7: [mcp_servers.bad")
        #expect(document.warnings[1].hasPrefix("Unsupported TOML value on line 11:"))
        // The unrelated broken line in `[tui]` is not the user's problem here.
        #expect(!document.warnings.contains { $0.contains("broken line") })
    }

    /// `parse` stays the thin wrapper: same values, warnings discarded.
    @Test func parseReturnsTheLenientValues() throws {
        let text = """
            [mcp_servers.demo]
            command = "tool"
            weird = 2026-01-01
            """
        #expect(try MCPTOMLReader.parse(text) == MCPTOMLReader.parseLenient(text).values)
    }
}
