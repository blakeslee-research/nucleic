import Foundation
import HydrangeaCore
import HydrangeaPluginClaude
#if canImport(os)
import os
#endif

private let containerSpawnLog = Logger(subsystem: "com.nucleic", category: "container.spawn")

// `MCPBridgedRegistration` (what registering a run's bridged MCP servers did) moved to
// `Runtime/NucleicProductTools.swift` with the registration itself.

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

/// Env-carried reporting seam through the existing ContainerManager/SandboxEngine signature. The
/// app's `SandboxEngine.exec` boundary (`NucleicExecConventions`) strips this key from the child's
/// environment and subscribes the attempt through ``phaseObserver(attemptID:)`` to the engine's
/// `WorkspaceExec.onPhaseReport` (C1 D1), so the engine itself never reads the key.
///
/// The Claude backend no longer installs here (A2 P9 prep): its spawn attempt observes the exec
/// through the workspace port (`launch(_:in:as:observing:)` with a ``WorkspaceSpawnObservation``),
/// so only the app's env convention and ``spawnPhase(for:)`` remain. Both are app-side and leave
/// this file when Claude becomes a plugin (P9d).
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

    /// The engine-side observer for one spawn attempt's exec, or `nil` when the exec carries no
    /// attempt. Engine phases map onto the attempt's phases one for one; `.started` has no spawn
    /// phase of its own (the attempt advances on its own evidence from there) and is dropped.
    func phaseObserver(attemptID: String?) -> (@Sendable (WorkspaceExecPhaseReport) -> Void)? {
        guard let attemptID else { return nil }
        return { [self] report in
            guard let phase = Self.spawnPhase(for: report.phase) else { return }
            self.report(id: attemptID, phase: phase, generation: report.generation)
        }
    }

    static func spawnPhase(for phase: WorkspaceExecPhase) -> SpawnAttemptPhase? {
        switch phase {
        case .reserving: return .reserving
        case .dialing: return .dialing
        case .starting: return .starting
        case .started: return nil
        }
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

        /// Developer setting for the step-boundary flags (this one and the Codex app-server's).
        /// Tri-state like `HydrangeaCutoverSwitch`: `NUCLEIC_STEP_BOUNDARIES` (env) wins over the
        /// `nucleic.runtime.stepBoundaries` UserDefaults string; `on`/`1`/`true`/`yes` enable,
        /// `off`/`0`/`false`/`no` disable (an off-word in env beats an on-word in defaults), and
        /// anything else leaves ``compiledDefault`` (off).
        public enum StepBoundarySetting {
            public static let envKey = "NUCLEIC_STEP_BOUNDARIES"
            public static let defaultsKey = "nucleic.runtime.stepBoundaries"
            public static let compiledDefault = false

            public static func explicitSetting(
                environment: [String: String] = ProcessInfo.processInfo.environment,
                defaults: UserDefaults = .standard
            ) -> Bool? {
                let raw = environment[envKey] ?? defaults.string(forKey: defaultsKey)
                switch raw?.lowercased() {
                case "on", "1", "true", "yes": return true
                case "off", "0", "false", "no": return false
                default: return nil
                }
            }

            public static func resolve(
                environment: [String: String] = ProcessInfo.processInfo.environment,
                defaults: UserDefaults = .standard
            ) -> Bool {
                explicitSetting(environment: environment, defaults: defaults) ?? compiledDefault
            }

            /// Read once per launch: the flag must not flip under a running session.
            public static let launchValue: Bool = resolve()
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
            stepBoundaries: Bool = StepBoundarySetting.launchValue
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
    /// The approval server a nested Codex, Grok or ACP runtime registers its tools on. This backend's
    /// own runs lease their server from the host's tool endpoint instead (``leasedEndpoint``).
    private let approvalServer: MCPApprovalServer
    /// Vends the shared, token-multiplexed server for a Nucleic Control container, so every session
    /// in that shared box reaches us at the container's single relayed control socket, and the
    /// container's token proxy. A backend without a host builds its private endpoint over it; `nil`
    /// (tests, host-only setups) → that endpoint gets a registry of its own.
    private let approvalServerRegistry: ApprovalServerRegistry?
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
    /// The host tool endpoint this backend's own runs lease from (platform plan A2, P5): the host's when
    /// one was threaded in, else a private one over this backend's own services. Nil until the first
    /// run. Every backend resolves it through ``NucleicToolEndpoint/resolved`` and holds only the port.
    private var leasedEndpoint: (any HydrangeaToolEndpointPort)?
    /// The lease the live run holds; released by `teardownRun()`.
    private var activeLease: ToolEndpointLease?
    /// Name of the container the current run executes in (for the token proxy and diagnostics).
    private var activeContainerName: String?
    /// The workspace port this run's container launched through (A2 P6) and the workspace it holds;
    /// `teardownRun()` releases it, which arms the container's idle timer.
    private var runWorkspaces: (any HydrangeaWorkspaceExecPort)?
    private var runWorkspace: PreparedWorkspace?
    #if os(macOS)
    /// The run's generation-scoped attachment; the host settles an emergency stop through it.
    private var runAttachment: WorkspaceRunAttachment?
    /// The attachment's turn-activity feed (D2's 90-second expected-activity lease, host-owned).
    private var containerTurnActivityPublisher: BackendRunActivity?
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
    public private(set) var backendSessionID: String?

    /// The directory the agent's Bash tool runs in — the session container's workdir when
    /// sandboxed, else the host worktree. Set at run start and used to resolve a shell command's
    /// relative write targets into lockable paths before the command runs (docs/HYDRASHELL.md §5.2).
    private var agentShellWorkdir: String?
    /// Ordered hand-off from the platform tools into this run's event stream; see
    /// ``PlatformToolEventPort``. `continuation` and `sessionID` below keep it current.
    private let platformEventPort = PlatformToolEventPort(backend: .claudeCode)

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
        host: (any HydrangeaRuntimeHost)? = nil,
        hostFactory: (any BackendHostFactory)? = nil
    ) {
        self.configuration = configuration
        self.processHost = hostFactory.map { ProcessHost(core: $0.makeProcessHost()) } ?? processHost
        self.approvalServer = approvalServer
        self.approvals = approvals
        self.containerManager = containerManager
        self.macVMManager = macVMManager
        self.conflictCoordinator = conflictCoordinator
        self.host = host ?? hostFactory
        self.approvalServerRegistry = approvalServerRegistry
        self.oauthTokenProvider = oauthTokenProvider
    }

    /// The user resolved a live stall alert from the transcript: `kill` tears down the command's whole
    /// process tree, otherwise the alert is just dismissed. See ``NucleicPlatformTools``.
    public func resolveProcessStall(stallID: String, kill: Bool) async {
        guard let endpoint = leasedEndpoint, let sessionID else { return }
        await endpoint.resolveProcessStall(session: sessionID, stallID: stallID, kill: kill)
    }

    /// Kill every armed `nucleic_monitor` watch because the *user* said so (``AgentBackend/stopArmedMonitors()``).
    /// Returns each stopped watch's description.
    public func stopArmedMonitors() async -> [String] {
        guard let endpoint = leasedEndpoint, let sessionID else { return [] }
        return await endpoint.stopArmedMonitors(session: sessionID)
    }

    /// Whether a `nucleic_monitor` watch is armed for this session. The watches belong to the leased
    /// tools, so a backend that has not leased any has none.
    private func monitorsArmed() async -> Bool {
        guard let endpoint = leasedEndpoint, let sessionID else { return false }
        return await endpoint.hasArmedMonitors(session: sessionID)
    }

    /// Whether this session's `nucleic_monitor` tool has a sink, wherever the tools live.
    private func monitorSinkWired() async -> Bool {
        guard let endpoint = leasedEndpoint, let sessionID else { return false }
        return await endpoint.hasMonitorSink(session: sessionID)
    }

    /// The endpoint this backend leases its runs' tools from. See ``leasedEndpoint``.
    ///
    /// A backend without a host (tests, the spike) gets an endpoint of its own over the same services
    /// and tool limits it was built with, whose brokers hand back this backend's coordinator.
    private func resolveToolEndpoint() -> any HydrangeaToolEndpointPort {
        if let leasedEndpoint { return leasedEndpoint }
        let endpoint = NucleicToolEndpoint.resolved(
            host: host, processHost: processHost, containerManager: containerManager,
            macVMManager: macVMManager, conflictCoordinator: conflictCoordinator,
            approvalServerRegistry: approvalServerRegistry, approvals: approvals,
            configuration: NucleicPlatformToolConfiguration(configuration))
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

    /// The `--allowedTools` entries for the host's tools that the lease actually advertises
    /// (`ClaudeCommandLine.leasedAllowedTools`, A2 P9d): the pre-rename worker spelling rides along
    /// with the current one.
    static func leasedAllowedTools(
        _ candidates: [String], advertised: [AdvertisedTool], serverName: String
    ) -> [String] {
        ClaudeCommandLine.leasedAllowedTools(
            candidates, advertised: advertised, serverName: serverName,
            aliases: [
                MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName:
                    MCPApprovalServer.qualifiedOrchestraWorkerToolName
            ])
    }

    /// The launch switches that remove the native tools in `roles` from Claude's built-in set
    /// (`ClaudeCommandLine.nativeLaunchArguments`; the spelling `NativeSubagentPolicy` keeps).
    static func nativeLaunchArguments(blocking roles: Set<NativeToolRole>) -> [String] {
        ClaudeCommandLine.nativeLaunchArguments(blocking: roles)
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
        guard MCPApprovalServer.isSkippable(toolName: call.name),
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
            // The leased tools are the host's, held per session: unsubscribe their Obsidian watches,
            // kill armed `nucleic_monitor` watches (their processes are not the CLI's, so they would
            // outlive the session as orphans), stop the VM hydrashell-spool poller and reap in-flight
            // host and scratch-container commands. Before the `handle` guard below, which returns
            // early for a session with no live CLI process: none of that may outlive the session.
            await endpoint.endSession(sessionID)
        } else {
            // Release this backend's OWN approval server — its loopback TCP listener (host runs) or
            // its per-session control socket (per-session containers), which would otherwise linger
            // on disk after the session ends. Never the registry's shared server: other sessions in
            // that container are still using it.
            await approvalServer.stop()
        }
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
        if let endpoint = leasedEndpoint, let lease = activeLease {
            await endpoint.release(lease)
            activeLease = nil
            serverToken = nil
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
        // This proxy serves only this backend's session, so its serves are that session's
        // credential reads (C3 A6): the label and consumer reach the trace, never the token.
        if let session = sessionID {
            await proxy.setCredentialServedObserver(Self.brokerObserver(session: session))
        }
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
            tokenProvider: { nil },
            upstream: host.map {
                TranslatingUpstream.make(target: target, credentialPort: $0.credentials)
            } ?? TranslatingUpstream.make(target: target))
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
        environment["ANTHROPIC_API_KEY"] = NucleicCredentialPort.translatedAPIKeyPlaceholder
        environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
        environment["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = target.backgroundModelID
        environment["ANTHROPIC_DEFAULT_OPUS_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_SONNET_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_DEFAULT_FABLE_MODEL"] = target.upstreamModelID
        environment["ANTHROPIC_SMALL_FAST_MODEL"] = target.backgroundModelID
        environment["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"] = "1"
    }

    /// Trace label of a Claude subscription token a broker served to a session.
    nonisolated static let brokerCredentialLabel = "claude-oauth-token"

    /// The observer a session-bound proxy reports through (C3 A6).
    nonisolated static func brokerObserver(session: SessionID)
        -> ClaudeTokenProxy.CredentialServedObserver
    {
        { consumer in
            BrokerCredentialTap.emit(session, label: brokerCredentialLabel, consumer: consumer)
        }
    }

    /// `provider` with this session's attribution: a successful read reports the token as served to
    /// `session`. The container path's shared listener keeps only its FIRST lessee's provider (see
    /// `ApprovalServerRegistry.acquireTokenProxy`), so only that lessee is attributed; a later
    /// lessee's requests are unattributed, and the first lessee's trace also records what they read.
    nonisolated static func brokerAttributed(
        _ provider: @escaping @Sendable () async -> String?, session: SessionID?
    ) -> @Sendable () async -> String? {
        guard let session else { return provider }
        return {
            let token = await provider()
            if let token, !token.isEmpty {
                BrokerCredentialTap.emit(
                    session, label: brokerCredentialLabel,
                    consumer: ClaudeTokenProxy.credentialConsumer)
            }
            return token
        }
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
        // The container's translated lanes read provider keys through the threaded host's
        // credentials, as the host-run translation proxy does; no host = the app's own stores.
        let acquired = await approvalServerRegistry.acquireTokenProxy(
            for: containerName, socketPath: socketPath, target: target,
            credentialPort: host?.credentials,
            tokenProvider: Self.brokerAttributed(tokenProvider, session: sessionID))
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
        guard ClaudePrewarmSettings.enabled, warmProcess == nil, handle == nil,
              request.run.sessionID == request.identity.sessionID,
              request.run.worktree == request.identity.worktree,
              !request.identity.backendSessionID.isEmpty,
              let nativeBytes = FileManager.default.contents(atPath: request.identity.nativePath)
        else { throw AgentPrewarmError.unavailable }
        let token = AgentPrewarmHandle(identity: request.identity)
        let gate = AgentPrewarmGate()
        warmCredentialEnvironment = nil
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
        if let host {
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
            // the server (sessions that share a Nucleic Control container share ONE token-multiplexed
            // server, so they can share that container's single relayed control socket; a host run or
            // a per-session sandbox gets one of its own), mints the bearer token, and registers every
            // tool and route the host serves for this run: the platform tools, the product tools, the
            // git/gh/command/shell report routes and the publish gates. This backend contributes only
            // its own gate (`approve`), the transcript hand-off and the run-cancel callback.
            let endpoint = resolveToolEndpoint()
            // The run is containerized when it carries a container spec and the workspace port it
            // launches through serves containers (A2 P9 prep: the port answers, not the manager).
            let workspacePort = NucleicWorkspaceExec.resolved(
                host: host, processHost: processHost, containerManager: containerManager,
                endpoint: endpoint)
            let containerized = run.container != nil && workspacePort.servesContainers
            let placement: WorkspacePlacement
            if containerized, let cspec = run.container {
                placement = .container(cspec)
            } else {
                placement = .host
            }
            // The cards the leased tools raise are the ones this backend's `respond` resolves
            // (`leaseForRun` adopts this backend's coordinator and tool limits first).
            let eventPort = platformEventPort
            let now = configuration.now
            let lease = try await endpoint.leaseForRun(
                run, backend: .claudeCode, placement: placement, approvals: approvals,
                configuration: NucleicPlatformToolConfiguration(configuration),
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
            // The step hook below registers on the server the lease landed on; the workspace port binds
            // a container's control socket to that server itself.
            guard let server = await endpoint.leasedServer(lease) as? MCPApprovalServer,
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
            // its control plane up under a lease, in the platform's required order
            // (``ContainerControlPlane`` — relay-then-bind on macOS, gateway-TCP bind-then-create on
            // Windows), and notes the relayed socket for host shells (A2 P6). The container's init
            // also launches the in-guest control bridge the child reaches us through.
            if containerized, let cspec = run.container {
                let workspaces = workspacePort
                runWorkspaces = workspaces
                #if os(macOS)
                // Arm before bringUp: VM reservation/create/start and control-plane binding are
                // spawn work too, and must not be able to hang outside the phase watchdog. The
                // attempt observes the exec's phases through the port at launch (`observing:`).
                let attempt = SpawnAttempt(containerName: cspec.name)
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
                #if os(macOS)
                // The attachment stamps the spawn attempt with its generation as the exec starts.
                let attachment = await workspaces.attachRun(ready) { [weak self] loss in
                    await self?.deliverWorkspaceRunLoss(loss)
                }
                runAttachment = attachment
                containerTurnActivityPublisher = attachment.map {
                    BackendRunActivity(workspaces: workspaces, attachment: $0)
                }
                #endif
            }

            // 1. Transport: a containerized child rides the per-platform control plane
            // ``ContainerControlPlane`` bound above (relayed unix socket on macOS — no IP
            // listener at all, so macOS raises no incoming-connection / local-network
            // prompts; interface-scoped gateway TCP on Windows). The agent + interceptor
            // shims reach us via the in-guest loopback bridge either way, so the control
            // endpoint is `127.0.0.1:<bridge port>` inside the guest, which is the URL the lease
            // names. A host (non-container) run keeps the loopback TCP listener the lease bound.
            // Host spawns (host_exec) under hydrashell post shell events straight to the relayed
            // socket from the host filesystem (HYDRASHELL.md §7.7.3; nil on Windows, §9.4): the
            // workspace port's `prepare` noted it on the endpoint.
            if configuration.stepBoundaries {
                stepTracker = ClaudeStepBoundary.Tracker()
                stepRun = run
                stepCheckpoint = nil
                await server.registerClaudePreToolUse(token: token) { [weak self] call in
                    await self?.handleStepHook(call) ?? .proceed
                }
            }
            // A bridged server that could not be registered has no virtual path, so the lease left it
            // out of both the config document and `servers` (M5), which the pre-allow list below
            // reads; the note explaining why is already in the transcript.
            let mcpConfig = lease.mcpConfigJSON
            // The launch spec as advertised, for the init-line server report below.
            let skippedNames = Set(lease.skipped.map(\.name))
            let advertisedMCP: MCPLaunchSpec? = {
                var spec = run.mcp
                spec?.bridged.removeAll { skippedNames.contains($0.name) }
                return spec
            }()
            // Container-local servers read their secrets out of the harness environment rather than
            // out of the document — `MCPContainerServer.harnessLaunch()` is deterministic, so the
            // wrapper the builder rendered and the variables collected here always agree on names.
            // Collected through `MCPHarnessEnvMerge` rather than a last-write-wins `merge`: two
            // servers whose holder names collide would otherwise mean the second one's secret being
            // handed to the first one's command. The merge refuses the second claim and says so.
            var mcpHarnessMerge = MCPHarnessEnvMerge()
            for advertised in lease.servers {
                guard case .stdio(_, _, let harnessEnv) = advertised.transport else { continue }
                mcpHarnessMerge.add(harnessEnv, server: advertised.name)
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
            allowedTools += lease.servers
                .filter(\.autoApprove)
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
            if run.allowMacVMExec {
                allowedTools.append(MCPApprovalServer.qualifiedMacVMExecToolName)
            }
            // Pre-allow `mac_vm_computer` so computer-use actions reach our handler with no per-action
            // prompt (the VM sandbox is the safety boundary).
            if run.allowMacVMComputer {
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
            if run.allowLinuxVMExec {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMExecToolName)
            }
            if run.allowLinuxVMComputer {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerToolName)
                // Pre-allow the batch sibling on the same terms (VM sandbox is the boundary).
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMComputerBatchToolName)
            }
            // Pre-allow the VM lifecycle tools so their ops reach our handler directly (no per-op
            // prompt — they only manage the agent's own disposable VM). Exposed alongside the VM.
            if run.allowMacVMExec || run.allowMacVMComputer {
                allowedTools.append(MCPApprovalServer.qualifiedMacVMControlToolName)
            }
            if run.allowLinuxVMExec || run.allowLinuxVMComputer {
                allowedTools.append(MCPApprovalServer.qualifiedLinuxVMControlToolName)
            }
            // Pre-allow `linux_container` so lifecycle ops reach our handler directly (the sole gate).
            if run.allowAgentContainers {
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
            // The host's tools are pre-allowed only when the lease advertises them: the host, not this
            // backend, knows which managers it holds. The caller's own `allowedTools` pass through.
            allowedTools = configuration.allowedTools
                + Self.leasedAllowedTools(
                    Array(allowedTools.dropFirst(configuration.allowedTools.count)),
                    advertised: lease.tools, serverName: lease.serverName)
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
            args += Self.nativeLaunchArguments(blocking: lease.nativeRolesToBlock)

            // Host-run (unsandboxed) agent: pin its git (every remote) to the Managed Git key for the
            // run's lifetime — shredded when this `do` block exits, i.e. after the decode loop below
            // ends (the agent process exited). A containerized run gets the key via `provision`
            // (cspec.env) instead. No-op when no Managed Git credential is configured.
            let isHostRun = !(containerized && activeContainerName != nil)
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
                    // Resolved MCP secrets: the only place they exist outside Nucleic's own memory.
                    // Each is dereferenced by its server's `/bin/sh -c` wrapper at exec time, so no
                    // secret value reaches argv or any file.
                    .merging(mcpHarnessEnv) { _, new in new }
                    .merging(run.extraEnv) { _, new in new }
                // Tell the in-container `git` shim where to report (the host approval server,
                // reached over the in-guest control bridge) and under which per-session bearer
                // token. The env is inherited by every git subprocess the agent spawns.
                // The lease's hook env points the in-container git/gh/command interceptor at the host
                // control endpoint (the loopback control bridge, forwarding to the relayed socket); it
                // is empty unless the spec installs the interceptor.
                env.merge(lease.hookEnv) { _, new in new }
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
                        "http://127.0.0.1:\(WorkspaceGuestContract.nucleicProxy.bridgePort)"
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
                            "http://127.0.0.1:\(WorkspaceGuestContract.nucleicProxy.bridgePort)"
                    }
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
                    guard let phase = ContainerSpawnPhaseHooks.spawnPhase(for: report.phase) else {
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
            // The attachment feeds the handle's raw output to its activity publisher itself.
            self.handle = handle

            // Keep stdin open and empty until claimed. Real-CLI inertness is a ship gate;
            // ClaudePrewarmSettings therefore defaults off (F4 did not test this mode).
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
                    if BackendDiagnostics.isSIGKILL(exitCode),
                        let workspaces = runWorkspaces, let workspace = runWorkspace,
                        let diagnosis = await workspaces.diagnoseAbnormalExit(workspace)
                    {
                        message = BackendDiagnostics.containerKillMessage(
                            tool: "claude", diagnosis: ContainerKillDiagnosis(diagnosis),
                            stderrTail: stderrTail.joined())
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
        var attachment: WorkspaceRunAttachment?
        #if os(macOS)
        // Detach first, as the registration was dropped first: no restart outcome reaches a run
        // that is tearing down.
        attachment = runAttachment
        containerTurnActivityPublisher = nil
        runAttachment = nil
        if let workspaces = runWorkspaces, let workspace = runWorkspace, let attachment {
            await workspaces.detachRun(workspace, attachment: attachment)
        }
        #endif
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

    #if os(macOS)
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
        // Post-mortem and recovery go through the run's workspace port (A2 P9 prep), which answers
        // by workspace identity, so the out-of-band task still works after the run released it.
        guard let name = activeContainerName, let workspaces = runWorkspaces,
            let workspace = runWorkspace
        else { return }
        Task {
            guard let postMortem = await workspaces.diagnoseAbnormalExit(workspace) else { return }
            let diagnosis = ContainerKillDiagnosis(postMortem)
            var controlPlaneDead = false
            if !diagnosis.containerRunning {
                containerSpawnLog.error(
                    "spawn diagnostic container=\(name, privacy: .public) runtime_not_tracking=true")
            } else if diagnosis.probeUnanswered {
                controlPlaneDead = true
                containerSpawnLog.error(
                    "spawn diagnostic container=\(name, privacy: .public) statistics_unanswered=true")
            } else {
                switch await workspaces.probeControlPlane(workspace) {
                case nil:
                    containerSpawnLog.error(
                        "spawn diagnostic container=\(name, privacy: .public) control=probe_failed detail=no probe")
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
                await workspaces.requestRecovery(workspace, .controlPlane)
            }
        }
    }

    /// Whether a stderr line is the `claude -p` background-wait cutoff warning
    /// (`ClaudeCommandLine.isBackgroundWaitCutoff`). See ``printBackgroundWaitEnv``.
    static func isBackgroundWaitCutoff(_ line: String) -> Bool {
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
            if await monitorSinkWired() {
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
        // project. The store raises the in-composer card and holds this call until the user
        // answers — ahead of the locks, the always-rule cache and auto-approve, so nothing can wave
        // it through. A match back means "restart elsewhere": refuse the call. It fires on reads
        // too, which is what makes the pause land before any edit.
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
        let editPaths = GenericRiskClassifier.editedPaths(toolName: call.toolName, input: call.input)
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
            risk: NucleicApprovalPolicyAdapter.resolved(host).risk(
                toolName: call.toolName, input: call.input),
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
            title: NucleicApprovalPolicyAdapter.resolved(host).title(
                toolName: call.toolName, input: call.input),
            risk: NucleicApprovalPolicyAdapter.resolved(host).risk(
                toolName: call.toolName, input: call.input),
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
        let paths = GenericRiskClassifier.referencedPaths(toolName: call.toolName, input: call.input)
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

    /// Read the user's picks out of an answered `AskUserQuestion` payload; see
    /// ``NucleicProductTools/askUserAnswers(from:questions:)``.
    static func askUserAnswers(
        from updatedInput: JSONValue, questions: [AskUserQuestion.Question]
    ) -> [(question: String, labels: [String])] {
        NucleicProductTools.askUserAnswers(from: updatedInput, questions: questions)
    }

    // MARK: - Host exec bridge (HOST_EXEC)

    /// The interrupt half of the shared approval flow, as Claude itself performs it.
    private func interruptForBridgedCancel() {
        interruptRequested = true
        handle?.sendSignal(SIGINT)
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
        platformEventPort.emit(kind, nativeType: nativeType, at: configuration.now())
    }
    /// NDJSON user-message envelope (`ClaudeCommandLine.userMessageLine`). Attachments normally
    /// arrive already materialized by `AppStore.materializeRemoteAttachments`.
    static func userMessageLine(for input: AgentInput) -> Data {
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
