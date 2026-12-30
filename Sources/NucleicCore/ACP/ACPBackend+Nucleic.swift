import Foundation
import HydrangeaPluginACP

// Nucleic's side of the ACP plugin's backend and agent profiles (A2 P11b). The backend lives in
// `hydrangea/Plugins/HydrangeaPluginACP` and reaches its host only through `AgentBackendHost` and
// `ACPHostData`; this file builds both over the app's services and keeps the app-facing API: the type
// names, the legacy initializer, where the user's custom agent is configured, and the statics over
// Nucleic's resume fields, server name and instructions label.

/// The generic ACP backend (the ACP plugin's).
public typealias ACPBackend = HydrangeaPluginACP.ACPBackend
/// An ACP agent's static profile (the ACP plugin's).
public typealias ACPAgent = HydrangeaPluginACP.ACPAgent

extension ACPBackend {
    /// The app's construction: the services the backend used to hold, as the plugin's host (see
    /// ``NucleicBackendServices``). The handshake reports Nucleic's client name unless the
    /// configuration names one.
    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        conflictCoordinator: ConflictCoordinator? = nil,
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        host: (any HydrangeaRuntimeHost)? = nil,
        hostFactory: (any BackendHostFactory)? = nil
    ) {
        _ = approvalServer  // the lease brings its own server; the parameter keeps callers compiling
        let services = NucleicBackendServices(
            processHost: processHost, approvals: approvals, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry, host: host, hostFactory: hostFactory)
        self.init(
            configuration: configuration,
            backendHost: services.backendHost(
                toolConfiguration: NucleicPlatformToolConfiguration(now: configuration.now)),
            hostData: ACPHostData(resumeRun: { ACPBackend.runSpec(resuming: $0) }))
    }

    /// Rebuild every Nucleic capability because each ACP turn starts a fresh provider process.
    nonisolated static func runSpec(resuming resume: ResumeSpec) -> RunSpec {
        RunSpec(
            sessionID: resume.sessionID,
            worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []),
            model: resume.model,
            effort: resume.effort,
            autoApprove: resume.autoApprove,
            container: resume.container,
            allowHostExec: resume.allowHostExec,
            allowMacVMExec: resume.allowMacVMExec,
            allowMacVMComputer: resume.allowMacVMComputer,
            allowLinuxVMExec: resume.allowLinuxVMExec,
            allowLinuxVMComputer: resume.allowLinuxVMComputer,
            allowAgentContainers: resume.allowAgentContainers,
            vmShareRoots: resume.vmShareRoots,
            orchestraActive: resume.orchestraActive,
            orchestraWorkerSpawner: resume.orchestraWorkerSpawner,
            blockingWorkerSpawner: resume.blockingWorkerSpawner,
            orchestraPlanHandler: resume.orchestraPlanHandler,
            orchestraSuperviseHandler: resume.orchestraSuperviseHandler,
            orchestraReplyToWorkerHandler: resume.orchestraReplyToWorkerHandler,
            orchestraArchiveSubsessionHandler: resume.orchestraArchiveSubsessionHandler,
            orchestraUpdateWorkerHandler: resume.orchestraUpdateWorkerHandler,
            orchestraLedgerHandler: resume.orchestraLedgerHandler,
            orchestraAskSupervisorHandler: resume.orchestraAskSupervisorHandler,
            meshMessaging: resume.meshMessaging,
            knowledge: resume.knowledge,
            obsidian: resume.obsidian,
            obsidianEvents: resume.obsidianEvents,
            pullRequestReview: resume.pullRequestReview,
            monitorEventSink: resume.monitorEventSink,
            mcp: resume.mcp, fastMode: resume.fastMode,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    /// The harness variables the descriptors from ``mcpServers(serverURL:token:launchSpec:)`` depend
    /// on, for a launch spec as the app's tests state it. The run itself renders the leased servers
    /// with `MCPClientConfig`, which owns the rules (a holder two servers claim keeps the first
    /// claimant's value).
    static func mcpHarnessEnvironment(for launchSpec: MCPLaunchSpec?) -> [String: String] {
        MCPClientConfig.harnessEnvironment(
            of: NucleicToolEndpoint.servers(for: launchSpec, port: 0)).env
    }

    /// ACP's session-scoped MCP descriptors for a launch spec as the app's tests state it: the same
    /// `MCPClientConfig.acpServers` rendering the run uses, over the servers the host would advertise
    /// for `launchSpec` at `serverURL`'s port.
    static func mcpServers(
        serverURL: String?, token: String?, launchSpec: MCPLaunchSpec?
    ) -> JSONValue {
        let port = serverURL.flatMap { URL(string: $0)?.port }.flatMap { UInt16(exactly: $0) } ?? 0
        let endpoint: MCPClientConfig.Endpoint?
        if let serverURL, let token {
            endpoint = MCPClientConfig.Endpoint(
                name: NucleicToolEndpoint.serverName, url: serverURL, token: token)
        } else {
            endpoint = nil
        }
        return MCPClientConfig.acpServers(
            endpoint: endpoint, servers: NucleicToolEndpoint.servers(for: launchSpec, port: port))
    }

    /// Whether an ACP permission request concerns a server whose calls Nucleic already gates:
    /// Nucleic's own server or one of `bridgedServerNames`. Container-local names are deliberately
    /// not supplied and retain ACP's normal permission UI. The deliberately narrow matching rules
    /// live in the ACP plugin (``ACPProtocol/concernsGatedServer(_:serverNames:)``).
    static func concernsNucleicMCP(
        _ toolCall: JSONValue, bridgedServerNames: Set<String> = []
    ) -> Bool {
        var serverNames = bridgedServerNames
        serverNames.insert(NucleicToolEndpoint.serverName)
        return ACPProtocol.concernsGatedServer(toolCall, serverNames: serverNames)
    }

    /// ACP `ContentBlock[]` for a turn: the ACP plugin's rendering under Nucleic's instructions
    /// label. Attachments are materialized and folded into text before reaching a backend
    /// (`AppStore.materializeRemoteAttachments`).
    static func promptContent(for input: AgentInput, systemPrompt: String? = nil) -> JSONValue {
        ACPProtocol.promptContent(
            for: input, systemPrompt: systemPrompt,
            instructionsLabel: "Nucleic environment instructions")
    }
}

extension ACPAgent {
    public static let genericExecutableDefaultsKey = "agents.acp.executable"
    public static let genericArgumentsDefaultsKey = "agents.acp.arguments"
    public static let genericExecutableEnvironmentKey = "NUCLEIC_ACP_EXECUTABLE"
    public static let genericArgumentsEnvironmentKey = "NUCLEIC_ACP_ARGUMENTS"

    /// The user's catch-all ACP profile. Environment variables take precedence so the headless
    /// runner can be configured without macOS defaults. Arguments use ordinary shell-style
    /// whitespace, quotes, and backslash escaping, but are passed directly to the process
    /// (``custom(executable:arguments:)``).
    public static func generic(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ACPAgent {
        let configuredExecutable = environment[genericExecutableEnvironmentKey]
            ?? defaults.string(forKey: genericExecutableDefaultsKey)
        let configuredArguments = environment[genericArgumentsEnvironmentKey]
            ?? defaults.string(forKey: genericArgumentsDefaultsKey)
            ?? ""
        return custom(executable: configuredExecutable, arguments: configuredArguments)
    }

    /// All currently configured profiles, including the user-defined catch-all profile.
    public static var configured: [ACPAgent] { all + [generic()] }

    /// The profile for a backend id, or nil if that backend isn't ACP-based.
    public static func forBackend(_ backend: BackendID) -> ACPAgent? {
        if backend == .acp { return generic() }
        return all.first { $0.backend == backend }
    }
}
