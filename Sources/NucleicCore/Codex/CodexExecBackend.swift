import Foundation

/// `AgentBackend` over `codex exec --json` — the **unattended** Codex path (ADAPTERS §3), for
/// `ApprovalPolicy.fixed` runs. `codex exec` has no approval channel, so it is fail-closed:
/// `interactiveApprovals = false`, run with `--ask-for-approval never` inside a sandbox. Its
/// JSONL surface is a distinct snake_case schema decoded by `CodexExecDecoder`.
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
    public let approvals: ApprovalCoordinator  // unused (no interactive approvals); kept for parity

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
        approvals: ApprovalCoordinator = ApprovalCoordinator()
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvals = approvals
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeSessionID: nil)
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        let run = RunSpec(
            sessionID: resume.sessionID, worktree: resume.worktree,
            prompt: resume.prompt ?? AgentInput(parts: []),
            model: resume.model, effort: resume.effort)
        return makeStream(run: run, resumeSessionID: resume.backendSessionID)
    }

    public func send(_ input: AgentInput) async throws {
        throw BackendError.unsupported("codex exec is single-shot; follow-ups resume a new run")
    }

    public func respond(to approvalID: ApprovalID, _ decision: Decision) async throws {
        throw BackendError.unsupported("codex exec has no interactive approvals (fail-closed)")
    }

    public func interrupt() async {
        interruptRequested = true
        handle?.sendSignal(SIGINT)
    }

    public func shutdown() async {
        terminating = true
        guard let handle else { return }
        handle.closeStdin()
        handle.sendSignal(SIGTERM)
        _ = await handle.wait()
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
        self.sawRunFinished = false
        self.interruptRequested = false

        let stderrTail = CodexExecStderrTail()
        do {
            let prompt = run.prompt.plainText ?? ""
            var args = ["exec"]
            if let resumeSessionID { args += ["resume", resumeSessionID] }
            args += [
                "--json",
                "--sandbox", (run.sandbox ?? .workspaceWrite).rawValue,
                "--ask-for-approval", "never",
                "--skip-git-repo-check",
                "-C", run.worktree,
            ]
            if let model = run.model { args += ["-m", model] }
            if !prompt.isEmpty { args.append(prompt) }

            let spec = ProcessSpec(
                executable: configuration.executable, args: args, cwd: run.worktree,
                env: run.extraEnv, stdinMode: .closed)
            let handle = try await processHost.launch(spec)
            self.handle = handle

            let stderrTask = Task {
                for try await line in handle.stderrLines {
                    stderrTail.append(String(decoding: line, as: UTF8.self))
                }
            }

            let decoder = CodexExecDecoder()
            for try await line in handle.stdoutLines {
                for decoded in decoder.decode(line: line) {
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
                self.handle = nil
                continuation.finish()
            } else {
                self.handle = nil
                continuation.finish(throwing: error)
            }
        }
    }

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        if case .runFinished = kind { sawRunFinished = true }
        provisionalSeq += 1
        continuation?.yield(
            AgentEvent(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                seq: provisionalSeq, at: configuration.now(),
                backend: .codexExec, nativeType: nativeType, kind: kind))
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
