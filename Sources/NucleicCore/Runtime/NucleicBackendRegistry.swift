import Foundation
import HydrangeaCore
import HydrangeaPluginACP
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import HydrangeaPluginGrok
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

private let backendRegistryLog = Logger(subsystem: "com.nucleic", category: "backends")

/// Which agent plugins this build links, keyed by `BackendID`: the app's conformer of the SDK's
/// `AgentPluginRegistry` (platform plan A2 P9a, folded into the SDK in P9e).
///
/// A plugin is installed under its `AgentPluginManifest` with the factory that builds its backends;
/// an id no installed plugin claims answers `Error.notInstalled(id)` and is never retargeted to
/// another backend. The two session factories (`NucleicApp`, `NucleicHeadless`) resolve every id here
/// through `backend(_:)`, and `AppStore` surfaces a `nil` as an unavailable session.
public struct NucleicBackendRegistry: AgentPluginRegistry {
    public typealias Factory = LinkedAgentPlugin.Factory
    public typealias Error = AgentPluginRegistryError
    public typealias Availability = AgentPluginAvailability

    public private(set) var claims: [BackendID: LinkedAgentPlugin] = [:]
    public let log: any HydrangeaLogSink

    /// An empty registry. `log` defaults to the app's "backends" category.
    public init(log: (any HydrangeaLogSink)? = nil) {
        self.log = log ?? NucleicLogSink(backendRegistryLog)
    }

    public init(linking plugins: [LinkedAgentPlugin], log: any HydrangeaLogSink) {
        self.log = log
        claims = Self.claims(of: plugins)
    }

    /// The plugins this build links, each with the factory that builds its backends. A `nil` factory
    /// leaves that plugin uninstalled, so its ids answer `notInstalled`.
    public static func linked(
        claude: Factory? = nil, codex: Factory? = nil, grok: Factory? = nil, acp: Factory? = nil,
        log: (any HydrangeaLogSink)? = nil
    ) -> NucleicBackendRegistry {
        linked(
            [
                claude.map { LinkedAgentPlugin(ClaudePlugin.manifest, factory: $0) },
                codex.map { LinkedAgentPlugin(CodexPlugin.manifest, factory: $0) },
                grok.map { LinkedAgentPlugin(GrokPlugin.manifest, factory: $0) },
                acp.map { LinkedAgentPlugin(ACPPlugin.manifest, factory: $0) },
            ],
            log: log ?? NucleicLogSink(backendRegistryLog))
    }

    /// Install `plugin` for every id it declares. A second claim on an id is a programming error.
    public mutating func install(_ plugin: AgentPluginManifest, factory: @escaping Factory) {
        let linked = LinkedAgentPlugin(plugin, factory: factory)
        for id in plugin.backends {
            precondition(claims[id] == nil, "\(id.rawValue) is already installed")
            claims[id] = linked
        }
    }
}
