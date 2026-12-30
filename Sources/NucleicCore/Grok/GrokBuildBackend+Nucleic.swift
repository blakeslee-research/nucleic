import Foundation
import HydrangeaPluginGrok

// Nucleic's side of the Grok plugin's backend (A2 P11b). The backend lives in
// `hydrangea/Plugins/HydrangeaPluginGrok` and reaches its host only through `AgentBackendHost` and
// `GrokHostData`; this file builds both over the app's services and keeps the app-facing API: the type
// name, the legacy initializer, and the statics over Nucleic's effort vocabulary, server name and
// wording.

/// The Grok Build backend (the Grok plugin's).
public typealias GrokBuildBackend = HydrangeaPluginGrok.GrokBuildBackend

extension GrokBuildBackend {
    /// The app's construction: the services the backend used to hold, as the plugin's host (see
    /// ``NucleicBackendServices``).
    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        conflictCoordinator: ConflictCoordinator? = nil,
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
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
            hostData: .nucleic)
    }

    nonisolated static func runSpec(resuming resume: ResumeSpec) -> RunSpec {
        RunSpec(
            sessionID: resume.sessionID, worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []), model: resume.model,
            effort: resume.effort, autoApprove: resume.autoApprove,
            container: resume.container, allowHostExec: resume.allowHostExec,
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

    /// Nucleic's effort vocabulary as Grok's `--reasoning-effort`: `auto` and Orchestra run `high`.
    static func reasoningEffort(_ effort: String?) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        if effort == "auto" { return "high" }
        if OrchestrationMode.isOrchestra(effort) { return "high" }
        return effort
    }

    /// The Grok plugin's ``GrokCommandLine/arguments(prompt:model:reasoningEffort:permissionMode:resumeSessionID:fork:extraArgs:nativeSubagentsDisabled:)``
    /// over Nucleic's effort vocabulary (``reasoningEffort(_:)``).
    static func commandArguments(
        prompt: String, model: String?, effort: String?, permissionMode: String,
        resumeSessionID: String?, fork: Bool, extraArgs: [String],
        nativeSubagentsDisabled: Bool = false
    ) -> [String] {
        GrokCommandLine.arguments(
            prompt: prompt, model: model, reasoningEffort: reasoningEffort(effort),
            permissionMode: permissionMode, resumeSessionID: resumeSessionID, fork: fork,
            extraArgs: extraArgs, nativeSubagentsDisabled: nativeSubagentsDisabled)
    }

    static func promptText(_ input: AgentInput, systemPrompt: String?) -> String {
        GrokCommandLine.promptText(
            input, systemPrompt: systemPrompt, instructionsLabel: "Nucleic environment instructions")
    }

    /// Whether a hook event names a tool already gated by Nucleic: either Nucleic's own server or
    /// one of this run's host-bridged servers. Container-local names are deliberately absent and
    /// retain Grok's ordinary PreToolUse approval flow. The matching rules are the Grok plugin's
    /// (``GrokCommandLine/concernsGatedServer(_:serverNames:)``).
    static func concernsNucleicMCP(
        _ rawName: String, bridgedServerNames: Set<String> = []
    ) -> Bool {
        var serverNames = bridgedServerNames
        serverNames.insert(GrokMCPConfig.serverName)
        return GrokCommandLine.concernsGatedServer(rawName, serverNames: serverNames)
    }

    /// The hook's answer for a decision, in Nucleic's wording.
    static func hookDecision(_ decision: Decision) -> PreToolUseDecision {
        hookDecision(
            decision, deniedReason: GrokHostData.nucleic.deniedReason,
            cancelledReason: GrokHostData.nucleic.cancelledReason)
    }
}

extension GrokHostData {
    /// Nucleic's Grok data: the resume fields, the effort vocabulary, the `nucleic-` hook files and
    /// `NUCLEIC_GROK_HOOK_CONFIG`, the config markers, the hook route and the denial wording.
    static let nucleic = GrokHostData(
        resumeRun: { GrokBuildBackend.runSpec(resuming: $0) },
        reasoningEffort: { GrokBuildBackend.reasoningEffort($0) },
        hookNaming: .nucleic,
        mcpMarkers: GrokMCPConfig.nucleicMarkers,
        preToolUsePath: MCPApprovalServer.preToolUsePath,
        deniedReason: "Denied in Nucleic",
        cancelledReason: "Run cancelled in Nucleic")
}
