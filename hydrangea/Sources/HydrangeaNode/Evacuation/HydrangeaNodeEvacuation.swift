import Foundation
import HydrangeaProtocol

// The node's evacuation API (docs/AGENT_EVACUATION.md R5, R11). B1 ships planning; the run itself
// is plan item N2.
//
// TODO(B1 N2): `evacuate(_:) async throws -> HydrangeaEvacuationRun`,
// `cancelEvacuation(_:)` and `evacuationEvents`, with the per-refuge sweep over the transfer
// engine (through an `@TaskLocal evacuationTransferOperation` seam mirroring
// `rebalanceTransferOperation`), the `HydrangeaEvacuationLedger`, and `sweepRebalance` returning
// early while a run is active. A run shares `rebalancingSessions` (one writer per session).
//
// TODO(B1 N1): `preferredRefugeHostIDs` reads the `nucleic.evacuation.preferredRefugeHostIDs`
// node setting once `HydrangeaNodeSettings` has it; until then no refuge is preferred.

public extension HydrangeaNode {
    /// What an evacuation of `request.scope` would do right now: one row per candidate, the
    /// movable ones with their ranked refuges in the order they would move, then the stranded
    /// ones with their reasons. Empty without an evacuation delegate.
    func evacuationPlan(_ request: HydrangeaEvacuationRequest) async -> HydrangeaEvacuationPlan {
        let id = request.plan?.id ?? HydrangeaEvacuationID.generate()
        guard let delegate = delegates.evacuation else {
            return HydrangeaEvacuationPlan(id: id, rows: [])
        }
        let candidates = await delegate.evacuationCandidates(scope: request.scope)
        return HydrangeaEvacuationPlanner.plan(
            id: id, request: request, candidates: candidates, refuges: dispatchCandidates(),
            selfHostID: serverDependencies.ownerDeviceIDProvider.value(),
            preferredRefugeHostIDs: preferredRefugeHostIDs)
    }
}

extension HydrangeaNode {
    /// The user's preferred refuges (R6's first preference).
    var preferredRefugeHostIDs: [String] { [] }
}
