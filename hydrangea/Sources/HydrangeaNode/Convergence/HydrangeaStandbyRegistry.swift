import Foundation
import HydrangeaProtocol

/// What this host publishes as `RunnerPresence.standbyCoverage` (B5 §5.1): membership, not
/// freshness.
///
/// - An entry is added once this host is the configured standby and its copy of the session is
///   first complete at the owner's current generation.
/// - It stays while the copy falls behind (a busy turn, a detached stream): the owner dying is
///   exactly when every copy stops advancing, and the election must still count this host.
/// - It goes when this host stops being the standby, the owner generation moves on (another host
///   took over), or the session is gone from the host's ledger.
///
/// Until the lane stream lands, coverage means a complete transcript mirror and a checkpoint slot
/// only, never a live lane.
struct HydrangeaStandbyRegistry: Sendable, Equatable {
    private(set) var coverage: [HydrangeaStandbyCoverage] = []

    /// Folds the host's current candidates in; true when the published set changed.
    mutating func update(
        isStandby: Bool, localDeviceID: String?, candidates: [HydrangeaStandbyCandidate]
    ) -> Bool {
        let next = isStandby
            ? Self.next(from: coverage, localDeviceID: localDeviceID, candidates: candidates)
            : []
        guard next != coverage else { return false }
        coverage = next
        return true
    }

    private static func next(
        from current: [HydrangeaStandbyCoverage], localDeviceID: String?,
        candidates: [HydrangeaStandbyCandidate]
    ) -> [HydrangeaStandbyCoverage] {
        var byID: [SessionID: HydrangeaStandbyCandidate] = [:]
        for candidate in candidates where candidate.ownerDeviceID != localDeviceID {
            byID[candidate.sessionID] = candidate
        }
        var kept: [HydrangeaStandbyCoverage] = current.filter { entry in
            guard let candidate = byID[entry.sessionID] else { return false }
            return candidate.ownerDeviceID == entry.ownerDeviceID
                && candidate.ownerGeneration == entry.ownerGeneration
        }
        let held = Set(kept.map(\.sessionID))
        for candidate in byID.values where candidate.complete && !held.contains(candidate.sessionID) {
            kept.append(HydrangeaStandbyCoverage(
                sessionID: candidate.sessionID, ownerDeviceID: candidate.ownerDeviceID,
                ownerGeneration: candidate.ownerGeneration))
        }
        return HydrangeaStandbyCoverage.normalized(kept)
    }
}
