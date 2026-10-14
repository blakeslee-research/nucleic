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
    private var leasedEndpoint: NucleicToolEndpoint?
    /// The lease the live run holds; released by `teardownTurn()`.
    private var activeLease: ToolEndpointLease?

    private var handle: (any ProcessHandle)?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var agentWorkdir: String?
    private var hookConfig: GrokHookConfig?
    private var mcpConfig: GrokMCPConfig?
    private var activeContainerName: String?
    #if os(macOS)
    /// Generation-scoped D4 attachment. The manager snapshots this callback before emergency stop.
    private var attachedContainerRunRegistration: ContainerAttachedRunRegistration?
    /// D2 activity record + expected-activity lease for that exact attachment.
    private var containerTurnActivityPublisher: ContainerTurnActivityPublisher?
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
    private func resolveToolEndpoint() -> NucleicToolEndpoint {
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
        _ run: RunSpec, placement: WorkspacePlacement, on endpoint: NucleicToolEndpoint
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
            let isContainerized = containerManager != nil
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

            if isContainerized, let containerManager, let container = run.container {
                let server = await endpoint.leasedServer(lease)
                let ready = try await ContainerControlPlane.bringUp(
                    spec: container, manager: containerManager, server: server)
                activeContainerName = ready.containerName
                #if os(macOS)
                let registration = await containerManager.registerContainerAttachedRun(
                    sessionID: run.sessionID, containerName: ready.containerName
                ) { [weak self] outcome in
                    await self?.deliverContainerRestartOutcome(outcome)
                }
                attachedContainerRunRegistration = registration
                if let registration {
                    let publisher = ContainerTurnActivityPublisher(
                        manager: containerManager, registration: registration)
                    containerTurnActivityPublisher = publisher
                    publisher.start()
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
            if isContainerized, let containerManager, let container = run.container {
                handle = try await containerManager.exec(
                    name: activeContainerName ?? container.name, workdir: container.workdir,
                    env: launchEnvironment,
                    argv: [configuration.executable] + args,
                    uid: container.runAsUID, gid: container.runAsGID)
            } else {
                let spec = ProcessSpec(
                    executable: configuration.executable, args: args, cwd: run.worktree,
                    env: launchEnvironment.merging(hostManagedGitEnvironment) { _, new in new },
                    stdinMode: .closed)
                handle = try await processHost.launch(spec)
            }
            self.handle = handle
            #if os(macOS)
            if let containerHandle = handle as? ContainerizedProcessHandle,
               let publisher = containerTurnActivityPublisher {
                containerHandle.setRawActivityObserver { [weak publisher] nanos in
                    publisher?.publish(.rawOutput, at: nanos)
                }
            }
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
                    paths: RiskClassifier.referencedPaths(toolName: toolName, input: input))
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

        let paths = RiskClassifier.editedPaths(toolName: toolName, input: input)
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
        let risk = RiskClassifier.classify(toolName: toolName, input: input)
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
            title: RiskClassifier.title(toolName: toolName, input: input), risk: risk,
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

    /// Gate a user-configured host MCP tool at the proxy boundary. The server owns any filesystem
    /// effects after this point, so project-path and worktree-lock heuristics do not apply; exact
    /// arguments, annotation-derived risk, remembered grants, and Auto still use Nucleic's shared
    /// approval policy and coordinator.
    /// Internal rather than private so `MCPBackendApprovalTests` can assert that a server-claimed
    /// `readOnlyHint` no longer buys a skipped prompt here.
    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall
    ) async -> MCPBridgedToolDecision {
        let input = call.arguments ?? .object([:])
        let risk = MCPToolRisk.risk(for: call.annotations)
        let hasRememberedRule: Bool
        if risk == .destructive {
            hasRememberedRule = false
        } else {
            hasRememberedRule = await approvals.cachedDecision(
                toolName: call.qualifiedName, input: input) != nil
        }
        if let decision = MCPBridgedToolPolicy.preDecision(
            call: call,
            autoApprove: autoApprove,
            remembered: { qualifiedName, arguments in
                qualifiedName == call.qualifiedName
                    && (arguments ?? .object([:])) == input
                    && hasRememberedRule
            })
        {
            return decision
        }

        let heading = "MCP \(call.serverName): \(call.toolName)"
        let summary = call.toolDescription?
            .split(whereSeparator: { $0.isNewline })
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = summary.flatMap { $0.isEmpty ? nil : "\(heading)\n\($0)" } ?? heading
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: call.qualifiedName,
            input: input,
            title: title,
            risk: risk,
            createdAt: configuration.now())
        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow, .allowAlways:
            return .allow
        case .deny(let reason):
            return .deny(reason: reason ?? "The user denied this MCP tool call.")
        case .cancelRun:
            interruptRequested = true
            handle?.interruptThenKill()
            return .deny(reason: "The user cancelled the run.")
        }
    }

    private func teardownTurn() async {
        #if os(macOS)
        (handle as? ContainerizedProcessHandle)?.setRawActivityObserver(nil)
        containerTurnActivityPublisher?.stop()
        containerTurnActivityPublisher = nil
        if let registration = attachedContainerRunRegistration {
            await containerManager?.unregisterContainerAttachedRun(registration)
            attachedContainerRunRegistration = nil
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
        if let name = activeContainerName {
            await containerManager?.finished(name: name)
        }
        activeContainerName = nil
    }

    #if os(macOS)
    /// Settle an emergency container replacement on the ordinary Grok event surface.
    private func deliverContainerRestartOutcome(_ outcome: ContainerRestartOutcome) {
        guard let registration = attachedContainerRunRegistration,
              registration.id == outcome.registrationID,
              registration.containerName == outcome.containerName,
              registration.generation.generation == outcome.generation,
              registration.generation.handleID == outcome.handleID,
              (outcome.activityEpoch.map {
                  containerTurnActivityPublisher?.isCurrentExhaustion($0) == true
              } ?? true),
              !sawRunFinished,
              !interruptRequested, !terminating
        else { return }
        interruptRequested = true
        handle?.sendSignal(SIGKILL)
        handle?.forceCloseStreams()
        emit(
            .error(AgentError(recoverable: true, message: outcome.message)),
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
