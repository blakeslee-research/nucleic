import Foundation
import HydrangeaCore
import HydrangeaPluginClaude
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

// Nucleic's side of the Claude plugin's backend (A2 P11b). The backend lives in
// `hydrangea/Plugins/HydrangeaPluginClaude` and reaches its host only through `AgentBackendHost` and
// `ClaudeHostData`; this file builds both over the app's services and keeps the app-facing API the
// app and its tests already use: the type name, the legacy initializer, the step-boundary switch,
// and the statics that spell Nucleic's tool names and wording.

/// The Claude Code backend (the Claude plugin's).
public typealias ClaudeCodeBackend = HydrangeaPluginClaude.ClaudeCodeBackend

private let containerSpawnLog = Logger(subsystem: "com.nucleic", category: "container.spawn")

extension ClaudeCodeBackend {
    /// The app's construction: the services the backend used to hold, turned into the plugin's host.
    /// A threaded `host` (or `hostFactory`, whose process host then launches host runs) supplies the
    /// runtime ports; without one the backend leases from a private endpoint over these services, whose
    /// brokers hand back `approvals`, exactly as before the move.
    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        oauthTokenProvider: (@Sendable () async -> String?)? = nil,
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
                toolConfiguration: NucleicPlatformToolConfiguration(configuration),
                log: NucleicLogSink(containerSpawnLog)),
            hostData: .nucleic(
                oauthTokenProvider: oauthTokenProvider,
                approvalServerRegistry: approvalServerRegistry, host: services.host))
    }
}

extension ClaudeCodeBackend.Configuration {
    /// Developer setting for the step-boundary flags (this one and the Codex app-server's).
    /// Tri-state like `HydrangeaCutoverSwitch`: `NUCLEIC_STEP_BOUNDARIES` (env) wins over the
    /// `nucleic.runtime.stepBoundaries` UserDefaults string; `on`/`1`/`true`/`yes` enable,
    /// `off`/`0`/`false`/`no` disable (an off-word in env beats an on-word in defaults), and
    /// anything else leaves ``compiledDefault`` (off). The plugin kit's `StepBoundarySwitch` is the
    /// rule; these are Nucleic's keys, and ``launchValue`` is what the app hands each backend as its
    /// host's launch value (`AgentHostPolicy.stepBoundaries`).
    public enum StepBoundarySetting {
        public static let envKey = "NUCLEIC_STEP_BOUNDARIES"
        public static let defaultsKey = "nucleic.runtime.stepBoundaries"
        public static let compiledDefault = false

        /// The switch with Nucleic's keys.
        public static let nucleic = StepBoundarySwitch(
            environmentKey: envKey, defaultsKey: defaultsKey, compiledDefault: compiledDefault)

        public static func explicitSetting(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            defaults: UserDefaults = .standard
        ) -> Bool? {
            nucleic.explicitSetting(environment: environment, defaults: defaults)
        }

        public static func resolve(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            defaults: UserDefaults = .standard
        ) -> Bool {
            nucleic.resolve(environment: environment, defaults: defaults)
        }

        /// Read once per launch: the flag must not flip under a running session.
        public static let launchValue: Bool = resolve()
    }
}

extension ClaudeHostData {
    /// Nucleic's Claude data: its tool names and wording, its file names, its token proxy and the
    /// step-hook route on its approval server.
    static func nucleic(
        oauthTokenProvider: (@Sendable () async -> String?)?,
        approvalServerRegistry: ApprovalServerRegistry?, host: (any HydrangeaRuntimeHost)?
    ) -> ClaudeHostData {
        ClaudeHostData(
            resumeRun: { ClaudeCodeBackend.runSpec(forResume: $0) },
            contextWindowArguments: { run in
                // Orchestra always runs at 1M: the active supervisor, and every machine-spawned
                // worker (the ask-supervisor handler is present only on a spawned worker's run).
                AgentContextWindowSettings.claudeLaunchArguments(
                    for: run.model,
                    orchestra: run.orchestraActive || run.orchestraAskSupervisorHandler != nil)
            },
            fastMode: { $0.fastMode },
            preAllowedHostTools: { ClaudeCodeBackend.preAllowedHostTools(for: $0) },
            preAllowAliases: ClaudeCodeBackend.preAllowAliases,
            permissionPromptTool: MCPApprovalServer.qualifiedToolName,
            hostExecToolName: MCPApprovalServer.qualifiedHostExecToolName,
            skippableToolNames: MCPApprovalServer.skippableToolNames,
            backgroundCallbackDenial: ClaudeCodeBackend.backgroundCallbackDenial,
            monitorDenial: ClaudeCodeBackend.monitorDenial,
            monitorDenialWithoutSink: ClaudeCodeBackend.monitorDenialWithoutSink,
            subagentSpawnDenial: ClaudeCodeBackend.subagentSpawnDenial,
            prewarmEnabled: { ClaudePrewarmSettings.enabled },
            mcpConfigFilePrefix: "nucleic-mcp-",
            stepHookFilePrefix: "nucleic-step-hook-",
            modelProxy: ClaudeModelProxy(
                host: .nucleic(
                    oauthTokenProvider: oauthTokenProvider,
                    approvalServerRegistry: approvalServerRegistry, host: host)),
            stepHooks: NucleicClaudeStepHooks(),
            initLineObserver: { run, skipped in
                ClaudeCodeBackend.mcpInitLineObserver(run: run, skipped: skipped)
            })
    }
}

// MARK: - The app-facing statics

extension ClaudeCodeBackend {
    /// The `RunSpec` a resumed turn runs as. Every capability the CLI does not persist across
    /// `--resume` has to be re-derived from the `ResumeSpec` here, so this mapping is the resume
    /// path's whole contract with the launch-argument assembly; it is a separate function so tests
    /// can assert on it without spawning a CLI.
    static func runSpec(forResume resume: ResumeSpec) -> RunSpec {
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
            mcp: resume.mcp,
            fastMode: resume.fastMode,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    /// The pre-rename worker spelling rides along with the current one in `--allowedTools`.
    static let preAllowAliases: [String: String] = [
        MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName:
            MCPApprovalServer.qualifiedOrchestraWorkerToolName
    ]

    /// The `--allowedTools` entries for the host's tools that the lease actually advertises
    /// (`ClaudeCommandLine.leasedAllowedTools`, A2 P9d): the pre-rename worker spelling rides along
    /// with the current one.
    static func leasedAllowedTools(
        _ candidates: [String], advertised: [AdvertisedTool], serverName: String
    ) -> [String] {
        ClaudeCommandLine.leasedAllowedTools(
            candidates, advertised: advertised, serverName: serverName, aliases: preAllowAliases)
    }

    /// Nucleic's own tools a run pre-allows through `--allowedTools`, before the lease filters them to
    /// what it advertises. Each reaches its handler directly, where Nucleic gates it.
    static func preAllowedHostTools(for run: RunSpec) -> [String] {
        var allowedTools: [String] = []
        // The handler performs its own one-off host-file approval; Claude's native gate would
        // only double-prompt before the call reached that handler.
        allowedTools.append(MCPApprovalServer.qualifiedCopyArtifactToolName)
        // Pre-allow `host_exec` so the call reaches our handler directly instead of
        // Claude's permission path — our handler is the sole gate, so `auto` mode can
        // never auto-approve it (HOST_EXEC).
        if run.allowHostExec {
            allowedTools.append(MCPApprovalServer.qualifiedHostExecToolName)
        }
        // Pre-allow `mac_vm_exec` for the same reason (our handler is the sole gate).
        if run.allowMacVMExec {
            allowedTools.append(MCPApprovalServer.qualifiedMacVMExecToolName)
        }
        // Pre-allow `mac_vm_computer` so computer-use actions reach our handler with no per-action
        // prompt (the VM sandbox is the safety boundary).
        if run.allowMacVMComputer {
            allowedTools.append(MCPApprovalServer.qualifiedMacVMComputerToolName)
            // Pre-allow the batch sibling on the same terms (VM sandbox is the boundary).
            allowedTools.append(MCPApprovalServer.qualifiedMacVMComputerBatchToolName)
            // Pre-allow `mac_vm_request_operator` too (rides on computer-use); our handler gates it.
            allowedTools.append(MCPApprovalServer.qualifiedMacVMOperatorToolName)
            // Pre-allow `mac_vm_clear_notifications` (rides on computer-use; not gated — it only
            // touches the agent's own disposable VM).
            allowedTools.append(MCPApprovalServer.qualifiedMacVMClearNotificationsToolName)
        }
        // Pre-allow the Linux-VM tools for the same reason (our handler is the sole gate).
        if run.allowLinuxVMExec {
            allowedTools.append(MCPApprovalServer.qualifiedLinuxVMExecToolName)
        }
        if run.allowLinuxVMComputer {
            allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerToolName)
            // Pre-allow the batch sibling on the same terms (VM sandbox is the boundary).
            allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerBatchToolName)
        }
        // Pre-allow the VM lifecycle tools so their ops reach our handler directly (no per-op
        // prompt — they only manage the agent's own disposable VM). Exposed alongside the VM.
        if run.allowMacVMExec || run.allowMacVMComputer {
            allowedTools.append(MCPApprovalServer.qualifiedMacVMControlToolName)
        }
        if run.allowLinuxVMExec || run.allowLinuxVMComputer {
            allowedTools.append(MCPApprovalServer.qualifiedLinuxVMControlToolName)
        }
        // Pre-allow `linux_container` so lifecycle ops reach our handler directly (the sole gate).
        if run.allowAgentContainers {
            allowedTools.append(MCPApprovalServer.qualifiedLinuxContainerToolName)
        }
        // Orchestra: pre-allow only Nucleic's managed worker tool. Native Task/Agent are
        // deliberately not pre-allowed here, so worker spawning flows through Nucleic where the
        // app can enforce the configured worker model and observe the worker lifecycle. The
        // pre-rename name rides along so a session resumed from an older transcript — which may
        // still call the tool by that name — reaches the same handler instead of being prompted.
        if run.orchestraActive, run.orchestraWorkerSpawner != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraWorkerToolName)
            allowedTools.append(MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName)
        }
        // Blocking managed worker (non-Orchestra Control run): pre-allow the same tool so its
        // calls reach our handler directly, and so native Task/Agent (deliberately not pre-allowed)
        // still routes through the permission path where we deny it toward `nucleic_worker`.
        else if run.blockingWorkerSpawner != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraWorkerToolName)
            allowedTools.append(MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName)
        }
        // Plan delegation — pre-allowed on the same terms as the spawner it dispatches through.
        if run.orchestraActive, run.orchestraPlanHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraPlanToolName)
        }
        // Human-decision tools are pre-allowed so calls reach their handlers, which raise the
        // actual question/plan card. Gating them here would put an approval prompt in front of
        // an approval prompt. Ordinary questions remain supervisor-routed for workers; plan
        // review is intentionally available to every agent.
        if run.orchestraAskSupervisorHandler == nil {
            allowedTools.append(MCPApprovalServer.qualifiedAskUserToolName)
        }
        allowedTools.append(MCPApprovalServer.qualifiedPlanReviewToolName)
        // Supervisor drive/reply tools — pre-allowed so they reach our handlers directly, like the
        // spawner (they suspend/mutate the worker channel, never the permission path).
        if run.orchestraActive, run.orchestraSuperviseHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraSuperviseToolName)
        }
        if run.orchestraActive, run.orchestraReplyToWorkerHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName)
        }
        if run.orchestraActive, run.orchestraArchiveSubsessionHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraArchiveSubsessionToolName)
        }
        if run.orchestraActive, run.orchestraUpdateWorkerHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraUpdateWorkerToolName)
        }
        if run.orchestraActive, run.orchestraLedgerHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraLedgerToolName)
        }
        // Worker-side ask tool — pre-allowed for a machine-spawned worker.
        if run.orchestraAskSupervisorHandler != nil {
            allowedTools.append(MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName)
        }
        // Mesh messaging tools — pre-allowed (sending text within the user's own mesh is
        // benign; the Settings toggle is the gate, and the body size is capped host-side).
        if run.meshMessaging != nil {
            allowedTools.append(MCPApprovalServer.qualifiedMeshSendMessageToolName)
            allowedTools.append(MCPApprovalServer.qualifiedMeshSubscribeTopicToolName)
            allowedTools.append(MCPApprovalServer.qualifiedMeshWaitForMessageToolName)
        }
        // Knowledge-graph tools — pre-allowed with no gating (they only touch the app-owned
        // per-project store). Gated on the same `run.knowledge` condition as the single
        // registration, so the advertised set and the allowlist can never disagree.
        allowedTools += knowledgeAllowedToolNames(for: run)
        // Obsidian reads and watches are unattended. Mutations are intentionally omitted so
        // they flow through the generic approval handler (including remembered-allow policy).
        allowedTools += obsidianAllowedToolNames(for: run)
        // Same deal for the pull-request review tool: it only writes drafts into the app's own
        // pending-review store, and it exists at all only for a chat opened for a PR.
        if run.pullRequestReview != nil {
            allowedTools.append(MCPApprovalServer.qualifiedPullRequestReviewToolName)
        }
        // Pre-allow `nucleic_monitor` so an arm request reaches our handler directly (it only
        // starts a benign, agent-chosen watch; the handler is the sole gate). Re-applied each
        // turn since the CLI doesn't persist `--allowedTools` across `--resume`.
        if run.monitorEventSink != nil {
            allowedTools.append(MCPApprovalServer.qualifiedMonitorToolName)
        }
        return allowedTools
    }

    /// The knowledge-graph tool names a run contributes to `--allowedTools`.
    ///
    /// Gated on the same `run.knowledge` condition as the single `registerKnowledge` call, so the
    /// advertised set and the allowlist can never disagree. Re-applied on every turn — including
    /// resumed ones — because the CLI does not persist `--allowedTools` across `--resume`.
    static func knowledgeAllowedToolNames(for run: RunSpec) -> [String] {
        guard run.knowledge != nil else { return [] }
        return [
            MCPApprovalServer.qualifiedKnowledgeSearchToolName,
            MCPApprovalServer.qualifiedKnowledgeGetToolName,
            MCPApprovalServer.qualifiedKnowledgeAddToolName,
            MCPApprovalServer.qualifiedKnowledgeEditToolName,
        ]
    }

    /// The unattended Obsidian reads a run contributes to `--allowedTools`. Gated on the same
    /// `run.obsidian` condition as registration; mutations stay off this list so Claude routes them
    /// through Nucleic's generic approval handler on every fresh or resumed turn.
    static func obsidianAllowedToolNames(for run: RunSpec) -> [String] {
        guard run.obsidian != nil else { return [] }
        return [
            MCPApprovalServer.qualifiedObsidianStatusToolName,
            MCPApprovalServer.qualifiedObsidianListToolName,
            MCPApprovalServer.qualifiedObsidianReadToolName,
            MCPApprovalServer.qualifiedObsidianSearchToolName,
            MCPApprovalServer.qualifiedObsidianGraphToolName,
            MCPApprovalServer.qualifiedObsidianWatchToolName,
        ]
    }

    /// Nucleic's refusal for a provider-native background callback.
    static let backgroundCallbackDenial =
        "This provider-native background callback is disabled in Nucleic because its late "
        + "completion message can re-invoke the model after it has already answered, making the "
        + "session appear to restart itself. Keep the work in the foreground if this turn must "
        + "wait for it. If the work should outlive this turn, use `nucleic_monitor`; it is "
        + "Nucleic's lifecycle-aware cross-turn wake mechanism."

    /// Nucleic's refusal for the native `Monitor` tool when `nucleic_monitor` is wired.
    static let monitorDenial =
        "The native Monitor tool doesn't work here: this environment runs each turn as a "
        + "single foreground process, so nothing re-invokes you when a monitor fires "
        + "(and a persistent one would hang the turn). Use Nucleic's `nucleic_monitor` "
        + "tool instead — pass the same `command` plus a short `description`; it runs "
        + "the watch outside your turn and delivers each batch of output to you as a "
        + "new turn in this chat, waking you exactly as you expect. Arm it and end "
        + "your turn; you don't need to wait."

    /// Nucleic's refusal for the native `Monitor` tool when it is not.
    static let monitorDenialWithoutSink =
        "The native Monitor tool doesn't work here: this environment runs each turn as a "
        + "single foreground process, so nothing re-invokes you when a monitor fires. If "
        + "you need to wait for an external event, wait for it *within this turn* — e.g. a "
        + "foreground shell loop that sleeps and re-checks. Don't use background Bash "
        + "or end your turn expecting to be resumed automatically."

    /// Nucleic's refusal for a native Task/Agent spawn the lease blocks.
    static let subagentSpawnDenial =
        "Delegation must go through Nucleic's `nucleic_worker` tool so Nucleic can "
        + "run the worker as an observed session (shown in the Subagents panel) and enforce "
        + "the configured worker model. Call `nucleic_worker` with a short task label and "
        + "a complete, self-contained worker prompt — it works just like the Task tool."

    /// Reject provider-native tools whose completion is delivered as an unsolicited message to the
    /// model. Claude keeps `-p` alive for those tasks after an apparent final answer; a late callback
    /// then triggers another inference pass, which users experience as a session spontaneously
    /// restarting. Foreground Bash remains available, as does Nucleic's explicit `nucleic_monitor`
    /// bridge for a deliberate cross-turn wake.
    static func nativeBackgroundToolDenial(toolName: String, input: JSONValue) -> String? {
        ClaudeCommandLine.isNativeBackgroundCallback(toolName: toolName, input: input)
            ? backgroundCallbackDenial : nil
    }

    /// Read the user's picks out of an answered `AskUserQuestion` payload; see
    /// ``NucleicProductTools/askUserAnswers(from:questions:)``.
    static func askUserAnswers(
        from updatedInput: JSONValue, questions: [AskUserQuestion.Question]
    ) -> [(question: String, labels: [String])] {
        NucleicProductTools.askUserAnswers(from: updatedInput, questions: questions)
    }

    /// The plugin's ``recordingHostExecCwd(_:workdir:toolName:)`` for Nucleic's `host_exec`.
    static func recordingHostExecCwd(_ kind: AgentEvent.Kind, workdir: String?) -> AgentEvent.Kind {
        recordingHostExecCwd(
            kind, workdir: workdir, toolName: MCPApprovalServer.qualifiedHostExecToolName)
    }

    /// The MCP server statuses a `system/init` line reports for `launchSpec`'s servers, for the
    /// Settings status board; nil for any other line.
    static func mcpServerReports(
        fromInitLine line: Data,
        launchSpec: MCPLaunchSpec?
    ) -> [MCPContainerServerReport]? {
        guard let launchSpec,
              let root = try? JSONValue(parsing: line),
              root["type"]?.stringValue == "system",
              root["subtype"]?.stringValue == "init"
        else { return nil }

        let configuredNames = Set(
            (launchSpec.containerLocal.map(\.name) + launchSpec.bridged.map(\.name))
                .filter { $0 != "nucleic" })
        return (root["mcp_servers"]?.arrayValue ?? []).compactMap { server in
            guard let name = server["name"]?.stringValue,
                  configuredNames.contains(name)
            else { return nil }

            let rawStatus = server["status"]?.stringValue ?? "unknown"
            let state: MCPServerStatus.State
            let error: String?
            switch rawStatus {
            case "connected":
                state = .running
                error = nil
            case "failed":
                state = .failed
                if let value = server["error"], !value.isNull {
                    error = value.stringValue ?? value.canonicalString()
                } else {
                    error = rawStatus
                }
            case "pending":
                state = .starting
                error = nil
            default:
                state = .failed
                error = rawStatus
            }
            // Carry the registry id through, so Settings keys the row by the server's real identity
            // instead of by the display name Claude happened to echo back.
            let serverID = launchSpec.containerLocal.first { $0.name == name }?.id
                ?? launchSpec.bridged.first { $0.name == name }?.id
            return MCPContainerServerReport(
                name: name, serverID: serverID, state: state, error: error)
        }
    }

    /// The per-run observer of the CLI's stdout lines that reports the user's MCP servers' statuses
    /// off the `system/init` line, for the servers the lease advertised (a bridged server it skipped
    /// is not one). Nil when the session has no status-board identity.
    static func mcpInitLineObserver(
        run: RunSpec, skipped: [SkippedServer]
    ) -> (@Sendable (Data) async -> Void)? {
        guard let sessionUUID = UUID(uuidString: run.sessionID.rawValue) else { return nil }
        let skippedNames = Set(skipped.map(\.name))
        let advertisedMCP: MCPLaunchSpec? = {
            var spec = run.mcp
            spec?.bridged.removeAll { skippedNames.contains($0.name) }
            return spec
        }()
        let containerName = run.container?.name
        return { line in
            if let reports = mcpServerReports(fromInitLine: line, launchSpec: advertisedMCP) {
                await MCPContainerStatusBoard.shared.report(
                    sessionID: sessionUUID, containerName: containerName, servers: reports)
            }
        }
    }

    /// Trace label of a Claude subscription token a broker served to a session.
    nonisolated static let brokerCredentialLabel = "claude-oauth-token"

    /// The observer a session-bound proxy reports through (C3 A6).
    nonisolated static func brokerObserver(session: SessionID)
        -> ClaudeTokenProxy.CredentialServedObserver
    {
        { consumer in
            BrokerCredentialTap.emit(session, label: brokerCredentialLabel, consumer: consumer)
        }
    }

    /// `provider` with this session's attribution: a successful read reports the token as served to
    /// `session`. The container path no longer wraps its provider this way: the shared listener
    /// attributes every serve to each session leasing it (`ApprovalServerRegistry.acquireTokenProxy`,
    /// per-lessee attribution).
    nonisolated static func brokerAttributed(
        _ provider: @escaping @Sendable () async -> String?, session: SessionID?
    ) -> @Sendable () async -> String? {
        guard let session else { return provider }
        return {
            let token = await provider()
            if let token, !token.isEmpty {
                BrokerCredentialTap.emit(
                    session, label: brokerCredentialLabel,
                    consumer: ClaudeTokenProxy.credentialConsumer)
            }
            return token
        }
    }
}

// MARK: - The token proxy (the plugin's ClaudeModelProxy over Nucleic's spellings and services)

extension ClaudeModelProxyHost {
    /// Nucleic's proxy host: its mediated Claude login, its token-proxy setting, its translation
    /// override keys and upload-pump label, its placeholder key and guest proxy port, its auth log,
    /// the A6 broker tap and the registry's shared container listener. Translated host lanes read
    /// the threaded runtime host's credentials (nil = the app's own stores).
    static func nucleic(
        oauthTokenProvider: (@Sendable () async -> String?)?,
        approvalServerRegistry: ApprovalServerRegistry?, host: (any HydrangeaRuntimeHost)?
    ) -> ClaudeModelProxyHost {
        ClaudeModelProxyHost(
            oauthTokenProvider: oauthTokenProvider,
            tokenProxyEnabled: { ContainerServiceSettings.claudeTokenProxyEnabled },
            resolveTarget: TranslationTarget.nucleicResolver,
            translationCredentials: host?.credentials ?? NucleicCredentialPort.live,
            translatedAPIKeyPlaceholder: NucleicCredentialPort.translatedAPIKeyPlaceholder,
            containerBaseURL:
                "http://127.0.0.1:\(WorkspaceGuestContract.nucleicProxy.bridgePort)",
            // nil where the registry cannot listen (no `Network`): the plugin then knows this host
            // has no container credential proxy (companion item E1, table ES row ES4).
            containerLeases: ApprovalServerRegistry.hostsContainerTokenProxy
                ? approvalServerRegistry.map { registry -> any ClaudeContainerModelProxyLeasing in
                    NucleicContainerModelProxyLeases(
                        registry: registry, credentialPort: host?.credentials)
                }
                : nil,
            credentialServedObserver: { ClaudeCodeBackend.brokerObserver(session: $0) },
            uploadPumpQueueLabel: ClaudeTokenProxy.uploadPumpQueueLabel,
            log: NucleicLogSink.claudeAuth)
    }
}

/// The registry's shared container listener as the model proxy's container leases. The container's
/// translated lanes read provider keys through the threaded host's credentials, as the host-run
/// translation proxy does; no host = the app's own stores. The registry listens only where
/// `Network` exists, so elsewhere no lease is ever taken.
struct NucleicContainerModelProxyLeases: ClaudeContainerModelProxyLeasing {
    let registry: ApprovalServerRegistry
    let credentialPort: (any HydrangeaCredentialPort)?

    func acquire(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> Bool {
        await registry.acquireTokenProxy(
            for: container, socketPath: socketPath, target: target,
            credentialPort: credentialPort, session: session, tokenProvider: tokenProvider)
    }

    /// The lease's key comes from the registry's key table; it is never logged here.
    func acquireKeyed(
        container: String, socketPath: String, target: TranslationTarget?, session: SessionID?,
        tokenProvider: @escaping ClaudeTokenProxy.TokenProvider
    ) async -> ClaudeContainerModelProxyGrant {
        await registry.acquireTokenProxyKeyed(
            for: container, socketPath: socketPath, target: target,
            credentialPort: credentialPort, session: session, tokenProvider: tokenProvider)
    }

    func isActive(container: String, target: TranslationTarget?) async -> Bool {
        await registry.tokenProxyIsActive(for: container, target: target)
    }

    func release(container: String, target: TranslationTarget?, session: SessionID?) async {
        await registry.releaseTokenProxy(for: container, target: target, session: session)
    }
}

// MARK: - The step-hook route

/// Claude's A4 step hook registers on the approval server a lease landed on.
struct NucleicClaudeStepHooks: ClaudeStepHookHost {
    func hookServer(
        for lease: ToolEndpointLease, on endpoint: any HydrangeaToolEndpointPort
    ) async -> (any ClaudeStepHookServer)? {
        guard let server = await endpoint.leasedServer(lease) as? MCPApprovalServer else {
            return nil
        }
        return NucleicClaudeStepHookServer(server: server)
    }
}

/// The app approval server as the step hook's registrar.
struct NucleicClaudeStepHookServer: ClaudeStepHookServer {
    let server: MCPApprovalServer

    func registerClaudePreToolUse(
        token: String, handler: @escaping ClaudeStepBoundary.HookHandler
    ) async {
        await server.registerClaudePreToolUse(token: token, handler: handler)
    }
}

// MARK: - Container-local MCP servers' harness launch

extension MCPContainerServer {
    /// The per-server harness variable prefix secrets travel under. Per-server rather than global so
    /// two servers that both want `API_KEY` cannot collide in one harness environment; uppercased
    /// with every non-alphanumeric folded to `_` so the name is a portable shell identifier.
    ///
    /// Folding alone is not enough to keep the prefixes distinct — `github-api` and `github_api`
    /// fold to the same thing, and so do `A-B` and `A_B` — so the prefix ends in a short hash of the
    /// *unfolded* name. Two differently-named servers therefore never share a holder variable, which
    /// is what would otherwise let one server's secret be handed to the other's command.
    var harnessSecretEnvPrefix: String {
        let folded = name.uppercased().unicodeScalars.map { scalar -> Character in
            let isAlphanumeric = (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
            return isAlphanumeric ? Character(scalar) : "_"
        }
        return "NUCLEIC_MCP_SECRET_\(String(folded))_\(MCPContainerServer.shortHash(of: name))"
    }

    /// ``shellLaunch(secretEnvPrefix:)`` under that prefix — the one call every harness makes, so
    /// the prefix rule lives in exactly one place.
    func harnessLaunch() -> (command: String, args: [String], harnessEnv: [String: String]) {
        shellLaunch(secretEnvPrefix: harnessSecretEnvPrefix)
    }
}
