import Foundation

/// First-class xAI Grok backend. Each turn runs the documented headless CLI surface:
/// `grok -p <prompt> --output-format streaming-json --reasoning-effort <level>`.
/// Follow-ups use `--resume`; tool decisions are bridged through Grok's blocking `PreToolUse`
/// hook into Nucleic's ordinary approval coordinator.
public actor GrokBuildBackend: AgentBackend {
    public static let id = BackendID.grok

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: true,
        allowAlwaysScopes: [.session, .toolName, .toolNameWithPattern],
        canModifyToolInput: false,
        partialMessageStreaming: true,
        emitsThinking: true,
        emitsFileChangeEvents: false,
        nativeResume: true,
        sandboxModes: [],
        followUpWhileRunning: false)

    public struct Configuration: Sendable {
        public var executable: String
        public var permissionMode: String
        public var now: @Sendable () -> Date

        public init(
            executable: String = "grok",
            permissionMode: String = "bypassPermissions",
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.executable = executable
            self.permissionMode = permissionMode
            self.now = now
        }
    }

    private let configuration: Configuration
    private let processHost: ProcessHost
    public let approvals: ApprovalCoordinator
    private let conflictCoordinator: ConflictCoordinator?
    /// The composed runtime host this backend was constructed with (platform plan A2); `nil` in
    /// tests. The hook's raw-shell and edit arbitration reach the lock system through its edit-gate port.
    private let host: (any HydrangeaRuntimeHost)?
    private var editGate: (any HydrangeaEditGatePort)? {
        resolveBackendEditGate(host: host, coordinator: conflictCoordinator)
    }
    private let containerManager: ContainerManager?
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// Kept for the private tool endpoint a backend with no composed host builds (tests).
    private let macVMManager: MacVMManager?
    /// The host tool endpoint this backend leases its runs' tools from (platform plan A2, P6): the
    /// composed host's, or a private one over the services it was built with. Grok's own approval hook
    /// covers only *its* built-in tools; the lease is what puts the host's tools — the knowledge graph,
    /// ask-user, plan review, mesh, monitor, host/VM/container execution — on the table at all.
    /// Resolved on first use.
    private var leasedEndpoint: (any HydrangeaToolEndpointPort)?
    /// The lease the live run holds; released by `teardownTurn()`.
    private var activeLease: ToolEndpointLease?

    private var handle: (any ProcessHandle)?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var agentWorkdir: String?
    private var hookConfig: GrokHookConfig?
    private var mcpConfig: GrokMCPConfig?
    private var activeContainerName: String?
    /// The workspace port this run's container launched through (A2 P6) and the workspace it holds;
    /// `teardownTurn()` releases it, which arms the container's idle timer.
    private var runWorkspaces: (any HydrangeaWorkspaceExecPort)?
    private var runWorkspace: PreparedWorkspace?
    #if os(macOS)
    /// The run's generation-scoped attachment; the host settles an emergency stop through it.
    private var runAttachment: WorkspaceRunAttachment?
    /// The attachment's turn-activity feed (D2's 90-second expected-activity lease, host-owned).
    private var containerTurnActivityPublisher: BackendRunActivity?
    #endif
    private var provisionalSeq: UInt64 = 0
    private var interruptRequested = false
    private var terminating = false
    private var sawRunFinished = false
    private var autoApprove = false
    private var bridgedMCPServerNames: Set<String> = []
    public private(set) var backendSessionID: String?

    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        conflictCoordinator: ConflictCoordinator? = nil,
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        host: (any HydrangeaRuntimeHost)? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvals = approvals
        self.conflictCoordinator = conflictCoordinator
        self.host = host
        self.containerManager = containerManager
        self.approvalServerRegistry = approvalServerRegistry
        self.macVMManager = macVMManager
        _ = approvalServer  // the lease brings its own server; the parameter keeps callers compiling
    }

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil, fork: false)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(
            run: Self.runSpec(resuming: resume), resumeSessionID: resume.backendSessionID,
            fork: resume.fork)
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
            orchestraAskSupervisorHandler: resume.orchestraAskSupervisorHandler,
            meshMessaging: resume.meshMessaging, monitorEventSink: resume.monitorEventSink,
            mcp: resume.mcp,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    public func send(_ input: AgentInput) async throws {
        throw BackendError.unsupported("grok -p is single-shot; follow-ups resume a new turn")
    }

    public func respond(
        to approvalID: ApprovalID, _ decision: Decision, by responder: String
    ) async throws {
        let outcome = await approvals.resolve(approvalID, decision, by: responder)
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
    }

    public func interrupt() async {
        interruptRequested = true
        // Host commands the run started through the host's tools outlive the `grok` process,
        // so reap them here just as Claude and the ACP backends do.
        if let endpoint = leasedEndpoint, let sessionID {
            await endpoint.noteStopRequested(session: sessionID)
            await endpoint.interruptProcesses(session: sessionID)
        }
        handle?.interruptThenKill()
    }

    /// Host commands run through the host's tools, so a hang alert (and its Kill) is resolved there.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        guard let endpoint = leasedEndpoint, let sessionID else { return }
        await endpoint.resolveProcessStall(session: sessionID, stallID: stallID, kill: kill)
    }

    /// Kill every armed background watch because the user said so; the watches belong to the host's
    /// tools, not to this agent.
    public func stopArmedMonitors() async -> [String] {
        guard let endpoint = leasedEndpoint, let sessionID else { return [] }
        return await endpoint.stopArmedMonitors(session: sessionID)
    }

    /// The endpoint this backend leases its runs' tools from. See ``leasedEndpoint``.
    private func resolveToolEndpoint() -> any HydrangeaToolEndpointPort {
        if let leasedEndpoint { return leasedEndpoint }
        let endpoint = NucleicToolEndpoint.resolved(
            host: host, processHost: processHost, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry, approvals: approvals,
            now: configuration.now)
        leasedEndpoint = endpoint
        return endpoint
    }

    /// Lease this run's tools from the host and remember what the client must be told. The backend
    /// contributes its native gates only: the `grok` hook's pre-tool-use arbitration, the transcript
    /// hand-off and the run-cancel action ("cancel the run" has to interrupt this backend's `grok`).
    private func leaseTools(
        _ run: RunSpec, placement: WorkspacePlacement, on endpoint: any HydrangeaToolEndpointPort
    ) async throws -> ToolEndpointLease {
        let lease = try await endpoint.leaseForRun(
            run, backend: .grok, placement: placement, approvals: approvals, now: configuration.now,
            callbacks: ToolEndpointCallbacks(
                preToolUse: { [weak self] call in
                    guard let self else { return .deny(reason: "Session ended") }
                    return await self.handlePreToolUse(call)
                },
                emit: { [weak self] kind, nativeType in
                    Task { await self?.emit(kind, nativeType: nativeType) }
                },
                cancelRun: { [weak self] in await self?.cancelForBridgedTool() }))
        activeLease = lease
        return lease
    }

    private func cancelForBridgedTool() {
        interruptRequested = true
        handle?.interruptThenKill()
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        await handle?.terminate()
        await teardownTurn()
        // The leased tools are the host's, held per session: end the session's armed watches, scratch
        // containers and in-flight commands, which would otherwise outlive it.
        if let endpoint = leasedEndpoint, let sessionID { await endpoint.endSession(sessionID) }
    }

    private nonisolated func makeStream(
        run: RunSpec, resumeSessionID: String?, fork: Bool
    ) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runLoop(
                    run: run, resumeSessionID: resumeSessionID, fork: fork,
                    continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runLoop(
        run: RunSpec, resumeSessionID: String?, fork: Bool,
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    ) async {
        self.continuation = continuation
        sessionID = run.sessionID
        agentWorkdir = run.container?.workdir ?? run.worktree
        interruptRequested = false
        terminating = false
        sawRunFinished = false
        autoApprove = run.autoApprove
        bridgedMCPServerNames = Set(run.mcp?.bridged.map(\.name) ?? [])

        let prompt = Self.promptText(run.prompt, systemPrompt: run.appendSystemPrompt)
        if prompt.isEmpty {
            backendSessionID = resumeSessionID
            finishRun(.completed)
            continuation.finish()
            return
        }

        let stderrTail = GrokStderrTail()
        // The config lives in the *user's worktree*, so removing it can never be conditional on
        // reaching a particular exit. `teardownTurn` covers the ordinary and error paths; this
        // covers a cancellation that unwinds past both. `cleanup` is idempotent.
        defer {
            let leftover = mcpConfig
            mcpConfig = nil
            leftover?.cleanup()
        }
        do {
            // The workspace port this run would launch through answers whether it can be
            // containerized (A2 P9 prep), so the decision does not read the container manager.
            let workspacePort = NucleicWorkspaceExec.resolved(
                host: host, processHost: processHost, containerManager: containerManager,
                endpoint: resolveToolEndpoint())
            let isContainerized = workspacePort.servesContainers
                && run.container?.controlSocketHostPath != nil
            let hookURL: String
            var launchEnvironment = run.extraEnv

            // Lease this run's tool endpoint from the host. The lease picks the server (the shared
            // Control container's, or one of its own), mints the token, and registers the host's
            // tools and report routes; this backend contributes its hook gate, the transcript
            // hand-off and the run-cancel action. The provider-neutral tool surface is on both the
            // container and host paths: without it a Grok turn is *told* about the knowledge graph by
            // the environment briefing while having no tool to write it back with.
            let endpoint = resolveToolEndpoint()
            let placement: WorkspacePlacement
            if isContainerized, let container = run.container {
                placement = .container(container)
            } else {
                placement = .host
            }
            let lease = try await leaseTools(run, placement: placement, on: endpoint)
            let token = lease.token
            let blockedNatives = lease.nativeRolesToBlock
            // The hook posts to the leased server, one path next to the MCP endpoint.
            let baseURL = lease.url.hasSuffix("/mcp") ? String(lease.url.dropLast(4)) : lease.url
            hookURL = baseURL + MCPApprovalServer.preToolUsePath

            if isContainerized, let container = run.container {
                // The workspace port brings the container up under a lease and binds its control
                // socket to the leased server in the platform's order (A2 P6).
                let workspaces = workspacePort
                runWorkspaces = workspaces
                let workspace = try await workspaces.prepare(
                    .container(container), session: run.sessionID, endpoint: lease)
                runWorkspace = workspace
                activeContainerName = workspace.containerName ?? container.name
                #if os(macOS)
                let attachment = await workspaces.attachRun(workspace) { [weak self] loss in
                    await self?.deliverWorkspaceRunLoss(loss)
                }
                runAttachment = attachment
                containerTurnActivityPublisher = attachment.map {
                    BackendRunActivity(workspaces: workspaces, attachment: $0)
                }
                #endif
                // In-guest the endpoint is the control bridge, which relays over the session's
                // vsock control plane to the same server the hook posts to.
                launchEnvironment = container.env.merging(run.extraEnv) { _, new in new }
                launchEnvironment.merge(lease.hookEnv) { _, new in new }
            }
            // A server that could not be wired up is not in the lease, so it is not advertised:
            // writing it into the TOML would hand `grok` a URL that 404s on every call.
            bridgedMCPServerNames = Set(
                lease.servers.filter { if case .http = $0.transport { return true } else { return false } }
                    .map(\.name))

            let hook = try GrokHookConfig.generate(
                inWorktree: run.worktree, serverURL: hookURL, token: token)
            hookConfig = hook
            launchEnvironment.merge(hook.environment) { _, new in new }
            // `grok` has no MCP command-line flag, so the server is advertised through the
            // project config file it reads at startup (see `GrokMCPConfig`), rendered from the lease.
            let generatedMCPConfig = try GrokMCPConfig.generate(
                inWorktree: run.worktree, sections: MCPClientConfig.grokSections(lease))
            mcpConfig = generatedMCPConfig
            // Container-local servers' resolved secrets are named by the config and carried here.
            launchEnvironment.merge(generatedMCPConfig.harnessEnvironment) { _, new in new }

            let args = Self.commandArguments(
                prompt: prompt, model: run.model, effort: run.effort,
                permissionMode: configuration.permissionMode,
                resumeSessionID: resumeSessionID, fork: fork, extraArgs: run.extraArgs,
                nativeSubagentsDisabled: blockedNatives.contains(.subagentSpawn))

            let isHostRun = !isContainerized
            var hostManagedGitEnvironment: [String: String] = [:]
            let hostManagedGitCleanup: @Sendable () -> Void
            if isHostRun {
                let (environment, cleanup) = GitHubCredentialProvisioner.provisionHost()
                hostManagedGitEnvironment = environment
                hostManagedGitEnvironment.removeValue(forKey: "GH_CONFIG_DIR")
                hostManagedGitCleanup = cleanup
            } else {
                hostManagedGitCleanup = {}
            }
            defer { hostManagedGitCleanup() }

            let handle: any ProcessHandle
            if isContainerized, let workspaces = runWorkspaces, let workspace = runWorkspace {
                handle = try await workspaces.launch(
                    ProcessSpec(
                        executable: configuration.executable, args: args, cwd: workspace.workdir,
                        env: launchEnvironment, stdinMode: .pipe),
                    in: workspace, as: nil)
            } else {
                let spec = ProcessSpec(
                    executable: configuration.executable, args: args, cwd: run.worktree,
                    env: launchEnvironment.merging(hostManagedGitEnvironment) { _, new in new },
                    stdinMode: .closed)
                handle = try await processHost.launch(spec)
            }
            // The attachment feeds the handle's raw output to its activity publisher itself.
            self.handle = handle
            #if os(macOS)
            containerTurnActivityPublisher?.publish(.modelStreamOpen, expectsActivity: true)
            #endif

            let stderrTask = Task {
                for try await line in handle.stderrLines {
                    stderrTail.append(String(decoding: line, as: UTF8.self))
                }
            }
            let decoder = GrokStreamDecoder(
                fallbackModel: run.model ?? "", fallbackCWD: run.worktree)
            for try await line in handle.stdoutLines {
                for decoded in decoder.decode(line: line) {
                    #if os(macOS)
                    let decodedAt = DispatchTime.now().uptimeNanoseconds
                    containerTurnActivityPublisher?.publish(.decodedEvent, at: decodedAt)
                    switch decoded.kind {
                    case .sessionStarted, .assistantText, .thinking, .toolResult:
                        containerTurnActivityPublisher?.publish(
                            .modelStreamOpen, at: decodedAt, expectsActivity: true)
                    case .toolCallStarted, .toolCallCompleted:
                        containerTurnActivityPublisher?.publish(
                            .pendingControl, at: decodedAt, expectsActivity: false)
                    case .turnCompleted, .runFinished:
                        containerTurnActivityPublisher?.publish(
                            .decodedEvent, at: decodedAt, expectsActivity: false)
                    default:
                        break
                    }
                    #endif
                    if case .sessionStarted(let started) = decoded.kind,
                        !started.backendSessionID.isEmpty
                    {
                        backendSessionID = started.backendSessionID
                    }
                    var kind = decoded.kind
                    if case .runFinished(let finished) = kind {
                        sawRunFinished = true
                        if interruptRequested {
                            kind = .runFinished(RunFinished(
                                outcome: .interrupted, finalText: finished.finalText,
                                totalUsage: finished.totalUsage,
                                durationMs: finished.durationMs))
                        }
                    }
                    emit(kind, nativeType: decoded.nativeType)
                }
            }

            let exitCode = await handle.wait()
            stderrTask.cancel()
            if !sawRunFinished {
                if exitCode != 0 && !interruptRequested && !terminating {
                    emit(.error(AgentError(
                        recoverable: false,
                        message: BackendDiagnostics.abnormalExitMessage(
                            tool: "grok", exitCode: exitCode,
                            stderrTail: stderrTail.joined(),
                            containerized: isContainerized))), nativeType: nil)
                }
                finishRun(
                    interruptRequested ? .interrupted
                        : (terminating || exitCode == 0) ? .completed : .errored)
            }
            await approvals.cancelOutstanding(reason: "Run ended")
            await teardownTurn()
            continuation.finish()
        } catch {
            await approvals.cancelOutstanding(reason: "Run failed")
            if interruptRequested || terminating {
                finishRun(interruptRequested ? .interrupted : .completed)
                await teardownTurn()
                continuation.finish()
            } else {
                await teardownTurn()
                continuation.finish(throwing: error)
            }
        }
    }

    private func handlePreToolUse(
        _ call: MCPApprovalServer.PreToolUseCall
    ) async -> MCPApprovalServer.PreToolUseDecision {
        #if os(macOS)
        containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
        #endif
        // Nucleic's own MCP tools gate themselves inside their handlers (a `host_exec` prompt, an
        // approval card, a one-off file consent). Grok's hook fires for them too, so without this
        // the same action would be prompted twice.
        if Self.concernsNucleicMCP(
            call.toolName, bridgedServerNames: bridgedMCPServerNames)
        {
            return .allow
        }
        let normalized = Self.normalizedTool(call.toolName, input: call.input)
        let toolName = normalized.name
        let input = normalized.input

        // Misrouted-prompt guard (docs/PROJECT_MISROUTE.md), ahead of the locks: a call that reaches
        // into another Nucleic project means the prompt was typed in the wrong project, so refuse it
        // and let the store raise the card and halt the run. Reads count, which is what puts the
        // halt before any edit.
        if let conflictCoordinator, let sessionID {
            let match: ProjectMisrouteMatch?
            if toolName == "Bash", let command = input["command"]?.stringValue {
                match = await conflictCoordinator.checkProjectScope(
                    sessionID: sessionID, command: command, workdir: call.cwd ?? agentWorkdir)
            } else {
                match = await conflictCoordinator.checkProjectScope(
                    sessionID: sessionID,
                    paths: GenericRiskClassifier.referencedPaths(toolName: toolName, input: input))
            }
            if let match {
                return .deny(reason: ProjectMisroutePrompt.denial(match: match))
            }
        }

        if toolName == "Bash", let command = input["command"]?.stringValue {
            let clearance: EditClearance
            if let editGate {
                clearance = await editGate.clearShellWrites(
                    session: sessionID ?? SessionID(rawValue: "unknown"), command: command,
                    workdir: call.cwd ?? agentWorkdir, toolCallID: call.toolUseID)
            } else if let reason = WorktreeMutationGuard.denialReason(command: command) {
                clearance = .deny(reason: reason)
            } else {
                clearance = .clear
            }
            if let reason = clearance.denialReason { return .deny(reason: reason) }
        }

        let paths = GenericRiskClassifier.editedPaths(toolName: toolName, input: input)
        if let editGate, !paths.isEmpty {
            // The port maps the arbitration outcome to the refusal text: a refusal with its own
            // notice (an Orchestra worker outside its file scope, LOCKING §11.3; an update-on-grant
            // merge conflict, §4.5) states the real reason and beats the contention wording.
            let clearance = await editGate.clearEdit(
                session: sessionID ?? SessionID(rawValue: "unknown"), task: "",
                files: paths, toolCallID: call.toolUseID)
            if let reason = clearance.denialReason { return .deny(reason: reason) }
        }

        let requiresExplicitUserDecision = NucleicApprovalPolicy.requiresExplicitUserDecision(
            toolName: toolName, input: input)
        if !requiresExplicitUserDecision,
            let cached = await approvals.cachedDecision(toolName: toolName, input: input)
        {
            return Self.hookDecision(cached.decision)
        }
        let risk = NucleicApprovalPolicyAdapter.resolved(host).risk(
            toolName: toolName, input: input)
        if risk == .readOnly, !requiresExplicitUserDecision {
            return .allow
        }
        if NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: autoApprove, risk: risk,
            requiresExplicitUserDecision: requiresExplicitUserDecision)
        {
            return .allow
        }

        let request = ApprovalRequest(
            id: .generate(), sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: call.toolUseID, toolName: toolName, input: input,
            title: NucleicApprovalPolicyAdapter.resolved(host).title(
                toolName: toolName, input: input), risk: risk,
            createdAt: configuration.now())
        emit(.approvalRequested(request), nativeType: "grok/pre_tool_use")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)
        if case .cancelRun = resolved.decision {
            interruptRequested = true
            handle?.interruptThenKill()
        }
        return Self.hookDecision(resolved.decision)
    }

    private func teardownTurn() async {
        var attachment: WorkspaceRunAttachment?
        #if os(macOS)
        // Detach first, as the registration was dropped first.
        attachment = runAttachment
        containerTurnActivityPublisher = nil
        runAttachment = nil
        if let workspaces = runWorkspaces, let workspace = runWorkspace, let attachment {
            await workspaces.detachRun(workspace, attachment: attachment)
        }
        #endif
        if let endpoint = leasedEndpoint, let lease = activeLease {
            // Releasing the lease unregisters its token, which already cascades into the bridged
            // registrations for it, and stops a server the lease created. A shared per-container
            // server keeps serving the other sessions in the box.
            await endpoint.release(lease)
            activeLease = nil
        }
        bridgedMCPServerNames.removeAll()
        hookConfig?.cleanup()
        hookConfig = nil
        mcpConfig?.cleanup()
        mcpConfig = nil
        if let handle { await handle.terminate() }
        self.handle = nil
        if let workspaces = runWorkspaces, let workspace = runWorkspace {
            await workspaces.release(workspace, attachment: attachment)
        }
        runWorkspace = nil
        runWorkspaces = nil
        activeContainerName = nil
    }

    #if os(macOS)
    /// Settle an emergency container replacement on the ordinary Grok event surface.
    private func deliverWorkspaceRunLoss(_ loss: WorkspaceRunLoss) {
        guard loss.attachment == runAttachment, loss.isCurrent(),
              !sawRunFinished,
              !interruptRequested, !terminating
        else { return }
        interruptRequested = true
        handle?.sendSignal(SIGKILL)
        handle?.forceCloseStreams()
        emit(
            .error(AgentError(recoverable: true, message: loss.message)),
            nativeType: nil)
        finishRun(.errored)
    }
    #endif

    private func finishRun(_ outcome: RunFinished.Outcome) {
        guard !sawRunFinished else { return }
        sawRunFinished = true
        emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
    }

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        #if os(macOS)
        switch kind {
        case .approvalRequested:
            containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
        case .turnCompleted, .runFinished:
            containerTurnActivityPublisher?.publish(.decodedEvent, expectsActivity: false)
        default:
            break
        }
        #endif
        provisionalSeq += 1
        continuation?.yield(AgentEvent(
            sessionID: sessionID ?? SessionID(rawValue: "unknown"), seq: provisionalSeq,
            at: configuration.now(), backend: .grok, nativeType: nativeType, kind: kind))
    }

    static func reasoningEffort(_ effort: String?) -> String? {
        guard let effort, !effort.isEmpty else { return nil }
        if effort == "auto" { return "high" }
        if OrchestrationMode.isOrchestra(effort) { return "high" }
        return effort
    }

    static func commandArguments(
        prompt: String, model: String?, effort: String?, permissionMode: String,
        resumeSessionID: String?, fork: Bool, extraArgs: [String],
        nativeSubagentsDisabled: Bool = false
    ) -> [String] {
        var args = [
            "-p", prompt,
            "--output-format", "streaming-json",
            "--permission-mode", permissionMode,
        ]
        if let model, !model.isEmpty { args += ["--model", model] }
        if let effort = reasoningEffort(effort) {
            args += ["--reasoning-effort", effort]
        }
        if let resumeSessionID, !resumeSessionID.isEmpty {
            args += ["--resume", resumeSessionID]
            if fork { args.append("--fork-session") }
        }
        args += extraArgs
        // Last wins: a caller-supplied argument cannot restore Grok's provider-native workers in a
        // session whose delegation must flow through Nucleic.
        if nativeSubagentsDisabled { args.append("--no-subagents") }
        return args
    }

    static func promptText(_ input: AgentInput, systemPrompt: String?) -> String {
        var pieces: [String] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            pieces.append("[Nucleic environment instructions]\n" + systemPrompt)
        }
        for part in input.parts {
            switch part {
            case .text(let text): pieces.append(text)
            case .context(let label, let body): pieces.append("[\(label)]\n\(body)")
            case .attachment(let attachment):
                pieces.append("[Attached file: \(attachment.filename)]")
            }
        }
        return pieces.joined(separator: "\n\n")
    }

    static func normalizedTool(_ rawName: String, input: JSONValue) -> (name: String, input: JSONValue) {
        // An unrecognized tool keeps its raw name — it then classifies as `.unknown` and surfaces
        // for approval, which is the safe default for a tool we can't reason about.
        let name = GrokToolNames.canonical(rawName) ?? rawName
        var fields = input.objectValue ?? [:]
        if ["Edit", "Write", "Read"].contains(name), fields["file_path"] == nil,
            let path = fields["path"]?.stringValue
        {
            fields["file_path"] = .string(path)
        }
        return (name, .object(fields))
    }

    /// Whether a hook event names a tool already gated by Nucleic: either Nucleic's own server or
    /// one of this run's host-bridged servers. Container-local names are deliberately absent and
    /// retain Grok's ordinary PreToolUse approval flow.
    ///
    /// `rawName` is a machine tool-identity field, so both the qualified `mcp__<server>__<tool>` and
    /// Grok's bare `<server>__<tool>` spelling count. Separator-shaped variants (`<server>.` and
    /// `<server>:`) are deliberately *not* matched anywhere: they are prose shapes, and a server
    /// named `git` would otherwise silence the gate for every `git: push` and `git.push` in a
    /// free-form field.
    static func concernsNucleicMCP(
        _ rawName: String, bridgedServerNames: Set<String> = []
    ) -> Bool {
        var serverNames = bridgedServerNames
        serverNames.insert(GrokMCPConfig.serverName)
        return serverNames.contains { name in
            rawName.hasPrefix("\(name)__") || rawName.hasPrefix("mcp__\(name)__")
        }
    }

    static func hookDecision(_ decision: Decision) -> MCPApprovalServer.PreToolUseDecision {
        switch decision {
        case .allow, .allowAlways: return .allow
        case .deny(let reason): return .deny(reason: reason ?? "Denied in Nucleic")
        case .cancelRun: return .deny(reason: "Run cancelled in Nucleic")
        }
    }
}

private final class GrokStderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
        if lines.count > 50 { lines.removeFirst(lines.count - 50) }
    }

    func joined() -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.suffix(10).joined(separator: "\n")
    }
}
