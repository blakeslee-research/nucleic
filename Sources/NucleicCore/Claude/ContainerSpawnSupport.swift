import Foundation
import HydrangeaPluginClaude

// The container half of the Claude spawn path that stays with the app (A2 P11b): the turn-activity
// publisher a workspace attachment owns (`NucleicContainerExecProvider`), and the env-carried
// spawn-phase convention of the app's `SandboxEngine` boundary. Both used to live in the Claude
// backend's file; the backend itself now observes its spawn through the workspace port.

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
/// so only the app's env convention and ``spawnPhase(for:)`` remain, both app-side. The Claude plugin
/// owns the phase mapping (`SpawnAttemptPhase.init?(_:)`), so the backend and this seam share one rule.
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
        SpawnAttemptPhase(phase)
    }
}

/// The spawn watchdog's phase-timeout surface, which the plugin publishes to and the container
/// manager's quorum reads (``NucleicSpawnTimeoutSource``).
typealias SpawnAttemptPhaseTimeoutEvents = HydrangeaPluginClaude.SpawnAttemptPhaseTimeoutEvents

/// A container spawn attempt's phase (the Claude plugin's watchdog vocabulary).
typealias SpawnAttemptPhase = HydrangeaPluginClaude.SpawnAttemptPhase
