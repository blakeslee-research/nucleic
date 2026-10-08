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
    private let approvalServer: MCPApprovalServer
    public let approvals: ApprovalCoordinator
    private let conflictCoordinator: ConflictCoordinator?
    private let containerManager: ContainerManager?
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// Provider-neutral Nucleic MCP handlers, shared with every other backend. Grok's own approval
    /// hook covers only *its* built-in tools; this is what puts `nucleic_*` — the knowledge graph,
    /// ask-user, plan review, mesh, monitor, host/VM/container execution — on the table at all.
    private let nucleicToolRuntime: ClaudeCodeBackend

    private var handle: (any ProcessHandle)?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var agentWorkdir: String?
    private var hookConfig: GrokHookConfig?
    private var mcpConfig: GrokMCPConfig?
    private var activeServer: MCPApprovalServer?
    private var serverToken: String?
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
        approvalServerRegistry: ApprovalServerRegistry? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvalServer = approvalServer
        self.approvals = approvals
        self.conflictCoordinator = conflictCoordinator
        self.containerManager = containerManager
        self.approvalServerRegistry = approvalServerRegistry
        self.nucleicToolRuntime = ClaudeCodeBackend(
            processHost: processHost, approvals: approvals,
            containerManager: containerManager, macVMManager: macVMManager,
            conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry)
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
        // Host commands the run started through `nucleic_*` tools outlive the `grok` process,
        // so reap them here just as Claude and the ACP backends do.
        await nucleicToolRuntime.interruptPlatformToolProcesses()
        handle?.interruptThenKill()
    }

    /// Host commands run through the nested Nucleic tool runtime, so a hang alert (and its Kill)
    /// is resolved there.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        await nucleicToolRuntime.resolveProcessStall(stallID: stallID, kill: kill)
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        await handle?.terminate()
        await teardownTurn()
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
            let token = UUID().uuidString
            serverToken = token
            let isContainerized = containerManager != nil
                && run.container?.controlSocketHostPath != nil
            let server: MCPApprovalServer
            let hookURL: String
            let mcpURL: String
            var launchEnvironment = run.extraEnv

            if isContainerized, let containerManager, let container = run.container {
                if let approvalServerRegistry {
                    server = await approvalServerRegistry.server(for: container.name)
                } else {
                    server = approvalServer
                }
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
                hookURL = "http://127.0.0.1:\(ContainerSpec.controlBridgePort)"
                    + MCPApprovalServer.preToolUsePath
                // In-guest the endpoint is the control bridge, which relays over the session's
                // vsock control plane to the same server the hook posts to.
                mcpURL = "http://127.0.0.1:\(ContainerSpec.controlBridgePort)/mcp"
                launchEnvironment = container.env.merging(run.extraEnv) { _, new in new }
                launchEnvironment.merge(CommandInterceptor.hookEnv(
                    host: "127.0.0.1", port: ContainerSpec.controlBridgePort, token: token,
                    sessionID: run.sessionID,
                    commandTracing: ContainerServiceSettings.commandTracingEnabled
                )) { _, new in new }
            } else {
                server = approvalServer
                let port = try await server.start(host: "127.0.0.1")
                hookURL = "http://127.0.0.1:\(port)" + MCPApprovalServer.preToolUsePath
                mcpURL = "http://127.0.0.1:\(port)/mcp"
            }
            activeServer = server
            await server.registerPreToolUse(token: token) { [weak self] call in
                guard let self else { return .deny(reason: "Session ended") }
                return await self.handlePreToolUse(call)
            }
            // The provider-neutral tool surface, on both the container and host paths. Without
            // this a Grok turn is *told* about the knowledge graph by the environment briefing
            // while having no tool to write it back with.
            await nucleicToolRuntime.configurePlatformToolRuntime(for: run) {
                [weak self] kind, nativeType in
                Task { await self?.emit(kind, nativeType: nativeType) }
            }
            // Grok owns the bridged-server approval presentation, so the shared runtime registers
            // the bridge with *Grok's* handler rather than Claude's — one registration, one owner.
            // Cancelling from an MCP prompt has to interrupt this backend's `grok`, not the nested
            // runtime's (unused) Claude process.
            let bridgedRegistration = await nucleicToolRuntime.registerNucleicTools(
                on: server, token: token, run: run
            ) { [weak self] call in
                guard let self else { return .deny(reason: "Session ended") }
                return await self.handleBridgedToolApproval(call)
            }
            // A server that could not be wired up is not advertised: writing it into the TOML would
            // hand `grok` a URL that 404s on every call.
            let advertisedMCP = bridgedRegistration.advertised(in: run.mcp)
            bridgedMCPServerNames = Set(advertisedMCP?.bridged.map(\.name) ?? [])

            let hook = try GrokHookConfig.generate(
                inWorktree: run.worktree, serverURL: hookURL, token: token)
            hookConfig = hook
            launchEnvironment.merge(hook.environment) { _, new in new }
            // `grok` has no MCP command-line flag, so the server is advertised through the
            // project config file it reads at startup (see `GrokMCPConfig`).
            let generatedMCPConfig = try GrokMCPConfig.generate(
                inWorktree: run.worktree, serverURL: mcpURL, token: token,
                launchSpec: advertisedMCP)
            mcpConfig = generatedMCPConfig
            // Container-local servers' resolved secrets are named by the config and carried here.
            launchEnvironment.merge(generatedMCPConfig.harnessEnvironment) { _, new in new }

            let args = Self.commandArguments(
                prompt: prompt, model: run.model, effort: run.effort,
                permissionMode: configuration.permissionMode,
                resumeSessionID: resumeSessionID, fork: fork, extraArgs: run.extraArgs,
                nativeSubagentsDisabled: NativeSubagentPolicy.applies(to: run))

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
            let clearance: ShellWriteClearance
            if let conflictCoordinator {
                clearance = await conflictCoordinator.arbitrateShellWrites(
                    sessionID: sessionID ?? SessionID(rawValue: "unknown"), command: command,
                    workdir: call.cwd ?? agentWorkdir, toolUseID: call.toolUseID)
            } else if let reason = WorktreeMutationGuard.denialReason(command: command) {
                clearance = .deny(reason)
            } else {
                clearance = .clear
            }
            if case .deny(let reason) = clearance { return .deny(reason: reason) }
        }

        let paths = RiskClassifier.editedPaths(toolName: toolName, input: input)
        if let conflictCoordinator, !paths.isEmpty {
            let result = await conflictCoordinator.arbitrate(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"), task: "",
                files: paths, toolUseID: call.toolUseID)
            switch result.resolution {
            // A refusal with its own notice (an Orchestra worker outside its file scope,
            // LOCKING §11.3; an update-on-grant merge conflict, §4.5) states the real reason;
            // prefer it over the contention wording.
            case .deferred:
                if let notice = result.denialNotice { return .deny(reason: notice) }
                return .deny(reason:
                    "This edit was not applied: it overlaps work another active Nucleic agent has "
                        + "in progress, and the user filed it on Nucleic's to-do list to be handled "
                        + "later. Leave these files as they are and carry on with the rest of your "
                        + "task, then tell the user this edit was deferred.")
            case .cancelled:
                if let notice = result.denialNotice { return .deny(reason: notice) }
                return .deny(reason:
                    "This edit was not applied: it overlaps work another active Nucleic agent has "
                        + "in progress, and the user declined it. Leave these files as they are and "
                        + "carry on with the rest of your task, then tell the user this edit was "
                        + "declined.")
            case .proceed, .noConflict:
                if let notice = result.refreshNotice { return .deny(reason: notice) }
            }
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
        if let token = serverToken {
            // `unregister` already cascades into the bridged registrations for this token; the
            // separate pre-call was a second owner for the same teardown.
            await activeServer?.unregister(token: token)
        }
        serverToken = nil
        activeServer = nil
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
