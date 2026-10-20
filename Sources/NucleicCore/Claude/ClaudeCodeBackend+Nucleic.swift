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
            contextWindowArguments: { AgentContextWindowSettings.claudeLaunchArguments(for: $0) },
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
            modelProxy: NucleicClaudeModelProxy(
                oauthTokenProvider: oauthTokenProvider,
                approvalServerRegistry: approvalServerRegistry, host: host),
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
            orchestraAskSupervisorHandler: resume.orchestraAskSupervisorHandler,
            meshMessaging: resume.meshMessaging,
            knowledge: resume.knowledge,
            obsidian: resume.obsidian,
            obsidianEvents: resume.obsidianEvents,
            pullRequestReview: resume.pullRequestReview,
            monitorEventSink: resume.monitorEventSink,
            mcp: resume.mcp,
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

// MARK: - The token proxy (stays app-side; the plugin takes it as its model-proxy port)

/// Nucleic's token proxy as the Claude backend's `AgentModelProxy`: one per backend, holding the
/// session's host listeners and its container lease. The code is the backend's former proxy wiring,
/// moved unchanged: a translated SKU reaches its translating lane (host listener per target, or the
/// container's shared dispatching listener); a genuine Claude run is re-bearered with a broker-fresh
/// token on every request when the proxy is enabled.
actor NucleicClaudeModelProxy: AgentModelProxy {
    /// Nucleic's mediated Claude subscription access token, refreshed on demand. A HOST-run turn would
    /// otherwise let `claude` read its OWN credential store (the macOS Keychain / `~/.claude`), which
    /// is NOT the login the user signed into through Nucleic. `nil` (tests / no broker) or a nil result
    /// → claude keeps its own auth.
    private let oauthTokenProvider: (@Sendable () async -> String?)?
    /// Vends the container's shared token-proxy listener.
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// The threaded runtime host, whose credentials the translated lanes read (nil = the app's own).
    private let host: (any HydrangeaRuntimeHost)?

    /// A host run's per-session loopback token proxy. Container runs instead lease one proxy from
    /// ``ApprovalServerRegistry`` because every session in a shared container reaches the same
    /// relayed Unix socket.
    private var hostTokenProxy: ClaudeTokenProxy?
    /// Memoized host-run base URL, so repeated turns reuse the one loopback listener.
    private var hostTokenProxyBaseURL: String?
    /// Translated host listeners are target-specific so genuine Claude runs retain the exact
    /// existing OAuth proxy path while mid-session GPT/Grok model changes select the right lane.
    private var hostTranslationTokenProxies: [TranslationTarget: ClaudeTokenProxy] = [:]
    private var hostTranslationTokenProxyBaseURLs: [TranslationTarget: String] = [:]
    private struct ContainerTokenProxyLease: Sendable, Equatable {
        let containerName: String
        let target: TranslationTarget?
        let session: SessionID?
    }
    /// The container + translation lane this backend leased. The registry shares one physical
    /// model-dispatching listener while accounting logical leases by this pair.
    private var containerTokenProxyLease: ContainerTokenProxyLease?

    init(
        oauthTokenProvider: (@Sendable () async -> String?)?,
        approvalServerRegistry: ApprovalServerRegistry?, host: (any HydrangeaRuntimeHost)?
    ) {
        self.oauthTokenProvider = oauthTokenProvider
        self.approvalServerRegistry = approvalServerRegistry
        self.host = host
    }

    func hostSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?
    ) async throws -> [String: String] {
        var hostEnv = environment
        if let target = TranslationTarget.forSKU(model) {
            guard let base = await ensureHostTranslationProxyBaseURL(target: target) else {
                throw BackendError.protocolViolation(
                    "Translated Claude session could not start its host proxy")
            }
            Self.applyTranslationEnvironment(target: target, to: &hostEnv)
            hostEnv["ANTHROPIC_BASE_URL"] = base
        } else {
            // Host-run `claude` reads its OWN credential store, not Nucleic's mediated login,
            // so a stale external login fails auth. This genuine-Claude branch deliberately
            // retains the existing API-key gate and mediated OAuth path byte-for-byte.
            let configuredAPIKey =
                hostEnv["ANTHROPIC_API_KEY"]
                ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
            let usesAPIKey = configuredAPIKey.map {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? false
            if !usesAPIKey, let oauthTokenProvider, let token = await oauthTokenProvider(),
               !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hostEnv["CLAUDE_CODE_OAUTH_TOKEN"] = token
                // A static `CLAUDE_CODE_OAUTH_TOKEN` can't rotate for the
                // life of the process, so a turn outliving the token 401s mid-turn. We
                // also point `claude` at the loopback proxy, which overwrites the bearer
                // with a broker-fresh token on every request — the static token above still
                // lets `claude` start and is simply superseded per request.
                if ContainerServiceSettings.claudeTokenProxyEnabled,
                   let base = await ensureHostTokenProxyBaseURL(
                       session: session, tokenProvider: oauthTokenProvider) {
                    hostEnv["ANTHROPIC_BASE_URL"] = base
                }
            }
        }
        return hostEnv
    }

    func containerSpawnEnvironment(
        _ environment: [String: String], session: SessionID?, model: String?,
        container name: String, spec cspec: ContainerSpec
    ) async throws -> [String: String] {
        var env = environment
        if let target = TranslationTarget.forSKU(model) {
            guard let proxySocket = cspec.proxySocketHostPath else {
                throw BackendError.protocolViolation(
                    "Translated Claude session has no container proxy socket")
            }
            let provider = oauthTokenProvider ?? { nil }
            guard await startContainerTokenProxy(
                containerName: name, socketPath: proxySocket, target: target, session: session,
                tokenProvider: provider)
            else {
                throw BackendError.protocolViolation(
                    "Translated Claude session could not start its container proxy")
            }
            Self.applyTranslationEnvironment(target: target, to: &env)
            env["ANTHROPIC_BASE_URL"] =
                "http://127.0.0.1:\(WorkspaceGuestContract.nucleicProxy.bridgePort)"
        } else {
            // Claude token proxy: start the host end of the relayed proxy socket and
            // point the guest `claude` at it via `ANTHROPIC_BASE_URL`, so every request is
            // re-bearered with a broker-fresh token — fixing mid-turn expiry while the
            // refresh token stays broker-only. The genuine-Claude path is unchanged.
            if ContainerServiceSettings.claudeTokenProxyEnabled,
               let proxySocket = cspec.proxySocketHostPath,
               let stagedOAuthToken = env["CLAUDE_CODE_OAUTH_TOKEN"],
               !stagedOAuthToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let oauthTokenProvider,
               await startContainerTokenProxy(
                   containerName: name, socketPath: proxySocket, target: nil, session: session,
                   tokenProvider: oauthTokenProvider) {
                env["ANTHROPIC_BASE_URL"] =
                    "http://127.0.0.1:\(WorkspaceGuestContract.nucleicProxy.bridgePort)"
            }
        }
        return env
    }

    func shutdown() async {
        // Tear down the token proxy (its loopback TCP listener, or the relayed unix socket) if this
        // session started one.
        #if canImport(Network) || os(Linux)
        await hostTokenProxy?.stop()
        hostTokenProxy = nil
        hostTokenProxyBaseURL = nil
        for proxy in hostTranslationTokenProxies.values { await proxy.stop() }
        hostTranslationTokenProxies.removeAll()
        hostTranslationTokenProxyBaseURLs.removeAll()
        #endif
        if let containerTokenProxyLease {
            await approvalServerRegistry?.releaseTokenProxy(
                for: containerTokenProxyLease.containerName,
                target: containerTokenProxyLease.target,
                session: containerTokenProxyLease.session)
            self.containerTokenProxyLease = nil
        }
    }

    /// Start (once) the session's host token proxy and return its `ANTHROPIC_BASE_URL`. Reused across
    /// this session's turns. Returns nil if the platform has no loopback listener or the bind fails —
    /// the caller then leaves `claude` on the static token alone (no regression, just no mid-turn
    /// rotation).
    private func ensureHostTokenProxyBaseURL(
        session: SessionID?, tokenProvider: @escaping @Sendable () async -> String?
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTokenProxyBaseURL { return base }
        let proxy = ClaudeTokenProxy(tokenProvider: tokenProvider)
        // This proxy serves only this backend's session, so its serves are that session's
        // credential reads (C3 A6): the label and consumer reach the trace, never the token.
        if let session {
            await proxy.setCredentialServedObserver(ClaudeCodeBackend.brokerObserver(session: session))
        }
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTokenProxy = proxy
            hostTokenProxyBaseURL = base
            return base
        } catch {
            claudeAuthLog.error("Claude token proxy failed to start: \(String(describing: error), privacy: .public)")
            return nil
        }
        #else
        _ = session
        return nil
        #endif
    }

    /// Start (once per target) a host translating proxy. Keeping these separate from
    /// ``hostTokenProxy`` guarantees a genuine Claude SKU stays on its unchanged OAuth path.
    private func ensureHostTranslationProxyBaseURL(
        target: TranslationTarget
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTranslationTokenProxyBaseURLs[target] { return base }
        let proxy = ClaudeTokenProxy(
            tokenProvider: { nil },
            upstream: host.map {
                TranslatingUpstream.make(target: target, credentialPort: $0.credentials)
            } ?? TranslatingUpstream.make(target: target))
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTranslationTokenProxies[target] = proxy
            hostTranslationTokenProxyBaseURLs[target] = base
            return base
        } catch {
            claudeAuthLog.error(
                "Claude translation proxy failed to start: \(String(describing: error), privacy: .public)")
            return nil
        }
        #else
        _ = target
        return nil
        #endif
    }

    private static func applyTranslationEnvironment(
        target: TranslationTarget, to environment: inout [String: String]
    ) {
        environment["ANTHROPIC_API_KEY"] = NucleicCredentialPort.translatedAPIKeyPlaceholder
        environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
        environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = target.backgroundModelID
        environment["ANTHROPIC_DEFAULT_OPUS_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_SONNET_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_FABLE_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_SMALL_FAST_MODEL"] = target.backgroundModelID
        environment["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"] = "1"
    }

    /// Start (once) the session's token proxy on the relayed unix socket for a container run. Returns
    /// whether it's listening — the caller sets `ANTHROPIC_BASE_URL` only then, so a bind failure
    /// leaves `claude` on the static token rather than pointing it at a dead endpoint. The shared
    /// listener attributes what it serves to every session leasing it (C3 A6, per lessee).
    private func startContainerTokenProxy(
        containerName: String,
        socketPath: String,
        target: TranslationTarget?,
        session: SessionID?,
        tokenProvider: @escaping @Sendable () async -> String?
    ) async -> Bool {
        #if canImport(Network)
        guard let approvalServerRegistry else { return false }
        let requestedLease = ContainerTokenProxyLease(
            containerName: containerName, target: target, session: session)
        if containerTokenProxyLease == requestedLease {
            if await approvalServerRegistry.tokenProxyIsActive(
                for: containerName, target: target) { return true }
            containerTokenProxyLease = nil
        }
        if let previous = containerTokenProxyLease {
            await approvalServerRegistry.releaseTokenProxy(
                for: previous.containerName, target: previous.target, session: previous.session)
            containerTokenProxyLease = nil
        }
        // The container's translated lanes read provider keys through the threaded host's
        // credentials, as the host-run translation proxy does; no host = the app's own stores.
        let acquired = await approvalServerRegistry.acquireTokenProxy(
            for: containerName, socketPath: socketPath, target: target,
            credentialPort: host?.credentials, session: session, tokenProvider: tokenProvider)
        if acquired { containerTokenProxyLease = requestedLease }
        return acquired
        #else
        _ = (containerName, socketPath, target, session, tokenProvider)
        return false
        #endif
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
