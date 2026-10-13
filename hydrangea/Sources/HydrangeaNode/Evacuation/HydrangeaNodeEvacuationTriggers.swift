import Foundation
import HydrangeaProtocol

// The node side of R4 (docs/AGENT_EVACUATION.md R4, R8, R10): every condition the node sees goes
// through the pure trigger table; a row that fires at Soon or Imminent, with `auto` on, plans and
// runs the sweep at that urgency; the departure notice and the sleep bridge ride on the run.
//
// Everything reads the node's injected clock (R19.4), so a drill compresses it like any other
// timer. With `auto` off (the default) the table is still evaluated and explained and nothing
// moves.

/// Why an automatic run goes, kept from the decision until the run's departure notice reads it.
struct HydrangeaDepartureContext: Sendable, Equatable {
    var reason: HydrangeaDepartureReason
    var deadline: Date
    /// The deadline is the OS's or the pool's: no move starts in its last `commitReserveSeconds`.
    var hardDeadline: Bool
    var automatic: Bool
}

/// Fans trigger decisions out to every subscriber; the same shape as the evacuation event hub.
final class HydrangeaEvacuationTriggerHub: @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [UUID: AsyncStream<HydrangeaEvacuationTriggerDecision>.Continuation] = [:]

    func subscribe() -> AsyncStream<HydrangeaEvacuationTriggerDecision> {
        let (stream, continuation) = AsyncStream<HydrangeaEvacuationTriggerDecision>.makeStream()
        let id = UUID()
        lock.withLock { subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ decision: HydrangeaEvacuationTriggerDecision) {
        let current = lock.withLock { Array(subscribers.values) }
        for continuation in current { continuation.yield(decision) }
    }
}

public extension HydrangeaNode {
    /// R16's evacuation settings as the node runs them.
    var evacuationPolicy: HydrangeaEvacuationPolicy { configuration.evacuation }

    /// Replaces the policy and re-evaluates the table against the latest condition, so turning
    /// `auto` on while the battery is already low evacuates at once.
    func setEvacuationPolicy(_ policy: HydrangeaEvacuationPolicy) async {
        guard configuration.evacuation != policy else { return }
        configuration.evacuation = policy
        if let condition = hostCondition { await evaluateEvacuationTriggers(condition) }
    }

    /// The table's last decision, with the row that matched and the hysteresis state (R19.5's
    /// trigger explainer). Nil before the first condition.
    var evacuationTriggerDecision: HydrangeaEvacuationTriggerDecision? { evacuation.lastTrigger }

    /// An automatic run is going (or about to). The drill runner and tests wait on it.
    var automaticRunInFlight: Bool { evacuation.automaticRun != nil }

    /// Automatic runs that have ended with a result.
    var completedAutomaticRunCount: Int { evacuation.completedAutomaticRuns }

    /// The node's own virtual-clock sleepers while an automatic run goes: the OS-deadline cutoff
    /// and the bridge budget. A drill driver that advances time for the sweep's waits subtracts
    /// them.
    var automaticRunTimerCount: Int {
        (evacuation.departureContext?.hardDeadline == true ? 1 : 0)
            + (evacuation.bridge?.isHeld == true ? 1 : 0)
    }

    /// The departure notice currently published (R8), if any.
    var evacuationDeparture: HydrangeaDeparture? { evacuation.departure }

    /// How the last sleep bridge ended (R10), if one ran.
    var lastSleepBridgeReport: HydrangeaSleepBridgeReport? { evacuation.lastBridgeReport }

    /// Each decision the table makes from now on. Every read is a new subscription.
    func evacuationTriggerEvents() -> AsyncStream<HydrangeaEvacuationTriggerDecision> {
        evacuation.triggerHub.subscribe()
    }

    /// The runner got SIGTERM and has `graceSeconds` before the pool kills it (R4, R18): announce
    /// a `terminate` transition with that deadline and evacuate within it. Returns the finished
    /// run, or nil when the host does not evacuate automatically (policy `auto` off, no delegate)
    /// or had nothing to move; the caller then shuts down as it always did.
    @discardableResult
    func evacuateForTermination(graceSeconds: TimeInterval) async -> HydrangeaEvacuationRun? {
        await announceTermination(graceSeconds: graceSeconds)
        await evacuation.automaticRun?.value
        return evacuation.lastAutomaticRun
    }
}

extension HydrangeaNode {
    /// Arms the table. Called from `start()`. `watchLockHandover` also starts the timer that looks
    /// for a departed lock authority to succeed (R15); a drill's virtual clock turns it off.
    func startEvacuationTriggers(watchLockHandover: Bool = true) {
        evacuation.triggersArmed = true
        if watchLockHandover { startLockHandoverWatcher() }
    }

    /// Disarms the table and ends anything it started: the run is cancelled (a move already past
    /// its tombstone finishes or rolls back), the bridge releases its assertion and the departure
    /// notice goes. Called from `stop()`.
    func stopEvacuationTriggers() async {
        evacuation.triggersArmed = false
        stopLockHandoverWatcher()
        evacuation.terminateTransition = nil
        evacuation.pendingFollowUp = nil
        await cancelActiveEvacuation()
        if let run = evacuation.automaticRun { await run.value }
        if let report = evacuation.bridge?.end() { evacuation.lastBridgeReport = report }
        evacuation.bridge = nil
        evacuation.triggers = HydrangeaEvacuationTriggerState()
        if evacuation.departure != nil { await clearDeparture() }
    }

    /// SIGTERM, scale-down or a preemption notice: the host will be gone at `now + graceSeconds`.
    func announceTermination(graceSeconds: TimeInterval) async {
        let deadline = serverDependencies.clock.now().addingTimeInterval(max(graceSeconds, 0))
        evacuation.terminateTransition = HydrangeaHostTransition(kind: .terminate, deadline: deadline)
        var condition = hostCondition ?? .unknown
        condition.observedAt = serverDependencies.clock.now()
        await evaluateEvacuationTriggers(condition)
    }

    /// Feeds one condition through the table (R4), then starts a run if a row fired at Soon or
    /// Imminent and `auto` is on. Called for every condition the node sees.
    func evaluateEvacuationTriggers(_ reading: HydrangeaHostCondition) async {
        guard evacuation.triggersArmed else { return }
        var condition = reading
        if condition.pendingTransition == nil, let local = evacuation.terminateTransition {
            condition.pendingTransition = local
        }
        evacuation.bridge?.observe(condition)

        let policy = configuration.evacuation
        let now = serverDependencies.clock.now()
        let before = evacuation.triggers
        // Owned sessions matter only once a row would start a run, so the candidate list (which
        // the app may build with probes) is read only then.
        var result = HydrangeaEvacuationTriggers.evaluate(
            condition, state: before, policy: policy, ownedSessions: 1, now: now)
        if case .evacuate = result.decision.action, await ownedEvacuationCandidateCount() == 0 {
            result = HydrangeaEvacuationTriggers.evaluate(
                condition, state: before, policy: policy, ownedSessions: 0, now: now)
        }
        evacuation.triggers = result.state
        evacuation.lastTrigger = result.decision
        evacuation.triggerHub.yield(result.decision)

        if case .evacuate(let urgency) = result.decision.action {
            beginAutomaticEvacuation(result.decision, urgency: urgency)
        } else {
            await releaseDepartureIfCleared()
        }
    }

    private func ownedEvacuationCandidateCount() async -> Int {
        guard let delegate = delegates.evacuation else { return 0 }
        return await delegate.evacuationCandidates(scope: .all).count
    }

    // MARK: The automatic run

    func beginAutomaticEvacuation(
        _ decision: HydrangeaEvacuationTriggerDecision, urgency: HydrangeaEvacuationUrgency
    ) {
        guard delegates.evacuation != nil else { return }
        // One run at a time. A trigger that fires during a run is remembered and runs afterwards
        // if it is more urgent than the run in flight.
        guard evacuation.automaticRun == nil, evacuation.runningID == nil else {
            if (evacuation.pendingFollowUp?.level ?? .none) < decision.level {
                evacuation.pendingFollowUp = decision
            }
            return
        }
        let now = serverDependencies.clock.now()
        let context = HydrangeaDepartureContext(
            reason: decision.reason ?? .lowBattery,
            deadline: decision.deadline ?? now.addingTimeInterval(300),
            hardDeadline: decision.deadlineIsHard, automatic: true)
        evacuation.departureContext = context
        let id = HydrangeaEvacuationID.generate()
        evacuation.bridge = decision.bridge ? makeSleepBridge(id: id) : nil
        evacuation.automaticRun = Task { [weak self] in
            await self?.runAutomaticEvacuation(id: id, urgency: urgency, context: context)
        }
    }

    private func runAutomaticEvacuation(
        id: HydrangeaEvacuationID, urgency: HydrangeaEvacuationUrgency,
        context: HydrangeaDepartureContext
    ) async {
        let clock = serverDependencies.clock
        evacuation.bridge?.begin(condition: hostCondition)

        // No move starts inside the last `commitReserveSeconds` of an OS deadline (R14): a move
        // under way commits, the rest strand.
        var cutoff: Task<Void, Never>?
        if context.hardDeadline {
            let cutAt = context.deadline.addingTimeInterval(
                -configuration.evacuation.commitReserveSeconds)
            cutoff = Task { [weak self] in
                let wait = max(cutAt.timeIntervalSince(clock.now()), 0)
                do { try await clock.sleep(.milliseconds(Int64((wait * 1000).rounded()))) }
                catch { return }
                guard !Task.isCancelled else { return }
                await self?.cancelActiveEvacuation()
            }
        }

        let request = HydrangeaEvacuationRequest(
            scope: .all, urgency: urgency,
            reason: HydrangeaEvacuationReason(rawValue: context.reason.rawValue))
        let run = try? await evacuate(request, planID: id)
        cutoff?.cancel()
        if let report = evacuation.bridge?.end() { evacuation.lastBridgeReport = report }
        evacuation.bridge = nil
        evacuation.lastAutomaticRun = run
        if run != nil { evacuation.completedAutomaticRuns += 1 }
        evacuation.automaticRun = nil
        evacuation.departureContext = nil

        if let followUp = evacuation.pendingFollowUp {
            evacuation.pendingFollowUp = nil
            if let urgency = followUp.level.urgency, evacuation.triggersArmed,
                (evacuation.lastTrigger?.level ?? .none) >= followUp.level
            {
                beginAutomaticEvacuation(followUp, urgency: urgency)
                return
            }
        }
        await releaseDepartureIfCleared()
    }

    /// Stops the run in progress from starting new moves: the bridge ran out, the OS deadline is
    /// near, or the node is stopping.
    func cancelActiveEvacuation() async {
        if let id = evacuation.runningID { await cancelEvacuation(id) }
    }

    private func makeSleepBridge(id: HydrangeaEvacuationID) -> HydrangeaSleepBridge? {
        // A running drill never changes the host's power settings (I2): it takes a simulated
        // lease through the same code. Otherwise the host's port, if it supplied one.
        let drilling = drills?.current != nil
        let port: (any HydrangeaPowerAssertionPort)? =
            drilling ? HydrangeaSimulatedPowerAssertion() : delegates.evacuation?.sleepAssertionPort
        guard let port else { return nil }
        let simulated = drilling || port is HydrangeaSimulatedPowerAssertion
        return HydrangeaSleepBridge(
            port: port, clock: serverDependencies.clock, policy: configuration.evacuation,
            simulated: simulated, evacuationID: id,
            onAbort: { [weak self] _ in
                Task { await self?.cancelActiveEvacuation() }
            })
    }

    // MARK: The departure notice (R8)

    /// Publishes `departing` on the next presence card at once, skipping the debounce.
    func beginDeparture(
        for plan: HydrangeaEvacuationPlan, request: HydrangeaEvacuationRequest
    ) async {
        let context = evacuation.departureContext
        let strandedIDs = plan.stranded.map(\.sessionID).sorted { $0.rawValue < $1.rawValue }
        evacuation.departure = HydrangeaDeparture(
            reason: HydrangeaDepartureReason(rawValue: request.reason.rawValue),
            deadline: context?.deadline
                ?? serverDependencies.clock.now().addingTimeInterval(Self.explicitDepartureWindow),
            evacuationID: plan.id, strandedSessionIDs: strandedIDs.isEmpty ? nil : strandedIDs)
        evacuation.departureAutomatic = context?.automatic ?? false
        await publishPresenceNow()
    }

    /// An explicit run has no OS deadline; peers are told to expect it gone within this window.
    static var explicitDepartureWindow: TimeInterval { 15 * 60 }

    func clearDeparture() async {
        guard evacuation.departure != nil else { return }
        evacuation.departure = nil
        evacuation.departureAutomatic = false
        // The host is not leaving after all: it arbitrates its lock domains again (R15).
        reopenLockAuthority()
        await publishPresenceNow()
    }

    /// An automatic departure holds while a Soon or Imminent row stands (it fired and has not
    /// re-armed): a host that moved everything off is still leaving. It goes once the table
    /// re-arms. An explicit run's notice goes when the run ends.
    func releaseDepartureIfCleared() async {
        guard evacuation.departure != nil, evacuation.runningID == nil,
            evacuation.automaticRun == nil
        else { return }
        let standing = evacuation.triggers.latched.contains { $0.level >= .soon }
        if !evacuation.departureAutomatic || !standing { await clearDeparture() }
    }

    /// The published card with the departure notice on it, for a node whose card the delegate
    /// composes with no condition source behind it. With a source the overlay already carries it.
    func applyingDepartureNotice(to card: RunnerPresence) -> RunnerPresence {
        guard let departure = evacuation.departure, card.departing != departure else { return card }
        var fields = card.conditionFields
        fields.departing = departure
        // Everything a drill causes is marked (I3), including a departure it started.
        fields.drill = fields.drill ?? drills?.current?.id
        return card.overlaying(fields)
    }
}
