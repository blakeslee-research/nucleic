import Foundation

/// `AgentBackend` over `codex exec --json` — the **unattended** Codex path (ADAPTERS §3), for
/// `ApprovalPolicy.fixed` runs. `codex` has no *native* approval channel here, so its own
/// command/file execution is fail-closed: `interactiveApprovals = false`. Host runs use
/// `--ask-for-approval never` inside the requested sandbox; Control-container runs use Codex's
/// explicit externally-sandboxed mode because Nucleic's container is already the isolation boundary.
/// Its JSONL surface is a distinct snake_case schema decoded by `CodexExecDecoder`.
///
/// A containerized run still exposes Nucleic's own MCP platform tools (`host_exec`, the VM tools,
/// `linux_container`, …) at parity with the app-server backend — those are gated
/// through Nucleic's `ApprovalCoordinator` (Nucleic is the interactive channel) and resolved via
/// `respond`, independent of Codex's absent native seam. Nested containers are unsupported, so
/// `linux_container` is how a run gets a fresh sandbox.
///
/// Like the other backends each turn is a single-shot process: `start` runs `codex exec`;
/// `resume` runs `codex exec resume <sessionId>`. Validated against codex-cli 0.141.0.
public actor CodexExecBackend: AgentBackend {
    public static let id = BackendID.codexExec

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: false,
        allowAlwaysScopes: [],
        canModifyToolInput: false,
        partialMessageStreaming: false,
        emitsThinking: true,
        emitsFileChangeEvents: true,
        nativeResume: true,
        sandboxModes: [.readOnly, .workspaceWrite, .fullAccess],
        followUpWhileRunning: false)

    public struct Configuration: Sendable {
        public var executable: String
        public var now: @Sendable () -> Date
        public init(
            executable: String = "codex",
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.executable = executable
            self.now = now
        }
    }

    private let configuration: Configuration
    private let processHost: ProcessHost
    /// Codex's *native* command/file approvals don't exist here (`--ask-for-approval never`), but the
    /// Nucleic MCP platform tools below (`host_exec`, `linux_container`, the VM tools) are gated
    /// through this coordinator — Nucleic is the interactive channel — and resolved via `respond`.
    public let approvals: ApprovalCoordinator
    /// Optional sandbox orchestrator: execs `codex exec` inside a vsock control container when a run
    /// carries one (isolation for unattended/autoship runs). `nil` → always host.
    private let containerManager: ContainerManager?
    /// Provider-neutral Nucleic platform-tool runtime (shared with Claude): serves the MCP platform
    /// tools (`host_exec`, the VM tools, `linux_container`) plus Nucleic-owned tools for a
    /// containerized run, at parity with the app-server backend. Nested containers aren't supported,
    /// so `linux_container` is how a run gets a *fresh* sandbox.
    private let platformToolRuntime: ClaudeCodeBackend
    private var activeContainerName: String?
    #if os(macOS)
    /// Generation-scoped D4 attachment. The manager snapshots this callback before emergency stop.
    private var attachedContainerRunRegistration: ContainerAttachedRunRegistration?
    /// D2 activity record + expected-activity lease for that exact attachment.
    private var containerTurnActivityPublisher: ContainerTurnActivityPublisher?
    #endif
    /// Conflict coordinator + approval-server registry. `codex exec` runs
    /// `--ask-for-approval never`, so no approval ever reaches Nucleic — its **acquire** seam is the
    /// container's `PreToolUse` hook instead (``CodexToolGate``, docs/LOCKING.md §4.6), which gates
    /// every `apply_patch`/`Bash` call before it runs. The interceptor shims cover the
    /// **observe/release** side (merges → release + autoship + the activity feed).
    private let conflictCoordinator: ConflictCoordinator?
    /// The composed runtime host this backend was constructed with (platform plan A2); `nil` in
    /// tests. The git/gh observations reach the lock system through its edit-gate port.
    private let host: (any HydrangeaRuntimeHost)?
    private var editGate: (any HydrangeaEditGatePort)? {
        resolveBackendEditGate(host: host, coordinator: conflictCoordinator)
    }
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// Dedicated loopback server used only when a host Codex run has bridged user MCP servers.
    private let hostApprovalServer: MCPApprovalServer
    private var interceptorServer: MCPApprovalServer?
    private var interceptorToken: String?
    private var ownsInterceptorServer = false
    /// The directory the agent's shell + patches run in (the container workdir when sandboxed, else
    /// the host worktree) — the root the edit gate resolves a patch's relative paths against.
    private var agentShellWorkdir: String?

    private var handle: (any ProcessHandle)?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var provisionalSeq: UInt64 = 0
    private var interruptRequested = false
    private var terminating = false
    private var sawRunFinished = false
    public private(set) var backendSessionID: String?

    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        host: (any HydrangeaRuntimeHost)? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvals = approvals
        self.containerManager = containerManager
        self.platformToolRuntime = ClaudeCodeBackend(
            processHost: processHost, approvals: approvals,
            containerManager: containerManager, macVMManager: macVMManager,
            conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry,
            host: host)
        self.conflictCoordinator = conflictCoordinator
        self.host = host
        self.hostApprovalServer = approvalServer
        self.approvalServerRegistry = approvalServerRegistry
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        return makeStream(run: Self.runSpec(resuming: resume), resumeSessionID: resume.backendSessionID)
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
            orchestraAskSupervisorHandler: resume.orchestraAskSupervisorHandler,
            meshMessaging: resume.meshMessaging,
            mcp: resume.mcp,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    public func send(_ input: AgentInput) async throws {
        throw BackendError.unsupported("codex exec is single-shot; follow-ups resume a new run")
    }

    public func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {
        // Codex's *native* command/file approvals don't exist here (`--ask-for-approval never`), but
        // Nucleic's own MCP platform tools (`host_exec`, `linux_container`, the VM tools) are gated
        // through the shared ApprovalCoordinator — Nucleic is the interactive channel — so resolve
        // against it, exactly as the app-server backend does.
        let outcome = await approvals.resolve(approvalID, decision, by: responder)
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
    }

    public func interrupt() async {
        interruptRequested = true
        // `codex exec` is single-shot; SIGINT ends it, escalating to a group SIGKILL if it ignores
        // the interrupt so Stop always takes effect.
        handle?.interruptThenKill()
        // Platform tools are served by a provider-neutral helper. Reap any host command it launched
        // too, so Stop has the same whole-turn semantics as it does for Claude.
        await platformToolRuntime.interruptPlatformToolProcesses()
    }

    /// Gate for a tool call arriving over a bridged user MCP server. The prompt itself is the shared
    /// one the Claude-side runtime owns; only the cancel action is ours, because "cancel the run"
    /// has to reach *this* backend's `codex exec` process rather than the nested runtime's.
    private func gateBridgedTool(_ call: MCPBridgedToolCall) async -> MCPBridgedToolDecision {
        await platformToolRuntime.handleBridgedToolApproval(call) { [weak self] in
            await self?.cancelForBridgedTool()
        }
    }

    private func cancelForBridgedTool() async {
        interruptRequested = true
        handle?.interruptThenKill()
    }

    /// Host commands run through the nested Nucleic tool runtime, so a hang alert (and its Kill) is
    /// resolved there.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        await platformToolRuntime.resolveProcessStall(stallID: stallID, kill: kill)
    }

    public func shutdown() async {
        terminating = true
        if let handle {
            handle.closeStdin()
            await handle.terminate()
        }
        await teardownRunState()
        self.handle = nil
    }

    // MARK: - Run loop

    private nonisolated func makeStream(run: RunSpec, resumeSessionID: String?)
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runLoop(run: run, resumeSessionID: resumeSessionID, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runLoop(
        run: RunSpec,
        resumeSessionID: String?,
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    ) async {
        self.continuation = continuation
        self.sessionID = run.sessionID
        self.agentShellWorkdir = run.container?.workdir ?? run.worktree
        self.sawRunFinished = false
        self.interruptRequested = false

        let stderrTail = CodexExecStderrTail()
        do {
            // A Nucleic Control container already *is* the isolation boundary, and Codex's own
            // OS-level sandbox (bwrap/landlock) can't nest inside the container's capability set —
            // it fails before the command runs ("bwrap: Unexpected capabilities…"). Use Codex's
            // dedicated externally-sandboxed launch mode, rather than merely selecting
            // danger-full-access, so a resume cannot resurrect an inner sandbox from saved state.
            let runsInControlContainer = containerManager != nil && run.container?.controlSocketHostPath != nil
            let isolationArgs = CodexRuntimeEnvironment.execIsolationArgs(
                containerized: runsInControlContainer, requested: run.sandbox)
            // Nucleic's environment guidance (build tooling, the `linux_container`/VM tool ladder,
            // nvrsion) plus the Codex-specific outer-sandbox contract rides in as a leading section
            // of the prompt: `codex exec` has no developer-instructions channel.
            let guidance = CodexRuntimeEnvironment.developerInstructions(
                for: run, containerized: runsInControlContainer)
            let prompt = Self.execPrompt(run.prompt.plainText ?? "", guidance: guidance)
            // Global `codex` args (before the `exec` subcommand): disable external MCP servers unless
            // this model may use them. The per-container Nucleic MCP wiring (`mcpArgs`) is added in the
            // container branch below so `codex exec` reaches Nucleic's platform tools.
            let externalMCPArgs = ExternalAgentIntegrationSettings.allows(.mcp, model: run.model)
                ? [] : ["-c", "mcp_servers={}"]
            let contextWindowArgs = AgentContextWindowSettings.codexLaunchArguments(for: run.model)
            let nativeSubagentArgs = NativeSubagentPolicy.codexLaunchArguments(for: run)
            // The `exec` subcommand and its flags (everything after any global `-c` overrides).
            var execArgs: [String] = ["exec"]
            if let resumeSessionID { execArgs += ["resume", resumeSessionID] }
            execArgs += [
                "--json",
                "--skip-git-repo-check",
            ]
            if let model = run.model { execArgs += ["-m", model] }
            if !prompt.isEmpty { execArgs.append(prompt) }

            // Spawn `codex exec` — inside the shared control container (stdio over vsock) when this
            // run carries a vsock control socket, else on the host. Gated, so default is unchanged.
            // Host-run (unsandboxed) agent: pin its git (every remote) to the Managed Git key for the
            // run's lifetime (shredded when this `do` block exits — after the agent process ends). A
            // containerized run gets the key via `provision` (cspec.env). No-op when unset.
            let isHostRun = !(containerManager != nil && run.container?.controlSocketHostPath != nil)
            var hostManagedGitEnv: [String: String] = [:]
            let hostManagedGitCleanup: @Sendable () -> Void
            if isHostRun {
                let (e, c) = GitHubCredentialProvisioner.provisionHost()
                hostManagedGitEnv = e
                hostManagedGitEnv.removeValue(forKey: "GH_CONFIG_DIR")
                hostManagedGitCleanup = c
            } else {
                hostManagedGitCleanup = {}
            }
            defer { hostManagedGitCleanup() }

            let handle: any ProcessHandle
            if let containerManager, let cspec = run.container, cspec.controlSocketHostPath != nil {
                // The shared control server is resolved BEFORE the container comes up:
                // ContainerControlPlane binds it first on Windows (gateway TCP baked into the
                // create env) and after create on macOS (the relayed socket) — see §5.
                var controlServer: MCPApprovalServer?
                if let registry = approvalServerRegistry {
                    controlServer = await registry.server(for: cspec.name)
                }
                let ready = try await ContainerControlPlane.bringUp(
                    spec: cspec, manager: containerManager, server: controlServer)
                let name = ready.containerName
                activeContainerName = name
                #if os(macOS)
                let registration = await containerManager.registerContainerAttachedRun(
                    sessionID: run.sessionID, containerName: name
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
                var env = cspec.env.merging(run.extraEnv) { _, new in new }
                // Extra global `codex` args that point it at Nucleic's per-container MCP endpoint (set
                // once the control server is up), so `codex exec` reaches Nucleic's platform tools.
                var mcpArgs: [String] = []
                if let server = controlServer {
                    let token = UUID().uuidString
                    interceptorServer = server
                    interceptorToken = token
                    // Git/gh/command interceptor (observe/release only — no acquire seam): the
                    // in-container shims POST observed ops to the shared per-container server →
                    // conflict coordinator. Gated as before on the interceptor + coordinator.
                    if cspec.installGitInterceptor, conflictCoordinator != nil {
                        await server.registerGitReport(token: token) { [weak self] call in
                            Task { await self?.handleGitReport(call) }
                        }
                        // The *blocking* half of the same shim: before it writes a commit under the
                        // user's name or pushes one out, it asks here (``GitPublishGate``).
                        await server.registerGitGate(token: token) { [weak self] call in
                            guard let self else {
                                return .deny(
                                    reason: "This Nucleic session has ended; nothing was committed.")
                            }
                            return await self.gateGitPublish(call)
                        }
                        await server.registerGhReport(token: token) { [weak self] call in
                            Task { await self?.handleGhReport(call) }
                        }
                        // The *blocking* half of the same shim: before it publishes anything the
                        // user's colleagues can read, it asks here and waits (``GitHubPublishGate``).
                        await server.registerGhGate(token: token) { [weak self] call in
                            guard let self else {
                                return .deny(
                                    reason: "This Nucleic session has ended; nothing was posted.")
                            }
                            return await self.gateGhPublish(call)
                        }
                        await server.registerCommandReport(token: token) { [weak self] call in
                            Task { await self?.handleCommandReport(call) }
                        }
                        await server.registerShellReport(token: token) { [weak self] calls in
                            Task { await self?.handleShellReport(calls) }
                        }
                        env.merge(
                            CommandInterceptor.hookEnv(
                                host: "127.0.0.1", port: ContainerSpec.controlBridgePort,
                                token: token, sessionID: run.sessionID,
                                commandTracing: ContainerServiceSettings.commandTracingEnabled)
                        ) { _, new in new }
                    }
                    // The edit gate (docs/LOCKING.md §4.6). This is what gives `codex exec` an
                    // *acquire* seam at all: it runs `--ask-for-approval never`, so no approval ever
                    // reaches Nucleic, and its internal `apply_patch` used to land edits with no lock
                    // held. The container's root-owned managed config points every codex in the box
                    // at this route. Registered whenever there's a control server (not only when a
                    // coordinator is attached): the hook fails closed on a token it can't
                    // authenticate, so an unregistered token would deny the run's tool calls.
                    await server.registerPreToolUse(token: token) { [weak self] call in
                        guard let self else {
                            return .deny(reason: "This Nucleic session has ended; stop editing.")
                        }
                        return await self.gatePreToolUse(call)
                    }
                    // Nucleic platform + owned MCP tools (`host_exec`, the VM tools, `linux_container`,
                    // …) at full parity with the app-server backend. Nested containers
                    // are unsupported, so `linux_container` is how this run gets a *fresh* sandbox. The
                    // tools are gated by Nucleic's approval system, which resolves through `respond`
                    // even though codex exec has no native approval channel.
                    await platformToolRuntime.configurePlatformToolRuntime(for: run) {
                        [weak self] kind, nativeType in
                        Task { await self?.emit(kind, nativeType: nativeType) }
                    }
                    let registration = await platformToolRuntime.registerNucleicTools(
                        on: server, token: token, run: run
                    ) { [weak self] call in
                        guard let self else { return .deny(reason: "Session ended") }
                        return await self.gateBridgedTool(call)
                    }
                    // Point Codex at our MCP server (streamable HTTP over the in-guest control
                    // bridge, bearer token via env var so it stays off disk) with the server's tools
                    // pre-approved, and strip Codex's own review layer: Nucleic owns these gates, and
                    // `codex exec` has no channel that could answer Codex's — see CodexGateOwnership.
                    env[CodexGateOwnership.tokenEnvVar] = token
                    mcpArgs =
                        CodexGateOwnership.launchArgs
                        + CodexGateOwnership.nucleicMCPArgs(port: ContainerSpec.controlBridgePort)
                    // Inside the binding on purpose: a bridged entry is a URL on *this* server
                    // authenticated by *this* token, so without the server there is nothing for it to
                    // point at and no token to name.
                    if let mcp = registration.advertised(in: run.mcp) {
                        let servers = CodexGateOwnership.mcpServerArgs(
                            spec: mcp,
                            port: ContainerSpec.controlBridgePort,
                            tokenEnvVar: CodexGateOwnership.tokenEnvVar,
                            exec: true)
                        mcpArgs += servers.args
                        env.merge(servers.harnessEnv) { _, new in new }
                    }
                } else if let mcp = run.mcp, !mcp.containerLocal.isEmpty {
                    // No control server: no proxy endpoint and no bearer token, so only the stdio
                    // servers Codex launches itself can be advertised.
                    let servers = CodexGateOwnership.mcpServerArgs(
                        spec: MCPLaunchSpec(containerLocal: mcp.containerLocal),
                        port: ContainerSpec.controlBridgePort,
                        tokenEnvVar: CodexGateOwnership.tokenEnvVar,
                        exec: true)
                    mcpArgs += servers.args
                    env.merge(servers.harnessEnv) { _, new in new }
                }
                handle = try await containerManager.exec(
                    name: name, workdir: cspec.workdir, env: env,
                    // Isolation and cwd are global options so this shape is valid for both
                    // `codex exec` and `codex exec resume` (resume does not accept --sandbox/-C).
                    argv: [configuration.executable] + externalMCPArgs + contextWindowArgs
                        + mcpArgs + isolationArgs
                        + nativeSubagentArgs
                        + ["-C", run.worktree] + execArgs,
                    uid: cspec.runAsUID, gid: cspec.runAsGID)
                handle.closeStdin()  // single-shot; no stdin (matches the host .closed mode)
            } else {
                var env = run.extraEnv.merging(hostManagedGitEnv) { _, new in new }
                var mcpArgs: [String] = []
                if let mcp = run.mcp, !mcp.bridged.isEmpty {
                    let token = UUID().uuidString
                    let port = try await hostApprovalServer.start(host: "127.0.0.1")
                    interceptorServer = hostApprovalServer
                    interceptorToken = token
                    ownsInterceptorServer = true
                    await platformToolRuntime.configurePlatformToolRuntime(for: run) {
                        [weak self] kind, nativeType in
                        Task { await self?.emit(kind, nativeType: nativeType) }
                    }
                    let registration = await platformToolRuntime.registerNucleicTools(
                        on: hostApprovalServer, token: token, run: run
                    ) { [weak self] call in
                        guard let self else { return .deny(reason: "Session ended") }
                        return await self.gateBridgedTool(call)
                    }
                    env[CodexGateOwnership.tokenEnvVar] = token
                    let advertisedBridged = registration.advertised(in: mcp)?.bridged ?? []
                    let servers = CodexGateOwnership.mcpServerArgs(
                        spec: MCPLaunchSpec(bridged: advertisedBridged),
                        port: port,
                        tokenEnvVar: CodexGateOwnership.tokenEnvVar,
                        exec: true)
                    mcpArgs = CodexGateOwnership.launchArgs + servers.args
                    env.merge(servers.harnessEnv) { _, new in new }
                }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: externalMCPArgs + contextWindowArgs + mcpArgs + isolationArgs
                        + nativeSubagentArgs + ["-C", run.worktree] + execArgs,
                    cwd: run.worktree,
                    env: env, stdinMode: .closed)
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

            let decoder = CodexExecDecoder()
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
                    if case .sessionStarted(let started) = decoded.kind {
                        backendSessionID = started.backendSessionID
                    }
                    emit(decoded.kind, nativeType: decoded.nativeType)
                }
            }

            let exitCode = await handle.wait()
            stderrTask.cancel()
            if !sawRunFinished {
                if exitCode != 0 && !interruptRequested && !terminating {
                    emit(
                        .error(
                            AgentError(
                                recoverable: false,
                                message: BackendDiagnostics.abnormalExitMessage(
                                    tool: "codex exec", exitCode: exitCode,
                                    stderrTail: stderrTail.joined(),
                                    containerized: false))),
                        nativeType: nil)
                }
                let outcome: RunFinished.Outcome =
                    interruptRequested ? .interrupted : (terminating || exitCode == 0) ? .completed : .errored
                sawRunFinished = true
                emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
            }
            await teardownRunState()
            self.handle = nil
            continuation.finish()
        } catch {
            if interruptRequested || terminating {
                if !sawRunFinished {
                    emit(
                        .runFinished(
                            RunFinished(outcome: interruptRequested ? .interrupted : .completed)),
                        nativeType: nil)
                }
                await teardownRunState()
                self.handle = nil
                continuation.finish()
            } else {
                await teardownRunState()
                self.handle = nil
                continuation.finish(throwing: error)
            }
        }
    }

    /// Compose the positional prompt for `codex exec`: Nucleic's environment guidance (when present)
    /// as a leading section, then the user's turn. Codex exec has no developer-instructions channel,
    /// so the guidance rides in the prompt. Guidance-only (empty user text) stays empty so a bare
    /// re-attach never starts a spurious turn.
    static func execPrompt(_ userText: String, guidance: String?) -> String {
        guard !userText.isEmpty, let guidance,
            !guidance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return userText }
        return guidance + "\n\n" + userText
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
        if case .runFinished = kind { sawRunFinished = true }
        provisionalSeq += 1
        continuation?.yield(
            AgentEvent(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                seq: provisionalSeq, at: configuration.now(),
                backend: .codexExec, nativeType: nativeType, kind: kind))
    }

    /// Release the run's interceptor token + container hold at run end. Idempotent.
    private func teardownRunState() async {
        #if os(macOS)
        (handle as? ContainerizedProcessHandle)?.setRawActivityObserver(nil)
        containerTurnActivityPublisher?.stop()
        containerTurnActivityPublisher = nil
        if let registration = attachedContainerRunRegistration {
            await containerManager?.unregisterContainerAttachedRun(registration)
            attachedContainerRunRegistration = nil
        }
        #endif
        if let token = interceptorToken {
            await interceptorServer?.unregister(token: token)
            interceptorToken = nil
        }
        if ownsInterceptorServer { await interceptorServer?.stop() }
        ownsInterceptorServer = false
        interceptorServer = nil
        if let name = activeContainerName {
            await containerManager?.finished(name: name)
            activeContainerName = nil
        }
    }

    #if os(macOS)
    /// Settle an emergency container replacement on the ordinary Codex Exec event surface.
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
        sawRunFinished = true
        emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
    }
    #endif

    // MARK: - Edit gate (codex PreToolUse hook — LOCKING §4.6)

    /// Arbitrate one codex tool call before it runs — the same contract the app-server backend
    /// enforces, so an autoship `codex exec` turn takes the same file locks an interactive one does.
    func gatePreToolUse(_ call: MCPApprovalServer.PreToolUseCall) async
        -> MCPApprovalServer.PreToolUseDecision
    {
        await CodexToolGate.arbitrate(
            call, sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            worktreeRoot: agentShellWorkdir, coordinator: conflictCoordinator)
    }

    // MARK: - Interceptor reporting (Nucleic Control containers; observe/release)

    private func handleGitReport(_ call: MCPApprovalServer.GitReportCall) async {
        guard let sessionID, let editGate else { return }
        await editGate.observe(.gitOp(argv: call.argv, exitCode: call.exitCode), session: sessionID)
    }

    private func handleGhReport(_ call: MCPApprovalServer.GhReportCall) async {
        guard let sessionID, let editGate else { return }
        await editGate.observe(.ghOp(argv: call.argv, exitCode: call.exitCode), session: sessionID)
    }

    /// Decide whether the in-container `gh` shim may publish this command — the *blocking* seam
    /// (`POST /gh-gate`) that stands in front of anything the user's colleagues would read. Reads
    /// and non-publishing ops resolve `.allow` without prompting; a real publish surfaces an
    /// approval card and suspends here until the user answers. See ``GitHubPublishGate``.
    func gateGhPublish(_ call: MCPApprovalServer.GhGateCall) async
        -> MCPApprovalServer.GhGateDecision
    {
        await GitHubPublishGate.decide(
            call,
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            approvals: approvals,
            now: { self.configuration.now() },
            emit: { self.emit($0, nativeType: nil) })
    }

    /// Decide whether the in-container `git` shim may commit or push (`POST /git-gate`) — the
    /// sibling of ``gateGhPublish(_:)``. See ``GitPublishGate``.
    func gateGitPublish(_ call: MCPApprovalServer.GitGateCall) async
        -> MCPApprovalServer.GitGateDecision
    {
        await GitPublishGate.decide(
            call,
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            approvals: approvals,
            now: { self.configuration.now() },
            emit: { self.emit($0, nativeType: nil) })
    }

    private func handleCommandReport(_ call: MCPApprovalServer.CommandReportCall) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeCommand(sessionID: sessionID, call: call)
    }

    private func handleShellReport(_ calls: [MCPApprovalServer.ShellReportCall]) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeShellEvents(sessionID: sessionID, calls: calls)
    }
}

private final class CodexExecStderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if lines.count > 50 { lines.removeFirst(lines.count - 50) }
    }
    func joined() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.suffix(10).joined(separator: "\n")
    }
}
