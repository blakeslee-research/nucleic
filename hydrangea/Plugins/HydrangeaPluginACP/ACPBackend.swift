import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

/// Generic `AgentBackend` for ACP wrapper agents.
/// ACP (the Agent Client Protocol) is standards JSON-RPC 2.0 over the process's stdio, so this
/// backend is a near-twin of
/// [`CodexAppServerBackend`](../Codex/CodexAppServerBackend.swift): it speaks JSON-RPC via the
/// shared [`JSONRPCConnection`](../JSONRPCConnection.swift) (with the `"jsonrpc"` header on, as
/// ACP requires), normalizes `session/update` notifications into `AgentEvent`s
/// (`ACPDecoder`, in the ACP plugin), and answers interactive approvals — which the agent
/// sends as `session/request_permission` server→client *requests* — through the shared
/// approval broker, the same suspension seam Claude's permission prompt and Codex's JSON-RPC use.
/// The ACP plugin's (A2 P11b): it reaches its host only through `AgentBackendHost` and
/// `ACPHostData`.
///
/// Grok itself does not use this generic path; `GrokBuildBackend` owns its `grok -p` invocation,
/// streaming JSON decoding, reasoning flag, resume arguments, and PreToolUse bridge.
///
/// **Turn model (v1).** Per-turn process, like the Codex backends: `start` spawns the agent and
/// opens a session; each follow-up `resume` spawns a fresh process and `session/load`s the same
/// session by id (falling back to a fresh session if the agent doesn't advertise `loadSession`).
/// `followUpWhileRunning = false`. Runs on the host by default; when a run carries a vsock control
/// container (the host's control container, control plane enabled) it execs inside it — stdio over vsock, with the
/// git/gh/command interceptor wired to the shared per-container server. (`sandboxModes = []` refers to
/// Codex-style in-process sandbox levels, which ACP doesn't expose — distinct from the container.)
public actor ACPBackend: AgentBackend {
    /// Nominal protocol id (never read externally — the live backend identity travels on each
    /// emitted `AgentEvent.backend`, taken from `configuration.agent.backend`).
    public static let id = BackendID.acp

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: true,                       // session/request_permission bridge
        allowAlwaysScopes: [.session, .toolName, .toolNameWithPattern],  // via the broker's cache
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
        /// The client name the `initialize` handshake reports; nil until set, when the backend reports
        /// its host's (`AgentHostPolicy.clientName`).
        public var clientName: String?
        public var clientVersion: String
        public var now: @Sendable () -> Date

        public init(
            agent: ACPAgent = .opencode,
            executable: String? = nil,
            clientName: String? = nil,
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

    /// ACP protocol version negotiated with wrapper agents (the ACP plugin's).
    static let protocolVersion = ACPProtocol.protocolVersion

    private let configuration: Configuration
    /// Everything this backend reaches its host through (A2 P11b).
    private let backendHost: AgentBackendHost
    /// The host's ACP data (the resume mapping).
    private let hostData: ACPHostData
    /// The backend's own approval broker: `respond` resolves it, and the permission requests
    /// suspend on it.
    public nonisolated var approvals: any HydrangeaApprovalBroker { backendHost.approvals }
    /// The lock system as the SDK port: the raw-shell lock check and the git/gh observations reach
    /// it. Edit-class permission requests arbitrate on the host's lock system
    /// (`AgentHostPolicy.arbitrateEdit`), so ACP sessions join it exactly like Claude.
    private var editGate: (any HydrangeaEditGatePort)? { backendHost.editGate }
    /// The host tool endpoint this backend leases its runs' tools from (platform plan A2, P6): the
    /// composed host's, or the embedder's own. Resolved on first use.
    private var leasedEndpoint: (any HydrangeaToolEndpointPort)?
    /// The lease the live run holds; released by `teardownTurn()`.
    private var activeLease: ToolEndpointLease?
    /// Name of the container the current run execs in.
    private var activeContainerName: String?
    /// The workspace port this run's container launched through (A2 P6) and the workspace it holds;
    /// `teardownTurn()` releases it, which arms the container's idle timer.
    private var runWorkspaces: (any HydrangeaWorkspaceExecPort)?
    private var runWorkspace: PreparedWorkspace?
    /// The run's generation-scoped attachment; the host settles an emergency stop through it.
    private var runAttachment: WorkspaceRunAttachment?
    /// The attachment's turn-activity feed (D2's 90-second expected-activity lease, host-owned).
    private var containerTurnActivityPublisher: WorkspaceRunActivity?

    private var handle: (any ProcessHandle)?
    private var rpc: JSONRPCConnection?
    private var decoder = ACPDecoder()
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
    /// The servers the leased endpoint advertises: a bridged server the host could not wire up has no
    /// virtual path and is already left out, so it never reaches `session/new` (every call would 404).
    private var leasedServers: [AdvertisedServer] = []
    /// The host's own MCP endpoint as this run's agent connects to it.
    private var leasedMCPEndpoint: MCPClientConfig.Endpoint?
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

    /// An ACP backend over `backendHost`, with the host's ACP data.
    public init(
        configuration: Configuration, backendHost: AgentBackendHost,
        hostData: ACPHostData = ACPHostData()
    ) {
        self.configuration = configuration
        self.backendHost = backendHost
        self.hostData = hostData
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        // Each ACP turn starts a fresh provider process, so every capability is rebuilt (the host's
        // resume mapping).
        let run = hostData.resumeRun(resume)
        return makeStream(run: run, resumeSessionID: resume.backendSessionID)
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
        // Every ACP profile (OpenCode, OpenClaw, Hermes, Cursor, and custom agents) leases the host's
        // tools. Reap the host commands the session's tools launched just as Claude does.
        if let endpoint = leasedEndpoint, let sessionID {
            await endpoint.noteStopRequested(session: sessionID)
            await endpoint.interruptProcesses(session: sessionID)
        }
        await cancelCurrentSession()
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
        let endpoint = backendHost.toolEndpoint()
        leasedEndpoint = endpoint
        return endpoint
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        await teardownTurn()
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
        self.autoApprove = run.autoApprove
        // Both launch paths below lease, which sets the gated server names before any permission
        // request can arrive.
        self.bridgedMCPServerNames = []
        self.leasedServers = []
        self.leasedMCPEndpoint = nil
        self.decoder = ACPDecoder()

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
            // The workspace port this run would launch through answers whether it can be
            // containerized (A2 P9 prep), so the decision does not read the container manager.
            let workspacePort = backendHost.workspaces(endpoint: resolveToolEndpoint())
            let containerized = configuration.agent.supportsContainerizedRuns
                && workspacePort.servesContainers && run.container?.relayedControlSocketPath != nil
            let isHostRun = !containerized
            var hostManagedGitEnv: [String: String] = [:]
            let hostManagedGitCleanup: @Sendable () -> Void
            if isHostRun {
                let (e, c) = backendHost.policy.hostRunEnvironment()
                hostManagedGitEnv = e
                hostManagedGitCleanup = c
            } else {
                hostManagedGitCleanup = {}
            }
            defer { hostManagedGitCleanup() }

            let handle: any ProcessHandle
            // The environment the agent process sees, for the handshake's API-key auth choice
            // (`ACPAgent.apiKeyAuthentication`). Only consulted, never sent.
            var launchEnvironment: [String: String] = [:]
            if containerized, let cspec = run.container {
                // The host's tool endpoint is leased BEFORE the container comes up: the lease picks the
                // server (the shared Control container's, or one of its own), and
                // ContainerControlPlane binds it first on Windows (gateway TCP baked into the create
                // env) and after create on macOS (the relayed socket) — see §5.
                let endpoint = resolveToolEndpoint()
                let lease = try await leaseTools(run, placement: .container(cspec), on: endpoint)
                // The workspace port brings the container up under a lease and binds its control
                // socket to the leased server in the platform's order (A2 P6).
                let workspaces = workspacePort
                runWorkspaces = workspaces
                let workspace = try await workspaces.prepare(
                    .container(cspec), session: run.sessionID, endpoint: lease)
                runWorkspace = workspace
                activeContainerName = workspace.containerName ?? cspec.name
                let attachment = await workspaces.attachRun(workspace) { [weak self] loss in
                    await self?.deliverWorkspaceRunLoss(loss)
                }
                runAttachment = attachment
                containerTurnActivityPublisher = attachment.map {
                    WorkspaceRunActivity(workspaces: workspaces, attachment: $0)
                }
                var env = cspec.env.merging(run.extraEnv) { _, new in new }
                // Git/gh/command interceptor: Grok's in-container shims POST observed ops to the
                // shared per-container approval server (over the relayed socket, via the in-guest
                // bridge), which forwards them to the conflict coordinator (locks + autoship) — the
                // same observation Claude gets. File/command approvals stay native ACP, while
                // Host-owned capability and human-decision tools use the MCP route in the lease.
                env.merge(lease.hookEnv) { _, new in new }
                // Container-local servers are spawned by the ACP agent, which inherits this
                // environment; the descriptors name the holders, never the secret values.
                env.merge(MCPClientConfig.harnessEnvironment(of: lease.servers).env) { _, new in new }
                launchEnvironment = env
                handle = try await workspaces.launch(
                    ProcessSpec(
                        executable: configuration.executable, args: configuration.agent.launchArgs,
                        cwd: cspec.workdir, env: env, stdinMode: .pipe),
                    in: workspace, as: nil)
            } else {
                let lease = try await leaseTools(run, placement: .host, on: resolveToolEndpoint())
                var hostEnv = run.extraEnv.merging(hostManagedGitEnv) { _, new in new }
                hostEnv.merge(MCPClientConfig.harnessEnvironment(of: lease.servers).env) { _, new in new }
                // A host run inherits the host's environment beneath its own variables.
                launchEnvironment = ProcessInfo.processInfo.environment.merging(hostEnv) { _, new in new }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: configuration.agent.launchArgs,
                    cwd: run.worktree,
                    env: hostEnv,
                    stdinMode: .pipe)
                handle = try await backendHost.hostRuns.launch(spec)
            }
            // The attachment feeds the handle's raw output to its activity publisher itself.
            self.handle = handle

            let debugStderrKey = backendHost.policy.debugStderrKey
            let stderrTask = Task {
                for try await line in handle.stderrLines {
                    let text = String(decoding: line, as: UTF8.self)
                    stderrTail.append(text)
                    if let debugStderrKey,
                        ProcessInfo.processInfo.environment[debugStderrKey] != nil
                    {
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
            let initResult = try await rpc.request(
                "initialize",
                params: ACPProtocol.initializeParams(
                    clientName: configuration.clientName ?? backendHost.policy.clientName,
                    clientVersion: configuration.clientVersion))
            let agentCaps = initResult["agentCapabilities"] ?? .object([:])
            let supportsLoad = agentCaps["loadSession"]?.boolValue ?? false
            // If the agent advertises auth methods, it isn't authenticated yet — pick the first
            // (best-effort; grok with a prior login or XAI_API_KEY reports none). A profile that
            // opts out (Antigravity) keeps its own cached sign-in and is never driven to sign in;
            // it is only pointed at its API-key method when that key is in its environment.
            if let methodID = ACPProtocol.handshakeAuthMethod(
                agent: configuration.agent, initializeResult: initResult,
                launchEnvironment: launchEnvironment)
            {
                _ = try? await rpc.request("authenticate", params: .object(["methodId": .string(methodID)]))
            }

            let opened = try await openSession(
                rpc: rpc, run: run, resumeSessionID: resumeSessionID, supportsLoad: supportsLoad)
            let sessionID = opened.id
            await applyModelSelection(rpc: rpc, sessionID: sessionID, sessionResult: opened.result, run: run)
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
            //    Everything the agent sent before `session/prompt` is history, not this turn: ACP's
            //    `session/load` replays the whole conversation as `session/update`s before it
            //    answers (Antigravity does; every turn here is a fresh process that re-loads), and
            //    the transcript already holds those messages. Folding the replay in re-appended
            //    old text onto earlier rows — the agent appeared to rewrite past messages. Only
            //    the prompt's own updates reach the transcript, the same as Claude Code's stream.
            let promptBoundary = await rpc.notificationsReceived()
            let drainTask = Task { [rpc] in
                for await note in rpc.notifications where note.sequence > promptBoundary {
                    self.handleNotification(note)
                }
            }

            // 5. Run the turn. ACP's terminal is the session/prompt *response* (a stopReason), not
            //    a notification — so await it, then end the notification stream and let the drain
            //    deliver every buffered update before we settle (no trailing chunk dropped).
            containerTurnActivityPublisher?.publish(.modelStreamOpen, expectsActivity: true)
            let promptResult = try? await rpc.request(
                "session/prompt",
                params: .object([
                    "sessionId": .string(sessionID),
                    "prompt": ACPProtocol.promptContent(
                        for: run.prompt, systemPrompt: run.appendSystemPrompt,
                        instructionsLabel: backendHost.policy.instructionsLabel),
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
                            message: backendHost.policy.abnormalExitMessage(
                                configuration.agent.executable, exitCode, stderrTail.joined(),
                                false))),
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
    /// session — its new id becomes the resumable handle). `mcpServers` carries the host's own MCP
    /// server, host-proxied servers, and harness-launched local stdio servers. Grok's
    /// file/command approvals still ride ACP's native permission request.
    private func openSession(
        rpc: JSONRPCConnection, run: RunSpec, resumeSessionID: String?, supportsLoad: Bool
    ) async throws -> (id: String, result: JSONValue) {
        let mcpServers = MCPClientConfig.acpServers(
            endpoint: leasedMCPEndpoint, servers: leasedServers)
        if let resumeSessionID, supportsLoad {
            let result = try await rpc.request(
                "session/load",
                params: ACPProtocol.sessionLoadParams(
                    sessionId: resumeSessionID, cwd: run.worktree, mcpServers: mcpServers))
            return (resumeSessionID, result)
        }
        let result = try await rpc.request(
            "session/new",
            params: ACPProtocol.sessionNewParams(cwd: run.worktree, mcpServers: mcpServers))
        return (result["sessionId"]?.stringValue ?? resumeSessionID ?? "", result)
    }

    /// Select the run's model and effort through the agent's ACP session options, for an agent that
    /// runs specific models (`ACPAgent.modelSKUPrefix`). Every ACP turn starts a fresh process, so
    /// this runs after each `session/new` and `session/load`. Best effort: an agent that offers no
    /// matching option keeps its own current model, and a rejected request is not fatal.
    private func applyModelSelection(
        rpc: JSONRPCConnection, sessionID: String, sessionResult: JSONValue, run: RunSpec
    ) async {
        guard let prefix = configuration.agent.modelSKUPrefix, let model = run.model,
            model.hasPrefix(prefix)
        else { return }
        var options = sessionResult["configOptions"]
        if let choice = ACPProtocol.modelOptionChoice(configOptions: options, model: model, effort: run.effort) {
            if !choice.isCurrent,
                let updated = try? await rpc.request(
                    "session/set_config_option",
                    params: ACPProtocol.setConfigOptionParams(sessionId: sessionID, choice: choice))
            {
                // The answer carries the full option set, whose thinking levels can depend on the model.
                options = updated["configOptions"] ?? options
            }
            if !choice.includesEffort,
                let level = ACPProtocol.thoughtLevelChoice(configOptions: options, effort: run.effort),
                !level.isCurrent
            {
                _ = try? await rpc.request(
                    "session/set_config_option",
                    params: ACPProtocol.setConfigOptionParams(sessionId: sessionID, choice: level))
            }
        } else if let modelID = ACPProtocol.setModelChoice(
            models: sessionResult["models"], model: model, effort: run.effort)
        {
            _ = try? await rpc.request(
                "session/set_model",
                params: .object(["sessionId": .string(sessionID), "modelId": .string(modelID)]))
        }
    }

    /// Lease this run's tools from the host and remember what the agent's client must be told. The
    /// backend contributes only its transcript hand-off and the run-cancel action: "cancel the run" has
    /// to stop *this* agent's session, which is what the leased tools call back into.
    private func leaseTools(
        _ run: RunSpec, placement: WorkspacePlacement, on endpoint: any HydrangeaToolEndpointPort
    ) async throws -> ToolEndpointLease {
        let lease = try await endpoint.leaseRun(
            run, backend: configuration.agent.backend, placement: placement, host: backendHost,
            callbacks: ToolEndpointCallbacks(
                emit: { [weak self] kind, nativeType in
                    Task { await self?.emit(kind, nativeType: nativeType) }
                },
                cancelRun: { [weak self] in await self?.cancelForBridgedTool() }))
        activeLease = lease
        leasedMCPEndpoint = MCPClientConfig.Endpoint(lease)
        leasedServers = lease.servers
        bridgedMCPServerNames = Set(
            lease.servers.filter { if case .http = $0.transport { return true } else { return false } }
                .map(\.name))
        return lease
    }

    /// Decode + emit one drained notification (actor-isolated so the decoder never crosses an
    /// isolation boundary).
    private func handleNotification(_ note: JSONRPCConnection.Notification) {
        for decoded in decoder.decode(method: note.method, params: note.params) {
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
        // Detach first, as the registration was dropped first: no restart outcome reaches a turn
        // that is tearing its process down.
        let attachment = runAttachment
        containerTurnActivityPublisher = nil
        runAttachment = nil
        if let workspaces = runWorkspaces, let workspace = runWorkspace, let attachment {
            await workspaces.detachRun(workspace, attachment: attachment)
        }
        if let rpc { await rpc.close() }
        self.rpc = nil
        if let handle {
            handle.closeStdin()
            await handle.terminate()
        }
        self.handle = nil
        if let endpoint = leasedEndpoint, let lease = activeLease {
            // Release only this run's lease: its token is unregistered, and a server the lease
            // created is stopped, while a shared per-container server keeps serving the other
            // sessions in the box.
            await endpoint.release(lease)
            activeLease = nil
        }
        leasedMCPEndpoint = nil
        bridgedMCPServerNames.removeAll()
        leasedServers = []
        if let workspaces = runWorkspaces, let workspace = runWorkspace {
            await workspaces.release(workspace, attachment: attachment)
        }
        runWorkspace = nil
        runWorkspaces = nil
        activeContainerName = nil
    }

    /// Settle an emergency container replacement on the ordinary ACP event surface.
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
        finishRun(outcome: .errored)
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

    /// "Cancel the run" on a bridged tool's approval card: the session that has to stop is the ACP
    /// agent's. The card itself is the shared one every backend presents, raised by the leased tools.
    private func cancelForBridgedTool() async {
        interruptRequested = true
        await cancelCurrentSession()
    }

    // MARK: - Approval bridge (server→client requests)

    private func handleInboundRequest(_ request: JSONRPCConnection.InboundRequest) async {
        guard let rpc else { return }
        switch request.method {
        case "session/request_permission":
            containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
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
    /// The reply is an ACP outcome ([`ACPDecisionMapping`](ACPDecisionMapping.swift)).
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
        let requestLocations = ACPDecoder.locationPaths(toolCall["locations"])
        let locations = requestLocations.isEmpty ? (prior?.locations ?? []) : requestLocations
        let rawName = toolCall["toolName"]?.stringValue ?? prior?.rawName
        let toolName = ACPDecoder.toolName(forKind: kindStr, rawName: rawName)
        let input = ACPDecoder.normalizedInput(forKind: kindStr, rawInput: rawInput, locations: locations)

        func reply(_ decision: Decision) async {
            let outcome = ACPDecisionMapping.permissionOutcome(for: decision, options: options)
            try? await rpc.reply(to: request.id, result: .object(["outcome": outcome]))
        }

        // Project-scope guard (docs/PROJECT_MISROUTE.md), ahead of the locks and the auto-allows:
        // a call reaching into another of the host's projects means the prompt was typed in the
        // wrong project. The host parks the call on its card and answers a refusal only if the user
        // chose to restart elsewhere, in which case the call is refused.
        if let scopeDenial = backendHost.policy.scopeDenial, let sessionID {
            let denial: String?
            if toolName == "Bash", let command = input["command"]?.stringValue {
                denial = await scopeDenial(sessionID, .command(command, workdir: agentShellWorkdir))
            } else {
                denial = await scopeDenial(
                    sessionID,
                    .paths(GenericRiskClassifier.referencedPaths(toolName: toolName, input: input)))
            }
            if let denial {
                await reply(.deny(reason: denial))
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
            } else if let denial = backendHost.policy.shellWriteDenialWithoutGate(command) {
                clearance = .deny(reason: denial)
            } else {
                clearance = .clear
            }
            if let reason = clearance.agentRefusal {
                await reply(.deny(reason: reason))
                return
            }
        }

        // Auto-allow the host's own MCP tools (its server, `AgentHostPolicy.gatedServerName`):
        // they're already gated by the host's own handlers/UI, so the agent must not additionally
        // prompt for them. No-op if the agent doesn't surface a permission request for configured
        // MCP-server tools (best-effort match on the tool identity).
        var gatedServerNames = bridgedMCPServerNames
        gatedServerNames.insert(backendHost.policy.gatedServerName)
        if ACPProtocol.concernsGatedServer(toolCall, serverNames: gatedServerNames) {
            await reply(.allow())
            return
        }

        // Conflict pre-check (internal project management): arbitrate every edit-class call so each
        // touched file acquires its own lock before the edit lands (LOCKING §4.5).
        let editPaths = ACPDecoder.editPaths(forKind: kindStr, rawInput: rawInput, locations: locations)
        if let arbitrateEdit = backendHost.policy.arbitrateEdit, !editPaths.isEmpty {
            // Blocked (another active agent owns these files, or a notice says this worker may not
            // touch them, LOCKING §11.3), or granted with an update-on-grant re-ground: ACP can't
            // carry the re-ground notice to the model, but the lock is held, so the agent's natural
            // retry (re-reading the file) re-grants instantly against fresh content (LOCKING §4.5).
            let verdict = await arbitrateEdit(
                sessionID ?? SessionID(rawValue: "unknown"), editPaths, toolCallID)
            if case .deny(let reason) = verdict {
                await reply(.deny(reason: reason))
                return
            }
        }

        // Always-rule short-circuit: auto-answer a cached decision without surfacing (RUNTIME §5).
        if let cached = await approvals.cachedDecision(toolName: toolName, input: input) {
            await reply(cached.decision)
            return
        }

        let policy = backendHost.approvalPolicy
        var risk = policy.risk(toolName: toolName, input: input)
        // A native `delete` kind maps to the `Edit` tool name (a write) for the UI, but deleting a
        // file is destructive — force the destructive gate so it always surfaces and is never
        // swept up by the auto-approve blanket below.
        if kindStr == "delete" { risk = .destructive }

        // Read-only fast path: cheap reads never prompt (the Claude path pre-allows Read/Glob/Grep).
        if risk == .readOnly {
            await reply(.allow())
            return
        }

        // Host-managed auto-approve: approve everything except destructive actions — and except
        // un-classifiable ones (`.unknown`), which surface so an unrecognized/under-specified tool
        // call is never silently auto-approved. The edit conflict pre-check above already ran.
        if AgentHostPolicy.shouldAutoApprove(
            autoApprove: autoApprove, risk: risk,
            requiresExplicitUserDecision: backendHost.policy.requiresExplicitUserDecision(
                toolName: toolName, input: input, fallback: policy))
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
            title: policy.title(toolName: toolName, input: input),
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

    /// Map an ACP `stopReason` onto a run outcome (``ACPProtocol/outcome(forStopReason:interrupted:)``).
    static func outcome(forStopReason stopReason: String?, interrupted: Bool) -> RunFinished.Outcome {
        ACPProtocol.outcome(forStopReason: stopReason, interrupted: interrupted)
    }

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        switch kind {
        case .approvalRequested:
            containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
        case .turnCompleted, .runFinished:
            containerTurnActivityPublisher?.publish(.decodedEvent, expectsActivity: false)
        default:
            break
        }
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
