import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The daemon's backends, keyed by the closed `BackendID` enum (A2 plan §4.1; no wire change). A
/// backend whose plugin target this build does not link reports "not installed on this host". Until
/// the plugin targets land (A2 P9a-d) that is every backend.
///
/// There is no stub `AgentBackend` for an absent one yet: `AgentBackend.id` is a static
/// requirement, so one stub type cannot stand for nine ids. `makeBackend` throws instead, which a
/// caller surfaces as the session's unavailable-backend state.
public struct HydrangeadPluginRegistry: Sendable {
    public typealias Factory = @Sendable (any HydrangeaRuntimeHost) -> any AgentBackend

    public enum Availability: Sendable, Equatable {
        case installed
        case notInstalled(reason: String)
    }

    /// Every id, in declaration order. `ordinal(of:)` switches over the enum, so a new case fails
    /// to compile here until it is listed.
    public static let allBackends: [BackendID] = [
        .claudeCode, .codex, .codexExec, .grok, .opencode, .hermes, .cursorAgent, .openclaw, .acp,
    ]

    static func ordinal(of id: BackendID) -> Int {
        switch id {
        case .claudeCode: return 0
        case .codex: return 1
        case .codexExec: return 2
        case .grok: return 3
        case .opencode: return 4
        case .hermes: return 5
        case .cursorAgent: return 6
        case .openclaw: return 7
        case .acp: return 8
        }
    }

    private var factories: [BackendID: Factory] = [:]

    public init() {}

    /// Link a backend. A second claim on an id is a programming error.
    public mutating func install(_ id: BackendID, factory: @escaping Factory) {
        precondition(factories[id] == nil, "\(id.rawValue) is already installed")
        factories[id] = factory
    }

    public static func notInstalledReason(_ id: BackendID) -> String {
        "\(id.rawValue) is not installed on this host"
    }

    public func availability(_ id: BackendID) -> Availability {
        factories[id] == nil ? .notInstalled(reason: Self.notInstalledReason(id)) : .installed
    }

    /// The installed ids, in declaration order (what presence advertises later).
    public var installed: [BackendID] {
        Self.allBackends.filter { factories[$0] != nil }
    }

    /// A backend for `id` on `host`; throws `BackendError.unsupported` for one not installed.
    public func makeBackend(_ id: BackendID, host: any HydrangeaRuntimeHost) throws
        -> any AgentBackend
    {
        guard let factory = factories[id] else {
            throw BackendError.unsupported(Self.notInstalledReason(id))
        }
        return factory(host)
    }

    /// Every id with its availability, in declaration order.
    public var report: [(BackendID, Availability)] {
        Self.allBackends.sorted { Self.ordinal(of: $0) < Self.ordinal(of: $1) }
            .map { ($0, availability($0)) }
    }
}
