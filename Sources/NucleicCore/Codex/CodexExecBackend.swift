import Foundation
import HydrangeaPluginCodex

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
    /// Kept for the private tool endpoint a backend with no composed host builds (tests).
    private let macVMManager: MacVMManager?
    /// The host tool endpoint this backend leases its runs' tools from (platform plan A2, P6): the
    /// composed host's, or a private one over the services it was built with. It serves the MCP
    /// platform tools (`host_exec`, the VM tools, `linux_container`) plus the product tools for a
    /// containerized run, at parity with the app-server backend. Nested containers aren't supported,
    /// so `linux_container` is how a run gets a *fresh* sandbox. Resolved on first use.
    private var leasedEndpoint: (any HydrangeaToolEndpointPort)?
    /// The lease the live run holds; released by `teardownRunState()`.
    private var activeLease: ToolEndpointLease?
    private var activeContainerName: String?
    /// The workspace port this run's container launched through (A2 P6) and the workspace it holds;
    /// `teardownRunState()` releases it, which arms the container's idle timer.
    private var runWorkspaces: (any HydrangeaWorkspaceExecPort)?
    private var runWorkspace: PreparedWorkspace?
    #if os(macOS)
    /// The run's generation-scoped attachment; the host settles an emergency stop through it.
    private var runAttachment: WorkspaceRunAttachment?
    /// The attachment's turn-activity feed (D2's 90-second expected-activity lease, host-owned).
    private var containerTurnActivityPublisher: BackendRunActivity?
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
        host: (any HydrangeaRuntimeHost)? = nil,
        hostFactory: (any BackendHostFactory)? = nil
    ) {
        self.configuration = configuration
        self.processHost = hostFactory.map { ProcessHost(core: $0.makeProcessHost()) } ?? processHost
        self.approvals = approvals
        self.containerManager = containerManager
        self.macVMManager = macVMManager
        self.conflictCoordinator = conflictCoordinator
        self.host = host ?? hostFactory
        _ = approvalServer  // the lease brings its own server; the parameter keeps callers compiling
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
        // The leased tools are the host's. Reap the host commands the session's tools launched too, so
        // Stop has the same whole-turn semantics as it does for Claude.
        if let endpoint = leasedEndpoint, let sessionID {
            await endpoint.noteStopRequested(session: sessionID)
            await endpoint.interruptProcesses(session: sessionID)
        }
    }

    /// "Cancel the run" on a bridged tool's approval card: it has to reach *this* backend's
    /// `codex exec` process. The card itself is the shared one every backend presents, raised by the
    /// leased tools.
    private func cancelForBridgedTool() async {
        interruptRequested = true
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

    /// Lease this run's tools from the host and remember the lease. The backend contributes its native
    /// gates only: the edit-gate hook for a containerized run (`preToolUse`), the transcript hand-off
    /// and the run-cancel action.
    private func leaseTools(
        _ run: RunSpec, placement: WorkspacePlacement, on endpoint: any HydrangeaToolEndpointPort,
        gatesEdits: Bool
    ) async throws -> ToolEndpointLease {
        var callbacks = ToolEndpointCallbacks(
            emit: { [weak self] kind, nativeType in
                Task { await self?.emit(kind, nativeType: nativeType) }
            },
            cancelRun: { [weak self] in await self?.cancelForBridgedTool() })
        if gatesEdits {
            callbacks.preToolUse = { [weak self] call in
                guard let self else {
                    return .deny(reason: "This Nucleic session has ended; stop editing.")
                }
                return await self.gatePreToolUse(call)
            }
        }
        let lease = try await endpoint.leaseForRun(
            run, backend: .codexExec, placement: placement, approvals: approvals,
            now: configuration.now, callbacks: callbacks)
        activeLease = lease
        return lease
    }

    public func shutdown() async {
        terminating = true
        if let handle {
            handle.closeStdin()
            await handle.terminate()
        }
        await teardownRunState()
        self.handle = nil
        // The leased tools are the host's, held per session: end the session's armed watches, scratch
        // containers and in-flight commands, which would otherwise outlive it.
        if let endpoint = leasedEndpoint, let sessionID { await endpoint.endSession(sessionID) }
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
            // The workspace port this run would launch through answers whether it can be
            // containerized (A2 P9 prep), so the decision does not read the container manager.
            let workspacePort = NucleicWorkspaceExec.resolved(
                host: host, processHost: processHost, containerManager: containerManager,
                endpoint: resolveToolEndpoint())
            let runsInControlContainer = workspacePort.servesContainers
                && run.container?.controlSocketHostPath != nil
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
            // The lease says which native roles to block; a run that takes no lease still blocks them
            // under the same fail-closed rule.
            var nativeSubagentArgs = NativeSubagentPolicy.codexLaunchArguments(
                blocking: NucleicToolEndpoint.nativeRolesToBlock(for: run, backend: .codexExec))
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
            let isHostRun = !runsInControlContainer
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
            if runsInControlContainer, let cspec = run.container {
                // The host's tool endpoint is leased BEFORE the container comes up: the lease picks
                // the server (the shared Control container's, or one of its own), and
                // ContainerControlPlane binds it first on Windows (gateway TCP baked into the create
                // env) and after create on macOS (the relayed socket) — see §5.
                let endpoint = resolveToolEndpoint()
                let lease = try await leaseTools(
                    run, placement: .container(cspec), on: endpoint, gatesEdits: true)
                nativeSubagentArgs = NativeSubagentPolicy.codexLaunchArguments(
                    blocking: lease.nativeRolesToBlock)
                // The workspace port brings the container up under a lease and binds its control
                // socket to the leased server in the platform's order (A2 P6).
                let workspaces = workspacePort
                runWorkspaces = workspaces
                let workspace = try await workspaces.prepare(
                    .container(cspec), session: run.sessionID, endpoint: lease)
                runWorkspace = workspace
                activeContainerName = workspace.containerName ?? cspec.name
                #if os(macOS)
                let attachment = await workspaces.attachRun(workspace) { [weak self] loss in
                    await self?.deliverWorkspaceRunLoss(loss)
                }
                runAttachment = attachment
                containerTurnActivityPublisher = attachment.map {
                    BackendRunActivity(workspaces: workspaces, attachment: $0)
                }
                #endif
                var env = cspec.env.merging(run.extraEnv) { _, new in new }
                // Git/gh/command interceptor (observe/release only — no acquire seam): the
                // in-container shims POST observed ops to the shared per-container server →
                // conflict coordinator. Gated as before on the interceptor + coordinator.
                if conflictCoordinator != nil {
                    env.merge(lease.hookEnv) { _, new in new }
                }
                // The edit gate (docs/LOCKING.md §4.6) rides in the lease's `preToolUse`. This is what
                // gives `codex exec` an *acquire* seam at all: it runs `--ask-for-approval never`, so no
                // approval ever reaches Nucleic, and its internal `apply_patch` used to land edits with
                // no lock held. The container's root-owned managed config points every codex in the box
                // at this route. Registered for every leased container run (not only when a
                // coordinator is attached): the hook fails closed on a token it can't authenticate, so
                // an unregistered token would deny the run's tool calls.
                //
                // The host's tools (`host_exec`, the VM tools, `linux_container`, …) are served by the
                // same lease at full parity with the app-server backend. Nested containers are
                // unsupported, so `linux_container` is how this run gets a *fresh* sandbox. The tools
                // are gated by Nucleic's approval system, which resolves through `respond` even though
                // codex exec has no native approval channel.
                //
                // Point Codex at the leased MCP server (streamable HTTP over the in-guest control
                // bridge, bearer token via env var so it stays off disk) with the server's tools
                // pre-approved, and strip Codex's own review layer: Nucleic owns these gates, and
                // `codex exec` has no channel that could answer Codex's — see CodexGateOwnership.
                env[lease.tokenEnvVar] = lease.token
                let rendered = MCPClientConfig.codexArgs(lease, hostServer: true, exec: true)
                let mcpArgs = CodexGateOwnership.launchArgs + rendered.args
                env.merge(rendered.harnessEnv) { _, new in new }
                // The interceptor env reaches `codex exec` only with a coordinator (above), so without
                // one the workspace's instrumentation env does not ride under the launch either.
                let launchWorkspace = conflictCoordinator != nil
                    ? workspace
                    : PreparedWorkspace(
                        placement: workspace.placement, workdir: workspace.workdir,
                        containerName: workspace.containerName,
                        hostShellSocketPath: workspace.hostShellSocketPath,
                        leaseID: workspace.leaseID)
                handle = try await workspaces.launch(
                    ProcessSpec(
                        executable: configuration.executable,
                        // Isolation and cwd are global options so this shape is valid for both
                        // `codex exec` and `codex exec resume` (resume does not accept
                        // --sandbox/-C).
                        args: externalMCPArgs + contextWindowArgs + mcpArgs + isolationArgs
                            + nativeSubagentArgs
                            + ["-C", run.worktree] + execArgs,
                        cwd: cspec.workdir, env: env, stdinMode: .pipe),
                    in: launchWorkspace, as: nil)
                handle.closeStdin()  // single-shot; no stdin (matches the host .closed mode)
            } else {
                var env = run.extraEnv.merging(hostManagedGitEnv) { _, new in new }
                var mcpArgs: [String] = []
                if let mcp = run.mcp, !mcp.bridged.isEmpty {
                    let lease = try await leaseTools(
                        run, placement: .host, on: resolveToolEndpoint(), gatesEdits: false)
                    nativeSubagentArgs = NativeSubagentPolicy.codexLaunchArguments(
                        blocking: lease.nativeRolesToBlock)
                    // Only the host's proxied servers: a host run reaches the host's own tools natively.
                    env[lease.tokenEnvVar] = lease.token
                    let rendered = MCPClientConfig.codexArgs(
                        lease, hostServer: false, workspaceServers: false, exec: true)
                    mcpArgs = CodexGateOwnership.launchArgs + rendered.args
                    env.merge(rendered.harnessEnv) { _, new in new }
                }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: externalMCPArgs + contextWindowArgs + mcpArgs + isolationArgs
                        + nativeSubagentArgs + ["-C", run.worktree] + execArgs,
                    cwd: run.worktree,
                    env: env, stdinMode: .closed)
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
            // Release only this run's lease: its token is unregistered, and a server the lease
            // created is stopped, while a shared per-container server keeps serving the other
            // sessions in the box.
            await endpoint.release(lease)
            activeLease = nil
        }
        if let workspaces = runWorkspaces, let workspace = runWorkspace {
            await workspaces.release(workspace, attachment: attachment)
        }
        runWorkspace = nil
        runWorkspaces = nil
        activeContainerName = nil
    }

    #if os(macOS)
    /// Settle an emergency container replacement on the ordinary Codex Exec event surface.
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
