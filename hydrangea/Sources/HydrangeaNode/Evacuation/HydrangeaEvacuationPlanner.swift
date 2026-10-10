import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

/// Plans an evacuation (docs/AGENT_EVACUATION.md R5, R6, R13). Pure: the node supplies the
/// candidates from its delegate and the refuges from its folded presence.
///
/// 1. **Classify.** `TransferClassifier.sourceReject`, then the git probe's `repoShapeReject`. Any
///    rejection strands the session under the transfer engine's own reason. In B1 that includes
///    `notQuiescent`: a session mid-turn waits for its turn to finish (B2 lifts this).
/// 2. **Order the moves.** Sessions with unshipped work first, then the rest; the smallest payload
///    first within each class.
/// 3. **Rank refuges** for each session in that order with
///    `MeshDispatchScorer.evacuationTargets`, counting the moves already planned onto each refuge,
///    so a batch spreads across refuges instead of piling onto the one least loaded at the start.
///    A user's pick (`refugeOverride`, then `sendAllTo`) replaces the ranking for that row.
/// 4. **Strand what has no refuge** as `noRefuge`.
///
/// Rebalance's exclusions do not apply: a session started here moves, and so does one whose
/// post-turn pipeline is running (it carries the `pipelineBusy` hold, which the sweep honours).
public enum HydrangeaEvacuationPlanner {
    public static func plan(
        id: HydrangeaEvacuationID, request: HydrangeaEvacuationRequest,
        candidates: [HydrangeaEvacuationCandidate], refuges: [MeshDispatchScorer.Candidate],
        selfHostID: String?, preferredRefugeHostIDs: [String] = [],
        avoidFailureDomain: String? = nil
    ) -> HydrangeaEvacuationPlan {
        var stranded: [HydrangeaEvacuationPlan.Row] = []
        var movable: [HydrangeaEvacuationCandidate] = []
        for candidate in candidates where request.scope.contains(candidate.sessionID) {
            if let reject = rejection(of: candidate) {
                stranded.append(.init(sessionID: candidate.sessionID, stranded: reject))
            } else {
                movable.append(candidate)
            }
        }

        let excluding: Set<String> = selfHostID.map { [$0] } ?? []
        var plannedArrivals: [String: Int] = [:]
        var rows: [HydrangeaEvacuationPlan.Row] = []
        for candidate in movable.sorted(by: moveOrder) {
            let pick = request.refugeOverride[candidate.sessionID] ?? request.sendAllTo
            var ranked = MeshDispatchScorer.evacuationTargets(
                project: candidate.projectDescriptor, backend: candidate.backend,
                candidates: refuges, excluding: excluding, preferred: preferredRefugeHostIDs,
                explicitRefuge: pick, avoidFailureDomain: avoidFailureDomain,
                plannedArrivals: plannedArrivals, urgency: request.urgency,
                residency: candidate.shardResidencyByHost
            ).map(\.hostID)
            // The user's pick is the only refuge for its row; one that fails a hard filter
            // strands the row rather than sending the session somewhere the user did not choose.
            if let pick { ranked = ranked.contains(pick) ? [pick] : [] }
            guard let first = ranked.first else {
                stranded.append(.init(sessionID: candidate.sessionID, stranded: .noRefuge))
                continue
            }
            plannedArrivals[first, default: 0] += 1
            rows.append(.init(
                sessionID: candidate.sessionID, refuges: ranked, holds: holds(of: candidate)))
        }
        return HydrangeaEvacuationPlan(id: id, rows: rows + stranded)
    }

    /// The transfer engine's verdict on the session, then on its repository.
    public static func rejection(
        of candidate: HydrangeaEvacuationCandidate
    ) -> HydrangeaStrandReason? {
        if let reason = TransferClassifier.sourceReject(candidate.eligibility) {
            return HydrangeaStrandReason(reason)
        }
        return candidate.repoShapeReject.map(HydrangeaStrandReason.init)
    }

    public static func holds(
        of candidate: HydrangeaEvacuationCandidate
    ) -> [HydrangeaEvacuationHold] {
        var holds: [HydrangeaEvacuationHold] = []
        if candidate.postTurnPipelineBusy { holds.append(.pipelineBusy) }
        if candidate.composerDraftActive { holds.append(.composerDraft) }
        return holds
    }

    /// R5: unshipped work first, then the smallest payload, then session ID for stability.
    static func moveOrder(
        _ a: HydrangeaEvacuationCandidate, _ b: HydrangeaEvacuationCandidate
    ) -> Bool {
        if a.hasUnshippedWork != b.hasUnshippedWork { return a.hasUnshippedWork }
        if a.estimatedPayloadBytes != b.estimatedPayloadBytes {
            return a.estimatedPayloadBytes < b.estimatedPayloadBytes
        }
        return a.sessionID.rawValue < b.sessionID.rawValue
    }
}
