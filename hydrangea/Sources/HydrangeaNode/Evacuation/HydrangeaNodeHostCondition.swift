import Foundation
import HydrangeaProtocol

// The node consumes the host's condition (docs/AGENT_EVACUATION.md R2, R8): one subscription to
// the source the host handed in (wrapped in the drill's simulated source when drills are on),
// the latest value kept in `hostCondition`, and presence republished when a field it derives
// changes. No source and no drills: no subscription, and presence is exactly what the dispatch
// delegate composed.
//
// Each change that matters to a reader (the battery bucket, a strain, the power source, the lid,
// a pending transition) is also yielded on the node's event stream as `.hostConditionChanged`, so
// the app and an observer need not poll `hostCondition`.

extension HydrangeaNode {
    /// The source the node reads: the host's, wrapped in the simulated source while drills are on
    /// (R19.2), so a shipped build with drills off never contains the wrapper (I6). Nil when the
    /// host supplied no source and drills are off.
    nonisolated var effectiveHostConditionSource: (any HydrangeaHostConditionSource)? {
        guard let drills else { return delegates.hostConditions }
        return HydrangeaSimulatedConditionSource(
            wrapping: delegates.hostConditions ?? HydrangeaStaticHostConditionSource(.unknown),
            controller: drills, clock: serverDependencies.clock)
    }

    /// Idempotent: called from `start()`.
    func startHostConditionSubscription() {
        guard hostConditionTask == nil, let source = effectiveHostConditionSource else { return }
        hostConditionTask = Task { [weak self] in
            for await condition in source.conditions() {
                guard let self, !Task.isCancelled else { return }
                await self.hostConditionDidChange(condition)
            }
        }
    }

    /// Called from `stop()`.
    func stopHostConditionSubscription() {
        hostConditionTask?.cancel()
        hostConditionTask = nil
    }

    /// Records the new condition, then republishes presence if the fields it yields differ from
    /// the last card published: at once for the drill marker (R19 I3), after the usual debounce for
    /// everything else (R8).
    func hostConditionDidChange(_ condition: HydrangeaHostCondition) async {
        let previous = hostCondition
        hostCondition = condition
        if hostConditionIsNewsworthy(condition, after: previous) {
            eventsContinuation.yield(.hostConditionChanged(condition))
        }
        // R4: the same reading goes through the trigger table, which may start a run (and with it
        // the departure notice). Presence below then publishes whatever it now carries.
        await evaluateEvacuationTriggers(condition)
        let before = lastPublishedRunnerPresence?.conditionFields
        let after = presenceConditionFields(for: condition)
        guard let after, before != after else { return }
        if before?.drill != after.drill || before?.departing != after.departing {
            await publishPresenceNow()
        } else {
            schedulePresencePublication()
        }
    }

    /// Whether `condition` differs from `previous` in anything a reader acts on: the first reading,
    /// or a change in the fields presence derives (power source, bucket, strain, drill marker), the
    /// lid, or the pending transition. A percentage that moves within its bucket, the minutes left
    /// and the network cost do not count.
    func hostConditionIsNewsworthy(
        _ condition: HydrangeaHostCondition, after previous: HydrangeaHostCondition?
    ) -> Bool {
        guard let previous else { return true }
        guard condition.lid == previous.lid,
            condition.pendingTransition == previous.pendingTransition
        else { return true }
        return presenceConditionFields(for: condition) != presenceConditionFields(for: previous)
    }

    /// Sets the host's location group at run time (platform plan E-a): the app's "Location group"
    /// setting, which wins over the construction-time hint. nil or an unnormalizable value clears
    /// it. Republishes presence after the usual debounce when the effective value changed.
    public func setFailureDomain(_ value: String?) {
        let normalized = HydrangeaFailureDomain.normalized(value)
        guard configuration.failureDomainHint != normalized else { return }
        configuration.failureDomainHint = normalized
        if effectiveHostConditionSource != nil { schedulePresencePublication() }
    }

    /// The fields to overlay on the next presence card, or nil when the node has no source, which
    /// leaves the card as the delegate composed it.
    func presenceConditionFields() async -> HydrangeaPresenceConditionFields? {
        guard let source = effectiveHostConditionSource else { return nil }
        let condition: HydrangeaHostCondition
        if let hostCondition {
            condition = hostCondition
        } else {
            condition = await source.currentCondition()
        }
        return presenceConditionFields(for: condition)
    }

    /// The battery bucket's hysteresis starts from the bucket last published, so it reads as the
    /// mesh saw it.
    private func presenceConditionFields(
        for condition: HydrangeaHostCondition?
    ) -> HydrangeaPresenceConditionFields? {
        guard let condition, effectiveHostConditionSource != nil else { return nil }
        var drill = drills.flatMap {
            HydrangeaSimulatedConditionSource(controller: $0, now: serverDependencies.clock.now)
                .drillMarker
        }
        // A departure a drill started is marked too (I3), though no condition is simulated.
        if drill == nil, evacuation.departure != nil { drill = drills?.current?.id }
        return HydrangeaPresenceConditionFields(
            condition: condition,
            previousBucket: lastPublishedRunnerPresence?.batteryBucket,
            alwaysOn: configuration.selfKind == .cloud || configuration.alwaysOnHint,
            failureDomain: effectiveFailureDomain,
            drill: drill, departing: evacuation.departure)
    }

    /// The host's location group (platform plan E-a): the construction-time hint, which
    /// `setFailureDomain(_:)` replaces with the user's setting while the node runs. A user-set
    /// group wins because the app writes it over the hint; a Mac has no automatic value (R17).
    var effectiveFailureDomain: String? {
        HydrangeaFailureDomain.normalized(configuration.failureDomainHint)
    }
}
