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
/// Each plugin is linked as a `LinkedAgentPlugin`: its manifest and the constructor of its
/// backends. A backend is built for one session, because the host it is handed carries that
/// session's approval broker (the one the control socket's approval verbs answer), so the registry
/// is *bound* to a session before it makes a backend: ``bound(to:)``. The registry the daemon
/// holds for availability and `--check` is bound to a placeholder session no backend ever runs
/// under; the session controller binds a fresh one per start.
///
/// An id no linked plugin serves answers ``AgentPluginRegistryError/notInstalled(_:)``
/// ("<id> is not installed on this host"). There is no stub `AgentBackend` (owner decision
/// 2026-10-16: `AgentBackend.id` is a static requirement, so one stub type cannot stand for nine
/// ids). A manifest linked without a constructor is `pending`: it shows in ``plugins`` and in
/// `--check`, not in ``claims``, and its ids answer `notInstalled` like any other.
public struct HydrangeadPluginRegistry: AgentPluginRegistry {
    /// A plugin this build contains, and whether the daemon can build its backends.
    public struct Plugin: Sendable, Equatable {
        public let name: String
        public let backends: [BackendID]
        /// False for a manifest linked without a backend constructor.
        public let runnable: Bool

        public var availability: String {
            runnable ? "installed" : "not available: linked without a backend constructor"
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
        .antigravity,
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
        case .antigravity: return 9
        }
    }

    /// The manifests of the four plugin targets this build links, in the order `--check` lists them.
    public static let linkedManifests: [AgentPluginManifest] = [
        ClaudePlugin.manifest, CodexPlugin.manifest, GrokPlugin.manifest, ACPPlugin.manifest,
    ]

    /// The session a registry that was never bound to one builds its backends for.
    public static let unboundSession = SessionID(rawValue: "hydrangead-unbound")

    public let claims: [BackendID: LinkedAgentPlugin]
    public let log: any HydrangeaLogSink
    /// Manifests linked without a backend constructor.
    public let pending: [AgentPluginManifest]
    /// The four plugins' constructors for one session; nil for a registry built from fixed
    /// plugins, which ``bound(to:)`` returns unchanged.
    private let binder: (@Sendable (SessionID) -> [LinkedAgentPlugin])?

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
        self.init(linking: plugins, pending: pending, binder: nil, log: log)
    }

    private init(
        linking plugins: [LinkedAgentPlugin], pending: [AgentPluginManifest],
        binder: (@Sendable (SessionID) -> [LinkedAgentPlugin])?, log: any HydrangeaLogSink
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
        self.binder = binder
        self.log = log
    }

    /// The four plugins linked and runnable over the daemon's backend host (D1 slice 4b), with the
    /// host data the configuration names. Bound to ``unboundSession``.
    public init(
        host: HydrangeadBackendHostFactory,
        settings: HydrangeadConfiguration.Plugins = HydrangeadConfiguration.Plugins(),
        log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()
    ) {
        let binder: @Sendable (SessionID) -> [LinkedAgentPlugin] = { session in
            Self.plugins(for: session, host: host, settings: settings)
        }
        self.init(
            linking: binder(Self.unboundSession), pending: [], binder: binder, log: log)
    }

    /// The four plugin manifests, none runnable: a build that links the plugins' decoders and
    /// command lines but no constructor.
    public init(log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()) {
        self.init(linking: [], pending: Self.linkedManifests, binder: nil, log: log)
    }

    /// The registry with no plugin linked at all (every id "not installed").
    public static func unlinked(log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()) -> Self {
        Self(linking: [], pending: [], binder: nil, log: log)
    }

    /// This registry with its constructors bound to `session`: a backend it makes reaches its host
    /// through that session's approval broker. A registry built from fixed plugins is its own.
    public func bound(to session: SessionID) -> Self {
        guard let binder else { return self }
        return Self(linking: binder(session), pending: pending, binder: binder, log: log)
    }

    /// The four plugins' constructors for `session`. The host data is the daemon's own neutral
    /// values, so each backend runs on its provider's own CLI login and credentials (no model
    /// proxy), without step boundaries, and with the plugin's plain resume mapping:
    ///
    /// - Claude: `ClaudeHostData()`; its permission tool is derived from the lease as
    ///   `mcp__<serverName>__approve`, which the daemon's tool server serves.
    /// - Codex: `codexExec` is the unattended `codex exec` backend, `codex` the app-server one;
    ///   both take `CodexHostData()`.
    /// - Grok: `GrokHostData()`.
    /// - ACP: the built-in profile for the id, else the configured catch-all agent;
    ///   `ACPHostData()`.
    static func plugins(
        for session: SessionID, host: HydrangeadBackendHostFactory,
        settings: HydrangeadConfiguration.Plugins
    ) -> [LinkedAgentPlugin] {
        @Sendable func executable(_ id: BackendID, default fallback: String) -> String {
            settings.executables[id.rawValue] ?? fallback
        }
        return [
            LinkedAgentPlugin(ClaudePlugin.manifest) { id in
                var configuration = ClaudeCodeBackend.Configuration()
                configuration.executable = executable(id, default: configuration.executable)
                return ClaudeCodeBackend(
                    configuration: configuration,
                    backendHost: host.agentHost(for: session, backend: id),
                    hostData: ClaudeHostData())
            },
            LinkedAgentPlugin(CodexPlugin.manifest) { id in
                if id == .codexExec {
                    var configuration = CodexExecBackend.Configuration()
                    configuration.executable = executable(id, default: configuration.executable)
                    return CodexExecBackend(
                        configuration: configuration,
                        backendHost: host.agentHost(for: session, backend: id),
                        hostData: CodexHostData())
                }
                var configuration = CodexAppServerBackend.Configuration()
                configuration.executable = executable(id, default: configuration.executable)
                return CodexAppServerBackend(
                    configuration: configuration,
                    backendHost: host.agentHost(for: session, backend: id),
                    hostData: CodexHostData())
            },
            LinkedAgentPlugin(GrokPlugin.manifest) { id in
                var configuration = GrokBuildBackend.Configuration()
                configuration.executable = executable(id, default: configuration.executable)
                return GrokBuildBackend(
                    configuration: configuration,
                    backendHost: host.agentHost(for: session, backend: id),
                    hostData: GrokHostData())
            },
            LinkedAgentPlugin(ACPPlugin.manifest) { id in
                let agent =
                    ACPAgent.all.first { $0.backend == id }
                    ?? ACPAgent.custom(
                        executable: settings.acp.executable, arguments: settings.acp.arguments)
                return ACPBackend(
                    configuration: ACPBackend.Configuration(
                        agent: agent, executable: settings.executables[id.rawValue]),
                    backendHost: host.agentHost(for: session, backend: id),
                    hostData: ACPHostData())
            },
        ]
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

    /// Every linked plugin: the runnable ones in link order (this build's four first, then any
    /// other by name), then the pending ones in link order.
    public var plugins: [Plugin] {
        let order = Self.linkedManifests.map(\.name)
        let runnable = Dictionary(grouping: claims.values, by: { $0.manifest.name })
            .compactMap { $0.value.first?.manifest }
            .sorted {
                (order.firstIndex(of: $0.name) ?? Int.max, $0.name)
                    < (order.firstIndex(of: $1.name) ?? Int.max, $1.name)
            }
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
