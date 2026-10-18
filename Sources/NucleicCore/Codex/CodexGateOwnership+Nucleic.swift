import Foundation
import HydrangeaPluginCodex

/// Nucleic's spellings for the Codex plugin's gate-ownership overrides (platform plan A2 P9a). The
/// plugin's `CodexGateOwnership` takes the server name, token variable and servers as host data; these
/// thin adapters keep the pre-move entry points, pinned to the `nucleic` server and Nucleic's launch
/// document, so `NucleicToolEndpoint`, the tool-list golden and the argument tests read unchanged.
extension CodexGateOwnership {
    /// The env var carrying the per-session MCP bearer token, so it stays out of any config file.
    public static let tokenEnvVar = "NUCLEIC_MCP_TOKEN"

    /// ``hostMCPArgs(serverName:port:tokenEnvVar:)`` for Nucleic's `nucleic` server: Nucleic's own
    /// MCP tools (`host_exec`, the VM tools, `linux_container`, …) pre-approved and unbounded.
    public static func nucleicMCPArgs(port: UInt16) -> [String] {
        hostMCPArgs(serverName: NucleicToolEndpoint.serverName, port: port, tokenEnvVar: tokenEnvVar)
    }

    /// ``mcpServerArgs(servers:tokenEnvVar:exec:)`` over the user MCP servers in Nucleic's launch
    /// document, exposed the way `NucleicToolEndpoint` advertises them on `port`.
    public static func mcpServerArgs(
        spec: MCPLaunchSpec,
        port: UInt16,
        tokenEnvVar: String,
        exec: Bool
    ) -> (args: [String], harnessEnv: [String: String], warnings: [String]) {
        mcpServerArgs(
            servers: NucleicToolEndpoint.servers(for: spec, port: port), tokenEnvVar: tokenEnvVar,
            exec: exec)
    }
}
