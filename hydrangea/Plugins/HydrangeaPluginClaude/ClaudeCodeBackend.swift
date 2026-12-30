import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

// The Claude Code backend, as the Claude plugin's (A2 P11b). It reaches its host only through
// `AgentBackendHost` (the runtime ports, the host-run launcher, its approval broker, the adoption
// seam, a log sink and the host's product policy) and `ClaudeHostData` (the host's tool names,
// wording, file names, model proxy and step-hook route). The app builds both over its own services
// (`Sources/NucleicCore/Claude/ClaudeCodeBackend+Nucleic.swift`), so the legacy initializer and the
// app-facing statics keep their shapes there.

public enum SpawnAttemptPhase: String, Sendable, CaseIterable {
    case reserving, dialing, creating, connectingStdio, starting, awaitingInit, running

    /// The spawn phase an engine's exec phase reports, one for one; `.started` has no spawn phase of
    /// its own (the attempt advances on its own evidence from there).
    public init?(_ phase: WorkspaceExecPhase) {
        switch phase {
        case .reserving: self = .reserving
        case .dialing: self = .dialing
        case .starting: self = .starting
        case .started: return nil
        }
    }

    public var backendDeadlineNanos: UInt64? {
        switch self {
        // `reserving` covers ContainerControlPlane.bringUp, including first-use artifact downloads,
        // image unpacking, rootfs cloning, VM boot, and seeding. None of those preparation steps is
        // an agent-exec stall, and downloads can legitimately take minutes. The engine applies its
        // own typed deadlines once it reaches create/start; arm this watchdog only when exec advances
        // to a phase below.
        case .reserving: return nil
        case .dialing: return 4_000_000_000
        case .creating, .connectingStdio: return 11_000_000_000
        // ContainerEngine currently sees create + stdio + start as one `process.start()` await.
        // Backstop the combined operation just beyond the engine's 10s + 15s inner bounds.
        case .starting: return 27_000_000_000
        case .awaitingInit: return ClaudeCodeBackend.firstOutputTimeoutNanos
        case .running: return nil
        }
    }
}

public struct SpawnAttemptTimeoutError: Error, Sendable, CustomStringConvertible {
    public let attemptID: UUID
    public let containerName: String
    public let generation: UInt64?
    public let phase: SpawnAttemptPhase
    public let elapsedNanos: UInt64

    public var description: String {
        "Container agent spawn timed out in phase \(phase.rawValue) after "
            + String(format: "%.1f", Double(elapsedNanos) / 1_000_000_000) + "s."
    }
}

/// Phase-timeout event surface for D4's "two attempts / same generation / 30 seconds" quorum.
public struct SpawnAttemptPhaseTimeoutEvent: Sendable {
    public let attemptID: UUID
    public let containerName: String
    public let generation: UInt64?
    public let phase: SpawnAttemptPhase
    public let elapsedNanos: UInt64
    public let occurredAt: Date
}

/// Where the spawn watchdog publishes its phase timeouts; the host's container manager subscribes
/// for its quorum evidence.
public actor SpawnAttemptPhaseTimeoutEvents {
    public static let shared = SpawnAttemptPhaseTimeoutEvents()
    private var subscribers: [UUID: AsyncStream<SpawnAttemptPhaseTimeoutEvent>.Continuation] = [:]

    public func stream() -> AsyncStream<SpawnAttemptPhaseTimeoutEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SpawnAttemptPhaseTimeoutEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64))
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    public func publish(_ event: SpawnAttemptPhaseTimeoutEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}

/// Thread-safe spawn record shared by the backend actor, engine callbacks, and watchdog task.
private final class SpawnAttempt: @unchecked Sendable {
    struct Snapshot: Sendable {
        let phase: SpawnAttemptPhase
        let phaseStartedNanos: UInt64
        let generation: UInt64?
        let pid: Int32?
        let firstOutput: Bool
        let boundaryPending: Bool
        let released: Bool
    }

    let id = UUID()
    let containerName: String
    var reservationID: String { id.uuidString }

    private let lock = NSLock()
    /// Where the attempt's breadcrumbs go (the host's container-spawn log).
    private let sink: any HydrangeaLogSink
    private var generation: UInt64?
    private var phase: SpawnAttemptPhase = .reserving
    private var phaseStartedNanos = DispatchTime.now().uptimeNanoseconds
    private var processHandle: (any ProcessHandle)?
    private var pid: Int32?
    private var firstOutput = false
    private var boundaryPending = true
    private var released = false

    init(containerName: String, log sink: any HydrangeaLogSink) {
        self.containerName = containerName
        self.sink = sink
        self.log(phase: .reserving, ageNanos: 0, generation: nil, pid: nil, firstOutput: false)
    }

    func transition(to next: SpawnAttemptPhase, generation: UInt64?) {
        lock.lock()
        guard !released, boundaryPending else { lock.unlock(); return }
        if let generation { self.generation = generation }
        phase = next
        phaseStartedNanos = DispatchTime.now().uptimeNanoseconds
        let state = snapshotLocked()
        lock.unlock()
        log(state, ageNanos: 0)
    }

    /// Exec success and a boundary timeout contend under this lock. Only one can claim the run.
    func completeBoundary(handle: any ProcessHandle) -> Bool {
        lock.lock()
        guard !released, boundaryPending else { lock.unlock(); return false }
        boundaryPending = false
        processHandle = handle
        pid = handle.processID
        phase = .awaitingInit
        phaseStartedNanos = DispatchTime.now().uptimeNanoseconds
        let state = snapshotLocked()
        lock.unlock()
        log(state, ageNanos: 0)
        return true
    }

    func completeBoundaryFailure() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !released, boundaryPending else { return false }
        boundaryPending = false
        released = true
        return true
    }

    /// Promote an inner Containerization monotonic-deadline failure to this attempt's typed phase
    /// settlement. ContainerEngine intentionally wraps framework errors at its public boundary, so
    /// recognize both the typed error's description and the wrapper's retained deadline message.
    func completeBoundaryDeadlineFailure(_ error: any Error) -> SpawnAttemptTimeoutError? {
        let detail = String(describing: error).lowercased()
        guard detail.contains("exceeded its monotonic deadline")
                || detail.contains("timeout") || detail.contains("timed out")
        else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard !released, boundaryPending else { return nil }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- phaseStartedNanos
        let timeoutPhase: SpawnAttemptPhase
        if detail.contains("createprocess") {
            timeoutPhase = .creating
        } else if detail.contains("startprocess") {
            timeoutPhase = .starting
        } else if detail.contains("dial") {
            timeoutPhase = .dialing
        } else {
            timeoutPhase = phase
        }
        phase = timeoutPhase
        released = true
        boundaryPending = false
        return SpawnAttemptTimeoutError(
            attemptID: id, containerName: containerName, generation: generation, phase: timeoutPhase,
            elapsedNanos: elapsed)
    }

    func markFirstOutput() -> Bool {
        lock.lock()
        guard !released, !firstOutput else { lock.unlock(); return false }
        firstOutput = true
        phase = .running
        phaseStartedNanos = DispatchTime.now().uptimeNanoseconds
        let state = snapshotLocked()
        lock.unlock()
        log(state, ageNanos: 0)
        return true
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshotLocked()
    }

    func claimTimeout(_ expected: Snapshot, boundaryOnly: Bool) -> SpawnAttemptTimeoutError? {
        lock.lock(); defer { lock.unlock() }
        guard !released, !firstOutput, phase == expected.phase,
            phaseStartedNanos == expected.phaseStartedNanos,
            boundaryPending == boundaryOnly
        else { return nil }
        let elapsed = DispatchTime.now().uptimeNanoseconds &- phaseStartedNanos
        released = true
        boundaryPending = false
        return SpawnAttemptTimeoutError(
            attemptID: id, containerName: containerName, generation: generation, phase: phase,
            elapsedNanos: elapsed)
    }

    func release() {
        lock.lock()
        guard !released else { lock.unlock(); return }
        released = true
        let state = snapshotLocked()
        let age = DispatchTime.now().uptimeNanoseconds &- phaseStartedNanos
        lock.unlock()
        log(state, ageNanos: age, suffix: " released")
    }

    /// Runs wholly outside the container/vsock plane. Five-second breadcrumbs expose pending age.
    func waitForTimeout(boundaryOnly: Bool) async -> SpawnAttemptTimeoutError? {
        var lastAgeBucket: UInt64 = 0
        while !Task.isCancelled {
            let state = snapshot()
            guard !state.released, state.boundaryPending == boundaryOnly else { return nil }
            guard let deadline = state.phase.backendDeadlineNanos else {
                // Preparation is intentionally unbounded, but this same watchdog follows the
                // attempt into exec. Keep observing until a bounded phase begins; only a completed
                // run is terminal here.
                if state.phase == .running { return nil }
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            let age = DispatchTime.now().uptimeNanoseconds &- state.phaseStartedNanos
            let bucket = age / 5_000_000_000
            if bucket > lastAgeBucket {
                lastAgeBucket = bucket
                log(state, ageNanos: age)
            }
            if age >= deadline, let timeout = claimTimeout(state, boundaryOnly: boundaryOnly) {
                return timeout
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    func event(for error: SpawnAttemptTimeoutError) -> SpawnAttemptPhaseTimeoutEvent {
        SpawnAttemptPhaseTimeoutEvent(
            attemptID: error.attemptID, containerName: error.containerName,
            generation: error.generation, phase: error.phase, elapsedNanos: error.elapsedNanos,
            occurredAt: Date())
    }

    private func snapshotLocked() -> Snapshot {
        Snapshot(
            phase: phase, phaseStartedNanos: phaseStartedNanos, generation: generation, pid: pid,
            firstOutput: firstOutput, boundaryPending: boundaryPending, released: released)
    }

    private func log(_ state: Snapshot, ageNanos: UInt64, suffix: String = "") {
        log(
            phase: state.phase, ageNanos: ageNanos, generation: state.generation, pid: state.pid,
            firstOutput: state.firstOutput, suffix: suffix)
    }

    private func log(
        phase: SpawnAttemptPhase, ageNanos: UInt64, generation: UInt64?, pid: Int32?,
        firstOutput: Bool, suffix: String = ""
    ) {
        let generationText = generation.map { String($0) } ?? "unavailable"
        let pidText = pid.map { String($0) } ?? "unavailable"
        sink.info(
            "spawn attempt=\(self.id.uuidString) reservation=\(self.reservationID) container=\(self.containerName) generation=\(generationText) phase=\(phase.rawValue) age_ms=\(ageNanos / 1_000_000) pid=\(pidText) first_output=\(firstOutput)\(suffix)")
    }
}

/// Exactly-once continuation for the cancellable exec-vs-deadline race.
private final class SpawnBoundaryRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pending: Result<Value, Error>?
    private var settled = false

    func install(_ value: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pending {
            self.pending = nil
            lock.unlock()
            value.resume(with: pending)
        } else {
            continuation = value
            lock.unlock()
        }
    }

    @discardableResult
    func settle(_ result: Result<Value, Error>) -> Bool {
        lock.lock()
        guard !settled else { lock.unlock(); return false }
        settled = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pending = result
            lock.unlock()
        }
        return true
    }
}

/// AgentBackend over the Claude Code CLI: spawns
/// `claude -p --output-format stream-json --input-format stream-json --verbose`,
/// normalizes stdout into `AgentEvent`s, and bridges interactive approvals
/// through an in-process MCP server + `--permission-prompt-tool`
/// (ADAPTERS §1; BACKEND_PROTOCOL §7.1).
public actor ClaudeCodeBackend: AgentBackendPrewarm {
    public static let id = BackendID.claudeCode

    public nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: true,
        allowAlwaysScopes: [.session, .toolName, .toolNameWithPattern],
        canModifyToolInput: true,
        partialMessageStreaming: true,
        emitsThinking: true,
        emitsFileChangeEvents: false,  // synthesized from Edit/Write tool calls
        nativeResume: true,
        sandboxModes: [],
        followUpWhileRunning: false)

    public struct Configuration: Sendable {
        /// Executable name (resolved via PATH) or absolute path. Tests point this
        /// at the fake-claude stub (OBSERVABILITY B.4).
        public var executable: String
        public var includePartialMessages: Bool
        /// Pre-allowed via --allowedTools so cheap read-only tools never
        /// round-trip through the approval server (ADAPTERS §1.1).
        public var allowedTools: [String]
        /// Single-shot runs close stdin right after the prompt so the CLI exits
        /// at end of turn; interactive sessions keep it open for follow-ups.
        public var closeStdinAfterPrompt: Bool
        /// Pass `--strict-mcp-config` so the child uses ONLY our `--mcp-config`
        /// (the approval server) and ignores the host's global MCP servers/plugins.
        /// The M0 live capture showed the spawned CLI otherwise inherits the user's
        /// Cloudflare/Stripe/etc. plugin tools — undesirable for a hermetic host
        /// session (M0 finding 7). Default on.
        public var strictMCPConfig: Bool
        /// Optional curated settings (inline JSON or a file path) passed via
        /// `--settings`, to further isolate the child from user-level config.
        public var settings: String?
        /// Directory for the optional raw native-stream capture
        /// (OBSERVABILITY A.5); nil = off.
        public var captureDirectory: URL?
        /// Wall-clock ceiling for a single `host_exec` command (``runOnHost``). Unlike the
        /// human-in-the-loop MCP timeouts (pinned effectively infinite so an approval can suspend as
        /// long as a person needs), a host build/test involves no human, so a hang — a deadlocked
        /// `swift test`, a wedged build — must NOT wedge the tool call forever. When it elapses the
        /// command's whole process tree is reaped (``ProcessHandle/terminateTree``) and the agent gets
        /// a real "timed out" result instead of the session hanging until someone kills processes on
        /// the host. Generous by default (30 min) so a legitimately long clean build/test never trips
        /// it; a run that needs longer can raise it.
        public var hostCommandTimeoutNanos: UInt64
        /// Hard wall-clock ceiling for one `linux_container exec`. Unlike the host ceiling, which
        /// may extend while a build is demonstrably active, this is an explicit execution contract:
        /// expiry terminates the guest process group and returns a normal tool result. Agents can
        /// override it per call with `timeout_ms`, within the bounded range advertised by the tool.
        public var containerCommandTimeoutNanos: UInt64
        /// Hang-detector thresholds shared by host and scratch-container exec. Public primarily so
        /// focused tests can run the same policy on millisecond clocks.
        public var processStallConfig: ProcessStallConfig
        public var now: @Sendable () -> Date
        /// A4 step boundaries (`ClaudeStepBoundary`): install the PreToolUse http hook, emit
        /// `stepStarted`/`stepCompleted`, and honor `pauseAtNextStep()`. `nil` until a caller sets it:
        /// the backend then takes its host's launch value (`AgentHostPolicy.stepBoundaries`, the host's
        /// developer switch), which is off unless the host turns it on. The mechanism is CLI-version
        /// coupled and B2 turns it on after a real-CLI end-to-end.
        public var stepBoundarySetting: Bool?
        /// Whether step boundaries are on: the explicit setting, else off. A backend resolves an unset
        /// setting from its host (``ClaudeCodeBackend/supportsStepBoundaries``).
        public var stepBoundaries: Bool {
            get { stepBoundarySetting ?? false }
            set { stepBoundarySetting = newValue }
        }

        public init(
            executable: String = "claude",
            includePartialMessages: Bool = false,
            allowedTools: [String] = ["Read", "Glob", "Grep"],
            closeStdinAfterPrompt: Bool = true,
            strictMCPConfig: Bool = true,
            settings: String? = nil,
            captureDirectory: URL? = nil,
            hostCommandTimeoutNanos: UInt64 = 30 * 60 * 1_000_000_000,
            containerCommandTimeoutNanos: UInt64 = 30 * 60 * 1_000_000_000,
            processStallConfig: ProcessStallConfig = .default,
            now: @escaping @Sendable () -> Date = { Date() },
            stepBoundaries: Bool? = nil
        ) {
            self.stepBoundarySetting = stepBoundaries
            self.executable = executable
            self.includePartialMessages = includePartialMessages
            self.allowedTools = allowedTools
            self.closeStdinAfterPrompt = closeStdinAfterPrompt
            self.strictMCPConfig = strictMCPConfig
            self.settings = settings
            self.captureDirectory = captureDirectory
            self.hostCommandTimeoutNanos = hostCommandTimeoutNanos
            self.containerCommandTimeoutNanos = containerCommandTimeoutNanos
            self.processStallConfig = processStallConfig
            self.now = now
        }
    }

    /// MCP timeouts for the spawned CLI. Two knobs with deliberately different values:
    ///
    /// * `MCP_TOOL_TIMEOUT` — per *tool call*. Our gated calls (`approve`, `AskUserQuestion`,
    ///   `host_exec`) SUSPEND until a human responds, which may be many minutes
    ///   if they step away. The CLI's default would abandon the suspended call and let the model
    ///   proceed *without* an answer (observed as questions/approvals "timing out"), so this stays
    ///   pinned to Node's max delay (~24.8 days, the largest `setTimeout` accepts before it wraps).
    ///   The unbounded per-call wait does NOT strand server-side work when the run dies first:
    ///   `teardownRun()`'s token unregister (and any connection close) cancels the approval
    ///   server's in-flight handler tasks — most importantly the host's parked/running worker
    ///   spawns, which would otherwise hold Orchestra worker slots for a dead supervisor.
    ///
    /// * `MCP_TIMEOUT` — the initial server *connection/handshake*, which involves no human. Pinning
    ///   it as high as the tool timeout meant an unreachable approval server would wedge startup for
    ///   ~24.8 days instead of failing fast, so it's bounded to a generous-but-finite 60s. The
    ///   approval server is in-process and already listening before the child execs, so a real
    ///   connection completes in milliseconds; 60s only ever bounds a genuine failure.
    ///
    /// An explicit `RunSpec.extraEnv` still wins.
    public static let mcpTimeoutEnv: [String: String] = [
        "MCP_TIMEOUT": "60000",
        "MCP_TOOL_TIMEOUT": "2147483647",
    ]

    /// `CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS` — at the end of a `-p` turn whose stdin is closed, the
    /// CLI blocks waiting for any still-running background subagents/tasks so their results fold into
    /// the turn's final output (which is exactly how a fan-out's work gets *received and acted upon*),
    /// but only up to this ceiling. The CLI default is 600000 ms = 10 minutes (`claude` 2.1.185); once
    /// it elapses the run prints "Background tasks still running … terminating", KILLS those tasks, and
    /// exits — their work is abandoned, never folded in, so the parent never sees it.
    ///
    /// The host closes stdin on every turn (``Configuration/closeStdinAfterPrompt``), which is the
    /// `inputClosed` state that arms that wind-down, and its Orchestra fan-out parents routinely spawn
    /// subagents that run far longer than 10 minutes. So we pin this to `0` (wait indefinitely) — the
    /// value the CLI's own message recommends. A runaway subagent is instead bounded by the user's Stop
    /// (SIGINT→SIGKILL) and the container idle timeout, mirroring how `MCP_TOOL_TIMEOUT` above is pinned
    /// to Node's max for the human-in-the-loop calls that suspend just as long. An explicit
    /// ``RunSpec/extraEnv`` still wins (merged after, at both spawn sites).
    public static let printBackgroundWaitEnv: [String: String] = [
        "CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS": "0",
    ]

    /// `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` — separate from the wall-clock `MCP_TOOL_TIMEOUT` above, the
    /// CLI (v2.1.187+) also aborts an MCP tool call that produces NO response and NO progress
    /// notification for an *idle* window: 5 minutes for HTTP/SSE/WebSocket servers, 30 minutes for
    /// stdio servers. Our approval server is a streamable-HTTP MCP server, so its window is 5 minutes.
    ///
    /// The gated calls it serves (`approve`, `AskUserQuestion`, …) are exactly the case this kills:
    /// they suspend awaiting a human and emit no progress in the meantime, so a human who takes longer
    /// than 5 minutes to answer would see the call aborted even though `MCP_TOOL_TIMEOUT` is pinned to
    /// Node's max. We pin the idle timeout to `0` (disable the check) for the same reason we pin that
    /// wall-clock timeout high — a human-in-the-loop call legitimately suspends indefinitely, bounded
    /// instead by the user's Stop and the container idle timeout. An explicit ``RunSpec/extraEnv`` still
    /// wins (merged after, at both spawn sites).
    public static let mcpToolIdleTimeoutEnv: [String: String] = [
        "CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT": "0",
    ]

    /// `BASH_DEFAULT_TIMEOUT_MS` / `BASH_MAX_TIMEOUT_MS` — the Bash tool's per-call default and hard
    /// ceiling. Unlike the human-in-the-loop MCP calls above (pinned effectively infinite because a
    /// person legitimately suspends them), a Bash command runs unattended, so a hang — a wedged build,
    /// a command waiting on input that never comes — must be reaped rather than left to run until the
    /// container idle timeout. The CLI's own defaults (2 min default / 10 min max) apply only when
    /// these are unset; we pin BOTH to 270000 ms (4m30s) so every Bash call defaults to that timeout
    /// AND cannot exceed it (a per-call `timeout` argument is clamped to the max). A command that
    /// genuinely needs longer should run through `host_exec` (bounded instead by
    /// ``Configuration/hostCommandTimeoutNanos``). An explicit ``RunSpec/extraEnv`` still wins.
    public static let bashTimeoutEnv: [String: String] = [
        "BASH_DEFAULT_TIMEOUT_MS": "270000",
        "BASH_MAX_TIMEOUT_MS": "270000",
    ]

    /// Claude Code 2.1.236 introduced an undocumented, server-configured "batching reminder" which
    /// it injects into the model context immediately after a tool-result message. For Fable, the
    /// server-provided text begins "First privately list …"; Fable's own safeguard then rejects the
    /// next request as `reasoning_extraction`. Orchestra makes this especially visible because each
    /// supervise response is a tool result, but neither Orchestra's prompt nor the tool
    /// payload contains that instruction — the CLI adds it after receiving the payload.
    ///
    /// In Claude Code 2.1.236+ (verified through 2.1.241), the resolver treats `0` as an explicit
    /// boolean-false override and returns no reminder. Keep this value non-empty: an earlier empty
    /// override was present in the host's launch dictionary but was not reliable across real container
    /// process launches, and a fresh Fable session consequently received the reminder again. Pin the
    /// non-empty override on every host-launched Claude process so a server-side client-data
    /// assignment cannot inject an instruction that the selected model refuses. This preserves the
    /// requested Fable model; it is not fallback routing. An explicit ``RunSpec/extraEnv`` still wins
    /// for diagnostics.
    public static let batchingReminderEnv: [String: String] = [
        "CLAUDE_CODE_TOASTY_THIMBLE": "0",
    ]

    /// The full environment pinned onto every spawned `claude` (host spawn or container exec): the MCP
    /// timeouts (connection, tool wall-clock, and tool idle), the background-wait ceiling, and the Bash
    /// tool timeout, plus the suppression for Claude Code's conflicting post-tool batching reminder.
    /// Both spawn sites start from this and then merge ``RunSpec/extraEnv`` (and, host-side, the
    /// Managed Git env) on top, so a per-run override wins.
    public static var pinnedChildEnv: [String: String] {
        mcpTimeoutEnv
            .merging(printBackgroundWaitEnv) { _, new in new }
            .merging(mcpToolIdleTimeoutEnv) { _, new in new }
            .merging(bashTimeoutEnv) { _, new in new }
            .merging(batchingReminderEnv) { _, new in new }
    }

    /// How long a *containerized* run may produce NO stdout before it's declared a stalled spawn.
    /// The first event (`system/init`) lands within seconds of launch — after the CLI finishes MCP
    /// init against the approval server, before any model call — so a containerized run silent this
    /// long is almost always hanging in MCP connect against a wedged control plane (a hop that
    /// accepts connections it never answers). The watchdog probes that path and recovers the
    /// container when the probe confirms it dead. Generous enough never to false-fire on a slow
    /// cold container start; host runs are exempt (a host pipe either works at once or the spawn
    /// throws). See ``reportStalledSpawnIfSilent(stderrTail:)``.
    public static let firstOutputTimeoutNanos: UInt64 = 60 * 1_000_000_000

    private let configuration: Configuration
    /// Everything this backend reaches its host through: the runtime ports (or the embedder's own),
    /// the host-run launcher, the approval broker, the adoption seam, the spawn log and the host's
    /// product policy.
    private let backendHost: AgentBackendHost
    /// The host's Claude-specific data and ports: tool names, wording, file names, the model proxy
    /// and the step-hook route.
    private let hostData: ClaudeHostData
    /// Whether step boundaries are on for this backend: the configuration's setting, else the host's.
    private let stepBoundaries: Bool
    /// The backend's own approval broker: `respond` resolves it, and the permission prompt suspends on
    /// it.
    public nonisolated var approvals: any HydrangeaApprovalBroker { backendHost.approvals }
    /// The lock system as the SDK port: the host's gate when a host is threaded, else the embedder's.
    private var editGate: (any HydrangeaEditGatePort)? { backendHost.editGate }

    private var handle: (any ProcessHandle)?
    /// The host tool endpoint this backend's own runs lease from (platform plan A2, P5): the host's when
    /// one was threaded in, else the embedder's own. Nil until the first run; resolved once through
    /// ``AgentBackendHost/toolEndpoint()`` and held only as the port.
    private var leasedEndpoint: (any HydrangeaToolEndpointPort)?
    /// The lease the live run holds; released by `teardownRun()`.
    private var activeLease: ToolEndpointLease?
    /// Name of the container the current run executes in (for the token proxy and diagnostics).
    private var activeContainerName: String?
    /// The workspace port this run's container launched through (A2 P6) and the workspace it holds;
    /// `teardownRun()` releases it, which arms the container's idle timer.
    private var runWorkspaces: (any HydrangeaWorkspaceExecPort)?
    private var runWorkspace: PreparedWorkspace?
    /// The run's generation-scoped attachment; the host settles an emergency stop through it.
    private var runAttachment: WorkspaceRunAttachment?
    /// The attachment's turn-activity feed (D2's 90-second expected-activity lease, host-owned).
    private var containerTurnActivityPublisher: WorkspaceRunActivity?
    private var continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation? {
        didSet { platformEventPort.setContinuation(continuation) }
    }
    private var sessionID: SessionID? {
        didSet { platformEventPort.setSessionID(sessionID) }
    }
    private var serverToken: String?
    /// The `0600` file holding this run's `--mcp-config` document, so `teardownRun()` can unlink it.
    /// Nil when the run passed the document inline instead (see ``mcpConfigDirectory(for:)``).
    private var mcpConfigFilePath: String?
    private var interruptRequested = false
    private var terminating = false
    private var sawRunFinished = false
    /// A4 step state for the live run; nil unless `Configuration.stepBoundaries` installed the hook.
    private var stepTracker: ClaudeStepBoundary.Tracker?
    /// The live run's spec, which the step checkpoint's worktree and resume context read.
    private var stepRun: RunSpec?
    /// The `pauseAtNextStep()` caller, resumed with the checkpoint once the CLI is gone.
    private var stepPauseWaiter: CheckedContinuation<AgentStepCheckpoint, Error>?
    /// The checkpoint of a run that ended parked on a `defer`; such a run emits no `runFinished`.
    private var stepCheckpoint: AgentStepCheckpoint?
    /// A5: the deferred call a `resume(at:spec:)` run is continuing, consumed by the first hook.
    private var stepResume: ClaudeStepBoundary.ResumePlan?
    /// The `0600` `--settings` file carrying the hook (it names the bearer token).
    private var stepHookSettingsFilePath: String?
    /// True once the agent's first stdout line reaches the decode loop. The containerized spawn
    /// watchdog disarms on this; while it's false past the deadline the run is a stalled spawn.
    private var sawFirstOutput = false
    /// Set when the spawn watchdog fired (no first output in time), so the post-loop exit handling
    /// settles the run as a stalled-spawn error and doesn't also report the watchdog's own SIGKILL
    /// as an abnormal/OOM exit.
    private var spawnStalled = false
    /// The current containerized launch transaction. Nil for host runs and after run teardown.
    private var spawnAttempt: SpawnAttempt?
    /// Set once this run's stderr showed the `claude -p` background-wait cutoff (see
    /// ``printBackgroundWaitEnv``), so the visible note is emitted at most once per run.
    private var reportedBackgroundWaitCutoff = false
    /// Whether the current run is in auto-approve mode (set per run). Edit tools are routed
    /// through us even in auto mode for a conflict pre-check; on no-conflict they auto-allow.
    private var autoApprove = false
    /// When set, native Claude Task/Agent spawns are blocked so delegation goes through the host's
    /// managed worker tool, where model selection and lifecycle are enforced and each worker is an
    /// observed session. Set from the lease's native roles, which fail closed for a supervisor whose
    /// spawner is temporarily unavailable.
    private var blockNativeSubagentSpawns = false
    public private(set) var backendSessionID: String?

    /// The directory the agent's Bash tool runs in — the session container's workdir when
    /// sandboxed, else the host worktree. Set at run start and used to resolve a shell command's
    /// relative write targets into lockable paths before the command runs (docs/HYDRASHELL.md §5.2).
    private var agentShellWorkdir: String?
    /// Ordered hand-off from the host's leased tools into this run's event stream; see
    /// ``AgentEventPort``. `continuation` and `sessionID` below keep it current.
    private let platformEventPort = AgentEventPort(backend: .claudeCode)

    /// A Claude backend over `backendHost`, with the host's Claude data. An unset
    /// ``Configuration/stepBoundarySetting`` takes the host's launch value
    /// (``AgentHostPolicy/stepBoundaries``).
    public init(
        configuration: Configuration, backendHost: AgentBackendHost,
        hostData: ClaudeHostData = ClaudeHostData()
    ) {
        self.configuration = configuration
        self.backendHost = backendHost
        self.hostData = hostData
        self.stepBoundaries = configuration.stepBoundarySetting ?? backendHost.policy.stepBoundaries
    }

    /// The user resolved a live stall alert from the transcript: `kill` tears down the command's whole
    /// process tree, otherwise the alert is just dismissed. The commands are the host's tools'.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        guard let endpoint = leasedEndpoint, let sessionID else { return }
        await endpoint.resolveProcessStall(session: sessionID, stallID: stallID, kill: kill)
    }

    /// Kill every armed watch of the host's monitor tool because the *user* said so (``AgentBackend/stopArmedMonitors()``).
    /// Returns each stopped watch's description.
    public func stopArmedMonitors() async -> [String] {
        guard let endpoint = leasedEndpoint, let sessionID else { return [] }
        return await endpoint.stopArmedMonitors(session: sessionID)
    }

    /// Whether a watch of the host's monitor tool is armed for this session. The watches belong to the leased
    /// tools, so a backend that has not leased any has none.
    private func monitorsArmed() async -> Bool {
        guard let endpoint = leasedEndpoint, let sessionID else { return false }
        return await endpoint.hasArmedMonitors(session: sessionID)
    }

    /// Whether this session's monitor tool (the host's) has a sink, wherever the tools live.
    private func monitorSinkWired() async -> Bool {
        guard let endpoint = leasedEndpoint, let sessionID else { return false }
        return await endpoint.hasMonitorSink(session: sessionID)
    }

    /// The endpoint this backend leases its runs' tools from. See ``leasedEndpoint``.
    ///
    /// A backend without a host (tests, the spike) gets its embedder's own endpoint, over the same
    /// services and tool limits it was built with, whose brokers hand back this backend's broker.
    private func resolveToolEndpoint() -> any HydrangeaToolEndpointPort {
        if let leasedEndpoint { return leasedEndpoint }
        let endpoint = backendHost.toolEndpoint()
        leasedEndpoint = endpoint
        return endpoint
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeArgs: [])
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        var args = ["--resume", resume.backendSessionID]
        if resume.fork { args.append("--fork-session") }
        return makeStream(run: hostData.resumeRun(resume), resumeArgs: args)
    }

    /// The launch switches that remove the native tools in `roles` from Claude's built-in set
    /// (`ClaudeCommandLine.nativeLaunchArguments`).
    public static func nativeLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        ClaudeCommandLine.nativeLaunchArguments(blocking: roles)
    }

    public func send(_ input: AgentInput) async throws {
        if let warm = warmProcess, !(await warm.gate.isAuthorized) {
            throw AgentPrewarmError.unclaimed
        }
        guard let handle else { throw BackendError.notRunning }
        try handle.writeLine(Self.userMessageLine(for: input))
    }

    public func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {
        let outcome = await approvals.resolve(approvalID, decision, by: responder)
        if outcome == .unknownID {
            throw BackendError.protocolViolation("No outstanding approval \(approvalID)")
        }
    }

    public func interrupt() async {
        interruptRequested = true
        if let endpoint = leasedEndpoint, let sessionID {
            await endpoint.noteStopRequested(session: sessionID)
        }
        // SIGINT lets `claude` end the turn cleanly (it emits an interrupted result); the escalation
        // SIGKILLs the process group if it ignores the interrupt, so Stop always takes effect even
        // on a wedged agent. The session stays resumable — a follow-up turn re-spawns the process.
        handle?.interruptThenKill()
        if let endpoint = leasedEndpoint, let sessionID {
            await endpoint.interruptProcesses(session: sessionID)
        }
    }

    public func skipToolCall(_ call: ToolCall) async {
        // Only the host/VM exec tools are skippable, and each carries a `command`. Route the Skip to
        // this run's MCP server, which matches it against the in-flight handler by tool name + command
        // and makes that handler return early with a "skipped" reply — abandoning a hung command
        // without disturbing the rest of the turn. A non-skippable call or one already finished is a
        // harmless no-op (nothing matches).
        guard hostData.skippableToolNames.contains(call.name),
              let command = call.input["command"]?.stringValue
        else { return }
        guard let endpoint = leasedEndpoint, let lease = activeLease else { return }
        await endpoint.skipToolCall(lease, call: call)
    }

    public func shutdown() async {
        if let warm = warmProcess { await discard(warm.handle) }
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        if let endpoint = leasedEndpoint, let sessionID {
            // The leased tools are the host's, held per session: unsubscribe their watches, kill armed
            // monitor watches (their processes are not the CLI's, so they would outlive the session as
            // orphans), stop the VM shell-spool poller and reap in-flight host and scratch-container
            // commands. Before the `handle` guard below, which returns early for a session with no
            // live CLI process: none of that may outlive the session.
            await endpoint.endSession(sessionID)
        }
        // Tear down the host's model proxy (its loopback listeners, or the relayed unix socket's lease)
        // if this session's spawns started one.
        await hostData.modelProxy?.shutdown()
        guard let handle else { return }
        handle.closeStdin()
        await handle.terminate()
        self.handle = nil
        if let endpoint = leasedEndpoint, let lease = activeLease {
            await endpoint.release(lease)
            activeLease = nil
            serverToken = nil
        }
    }

    // MARK: - Run loop

    private nonisolated func makeStream(run: RunSpec, resumeArgs: [String])
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.runLoop(run: run, resumeArgs: resumeArgs, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // B6: a suspended attach shares the ordinary resume loop and its teardown.
    private struct WarmProcess {
        let handle: AgentPrewarmHandle
        let request: AgentPrewarmRequest
        let nativeBytes: Data
        let gate: AgentPrewarmGate
        let task: Task<Void, Never>
    }
    private var warmProcess: WarmProcess?
    private var warmCredentialEnvironment: [String: String]?

    public func prewarm(for request: AgentPrewarmRequest) async throws -> AgentPrewarmHandle {
        guard hostData.prewarmEnabled(), warmProcess == nil, handle == nil,
              request.run.sessionID == request.identity.sessionID,
              request.run.worktree == request.identity.worktree,
              !request.identity.backendSessionID.isEmpty,
              let nativeBytes = FileManager.default.contents(atPath: request.identity.nativePath)
        else { throw AgentPrewarmError.unavailable }
        let token = AgentPrewarmHandle(identity: request.identity)
        let gate = AgentPrewarmGate()
        warmCredentialEnvironment = nil
        let host = backendHost.runtime
        let task = Task {
            do {
                if let host {
                    warmCredentialEnvironment = try await host.credentials.agentEnvironment(
                        for: Self.id, placement: request.run.container.map { .container($0) } ?? .host)
                }
                try Task.checkCancellation()
            } catch {
                await gate.finish(error)
                return
            }
            await self.runLoop(run: request.run, resumeArgs: ["--resume", request.identity.backendSessionID],
                               continuation: gate.continuation, prewarmGate: gate)
            await gate.finish()
        }
        warmProcess = WarmProcess(
            handle: token, request: request, nativeBytes: nativeBytes, gate: gate, task: task)
        do {
            try await withTaskCancellationHandler {
                try await gate.waitUntilReady()
            } onCancel: {
                Task { await gate.finish(CancellationError()) }
            }
            return token
        } catch {
            await discard(token)
            throw error
        }
    }

    public func promote(_ token: AgentPrewarmHandle, claimedGeneration: UInt64) async throws {
        guard let warm = warmProcess, warm.handle == token,
              token.identity.ownerGeneration < UInt64.max,
              claimedGeneration == token.identity.ownerGeneration + 1
        else { throw AgentPrewarmError.stale }
        guard FileManager.default.contents(atPath: token.identity.nativePath) == warm.nativeBytes
        else { throw AgentPrewarmError.stale }
        if let host = backendHost.runtime {
            let refreshed = try await host.credentials.agentEnvironment(
                for: Self.id, placement: warm.request.run.container.map { .container($0) } ?? .host)
            // Environment credentials are immutable in the child. Rotation requires a cold
            // launch; file/proxy credentials remain refreshable at the same address.
            guard refreshed == warmCredentialEnvironment else { throw AgentPrewarmError.stale }
        }
        guard warmProcess?.handle == token else { throw AgentPrewarmError.stale }
        try await warm.gate.authorize()
    }

    public func discardIfIdle(_ token: AgentPrewarmHandle) async {
        guard let warm = warmProcess, warm.handle == token,
              await warm.gate.discardIfUnreleased() else { return }
        await discard(token)
    }

    public func discard(_ token: AgentPrewarmHandle) async {
        guard let warm = warmProcess, warm.handle == token else { return }
        // Keep the slot occupied until teardown finishes, including a late launch completion.
        await warm.gate.finish(AgentPrewarmError.discarded)
        warm.task.cancel()
        handle?.sendSignal(SIGKILL)
        handle?.forceCloseStreams()
        await warm.task.value
        if warmProcess?.handle == token { warmProcess = nil }
    }

    private func reuseWarmProcess(
        run: RunSpec, nativeID: String?,
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    ) async -> Bool {
        guard let warm = warmProcess else { return false }
        guard await warm.gate.isAuthorized else {
            await discard(warm.handle)
            continuation.finish(throwing: AgentPrewarmError.unclaimed)
            return true
        }
        let previous = warm.request.run
        guard nativeID == warm.handle.identity.backendSessionID,
              run.sessionID == previous.sessionID, run.worktree == previous.worktree,
              run.model == previous.model, run.effort == previous.effort,
              hostData.fastMode(run) == hostData.fastMode(previous),
              run.container?.name == previous.container?.name,
              run.container?.workdir == previous.container?.workdir,
              run.container?.env == previous.container?.env,
              run.extraArgs == previous.extraArgs, run.extraEnv == previous.extraEnv,
              run.allowHostExec == previous.allowHostExec,
              run.allowMacVMExec == previous.allowMacVMExec,
              run.allowMacVMComputer == previous.allowMacVMComputer,
              run.allowLinuxVMExec == previous.allowLinuxVMExec,
              run.allowLinuxVMComputer == previous.allowLinuxVMComputer,
              run.allowAgentContainers == previous.allowAgentContainers,
              run.vmShareRoots == previous.vmShareRoots,
              run.appendSystemPrompt == previous.appendSystemPrompt,
              run.autoApprove == previous.autoApprove else {
            await discard(warm.handle)
            return false
        }
        do {
            try await warm.gate.release(with: run)
            for try await event in warm.gate.events { continuation.yield(event) }
            await warm.task.value
            if warmProcess?.handle == warm.handle { warmProcess = nil }
            continuation.finish()
        } catch {
            await discard(warm.handle)
            // An accidental resume before the claim must not turn into a cold launch.
            continuation.finish(throwing: error)
        }
        return true
    }

    private func runLoop(
        run: RunSpec,
        resumeArgs: [String],
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation,
        prewarmGate: AgentPrewarmGate? = nil
    ) async {
        if prewarmGate == nil, await reuseWarmProcess(
            run: run, nativeID: resumeArgs.count == 2 && resumeArgs.first == "--resume"
                ? resumeArgs.dropFirst().first : nil,
            continuation: continuation) { return }
        self.continuation = continuation
        self.sessionID = run.sessionID
        self.agentShellWorkdir = run.container?.workdir ?? run.worktree
        self.sawRunFinished = false
        self.interruptRequested = false
        self.sawFirstOutput = false
        self.spawnStalled = false
        self.spawnAttempt = nil
        self.reportedBackgroundWaitCutoff = false
        self.autoApprove = run.autoApprove

        do {
            // 0. Lease this run's tool endpoint from the host (platform plan A2, P5). The lease picks
            // the server (sessions that share a host's control container share ONE token-multiplexed
            // server, so they can share that container's single relayed control socket; a host run or
            // a per-session sandbox gets one of its own), mints the bearer token, and registers every
            // tool and route the host serves for this run. This backend contributes only its own gate
            // (`approve`), the transcript hand-off and the run-cancel callback.
            let endpoint = resolveToolEndpoint()
            // The run is containerized when it carries a container spec and the workspace port it
            // launches through serves containers (A2 P9 prep: the port answers, not the manager).
            let workspacePort = backendHost.workspaces(endpoint: endpoint)
            let containerized = run.container != nil && workspacePort.servesContainers
            let placement: WorkspacePlacement
            if containerized, let cspec = run.container {
                placement = .container(cspec)
            } else {
                placement = .host
            }
            // The cards the leased tools raise are the ones this backend's `respond` resolves
            // (`leaseRun` lets the host adopt this backend's broker and tool limits first).
            let eventPort = platformEventPort
            let now = configuration.now
            let lease = try await endpoint.leaseRun(
                run, backend: .claudeCode, placement: placement, host: backendHost,
                callbacks: ToolEndpointCallbacks(
                    permissionPrompt: { [weak self] call in
                        guard let self else { return .deny(message: "Session terminated") }
                        return await self.handleApprovalCall(call)
                    },
                    emit: { kind, nativeType in
                        eventPort.emit(kind, nativeType: nativeType, at: now())
                    },
                    cancelRun: { [weak self] in await self?.interruptForBridgedCancel() }))
            activeLease = lease
            let token = lease.token
            serverToken = token
            // The step hook below registers on the server the lease landed on (through the host's
            // step-hook route); the workspace port binds a container's control socket to that server
            // itself. A host that carries the route must resolve the lease's server for it.
            let hookServer = await hostData.stepHooks?.hookServer(for: lease, on: endpoint)
            guard hostData.stepHooks == nil || hookServer != nil,
                let leasedPort = URL(string: lease.url)?.port.flatMap({ UInt16(exactly: $0) })
            else {
                throw BackendError.spawnFailed("leased tool endpoint is not addressable")
            }
            let port = leasedPort
            let controlHost = "127.0.0.1"
            // Native Task/Agent spawns are blocked whenever the lease says so, including an Orchestra
            // supervisor whose spawner is unavailable this turn (the mode fails closed).
            self.blockNativeSubagentSpawns = lease.nativeRolesToBlock.contains(.subagentSpawn)

            // 0b. Sandbox: if this run is containerized, the workspace port brings the container +
            // its control plane up under a lease, in the platform's required order (relay-then-bind
            // on macOS, gateway-TCP bind-then-create on Windows), and notes the relayed socket for
            // host shells (A2 P6). The container's init also launches the in-guest control bridge
            // the child reaches us through.
            if containerized, let cspec = run.container {
                let workspaces = workspacePort
                runWorkspaces = workspaces
                #if os(macOS)
                // Arm before bringUp: VM reservation/create/start and control-plane binding are
                // spawn work too, and must not be able to hang outside the phase watchdog. The
                // attempt observes the exec's phases through the port at launch (`observing:`).
                let attempt = SpawnAttempt(containerName: cspec.name, log: backendHost.log)
                spawnAttempt = attempt
                let bringUpRace = SpawnBoundaryRace<PreparedWorkspace>()
                let bringUpWork = Task {
                    do {
                        let ready = try await workspaces.prepare(
                            .container(cspec), session: run.sessionID, endpoint: lease)
                        _ = bringUpRace.settle(.success(ready))
                    } catch {
                        if let timeout = attempt.completeBoundaryDeadlineFailure(error) {
                            if bringUpRace.settle(.failure(timeout)) {
                                await SpawnAttemptPhaseTimeoutEvents.shared.publish(
                                    attempt.event(for: timeout))
                            }
                        } else if attempt.completeBoundaryFailure() {
                            _ = bringUpRace.settle(.failure(error))
                        }
                    }
                }
                let bringUpWatchdog = Task {
                    guard let timeout = await attempt.waitForTimeout(boundaryOnly: true) else { return }
                    bringUpWork.cancel()
                    if bringUpRace.settle(.failure(timeout)) {
                        await SpawnAttemptPhaseTimeoutEvents.shared.publish(attempt.event(for: timeout))
                    }
                }
                let ready = try await withTaskCancellationHandler {
                    defer { bringUpWatchdog.cancel() }
                    return try await withCheckedThrowingContinuation { bringUpRace.install($0) }
                } onCancel: {
                    if attempt.completeBoundaryFailure() {
                        bringUpWork.cancel()
                        bringUpWatchdog.cancel()
                        _ = bringUpRace.settle(.failure(CancellationError()))
                    }
                }
                #else
                let ready = try await workspaces.prepare(
                    .container(cspec), session: run.sessionID, endpoint: lease)
                #endif
                runWorkspace = ready
                activeContainerName = ready.containerName ?? cspec.name
                // The attachment stamps the spawn attempt with its generation as the exec starts.
                let attachment = await workspaces.attachRun(ready) { [weak self] loss in
                    await self?.deliverWorkspaceRunLoss(loss)
                }
                runAttachment = attachment
                containerTurnActivityPublisher = attachment.map {
                    WorkspaceRunActivity(workspaces: workspaces, attachment: $0)
                }
            }

            // 1. Transport: a containerized child rides the per-platform control plane bound above
            // (relayed unix socket on macOS — no IP listener at all, so macOS raises no
            // incoming-connection / local-network prompts; interface-scoped gateway TCP on Windows).
            // The agent + interceptor shims reach us via the in-guest loopback bridge either way, so
            // the control endpoint is `127.0.0.1:<bridge port>` inside the guest, which is the URL the
            // lease names. A host (non-container) run keeps the loopback TCP listener the lease bound.
            // Host spawns under hydrashell post shell events straight to the relayed socket from the
            // host filesystem (HYDRASHELL.md §7.7.3; nil on Windows, §9.4): the workspace port's
            // `prepare` noted it on the endpoint.
            if stepBoundaries {
                stepTracker = ClaudeStepBoundary.Tracker()
                stepRun = run
                stepCheckpoint = nil
                if let hookServer {
                    await hookServer.registerClaudePreToolUse(token: token) { [weak self] call in
                        await self?.handleStepHook(call) ?? .proceed
                    }
                } else {
                    // No route to post the hook to: run without step boundaries.
                    stepTracker = nil
                }
            }
            // A bridged server that could not be registered has no virtual path, so the lease left it
            // out of both the config document and `servers` (M5), which the pre-allow list below
            // reads; the note explaining why is already in the transcript.
            let mcpConfig = lease.mcpConfigJSON
            // The host reads its MCP server statuses off the CLI's `system/init` line, for the servers
            // the lease advertised.
            let initLineObserver = hostData.initLineObserver?(run, lease.skipped)
            // Container-local servers read their secrets out of the harness environment rather than
            // out of the document — the host's launch wrapper is deterministic, so the wrapper the
            // lease rendered and the variables collected here always agree on names. Collected through
            // the kit's merge rather than a last-write-wins `merge`: two servers whose holder names
            // collide would otherwise mean the second one's secret being handed to the first one's
            // command. The merge refuses the second claim.
            let mcpHarnessEnv = MCPClientConfig.harnessEnvironment(of: lease.servers).env
            // The document carries this run's bearer token, so it travels as a private file rather
            // than as argv (`/proc/<pid>/cmdline` is world-readable, and `ps` would print the token
            // for every local process to read). `teardownRun()` unlinks it.
            let mcpConfigArgument = writeMCPConfigFile(mcpConfig, run: run)
                ?? mcpConfig

            // 2. Spawn.
            let fastMode = hostData.fastMode(run)
            let runSettings = ClaudeCommandLine.settings(
                base: configuration.settings, fastMode: fastMode)
            var args = [
                "-p",
                "--output-format", "stream-json",
                "--input-format", "stream-json",
                "--verbose",
            ]
            if configuration.includePartialMessages {
                args.append("--include-partial-messages")
            }
            args += [
                "--permission-prompt-tool",
                hostData.permissionPromptTool ?? "mcp__\(lease.serverName)__approve",
            ]
            // Pin interactive runs to Claude's client-review path. Provider-native auto mode can
            // execute tools before the host sees them, so the host's Auto is reproduced with the
            // shared risk policy in handleApprovalCall instead.
            if case .interactive = run.approvalPolicy {
                // Always route provider approvals through the host. Auto mode is evaluated by the
                // host's policy below, never by the provider's private classifier.
                args += ["--permission-mode", "default"]
            }
            args += ["--mcp-config", mcpConfigArgument]
            // Hermetic child: only our approval server, none of the host's global
            // MCP servers/plugins (M0 finding 7).
            // Only an explicit MCP opt-in lifts that isolation. Skills and plugins are discovered
            // from the selectively copied config home and do not broaden the global MCP surface.
            let allowsExternalMCP = backendHost.policy.allowsExternalMCP(run.model)
            if configuration.strictMCPConfig && !allowsExternalMCP {
                args.append("--strict-mcp-config")
            }
            if stepBoundaries, stepTracker != nil {
                // A4: the configured settings with the PreToolUse http hook merged in, as a
                // private file because the hook's header carries this run's bearer token.
                let document = ClaudeStepBoundary.mergedSettings(
                    base: runSettings,
                    hookSettings: ClaudeStepBoundary.hookSettings(
                        baseURL: "http://\(controlHost):\(port)", token: token)
                ).canonicalString()
                if let path = writeStepHookSettingsFile(document, run: run) {
                    args += ["--settings", path]
                } else if let settings = runSettings {
                    // No private place for the token: run without step boundaries.
                    stepTracker = nil
                    args += ["--settings", settings]
                } else {
                    stepTracker = nil
                }
            } else if let settings = runSettings {
                args += ["--settings", settings]
            }
            var allowedTools = configuration.allowedTools
            // Bridged servers are already approval-gated inside the host, so let whole-server calls
            // reach that gate without a second Claude prompt. Container-local stdio servers stay on
            // Claude's normal permission path and are intentionally omitted.
            allowedTools += lease.servers
                .filter(\.autoApprove)
                .map { "mcp__\($0.name)" }
            // The host's own tools are pre-allowed through the host's list: each reaches its handler
            // directly, where the host gates it (a host command, a human question, a plan review).
            allowedTools += hostData.preAllowedHostTools(run)
            // The host's tools are pre-allowed only when the lease advertises them: the host, not this
            // backend, knows which managers it holds. The caller's own `allowedTools` pass through.
            allowedTools = configuration.allowedTools
                + ClaudeCommandLine.leasedAllowedTools(
                    Array(allowedTools.dropFirst(configuration.allowedTools.count)),
                    advertised: lease.tools, serverName: lease.serverName,
                    aliases: hostData.preAllowAliases)
            if !allowedTools.isEmpty {
                args += ["--allowedTools", allowedTools.joined(separator: ",")]
            }
            if let model = run.model { args += ["--model", model] }
            if let effort = run.effort { args += ["--effort", effort] }
            if let appendSystemPrompt = run.appendSystemPrompt {
                args += ["--append-system-prompt", appendSystemPrompt]
            }
            args += resumeArgs
            args += run.extraArgs
            // A translated upstream may support a larger window than Claude Code assumes, but Claude
            // Code owns history compaction in this harness. Mirror the host's context-window policy
            // through its process-local flag so the opt-in survives first turns and resumes.
            args += hostData.contextWindowArguments(run)
            // A permission-time denial is too late to keep a native Task/Agent lifecycle out of the
            // transcript. Remove both tool names from Claude's built-in set at launch. Append this
            // after caller-supplied args so an override cannot accidentally restore them.
            args += Self.nativeLaunchArguments(blocking: lease.nativeRolesToBlock)

            // Host-run (unsandboxed) agent: the host's run environment (its managed git credentials)
            // for the run's lifetime — shredded when this `do` block exits, i.e. after the decode
            // loop below ends (the agent process exited). A containerized run gets its credentials
            // through the container spec instead.
            let isHostRun = !(containerized && activeContainerName != nil)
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

            // Spawn on the host, or exec the same `claude` invocation inside the container VM.
            let handle: any ProcessHandle
            if containerized, let cspec = run.container, let name = activeContainerName,
                let workspaces = runWorkspaces, let workspace = runWorkspace
            {
#if os(macOS)
                // The same transaction was armed before control-plane bringUp; carry it through
                // exec so the attempt identity and process-unique generation never reset mid-spawn.
                guard let attempt = spawnAttempt else {
                    throw BackendError.protocolViolation("Missing container spawn attempt")
                }
#endif
                var env = Self.pinnedChildEnv
                    .merging(cspec.env) { _, new in new }
                    // Resolved MCP secrets: the only place they exist outside the host's own memory.
                    // Each is dereferenced by its server's `/bin/sh -c` wrapper at exec time, so no
                    // secret value reaches argv or any file.
                    .merging(mcpHarnessEnv) { _, new in new }
                    .merging(fastMode ? ClaudeCommandLine.fastModeEnv : [:]) { _, new in new }
                    .merging(run.extraEnv) { _, new in new }
                // The lease's hook env points the in-container git/gh/command interceptor at the host
                // control endpoint (the loopback control bridge, forwarding to the relayed socket); it
                // is empty unless the spec installs the interceptor. The env is inherited by every
                // subprocess the agent spawns.
                env.merge(lease.hookEnv) { _, new in new }
                // The host's model proxy: a translated model must reach its translating lane, and a
                // genuine one may be re-bearered with a broker-fresh token on every request (fixing
                // mid-turn expiry while the refresh token stays with the host).
                if let modelProxy = hostData.modelProxy {
                    env = try await modelProxy.containerSpawnEnvironment(
                        env, session: sessionID, model: run.model, container: name, spec: cspec)
                }
                // Exec inside the running container VM; the returned handle streams the guest
                // process's stdio over vsock and satisfies the same `ProcessHandle` contract as a
                // host spawn, so the decode loop below is identical in-container and on the host.
#if os(macOS)
                let race = SpawnBoundaryRace<any ProcessHandle>()
                // The engine's exec phases reach the attempt through the port. A report after the
                // boundary settled is dropped by the attempt itself (it no longer transitions).
                let observation = WorkspaceSpawnObservation(attemptID: attempt.id.uuidString) {
                    [weak attempt] report in
                    guard let phase = SpawnAttemptPhase(report.phase) else {
                        return
                    }
                    attempt?.transition(to: phase, generation: report.generation)
                }
                let boundaryWork = Task {
                    do {
                        let spawned = try await workspaces.launch(
                            ProcessSpec(
                                executable: configuration.executable, args: args,
                                cwd: cspec.workdir, env: env, stdinMode: .pipe),
                            in: workspace, as: nil, observing: observation)
                        if attempt.completeBoundary(handle: spawned) {
                            _ = race.settle(.success(spawned))
                        } else {
                            // Timeout/cancellation already settled the run. A handle which completed
                            // late must never escape as an orphan.
                            spawned.sendSignal(SIGKILL)
                            spawned.forceCloseStreams()
                        }
                    } catch {
                        if let timeout = attempt.completeBoundaryDeadlineFailure(error) {
                            if race.settle(.failure(timeout)) {
                                await SpawnAttemptPhaseTimeoutEvents.shared.publish(
                                    attempt.event(for: timeout))
                            }
                        } else if attempt.completeBoundaryFailure() {
                            _ = race.settle(.failure(error))
                        }
                    }
                }
                let boundaryWatchdog = Task {
                    guard let timeout = await attempt.waitForTimeout(boundaryOnly: true) else { return }
                    // Cancel the boundary before delivering the typed failure. ContainerEngine's
                    // cancellation hook closes streams and kills/deletes a partial process.
                    boundaryWork.cancel()
                    if race.settle(.failure(timeout)) {
                        await SpawnAttemptPhaseTimeoutEvents.shared.publish(attempt.event(for: timeout))
                    }
                }
                handle = try await withTaskCancellationHandler {
                    defer { boundaryWatchdog.cancel() }
                    return try await withCheckedThrowingContinuation { race.install($0) }
                } onCancel: {
                    if attempt.completeBoundaryFailure() {
                        boundaryWork.cancel()
                        boundaryWatchdog.cancel()
                        _ = race.settle(.failure(CancellationError()))
                    }
                }
#else
                handle = try await workspaces.launch(
                    ProcessSpec(
                        executable: configuration.executable, args: args, cwd: cspec.workdir,
                        env: env, stdinMode: .pipe),
                    in: workspace, as: nil)
#endif
            } else {
                var hostEnv = Self.pinnedChildEnv
                    // See the container branch: resolved MCP secrets ride the environment only.
                    .merging(mcpHarnessEnv) { _, new in new }
                    .merging(fastMode ? ClaudeCommandLine.fastModeEnv : [:]) { _, new in new }
                    .merging(run.extraEnv) { _, new in new }
                    .merging(hostManagedGitEnv) { _, new in new }
                // hydrangeaOS host (the Hydrangea runner container — docs/HYDRANGEAOS.md N3): the spawned
                // agent's `/bin/sh` IS hydrashell (forced by the base image's divert), so point the
                // shell observation env at this run's loopback approval server — exec/data-flow
                // events reach the feed exactly as a containerized run's do (docs/HYDRASHELL.md §6.2,
                // §7.3). The `legacyShell` lever reaches hydrashell through the trusted policy file
                // rather than this env, which no longer carries a kill switch (§4.3). The git/gh
                // hook vars ride along inertly (no shims on this surface; real git ignores them)
                // and the bash tracer stays off — its trace script is container-seeded and absent
                // here. On every other host (macOS, non-hydrangeaOS Linux) this branch is skipped and
                // the env unchanged.
                // The lease's hook env is empty on every other host.
                hostEnv.merge(lease.hookEnv) { _, new in new }
                // The host's model proxy: a translated model reaches its translating lane; a genuine
                // one authenticates with the host's mediated login rather than the CLI's own store,
                // re-bearered per request so a turn outliving the token does not 401 mid-turn.
                if let modelProxy = hostData.modelProxy {
                    hostEnv = try await modelProxy.hostSpawnEnvironment(
                        hostEnv, session: sessionID, model: run.model)
                }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: args,
                    cwd: run.worktree,
                    env: hostEnv,
                    stdinMode: .pipe)
                handle = try await backendHost.hostRuns.launch(spec)
            }
            // The attachment feeds the handle's raw output to its activity publisher itself.
            self.handle = handle

            // Keep stdin open and empty until claimed. Real-CLI inertness is a ship gate; the host's
            // prewarm switch therefore defaults off (F4 did not test this mode).
            let firstInput = if let prewarmGate {
                try await prewarmGate.holdFirstInput()
            } else { run }

            // 3. Initial prompt over stdin (NDJSON user message).
            if !firstInput.prompt.parts.isEmpty {
                try handle.writeLine(Self.userMessageLine(for: firstInput.prompt))
            }
            if configuration.closeStdinAfterPrompt {
                handle.closeStdin()
            }
            // The prompt is in flight: the next expected progress is the model stream. This state,
            // not generic output-idleness, is what makes the 90-second lease eligible to expire.
            containerTurnActivityPublisher?.publish(.modelStreamOpen, expectsActivity: true)

            // 4. stderr tail for diagnostics.
            let stderrTail = StderrTail()
            let debugStderrKey = backendHost.policy.debugStderrKey
            let stderrTask = Task { [weak self] in
                for try await line in handle.stderrLines {
                    let text = String(decoding: line, as: UTF8.self)
                    stderrTail.append(text)
                    // Turn the otherwise-silent background-wait cutoff (see `printBackgroundWaitEnv`)
                    // into a visible note. Unreachable while we pin the ceiling to 0, but a finite
                    // override (RunSpec.extraEnv) or a future CLI default would otherwise drop the
                    // abandoned workers' work without a trace.
                    if Self.isBackgroundWaitCutoff(text) {
                        await self?.reportBackgroundWaitCutoff()
                    }
                    if let debugStderrKey, ProcessInfo.processInfo.environment[debugStderrKey] != nil {
                        FileHandle.standardError.write(Data(("claude-stderr: " + text + "\n").utf8))
                    }
                }
            }

            // 5. Optional raw native capture (OBSERVABILITY A.5).
            let capture = try makeCaptureFile()

            // 5b. The macOS transaction was already armed before `sandbox.exec`; after the handle
            // arrives it continues with the existing 60-second system/init budget. Other container
            // engines retain the post-exec watchdog until they expose equivalent phase callbacks.
            let watchdog: Task<Void, Never>?
            if let attempt = spawnAttempt {
                watchdog = Task { [weak self] in
                    guard let timeout = await attempt.waitForTimeout(boundaryOnly: false) else { return }
                    await self?.reportStalledSpawnIfSilent(
                        attempt: attempt, timeout: timeout, stderrTail: stderrTail)
                }
            } else if run.container != nil {
                watchdog = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: Self.firstOutputTimeoutNanos)
                    await self?.reportStalledSpawnIfSilent(stderrTail: stderrTail)
                }
            } else {
                watchdog = nil
            }

            // 6. Decode loop — the single consuming task of the native stream.
            let decoder = ClaudeStreamDecoder(fastModeRequested: fastMode)
            // The exact host directory the host's command tool runs in for this run — the same
            // `workdir` its handler uses. Recorded onto each of its tool calls below so the
            // transcript's in-chat host card resolves `$PWD` to precisely the directory the command
            // ran in, identically to the approval card. Nil when the tool isn't exposed.
            let hostExecWorkdir = run.allowHostExec ? (run.container?.workdir ?? run.worktree) : nil
            let hostExecToolName = hostData.hostExecToolName
            for try await line in handle.stdoutLines {
                if !sawFirstOutput {
                    sawFirstOutput = true
                    _ = spawnAttempt?.markFirstOutput()
                    watchdog?.cancel()  // output flows → the spawn isn't stalled
                }
                capture?.append(line: line)
                await initLineObserver?(line)
                // A4: the turn's `result` makes every step durable; a `tool_deferred` one is the
                // pause landing, which ends the stream without a turn end or `runFinished`.
                var parkedAtStep = false
                if stepTracker != nil {
                    let text = String(decoding: line, as: UTF8.self)
                    if ClaudeStepBoundary.isResultLine(text) {
                        parkedAtStep = settleStepsAtResult(line: text)
                    }
                }
                for decoded in decoder.decode(line: line) {
                    if parkedAtStep {
                        switch decoded.kind {
                        case .turnCompleted, .runFinished: continue
                        default: break
                        }
                    }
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
                    if case .sessionStarted(let started) = decoded.kind {
                        backendSessionID = started.backendSessionID
                    }
                    var kind = Self.recordingHostExecCwd(
                        decoded.kind, workdir: hostExecWorkdir, toolName: hostExecToolName)
                    if case .runFinished(let finished) = kind {
                        sawRunFinished = true
                        // A SIGINT (manual Stop) makes the CLI emit an `is_error`
                        // result, which the decoder maps to `.errored`. That's a
                        // deliberate stop, not a failure — remap it so the session
                        // settles as interrupted ("Run stopped"), not errored.
                        let outcome: RunFinished.Outcome =
                            (interruptRequested && finished.outcome == .errored)
                            ? .interrupted : finished.outcome
                        // An armed monitor watch means the turn ended to WAIT for that watch
                        // to fire, not because the agent is done or needs you. Tag it so the host
                        // marks the turn "Monitoring…" and suppresses the turn-end notification —
                        // otherwise every monitor tick's re-invoked turn would re-alert.
                        kind = .runFinished(
                            RunFinished(
                                outcome: outcome,
                                finalText: finished.finalText,
                                totalUsage: finished.totalUsage,
                                durationMs: finished.durationMs,
                                waitingOnBackground: await monitorsArmed()))
                    }
                    emit(kind, nativeType: decoded.nativeType)
                }
            }

            // 7. Exit handling: if the CLI died without a result event, synthesize
            //    the run outcome (ADAPTERS §1.5).
            watchdog?.cancel()
            // The same wedged guest channel that triggered the spawn timeout can also strand
            // `wait()`. Containment already killed/deleted the exec and force-closed its streams;
            // never put settlement back behind that boundary.
            let exitCode: Int32
            if spawnStalled {
                exitCode = -SIGKILL
            } else {
                exitCode = await handle.wait()
            }
            stderrTask.cancel()
            capture?.close()
            if !sawRunFinished && stepCheckpoint == nil {
                // A nonzero exit is only an error if we didn't ask the process to stop
                // (interrupt or session shutdown both end it deliberately). A stalled spawn already
                // emitted its own error and SIGKILLed the process, so don't also report that kill as
                // an abnormal/OOM exit.
                if exitCode != 0 && !interruptRequested && !terminating && !spawnStalled {
                    let message: String
                    // A SIGKILL inside the sandbox is ambiguous (real OOM vs. the whole container
                    // going down vs. another process) — so probe the container now and report what
                    // actually happened, rather than assuming "out of memory".
                    if AgentHostPolicy.isSIGKILL(exitCode),
                        let workspaces = runWorkspaces, let workspace = runWorkspace,
                        let diagnosis = await workspaces.diagnoseAbnormalExit(workspace)
                    {
                        message = backendHost.policy.containerKillMessage(
                            "claude", diagnosis, stderrTail.joined())
                    } else {
                        message = backendHost.policy.abnormalExitMessage(
                            "claude", exitCode, stderrTail.joined(), run.container != nil)
                    }
                    emit(.error(AgentError(recoverable: false, message: message)), nativeType: nil)
                }
                let outcome: RunFinished.Outcome =
                    spawnStalled ? .errored
                    : interruptRequested ? .interrupted
                    : (terminating || exitCode == 0) ? .completed : .errored
                // Mirror the CLI-emitted path: a clean synthesized end with a monitor still armed
                // is a background wait, not a completion (see the `.runFinished` remap above).
                emit(
                    .runFinished(
                        RunFinished(outcome: outcome, waitingOnBackground: await monitorsArmed())),
                    nativeType: nil)
            }
            await approvals.cancelOutstanding(reason: "Run ended")
            // Tear down this run's per-instance state BEFORE finishing the stream: the
            // consumer (SessionController) starts the next turn the moment the stream
            // closes, and start/resume reuse this same actor. Cleaning up first means a
            // follow-up turn can never overlap and clobber the previous run's handle,
            // bearer token, or container reference.
            await teardownRun()
            continuation.finish()
        } catch let timeout as SpawnAttemptTimeoutError {
            // The boundary watchdog cancelled/contained the in-flight exec before it resumed this
            // continuation. Surface the typed phase failure as retryable, never as a thrown terminal
            // backend error (which would lock the composer and hide the retry path).
            spawnStalled = true
            emit(
                .error(
                    AgentError(
                        recoverable: true,
                        message: timeout.description + " The turn did not start; run it again.")),
                nativeType: nil)
            if !sawRunFinished {
                emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
            }
            await approvals.cancelOutstanding(reason: "Container spawn timed out")
            await teardownRun()
            continuation.finish()
        } catch {
            // A SIGINT interrupt (Stop) or a shutdown can abort an in-flight stdout
            // read mid-turn — that's a deliberate stop, not a run failure. Finish the
            // stream cleanly with the right terminal outcome so a conversational
            // session settles to `awaitingInput` (resumable) instead of being thrown
            // as an error, which `SessionController.consume` would turn into a terminal
            // `.error` and lock the composer.
            if interruptRequested || terminating || spawnStalled {
                if !sawRunFinished {
                    let outcome: RunFinished.Outcome =
                        spawnStalled ? .errored
                        : interruptRequested ? .interrupted : .completed
                    emit(.runFinished(RunFinished(outcome: outcome)), nativeType: nil)
                }
                await approvals.cancelOutstanding(reason: "Run interrupted")
                await teardownRun()
                continuation.finish()
            } else if Self.isStdioStartAbort(error) {
                // The container aborted the launch because an agent stdio stream never connected from
                // the guest (vendored containerization patch #6 — atomic stdio-or-abort start). The
                // run never began, so this is transient and safe to retry. Surface it as a
                // *recoverable* error and settle the session as resumable — exactly like a spawn stall
                // — rather than a hard failure that locks the composer.
                emit(
                    .error(AgentError(recoverable: true, message: Self.stdioStartAbortMessage)),
                    nativeType: nil)
                if !sawRunFinished {
                    emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
                }
                await approvals.cancelOutstanding(reason: "Run failed to start")
                await teardownRun()
                continuation.finish()
            } else {
                // A genuine failure still has to release any approval waiter blocked on this
                // run, or its MCP serve task (and the connection it holds) leaks until the
                // whole session shuts down. Deny-resolving it returns the agent's blocked
                // call; the UI side is dismissed independently by the consumer at run end.
                await approvals.cancelOutstanding(reason: "Run failed")
                await teardownRun()
                continuation.finish(throwing: error)
            }
        }
    }

    /// Write the `--mcp-config` document to a private file and return its path, or nil when the run
    /// has nowhere both sides of the container boundary can read (in which case the caller keeps the
    /// document inline, as it always did).
    ///
    /// The document names this run's bearer token and every container-local server's full launch, so
    /// as argv it would be readable by every process on the box. Mode `0600`, in the run's Claude
    /// config home — which a containerized run has bind-mounted at its identical host path
    /// (`SessionController`), so the single path in argv resolves inside the guest too.
    ///
    /// The filename suffix is random, not derived from the token. A path *is* argv, and a directory
    /// listing is readable to anyone who can read the directory, so a token-derived name published
    /// the first 16 characters of the bearer token to exactly the audience the `0600` mode and the
    /// file-instead-of-argv indirection exist to keep it from. The path is remembered on the backend
    /// so `removeMCPConfigFile()` can unlink it without re-deriving the name.
    private func writeMCPConfigFile(
        _ document: String, run: RunSpec
    ) -> String? {
        guard let directory = Self.mcpConfigDirectory(for: run) else { return nil }
        // A fresh random name every write means an earlier document is no longer overwritten in
        // place, so unlink it here rather than leaving it behind until teardown.
        removeMCPConfigFile()
        let suffix = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(16)
            .lowercased()
        let url = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("\(hostData.mcpConfigFilePrefix)\(suffix).json")
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Create it private in the same step that gives it content: writing first and chmod'ing
            // second would leave the token world-readable for the window in between.
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            guard fm.createFile(
                atPath: url.path, contents: Data(document.utf8),
                attributes: [.posixPermissions: 0o600])
            else { return nil }
        } catch {
            return nil
        }
        mcpConfigFilePath = url.path
        return url.path
    }

    // MARK: - A4 step boundaries (ClaudeStepBoundary)

    public nonisolated var supportsStepBoundaries: Bool { stepBoundaries }

    /// Arm a `defer` for the next tool call and wait until the CLI has parked on it and exited.
    /// The run's stream then ends with no `runFinished` (the turn is paused, not over).
    public func pauseAtNextStep() async throws -> AgentStepCheckpoint {
        guard stepBoundaries else {
            throw BackendError.unsupported("Claude step boundaries are off for this backend")
        }
        guard handle != nil, stepTracker != nil, stepPauseWaiter == nil else {
            throw BackendError.notRunning
        }
        return try await withCheckedThrowingContinuation { waiter in
            stepPauseWaiter = waiter
            stepTracker?.pauseArmed = true
        }
    }

    /// One PreToolUse hook call: emit the step events it implies and answer proceed or `defer`.
    private func handleStepHook(_ call: ClaudeStepBoundary.HookCall) -> ClaudeStepBoundary.HookAnswer {
        guard var tracker = stepTracker else { return .proceed }
        // A5: the first hook of a resumed run is the CLI re-firing the deferred call. Continue the
        // step numbering from the checkpoint and, if the worktree moved, rewrite its paths.
        var resumedAnswer: ClaudeStepBoundary.HookAnswer?
        if let plan = stepResume {
            stepResume = nil
            tracker = ClaudeStepBoundary.Tracker(resumingAfter: plan.stepIndex)
            resumedAnswer = plan.hookAnswer(for: call)
        }
        let (events, answer) = tracker.preToolUse(
            call, transcriptLength: ClaudeStepBoundary.fileLength(call.transcriptPath))
        stepTracker = tracker
        for kind in events { emit(kind, nativeType: "PreToolUse") }
        // A pause armed in the meantime still wins: it parks in front of this very call.
        return answer == .deferCall ? answer : (resumedAnswer ?? answer)
    }

    // MARK: - A5 resume at a step checkpoint

    /// Continue the turn a checkpoint paused: `claude -p --resume <id>` with no prompt. See
    /// `ClaudeStepBoundary.ResumePlan` for how the checkpoint maps onto the CLI.
    public nonisolated func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        guard stepBoundaries else {
            return ClaudeStepBoundary.failedStream(
                BackendError.unsupported("Claude step boundaries are off for this backend"))
        }
        let plan: ClaudeStepBoundary.ResumePlan
        do {
            plan = try ClaudeStepBoundary.resumePlan(
                checkpoint: checkpoint, spec: spec,
                transcriptPath: ClaudeStepBoundary.localTranscriptPath(
                    checkpoint: checkpoint, spec: spec))
        } catch {
            return ClaudeStepBoundary.failedStream(error)
        }
        let run = hostData.resumeRun(spec)
        return AsyncThrowingStream { continuation in
            let task = Task {
                await self.runStepResume(plan: plan, run: run, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func runStepResume(
        plan: ClaudeStepBoundary.ResumePlan, run: RunSpec,
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    ) async {
        stepResume = plan
        await runLoop(run: run, resumeArgs: plan.arguments, continuation: continuation)
        stepResume = nil
    }

    /// The turn's `result` line: close the open step, and when the turn ended on our `defer`,
    /// cut the checkpoint and let the CLI exit. Returns true when the run is parked.
    private func settleStepsAtResult(line: String) -> Bool {
        guard var tracker = stepTracker else { return false }
        let length = ClaudeStepBoundary.fileLength(tracker.transcriptPath)
        for kind in tracker.turnEnded(transcriptLength: length) {
            emit(kind, nativeType: "result")
        }
        stepTracker = tracker
        guard ClaudeStepBoundary.deferredToolUse(inResultLine: line) != nil,
            let sessionID, let run = stepRun,
            let checkpoint = tracker.checkpoint(
                sessionID: sessionID, fallbackBackendSessionID: backendSessionID, run: run,
                createdAt: configuration.now())
        else { return false }
        stepCheckpoint = checkpoint
        // With stdin held open the CLI emits the deferred result but does not exit (F4).
        handle?.closeStdin()
        return true
    }

    /// Run teardown: hand the waiter its checkpoint (or `notRunning` when the turn ended before a
    /// boundary) and drop the run's step state and hook settings file.
    private func settleStepPause() {
        if let waiter = stepPauseWaiter {
            stepPauseWaiter = nil
            if let stepCheckpoint {
                waiter.resume(returning: stepCheckpoint)
            } else {
                waiter.resume(throwing: BackendError.notRunning)
            }
        }
        stepTracker = nil
        stepRun = nil
        stepCheckpoint = nil
        if let path = stepHookSettingsFilePath {
            stepHookSettingsFilePath = nil
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Write the hook-bearing `--settings` document `0600` next to the MCP config, where the CLI
    /// (host or container) can read it. Nil when there is no such place.
    private func writeStepHookSettingsFile(_ document: String, run: RunSpec) -> String? {
        guard let directory = Self.mcpConfigDirectory(for: run) else { return nil }
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
            .lowercased()
        let url = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("\(hostData.stepHookFilePrefix)\(suffix).json")
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(
                atPath: url.path, contents: Data(document.utf8),
                attributes: [.posixPermissions: 0o600])
            else { return nil }
        } catch {
            return nil
        }
        stepHookSettingsFilePath = url.path
        return url.path
    }

    /// Unlink the document written above. Idempotent — every teardown path runs it, including the
    /// failure paths that never got as far as writing one.
    private func removeMCPConfigFile() {
        guard let path = mcpConfigFilePath else { return }
        mcpConfigFilePath = nil
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The directory the document goes in. `extraEnv` first because it is merged last at spawn and
    /// therefore wins; then the container spec's own config home / `$HOME`, both of which
    /// `SessionController` points at a bind mount with an identical host and guest path. A
    /// containerized run that named neither gets nil: any host path the host picked would be
    /// invisible to the agent, and an unopenable `--mcp-config` is worse than an inline one.
    private static func mcpConfigDirectory(for run: RunSpec) -> String? {
        let named = [
            run.extraEnv["CLAUDE_CONFIG_DIR"],
            run.container?.env["CLAUDE_CONFIG_DIR"],
            run.container?.env["HOME"],
        ].compactMap { $0 }.first { !$0.isEmpty }
        if let named { return named }
        guard run.container == nil else { return nil }
        let hostConfigDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
        if let hostConfigDir, !hostConfigDir.isEmpty { return hostConfigDir }
        return NSHomeDirectory()
    }

    /// Release everything the just-finished run held: the approval-server bearer token,
    /// the sandbox container (so its idle timer can arm), and the process handle.
    private func teardownRun() async {
        spawnAttempt?.release()
        spawnAttempt = nil
        // Detach first, as the registration was dropped first: no restart outcome reaches a run
        // that is tearing down.
        let attachment = runAttachment
        containerTurnActivityPublisher = nil
        runAttachment = nil
        if let workspaces = runWorkspaces, let workspace = runWorkspace, let attachment {
            await workspaces.detachRun(workspace, attachment: attachment)
        }
        if let endpoint = leasedEndpoint, let lease = activeLease {
            // Release only this run's lease: its token is unregistered (which cancels the in-flight
            // handlers and cascades into the bridged namespace), and a shared control-container server
            // keeps serving the other sessions in the box. A server the lease created is stopped.
            await endpoint.release(lease)
            activeLease = nil
        }
        serverToken = nil
        // The MCP launch document is this run's: it names the run's bearer token, so it must not
        // outlive the token that was just retired.
        removeMCPConfigFile()
        settleStepPause()
        if let workspaces = runWorkspaces, let workspace = runWorkspace {
            await workspaces.release(workspace, attachment: attachment)
        }
        runWorkspace = nil
        runWorkspaces = nil
        activeContainerName = nil
        self.handle = nil
    }

    /// Manager-owned emergency replacement settles through the same provider event surface as a
    /// spawn watchdog. The guard makes delivery idempotent against a concurrently settling run.
    private func deliverWorkspaceRunLoss(_ loss: WorkspaceRunLoss) {
        guard loss.attachment == runAttachment, loss.isCurrent(),
              !sawRunFinished,
              !interruptRequested, !terminating, !spawnStalled
        else { return }
        spawnStalled = true
        handle?.sendSignal(SIGKILL)
        handle?.forceCloseStreams()
        emit(
            .error(AgentError(recoverable: true, message: loss.message)),
            nativeType: nil)
        sawRunFinished = true
        emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
    }

    /// Typed macOS phase watchdog. Containment and retryable error delivery happen before the
    /// timeout event and before any best-effort status/control-plane diagnostic.
    private func reportStalledSpawnIfSilent(
        attempt: SpawnAttempt, timeout: SpawnAttemptTimeoutError, stderrTail: StderrTail
    ) async {
        guard let currentAttempt = spawnAttempt, currentAttempt === attempt, !sawFirstOutput,
            !sawRunFinished, !interruptRequested, !terminating, let handle
        else { return }
        spawnStalled = true
        handle.sendSignal(SIGKILL)
        handle.forceCloseStreams()

        var message = timeout.description + " The turn did not start; run it again."
        let tail = stderrTail.joined()
        if !tail.isEmpty { message += "\n\nLast container stderr:\n\(tail)" }
        emit(.error(AgentError(recoverable: true, message: message)), nativeType: nil)
        if !sawRunFinished {
            sawRunFinished = true
            emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
        }
        await SpawnAttemptPhaseTimeoutEvents.shared.publish(attempt.event(for: timeout))
        scheduleSpawnDiagnosticsAfterSettlement()
    }

    /// Compatibility watchdog for container engines which do not yet expose spawn phases. Its
    /// ordering is the same invariant: contain, deliver the real retryable error, then diagnose.
    private func reportStalledSpawnIfSilent(stderrTail: StderrTail) async {
        guard !sawFirstOutput, !sawRunFinished, !interruptRequested, !terminating,
            let handle
        else { return }
        spawnStalled = true
        handle.sendSignal(SIGKILL)
        handle.forceCloseStreams()
        var message =
            "The agent started inside the container but produced no output within "
            + "\(Self.firstOutputTimeoutNanos / 1_000_000_000)s."
        let tail = stderrTail.joined()
        if !tail.isEmpty { message += "\n\nLast container stderr:\n\(tail)" }
        message += " This is usually transient; run the turn again."
        emit(.error(AgentError(recoverable: true, message: message)), nativeType: nil)
        if !sawRunFinished {
            sawRunFinished = true
            emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
        }
        scheduleSpawnDiagnosticsAfterSettlement()
    }

    /// Diagnostics intentionally run out of band after the affected run has its visible error and
    /// closed streams. A wedged statistics/probe path can no longer delay containment or settlement.
    private func scheduleSpawnDiagnosticsAfterSettlement() {
        // Post-mortem and recovery go through the run's workspace port (A2 P9 prep), which answers
        // by workspace identity, so the out-of-band task still works after the run released it.
        guard let name = activeContainerName, let workspaces = runWorkspaces,
            let workspace = runWorkspace
        else { return }
        let log = backendHost.log
        Task {
            guard let postMortem = await workspaces.diagnoseAbnormalExit(workspace) else { return }
            var controlPlaneDead = false
            if !postMortem.running {
                log.error("spawn diagnostic container=\(name) runtime_not_tracking=true")
            } else if postMortem.probeUnanswered {
                controlPlaneDead = true
                log.error("spawn diagnostic container=\(name) statistics_unanswered=true")
            } else {
                switch await workspaces.probeControlPlane(workspace) {
                case nil:
                    log.error("spawn diagnostic container=\(name) control=probe_failed detail=no probe")
                case .responsive:
                    log.info("spawn diagnostic container=\(name) control=responsive")
                case .bridgeUnreachable(let detail):
                    controlPlaneDead = true
                    log.error(
                        "spawn diagnostic container=\(name) control=bridge_unreachable detail=\(detail)")
                case .unresponsive:
                    controlPlaneDead = true
                    log.error("spawn diagnostic container=\(name) control=unresponsive")
                case .probeFailed(let why):
                    log.error("spawn diagnostic container=\(name) control=probe_failed detail=\(why)")
                }
            }
            if controlPlaneDead {
                await workspaces.requestRecovery(workspace, .controlPlane)
            }
        }
    }

    /// Whether a stderr line is the `claude -p` background-wait cutoff warning
    /// (`ClaudeCommandLine.isBackgroundWaitCutoff`). See ``printBackgroundWaitEnv``.
    public static func isBackgroundWaitCutoff(_ line: String) -> Bool {
        ClaudeCommandLine.isBackgroundWaitCutoff(line)
    }

    /// User-facing copy for a launch aborted because the agent's stdio channel never established (the
    /// vendored containerization atomic stdio-or-abort start). The run never began, so it's retryable.
    static let stdioStartAbortMessage =
        "The container couldn't establish the agent's I/O channel, so the turn didn't start. "
        + "This is usually transient — run the turn again."

    /// Whether `error` is the container's atomic stdio-or-abort launch failure (vendored
    /// containerization patch #6). Matched on the stable sentinel phrase the framework throws
    /// ("stream never connected from the guest") — keep the two in lockstep if either is reworded.
    static func isStdioStartAbort(_ error: Error) -> Bool {
        String(describing: error).contains("stream never connected from the guest")
    }

    /// Surface the `claude -p` background-wait cutoff as a *recoverable* error in the transcript: the
    /// CLI stopped waiting on still-running background subagents/tasks and killed them, so their work
    /// never made it into this turn. Recoverable (the session stays resumable) and lifecycle-neutral —
    /// like ``reportStalledSpawnIfSilent(stderrTail:)``, the sibling out-of-band surfacing helper.
    /// Should be unreachable while we pin the ceiling to 0 (wait indefinitely); it exists so a finite
    /// ``RunSpec/extraEnv`` override — or a future CLI default — can't drop the work without a trace.
    /// Emitted at most once per run.
    private func reportBackgroundWaitCutoff() {
        guard !reportedBackgroundWaitCutoff else { return }
        reportedBackgroundWaitCutoff = true
        emit(
            .error(
                AgentError(
                    recoverable: true,
                    message:
                        "A background subagent or task was still running when this turn ended, and "
                        + "Claude stopped waiting for it — so its work was not incorporated into this "
                        + "turn. Re-run the turn (or raise CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS) to let "
                        + "long-running subagents finish.")),
            nativeType: nil)
    }

    // MARK: - Approval bridge

    private func handleApprovalCall(_ call: PermissionPromptCall) async -> PermissionPromptReply {
        // The control request reached the host, so transport progress occurred. Its handler may
        // legitimately wait for a human, and the approved tool may itself be quiet for a long time,
        // so output silence is not leaseable again until a decoded tool result reopens the model.
        containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
        // Provider-native asynchronous tools feed a synthetic task notification back into the
        // still-open `claude -p` process. If the model has already delivered what reads as its final
        // answer, that late notification starts another model pass and makes the session appear to
        // restart by itself. The host has an explicit, lifecycle-aware cross-turn mechanism (its
        // monitor tool) for work that genuinely needs to wake a later turn; keep the provider's
        // implicit callbacks out of the single-shot turn altogether. This must run before cached
        // always-rules / Auto, so neither can re-enable the incompatible path.
        if ClaudeCommandLine.isNativeBackgroundCallback(toolName: call.toolName, input: call.input) {
            return .deny(message: hostData.backgroundCallbackDenial)
        }

        // Block the provider-native `Monitor` tool. It can't work under a single-shot turn model:
        // each turn is one foreground `claude -p` process that exits at end of turn, so there is no
        // harness loop to re-invoke the agent when a monitor fires — and because the print
        // background-wait ceiling is pinned to "wait indefinitely", a *persistent* native monitor
        // would hang the turn forever at wind-down. Steer to the host's monitor tool, whose watch
        // the host owns across turns and delivers as fresh turns. Fall back to foreground-wait
        // guidance if the replacement isn't wired for this session.
        if call.toolName == "Monitor" {
            if await monitorSinkWired() {
                return .deny(message: hostData.monitorDenial)
            }
            return .deny(message: hostData.monitorDenialWithoutSink)
        }

        if blockNativeSubagentSpawns, call.toolName == "Task" || call.toolName == "Agent" {
            return .deny(message: hostData.subagentSpawnDenial)
        }

        // Project-scope guard (docs/PROJECT_MISROUTE.md): the first touch of a file belonging to a
        // *different* project of the host means the prompt was almost certainly typed in the wrong
        // project. The host raises its card and holds this call until the user answers — ahead of
        // the locks, the always-rule cache and auto-approve, so nothing can wave it through. A
        // refusal back means "restart elsewhere": refuse the call. It fires on reads too, which is
        // what makes the pause land before any edit.
        if let denial = await scopeDenial(call) {
            return .deny(message: denial)
        }

        // Raw-shell writes take real locks instead of being refused (docs/HYDRASHELL.md §5.2). A shell
        // command that authors a workspace file (`echo … > f`, `cat > f`, `sed -i`, `tee`) used to
        // be denied outright, because it emits no `fileChange` and so skipped the conflict lock and
        // the per-edit trunk commit. Now the paths it writes are named up front and arbitrated
        // exactly like an `Edit`'s — contention queues the command, a defer/cancel denies it — and
        // hydrashell reports the write afterwards so it lands in the trunk like any other edit. Only a
        // target too dynamic to name (a `patch`, a glob, an unexpanded `$VAR`) is still refused.
        // Runs ahead of the always-rule cache and the auto-approve blanket so neither an "allow
        // always" rule nor auto mode can slip an *unlocked* mutation through.
        if call.toolName == "Bash", let command = call.input["command"]?.stringValue {
            // Without a gate (tests / early startup) there is no lock to take, so the host's
            // unlockable-target refusal is all that's left — it is a rule about the command, not
            // about contention, and must not fail open with the arbitration.
            let clearance: EditClearance
            if let editGate {
                clearance = await editGate.clearShellWrites(
                    session: sessionID ?? SessionID(rawValue: "unknown"), command: command,
                    workdir: agentShellWorkdir, toolCallID: call.toolUseID)
            } else if let reason = backendHost.policy.shellWriteDenialWithoutGate(command) {
                clearance = .deny(reason: reason)
            } else {
                clearance = .clear
            }
            if let reason = clearance.agentRefusal { return .deny(message: reason) }
        }

        // Conflict pre-check (internal project management): edit-class tools are routed here
        // even in auto mode. Before the edit lands, ask the host whether the target file
        // overlaps another active agent's work. Runs ahead of the always-rule cache so an
        // "always allow" rule can't slip a conflicting edit past.
        let editPaths = GenericRiskClassifier.editedPaths(toolName: call.toolName, input: call.input)
        if let editGate, !editPaths.isEmpty {
            // Arbitrate EVERY edit-class call so each touched file acquires its own lock — not
            // just the first edit of the turn. (A prior per-turn `conflictOverridden` latch
            // suppressed arbitration after the first grant, leaving every later file unlocked
            // and free for a parallel session to edit, which surfaced as merge conflicts.)
            // Re-arbitrating is cheap: a file this session already holds re-grants instantly via
            // the lock manager's fast path, and a contended file correctly blocks.
            //
            // The port maps the arbitration outcome to the agent-facing refusal. A refusal that
            // carries its own notice states a specific reason (a worker reaching outside its
            // assigned file scope, LOCKING §11.3; an update-on-grant merge conflict, §4.5) and
            // beats the generic contention text. Neither generic refusal tells the agent to *stop*:
            // real contention never reaches here (`acquire` parks the call until the holder's work
            // lands), so they fire only on a user's own decision, and a "stop now" is a directive the
            // agent obeys literally. A granted lock whose update-on-grant pulled a parent change
            // into a targeted file blocks THIS edit once with the re-ground notice (LOCKING §4.5);
            // the lock is held, so the retry re-grants instantly and proceeds.
            let clearance = await editGate.clearEdit(
                session: sessionID ?? SessionID(rawValue: "unknown"), task: "", files: editPaths,
                toolCallID: call.toolUseID)
            if let reason = clearance.agentRefusal { return .deny(message: reason) }
        }

        // `AskUserQuestion` and `ExitPlanMode` collect deliberate user decisions rather than
        // merely gating an action. The former needs choices folded into `updatedInput`; the latter
        // must let the user accept, reject, or return revision feedback. A shell command that
        // commits, pushes, or posts to GitHub joins them: it signs the user's name to something
        // others read. None of the three may be answered by an old "allow always" rule or by Auto
        // mode.
        let policy = backendHost.approvalPolicy
        let requiresExplicitUserDecision = backendHost.policy.requiresExplicitUserDecision(
            toolName: call.toolName, input: call.input, fallback: policy)

        // Always-rule short-circuit: auto-answer without surfacing (RUNTIME §5).
        if !requiresExplicitUserDecision,
            let cached = await approvals.cachedDecision(toolName: call.toolName, input: call.input)
        {
            return ClaudeDecisionMapping.reply(for: cached.decision, originalInput: call.input)
        }

        // The host-managed Auto uses the same risk policy as Codex and ACP. Destructive, unknown,
        // and user-input-collection calls still surface explicitly.
        if AgentHostPolicy.shouldAutoApprove(
            autoApprove: autoApprove,
            risk: policy.risk(toolName: call.toolName, input: call.input),
            requiresExplicitUserDecision: requiresExplicitUserDecision)
        {
            return ClaudeDecisionMapping.reply(for: .allow(), originalInput: call.input)
        }

        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: call.toolUseID,
            toolName: call.toolName,
            input: call.input,
            title: policy.title(toolName: call.toolName, input: call.input),
            risk: policy.risk(toolName: call.toolName, input: call.input),
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        if case .cancelRun = resolved.decision {
            interruptRequested = true
            handle?.sendSignal(SIGINT)
        }
        return ClaudeDecisionMapping.reply(for: resolved.decision, originalInput: call.input)
    }

    /// Ask the host whether this call reaches outside the session's project — the project-scope
    /// guard (docs/PROJECT_MISROUTE.md). Named tools hand over their path arguments directly; Bash
    /// hands over the command, whose pipeline the host reads rather than guessing at an argument
    /// name. Fail-open: no guard, no session, or nothing named → `nil`.
    private func scopeDenial(_ call: PermissionPromptCall) async -> String? {
        guard let scopeDenial = backendHost.policy.scopeDenial, let sessionID else { return nil }
        if call.toolName == "Bash", let command = call.input["command"]?.stringValue {
            return await scopeDenial(sessionID, .command(command, workdir: agentShellWorkdir))
        }
        let paths = GenericRiskClassifier.referencedPaths(toolName: call.toolName, input: call.input)
        return await scopeDenial(sessionID, .paths(paths))
    }

    // MARK: - Host exec bridge (HOST_EXEC)

    /// The interrupt half of the shared approval flow, as Claude itself performs it.
    private func interruptForBridgedCancel() {
        interruptRequested = true
        handle?.sendSignal(SIGINT)
    }

    /// Records the run's host `cwd` onto a call of the host's command tool (`toolName`), so the
    /// transcript's in-chat host card resolves `$PWD`-style substitutions to the exact directory the
    /// command ran in — the same value the approval card uses (the agent's raw tool call carries only
    /// `command`/`reason`). A no-op for every other event/tool, when the tool isn't exposed
    /// (`workdir == nil`) or named, or when a `cwd` is already present — so it's idempotent across the
    /// started/completed pair for one call.
    public static func recordingHostExecCwd(
        _ kind: AgentEvent.Kind, workdir: String?, toolName: String?
    ) -> AgentEvent.Kind {
        guard let workdir, let toolName else { return kind }
        func enrich(_ call: ToolCall) -> ToolCall {
            guard call.name == toolName,
                  var fields = call.input.objectValue, fields["cwd"] == nil
            else { return call }
            fields["cwd"] = .string(workdir)
            return ToolCall(
                toolCallID: call.toolCallID, name: call.name,
                input: .object(fields), parentToolCallID: call.parentToolCallID)
        }
        switch kind {
        case .toolCallStarted(let call): return .toolCallStarted(enrich(call))
        case .toolCallCompleted(let call): return .toolCallCompleted(enrich(call))
        default: return kind
        }
    }

    // MARK: - Helpers

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        platformEventPort.emit(kind, nativeType: nativeType, at: configuration.now())
    }
    /// NDJSON user-message envelope (`ClaudeCommandLine.userMessageLine`). Attachments normally
    /// arrive already materialized by `AppStore.materializeRemoteAttachments`.
    public static func userMessageLine(for input: AgentInput) -> Data {
        ClaudeCommandLine.userMessageLine(for: input)
    }

    private func makeCaptureFile() throws -> CaptureFile? {
        guard let directory = configuration.captureDirectory else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try CaptureFile(url: directory.appendingPathComponent("native.ndjson"))
    }
}

/// Ring of recent stderr lines, kept for the synthesized error message when the
/// CLI exits abnormally.
private final class StderrTail: @unchecked Sendable {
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

private final class CaptureFile: @unchecked Sendable {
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
