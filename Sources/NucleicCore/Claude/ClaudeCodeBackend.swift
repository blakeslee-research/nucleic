import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif

private let containerSpawnLog = Logger(subsystem: "com.nucleic", category: "container.spawn")

/// What `ClaudeCodeBackend.registerNucleicTools` did with a run's bridged MCP servers.
///
/// A bridged server is only reachable because a registration put it on a virtual path of the
/// approval server. When that registration cannot happen, advertising the server anyway gives the
/// agent a tool surface where every call 404s, so every harness reads `skipped` and leaves those
/// servers out of its config and its pre-allow list.
struct MCPBridgedRegistration: Sendable {
    /// Servers now reachable under this run's token.
    var registered: [MCPBridgedServer] = []
    /// Servers the run asked for that could not be wired up.
    var skipped: [MCPBridgedServer] = []
    /// Why, in a fragment that reads inside a parenthetical.
    var reason: String?

    var skippedNames: Set<String> { Set(skipped.map(\.name)) }

    /// `spec` with the unreachable servers removed, so one expression covers "don't advertise it".
    func advertised(in spec: MCPLaunchSpec?) -> MCPLaunchSpec? {
        guard var spec, !skipped.isEmpty else { return spec }
        let unreachable = skippedNames
        spec.bridged.removeAll { unreachable.contains($0.name) }
        return spec
    }
}

extension MCPContainerServer {
    /// The per-server harness variable prefix secrets travel under. Per-server rather than global so
    /// two servers that both want `API_KEY` cannot collide in one harness environment; uppercased
    /// with every non-alphanumeric folded to `_` so the name is a portable shell identifier.
    ///
    /// Folding alone is not enough to keep the prefixes distinct — `github-api` and `github_api`
    /// fold to the same thing, and so do `A-B` and `A_B` — so the prefix ends in a short hash of the
    /// *unfolded* name. Two differently-named servers therefore never share a holder variable, which
    /// is what would otherwise let one server's secret be handed to the other's command.
    var harnessSecretEnvPrefix: String {
        let folded = name.uppercased().unicodeScalars.map { scalar -> Character in
            let isAlphanumeric = (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
            return isAlphanumeric ? Character(scalar) : "_"
        }
        return "NUCLEIC_MCP_SECRET_\(String(folded))_\(MCPContainerServer.shortHash(of: name))"
    }

    /// ``shellLaunch(secretEnvPrefix:)`` under that prefix — the one call every harness makes, so
    /// the prefix rule lives in exactly one place.
    func harnessLaunch() -> (command: String, args: [String], harnessEnv: [String: String]) {
        shellLaunch(secretEnvPrefix: harnessSecretEnvPrefix)
    }
}

enum SpawnAttemptPhase: String, Sendable, CaseIterable {
    case reserving, dialing, creating, connectingStdio, starting, awaitingInit, running

    var backendDeadlineNanos: UInt64? {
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

struct SpawnAttemptTimeoutError: Error, Sendable, CustomStringConvertible {
    let attemptID: UUID
    let containerName: String
    let generation: UInt64?
    let phase: SpawnAttemptPhase
    let elapsedNanos: UInt64

    var description: String {
        "Container agent spawn timed out in phase \(phase.rawValue) after "
            + String(format: "%.1f", Double(elapsedNanos) / 1_000_000_000) + "s."
    }
}

/// Phase-timeout event surface for D4's "two attempts / same generation / 30 seconds" quorum.
struct SpawnAttemptPhaseTimeoutEvent: Sendable {
    let attemptID: UUID
    let containerName: String
    let generation: UInt64?
    let phase: SpawnAttemptPhase
    let elapsedNanos: UInt64
    let occurredAt: Date
}

actor SpawnAttemptPhaseTimeoutEvents {
    static let shared = SpawnAttemptPhaseTimeoutEvents()
    private var subscribers: [UUID: AsyncStream<SpawnAttemptPhaseTimeoutEvent>.Continuation] = [:]

    func stream() -> AsyncStream<SpawnAttemptPhaseTimeoutEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SpawnAttemptPhaseTimeoutEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64))
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    func publish(_ event: SpawnAttemptPhaseTimeoutEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}

/// Thread-safe per-turn liveness record. Raw stdio callbacks arrive outside the backend actor while
/// decoded/control milestones arrive on it, so this publisher owns the small synchronized record
/// and an independent monotonic lease timer. It reports only exhaustion/resumption edges to the
/// manager; high-volume byte and decoder timestamps stay local until needed for diagnosis.
#if os(macOS)
final class ContainerTurnActivityPublisher: @unchecked Sendable {
    // D2's initial expected-activity lease and inexpensive observation cadence, both tunable here.
    static let expectedActivityIdleLeaseNanos: UInt64 = 90_000_000_000
    static let leaseCheckIntervalNanos: UInt64 = 1_000_000_000

    private struct State {
        var rawOutputAtNanos: UInt64?
        var decodedEventAtNanos: UInt64?
        var pendingControlAtNanos: UInt64?
        var modelStreamOpenAtNanos: UInt64?
        var lastEvent: ContainerTurnActivityKind?
        var expectedActivity: ContainerTurnActivityKind?
        var silenceOnsetNanos: UInt64?
        var activityEpoch: UInt64 = 0
        var exhausted = false
        var stopped = false
    }

    private let lock = NSLock()
    private var state = State()
    private var leaseTask: Task<Void, Never>?
    private let manager: ContainerManager
    private let registration: ContainerAttachedRunRegistration

    init(manager: ContainerManager, registration: ContainerAttachedRunRegistration) {
        self.manager = manager
        self.registration = registration
    }

    func start() {
        lock.lock()
        guard leaseTask == nil, !state.stopped else { lock.unlock(); return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.monitorLease()
        }
        leaseTask = task
        lock.unlock()
    }

    /// Publish one timestamp and optionally begin/end an expectation. Ordinary raw/decoded progress
    /// renews an already-open lease; declaring an expectation starts its silence onset at this event.
    func publish(
        _ kind: ContainerTurnActivityKind,
        at nanos: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectsActivity: Bool? = nil
    ) {
        lock.lock()
        guard !state.stopped else { lock.unlock(); return }
        let latest = [
            state.rawOutputAtNanos, state.decodedEventAtNanos,
            state.pendingControlAtNanos, state.modelStreamOpenAtNanos,
        ].compactMap { $0 }.max()
        if let latest, nanos < latest { lock.unlock(); return }
        state.activityEpoch &+= 1
        let activityEpoch = state.activityEpoch
        let wasExhausted = state.exhausted
        switch kind {
        case .rawOutput: state.rawOutputAtNanos = nanos
        case .decodedEvent: state.decodedEventAtNanos = nanos
        case .pendingControl: state.pendingControlAtNanos = nanos
        case .modelStreamOpen: state.modelStreamOpenAtNanos = nanos
        }
        state.lastEvent = kind
        if let expectsActivity {
            state.expectedActivity = expectsActivity ? kind : nil
            state.silenceOnsetNanos = expectsActivity ? nanos : nil
            state.exhausted = false
        } else if state.expectedActivity != nil {
            state.silenceOnsetNanos = nanos
            state.exhausted = false
        }
        let resumed = wasExhausted && !state.exhausted
        lock.unlock()

        if resumed {
            Task { [manager, registration] in
                await manager.expectedActivityLeaseResumed(
                    registration, activityEpoch: activityEpoch)
            }
        }
    }

    func stop() {
        lock.lock()
        state.stopped = true
        let task = leaseTask
        leaseTask = nil
        lock.unlock()
        task?.cancel()
    }

    private func monitorLease() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.leaseCheckIntervalNanos)
            guard !Task.isCancelled else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            guard let record = claimExhaustion(at: now) else { continue }
            await manager.expectedActivityLeaseExhausted(
                registration: registration, activity: record,
                isCurrentEpoch: { [weak self] in
                    self?.isCurrentExhaustion(record.activityEpoch) == true
                })
        }
    }

    /// Keep `NSLock` use out of the async monitor body (Swift 6 forbids direct lock/unlock calls
    /// from async contexts) while retaining a synchronous, non-suspending claim operation.
    private func claimExhaustion(at now: UInt64) -> ContainerTurnActivityRecord? {
        lock.lock(); defer { lock.unlock() }
        guard !state.stopped, !state.exhausted, let expected = state.expectedActivity,
              let onset = state.silenceOnsetNanos,
              now >= onset, now - onset >= Self.expectedActivityIdleLeaseNanos,
              let lastEvent = state.lastEvent
        else { return nil }
        state.exhausted = true
        return ContainerTurnActivityRecord(
            activityEpoch: state.activityEpoch,
            rawOutputAtNanos: state.rawOutputAtNanos,
            decodedEventAtNanos: state.decodedEventAtNanos,
            pendingControlAtNanos: state.pendingControlAtNanos,
            modelStreamOpenAtNanos: state.modelStreamOpenAtNanos,
            lastEvent: lastEvent,
            expectedActivity: expected,
            silenceOnsetNanos: onset,
            leaseExhaustedAtNanos: now)
    }

    func isCurrentExhaustion(_ activityEpoch: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !state.stopped && state.exhausted && state.activityEpoch == activityEpoch
    }
}
#endif

/// Env-carried reporting seam through the existing ContainerManager/SandboxEngine signature.
/// ContainerEngine consumes and strips this key before constructing the child's environment.
final class ContainerSpawnPhaseHooks: @unchecked Sendable {
    static let shared = ContainerSpawnPhaseHooks()
    static let environmentKey = "NUCLEIC_INTERNAL_SPAWN_ATTEMPT_ID"
    typealias Observer = @Sendable (SpawnAttemptPhase, UInt64?) -> Void

    private let lock = NSLock()
    private var observers: [String: Observer] = [:]

    func install(id: UUID, observer: @escaping Observer) {
        lock.lock(); observers[id.uuidString] = observer; lock.unlock()
    }
    func remove(id: UUID) {
        lock.lock(); observers.removeValue(forKey: id.uuidString); lock.unlock()
    }
    func report(id: String?, phase: SpawnAttemptPhase, generation: UInt64?) {
        guard let id else { return }
        lock.lock(); let observer = observers[id]; lock.unlock()
        observer?(phase, generation)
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
    private var generation: UInt64?
    private var phase: SpawnAttemptPhase = .reserving
    private var phaseStartedNanos = DispatchTime.now().uptimeNanoseconds
    private var processHandle: (any ProcessHandle)?
    private var pid: Int32?
    private var firstOutput = false
    private var boundaryPending = true
    private var released = false

    init(containerName: String) {
        self.containerName = containerName
        log(phase: .reserving, ageNanos: 0, generation: nil, pid: nil, firstOutput: false)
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
        containerSpawnLog.info(
            "spawn attempt=\(self.id.uuidString, privacy: .public) reservation=\(self.reservationID, privacy: .public) container=\(self.containerName, privacy: .public) generation=\(generationText, privacy: .public) phase=\(phase.rawValue, privacy: .public) age_ms=\(ageNanos / 1_000_000, privacy: .public) pid=\(pidText, privacy: .public) first_output=\(firstOutput, privacy: .public)\(suffix, privacy: .public)")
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
public actor ClaudeCodeBackend: AgentBackend {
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
        /// Cloudflare/Stripe/etc. plugin tools — undesirable for a hermetic Nucleic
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
        /// `stepStarted`/`stepCompleted`, and honor `pauseAtNextStep()`. Off by default: the
        /// mechanism is CLI-version coupled and B2 turns it on after a real-CLI end-to-end.
        public var stepBoundaries: Bool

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
            stepBoundaries: Bool = false
        ) {
            self.stepBoundaries = stepBoundaries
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
    ///   server's in-flight handler tasks — most importantly parked/running `nucleic_worker`
    ///   spawns, which would otherwise hold Orchestra worker slots for a dead supervisor.
    ///
    /// * `MCP_TIMEOUT` — the initial server *connection/handshake*, which involves no human. Pinning
    ///   it as high as the tool timeout meant an unreachable approval server would wedge startup for
    ///   ~24.8 days instead of failing fast, so it's bounded to a generous-but-finite 60s. The
    ///   approval server is in-process and already listening before the child execs, so a real
    ///   connection completes in milliseconds; 60s only ever bounds a genuine failure.
    ///
    /// An explicit `RunSpec.extraEnv` still wins.
    static let mcpTimeoutEnv: [String: String] = [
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
    /// Nucleic closes stdin on every turn (``Configuration/closeStdinAfterPrompt``), which is the
    /// `inputClosed` state that arms that wind-down, and its Orchestra fan-out parents routinely spawn
    /// subagents that run far longer than 10 minutes. So we pin this to `0` (wait indefinitely) — the
    /// value the CLI's own message recommends. A runaway subagent is instead bounded by the user's Stop
    /// (SIGINT→SIGKILL) and the container idle timeout, mirroring how `MCP_TOOL_TIMEOUT` above is pinned
    /// to Node's max for the human-in-the-loop calls that suspend just as long. An explicit
    /// ``RunSpec/extraEnv`` still wins (merged after, at both spawn sites).
    static let printBackgroundWaitEnv: [String: String] = [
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
    static let mcpToolIdleTimeoutEnv: [String: String] = [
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
    static let bashTimeoutEnv: [String: String] = [
        "BASH_DEFAULT_TIMEOUT_MS": "270000",
        "BASH_MAX_TIMEOUT_MS": "270000",
    ]

    /// Claude Code 2.1.236 introduced an undocumented, server-configured "batching reminder" which
    /// it injects into the model context immediately after a tool-result message. For Fable, the
    /// server-provided text begins "First privately list …"; Fable's own safeguard then rejects the
    /// next request as `reasoning_extraction`. Orchestra makes this especially visible because each
    /// `nucleic_supervise` response is a tool result, but neither Orchestra's prompt nor the tool
    /// payload contains that instruction — the CLI adds it after receiving the payload.
    ///
    /// In Claude Code 2.1.236+ (verified through 2.1.241), the resolver treats `0` as an explicit
    /// boolean-false override and returns no reminder. Keep this value non-empty: an earlier empty
    /// override was present in Nucleic's launch dictionary but was not reliable across real container
    /// process launches, and a fresh Fable session consequently received the reminder again. Pin the
    /// non-empty override on every Nucleic-launched Claude process so a server-side client-data
    /// assignment cannot inject an instruction that the selected model refuses. This preserves the
    /// requested Fable model; it is not fallback routing. An explicit ``RunSpec/extraEnv`` still wins
    /// for diagnostics.
    static let batchingReminderEnv: [String: String] = [
        "CLAUDE_CODE_TOASTY_THIMBLE": "0",
    ]

    /// The full environment pinned onto every spawned `claude` (host spawn or container exec): the MCP
    /// timeouts (connection, tool wall-clock, and tool idle), the background-wait ceiling, and the Bash
    /// tool timeout, plus the suppression for Claude Code's conflicting post-tool batching reminder.
    /// Both spawn sites start from this and then merge ``RunSpec/extraEnv`` (and, host-side, the
    /// Managed Git env) on top, so a per-run override wins.
    static var pinnedChildEnv: [String: String] {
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
    static let firstOutputTimeoutNanos: UInt64 = 60 * 1_000_000_000

    private let configuration: Configuration
    private let processHost: ProcessHost
    /// The per-backend approval server — used for host runs and per-session sandbox containers.
    /// Shared-control-container runs use the registry's container-scoped server instead (resolved
    /// per run into ``runServer``).
    private let approvalServer: MCPApprovalServer
    /// Vends the shared, token-multiplexed server for a Nucleic Control container, so every session
    /// in that shared box reaches us at the container's single relayed control socket. `nil` (tests,
    /// host-only setups) → always use ``approvalServer``.
    private let approvalServerRegistry: ApprovalServerRegistry?
    /// The approval server the current run uses (the shared one for a control container, else
    /// ``approvalServer``). Set at run start; teardown/shutdown unregister this run's token from it.
    private var runServer: MCPApprovalServer?
    /// The server to act on for this run's token lifecycle (the resolved run server, or the
    /// per-backend default before/after a run).
    private var activeServer: MCPApprovalServer { runServer ?? approvalServer }
    public let approvals: ApprovalCoordinator
    /// Optional sandbox orchestrator. `nil` → always spawn on the host (default). When a
    /// `RunSpec.container` is present and this is set, the run executes inside the container.
    private let containerManager: ContainerManager?
    /// Optional macOS-VM orchestrator. When set and `RunSpec.allowMacVMExec` is on, the `mac_vm_exec`
    /// tool is exposed so the agent runs Mac-only work in this session's own isolated macOS VM (see
    /// docs/MACOS_VM.md). `nil` (tests / no service) → the tool is never advertised.
    private let macVMManager: MacVMManager?
    /// Optional conflict coordinator used by the edit gate (internal project management).
    private let conflictCoordinator: ConflictCoordinator?
    /// The composed runtime host this backend was constructed with (platform plan A2). `nil` in
    /// tests and the spike. The edit gate is reached through its port when present.
    private let host: (any HydrangeaRuntimeHost)?
    /// The lock system as the SDK port: the host's gate when a host is threaded, else the coordinator
    /// wired at init (which conforms to the port itself).
    private var editGate: (any HydrangeaEditGatePort)? {
        resolveBackendEditGate(host: host, coordinator: conflictCoordinator)
    }
    /// Optional provider for Nucleic's mediated Claude subscription access token, refreshed on
    /// demand. A HOST-run turn (no container) would otherwise let `claude` read its OWN credential
    /// store (the macOS Keychain / `~/.claude`), which is NOT the login the user signed into through
    /// Nucleic — so it fails with "OAuth session expired and could not be refreshed" when that
    /// external login is stale. This supplies the mediated token as `CLAUDE_CODE_OAUTH_TOKEN`. `nil`
    /// (tests / no broker) or a nil result → claude keeps its own auth. Container runs are unaffected
    /// (the broker seeds their token via the container spec).
    private let oauthTokenProvider: (@Sendable () async -> String?)?

    private var handle: (any ProcessHandle)?
    /// A host run's per-session loopback token proxy. Container runs instead lease one proxy from
    /// ``ApprovalServerRegistry`` because every session in a shared container reaches the same
    /// relayed Unix socket.
    private var hostTokenProxy: ClaudeTokenProxy?
    /// Memoized host-run base URL, so repeated turns reuse the one loopback listener.
    private var hostTokenProxyBaseURL: String?
    /// Translated host listeners are target-specific so genuine Claude runs retain the exact
    /// existing OAuth proxy path while mid-session GPT/Grok model changes select the right lane.
    private var hostTranslationTokenProxies: [TranslationTarget: ClaudeTokenProxy] = [:]
    private var hostTranslationTokenProxyBaseURLs: [TranslationTarget: String] = [:]
    private struct ContainerTokenProxyLease: Sendable, Equatable {
        let containerName: String
        let target: TranslationTarget?
    }
    /// The container + translation lane this backend leased. The registry shares one physical
    /// model-dispatching listener while accounting logical leases by this pair.
    private var containerTokenProxyLease: ContainerTokenProxyLease?
    /// Name of the container the current run executes in (for the `finished` callback).
    private var activeContainerName: String?
    #if os(macOS)
    /// Generation-scoped D4 attachment. The manager snapshots this callback before emergency stop.
    private var attachedContainerRunRegistration: ContainerAttachedRunRegistration?
    /// D2 activity record + 90-second expected-activity lease for that exact attachment.
    private var containerTurnActivityPublisher: ContainerTurnActivityPublisher?
    #endif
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
    /// The live run's loopback control endpoint (host, port, bearer token), captured when the
    /// approval server starts. `runOnHost`/`spawnMonitorProcess` read it to wire hydrashell's host
    /// observation env (docs/HYDRASHELL.md §7.7.3) — those sites can't see the spawn block's locals, and
    /// the triple is stable for the run's lifetime. Loopback-TCP (host) runs only; containerized
    /// runs leave it `nil` and use ``hostShellSocketPath`` instead.
    private var hostControlEndpoint: (host: String, port: UInt16, token: String)?
    /// A containerized run's control socket **host path** — the same relayed unix socket the guest
    /// bridge forwards to, but reachable directly from the host filesystem. A host spawn under hydrashell
    /// (`host_exec` escaping the sandbox — exactly HYDRASHELL.md §1 goal 5's case) posts its shell events
    /// here via `NUCLEIC_SHELL_SOCKET`, since a containerized run has no loopback TCP listener.
    private var hostShellSocketPath: String?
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
    /// When set, native Claude Task/Agent spawns are blocked so delegation goes through
    /// Nucleic's managed `nucleic_worker` tool, where model selection and lifecycle are enforced and
    /// each worker is an observed session. True for every Orchestra supervisor (even if its Nucleic
    /// spawner is temporarily unavailable, so the mode fails closed) and for a Control-project run
    /// with the blocking worker spawner.
    private var blockNativeSubagentSpawns = false
    /// Event sink used when this actor services platform tools for another provider.
    private var platformToolEventSink: (@Sendable (AgentEvent.Kind, String?) -> Void)?
    public private(set) var backendSessionID: String?

    /// The session's Obsidian watch closure and the subscriptions successfully armed through it.
    /// These survive individual CLI turns and are reaped only when the backend session shuts down.
    private var obsidianWatchHandler:
        (@Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply)?
    private var obsidianWatchSubscriptions: Set<String> = []
    /// The directory the agent's Bash tool runs in — the session container's workdir when
    /// sandboxed, else the host worktree. Set at run start and used to resolve a shell command's
    /// relative write targets into lockable paths before the command runs (docs/HYDRASHELL.md §5.2).
    private var agentShellWorkdir: String?
    /// Ordered hand-off from the platform tools into this run's event stream; see
    /// ``PlatformToolEventPort``. `continuation` and `sessionID` below keep it current.
    private let platformEventPort = PlatformToolEventPort(backend: .claudeCode)
    /// The host-side platform tools (`host_exec`, the VM tools, `linux_container`, `copy_artifact`,
    /// `nucleic_monitor`): registration, handlers, and the per-session state that used to live in this
    /// actor. Platform plan A2 P3 moved them to ``NucleicPlatformTools``.
    private lazy var platformTools: NucleicPlatformTools = {
        let port = platformEventPort
        let now = configuration.now
        return NucleicPlatformTools(
            configuration: NucleicPlatformToolConfiguration(configuration),
            processHost: processHost, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvals: approvals,
            emit: { kind, nativeType in port.emit(kind, nativeType: nativeType, at: now()) },
            cancelRun: { [weak self] in await self?.interruptForBridgedCancel() },
            shellReport: { [weak self] calls in await self?.handleShellReport(calls) })
    }()

    public init(
        configuration: Configuration = Configuration(),
        processHost: ProcessHost = ProcessHost(),
        approvalServer: MCPApprovalServer = MCPApprovalServer(),
        approvals: ApprovalCoordinator = ApprovalCoordinator(),
        containerManager: ContainerManager? = nil,
        macVMManager: MacVMManager? = nil,
        conflictCoordinator: ConflictCoordinator? = nil,
        approvalServerRegistry: ApprovalServerRegistry? = nil,
        oauthTokenProvider: (@Sendable () async -> String?)? = nil,
        host: (any HydrangeaRuntimeHost)? = nil
    ) {
        self.configuration = configuration
        self.processHost = processHost
        self.approvalServer = approvalServer
        self.approvals = approvals
        self.containerManager = containerManager
        self.macVMManager = macVMManager
        self.conflictCoordinator = conflictCoordinator
        self.host = host
        self.approvalServerRegistry = approvalServerRegistry
        self.oauthTokenProvider = oauthTokenProvider
    }

    /// Configure this actor as the provider-neutral Nucleic platform-tool runtime.
    func configurePlatformToolRuntime(
        for run: RunSpec,
        eventSink: @escaping @Sendable (AgentEvent.Kind, String?) -> Void
    ) async {
        sessionID = run.sessionID
        autoApprove = run.autoApprove
        platformToolEventSink = eventSink
        await platformTools.configure(
            sessionID: run.sessionID, autoApprove: run.autoApprove, eventSink: eventSink)
        // The agent's Bash tool runs inside the session container when sandboxed, else on the host
        // worktree — the same `workdir` the host-exec bridge captures. The container's workdir is
        // the canonicalized host worktree path, so resolving a shell write target against it yields
        // a path the arbiter can strip back to repo-relative.
        agentShellWorkdir = run.container?.workdir ?? run.worktree
    }

    /// Register the host, VM, computer-use, lifecycle, and disposable-container MCP tools. The
    /// registration and its handlers live in ``NucleicPlatformTools``; this hands it the run and the
    /// control endpoint this backend started (a nested runtime has none).
    func registerPlatformTools(on server: MCPApprovalServer, token: String, run: RunSpec) async {
        await platformTools.register(
            on: server, token: token, run: NucleicPlatformToolRun(run),
            link: NucleicPlatformToolRunLink(
                server: runServer, token: serverToken, hostControlEndpoint: hostControlEndpoint,
                hostShellSocketPath: hostShellSocketPath))
    }

    /// The user resolved a live stall alert from the transcript: `kill` tears down the command's whole
    /// process tree, otherwise the alert is just dismissed. See ``NucleicPlatformTools``.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        await platformTools.resolveProcessStall(stallID: stallID, kill: kill)
    }

    /// Kill every armed `nucleic_monitor` watch because the *user* said so (``AgentBackend/stopArmedMonitors()``).
    /// Returns each stopped watch's description.
    public func stopArmedMonitors() async -> [String] {
        await platformTools.stopArmedMonitors()
    }

    /// Register every agent-callable Nucleic tool whose semantics are provider-neutral.
    ///
    /// `bridgedApproval` lets a backend that nests this runtime own the bridged-tool gate: the
    /// default routes to Claude's own handler, whose "cancel the run" interrupts *this* actor's
    /// process, which is wrong for Codex and ACP (they run the agent themselves). Returns what
    /// actually happened to the run's bridged servers so the caller can avoid advertising a server
    /// that was never wired up.
    @discardableResult
    func registerNucleicTools(
        on server: MCPApprovalServer,
        token: String,
        run: RunSpec,
        bridge: (any MCPBridgeProviding)? = MCPBridgeLocator.current,
        bridgedApproval: MCPBridgedToolApprovalHandler? = nil
    ) async -> MCPBridgedRegistration {
        await registerPlatformTools(on: server, token: token, run: run)
        // Host MCP servers retain their real server identity by living at separate virtual paths on
        // this token-multiplexed HTTP server. The same RunSpec path is used by fresh runs and by
        // ResumeSpec after runSpec(forResume:) carries resume.mcp forward.
        var registration = MCPBridgedRegistration()
        let bridged = run.mcp?.bridged ?? []
        if !bridged.isEmpty {
            if let bridge, let sessionUUID = UUID(uuidString: run.sessionID.rawValue) {
                let scope = MCPBridgeScope(
                    // The run's own project, resolved with the spec — not "whichever bridged server
                    // happens to carry one". Only project-scoped imports set `config.projectID`, so
                    // a run whose servers are all global used to hand the bridge a nil project and
                    // share one stdio child process with every other project's session.
                    projectID: run.mcp?.projectID,
                    sessionID: sessionUUID,
                    worktree: run.worktree)
                let approval: MCPBridgedToolApprovalHandler = bridgedApproval ?? {
                    [weak self] call in
                    guard let self else { return .deny(reason: "Session terminated") }
                    return await self.handleBridgedToolApproval(call)
                }
                await server.registerBridgedServers(
                    token: token, servers: bridged, scope: scope, bridge: bridge,
                    approval: approval)
                registration.registered = bridged
            } else {
                // Both are real failure modes, not hypotheticals — no bridge is installed in a
                // process that never registered one, and a backend-assigned session id is not a
                // UUID. Either way the virtual paths do not exist, so the run must say so out loud
                // rather than advertise servers whose every call would 404 with the agent left to
                // guess why.
                registration.skipped = bridged
                registration.reason = bridge == nil
                    ? "Nucleic's MCP bridge is not running"
                    : "this session has no UUID identity"
                let names = bridged.map(\.name).sorted().joined(separator: ", ")
                emit(
                    .note(NoteEvent(
                        text: """
                            MCP server\(bridged.count == 1 ? "" : "s") unavailable this turn \
                            (\(registration.reason ?? "")): \(names). \
                            \(bridged.count == 1 ? "It was" : "They were") not advertised to the \
                            agent.
                            """,
                        icon: "exclamationmark.triangle")),
                    nativeType: nil)
            }
        }
        // Orchestra worker bridge: the fan-out tool creates Nucleic sessions instead of opaque
        // provider-native background tasks, so Nucleic enforces the configured worker model and
        // observes the worker lifecycle/transcript like any other chat.
        if run.orchestraActive, let spawner = run.orchestraWorkerSpawner {
            await server.registerOrchestraWorker(token: token) { call in
                let request = OrchestraWorkerRequest(
                    task: call.task, prompt: call.prompt, batch: call.batch, files: call.files,
                    intent: call.intent,
                    rebindWorkerID: call.rebindWorkerID.map(SessionID.init(rawValue:)))
                return await spawner(request)
            }
        }
        // Plan delegation: `nucleic_delegate_plan` takes the supervisor's whole batched task list in one
        // call and spawns a worker per task. The supervisor's primary dispatch path; the single-spawn
        // tool above remains for one-off follow-up workers.
        if run.orchestraActive, let planHandler = run.orchestraPlanHandler {
            await server.registerOrchestraPlan(token: token) { call in
                let request = OrchestraPlanRequest(
                    plan: call.plan, batches: call.batches, sequences: call.sequences)
                return await planHandler(request)
            }
        }
        // Managed-worker bridge (non-Orchestra, Nucleic Control projects): the same
        // `nucleic_worker` tool in its BLOCKING shape — the call runs a worker session to
        // completion and returns its final reply inline, a drop-in for the native Task/Agent tool
        // (which is denied while this is active). Registered on the same handler slot as the
        // Orchestra spawner; the two are mutually exclusive per run, and the absence of a
        // `supervise` handler is what makes the tool advertise its blocking description.
        else if let blockingSpawner = run.blockingWorkerSpawner {
            await server.registerOrchestraWorker(token: token) { call in
                let request = OrchestraWorkerRequest(task: call.task, prompt: call.prompt)
                return await blockingSpawner(request)
            }
        }
        // Supervisor drive loop: `nucleic_supervise` (block for worker events) and
        // `nucleic_reply_to_worker` (answer a worker's question). Present for an active supervisor
        // alongside the spawner.
        if run.orchestraActive, let supervise = run.orchestraSuperviseHandler {
            await server.registerOrchestraSupervise(token: token) { batch in await supervise(batch) }
        }
        // Ask-the-user bridge: `nucleic_ask_user`, the provider-neutral counterpart to Claude Code's
        // built-in `AskUserQuestion`. Registered for every run EXCEPT a machine-spawned worker — a
        // worker has no user to reach and must route questions to its supervisor
        // (`nucleic_ask_supervisor`), whose handler's presence is this run's worker marker. Handled
        // here rather than app-side because the whole exchange is an approval round-trip this actor
        // already owns, which is what makes it work identically on Claude, Codex, and Grok.
        if run.orchestraAskSupervisorHandler == nil {
            await server.registerAskUser(token: token) { [weak self] call in
                guard let self else {
                    return .unavailable(message: "The session ended before the user could answer.")
                }
                return await self.handleAskUserCall(call)
            }
        }
        // The provider-neutral ExitPlanMode counterpart. Unlike ordinary questions, plan approval
        // is available to every agent, including managed workers, so they all reach the user through
        // one explicit Accept / Revise / Deny interface.
        await server.registerPlanReview(token: token) { [weak self] call in
            guard let self else {
                return .denied(
                    message: "The session ended before the plan could be reviewed; do not implement it.")
            }
            return await self.handlePlanReviewCall(call)
        }
        if run.orchestraActive, let replyToWorker = run.orchestraReplyToWorkerHandler {
            await server.registerOrchestraReplyToWorker(token: token) { call in
                let request = OrchestraReplyRequest(
                    workerID: SessionID(rawValue: call.workerID), reply: call.reply,
                    files: call.files, scopeMode: call.scopeMode)
                return await replyToWorker(request)
            }
        }
        if run.orchestraActive, let archiveSubsession = run.orchestraArchiveSubsessionHandler {
            await server.registerOrchestraArchiveSubsession(token: token) { workerID in
                await archiveSubsession(SessionID(rawValue: workerID))
            }
        }
        if run.orchestraActive, let updateWorker = run.orchestraUpdateWorkerHandler {
            await server.registerOrchestraUpdateWorker(token: token) { call in
                let request = OrchestraWorkerUpdateRequest(
                    workerID: SessionID(rawValue: call.workerID), files: call.files,
                    scopeMode: call.scopeMode, batch: call.batch,
                    batchPurpose: call.batchPurpose)
                return await updateWorker(request)
            }
        }
        // Worker-side bridge: `nucleic_ask_supervisor`. Present ONLY for a machine-spawned worker
        // (the app injects the handler iff this run is a worker), so it's the run's worker marker.
        if let askSupervisor = run.orchestraAskSupervisorHandler {
            await server.registerOrchestraAskSupervisor(token: token) { call in
                await askSupervisor(call.question)
            }
        }
        // Mesh messaging bridge: `nucleic_send_message` + `nucleic_subscribe_topic` (mesh
        // casting "messages" channel). Present only when the user enabled agent messaging in
        // Settings; the host stamps sender provenance, so tool args can't forge an identity.
        if let mesh = run.meshMessaging {
            await server.registerMeshMessaging(
                token: token,
                send: { request in await mesh.send(request) },
                subscribe: { topic in await mesh.subscribe(topic) },
                waitForMessage: { topic, timeout in await mesh.waitForMessage(topic, timeout) })
        }
        // Project knowledge-graph bridge: `nucleic_knowledge_search` / `_get` / `_add` / `_edit`.
        // One registration serves all four, so a session either has the project's graph or has none
        // of the tools. Present only when the app wired this run to a project-backed store.
        if let knowledge = run.knowledge {
            await server.registerKnowledge(token: token, handlers: knowledge)
        }
        // Obsidian vault bridge: all thirteen tools are one capability. The watch closure is wrapped
        // only to remember armed subscription ids, so session shutdown can unsubscribe deterministically;
        // approval for mutating calls remains on Claude's generic permission path.
        if let obsidian = run.obsidian {
            obsidianWatchHandler = obsidian.watch
            let watchDeliveryAvailable = run.obsidianEvents != nil
            let wrapped = ObsidianToolHandlers(
                status: obsidian.status,
                list: obsidian.list,
                read: obsidian.read,
                search: obsidian.search,
                graph: obsidian.graph,
                watch: { [weak self] request in
                    guard watchDeliveryAvailable else {
                        return .denied(
                            message: "Obsidian watch delivery is unavailable in this session.")
                    }
                    guard let self else { return .denied(message: "Session terminated.") }
                    return await self.handleObsidianWatch(request, using: obsidian.watch)
                },
                write: obsidian.write,
                patch: obsidian.patch,
                move: obsidian.move,
                delete: obsidian.delete,
                open: obsidian.open,
                command: obsidian.command,
                plugins: obsidian.plugins)
            await server.registerObsidian(token: token, handlers: wrapped)
        }
        // Structured pull-request review: `nucleic_pull_request_review`. Present only when the app
        // wired this run to a chat that was opened *for* a pull request, so the tool cannot exist
        // somewhere there is nothing to review.
        if let pullRequestReview = run.pullRequestReview {
            await server.registerPullRequestReview(
                token: token, handler: { review in await pullRequestReview.submit(review) })
        }
        // Monitor bridge: `nucleic_monitor`, registered by ``NucleicPlatformTools`` whenever the host
        // wired an event sink. `activeContainerName` is already resolved (the container was brought up
        // before this).
        await platformTools.registerMonitor(
            on: server, token: token,
            run: NucleicPlatformToolRun(run, activeContainerName: activeContainerName))
        return registration
    }

    // MARK: - AgentBackend

    public nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        makeStream(run: run, resumeArgs: [])
    }

    public nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        var args = ["--resume", resume.backendSessionID]
        if resume.fork { args.append("--fork-session") }
        return makeStream(run: Self.runSpec(forResume: resume), resumeArgs: args)
    }

    /// The `RunSpec` a resumed turn runs as. Every capability the CLI does not persist across
    /// `--resume` has to be re-derived from the `ResumeSpec` here, so this mapping is the resume
    /// path's whole contract with the launch-argument assembly below; it is a separate function so
    /// tests can assert on it without spawning a CLI.
    static func runSpec(forResume resume: ResumeSpec) -> RunSpec {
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
            knowledge: resume.knowledge,
            obsidian: resume.obsidian,
            obsidianEvents: resume.obsidianEvents,
            pullRequestReview: resume.pullRequestReview,
            monitorEventSink: resume.monitorEventSink,
            mcp: resume.mcp,
            appendSystemPrompt: resume.appendSystemPrompt)
    }

    /// The knowledge-graph tool names a run contributes to `--allowedTools`.
    ///
    /// Gated on the same `run.knowledge` condition as the single `registerKnowledge` call, so the
    /// advertised set and the allowlist can never disagree. Re-applied on every turn — including
    /// resumed ones — because the CLI does not persist `--allowedTools` across `--resume`.
    static func knowledgeAllowedToolNames(for run: RunSpec) -> [String] {
        guard run.knowledge != nil else { return [] }
        return [
            MCPApprovalServer.qualifiedKnowledgeSearchToolName,
            MCPApprovalServer.qualifiedKnowledgeGetToolName,
            MCPApprovalServer.qualifiedKnowledgeAddToolName,
            MCPApprovalServer.qualifiedKnowledgeEditToolName,
        ]
    }

    /// The unattended Obsidian reads a run contributes to `--allowedTools`. Gated on the same
    /// `run.obsidian` condition as registration; mutations stay off this list so Claude routes them
    /// through Nucleic's generic approval handler on every fresh or resumed turn.
    static func obsidianAllowedToolNames(for run: RunSpec) -> [String] {
        guard run.obsidian != nil else { return [] }
        return [
            MCPApprovalServer.qualifiedObsidianStatusToolName,
            MCPApprovalServer.qualifiedObsidianListToolName,
            MCPApprovalServer.qualifiedObsidianReadToolName,
            MCPApprovalServer.qualifiedObsidianSearchToolName,
            MCPApprovalServer.qualifiedObsidianGraphToolName,
            MCPApprovalServer.qualifiedObsidianWatchToolName,
        ]
    }

    private func handleObsidianWatch(
        _ request: ObsidianWatchRequest,
        using handler: @escaping @Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply
    ) async -> ObsidianWatchReply {
        let reply = await handler(request)
        guard case .result(let value) = reply else { return reply }
        switch request.action {
        case .subscribe:
            if let id = value["subscription_id"]?.stringValue {
                obsidianWatchSubscriptions.insert(id)
            }
        case .unsubscribe:
            if let id = request.subscriptionID { obsidianWatchSubscriptions.remove(id) }
        }
        return reply
    }

    private func teardownObsidianWatches() async {
        let ids = obsidianWatchSubscriptions
        obsidianWatchSubscriptions.removeAll()
        guard let handler = obsidianWatchHandler else { return }
        obsidianWatchHandler = nil
        for id in ids {
            _ = await handler(ObsidianWatchRequest(action: .unsubscribe, subscriptionID: id))
        }
    }

    public func send(_ input: AgentInput) async throws {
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
        await platformTools.noteStopRequested()
        // SIGINT lets `claude` end the turn cleanly (it emits an interrupted result); the escalation
        // SIGKILLs the process group if it ignores the interrupt, so Stop always takes effect even
        // on a wedged agent. The session stays resumable — a follow-up turn re-spawns the process.
        handle?.interruptThenKill()
        await interruptPlatformToolProcesses()
    }

    /// Stop the processes owned by this instance's provider-neutral platform-tool runtime.
    ///
    /// Claude uses those handlers directly, while Codex and every ACP agent own a helper
    /// `ClaudeCodeBackend` solely to serve the same Nucleic tools. Keeping this operation separate
    /// from ``interrupt`` is important for those helpers: setting their agent-level
    /// `interruptRequested` flag would poison the next tool call even though no Claude run exists.
    /// The concrete provider backends call this method from their own `interrupt()` implementations,
    /// making the UI's Stop action reap `host_exec` process trees consistently for every agent type.
    func interruptPlatformToolProcesses() async {
        await platformTools.interruptProcesses()
    }

    public func skipToolCall(_ call: ToolCall) async {
        // Only the host/VM exec tools are skippable, and each carries a `command`. Route the Skip to
        // this run's MCP server, which matches it against the in-flight handler by tool name + command
        // and makes that handler return early with a "skipped" reply — abandoning a hung command
        // without disturbing the rest of the turn. A non-skippable call or one already finished is a
        // harmless no-op (nothing matches).
        guard MCPApprovalServer.isSkippable(toolName: call.name),
              let command = call.input["command"]?.stringValue
        else { return }
        await activeServer.skipToolCall(name: call.name, command: command)
    }

    public func shutdown() async {
        terminating = true
        await approvals.cancelOutstanding(reason: "Session terminated")
        await teardownObsidianWatches()
        // Kill any armed `nucleic_monitor` watches (their processes are owned by this actor, not the
        // CLI, so they'd otherwise outlive the session as orphans).
        await platformTools.teardownMonitors()
        // Stop the VM hydrashell-spool poller (docs/HYDRASHELL.md §6.2). Before the `handle` guard below, which
        // returns early for a session with no live CLI process — the task must not outlive either.
        await platformTools.stopVMShellDrain()
        // Release this backend's OWN approval server — its loopback TCP listener (host runs) or
        // its per-session control socket (per-session containers), which would otherwise linger
        // on disk after the session ends. Never the registry's shared server (`runServer` on a
        // control-container run): other sessions in that container are still using it, and a
        // future run of this backend re-`start()`s idempotently either way.
        await approvalServer.stop()
        // Reap in-flight host and scratch-container commands before returning. Done before the
        // CLI-handle guard below so platform tools are cleaned up even between agent turns.
        await platformTools.reapInFlightPlatformCommands()
        // Tear down the token proxy (its loopback TCP listener, or the relayed unix socket) if this
        // session started one.
        #if canImport(Network) || os(Linux)
        await hostTokenProxy?.stop()
        hostTokenProxy = nil
        hostTokenProxyBaseURL = nil
        for proxy in hostTranslationTokenProxies.values { await proxy.stop() }
        hostTranslationTokenProxies.removeAll()
        hostTranslationTokenProxyBaseURLs.removeAll()
        #endif
        if let containerTokenProxyLease {
            await approvalServerRegistry?.releaseTokenProxy(
                for: containerTokenProxyLease.containerName,
                target: containerTokenProxyLease.target)
            self.containerTokenProxyLease = nil
        }
        guard let handle else { return }
        handle.closeStdin()
        await handle.terminate()
        self.handle = nil
        if let serverToken {
            await activeServer.unregister(token: serverToken)
        }
    }

    /// Start (once) the session's host token proxy and return its `ANTHROPIC_BASE_URL`. Reused across
    /// this session's turns. Returns nil if the platform has no loopback listener or the bind fails —
    /// the caller then leaves `claude` on the static token alone (no regression, just no mid-turn
    /// rotation).
    private func ensureHostTokenProxyBaseURL(
        tokenProvider: @escaping @Sendable () async -> String?
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTokenProxyBaseURL { return base }
        let proxy = ClaudeTokenProxy(tokenProvider: tokenProvider)
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTokenProxy = proxy
            hostTokenProxyBaseURL = base
            return base
        } catch {
            claudeAuthLog.error("Claude token proxy failed to start: \(String(describing: error), privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }

    /// Start (once per target) a host translating proxy. Keeping these separate from
    /// ``hostTokenProxy`` guarantees a genuine Claude SKU stays on its unchanged OAuth path.
    private func ensureHostTranslationProxyBaseURL(
        target: TranslationTarget
    ) async -> String? {
        #if canImport(Network) || os(Linux)
        if let base = hostTranslationTokenProxyBaseURLs[target] { return base }
        let proxy = ClaudeTokenProxy(
            tokenProvider: { nil }, upstream: TranslatingUpstream.make(target: target))
        do {
            let port = try await proxy.start(host: "127.0.0.1")
            let base = "http://127.0.0.1:\(port)"
            hostTranslationTokenProxies[target] = proxy
            hostTranslationTokenProxyBaseURLs[target] = base
            return base
        } catch {
            claudeAuthLog.error(
                "Claude translation proxy failed to start: \(String(describing: error), privacy: .public)")
            return nil
        }
        #else
        _ = target
        return nil
        #endif
    }

    private static func applyTranslationEnvironment(
        target: TranslationTarget, to environment: inout [String: String]
    ) {
        environment["ANTHROPIC_API_KEY"] = "nucleic-translated"
        environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
        environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = target.backgroundModelID
        environment["ANTHROPIC_DEFAULT_OPUS_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_SONNET_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_FABLE_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_SMALL_FAST_MODEL"] = target.backgroundModelID
        environment["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"] = "1"
    }

    /// Start (once) the session's token proxy on the relayed unix socket for a container run. Returns
    /// whether it's listening — the caller sets `ANTHROPIC_BASE_URL` only then, so a bind failure
    /// leaves `claude` on the static token rather than pointing it at a dead endpoint.
    private func startContainerTokenProxy(
        containerName: String,
        socketPath: String,
        target: TranslationTarget?,
        tokenProvider: @escaping @Sendable () async -> String?
    ) async -> Bool {
        #if canImport(Network)
        guard let approvalServerRegistry else { return false }
        let requestedLease = ContainerTokenProxyLease(containerName: containerName, target: target)
        if containerTokenProxyLease == requestedLease {
            if await approvalServerRegistry.tokenProxyIsActive(
                for: containerName, target: target) { return true }
            containerTokenProxyLease = nil
        }
        if let previous = containerTokenProxyLease {
            await approvalServerRegistry.releaseTokenProxy(
                for: previous.containerName, target: previous.target)
            containerTokenProxyLease = nil
        }
        let acquired = await approvalServerRegistry.acquireTokenProxy(
            for: containerName, socketPath: socketPath, target: target,
            tokenProvider: tokenProvider)
        if acquired { containerTokenProxyLease = requestedLease }
        return acquired
        #else
        _ = (containerName, socketPath, target, tokenProvider)
        return false
        #endif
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

    private func runLoop(
        run: RunSpec,
        resumeArgs: [String],
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    ) async {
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
        await platformTools.beginRun(sessionID: run.sessionID, autoApprove: run.autoApprove)
        self.blockNativeSubagentSpawns = NativeSubagentPolicy.applies(to: run)

        do {
            // 0. Resolve the approval server for this run. Sessions that share a Nucleic Control
            // container share ONE token-multiplexed server (so they can share that container's
            // single relayed control socket); host runs and per-session sandboxes keep the
            // per-backend server. The bearer token disambiguates sessions on the shared server.
            let server: MCPApprovalServer
            if let cspec = run.container,
                ContainerManager.allSharedControlContainerNames.contains(cspec.name),
                let registry = approvalServerRegistry
            {
                server = await registry.server(for: cspec.name)
            } else {
                server = approvalServer
            }
            runServer = server

            // 0b. Sandbox: if this run is containerized, bring the container + its control
            // plane up in the platform's required order (``ContainerControlPlane`` —
            // relay-then-bind on macOS, gateway-TCP bind-then-create on Windows). The
            // container's init also launches the in-guest control bridge the child reaches
            // us through.
            let sandbox = (run.container != nil) ? containerManager : nil
            var containerControl: ContainerControlPlane.Ready?
            if let sandbox, let cspec = run.container {
                #if os(macOS)
                // Arm before bringUp: VM reservation/create/start and control-plane binding are
                // spawn work too, and must not be able to hang outside the phase watchdog.
                let attempt = SpawnAttempt(containerName: cspec.name)
                spawnAttempt = attempt
                ContainerSpawnPhaseHooks.shared.install(id: attempt.id) { [weak attempt] phase, generation in
                    attempt?.transition(to: phase, generation: generation)
                }
                let bringUpRace = SpawnBoundaryRace<ContainerControlPlane.Ready>()
                let bringUpWork = Task {
                    do {
                        let ready = try await ContainerControlPlane.bringUp(
                            spec: cspec, manager: sandbox, server: server)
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
                let ready = try await ContainerControlPlane.bringUp(
                    spec: cspec, manager: sandbox, server: server)
                #endif
                activeContainerName = ready.containerName
                #if os(macOS)
                let registration = await sandbox.registerContainerAttachedRun(
                    sessionID: run.sessionID, containerName: ready.containerName
                ) { [weak self] outcome in
                    await self?.deliverContainerRestartOutcome(outcome)
                }
                attachedContainerRunRegistration = registration
                if let registration {
                    attempt.transition(
                        to: .reserving, generation: registration.generation.generation)
                    let publisher = ContainerTurnActivityPublisher(
                        manager: sandbox, registration: registration)
                    containerTurnActivityPublisher = publisher
                    publisher.start()
                }
                #endif
                containerControl = ready
            }

            // 1. Approval bridge: per-session bearer token → handler.
            let token = UUID().uuidString
            serverToken = token
            // Transport: a containerized child rides the per-platform control plane
            // ``ContainerControlPlane`` bound above (relayed unix socket on macOS — no IP
            // listener at all, so macOS raises no incoming-connection / local-network
            // prompts; interface-scoped gateway TCP on Windows). The agent + interceptor
            // shims reach us via the in-guest loopback bridge either way, so the control
            // endpoint is `127.0.0.1:<bridge port>` inside the guest. A host (non-container)
            // run keeps the loopback TCP listener.
            let port: UInt16
            let controlHost: String
            if let containerControl {
                controlHost = "127.0.0.1"
                port = ContainerSpec.controlBridgePort
                // Host spawns (host_exec) under hydrashell post shell events straight to the relayed
                // socket from the host filesystem (HYDRASHELL.md §7.7.3); nil on Windows (§9.4).
                hostShellSocketPath = containerControl.hostShellSocketPath
            } else {
                port = try await server.start(host: "127.0.0.1")
                controlHost = "127.0.0.1"
                // A bound listener always reports a non-zero ephemeral port; a 0 here means the
                // approval server didn't actually bind, so the agent could never reach us and would
                // silently stall on its first gated tool. Fail the run loudly instead.
                guard port != 0 else {
                    throw BackendError.spawnFailed(
                        "approval server did not bind a port (control endpoint unreachable)")
                }
                // Host runs post shell events straight to this loopback listener (HYDRASHELL.md §6.2's
                // "simplest surface"); park the triple where `runOnHost`/monitors can reach it.
                hostControlEndpoint = (controlHost, port, token)
            }
            await server.register(token: token) { [weak self] call in
                guard let self else { return .deny(message: "Session terminated") }
                return await self.handleApprovalCall(call)
            }
            if configuration.stepBoundaries {
                stepTracker = ClaudeStepBoundary.Tracker()
                stepRun = run
                stepCheckpoint = nil
                await server.registerClaudePreToolUse(token: token) { [weak self] call in
                    await self?.handleStepHook(call) ?? .proceed
                }
            }
            let bridgedRegistration = await registerNucleicTools(
                on: server, token: token, run: run)
            // Git-interceptor bridge (Nucleic Control containers): the in-container `git` shim
            // reports each mutating git op to `POST /git-event`. Fire-and-forget — record it and
            // return immediately so a report never blocks the agent's git call.
            //
            // A host run on a hydrangeaOS host takes the same routes (docs/HYDRANGEAOS.md N3): on the
            // Hydrangea runner image the container IS the sandbox (`RunSpec.container = nil`),
            // no shims are seeded, but `/bin/sh` is hydrashell by the base's divert — so the shell
            // route is that surface's whole interception layer, and the git/gh convergence in
            // `AppStore.observeShellEvent` (hydrashell exec events whose argv head is git/gh feed
            // `observeGitOp`/`observeGhOp`, docs/HYDRASHELL.md §9.4) restores git/gh observation the
            // shims provide elsewhere. The git/gh/command routes are registered alongside for
            // uniformity; without shims they simply stay idle.
            // Third disjunct (docs/HYDRASHELL.md §7.7.3): a host run on a *Mac* with the host shell set
            // to hydrashell — `hostIsHydrangeaOS` is false on macOS by construction, so without it a Mac host
            // run would register no `/shell-event` route and hydrashell's posts would 401.
            if run.container?.installGitInterceptor == true
                || (run.container == nil && CommandInterceptor.hostIsHydrangeaOS)
                || (run.container == nil && HostShellSettings.hydrashellEnabled)
            {
                await server.registerGitReport(token: token) { [weak self] call in
                    Task { await self?.handleGitReport(call) }
                }
                // The *blocking* half of the same shim: before it writes a commit under the user's
                // name or pushes one out, it asks here and waits (``GitPublishGate``).
                await server.registerGitGate(token: token) { [weak self] call in
                    guard let self else {
                        return .deny(reason: "This Nucleic session has ended; nothing was committed.")
                    }
                    return await self.gateGitPublish(call)
                }
                // The sibling `gh` shim reports agentic GitHub actions (PR/release/API) to
                // `POST /gh-event`. Same fire-and-forget contract as the git report.
                await server.registerGhReport(token: token) { [weak self] call in
                    Task { await self?.handleGhReport(call) }
                }
                // The *blocking* half of the same shim: before it publishes anything the user's
                // colleagues can read, it asks here and waits (``GitHubPublishGate``).
                await server.registerGhGate(token: token) { [weak self] call in
                    guard let self else {
                        return .deny(reason: "This Nucleic session has ended; nothing was posted.")
                    }
                    return await self.gateGhPublish(call)
                }
                // The non-git command interceptor (shims + bash tracer) reports to `/command-event`
                // under the same gate/token — every command the agent's shell ran, for the GUI feed
                // and logs. Also fire-and-forget so a report never blocks the agent.
                await server.registerCommandReport(token: token) { [weak self] call in
                    Task { await self?.handleCommandReport(call) }
                }
                // The hydrashell agent shell's exec gate reports to `/shell-event` under the same
                // gate/token (docs/HYDRASHELL.md §6) — ground-truth exec/cd/export/fallback events for
                // the feeds. Same fire-and-forget contract.
                await server.registerShellReport(token: token) { [weak self] calls in
                    Task { await self?.handleShellReport(calls) }
                }
            } else if run.container != nil {
                // Non-Control sandbox runs do not install the git/gh/command shims, but their
                // default `linux_container` children can still reuse this control socket for hydrashell.
                await server.registerShellReport(token: token) { [weak self] calls in
                    Task { await self?.handleShellReport(calls) }
                }
            }
            // A bridged server that could not be registered has no virtual path, so it is left out
            // of both the config document and the pre-allow list below (M5); the note explaining
            // why is already in the transcript.
            let advertisedMCP = bridgedRegistration.advertised(in: run.mcp)
            let mcpConfig = server.mcpConfigJSON(
                host: controlHost, port: port, token: token, launchSpec: advertisedMCP)
            // Container-local servers read their secrets out of the harness environment rather than
            // out of the document — `MCPContainerServer.harnessLaunch()` is deterministic, so the
            // wrapper the builder rendered and the variables collected here always agree on names.
            // Collected through `MCPHarnessEnvMerge` rather than a last-write-wins `merge`: two
            // servers whose holder names collide would otherwise mean the second one's secret being
            // handed to the first one's command. The merge refuses the second claim and says so.
            var mcpHarnessMerge = MCPHarnessEnvMerge()
            for local in advertisedMCP?.containerLocal ?? [] where local.name != "nucleic" {
                mcpHarnessMerge.add(local.harnessLaunch().harnessEnv, server: local.name)
            }
            let mcpHarnessEnv = mcpHarnessMerge.env
            // The document carries this run's bearer token, so it travels as a private file rather
            // than as argv (`/proc/<pid>/cmdline` is world-readable, and `ps` would print the token
            // for every local process to read). `teardownRun()` unlinks it.
            let mcpConfigArgument = writeMCPConfigFile(mcpConfig, run: run)
                ?? mcpConfig

            // 2. Spawn.
            var args = [
                "-p",
                "--output-format", "stream-json",
                "--input-format", "stream-json",
                "--verbose",
            ]
            if configuration.includePartialMessages {
                args.append("--include-partial-messages")
            }
            args += ["--permission-prompt-tool", MCPApprovalServer.qualifiedToolName]
            // Pin interactive runs to Claude's client-review path. Provider-native auto mode can
            // execute tools before Nucleic sees them, so Nucleic reproduces Auto with the shared
            // risk policy in handleApprovalCall instead.
            if case .interactive = run.approvalPolicy {
                // Always route provider approvals through Nucleic. Auto mode is evaluated by
                // NucleicApprovalPolicy below, never by the provider's private classifier.
                args += ["--permission-mode", "default"]
            }
            args += ["--mcp-config", mcpConfigArgument]
            // Hermetic child: only our approval server, none of the host's global
            // MCP servers/plugins (M0 finding 7).
            // Only an explicit MCP opt-in lifts that isolation. Skills and plugins are discovered
            // from the selectively copied config home and do not broaden the global MCP surface.
            let allowsExternalMCP = ExternalAgentIntegrationSettings.allows(.mcp, model: run.model)
            if configuration.strictMCPConfig && !allowsExternalMCP {
                args.append("--strict-mcp-config")
            }
            if configuration.stepBoundaries {
                // A4: the configured settings with the PreToolUse http hook merged in, as a
                // private file because the hook's header carries this run's bearer token.
                let document = ClaudeStepBoundary.mergedSettings(
                    base: configuration.settings,
                    hookSettings: ClaudeStepBoundary.hookSettings(
                        baseURL: "http://\(controlHost):\(port)", token: token)
                ).canonicalString()
                if let path = writeStepHookSettingsFile(document, run: run) {
                    args += ["--settings", path]
                } else if let settings = configuration.settings {
                    // No private place for the token: run without step boundaries.
                    stepTracker = nil
                    args += ["--settings", settings]
                } else {
                    stepTracker = nil
                }
            } else if let settings = configuration.settings {
                args += ["--settings", settings]
            }
            var allowedTools = configuration.allowedTools
            // Bridged servers are already approval-gated inside Nucleic, so let whole-server calls
            // reach that gate without a second Claude prompt. Container-local stdio servers stay on
            // Claude's normal permission path and are intentionally omitted.
            allowedTools += (advertisedMCP?.bridged ?? [])
                .filter { $0.name != "nucleic" }
                .map { "mcp__\($0.name)" }
            // The handler performs its own one-off host-file approval; Claude's native gate would
            // only double-prompt before the call reached that handler.
            allowedTools.append(MCPApprovalServer.qualifiedCopyArtifactToolName)
            // Pre-allow `host_exec` so the call reaches our handler directly instead of
            // Claude's permission path — our handler is the sole gate, so `auto` mode can
            // never auto-approve it (HOST_EXEC).
            if run.allowHostExec {
                allowedTools.append(MCPApprovalServer.qualifiedHostExecToolName)
            }
            // Pre-allow `mac_vm_exec` for the same reason (our handler is the sole gate).
            if run.allowMacVMExec, macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedMacVMExecToolName)
            }
            // Pre-allow `mac_vm_computer` so computer-use actions reach our handler with no per-action
            // prompt (the VM sandbox is the safety boundary).
            if run.allowMacVMComputer, macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedMacVMComputerToolName)
                // Pre-allow the batch sibling on the same terms (VM sandbox is the boundary).
                allowedTools.append(MCPApprovalServer.qualifiedMacVMComputerBatchToolName)
                // Pre-allow `mac_vm_request_operator` too (rides on computer-use); our handler gates it.
                allowedTools.append(MCPApprovalServer.qualifiedMacVMOperatorToolName)
                // Pre-allow `mac_vm_clear_notifications` (rides on computer-use; not gated — it only
                // touches the agent's own disposable VM).
                allowedTools.append(MCPApprovalServer.qualifiedMacVMClearNotificationsToolName)
            }
            // Pre-allow the Linux-VM tools for the same reason (our handler is the sole gate).
            if run.allowLinuxVMExec, macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMExecToolName)
            }
            if run.allowLinuxVMComputer, macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerToolName)
                // Pre-allow the batch sibling on the same terms (VM sandbox is the boundary).
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerBatchToolName)
            }
            // Pre-allow the VM lifecycle tools so their ops reach our handler directly (no per-op
            // prompt — they only manage the agent's own disposable VM). Exposed alongside the VM.
            if (run.allowMacVMExec || run.allowMacVMComputer), macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedMacVMControlToolName)
            }
            if (run.allowLinuxVMExec || run.allowLinuxVMComputer), macVMManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMControlToolName)
            }
            // Pre-allow `linux_container` so lifecycle ops reach our handler directly (the sole gate).
            if run.allowAgentContainers, containerManager != nil {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxContainerToolName)
            }
            // Orchestra: pre-allow only Nucleic's managed worker tool. Native Task/Agent are
            // deliberately not pre-allowed here, so worker spawning flows through Nucleic where the
            // app can enforce the configured worker model and observe the worker lifecycle. The
            // pre-rename name rides along so a session resumed from an older transcript — which may
            // still call the tool by that name — reaches the same handler instead of being prompted.
            if run.orchestraActive, run.orchestraWorkerSpawner != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraWorkerToolName)
                allowedTools.append(MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName)
            }
            // Blocking managed worker (non-Orchestra Control run): pre-allow the same tool so its
            // calls reach our handler directly, and so native Task/Agent (deliberately not pre-allowed)
            // still routes through the permission path where we deny it toward `nucleic_worker`.
            else if run.blockingWorkerSpawner != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraWorkerToolName)
                allowedTools.append(MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName)
            }
            // Plan delegation — pre-allowed on the same terms as the spawner it dispatches through.
            if run.orchestraActive, run.orchestraPlanHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraPlanToolName)
            }
            // Human-decision tools are pre-allowed so calls reach their handlers, which raise the
            // actual question/plan card. Gating them here would put an approval prompt in front of
            // an approval prompt. Ordinary questions remain supervisor-routed for workers; plan
            // review is intentionally available to every agent.
            if run.orchestraAskSupervisorHandler == nil {
                allowedTools.append(MCPApprovalServer.qualifiedAskUserToolName)
            }
            allowedTools.append(MCPApprovalServer.qualifiedPlanReviewToolName)
            // Supervisor drive/reply tools — pre-allowed so they reach our handlers directly, like the
            // spawner (they suspend/mutate the worker channel, never the permission path).
            if run.orchestraActive, run.orchestraSuperviseHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraSuperviseToolName)
            }
            if run.orchestraActive, run.orchestraReplyToWorkerHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName)
            }
            if run.orchestraActive, run.orchestraArchiveSubsessionHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraArchiveSubsessionToolName)
            }
            if run.orchestraActive, run.orchestraUpdateWorkerHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraUpdateWorkerToolName)
            }
            // Worker-side ask tool — pre-allowed for a machine-spawned worker.
            if run.orchestraAskSupervisorHandler != nil {
                allowedTools.append(MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName)
            }
            // Mesh messaging tools — pre-allowed (sending text within the user's own mesh is
            // benign; the Settings toggle is the gate, and the body size is capped host-side).
            if run.meshMessaging != nil {
                allowedTools.append(MCPApprovalServer.qualifiedMeshSendMessageToolName)
                allowedTools.append(MCPApprovalServer.qualifiedMeshSubscribeTopicToolName)
                allowedTools.append(MCPApprovalServer.qualifiedMeshWaitForMessageToolName)
            }
            // Knowledge-graph tools — pre-allowed with no gating (they only touch the app-owned
            // per-project store). Gated on the same `run.knowledge` condition as the single
            // registration above, so the advertised set and the allowlist can never disagree.
            allowedTools += Self.knowledgeAllowedToolNames(for: run)
            // Obsidian reads and watches are unattended. Mutations are intentionally omitted so
            // they flow through the generic approval handler (including remembered-allow policy).
            allowedTools += Self.obsidianAllowedToolNames(for: run)
            // Same deal for the pull-request review tool: it only writes drafts into the app's own
            // pending-review store, and it exists at all only for a chat opened for a PR.
            if run.pullRequestReview != nil {
                allowedTools.append(MCPApprovalServer.qualifiedPullRequestReviewToolName)
            }
            // Pre-allow `nucleic_monitor` so an arm request reaches our handler directly (it only
            // starts a benign, agent-chosen watch; the handler is the sole gate). Re-applied each
            // turn since the CLI doesn't persist `--allowedTools` across `--resume`.
            if run.monitorEventSink != nil {
                allowedTools.append(MCPApprovalServer.qualifiedMonitorToolName)
            }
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
            // GPT-6.1 Sol's translated upstream supports the million-token window, but Claude
            // Code owns history compaction in this harness. Mirror the Settings headroom policy
            // through its process-local flag so the opt-in survives first turns and resumes.
            args += AgentContextWindowSettings.claudeLaunchArguments(for: run.model)
            // A permission-time denial is too late to keep a native Task/Agent lifecycle out of the
            // transcript. Remove both tool names from Claude's built-in set at launch. Append this
            // after caller-supplied args so an override cannot accidentally restore them.
            args += NativeSubagentPolicy.claudeLaunchArguments(for: run)

            // Host-run (unsandboxed) agent: pin its git (every remote) to the Managed Git key for the
            // run's lifetime — shredded when this `do` block exits, i.e. after the decode loop below
            // ends (the agent process exited). A containerized run gets the key via `provision`
            // (cspec.env) instead. No-op when no Managed Git credential is configured.
            let isHostRun = !(sandbox != nil && run.container != nil && activeContainerName != nil)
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

            // Spawn on the host, or exec the same `claude` invocation inside the container VM.
            let handle: any ProcessHandle
            if let sandbox, let cspec = run.container, let name = activeContainerName {
#if os(macOS)
                // The same transaction was armed before control-plane bringUp; carry it through
                // exec so the attempt identity and process-unique generation never reset mid-spawn.
                guard let attempt = spawnAttempt else {
                    throw BackendError.protocolViolation("Missing container spawn attempt")
                }
#endif
                var env = Self.pinnedChildEnv
                    .merging(cspec.env) { _, new in new }
                    // Resolved MCP secrets: the only place they exist outside Nucleic's own memory.
                    // Each is dereferenced by its server's `/bin/sh -c` wrapper at exec time, so no
                    // secret value reaches argv or any file.
                    .merging(mcpHarnessEnv) { _, new in new }
                    .merging(run.extraEnv) { _, new in new }
#if os(macOS)
                env[ContainerSpawnPhaseHooks.environmentKey] = attempt.id.uuidString
#endif
                // Tell the in-container `git` shim where to report (the host approval server,
                // reached over the in-guest control bridge) and under which per-session bearer
                // token. The env is inherited by every git subprocess the agent spawns.
                if cspec.installGitInterceptor {
                    // Point the in-container git/gh/command interceptor at the host control endpoint
                    // (the loopback control bridge, forwarding to the relayed socket). Shared helper
                    // so every containerized backend wires the interceptor identically.
                    env.merge(
                        CommandInterceptor.hookEnv(
                            host: controlHost, port: port, token: token, sessionID: run.sessionID,
                            commandTracing: ContainerServiceSettings.commandTracingEnabled)
                    ) { _, new in new }
                }
                if let target = TranslationTarget.forSKU(run.model) {
                    guard let proxySocket = cspec.proxySocketHostPath else {
                        throw BackendError.protocolViolation(
                            "Translated Claude session has no container proxy socket")
                    }
                    let provider = oauthTokenProvider ?? { nil }
                    guard await startContainerTokenProxy(
                        containerName: name, socketPath: proxySocket, target: target,
                        tokenProvider: provider)
                    else {
                        throw BackendError.protocolViolation(
                            "Translated Claude session could not start its container proxy")
                    }
                    Self.applyTranslationEnvironment(target: target, to: &env)
                    env["ANTHROPIC_BASE_URL"] =
                        "http://127.0.0.1:\(ContainerSpec.proxyBridgePort)"
                } else {
                    // Claude token proxy: start the host end of the relayed proxy socket and
                    // point the guest `claude` at it via `ANTHROPIC_BASE_URL`, so every request is
                    // re-bearered with a broker-fresh token — fixing mid-turn expiry while the
                    // refresh token stays broker-only. The genuine-Claude path is unchanged.
                    if ContainerServiceSettings.claudeTokenProxyEnabled,
                       let proxySocket = cspec.proxySocketHostPath,
                       let stagedOAuthToken = env["CLAUDE_CODE_OAUTH_TOKEN"],
                       !stagedOAuthToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let oauthTokenProvider,
                       await startContainerTokenProxy(
                           containerName: name, socketPath: proxySocket, target: nil,
                           tokenProvider: oauthTokenProvider) {
                        env["ANTHROPIC_BASE_URL"] =
                            "http://127.0.0.1:\(ContainerSpec.proxyBridgePort)"
                    }
                }
                // Exec inside the running container VM; the returned handle streams the guest
                // process's stdio over vsock and satisfies the same `ProcessHandle` contract as a
                // host spawn, so the decode loop below is identical in-container and on the host.
#if os(macOS)
                let race = SpawnBoundaryRace<any ProcessHandle>()
                let boundaryWork = Task {
                    do {
                        let spawned = try await sandbox.exec(
                            name: name, workdir: cspec.workdir, env: env,
                            argv: [configuration.executable] + args,
                            uid: cspec.runAsUID, gid: cspec.runAsGID)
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
                    ContainerSpawnPhaseHooks.shared.remove(id: attempt.id)
                }
                let boundaryWatchdog = Task {
                    guard let timeout = await attempt.waitForTimeout(boundaryOnly: true) else { return }
                    ContainerSpawnPhaseHooks.shared.remove(id: attempt.id)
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
                        ContainerSpawnPhaseHooks.shared.remove(id: attempt.id)
                        boundaryWork.cancel()
                        boundaryWatchdog.cancel()
                        _ = race.settle(.failure(CancellationError()))
                    }
                }
#else
                handle = try await sandbox.exec(
                    name: name, workdir: cspec.workdir, env: env,
                    argv: [configuration.executable] + args,
                    uid: cspec.runAsUID, gid: cspec.runAsGID)
#endif
            } else {
                var hostEnv = Self.pinnedChildEnv
                    // See the container branch: resolved MCP secrets ride the environment only.
                    .merging(mcpHarnessEnv) { _, new in new }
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
                if CommandInterceptor.hostIsHydrangeaOS {
                    hostEnv.merge(
                        CommandInterceptor.hookEnv(
                            host: controlHost, port: port, token: token,
                            sessionID: run.sessionID, commandTracing: false)
                    ) { _, new in new }
                }
                if let target = TranslationTarget.forSKU(run.model) {
                    guard let base = await ensureHostTranslationProxyBaseURL(target: target) else {
                        throw BackendError.protocolViolation(
                            "Translated Claude session could not start its host proxy")
                    }
                    Self.applyTranslationEnvironment(target: target, to: &hostEnv)
                    hostEnv["ANTHROPIC_BASE_URL"] = base
                } else {
                    // Host-run `claude` reads its OWN credential store, not Nucleic's mediated login,
                    // so a stale external login fails auth. This genuine-Claude branch deliberately
                    // retains the existing API-key gate and mediated OAuth path byte-for-byte.
                    let configuredAPIKey =
                        hostEnv["ANTHROPIC_API_KEY"]
                        ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
                    let usesAPIKey = configuredAPIKey.map {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    } ?? false
                    if !usesAPIKey, let oauthTokenProvider, let token = await oauthTokenProvider(),
                       !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        hostEnv["CLAUDE_CODE_OAUTH_TOKEN"] = token
                        // A static `CLAUDE_CODE_OAUTH_TOKEN` can't rotate for the
                        // life of the process, so a turn outliving the token 401s mid-turn. We
                        // also point `claude` at the loopback proxy, which overwrites the bearer
                        // with a broker-fresh token on every request — the static token above still
                        // lets `claude` start and is simply superseded per request.
                        if ContainerServiceSettings.claudeTokenProxyEnabled,
                           let base = await ensureHostTokenProxyBaseURL(
                               tokenProvider: oauthTokenProvider) {
                            hostEnv["ANTHROPIC_BASE_URL"] = base
                        }
                    }
                }
                let spec = ProcessSpec(
                    executable: configuration.executable,
                    args: args,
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

            // 3. Initial prompt over stdin (NDJSON user message).
            if !run.prompt.parts.isEmpty {
                try handle.writeLine(Self.userMessageLine(for: run.prompt))
            }
            if configuration.closeStdinAfterPrompt {
                handle.closeStdin()
            }
            #if os(macOS)
            // The prompt is in flight: the next expected progress is the model stream. This state,
            // not generic output-idleness, is what makes the 90-second lease eligible to expire.
            containerTurnActivityPublisher?.publish(.modelStreamOpen, expectsActivity: true)
            #endif

            // 4. stderr tail for diagnostics.
            let stderrTail = StderrTail()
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
                    if ProcessInfo.processInfo.environment["NUCLEIC_DEBUG_STDERR"] != nil {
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
            let decoder = ClaudeStreamDecoder()
            // The exact host directory a `host_exec` command runs in for this run — the same
            // `workdir` the host-exec handler uses. Recorded onto each host_exec tool call below so
            // the transcript's in-chat host card resolves `$PWD` to precisely the directory the
            // command ran in, identically to the approval card. Nil when host_exec isn't exposed.
            let hostExecWorkdir = run.allowHostExec ? (run.container?.workdir ?? run.worktree) : nil
            for try await line in handle.stdoutLines {
                if !sawFirstOutput {
                    sawFirstOutput = true
                    _ = spawnAttempt?.markFirstOutput()
                    watchdog?.cancel()  // output flows → the spawn isn't stalled
                }
                capture?.append(line: line)
                if let sessionUUID = UUID(uuidString: run.sessionID.rawValue),
                   let reports = Self.mcpServerReports(
                        fromInitLine: line, launchSpec: advertisedMCP)
                {
                    await MCPContainerStatusBoard.shared.report(
                        sessionID: sessionUUID, containerName: run.container?.name, servers: reports)
                }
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
                    var kind = Self.recordingHostExecCwd(decoded.kind, workdir: hostExecWorkdir)
                    if case .runFinished(let finished) = kind {
                        sawRunFinished = true
                        // A SIGINT (manual Stop) makes the CLI emit an `is_error`
                        // result, which the decoder maps to `.errored`. That's a
                        // deliberate stop, not a failure — remap it so the session
                        // settles as interrupted ("Run stopped"), not errored.
                        let outcome: RunFinished.Outcome =
                            (interruptRequested && finished.outcome == .errored)
                            ? .interrupted : finished.outcome
                        // An armed `nucleic_monitor` means the turn ended to WAIT for that watch
                        // to fire, not because the agent is done or needs you. Tag it so the host
                        // marks the turn "Monitoring…" and suppresses the turn-end notification —
                        // otherwise every monitor tick's re-invoked turn would re-alert.
                        kind = .runFinished(
                            RunFinished(
                                outcome: outcome,
                                finalText: finished.finalText,
                                totalUsage: finished.totalUsage,
                                durationMs: finished.durationMs,
                                waitingOnBackground: await platformTools.hasArmedMonitors))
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
                    if BackendDiagnostics.isSIGKILL(exitCode),
                        let name = activeContainerName, let containerManager
                    {
                        let diagnosis = await containerManager.diagnoseContainerKill(name: name)
                        message = BackendDiagnostics.containerKillMessage(
                            tool: "claude", diagnosis: diagnosis, stderrTail: stderrTail.joined())
                    } else {
                        message = BackendDiagnostics.abnormalExitMessage(
                            tool: "claude", exitCode: exitCode, stderrTail: stderrTail.joined(),
                            containerized: run.container != nil)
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
                        RunFinished(outcome: outcome, waitingOnBackground: await platformTools.hasArmedMonitors)),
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

    static func mcpServerReports(
        fromInitLine line: Data,
        launchSpec: MCPLaunchSpec?
    ) -> [MCPContainerServerReport]? {
        guard let launchSpec,
              let root = try? JSONValue(parsing: line),
              root["type"]?.stringValue == "system",
              root["subtype"]?.stringValue == "init"
        else { return nil }

        let configuredNames = Set(
            (launchSpec.containerLocal.map(\.name) + launchSpec.bridged.map(\.name))
                .filter { $0 != "nucleic" })
        return (root["mcp_servers"]?.arrayValue ?? []).compactMap { server in
            guard let name = server["name"]?.stringValue,
                  configuredNames.contains(name)
            else { return nil }

            let rawStatus = server["status"]?.stringValue ?? "unknown"
            let state: MCPServerStatus.State
            let error: String?
            switch rawStatus {
            case "connected":
                state = .running
                error = nil
            case "failed":
                state = .failed
                if let value = server["error"], !value.isNull {
                    error = value.stringValue ?? value.canonicalString()
                } else {
                    error = rawStatus
                }
            case "pending":
                state = .starting
                error = nil
            default:
                state = .failed
                error = rawStatus
            }
            // Carry the registry id through, so Settings keys the row by the server's real identity
            // instead of by the display name Claude happened to echo back.
            let serverID = launchSpec.containerLocal.first { $0.name == name }?.id
                ?? launchSpec.bridged.first { $0.name == name }?.id
            return MCPContainerServerReport(
                name: name, serverID: serverID, state: state, error: error)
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
            .appendingPathComponent("nucleic-mcp-\(suffix).json")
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

    public nonisolated var supportsStepBoundaries: Bool { configuration.stepBoundaries }

    /// Arm a `defer` for the next tool call and wait until the CLI has parked on it and exited.
    /// The run's stream then ends with no `runFinished` (the turn is paused, not over).
    public func pauseAtNextStep() async throws -> AgentStepCheckpoint {
        guard configuration.stepBoundaries else {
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
        guard configuration.stepBoundaries else {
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
        let run = Self.runSpec(forResume: spec)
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
            .appendingPathComponent("nucleic-step-hook-\(suffix).json")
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
    /// containerized run that named neither gets nil: any host path Nucleic picked would be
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
        #if os(macOS)
        (handle as? ContainerizedProcessHandle)?.setRawActivityObserver(nil)
        containerTurnActivityPublisher?.stop()
        containerTurnActivityPublisher = nil
        if let registration = attachedContainerRunRegistration {
            await containerManager?.unregisterContainerAttachedRun(registration)
            attachedContainerRunRegistration = nil
        }
        #endif
        if let serverToken {
            // Unregister only this run's token; a shared control-container server keeps serving the
            // other sessions in the box. The server itself is never stopped here. One call: token
            // teardown is this site's alone, and `unregister(token:)` already cascades into the
            // bridged namespace, so a second explicit `unregisterBridgedServers` only re-walks a
            // dictionary it just emptied.
            await activeServer.unregister(token: serverToken)
            self.serverToken = nil
        }
        // The MCP launch document is this run's: it names the run's bearer token, so it must not
        // outlive the token that was just retired.
        removeMCPConfigFile()
        settleStepPause()
        runServer = nil
        if let name = activeContainerName {
            await containerManager?.finished(name: name)
            activeContainerName = nil
        }
        self.handle = nil
    }

    #if os(macOS)
    /// Manager-owned emergency replacement settles through the same provider event surface as a
    /// spawn watchdog. The guard makes delivery idempotent against a concurrently settling run.
    private func deliverContainerRestartOutcome(_ outcome: ContainerRestartOutcome) {
        let activityEpochIsCurrent = outcome.activityEpoch.map { epoch in
            containerTurnActivityPublisher?.isCurrentExhaustion(epoch) == true
        } ?? true
        guard let registration = attachedContainerRunRegistration,
              registration.id == outcome.registrationID,
              registration.containerName == outcome.containerName,
              registration.generation.generation == outcome.generation,
              registration.generation.handleID == outcome.handleID,
              activityEpochIsCurrent,
              !sawRunFinished,
              !interruptRequested, !terminating, !spawnStalled
        else { return }
        spawnStalled = true
        handle?.sendSignal(SIGKILL)
        handle?.forceCloseStreams()
        emit(
            .error(AgentError(recoverable: true, message: outcome.message)),
            nativeType: nil)
        sawRunFinished = true
        emit(.runFinished(RunFinished(outcome: .errored)), nativeType: nil)
    }
    #endif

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
        guard let name = activeContainerName, let containerManager else { return }
        Task {
            let diagnosis = await containerManager.diagnoseContainerKill(name: name)
            var controlPlaneDead = false
            if !diagnosis.containerRunning {
                containerSpawnLog.error(
                    "spawn diagnostic container=\(name, privacy: .public) runtime_not_tracking=true")
            } else if diagnosis.probeUnanswered {
                controlPlaneDead = true
                containerSpawnLog.error(
                    "spawn diagnostic container=\(name, privacy: .public) statistics_unanswered=true")
            } else {
                switch await containerManager.probeControlPlane(name: name) {
                case .responsive:
                    containerSpawnLog.info(
                        "spawn diagnostic container=\(name, privacy: .public) control=responsive")
                case .bridgeUnreachable(let detail):
                    controlPlaneDead = true
                    containerSpawnLog.error(
                        "spawn diagnostic container=\(name, privacy: .public) control=bridge_unreachable detail=\(detail, privacy: .public)")
                case .unresponsive:
                    controlPlaneDead = true
                    containerSpawnLog.error(
                        "spawn diagnostic container=\(name, privacy: .public) control=unresponsive")
                case .probeFailed(let why):
                    containerSpawnLog.error(
                        "spawn diagnostic container=\(name, privacy: .public) control=probe_failed detail=\(why, privacy: .public)")
                }
            }
            if controlPlaneDead {
                await containerManager.requestControlPlaneRecovery(name: name)
            }
        }
    }

    /// Whether a stderr line is the `claude -p` background-wait cutoff warning — the CLI announcing it
    /// gave up waiting on still-running background subagents/tasks and is terminating them (so their
    /// work is lost). Matched on the two stable fragments of the CLI's message ("Background tasks still
    /// running …; terminating.") rather than the whole sentence, so a reword of the surrounding text
    /// (e.g. the env-var hint) doesn't silently disable detection. See ``printBackgroundWaitEnv``.
    static func isBackgroundWaitCutoff(_ line: String) -> Bool {
        line.contains("Background tasks still running") && line.contains("terminating")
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

    private func handleApprovalCall(_ call: MCPApprovalServer.ApprovalCall) async
        -> MCPApprovalServer.Reply
    {
        #if os(macOS)
        // The control request reached the host, so transport progress occurred. Its handler may
        // legitimately wait for a human, and the approved tool may itself be quiet for a long time,
        // so output silence is not leaseable again until a decoded tool result reopens the model.
        containerTurnActivityPublisher?.publish(.pendingControl, expectsActivity: false)
        #endif
        // Provider-native asynchronous tools feed a synthetic task notification back into the
        // still-open `claude -p` process. If the model has already delivered what reads as its final
        // answer, that late notification starts another model pass and makes the session appear to
        // restart by itself. Nucleic has an explicit, lifecycle-aware cross-turn mechanism
        // (`nucleic_monitor`) for work that genuinely needs to wake a later turn; keep the provider's
        // implicit callbacks out of the single-shot turn altogether. This must run before cached
        // always-rules / Auto, so neither can re-enable the incompatible path.
        if let denial = Self.nativeBackgroundToolDenial(
            toolName: call.toolName, input: call.input)
        {
            return .deny(message: denial)
        }

        // Block the provider-native `Monitor` tool. It can't work under Nucleic's single-shot turn
        // model: each turn is one foreground `claude -p` process that exits at end of turn, so there
        // is no harness loop to re-invoke the agent when a monitor fires — and because Nucleic pins
        // the print background-wait ceiling to "wait indefinitely", a *persistent* native monitor
        // would hang the turn forever at wind-down. Steer to `nucleic_monitor`, whose watch the host
        // owns across turns and delivers as fresh turns. Fall back to foreground-wait guidance if the
        // replacement isn't wired for this session.
        if call.toolName == "Monitor" {
            if await platformTools.hasMonitorSink {
                return .deny(message:
                    "The native Monitor tool doesn't work here: this environment runs each turn as a "
                        + "single foreground process, so nothing re-invokes you when a monitor fires "
                        + "(and a persistent one would hang the turn). Use Nucleic's `nucleic_monitor` "
                        + "tool instead — pass the same `command` plus a short `description`; it runs "
                        + "the watch outside your turn and delivers each batch of output to you as a "
                        + "new turn in this chat, waking you exactly as you expect. Arm it and end "
                        + "your turn; you don't need to wait.")
            }
            return .deny(message:
                "The native Monitor tool doesn't work here: this environment runs each turn as a "
                    + "single foreground process, so nothing re-invokes you when a monitor fires. If "
                    + "you need to wait for an external event, wait for it *within this turn* — e.g. a "
                    + "foreground shell loop that sleeps and re-checks. Don't use background Bash "
                    + "or end your turn expecting to be resumed automatically.")
        }

        if blockNativeSubagentSpawns, call.toolName == "Task" || call.toolName == "Agent" {
            return .deny(message:
                "Delegation must go through Nucleic's `nucleic_worker` tool so Nucleic can "
                    + "run the worker as an observed session (shown in the Subagents panel) and enforce "
                    + "the configured worker model. Call `nucleic_worker` with a short task label and "
                    + "a complete, self-contained worker prompt — it works just like the Task tool.")
        }

        // Misrouted-prompt guard (docs/PROJECT_MISROUTE.md): the first touch of a file belonging to
        // a *different* Nucleic project means the prompt was almost certainly typed in the wrong
        // project. Refuse the call — ahead of the locks, the always-rule cache and auto-approve, so
        // nothing can wave it through — while the store raises the in-composer card and halts the
        // run. It fires on reads too, which is what makes the halt land before any edit.
        if let match = await projectMisrouteMatch(call) {
            return .deny(message: ProjectMisroutePrompt.denial(match: match))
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
            // Without a coordinator (tests / early startup) there is no lock to take, so the
            // unlockable-target refusal is all that's left — it is a rule about the command, not
            // about contention, and must not fail open with the arbitration.
            let clearance: EditClearance
            if let editGate {
                clearance = await editGate.clearShellWrites(
                    session: sessionID ?? SessionID(rawValue: "unknown"), command: command,
                    workdir: agentShellWorkdir, toolCallID: call.toolUseID)
            } else if let reason = WorktreeMutationGuard.denialReason(command: command) {
                clearance = .deny(reason: reason)
            } else {
                clearance = .clear
            }
            if let reason = clearance.denialReason { return .deny(message: reason) }
        }

        // Conflict pre-check (internal project management): edit-class tools are routed here
        // even in auto mode. Before the edit lands, ask Nucleic whether the target file
        // overlaps another active agent's work. Runs ahead of the always-rule cache so an
        // "always allow" rule can't slip a conflicting edit past.
        let editPaths = RiskClassifier.editedPaths(toolName: call.toolName, input: call.input)
        if let editGate, !editPaths.isEmpty {
            // Arbitrate EVERY edit-class call so each touched file acquires its own lock — not
            // just the first edit of the turn. (A prior per-turn `conflictOverridden` latch
            // suppressed arbitration after the first grant, leaving every later file unlocked
            // and free for a parallel session to edit, which surfaced as autoship merge
            // conflicts.) Re-arbitrating is cheap: a file this session already holds re-grants
            // instantly via the LockManager fast-path, and a contended file correctly blocks.
            //
            // The port maps the arbitration outcome to the agent-facing refusal. A refusal that
            // carries its own notice states a specific reason (an Orchestra worker reaching outside
            // its assigned file scope, LOCKING §11.3; an update-on-grant merge conflict, §4.5) and
            // beats the generic contention text. Neither generic refusal tells the agent to *stop*:
            // real contention never reaches here (`acquire` parks the call until the holder's work
            // lands), so they fire only on a user's own decision, and a "stop now" is a directive the
            // agent obeys literally. A granted lock whose update-on-grant pulled a parent change
            // into a targeted file blocks THIS edit once with the re-ground notice (LOCKING §4.5);
            // the lock is held, so the retry re-grants instantly and proceeds.
            let clearance = await editGate.clearEdit(
                session: sessionID ?? SessionID(rawValue: "unknown"), task: "", files: editPaths,
                toolCallID: call.toolUseID)
            if let reason = clearance.denialReason { return .deny(message: reason) }
        }

        // `AskUserQuestion` and `ExitPlanMode` collect deliberate user decisions rather than
        // merely gating an action. The former needs choices folded into `updatedInput`; the latter
        // must let the user accept, reject, or return revision feedback. A shell command that
        // commits, pushes, or posts to GitHub joins them: it signs the user's name to something
        // others read. None of the three may be answered by an old "allow always" rule or by Auto
        // mode.
        let requiresExplicitUserDecision = NucleicApprovalPolicy.requiresExplicitUserDecision(
            toolName: call.toolName, input: call.input)

        // Always-rule short-circuit: auto-answer without surfacing (RUNTIME §5).
        if !requiresExplicitUserDecision,
            let cached = await approvals.cachedDecision(toolName: call.toolName, input: call.input)
        {
            return ClaudeDecisionMapping.reply(for: cached.decision, originalInput: call.input)
        }

        // Nucleic-managed Auto uses the same risk policy as Codex and ACP. Destructive,
        // unknown, and user-input-collection calls still surface explicitly.
        if NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: autoApprove,
            risk: RiskClassifier.classify(toolName: call.toolName, input: call.input),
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
            title: RiskClassifier.title(toolName: call.toolName, input: call.input),
            risk: RiskClassifier.classify(toolName: call.toolName, input: call.input),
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

    /// Ask the store whether this call reaches into another Nucleic project — the misrouted-prompt
    /// guard (docs/PROJECT_MISROUTE.md). Named tools hand over their path arguments directly; Bash
    /// goes through `WorktreeMutationGuard`'s parse, which reads the pipeline rather than guessing
    /// at an argument name. Fail-open: no coordinator, no session, or nothing named → `nil`.
    private func projectMisrouteMatch(
        _ call: MCPApprovalServer.ApprovalCall
    ) async -> ProjectMisrouteMatch? {
        guard let conflictCoordinator, let sessionID else { return nil }
        if call.toolName == "Bash", let command = call.input["command"]?.stringValue {
            return await conflictCoordinator.checkProjectScope(
                sessionID: sessionID, command: command, workdir: agentShellWorkdir)
        }
        let paths = RiskClassifier.referencedPaths(toolName: call.toolName, input: call.input)
        return await conflictCoordinator.checkProjectScope(sessionID: sessionID, paths: paths)
    }

    /// Reject provider-native tools whose completion is delivered as an unsolicited message to the
    /// model. Claude keeps `-p` alive for those tasks after an apparent final answer; a late callback
    /// then triggers another inference pass, which users experience as a session spontaneously
    /// restarting. Foreground Bash remains available, as does Nucleic's explicit `nucleic_monitor`
    /// bridge for a deliberate cross-turn wake.
    static func nativeBackgroundToolDenial(toolName: String, input: JSONValue) -> String? {
        let isBackgroundBash =
            toolName == "Bash" && input["run_in_background"]?.boolValue == true
        let isScheduledCallback = toolName == "ScheduleWakeup" || toolName == "CronCreate"
        guard isBackgroundBash || isScheduledCallback else { return nil }

        return "This provider-native background callback is disabled in Nucleic because its late "
            + "completion message can re-invoke the model after it has already answered, making the "
            + "session appear to restart itself. Keep the work in the foreground if this turn must "
            + "wait for it. If the work should outlive this turn, use `nucleic_monitor`; it is "
            + "Nucleic's lifecycle-aware cross-turn wake mechanism."
    }

    // MARK: - Human-decision bridges

    /// Present an agent's Markdown plan through the shared approval coordinator and translate the
    /// ordinary Nucleic decision back into the plan tool's explicit three-way result.
    private func handlePlanReviewCall(
        _ call: MCPApprovalServer.PlanReviewCall
    ) async -> PlanReviewResult {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: PlanReview.toolName,
            input: call.input,
            title: "Review plan",
            risk: .readOnly,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow, .allowAlways:
            return .approved
        case .deny(let reason):
            if let feedback = PlanReview.revisionFeedback(from: reason) {
                return .revise(feedback: feedback)
            }
            return .denied(
                message: reason ?? "The user denied the plan. Do not begin implementation.")
        case .cancelRun:
            interruptRequested = true
            handle?.sendSignal(SIGINT)
            return .denied(message: "The user cancelled the run. Do not begin implementation.")
        }
    }

    /// Put the agent's multiple-choice questions in front of the human and block until they answer —
    /// Nucleic's provider-neutral `AskUserQuestion`.
    ///
    /// It deliberately raises an approval whose `toolName` is `AskUserQuestion`, because that is what
    /// every one of Nucleic's question surfaces keys on: the Mac `AskUserQuestionBar` wizard, the iOS
    /// card, the "Question(s) Asked" status, and the settled transcript card. So a Codex or Grok
    /// orchestrator's question renders exactly like Claude's built-in one, with no new UI.
    ///
    /// Unlike a permission gate this can never be auto-answered: the handler goes straight to
    /// `waitForDecision` without consulting the always-rule cache or auto-approve policy (which
    /// `NucleicApprovalPolicy.requiresExplicitUserDecision` excludes `AskUserQuestion` from anyway), so
    /// a question always reaches a person. The answers ride back in the decision's `updatedInput` — the
    /// same channel the Claude CLI expects — and are read out of it here.
    private func handleAskUserCall(_ call: MCPApprovalServer.AskUserCall) async -> AskUserResult {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: AskUserQuestion.toolName,
            input: call.input,
            title: call.questions.first?.question ?? "The agent has a question",
            // Answering a question changes nothing on its own; the risk of the *work* is gated where
            // that work happens.
            risk: .readOnly,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .deny(let reason):
            return .declined(
                message: reason ?? "The user dismissed the question; proceed on your best judgment.")
        case .cancelRun:
            interruptRequested = true
            handle?.sendSignal(SIGINT)
            return .declined(message: "The user cancelled the run.")
        case .allow(let updatedInput):
            guard let updatedInput else {
                return .declined(
                    message: "The user allowed the question without choosing an answer; proceed on "
                        + "your best judgment.")
            }
            let answers = Self.askUserAnswers(from: updatedInput, questions: call.questions)
            return answers.isEmpty
                ? .declined(
                    message: "The user answered without selecting an option; proceed on your best "
                        + "judgment.")
                : .answered(answers: answers)
        case .allowAlways:
            // No surface offers "always" for a question, but if one ever did there is nothing to read.
            return .declined(
                message: "No answer was recorded for the question; proceed on your best judgment.")
        }
    }

    /// Read the user's picks out of an answered `AskUserQuestion` payload, in the order the questions
    /// were asked. Mirrors `AskUserQuestion.updatedInput`: `answers` is keyed by the exact question
    /// text, with a string for a single-select and an array for a `multiSelect`. Questions the user
    /// left blank are omitted.
    static func askUserAnswers(
        from updatedInput: JSONValue, questions: [AskUserQuestion.Question]
    ) -> [(question: String, labels: [String])] {
        guard let answers = updatedInput["answers"] else { return [] }
        return questions.compactMap { question in
            guard let recorded = answers[question.question] else { return nil }
            let labels: [String]
            if let array = recorded.arrayValue {
                labels = array.compactMap { $0.stringValue }.filter { !$0.isEmpty }
            } else if let single = recorded.stringValue, !single.isEmpty {
                labels = [single]
            } else {
                labels = []
            }
            return labels.isEmpty ? nil : (question: question.question, labels: labels)
        }
    }

    // MARK: - Host exec bridge (HOST_EXEC)

    /// Gate a call to a user-configured host MCP server through Nucleic's shared approval surface,
    /// cancelling *this* backend's own process when the user picks "cancel the run".
    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall
    ) async -> MCPBridgedToolDecision {
        await handleBridgedToolApproval(call) { [weak self] in
            await self?.interruptForBridgedCancel()
        }
    }

    /// The interrupt half of the shared approval flow, as Claude itself performs it.
    private func interruptForBridgedCancel() {
        interruptRequested = true
        handle?.sendSignal(SIGINT)
    }

    /// Gate a call to a user-configured MCP server through Nucleic's shared approval surface.
    ///
    /// Shared by every backend. Codex and ACP nest this runtime for its Nucleic tool surface but run
    /// the agent in a process of their own, so they pass this as `registerNucleicTools`'
    /// `bridgedApproval` with an `onCancel` that interrupts *their* process — routing "cancel the
    /// run" at a Claude that is not running the session would cancel nothing the user can see.
    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall,
        onCancel: @Sendable () async -> Void
    ) async -> MCPBridgedToolDecision {
        let input = call.arguments ?? .object([:])
        let risk = MCPToolRisk.risk(for: call.annotations)

        // The external MCP boundary is not a filesystem path, so the project-misroute and lock
        // policies intentionally do not apply here. The upstream server owns the action after this
        // explicit tool-level gate.
        if call.approvalMode == .autoAllow {
            return MCPBridgedToolPolicy.preDecision(
                call: call, autoApprove: autoApprove, remembered: { _, _ in false }) ?? .allow
        }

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
            // Approval surfaces render JSONValue with prettyString(), keeping the exact upstream
            // arguments visible while preserving the same value for remembered-rule matching.
            input: input,
            title: title,
            risk: risk,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow:
            return .allow
        case .allowAlways:
            // The normal approval surfaces answer this button with `.toolName`, which the shared
            // coordinator records under call.qualifiedName. Destructive calls never offer the
            // button and the policy above never consults a remembered rule for them.
            return .allow
        case .deny(let reason):
            return .deny(reason: reason ?? "The user denied this MCP tool call.")
        case .cancelRun:
            await onCancel()
            return .deny(reason: "The user cancelled the run.")
        }
    }

    /// Records the run's host `cwd` onto a `host_exec` tool call event, so the transcript's in-chat
    /// host card resolves `$PWD`-style substitutions to the exact directory the command ran in — the
    /// same value the approval card uses (the agent's raw tool call carries only `command`/`reason`).
    /// A no-op for every other event/tool, when host_exec isn't exposed (`workdir == nil`), or when a
    /// `cwd` is already present — so it's idempotent across the started/completed pair for one call.
    static func recordingHostExecCwd(_ kind: AgentEvent.Kind, workdir: String?) -> AgentEvent.Kind {
        guard let workdir else { return kind }
        func enrich(_ call: ToolCall) -> ToolCall {
            guard call.name == MCPApprovalServer.qualifiedHostExecToolName,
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
        if let platformToolEventSink {
            platformToolEventSink(kind, nativeType)
            return
        }
        platformEventPort.emit(kind, nativeType: nativeType, at: configuration.now())
    }

    /// Forward a ground-truth git op reported by the in-container interceptor shim (hopped onto
    /// this actor from the fire-and-forget `/git-event` handler) to the host via the shared
    /// `ConflictCoordinator`. `AppStore` owns the
    /// semantics: releasing file locks the moment a merge lands ([[git-event]] → the lock
    /// system) and recording an agent-performed merge as an autoship ship. Best-effort: dropped
    /// when there's no coordinator (pipeline tests).
    private func handleGitReport(_ call: MCPApprovalServer.GitReportCall) async {
        guard let sessionID, let editGate else { return }
        await editGate.observe(.gitOp(argv: call.argv, exitCode: call.exitCode), session: sessionID)
    }

    /// Forward a ground-truth `gh` action reported by the in-container interceptor shim to the host
    /// via the shared `ConflictCoordinator` — the same seam as `handleGitReport`. `AppStore` records
    /// the agentic GitHub action (open/merge a PR, cut a release, …) in the Control activity feed.
    /// Best-effort: dropped when there's no coordinator (pipeline tests).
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

    /// Decide whether the in-container `git` shim may commit or push — the sibling seam
    /// (`POST /git-gate`) standing in front of anything that lands under the user's name. Reads and
    /// non-writing ops resolve `.allow` without prompting; a commit or push surfaces an approval
    /// card and suspends here until the user answers. See ``GitPublishGate``.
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

    /// Forward a non-git command the interceptor reported (shim or bash tracer) to the host via
    /// the shared `ConflictCoordinator` — the same seam `handleGitReport` uses. `AppStore` owns the
    /// semantics: classify, gate to Nucleic Control sessions, and record into the command-activity
    /// feed + structured log. Best-effort: dropped when there's no coordinator (pipeline tests).
    private func handleCommandReport(_ call: MCPApprovalServer.CommandReportCall) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeCommand(sessionID: sessionID, call: call)
    }

    /// Forward a hydrashell agent-shell event (`/shell-event`) to the host via the shared
    /// `ConflictCoordinator` — the same seam as `handleCommandReport`. `AppStore` owns the
    /// semantics: converge exec events onto the command/git/gh feeds and log shell state changes
    /// (docs/HYDRASHELL.md §9). Best-effort: dropped when there's no coordinator (pipeline tests).
    private func handleShellReport(_ calls: [MCPApprovalServer.ShellReportCall]) async {
        guard let sessionID, let conflictCoordinator else { return }
        await conflictCoordinator.observeShellEvents(sessionID: sessionID, calls: calls)
    }

    /// NDJSON user-message envelope (ADAPTERS §1.3 — pinned by the M0 live capture).
    static func userMessageLine(for input: AgentInput) -> Data {
        var blocks: [JSONValue] = []
        for part in input.parts {
            switch part {
            case .text(let text):
                blocks.append(.object(["type": .string("text"), "text": .string(text)]))
            case .context(let label, let body):
                blocks.append(
                    .object(["type": .string("text"), "text": .string("[\(label)]\n\(body)")]))
            case .attachment(let attachment):
                // Attachments are normally materialized to disk and folded into the text before a
                // turn reaches any backend (`AppStore.materializeRemoteAttachments`), so this is a
                // defensive fallback: reference the file by name rather than drop it silently.
                blocks.append(.object([
                    "type": .string("text"),
                    "text": .string("[Attached file: \(attachment.filename)]")]))
            }
        }
        let line = JSONValue.object([
            "type": .string("user"),
            "message": .object(["role": .string("user"), "content": .array(blocks)]),
        ])
        return (try? line.encodedData()) ?? Data()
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
