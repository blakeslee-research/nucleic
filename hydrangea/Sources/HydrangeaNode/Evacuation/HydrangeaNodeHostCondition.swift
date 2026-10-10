import Foundation
import HydrangeaProtocol

// The node consumes the host's condition (docs/AGENT_EVACUATION.md R2, R8): one subscription to
// the source the host handed in (wrapped in the drill's simulated source when drills are on),
// the latest value kept in `hostCondition`, and presence republished when a field it derives
// changes. No source and no drills: no subscription, and presence is exactly what the dispatch
// delegate composed.
//
// TODO(B1 N1): a `.hostConditionChanged` node event. `HydrangeaNode.Event` is switched over
// exhaustively by the app, so the case lands with the app wiring (A1); until then the app reads
// `hostCondition`.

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
        hostCondition = condition
        let before = lastPublishedRunnerPresence?.conditionFields
        let after = presenceConditionFields(for: condition)
        guard let after, before != after else { return }
        if before?.drill != after.drill {
            await publishPresenceNow()
        } else {
            schedulePresencePublication()
        }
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
        let drill = drills.flatMap {
            HydrangeaSimulatedConditionSource(controller: $0, now: serverDependencies.clock.now)
                .drillMarker
        }
        return HydrangeaPresenceConditionFields(
            condition: condition,
            previousBucket: lastPublishedRunnerPresence?.batteryBucket,
            alwaysOn: configuration.selfKind == .cloud || configuration.alwaysOnHint,
            failureDomain: effectiveFailureDomain,
            drill: drill)
    }

    /// The user's location group, else the host's hint (platform plan E-a).
    ///
    /// TODO(B1 N1): read the `nucleic.mesh.failureDomain` node setting first once
    /// `HydrangeaNodeSettings` has it.
    var effectiveFailureDomain: String? {
        HydrangeaFailureDomain.normalized(configuration.failureDomainHint)
    }
}
