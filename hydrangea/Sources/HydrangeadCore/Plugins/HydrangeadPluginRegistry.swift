import Foundation
import HydrangeaPluginACP
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import HydrangeaPluginGrok
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeadControl

/// The daemon's backends: the SDK's ``AgentPluginRegistry`` keyed by the closed `BackendID` enum
/// (A2 plan §4.1; no wire change), linking the four plugin targets this build contains.
///
/// The plugin targets hold the pure halves of their backends (decoders, command lines, step
/// boundaries); the backends themselves still construct app-side (A2 P11). So the daemon links the
/// four *manifests* — which ids each plugin serves — but holds no constructor for any of them yet.
/// A manifest without a constructor is `pending`: it appears in ``plugins`` and in `--check`, it is
/// not in ``claims``, and every id it serves answers
/// ``AgentPluginRegistryError/notInstalled(_:)`` ("<id> is not installed on this host") like an id
/// no plugin serves. There is no stub `AgentBackend` (owner decision 2026-10-16: `AgentBackend.id`
/// is a static requirement, so one stub type cannot stand for nine ids). When P11 lands, the
/// daemon passes each plugin's `LinkedAgentPlugin` (manifest and factory) to ``init(linking:log:)``
/// in place of its manifest here, and nothing else changes.
public struct HydrangeadPluginRegistry: AgentPluginRegistry {
    /// A plugin this build contains, and whether the daemon can build its backends.
    public struct Plugin: Sendable, Equatable {
        public let name: String
        public let backends: [BackendID]
        /// False while the backend constructor is still app-side (A2 P11).
        public let runnable: Bool

        public var availability: String {
            runnable ? "installed" : "not available: backend constructor lands with A2 P11"
        }
    }

    /// Per-id availability, for the control status and `--check`.
    public enum Availability: Sendable, Equatable {
        case installed(plugin: String)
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

    /// The manifests of the four plugin targets this build links, in the order `--check` lists them.
    public static let linkedManifests: [AgentPluginManifest] = [
        ClaudePlugin.manifest, CodexPlugin.manifest, GrokPlugin.manifest, ACPPlugin.manifest,
    ]

    public let claims: [BackendID: LinkedAgentPlugin]
    public let log: any HydrangeaLogSink
    /// Manifests linked without a backend constructor.
    public let pending: [AgentPluginManifest]

    /// A registry whose plugins are all runnable: exactly `plugins`, nothing pending.
    public init(linking plugins: [LinkedAgentPlugin], log: any HydrangeaLogSink) {
        self.init(linking: plugins, pending: [], log: log)
    }

    /// `plugins` runnable plus `pending` manifests with no constructor. An id served twice,
    /// across both, is a programming error.
    public init(
        linking plugins: [LinkedAgentPlugin], pending: [AgentPluginManifest],
        log: any HydrangeaLogSink
    ) {
        let claims = Self.claims(of: plugins)
        var seen = Set(claims.keys)
        for manifest in pending {
            for id in manifest.backends {
                precondition(seen.insert(id).inserted, "\(id.rawValue) is already installed")
            }
        }
        self.claims = claims
        self.pending = pending
        self.log = log
    }

    /// What the daemon links today: the four plugin manifests, no backend constructors.
    public init(log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()) {
        self.init(linking: [], pending: Self.linkedManifests, log: log)
    }

    /// The registry with no plugin linked at all (every id "not installed").
    public static func unlinked(log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()) -> Self {
        Self(linking: [], pending: [], log: log)
    }

    /// The text for an id nothing serves: the SDK's, not a daemon spelling.
    public static func notInstalledReason(_ id: BackendID) -> String {
        AgentPluginRegistryError.notInstalled(id).description
    }

    /// The control answer for a session whose backend this host cannot build.
    public static func notInstalledError(_ id: BackendID, session: SessionID? = nil)
        -> ControlError
    {
        ControlError(
            code: .notInstalled, message: notInstalledReason(id), backend: id, sessionID: session)
    }

    /// Every linked plugin: the runnable ones by name, then the pending ones in link order.
    public var plugins: [Plugin] {
        let runnable = Dictionary(grouping: claims.values, by: { $0.manifest.name })
            .compactMap { $0.value.first?.manifest }
            .sorted { $0.name < $1.name }
            .map { Plugin(name: $0.name, backends: $0.backends, runnable: true) }
        return runnable
            + pending.map { Plugin(name: $0.name, backends: $0.backends, runnable: false) }
    }

    /// Every id with its availability, in declaration order.
    public var report: [(BackendID, Availability)] {
        Self.allBackends.sorted { Self.ordinal(of: $0) < Self.ordinal(of: $1) }.map { id in
            switch availability(id) {
            case .installed(let plugin): return (id, .installed(plugin: plugin))
            case .notInstalled: return (id, .notInstalled(reason: Self.notInstalledReason(id)))
            }
        }
    }
}
