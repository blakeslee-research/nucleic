import Foundation
import HydrangeaCore
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

private let backendRegistryLog = Logger(subsystem: "com.nucleic", category: "backends")

/// Which agent plugins this build links, keyed by `BackendID` (platform plan A2 P9a; the SDK's
/// `AgentPluginRegistry` replaces it in P9e).
///
/// A plugin is installed under its `AgentPluginManifest` with the factory that builds its backends;
/// an id no installed plugin claims answers `Error.notInstalled(id)` and is never retargeted to
/// another backend. The two factory switches (`NucleicApp`, `NucleicHeadless`) consult it for the ids
/// that have a plugin and, until `AppStore.BackendFactory` can surface an unavailable session (P9e),
/// fall back to constructing the backend themselves on a miss, which the registry logs.
public struct NucleicBackendRegistry: Sendable {
    public typealias Factory = @Sendable (BackendID) -> any AgentBackend

    public enum Error: Swift.Error, Equatable, Sendable, LocalizedError {
        case notInstalled(BackendID)

        public var errorDescription: String? {
            switch self {
            case .notInstalled(let id): return "\(id.rawValue) is not installed on this host"
            }
        }
    }

    public enum Availability: Sendable, Equatable {
        /// Served by the named plugin.
        case installed(plugin: String)
        case notInstalled(BackendID)
    }

    private var plugins: [BackendID: (name: String, factory: Factory)] = [:]
    private let log: any HydrangeaLogSink

    /// `log` defaults to the app's "backends" category.
    public init(log: (any HydrangeaLogSink)? = nil) {
        self.log = log ?? NucleicLogSink(backendRegistryLog)
    }

    /// The plugins this build links, each with the factory that builds its backends. A `nil` factory
    /// leaves that plugin uninstalled, so its ids answer `notInstalled`.
    public static func linked(
        codex: Factory? = nil, grok: Factory? = nil, acp: Factory? = nil,
        log: (any HydrangeaLogSink)? = nil
    ) -> NucleicBackendRegistry {
        var registry = NucleicBackendRegistry(log: log)
        if let codex { registry.install(CodexPlugin.manifest, factory: codex) }
        if let grok { registry.install(GrokPlugin.manifest, factory: grok) }
        if let acp { registry.install(ACPPlugin.manifest, factory: acp) }
        return registry
    }

    /// Install `plugin` for every id it declares. A second claim on an id is a programming error.
    public mutating func install(_ plugin: AgentPluginManifest, factory: @escaping Factory) {
        for id in plugin.backends {
            precondition(plugins[id] == nil, "\(id.rawValue) is already installed")
            plugins[id] = (plugin.name, factory)
        }
    }

    public func availability(_ id: BackendID) -> Availability {
        plugins[id].map { .installed(plugin: $0.name) } ?? .notInstalled(id)
    }

    /// A backend for `id` from the plugin that claims it.
    public func makeBackend(_ id: BackendID) throws -> any AgentBackend {
        guard let plugin = plugins[id] else { throw Error.notInstalled(id) }
        return plugin.factory(id)
    }

    /// ``makeBackend(_:)``, or `fallback(id)` when no installed plugin claims `id`. The miss is
    /// logged, since in the app it means a plugin the build should link is missing.
    public func makeBackend(_ id: BackendID, fallback: Factory) -> any AgentBackend {
        guard let plugin = plugins[id] else {
            log.error("\(id.rawValue) is not installed on this host; building its backend directly")
            return fallback(id)
        }
        return plugin.factory(id)
    }
}
