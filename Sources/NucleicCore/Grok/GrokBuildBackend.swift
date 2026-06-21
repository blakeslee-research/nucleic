import Foundation

/// `AgentBackend` over xAI's **Grok Build** CLI (GROK_ADAPTER §3). Spawns
/// `grok -p "<prompt>" --output-format streaming-json --permission-mode <mode>`, normalizes
/// stdout into `AgentEvent`s via `GrokStreamDecoder`, and bridges interactive approvals
/// through a generated **PreToolUse hook** that POSTs to the shared `MCPApprovalServer`'s
/// `/grok-hook` route — suspending on the *same* `ApprovalCoordinator` Claude's MCP bridge
/// uses (Tier A, GROK_ADAPTER §4). A sibling of `ClaudeCodeBackend`: same single-shot-per-turn
/// model, same process host, same approval seam, different wire details.
///
/// **v1 is host-only** (GROK_ADAPTER §4 Phase 4): `sandboxModes = []`, `run.container` ignored,
/// the approval server bound on loopback. Container seeding (a Grok-home `~/.grok`) is a
/// follow-up. Several wire details are inferred (GROK_ADAPTER §2) and centralized in
/// `GrokStreamDecoder` / `GrokHookConfig`, so a live-capture spike re-pins them locally.
public actor GrokBuildBackend: AgentBackend {
    public static let id = BackendID.grok

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: true,                       // Tier A: PreToolUse hook bridge
        allowAlwaysScopes: [.session, .toolName, .toolNameWithPattern],
        canModifyToolInput: true,                         // hook reply can carry updatedInput
        partialMessageStreaming: true,                    // model.delta events
        emitsThinking: true,                              // model.thinking events
        emitsFileChangeEvents: false,                     // synthesized from write/edit tools
        nativeResume: true,                               // --resume <id>
        sandboxModes: [],                                 // host-only in v1
        followUpWhileRunning: false)                      // single-shot per turn; resume next turn

    public struct Configuration: Sendable {
        /// Executable name (resolved via PATH) or absolute path. Tests point this at the
        /// fake-grok stub (OBSERVABILITY B.4).
        public var executable: String
        /// Grok permission mode. `dontAsk` makes Grok auto-approve in headless mode (no TUI to
        /// prompt) while still running our PreToolUse hook first — so the hook is the sole gate
        /// and a human deny still blocks (GROK_ADAPTER §1: hooks block "even when auto-approve
        /// is on"). Inferred vocabulary (GROK_ADAPTER §1): default|dontAsk|acceptEdits|
        /// bypassPermissions|plan.
        public var permissionMode: String
        /// The CLI flag that sets Grok's **reasoning effort** — xAI's `reasoning_effort` concept
        /// (a `none`/`low`/`medium`/`high` thinking level, default `high`), which is NOT Claude's
        /// `--effort` (Grok has no `--effort`, and passing an unknown flag makes `grok` exit 2 —
        /// the original cause of the `--hooks-config` crash). The selected effort is mapped to one
        /// of those values via `grokReasoningEffort(from:)` and passed as `<flag> <value>`. Set to
        /// `nil` to omit the flag entirely. See `ModelCatalog.grokEfforts` / `effortNoun`.
        public var reasoningEffortFlag: String?
        /// Directory for the optional raw native-stream capture (OBSERVABILITY A.5); nil = off.
        public var captureDirectory: URL?
        public var now: @Sendable () -> Date

        public init(
            executable: String = "grok",
            permissionMode: String = "dontAsk",
            reasoningEffortFlag: String? = "--reasoning-effort",
            captureDirectory: URL? = nil,
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.executable = executable
            self.permissionMode = permissionMode
            self.reasoningEffortFlag = reasoningEffortFlag
            self.captureDirectory = captureDirectory
            self.now = now
        }
    }

    private let configuration: Configuration
    private let processHost: ProcessHost
    private let approvalServer: MCPApprovalServer
    public let approvals: ApprovalCoordinator
    /// Optional conflict coordinator. When set, edit-class tool calls are arbitrated in the
    /// approval path so Grok sessions join the lock system + Nucleic Control autoship, exactly
    /// like Claude (GROK_ADAPTER §3 Phase 3).
    private let conflictCoordinator: ConflictCoordinator?

    private var handle: (any ProcessHandle)?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var sessionID: SessionID?
    private var serverToken: String?
    /// The generated `.grok/` hook config for the active run; cleaned up at teardown.
    private var hookConfig: GrokHookConfig?
    private var provisionalSeq: UInt64 = 0
    private var interruptRequested = false
    private var terminating = false
    private var sawRunFinished = false
    private var autoApprove = false
    public private(set) var backendSessionID: String?

    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        conflictCoordinator: ConflictCoordinator? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvalServer = approvalServer
        self.approvals = approvals
        self.conflictCoordinator = conflictCoordinator
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        let run = RunSpec(
            sessionID: resume.sessionID,
            worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []),
            model: resume.model,
            effort: resume.effort,
            autoApprove: resume.autoApprove,
            appendSystemPrompt: resume.appendSystemPrompt)
        return makeStream(run: run, resumeSessionID: resume.backendSessionID)
    }

    public func send(_ input: AgentInput) async throws {
        // Headless `grok -p` is single-shot per turn (the prompt is a CLI argument, not a stdin
        // stream); conversational follow-ups arrive via resume(), as for Codex exec.
        throw BackendError.unsupported("grok -p is single-shot; follow-ups resume a new turn")
    }

    public func respond(to approvalID: ApprovalID, _ decision: Decision) async throws {
        let outcome = await approvals.resolve(approvalID, decision, by: "mac-ui")
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
    }

    public func interrupt() async {
        interruptRequested = true
        handle?.sendSignal(SIGINT)
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        guard let handle else { return }
        handle.closeStdin()
        handle.sendSignal(SIGTERM)
        _ = await handle.wait()
        self.handle = nil
        await teardownRun()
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
        self.sawRunFinished = false
        self.interruptRequested = false
        self.autoApprove = run.autoApprove

        let stderrTail = GrokStderrTail()
        do {
            // A re-attach-only resume (no prompt) is a no-op for a single-shot CLI: nothing to
            // run, the session stays resumable. Settle the turn and return.
            let promptText = run.prompt.plainText ?? ""
            if promptText.isEmpty {
                emit(.runFinished(RunFinished(outcome: .completed)), nativeType: nil)
                continuation.finish()
                return
            }

            // 1. Approval bridge: per-session bearer token → the grok-hook handler. Host-only in
            // v1, so bind loopback. The generated PreToolUse hook POSTs to /grok-hook with this
            // token and suspends on our ApprovalCoordinator.
            let token = UUID().uuidString
            serverToken = token
            let port = try await approvalServer.start(host: "127.0.0.1")
            await approvalServer.registerGrokHook(token: token) { [weak self] call in
                guard let self else { return .deny(message: "Session terminated") }
                return await self.handleApprovalCall(call)
            }

            // 2. Generate the PreToolUse hook script + config into the worktree's project-local
            // `.grok/` (the documented discovery path — GROK_ADAPTER §1). Excluded from git and
            // removed at teardown.
            let serverURL = "http://127.0.0.1:\(port)\(MCPApprovalServer.grokHookPath)"
            let hookConfig = try GrokHookConfig.generate(
                inWorktree: run.worktree, serverURL: serverURL, token: token)
            self.hookConfig = hookConfig

            // 3. Build args + spawn (host-only). The prompt is a CLI argument (`-p "<prompt>"`),
            // not a stdin stream, so stdin is closed. Grok discovers the hook from `.grok/`, so
            // no hook-config flag is passed (an unknown flag makes `grok` exit 2).
            var args = [
                "-p", promptText,
                "--output-format", "streaming-json",
                "--permission-mode", configuration.permissionMode,
            ]
            if let model = run.model { args += ["--model", model] }
            // Reasoning effort (Grok's `--reasoning-effort none|low|medium|high`, default high).
            if let flag = configuration.reasoningEffortFlag {
                args += [flag, Self.grokReasoningEffort(from: run.effort)]
            }
            // Native resume: `--resume <id>` (confirmed from `grok --help`; an earlier `--session`
            // guess would have been rejected as an unexpected argument).
            if let resumeSessionID { args += ["--resume", resumeSessionID] }
            args += run.extraArgs

            // `.grok/` is the discovery mechanism; the only env we add is a diagnostic pointer
            // for the fake-grok test stub (real `grok` ignores `NUCLEIC_*`).
            let env = hookConfig.diagnosticEnv.merging(run.extraEnv) { _, new in new }
            let spec = ProcessSpec(
                executable: configuration.executable,
                args: args,
                cwd: run.worktree,
                env: env,
                stdinMode: .closed)
            let handle = try await processHost.launch(spec)
            self.handle = handle

            // 4. stderr tail for diagnostics.
            let stderrTask = Task {
                for try await line in handle.stderrLines {
                    let text = String(decoding: line, as: UTF8.self)
                    stderrTail.append(text)
                    if ProcessInfo.processInfo.environment["NUCLEIC_DEBUG_STDERR"] != nil {
                        FileHandle.standardError.write(Data(("grok-stderr: " + text + "\n").utf8))
                    }
                }
            }

            // 5. Optional raw native capture (OBSERVABILITY A.5).
            let capture = try makeCaptureFile()

            // 6. Decode loop.
            let decoder = GrokStreamDecoder()
            for try await line in handle.stdoutLines {
                capture?.append(line: line)
                for decoded in decoder.decode(line: line) {
                    if case .sessionStarted(let started) = decoded.kind {
                        backendSessionID = started.backendSessionID
                    }
                    var kind = decoded.kind
                    if case .runFinished(let finished) = kind {
                        sawRunFinished = true
                        // A SIGINT (manual Stop) makes the CLI report an error end; remap it to
                        // `interrupted` so the session settles as stopped, not errored (à la Claude).
                        if interruptRequested, finished.outcome == .errored {
                            kind = .runFinished(
                                RunFinished(
                                    outcome: .interrupted, finalText: finished.finalText,
                                    totalUsage: finished.totalUsage, durationMs: finished.durationMs))
                        }
                    }
                    emit(kind, nativeType: decoded.nativeType)
                }
            }

            // 7. Exit handling: if the CLI died without a terminal end, synthesize the outcome.
            let exitCode = await handle.wait()
            stderrTask.cancel()
            capture?.close()
            if !sawRunFinished {
                if exitCode != 0 && !interruptRequested && !terminating {
                    emit(
                        .error(
                            AgentError(
                                recoverable: false,
                                message: BackendDiagnostics.abnormalExitMessage(
                                    tool: "grok", exitCode: exitCode,
                                    stderrTail: stderrTail.joined(), containerized: false))),
                        nativeType: nil)
                }
                let outcome: RunFinished.Outcome =
                    interruptRequested ? .interrupted
                    : (terminating || exitCode == 0) ? .completed : .errored
                emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
            }
            await approvals.cancelOutstanding(reason: "Run ended")
            await teardownRun()
            continuation.finish()
        } catch {
            // A deliberate stop (interrupt/shutdown) can abort an in-flight read mid-turn — settle
            // the stream cleanly with the right outcome so a conversational session lands on
            // awaitingInput (resumable), not a terminal error. Anything else is a real failure.
            if interruptRequested || terminating {
                if !sawRunFinished {
                    let outcome: RunFinished.Outcome = interruptRequested ? .interrupted : .completed
                    emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
                }
                await approvals.cancelOutstanding(reason: "Run interrupted")
                await teardownRun()
                continuation.finish()
            } else {
                await teardownRun()
                continuation.finish(throwing: error)
            }
        }
    }

    /// Release everything the just-finished run held: the approval-server bearer token, the
    /// generated `.grok/` hook config (restoring any user files), and the process handle.
    private func teardownRun() async {
        if let serverToken {
            await approvalServer.unregister(token: serverToken)
            self.serverToken = nil
        }
        hookConfig?.cleanup()
        hookConfig = nil
        self.handle = nil
    }

    // MARK: - Approval bridge

    /// Decide a gated tool call. Mirrors `ClaudeCodeBackend.handleApprovalCall`: conflict
    /// pre-check for edits, the always-rule cache, the Nucleic-managed auto-approve blanket, a
    /// read-only fast path, then surface to the human. The `Reply` it returns is serialized by
    /// `/grok-hook` and translated to Grok's stdout decision by the generated hook script.
    private func handleApprovalCall(_ call: MCPApprovalServer.ApprovalCall) async
        -> MCPApprovalServer.Reply
    {
        // Conflict pre-check (internal project management): arbitrate every edit-class call so
        // each touched file acquires its own lock before the edit lands (LOCKING §4.5).
        let editPaths = RiskClassifier.editedPaths(toolName: call.toolName, input: call.input)
        if let conflictCoordinator, !editPaths.isEmpty {
            let outcome = await conflictCoordinator.arbitrate(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"), task: "", files: editPaths)
            switch outcome.resolution {
            case .deferred:
                return .deny(message:
                    "This edit conflicts with another active Nucleic agent and was added to the "
                        + "to-do list. Stop now and do not edit — tell the user it was deferred.")
            case .cancelled:
                return .deny(message:
                    "This edit conflicts with another active Nucleic agent and the user cancelled "
                        + "it. Stop now and do not edit.")
            case .proceed, .noConflict:
                if let notice = outcome.refreshNotice { return .deny(message: notice) }
            }
        }

        // Always-rule short-circuit: auto-answer a cached decision without surfacing (RUNTIME §5).
        if let cached = await approvals.cachedDecision(toolName: call.toolName, input: call.input) {
            return ClaudeDecisionMapping.reply(for: cached.decision, originalInput: call.input)
        }

        let risk = RiskClassifier.classify(toolName: call.toolName, input: call.input)

        // Read-only fast path: the hook fires for every tool, but cheap read-only tools should
        // never prompt — the Claude path pre-allows them via `--allowedTools`; we reproduce that
        // here so a Read/Glob/Grep never round-trips to the user.
        if risk == .readOnly {
            return .allow(updatedInput: call.input)
        }

        // Nucleic-managed auto-approve: approve everything except destructive actions, which
        // still surface. The edit conflict pre-check above already ran for edit-class calls.
        if autoApprove, risk != .destructive {
            return ClaudeDecisionMapping.reply(for: .allow(), originalInput: call.input)
        }

        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: call.toolUseID,
            toolName: call.toolName,
            input: call.input,
            title: RiskClassifier.title(toolName: call.toolName, input: call.input),
            risk: risk,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "grok/pre_tool_use")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        if case .cancelRun = resolved.decision {
            interruptRequested = true
            handle?.sendSignal(SIGINT)
        }
        return ClaudeDecisionMapping.reply(for: resolved.decision, originalInput: call.input)
    }

    // MARK: - Helpers

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        provisionalSeq += 1
        continuation?.yield(
            AgentEvent(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                seq: provisionalSeq,
                at: configuration.now(),
                backend: .grok,
                nativeType: nativeType,
                kind: kind))
    }

    /// Map Nucleic's generic effort level onto Grok's `--reasoning-effort` value —
    /// `none`/`low`/`medium`/`high`, with `high` the default (confirmed against the CLI). The
    /// shared low/medium/high names pass straight through; Claude's higher rungs (`xhigh`/`max`)
    /// and `orchestra` saturate at `high`; `minimal` → `none`; an empty/unrecognized/absent
    /// effort defaults to `high`. Always returns a value so the flag is passed with a valid level.
    static func grokReasoningEffort(from effort: String?) -> String {
        switch effort?.lowercased() {
        case "none": return "none"
        case "minimal": return "none"
        case "low": return "low"
        case "medium": return "medium"
        case "high", "xhigh", "max": return "high"
        default: return "high"  // orchestra, empty, or anything unrecognized → grok's default
        }
    }

    private func makeCaptureFile() throws -> GrokCaptureFile? {
        guard let directory = configuration.captureDirectory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try GrokCaptureFile(url: directory.appendingPathComponent("native.ndjson"))
    }
}

/// Ring of recent stderr lines, kept for the synthesized error message on an abnormal exit.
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

private final class GrokCaptureFile: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func append(line: Data) {
        lock.lock()
        defer { lock.unlock() }
        var framed = line
        framed.append(0x0A)
        try? handle.write(contentsOf: framed)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.close()
    }
}
