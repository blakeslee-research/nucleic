import Foundation

/// Generic `AgentBackend` for ACP wrapper agents.
/// ACP (the Agent Client Protocol) is standards JSON-RPC 2.0 over the process's stdio, so this
/// backend is a near-twin of
/// [`CodexAppServerBackend`](../Codex/CodexAppServerBackend.swift): it speaks JSON-RPC via the
/// shared [`JSONRPCConnection`](../JSONRPCConnection.swift) (with the `"jsonrpc"` header on, as
/// ACP requires), normalizes `session/update` notifications into `AgentEvent`s
/// ([`GrokACPDecoder`](GrokACPDecoder.swift)), and answers interactive approvals — which the agent
/// sends as `session/request_permission` server→client *requests* — through the shared
/// `ApprovalCoordinator`, the same suspension seam Claude's MCP bridge and Codex's JSON-RPC use.
///
/// Grok itself does not use this generic path; `GrokBuildBackend` owns its `grok -p` invocation,
/// streaming JSON decoding, reasoning flag, resume arguments, and PreToolUse bridge.
///
/// **Turn model (v1).** Per-turn process, like the Codex backends: `start` spawns the agent and
/// opens a session; each follow-up `resume` spawns a fresh process and `session/load`s the same
/// session by id (falling back to a fresh session if the agent doesn't advertise `loadSession`).
/// `followUpWhileRunning = false`. Runs on the host by default; when a run carries a vsock control
/// container (Nucleic Control, control plane enabled) it execs inside it — stdio over vsock, with the
/// git/gh/command interceptor wired to the shared per-container server. (`sandboxModes = []` refers to
/// Codex-style in-process sandbox levels, which ACP doesn't expose — distinct from the container.)
public actor ACPBackend: AgentBackend {
    /// Nominal protocol id (never read externally — the live backend identity travels on each
    /// emitted `AgentEvent.backend`, taken from `configuration.agent.backend`).
    public static let id = BackendID.acp

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: true,                       // session/request_permission bridge
        allowAlwaysScopes: [.session, .toolName, .toolNameWithPattern],  // via our ApprovalCoordinator cache
        canModifyToolInput: false,                        // ACP permission can't rewrite tool input
        partialMessageStreaming: true,                    // agent_message_chunk / agent_thought_chunk
        emitsThinking: true,                              // agent_thought_chunk
        emitsFileChangeEvents: false,                     // synthesized from tool-call locations
        nativeResume: true,                               // session/load
        sandboxModes: [],                                 // host-only in v1
        followUpWhileRunning: false)                      // single-shot per turn; resume next turn

    public struct Configuration: Sendable {
        /// Which ACP wrapper this backend drives (invocation, auth, seeding).
        public var agent: ACPAgent
        /// Executable name (resolved via PATH) or absolute path. Defaults to `agent.executable`;
        /// tests override it to point at a fake stub (OBSERVABILITY B.4).
        public var executable: String
        public var clientName: String
        public var clientVersion: String
        public var now: @Sendable () -> Date

        public init(
            agent: ACPAgent = .opencode,
            executable: String? = nil,
            clientName: String = "Nucleic",
            clientVersion: String = "0.1",
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.agent = agent
            self.executable = executable ?? agent.executable
            self.clientName = clientName
            self.clientVersion = clientVersion
            self.now = now
        }
    }

    /// ACP protocol version negotiated with wrapper agents.
    static let protocolVersion = 1

    private let configuration: Configuration
    private let processHost: ProcessHost
    public let approvals: ApprovalCoordinator
    /// Optional conflict coordinator. When set, edit-class permission requests are arbitrated so
    /// ACP sessions join the lock system + Nucleic Control autoship, exactly like Claude.
    private let conflictCoordinator: ConflictCoordinator?
    /// The composed runtime host this backend was constructed with (platform plan A2); `nil` in
    /// tests. The raw-shell lock check and the git/gh observations reach the lock system through its
    /// edit-gate port.
    private let host: (any HydrangeaRuntimeHost)?
    private var editGate: (any HydrangeaEditGatePort)? {
        resolveBackendEditGate(host: host, coordinator: conflictCoordinator)
    }
    /// Optional sandbox orchestrator. When set and a run carries a vsock control container, the
    /// agent execs inside it (stdio over vsock) instead of on the host — the same per-family control
    /// container isolation Claude gets. `nil` → always host.
    private let containerManager: ContainerManager?
    /// Dedicated loopback server for host-run ACP agents. Containerized agents instead share the
    /// token-multiplexed server vended by `approvalServerRegistry`.
    private let hostApprovalServer: MCPApprovalServer
    /// Provider-neutral Nucleic MCP handlers shared across every agent backend.
    private let nucleicToolRuntime: ClaudeCodeBackend
    /// Name of the container the current run execs in (for the teardown `finished` callback).
    private var activeContainerName: String?
    #if os(macOS)
    /// Generation-scoped D4 attachment. The manager snapshots this callback before emergency stop.
    private var attachedContainerRunRegistration: ContainerAttachedRunRegistration?
    /// D2 activity record + expected-activity lease for that exact attachment.
    private var containerTurnActivityPublisher: ContainerTurnActivityPublisher?
    #endif
    /// Vends the shared, token-multiplexed Nucleic MCP server for a control container. Native ACP
    /// approvals still use session/request_permission; Nucleic-owned tools use this MCP server.
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// The interceptor server + token for the current containerized run (for teardown unregister).
    private var interceptorServer: MCPApprovalServer?
    private var interceptorToken: String?
    private var nucleicMCPURL: String?
    private var ownsInterceptorServer = false

    private var handle: (any ProcessHandle)?
    private var rpc: JSONRPCConnection?
    private var decoder = GrokACPDecoder()
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    /// The directory the agent's shell runs in (the session container's workdir when sandboxed,
    /// else the host worktree), used to resolve a raw-shell write's relative target into a lockable
    /// path before the command runs (docs/HYDRASHELL.md §5.2).
    private var agentShellWorkdir: String?
    private var provisionalSeq: UInt64 = 0
    private var interruptRequested = false
    private var terminating = false
    private var sawRunFinished = false
    private var autoApprove = false
    private var bridgedMCPServerNames: Set<String> = []
    /// The run's MCP spec minus any bridged server whose registration was skipped. A server that has
    /// no virtual path must not reach `session/new`, or every call on it 404s.
    private var advertisedMCPSpec: MCPLaunchSpec?
    /// The open ACP session's id (kept across turns so `resume` reattaches the same session).
    private var acpSessionID: String?
    /// Permission handlers run as detached tasks (the transport dispatches inbound requests off the
    /// read loop), so they can still be mid-flight when the `session/prompt` response settles the
    /// turn — ACP's terminal is decoupled from the permission round-trip. We count them and drain to
    /// zero before finishing, so every `approvalRequested` gets its `approvalResolved` into the
    /// stream ahead of `runFinished` (and its reply written before teardown closes the connection).
    private var inflightApprovals = 0
    private var approvalsDrained: CheckedContinuation<Void, Never>?
    public private(set) var backendSessionID: String?

    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        conflictCoordinator: ConflictCoordinator? = nil,
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        host: (any HydrangeaRuntimeHost)? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvals = approvals
        self.conflictCoordinator = conflictCoordinator
        self.host = host
        self.approvalServerRegistry = approvalServerRegistry
        self.containerManager = containerManager
        self.hostApprovalServer = approvalServer
        self.nucleicToolRuntime = ClaudeCodeBackend(
            processHost: processHost, approvals: approvals,
            containerManager: containerManager, macVMManager: macVMManager,
            conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry,
            host: host)
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        let run = Self.runSpec(resuming: resume)
        return makeStream(run: run, resumeSessionID: resume.backendSessionID)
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
            orchestraAskSupervisorHandler: resume.orchestraAskSupervisorHandler,
            meshMessaging: resume.meshMessaging,
            mcp: resume.mcp,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    public func send(_ input: AgentInput) async throws {
        // ACP turns are single-shot per process in v1; conversational follow-ups arrive via
        // resume() (which session/loads the same session), as for the Codex backends.
        throw BackendError.unsupported("\(configuration.agent.displayName) follow-ups resume a new ACP turn; send() is unused in v1")
    }

    public func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {
        let outcome = await approvals.resolve(approvalID, decision, by: responder)
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
    }

    public func interrupt() async {
        interruptRequested = true
        // Every ACP profile (OpenCode, OpenClaw, Hermes, Cursor, and custom agents) shares
        // this provider-neutral tool runtime. Reap host commands it launched just as Claude does.
        await nucleicToolRuntime.interruptPlatformToolProcesses()
        await cancelCurrentSession()
    }

    /// Host commands run through the nested Nucleic tool runtime, so a hang alert (and its Kill) is
    /// resolved there.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        await nucleicToolRuntime.resolveProcessStall(stallID: stallID, kill: kill)
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        await teardownTurn()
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
        self.autoApprove = run.autoApprove
        self.bridgedMCPServerNames = Set(run.mcp?.bridged.map(\.name) ?? [])
        self.advertisedMCPSpec = run.mcp
        self.decoder = GrokACPDecoder()

        // A re-attach-only resume (no prompt) needs no process: the session id we'd reattach is
        // already known and the UI history comes from our transcript. Settle and return.
        if run.prompt.parts.isEmpty {
            if let resumeSessionID { acpSessionID = resumeSessionID; backendSessionID = resumeSessionID }
            finishRun(outcome: .completed)
            continuation.finish()
            return
        }

        let stderrTail = ACPStderrTail()
        do {
            // 1. Spawn the configured ACP command — inside the shared control container (stdio
            // over vsock)
            // when this run carries a vsock control socket, else on the host. The container path is
            // gated on that signal (vsock control plane on + a shared control container), so default
            // behavior is unchanged. (Requires the configured agent + its auth in the image.)
            // Host-run (unsandboxed) agent: pin its git (every remote) to the Managed Git key for the
            // run's lifetime (shredded when this `do` block exits — after the agent process ends). A
            // containerized run gets the key via `provision` (cspec.env). No-op when unset.
            let isHostRun = !(configuration.agent.supportsContainerizedRuns
                && containerManager != nil && run.container?.controlSocketHostPath != nil)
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
            if configuration.agent.supportsContainerizedRuns, let containerManager,
                let cspec = run.container, cspec.controlSocketHostPath != nil
            {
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
                // Git/gh/command interceptor: Grok's in-container shims POST observed ops to the
                // shared per-container approval server (over the relayed socket, via the in-guest
                // bridge), which forwards them to the conflict coordinator (locks + autoship) — the
                // same observation Claude gets. File/command approvals stay native ACP, while
                // Nucleic-owned capability and human-decision tools use the MCP route below.
                if let server = controlServer {
                    let token = UUID().uuidString
                    interceptorServer = server
                    interceptorToken = token
                    nucleicMCPURL = "http://127.0.0.1:\(ContainerSpec.controlBridgePort)/mcp"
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
                    // The *blocking* half of the same shim: before it publishes anything the user's
                    // colleagues can read, it asks here and waits (``GitHubPublishGate``).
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
                    await nucleicToolRuntime.configurePlatformToolRuntime(for: run) {
                        [weak self] kind, nativeType in
                        Task { await self?.emit(kind, nativeType: nativeType) }
                    }
                    let registration = await nucleicToolRuntime.registerNucleicTools(
                        on: server, token: token, run: run
                    ) { [weak self] call in
                        guard let self else { return .deny(reason: "Session ended") }
                        return await self.gateBridgedTool(call)
                    }
                    advertisedMCPSpec = registration.advertised(in: run.mcp)
                    bridgedMCPServerNames = Set(advertisedMCPSpec?.bridged.map(\.name) ?? [])
                    env.merge(
                        CommandInterceptor.hookEnv(
                            host: "127.0.0.1", port: ContainerSpec.controlBridgePort,
                            token: token, sessionID: run.sessionID,
                            commandTracing: ContainerServiceSettings.commandTracingEnabled)
                    ) { _, new in new }
                }
                // Container-local servers are spawned by the ACP agent, which inherits this
                // environment; the descriptors name the holders, never the secret values.
                env.merge(Self.mcpHarnessEnvironment(for: advertisedMCPSpec)) { _, new in new }
                handle = try await containerManager.exec(
                    name: name, workdir: cspec.workdir, env: env,
                    argv: [configuration.executable] + configuration.agent.launchArgs,
                    uid: cspec.runAsUID, gid: cspec.runAsGID)
            } else {
                let token = UUID().uuidString
                let port = try await hostApprovalServer.start(host: "127.0.0.1")
                interceptorServer = hostApprovalServer
                interceptorToken = token
                nucleicMCPURL = "http://127.0.0.1:\(port)/mcp"
                ownsInterceptorServer = true
                await nucleicToolRuntime.configurePlatformToolRuntime(for: run) {
                    [weak self] kind, nativeType in
                    Task { await self?.emit(kind, nativeType: nativeType) }
                }
                let registration = await nucleicToolRuntime.registerNucleicTools(
                    on: hostApprovalServer, token: token, run: run
                ) { [weak self] call in
                    guard let self else { return .deny(reason: "Session ended") }
                    return await self.gateBridgedTool(call)
                }
                advertisedMCPSpec = registration.advertised(in: run.mcp)
                bridgedMCPServerNames = Set(advertisedMCPSpec?.bridged.map(\.name) ?? [])
                var hostEnv = run.extraEnv.merging(hostManagedGitEnv) { _, new in new }
                hostEnv.merge(Self.mcpHarnessEnvironment(for: advertisedMCPSpec)) { _, new in new }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: configuration.agent.launchArgs,
                    cwd: run.worktree,
                    env: hostEnv,
                    stdinMode: .pipe)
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
            #endif

            let stderrTask = Task {
                for try await line in handle.stderrLines {
                    let text = String(decoding: line, as: UTF8.self)
                    stderrTail.append(text)
                    if ProcessInfo.processInfo.environment["NUCLEIC_DEBUG_STDERR"] != nil {
                        let tag = self.configuration.agent.executable
                        FileHandle.standardError.write(Data(("\(tag)-stderr: " + text + "\n").utf8))
                    }
                }
            }

            // 2. JSON-RPC client (ACP: header on) + inbound (permission) request handler.
            let rpc = JSONRPCConnection(handle: handle, includeVersionHeader: true)
            self.rpc = rpc
            await rpc.start { [weak self] request in
                await self?.handleInboundRequest(request)
            }

            // 3. Handshake: initialize → (authenticate if required) → session/new | session/load.
            let initResult = try await rpc.request("initialize", params: .object([
                "protocolVersion": .number(Double(Self.protocolVersion)),
                "clientCapabilities": .object([
                    "fs": .object(["readTextFile": .bool(false), "writeTextFile": .bool(false)]),
                    "terminal": .bool(false),
                ]),
                "clientInfo": .object([
                    "name": .string(configuration.clientName),
                    "version": .string(configuration.clientVersion),
                ]),
            ]))
            let agentCaps = initResult["agentCapabilities"] ?? .object([:])
            let supportsLoad = agentCaps["loadSession"]?.boolValue ?? false
            // If the agent advertises auth methods, it isn't authenticated yet — pick the first
            // (best-effort; grok with a prior login or XAI_API_KEY reports none).
            if let methodID = initResult["authMethods"]?.arrayValue?.first?["id"]?.stringValue {
                _ = try? await rpc.request("authenticate", params: .object(["methodId": .string(methodID)]))
            }

            let sessionID = try await openSession(
                rpc: rpc, run: run, resumeSessionID: resumeSessionID, supportsLoad: supportsLoad)
            acpSessionID = sessionID
            backendSessionID = sessionID
            emit(
                .sessionStarted(
                    SessionStarted(
                        backendSessionID: sessionID,
                        model: run.model ?? "",
                        cwd: run.worktree,
                        toolNames: [],
                        nativeTranscriptPath: nil)),
                nativeType: "session/new")

            // 4. Drain session/update notifications concurrently with the prompt turn. The decoder
            //    stays actor-isolated (only `self` + `rpc`, both Sendable, cross into the Task).
            let drainTask = Task { [rpc] in
                for await note in rpc.notifications {
                    self.handleNotification(note)
                }
            }

            // 5. Run the turn. ACP's terminal is the session/prompt *response* (a stopReason), not
            //    a notification — so await it, then end the notification stream and let the drain
            //    deliver every buffered update before we settle (no trailing chunk dropped).
            #if os(macOS)
            containerTurnActivityPublisher?.publish(.modelStreamOpen, expectsActivity: true)
            #endif
            let promptResult = try? await rpc.request(
                "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": Self.promptContent(
                        for: run.prompt, systemPrompt: run.appendSystemPrompt),
                ]))
            await rpc.endNotifications()
            await drainTask.value

            // 6. Resolve + drain any still-outstanding approval BEFORE settling. ACP's terminal (the
            //    prompt response) can arrive with a permission request still suspended (e.g. an
            //    interrupt/cancel); resolving it here and waiting for its handler to finish keeps
            //    every approvalResolved (and its wire reply) ahead of runFinished + teardown.
            await approvals.cancelOutstanding(reason: "Run ended")
            await drainOutstandingApprovals()

            // 7. Settle the turn.
            if let promptResult {
                let stopReason = promptResult["stopReason"]?.stringValue
                emit(
                    .turnCompleted(TurnCompleted(stopReason: stopReason, usage: nil)),
                    nativeType: "session/prompt")
                finishRun(outcome: Self.outcome(forStopReason: stopReason, interrupted: interruptRequested))
            } else if interruptRequested {
                finishRun(outcome: .interrupted)
            } else if terminating {
                finishRun(outcome: .completed)
            } else {
                // No response and not a deliberate stop → the agent exited mid-turn. Classify like
                // the other backends (ADAPTERS §1.5).
                let exitCode = await handle.wait()
                emit(
                    .error(
                        AgentError(
                            recoverable: false,
                            message: BackendDiagnostics.abnormalExitMessage(
                                tool: configuration.agent.executable, exitCode: exitCode,
                                stderrTail: stderrTail.joined(), containerized: false))),
                    nativeType: nil)
                finishRun(outcome: .errored)
            }

            stderrTask.cancel()
            await teardownTurn()
            continuation.finish()
        } catch {
            // A deliberate stop (interrupt/shutdown) can abort the handshake mid-flight — settle the
            // stream cleanly so a conversational session lands on awaitingInput (resumable), not a
            // terminal error. Anything else is a genuine setup failure; throw so SessionController
            // synthesizes the terminal error + runFinished (matching the other backends).
            if interruptRequested || terminating {
                await approvals.cancelOutstanding(reason: "Run interrupted")
                await drainOutstandingApprovals()
                if !sawRunFinished {
                    finishRun(outcome: interruptRequested ? .interrupted : .completed)
                }
                await teardownTurn()
                continuation.finish()
            } else {
                await approvals.cancelOutstanding(reason: "Run failed")
                await drainOutstandingApprovals()
                await teardownTurn()
                continuation.finish(throwing: error)
            }
        }
    }

    /// Open the ACP session: `session/load` by id when resuming an agent that supports it, else a
    /// fresh `session/new` (a resume against an agent without `loadSession` degrades to a new
    /// session — its new id becomes the resumable handle). `mcpServers` carries Nucleic's own MCP
    /// server, Nucleic-proxied host servers, and harness-launched local stdio servers. Grok's
    /// file/command approvals still ride ACP's native permission request.
    private func openSession(
        rpc: JSONRPCConnection, run: RunSpec, resumeSessionID: String?, supportsLoad: Bool
    ) async throws -> String {
        let mcpServers = Self.mcpServers(
            serverURL: nucleicMCPURL, token: interceptorToken, launchSpec: advertisedMCPSpec)
        if let resumeSessionID, supportsLoad {
            _ = try await rpc.request("session/load", params: .object([
                "sessionId": .string(resumeSessionID),
                "cwd": .string(run.worktree),
                "mcpServers": mcpServers,
            ]))
            return resumeSessionID
        }
        let result = try await rpc.request("session/new", params: .object([
            "cwd": .string(run.worktree),
            "mcpServers": mcpServers,
        ]))
        return result["sessionId"]?.stringValue ?? resumeSessionID ?? ""
    }

    /// The harness variables the descriptors from ``mcpServers(serverURL:token:launchSpec:)`` depend
    /// on. The ACP agent spawns each local stdio server itself, so these belong in *its* environment;
    /// the descriptors only name them, which is what keeps a resolved secret out of the ACP wire.
    ///
    /// Collected through ``MCPHarnessEnvMerge`` rather than a last-write-wins `merge`: the harness
    /// environment is flat, so two servers wanting the same holder means one of them hands its
    /// credential to the other's command. The merge keeps the first claim and logs the collision on
    /// `mcpHarnessLog` — ACP has nowhere to surface a warning here, so the log is the loudness.
    static func mcpHarnessEnvironment(for launchSpec: MCPLaunchSpec?) -> [String: String] {
        var merge = MCPHarnessEnvMerge()
        for server in launchSpec?.containerLocal ?? [] where server.name != "nucleic" {
            merge.add(server.harnessLaunch().harnessEnv, server: server.name)
        }
        return merge.env
    }

    /// Build ACP's session-scoped MCP descriptors. On a host run the HTTP URL is loopback; inside
    /// a Control container it is the in-guest bridge that relays over the control plane. ACP has no
    /// stdio `cwd` field and no way to reference a variable in an `env` value, so a local server that
    /// needs a working directory or carries secrets goes through
    /// ``MCPContainerServer/shellLaunch(secretEnvPrefix:)``.
    static func mcpServers(
        serverURL: String?, token: String?, launchSpec: MCPLaunchSpec?
    ) -> JSONValue {
        var servers: [JSONValue] = []
        var seen: Set<String> = []
        if let token, let serverURL {
            servers.append(.object([
                "type": .string("http"),
                "name": .string("nucleic"),
                "url": .string(serverURL),
                "headers": .array([
                    .object([
                        "name": .string("Authorization"),
                        "value": .string("Bearer \(token)"),
                    ])
                ]),
            ]))
            seen.insert("nucleic")
            for server in launchSpec?.bridged ?? [] where seen.insert(server.name).inserted {
                servers.append(.object([
                    "type": .string("http"),
                    "name": .string(server.name),
                    "url": .string(GrokMCPConfig.bridgedServerURL(
                        serverURL: serverURL, name: server.name)),
                    "headers": .array([
                        .object([
                            "name": .string("Authorization"),
                            "value": .string("Bearer \(token)"),
                        ])
                    ]),
                ]))
            }
        }
        for server in launchSpec?.containerLocal ?? [] where seen.insert(server.name).inserted {
            let launch = server.harnessLaunch()
            // Literal env only: a resolved secret rides in the agent's own environment (see
            // ``mcpHarnessEnvironment(for:)``) and the wrapper re-exports it just before `exec`.
            let env = server.env.keys.sorted().map { key in
                JSONValue.object([
                    "name": .string(key),
                    "value": .string(server.env[key] ?? ""),
                ])
            }
            servers.append(.object([
                "name": .string(server.name),
                "command": .string(launch.command),
                "args": .array(launch.args.map(JSONValue.string)),
                "env": .array(env),
            ]))
        }
        return .array(servers)
    }

    /// Decode + emit one drained notification (actor-isolated so the decoder never crosses an
    /// isolation boundary).
    private func handleNotification(_ note: JSONRPCConnection.Notification) {
        for decoded in decoder.decode(method: note.method, params: note.params) {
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
            emit(decoded.kind, nativeType: decoded.nativeType)
        }
    }

    private func finishRun(outcome: RunFinished.Outcome) {
        guard !sawRunFinished else { return }
        sawRunFinished = true
        emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
    }

    /// Suspend until every in-flight permission handler has finished (emitted its `approvalResolved`
    /// and written its reply). A no-op when none are outstanding. Resumed by the last handler's
    /// completion in `handlePermissionRequest`'s `defer`.
    private func drainOutstandingApprovals() async {
        guard inflightApprovals > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            approvalsDrained = continuation
        }
    }

    /// Tear down the just-finished turn's process + connection. `acpSessionID`/`backendSessionID`
    /// persist so the next `resume` reattaches the same session.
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
        if let rpc { await rpc.close() }
        self.rpc = nil
        if let handle {
            handle.closeStdin()
            await handle.terminate()
        }
        self.handle = nil
        if let token = interceptorToken {
            // Unregister only this run's token; the shared per-container server keeps serving the
            // other sessions in the box.
            await interceptorServer?.unregister(token: token)
            interceptorToken = nil
        }
        if ownsInterceptorServer { await interceptorServer?.stop() }
        ownsInterceptorServer = false
        interceptorServer = nil
        nucleicMCPURL = nil
        bridgedMCPServerNames.removeAll()
        advertisedMCPSpec = nil
        if let name = activeContainerName {
            await containerManager?.finished(name: name)
            activeContainerName = nil
        }
    }

    #if os(macOS)
    /// Settle an emergency container replacement on the ordinary ACP event surface.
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
        finishRun(outcome: .errored)
    }
    #endif

    // MARK: - Interceptor reporting (Nucleic Control containers)

    /// Forward a ground-truth git op reported by the in-container `git` shim to the conflict
    /// coordinator (locks + autoship), the same seam Claude's interceptor uses. Best-effort.
    private func handleGitReport(_ call: MCPApprovalServer.GitReportCall) async {
        guard let sessionID, let editGate else { return }
        await editGate.observe(.gitOp(argv: call.argv, exitCode: call.exitCode), session: sessionID)
    }

    /// Forward a ground-truth `gh` action (PR/release/API) reported by the in-container `gh` shim.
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

    /// Forward a non-git command the interceptor reported (shim or bash tracer) for the command feed.
    private func handleCommandReport(_ call: MCPApprovalServer.CommandReportCall) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeCommand(sessionID: sessionID, call: call)
    }

    /// Forward a hydrashell agent-shell event (`/shell-event`) for the feeds (docs/HYDRASHELL.md §9).
    private func handleShellReport(_ calls: [MCPApprovalServer.ShellReportCall]) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeShellEvents(sessionID: sessionID, calls: calls)
    }

    /// Cooperatively cancel the in-flight turn: ACP `session/cancel` (a notification); the agent
    /// halts and answers the outstanding `session/prompt` with `stopReason:"cancelled"`.
    private func cancelCurrentSession() async {
        guard let rpc, let acpSessionID else {
            handle?.interruptThenKill()  // no live session → signal + escalate so Stop always lands
            return
        }
        try? await rpc.notify("session/cancel", params: .object(["sessionId": .string(acpSessionID)]))
        // Safety net: if the agent ignores the cooperative cancel, force-stop the process group after
        // a grace so Stop still takes effect (the next resume reattaches the same ACP session).
        handle?.killGroupAfter(graceNanos: 8 * 1_000_000_000)
    }

    /// Gate a bridged MCP call. The prompt is the shared one every backend presents; only "cancel
    /// the run" is ours, because the session that has to stop is the ACP agent's — the nested
    /// runtime has no process of its own here, so its own cancel would stop nothing visible.
    private func gateBridgedTool(_ call: MCPBridgedToolCall) async -> MCPBridgedToolDecision {
        await nucleicToolRuntime.handleBridgedToolApproval(call) { [weak self] in
            await self?.cancelForBridgedTool()
        }
    }

    private func cancelForBridgedTool() async {
        interruptRequested = true
        await cancelCurrentSession()
    }

    // MARK: - Approval bridge (server→client requests)

    private func handleInboundRequest(_ request: JSONRPCConnection.InboundRequest) async {
        guard let rpc else { return }
        switch request.method {
        case "session/request_permission":
            #if os(macOS)
            containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
            #endif
            await handlePermissionRequest(request, rpc: rpc)
        case "fs/read_text_file", "fs/write_text_file":
            // We advertised clientCapabilities.fs = false, so the agent shouldn't call these; if it
            // does, answer method-not-found rather than hang (grok uses its own file tools).
            try? await rpc.replyError(
                to: request.id, code: -32601, message: "Client does not provide \(request.method)")
        default:
            try? await rpc.replyError(
                to: request.id, code: -32601, message: "Unsupported request \(request.method)")
        }
    }

    /// Decide a `session/request_permission`. Mirrors the Claude/old-Grok approval path: conflict
    /// pre-check for edits, the always-rule cache, the read-only fast path, the auto-approve
    /// blanket, then surface to the human — all suspending on the shared `ApprovalCoordinator`.
    /// The reply is an ACP outcome ([`GrokACPDecisionMapping`](GrokACPDecisionMapping.swift)).
    private func handlePermissionRequest(
        _ request: JSONRPCConnection.InboundRequest, rpc: JSONRPCConnection
    ) async {
        inflightApprovals += 1
        defer {
            inflightApprovals -= 1
            if inflightApprovals == 0, let continuation = approvalsDrained {
                approvalsDrained = nil
                continuation.resume()
            }
        }

        let toolCall = request.params["toolCall"] ?? .object([:])
        let options = request.params["options"]?.arrayValue ?? []
        let toolCallID = toolCall["toolCallId"]?.stringValue
        // ACP's `toolCall` is a `ToolCallUpdate` — every field but `toolCallId` is optional, since
        // the full details were already sent in the earlier `tool_call` notification. Recover them
        // by id from the decoder, preferring whatever the request did include (RUNTIME §5).
        let prior = toolCallID.flatMap { decoder.announcedToolCall(id: $0) }
        let kindStr = toolCall["kind"]?.stringValue ?? prior?.kind ?? "other"
        let rawInput = toolCall["rawInput"] ?? prior?.rawInput ?? .object([:])
        let requestLocations = GrokACPDecoder.locationPaths(toolCall["locations"])
        let locations = requestLocations.isEmpty ? (prior?.locations ?? []) : requestLocations
        let rawName = toolCall["toolName"]?.stringValue ?? prior?.rawName
        let toolName = GrokACPDecoder.toolName(forKind: kindStr, rawName: rawName)
        let input = GrokACPDecoder.normalizedInput(forKind: kindStr, rawInput: rawInput, locations: locations)

        func reply(_ decision: Decision) async {
            let outcome = GrokACPDecisionMapping.permissionOutcome(for: decision, options: options)
            try? await rpc.reply(to: request.id, result: .object(["outcome": outcome]))
        }

        // Misrouted-prompt guard (docs/PROJECT_MISROUTE.md), ahead of the locks and the auto-allows:
        // a call reaching into another Nucleic project means the prompt was typed in the wrong
        // project, so refuse it and let the store raise the card and halt the run.
        if let conflictCoordinator, let sessionID {
            let match: ProjectMisrouteMatch?
            if toolName == "Bash", let command = input["command"]?.stringValue {
                match = await conflictCoordinator.checkProjectScope(
                    sessionID: sessionID, command: command, workdir: agentShellWorkdir)
            } else {
                match = await conflictCoordinator.checkProjectScope(
                    sessionID: sessionID,
                    paths: RiskClassifier.referencedPaths(toolName: toolName, input: input))
            }
            if let match {
                await reply(.deny(reason: ProjectMisroutePrompt.denial(match: match)))
                return
            }
        }

        // Raw-shell writes take real locks instead of being refused (shared with Claude/Codex;
        // docs/HYDRASHELL.md §5.2). Every workspace file the command authors is arbitrated exactly like
        // an edit's paths, so the write is conflict-checked before it happens and lands in the
        // trunk after; only a target too dynamic to name is still denied. The residue-capture
        // backstop covers anything that doesn't surface a permission request.
        if toolName == "Bash", let command = input["command"]?.stringValue {
            let clearance: EditClearance
            if let editGate {
                clearance = await editGate.clearShellWrites(
                    session: sessionID ?? SessionID(rawValue: "unknown"), command: command,
                    workdir: agentShellWorkdir, toolCallID: toolCallID)
            } else if let denial = WorktreeMutationGuard.denialReason(command: command) {
                clearance = .deny(reason: denial)
            } else {
                clearance = .clear
            }
            if let reason = clearance.denialReason {
                await reply(.deny(reason: reason))
                return
            }
        }

        // Auto-allow Nucleic's own MCP tools (the `nucleic` server): they're already gated by
        // Nucleic's own handlers/UI, so grok must not additionally prompt for them. No-op if grok
        // doesn't surface a permission request for configured MCP-server tools (best-effort match on
        // the tool identity; refine once validated against a live grok session).
        if Self.concernsNucleicMCP(
            toolCall, bridgedServerNames: bridgedMCPServerNames)
        {
            await reply(.allow())
            return
        }

        // Conflict pre-check (internal project management): arbitrate every edit-class call so each
        // touched file acquires its own lock before the edit lands (LOCKING §4.5).
        let editPaths = GrokACPDecoder.editPaths(forKind: kindStr, rawInput: rawInput, locations: locations)
        if let conflictCoordinator, !editPaths.isEmpty {
            let outcome = await conflictCoordinator.arbitrate(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"), task: "", files: editPaths,
                toolUseID: toolCallID)
            switch outcome.resolution {
            case .deferred, .cancelled:
                // Blocked: another active Nucleic agent owns these files — or, when the outcome
                // carries a notice, this Orchestra worker was told not to touch them at all
                // (LOCKING §11.3), which is worth spelling out rather than denying bare.
                await reply(.deny(reason: outcome.denialNotice))
                return
            case .proceed, .noConflict:
                // Lock granted (or nothing to lock). If update-on-grant pulled a parent change into a
                // file this edit targets, deny once to re-ground: ACP can't carry the notice text to
                // the model, but the lock is held, so grok's natural retry (re-reading the file)
                // re-grants instantly against fresh content — matching Claude's re-ground behavior
                // instead of letting a stale-context write through (LOCKING §4.5).
                if outcome.refreshNotice != nil {
                    await reply(.deny(reason: nil))
                    return
                }
            }
        }

        // Always-rule short-circuit: auto-answer a cached decision without surfacing (RUNTIME §5).
        if let cached = await approvals.cachedDecision(toolName: toolName, input: input) {
            await reply(cached.decision)
            return
        }

        var risk = RiskClassifier.classify(toolName: toolName, input: input)
        // A native `delete` kind maps to the `Edit` tool name (a write) for the UI, but deleting a
        // file is destructive — force the destructive gate so it always surfaces and is never
        // swept up by the auto-approve blanket below.
        if kindStr == "delete" { risk = .destructive }

        // Read-only fast path: cheap reads never prompt (the Claude path pre-allows Read/Glob/Grep).
        if risk == .readOnly {
            await reply(.allow())
            return
        }

        // Nucleic-managed auto-approve: approve everything except destructive actions — and except
        // un-classifiable ones (`.unknown`), which surface so an unrecognized/under-specified tool
        // call is never silently auto-approved. The edit conflict pre-check above already ran.
        if NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: autoApprove, risk: risk,
            requiresExplicitUserDecision: NucleicApprovalPolicy.requiresExplicitUserDecision(
                toolName: toolName, input: input))
        {
            await reply(.allow())
            return
        }

        let approval = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: toolCallID,
            toolName: toolName,
            input: input,
            title: RiskClassifier.title(toolName: toolName, input: input),
            risk: risk,
            createdAt: configuration.now())

        emit(.approvalRequested(approval), nativeType: "session/request_permission")
        let resolved = await approvals.waitForDecision(approval)
        emit(.approvalResolved(resolved), nativeType: nil)

        if case .cancelRun = resolved.decision {
            interruptRequested = true
            await cancelCurrentSession()
        }
        await reply(resolved.decision)
    }

    // MARK: - Helpers

    /// Whether an ACP permission request concerns a server whose calls Nucleic already gates.
    /// Container-local names are deliberately not supplied and retain ACP's normal permission UI.
    ///
    /// Matching is deliberately narrow, because a false positive here *skips a user approval*:
    ///
    /// * `serverName`/`server`/`mcpServer` are server fields — exact equality, nothing else.
    /// * `name`/`toolName` are machine tool identities, so both the qualified `mcp__<server>__<tool>`
    ///   and the bare `<server>__<tool>` spelling count.
    /// * `title`/`kind` are free-form prose the agent composes, so only the unambiguous
    ///   `mcp__<server>__` prefix counts there.
    ///
    /// Separator-shaped prefixes (`<server>.`, `<server>:`) are matched nowhere: for a server named
    /// `git` they silently swallowed every `git: push` title and `git.push` label.
    static func concernsNucleicMCP(
        _ toolCall: JSONValue, bridgedServerNames: Set<String> = []
    ) -> Bool {
        var serverNames = bridgedServerNames
        serverNames.insert("nucleic")
        for key in ["serverName", "server", "mcpServer"] {
            if let name = toolCall[key]?.stringValue, serverNames.contains(name) { return true }
        }
        for key in ["name", "toolName"] {
            if let value = toolCall[key]?.stringValue {
                for name in serverNames where value == name
                    || value.hasPrefix("mcp__\(name)__")
                    || value.hasPrefix("\(name)__")
                {
                    return true
                }
            }
        }
        for key in ["title", "kind"] {
            if let value = toolCall[key]?.stringValue {
                for name in serverNames where value.hasPrefix("mcp__\(name)__") {
                    return true
                }
            }
        }
        return false
    }

    /// ACP `ContentBlock[]` for a turn. Context parts render as labeled text blocks.
    static func promptContent(for input: AgentInput, systemPrompt: String? = nil) -> JSONValue {
        var blocks: [JSONValue] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            blocks.append(.object([
                "type": .string("text"),
                "text": .string("[Nucleic environment instructions]\n" + systemPrompt),
            ]))
        }
        for part in input.parts {
            switch part {
            case .text(let text):
                blocks.append(.object(["type": .string("text"), "text": .string(text)]))
            case .context(let label, let body):
                blocks.append(.object(["type": .string("text"), "text": .string("[\(label)]\n\(body)")]))
            case .attachment(let attachment):
                // Defensive: attachments are materialized + folded into text before reaching a
                // backend (`AppStore.materializeRemoteAttachments`); reference by name if one leaks.
                blocks.append(.object(["type": .string("text"), "text": .string("[Attached file: \(attachment.filename)]")]))
            }
        }
        return .array(blocks)
    }

    /// Map an ACP `stopReason` onto a run outcome. `end_turn` is a normal turn end (→ awaitingInput,
    /// resumable); token/request limits → maxTurns; an explicit cancel → interrupted.
    static func outcome(forStopReason stopReason: String?, interrupted: Bool) -> RunFinished.Outcome {
        if interrupted { return .interrupted }
        switch stopReason {
        case "end_turn", "completed": return .completed
        case "cancelled": return .interrupted
        case "max_tokens", "max_turn_requests": return .maxTurns
        case "refusal": return .completed  // the model declined; the turn ended cleanly
        default: return .completed
        }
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
        continuation?.yield(
            AgentEvent(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                seq: provisionalSeq,
                at: configuration.now(),
                backend: configuration.agent.backend,
                nativeType: nativeType,
                kind: kind))
    }
}

/// Ring of recent stderr lines, kept for the synthesized error message on an abnormal exit.
private final class ACPStderrTail: @unchecked Sendable {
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
