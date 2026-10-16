import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginGrok

/// The Grok plugin's manifest, command line and project MCP config core (A2 P9b), with the host's
/// spellings supplied as data. The app's own spellings stay pinned by `GrokMCPConfigTests`,
/// `FakeGrokContractTests` and `BackendLaunchGoldenTests` over the app adapters.
@Suite struct GrokPluginTests {
    @Test func manifestServesGrokOnly() {
        #expect(GrokPlugin.manifest.name == "grok")
        #expect(GrokPlugin.manifest.backends == [.grok])
    }

    @Test func argumentsKeepTheirOrderAndNoSubagentsLast() {
        let args = GrokCommandLine.arguments(
            prompt: "hi", model: "grok-build", reasoningEffort: "high", permissionMode: "default",
            resumeSessionID: "s-1", fork: true, extraArgs: ["--subagents"],
            nativeSubagentsDisabled: true)
        #expect(args == [
            "-p", "hi", "--output-format", "streaming-json", "--permission-mode", "default",
            "--model", "grok-build", "--reasoning-effort", "high", "--resume", "s-1",
            "--fork-session", "--subagents", "--no-subagents",
        ])
        #expect(GrokCommandLine.arguments(
            prompt: "hi", model: "", reasoningEffort: nil, permissionMode: "default",
            resumeSessionID: "", fork: true, extraArgs: [])
            == ["-p", "hi", "--output-format", "streaming-json", "--permission-mode", "default"])
    }

    @Test func promptTextLeadsWithTheHostLabel() {
        let input = AgentInput(parts: [.text("do it"), .context(label: "file", body: "x")])
        #expect(GrokCommandLine.promptText(input, systemPrompt: "rules", instructionsLabel: "Host")
            == "[Host]\nrules\n\ndo it\n\n[file]\nx")
        #expect(GrokCommandLine.promptText(input, systemPrompt: "", instructionsLabel: "Host")
            == "do it\n\n[file]\nx")
    }

    @Test func normalizesNativeNamesAndMirrorsPath() {
        let read = GrokCommandLine.normalizedTool(
            "read_file", input: .object(["path": .string("/a")]))
        #expect(read.name == "Read")
        #expect(read.input["file_path"]?.stringValue == "/a")
        #expect(GrokCommandLine.normalizedTool("use_tool", input: .object([:])).name == "use_tool")
    }

    @Test func gatedServerMatchingIsPrefixOnly() {
        let names: Set<String> = ["host", "git"]
        #expect(GrokCommandLine.concernsGatedServer("host__knowledge_add", serverNames: names))
        #expect(GrokCommandLine.concernsGatedServer("mcp__git__push", serverNames: names))
        #expect(!GrokCommandLine.concernsGatedServer("git.push", serverNames: names))
        #expect(!GrokCommandLine.concernsGatedServer("git: push", serverNames: names))
        #expect(!GrokCommandLine.concernsGatedServer("hostile__x", serverNames: names))
    }

    @Test func projectConfigUsesTheHostMarkersAndRestoresTheUserFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-grok-mcp-\(UUID().uuidString)")
        let grok = root.appendingPathComponent(".grok")
        try FileManager.default.createDirectory(at: grok, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let userText = "[permissions]\nallow = []\n"
        try userText.write(
            to: grok.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let markers = GrokMCPConfig.Markers(begin: "# >>> host >>>", end: "# <<< host <<<")
        let sections = MCPClientConfig.grokSections(
            serverName: "host", serverURL: "http://127.0.0.1:9/mcp", token: "t", servers: [])
        let config = try GrokMCPConfig.generate(
            inWorktree: root.path, sections: sections, markers: markers)
        let toml = try String(contentsOf: config.configPath, encoding: .utf8)
        #expect(toml.hasPrefix(userText + "\n# >>> host >>>\n[mcp_servers.host]"))
        #expect(toml.hasSuffix("# <<< host <<<\n"))
        #expect(GrokMCPConfig.stripping(toml, markers: markers) == "[permissions]\nallow = []\n")

        config.cleanup()
        #expect(try String(contentsOf: config.configPath, encoding: .utf8) == "[permissions]\nallow = []\n")
    }
}
