import Foundation
import HydrangeaPluginCodex

// Nucleic's side of the Codex plugin's two backends (A2 P11b). The backends live in
// `hydrangea/Plugins/HydrangeaPluginCodex` and reach their host only through `AgentBackendHost` and
// `CodexHostData`; this file builds both over the app's services and keeps the app-facing API: the
// type names, the legacy initializers, and the statics that spell Nucleic's resume fields, server
// name, effort ladder and runtime guidance.

/// The Codex `app-server` backend (the Codex plugin's).
public typealias CodexAppServerBackend = HydrangeaPluginCodex.CodexAppServerBackend
/// The unattended `codex exec` backend (the Codex plugin's).
public typealias CodexExecBackend = HydrangeaPluginCodex.CodexExecBackend

extension CodexAppServerBackend {
    /// The app's construction: the services the backend used to hold, as the plugin's host (see
    /// ``NucleicBackendServices``). The handshake reports Nucleic's client name unless the
    /// configuration names one.
    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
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
            hostData: .nucleic(
                resumeRun: { CodexAppServerBackend.runSpec(resuming: $0) },
                conflictCoordinator: conflictCoordinator))
    }

    /// Rebuild every per-turn capability on resume; Codex app-server is a fresh process each turn.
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

    /// The plugin's thread params with Nucleic's runtime guidance for the placement
    /// (``CodexRuntimeEnvironment/developerInstructions(for:containerized:)``).
    nonisolated static func threadRuntimeParams(
        for run: RunSpec, isHostRun: Bool, approvalPolicy: String
    ) -> [String: JSONValue] {
        threadRuntimeParams(
            for: run, isHostRun: isHostRun, approvalPolicy: approvalPolicy,
            developerInstructions: CodexRuntimeEnvironment.developerInstructions(
                for: run, containerized: !isHostRun))
    }

    /// Normalize a UI effort to a Codex-supported wire value over Nucleic's effort ladder (GPT-6
    /// accepts `max`; `ultra` is the Sol-only option Nucleic labels “Pro”).
    nonisolated static func acceptedReasoningEffort(
        _ effort: String?, model: String?, codexPro: Bool
    ) -> String? {
        acceptedReasoningEffort(
            effort, model: model, codexPro: codexPro,
            supportsMaxEffort: { EffortLadder.supportsMaxEffort($0) })
    }

    /// Whether an inbound approval request concerns Nucleic's own MCP server or a user MCP server
    /// bridged through Nucleic's proxy (``concernsGatedServer(_:serverNames:)``). Those tools are
    /// already gated by Nucleic's handlers/UI, so such an approval is auto-allowed rather than
    /// double-prompted. Container-local server names are deliberately not supplied and retain Codex's
    /// normal approval flow.
    static func concernsNucleicMCP(
        _ request: JSONRPCConnection.InboundRequest,
        bridgedServerNames: Set<String> = []
    ) -> Bool {
        var serverNames = bridgedServerNames
        serverNames.insert(NucleicToolEndpoint.serverName)
        return concernsGatedServer(request, serverNames: serverNames)
    }
}

extension CodexExecBackend {
    /// The app's construction: the services the backend used to hold, as the plugin's host (see
    /// ``NucleicBackendServices``). `codex exec` joins the lock system's observe/release side only
    /// with a coordinator.
    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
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
            hostData: .nucleic(
                resumeRun: { CodexExecBackend.runSpec(resuming: $0) },
                conflictCoordinator: conflictCoordinator))
    }

    /// Rebuild every per-turn capability on resume. `codex exec` is single-shot, so every
    /// conversational follow-up arrives here as a fresh run — this must carry the SAME platform-tool
    /// opt-ins, orchestra/mesh handlers, auto-approve, and appended guidance as the initial `start`,
    /// or a resumed turn would silently lose `host_exec`/VM/`linux_container`/subagent/mesh tools (and
    /// the system-prompt guidance announcing them). Mirrors `CodexAppServerBackend.runSpec(resuming:)`.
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
}

extension CodexHostData {
    /// Nucleic's Codex data: the backend's resume mapping, Settings' context window, the runtime
    /// guidance, the `PreToolUse` edit gate over the backend's own coordinator, the effort ladder,
    /// the Codex login file, and whether the backend joins the lock system at all.
    static func nucleic(
        resumeRun: @escaping @Sendable (ResumeSpec) -> RunSpec,
        conflictCoordinator: ConflictCoordinator?
    ) -> CodexHostData {
        CodexHostData(
            resumeRun: resumeRun,
            contextWindowArguments: { AgentContextWindowSettings.codexLaunchArguments(for: $0) },
            developerInstructions: { run, containerized in
                CodexRuntimeEnvironment.developerInstructions(for: run, containerized: containerized)
            },
            preToolUseGate: { call, session, worktreeRoot in
                await CodexToolGate.arbitrate(
                    call, sessionID: session, worktreeRoot: worktreeRoot,
                    coordinator: conflictCoordinator)
            },
            supportsMaxEffort: { EffortLadder.supportsMaxEffort($0) },
            subscriptionPlanWithoutHost: { CodexAuthFile.currentSubscriptionPlanType() },
            joinsLockSystem: conflictCoordinator != nil,
            hostRunLeasesTools: { run in
                guard let mcp = run.mcp else { return false }
                return !mcp.bridged.isEmpty
            })
    }
}
