import Foundation
import HydrangeaPluginGrok

/// Nucleic's spellings over the Grok plugin's `GrokMCPConfig` core (platform plan A2 P9b): the MCP
/// server name, the sentinel markers around Nucleic's block, and the launch-spec rendering the app's
/// tests state configs in. The plugin takes all three as data.
extension GrokMCPConfig {
    /// The MCP server name Grok will qualify tool names with (`nucleic__nucleic_knowledge_add`).
    public static let serverName = "nucleic"

    static let beginMarker = "# >>> nucleic (managed by Nucleic; do not edit) >>>"
    static let endMarker = "# <<< nucleic <<<"

    /// Nucleic's sentinel lines.
    static let nucleicMarkers = Markers(begin: beginMarker, end: endMarker)

    public static func generate(
        inWorktree worktreePath: String,
        serverURL: String,
        token: String,
        launchSpec: MCPLaunchSpec? = nil
    ) throws -> GrokMCPConfig {
        try generate(
            inWorktree: worktreePath,
            sections: renderedSections(serverURL: serverURL, token: token, launchSpec: launchSpec))
    }

    /// Write the tables the plugin kit rendered from a leased endpoint
    /// (``MCPClientConfig/grokSections(_:)``) into the project config, inside Nucleic's markers.
    public static func generate(
        inWorktree worktreePath: String, sections: MCPClientConfig.GrokSections
    ) throws -> GrokMCPConfig {
        try generate(inWorktree: worktreePath, sections: sections, markers: nucleicMarkers)
    }

    /// The tables for a launch spec as the app's tests state it, rendered by the plugin kit over the
    /// servers the host would advertise for it: bridged servers at `serverURL`'s host, workspace
    /// servers through the shared launch wrapper.
    static func renderedSections(
        serverURL: String, token: String, launchSpec: MCPLaunchSpec?
    ) -> MCPClientConfig.GrokSections {
        let servers = NucleicToolEndpoint.servers(for: launchSpec, port: 0).map { server in
            guard case .http = server.transport else { return server }
            return AdvertisedServer(
                name: server.name,
                transport: .http(
                    url: bridgedServerURL(serverURL: serverURL, name: server.name), bearerEnv: nil),
                autoApprove: server.autoApprove, workspace: server.workspace)
        }
        return MCPClientConfig.grokSections(
            serverName: serverName, serverURL: serverURL, token: token, servers: servers)
    }

    /// Nucleic's marker-delimited block around a set of rendered tables (the plugin's
    /// ``block(sections:markers:)``). A server that needs a working directory or carries secrets is
    /// launched through ``MCPContainerServer/shellLaunch(secretEnvPrefix:)``.
    static func block(sections: MCPClientConfig.GrokSections) -> (text: String, harnessEnv: [String: String]) {
        block(sections: sections, markers: nucleicMarkers)
    }

    static func block(
        serverURL: String, token: String, launchSpec: MCPLaunchSpec? = nil
    ) -> (text: String, harnessEnv: [String: String]) {
        block(sections: renderedSections(serverURL: serverURL, token: token, launchSpec: launchSpec))
    }

    static func bridgedServerURL(serverURL: String, name: String) -> String {
        let trimmed = serverURL.hasSuffix("/") ? String(serverURL.dropLast()) : serverURL
        let baseURL = trimmed.hasSuffix("/mcp") ? String(trimmed.dropLast(4)) : trimmed
        return baseURL + MCPLaunchSpec.bridgedPath(for: name)
    }

    /// Remove every Nucleic-owned block (the plugin's ``stripping(_:markers:)``).
    static func stripping(_ text: String) -> String {
        stripping(text, markers: nucleicMarkers)
    }

    /// Grok's TOML escapes live in the plugin kit, which renders the tables. Kept as the names this
    /// file's tests and callers use.
    static func tomlString(_ value: String) -> String { MCPClientConfig.grokString(value) }

    static func tomlKey(_ value: String) -> String { MCPClientConfig.grokKey(value) }

    static func tomlArray(_ values: [String]) -> String { MCPClientConfig.grokArray(values) }
}
