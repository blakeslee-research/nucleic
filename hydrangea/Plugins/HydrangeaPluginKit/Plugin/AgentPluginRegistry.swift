import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// One plugin a host links: its manifest and the factory that builds its backends.
public struct LinkedAgentPlugin: Sendable {
    /// Builds the backend for one of the manifest's ids.
    public typealias Factory = @Sendable (BackendID) -> any AgentBackend

    public let manifest: AgentPluginManifest
    public let factory: Factory

    public init(_ manifest: AgentPluginManifest, factory: @escaping Factory) {
        self.manifest = manifest
        self.factory = factory
    }
}

/// Whether a backend id has a linked plugin.
public enum AgentPluginAvailability: Sendable, Equatable {
    /// Served by the named plugin.
    case installed(plugin: String)
    case notInstalled(BackendID)
}

/// Why a registry could not build a backend.
public enum AgentPluginRegistryError: Error, Equatable, Sendable, LocalizedError,
    CustomStringConvertible
{
    /// No linked plugin claims the id. A host surfaces the session as unavailable with this text
    /// rather than building a different backend (owner decision 2026-10-16: no stub backend type).
    case notInstalled(BackendID)

    public var errorDescription: String? { description }

    /// The same text, so an interpolated `"\(error)"` reads as the sentence.
    public var description: String {
        switch self {
        case .notInstalled(let id): return "\(id.rawValue) is not installed on this host"
        }
    }
}

/// The agent plugins a host links, keyed by `BackendID` (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md
/// §4.1, slice P9e).
///
/// A conformer stores its claims and a log sink; resolution is shared. An id no linked plugin claims
/// answers ``AgentPluginRegistryError/notInstalled(_:)`` and is never retargeted to another backend.
/// A second claim on an id is a programming error. The app's `NucleicBackendRegistry` and
/// `hydrangead`'s registry are the two conformers.
public protocol AgentPluginRegistry: Sendable {
    /// Every claimed id with the plugin that claims it.
    var claims: [BackendID: LinkedAgentPlugin] { get }
    /// Where a miss is reported.
    var log: any HydrangeaLogSink { get }

    /// A registry linking exactly `plugins`.
    init(linking plugins: [LinkedAgentPlugin], log: any HydrangeaLogSink)
}

extension AgentPluginRegistry {
    /// `plugins` keyed by every id each declares. A second claim on an id is a precondition failure.
    public static func claims(of plugins: [LinkedAgentPlugin]) -> [BackendID: LinkedAgentPlugin] {
        var claims: [BackendID: LinkedAgentPlugin] = [:]
        for plugin in plugins {
            for id in plugin.manifest.backends {
                precondition(claims[id] == nil, "\(id.rawValue) is already installed")
                claims[id] = plugin
            }
        }
        return claims
    }

    /// A registry over the plugins that are present; a `nil` entry is a plugin this build does not
    /// link, so its ids answer `notInstalled`.
    public static func linked(
        _ plugins: [LinkedAgentPlugin?], log: any HydrangeaLogSink
    ) -> Self {
        Self(linking: plugins.compactMap { $0 }, log: log)
    }

    /// The ids some linked plugin serves, sorted by raw value (what a runner advertises).
    public var installed: [BackendID] {
        claims.keys.sorted { $0.rawValue < $1.rawValue }
    }

    public func availability(_ id: BackendID) -> AgentPluginAvailability {
        claims[id].map { .installed(plugin: $0.manifest.name) } ?? .notInstalled(id)
    }

    /// A backend for `id` from the plugin that claims it.
    public func makeBackend(_ id: BackendID) throws -> any AgentBackend {
        guard let plugin = claims[id] else { throw AgentPluginRegistryError.notInstalled(id) }
        return plugin.factory(id)
    }

    /// ``makeBackend(_:)``, or `nil` with the miss logged: the shape a host's session factory takes,
    /// where `nil` means "surface this session as unavailable".
    public func backend(_ id: BackendID) -> (any AgentBackend)? {
        do {
            return try makeBackend(id)
        } catch {
            log.error("\(error)")
            return nil
        }
    }
}
