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

// MARK: - Building a plugin backend over the app's services (A2 P11b)

/// The app's process host launches a plugin backend's host runs (its login-shell environment policy
/// over the SDK launcher).
extension ProcessHost: AgentHostRunLauncher {}

/// What a legacy backend initializer takes (the app's services), as the plugin kit's
/// `AgentBackendHost`. Every plugin backend's app-side initializer builds one: a threaded `host` (or a
/// `hostFactory`, the app's `NucleicRuntimeHost`, whose process host then launches host runs)
/// supplies the runtime ports, and without one the backend leases from a private endpoint and launches
/// containers through a private workspace port over these same services, whose brokers hand back the
/// backend's own `approvals`. That is exactly what each backend resolved for itself before the move.
struct NucleicBackendServices {
    let processHost: ProcessHost
    let approvals: ApprovalCoordinator
    let containerManager: ContainerManager?
    let macVMManager: MacVMManager?
    let conflictCoordinator: ConflictCoordinator?
    let approvalServerRegistry: ApprovalServerRegistry?
    /// The runtime host: the threaded `host`, else the `hostFactory`.
    let host: (any HydrangeaRuntimeHost)?

    init(
        processHost: ProcessHost, approvals: ApprovalCoordinator,
        containerManager: ContainerManager?, macVMManager: MacVMManager?,
        conflictCoordinator: ConflictCoordinator?, approvalServerRegistry: ApprovalServerRegistry?,
        host: (any HydrangeaRuntimeHost)?, hostFactory: (any BackendHostFactory)?
    ) {
        self.processHost = hostFactory.map { ProcessHost(core: $0.makeProcessHost()) } ?? processHost
        self.approvals = approvals
        self.containerManager = containerManager
        self.macVMManager = macVMManager
        self.conflictCoordinator = conflictCoordinator
        self.approvalServerRegistry = approvalServerRegistry
        self.host = host ?? hostFactory
    }

    /// The backend host: the runtime ports or the private fallbacks, the app's process host, the
    /// backend's coordinator (adopted by the endpoint with `toolConfiguration` before each lease),
    /// `log`, and Nucleic's product policy over the backend's own coordinator.
    func backendHost(
        toolConfiguration: NucleicPlatformToolConfiguration,
        log: any HydrangeaLogSink = HydrangeaDiscardingLogSink()
    ) -> AgentBackendHost {
        let processHost = processHost
        let approvals = approvals
        let containerManager = containerManager
        let macVMManager = macVMManager
        let conflictCoordinator = conflictCoordinator
        let approvalServerRegistry = approvalServerRegistry
        return AgentBackendHost(
            runtime: host, hostRuns: processHost, approvals: approvals,
            adoption: NucleicToolEndpoint.Adoption(
                approvals: approvals, configuration: toolConfiguration),
            log: log, policy: .nucleic(conflictCoordinator: conflictCoordinator),
            toolEndpoint: {
                NucleicToolEndpoint.resolved(
                    host: nil, processHost: processHost, containerManager: containerManager,
                    macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
                    approvalServerRegistry: approvalServerRegistry, approvals: approvals,
                    configuration: toolConfiguration)
            },
            workspaces: { endpoint in
                NucleicWorkspaceExec.resolved(
                    host: nil, processHost: processHost, containerManager: containerManager,
                    endpoint: endpoint)
            },
            editGate: conflictCoordinator, approvalPolicy: NucleicApprovalPolicyAdapter())
    }
}

extension AgentHostPolicy {
    /// Nucleic's product policy for a backend whose own lock system is `conflictCoordinator` (nil =
    /// none): the project-misroute guard and ask-time edit arbitration on that coordinator, the
    /// unlockable-write refusal, explicit-decision calls, Settings' external-MCP and context-window
    /// choices, Managed Git for host runs, the abnormal-exit wording, the `nucleic` server and client
    /// names, and the step-boundary launch value.
    static func nucleic(conflictCoordinator: ConflictCoordinator?) -> AgentHostPolicy {
        var scopeDenial: (@Sendable (SessionID, AgentScopeProbe) async -> String?)?
        var arbitrateEdit: (@Sendable (SessionID, [String], String?) async -> AgentEditArbitration)?
        if let coordinator = conflictCoordinator {
            scopeDenial = { session, probe in
                let match: ProjectMisrouteMatch?
                switch probe {
                case .command(let command, let workdir):
                    match = await coordinator.checkProjectScope(
                        sessionID: session, command: command, workdir: workdir)
                case .paths(let paths):
                    match = await coordinator.checkProjectScope(sessionID: session, paths: paths)
                }
                return match.map { ProjectMisroutePrompt.denial(match: $0) }
            }
            arbitrateEdit = { session, files, toolUseID in
                let outcome = await coordinator.arbitrate(
                    sessionID: session, task: "", files: files, toolUseID: toolUseID)
                switch outcome.resolution {
                case .deferred, .cancelled:
                    // A scope refusal (LOCKING §11.3) carries text the agent needs to read, so it is
                    // the reason; ordinary contention is a bare deny.
                    return .deny(reason: outcome.denialNotice)
                case .proceed, .noConflict:
                    // An update-on-grant pulled a parent change into a targeted file: deny once to
                    // re-ground; the lock is held, so the retry re-grants instantly.
                    return outcome.refreshNotice != nil ? .deny(reason: nil) : .proceed
                }
            }
        }
        return AgentHostPolicy(
            leaseExtensions: { run in
                run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run))
            },
            nativeRolesWithoutLease: { run, backend in
                NucleicToolEndpoint.nativeRolesToBlock(for: run, backend: backend)
            },
            scopeDenial: scopeDenial,
            shellWriteDenialWithoutGate: { WorktreeMutationGuard.denialReason(command: $0) },
            arbitrateEdit: arbitrateEdit,
            requiresExplicitUserDecision: {
                NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: $0, input: $1)
            },
            allowsExternalMCP: { ExternalAgentIntegrationSettings.allows(.mcp, model: $0) },
            hostRunEnvironment: {
                let (environment, cleanup) = GitHubCredentialProvisioner.provisionHost()
                var hostEnvironment = environment
                hostEnvironment.removeValue(forKey: "GH_CONFIG_DIR")
                return (hostEnvironment, cleanup)
            },
            debugStderrKey: "NUCLEIC_DEBUG_STDERR",
            abnormalExitMessage: {
                BackendDiagnostics.abnormalExitMessage(
                    tool: $0, exitCode: $1, stderrTail: $2, containerized: $3)
            },
            containerKillMessage: {
                BackendDiagnostics.containerKillMessage(
                    tool: $0, diagnosis: ContainerKillDiagnosis($1), stderrTail: $2)
            },
            gatedServerName: NucleicToolEndpoint.serverName,
            clientName: "Nucleic",
            instructionsLabel: "Nucleic environment instructions",
            endedSessionEditDenial: "This Nucleic session has ended; stop editing.",
            stepBoundaries: ClaudeCodeBackend.Configuration.StepBoundarySetting.launchValue)
    }
}
