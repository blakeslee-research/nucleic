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
