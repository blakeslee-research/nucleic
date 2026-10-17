import Foundation
import HydrangeaProtocol

/// What this host's session lanes say about coverage, read from `HydrangeaNodeLanes`.
struct HydrangeaLaneCoverageState: Sendable, Equatable {
    /// Lanes whose first reset completed at the generation they follow.
    var covered: [HydrangeaStandbyCoverage] = []
    /// Every session this host holds a lane for, ready or not.
    var held: Set<SessionID> = []
}

/// What this host publishes as `RunnerPresence.standbyCoverage` (B5 §5.1): membership, not
/// freshness.
///
/// - An entry is added once this host is the session's standby (its owner elected it, B6, or
///   names none and this host's "Standby Mac" is itself) and its lane of the session has
///   finished its first reset at the owner's current generation: it then holds the session's
///   files, a journal back to the last checkpoint, and a slot for its native file and transcript.
///   The caller passes only the candidates that designate this host.
/// - It stays while the lane falls behind (a busy turn, a detached stream, a drift reset in
///   progress): the owner dying is exactly when every lane stops advancing, and the election must
///   still count this host.
/// - It goes when this host stops being the standby, the owner generation moves on (another host
///   took over), the session is gone from the host's ledger, or the lane is discarded.
struct HydrangeaStandbyRegistry: Sendable, Equatable {
    private(set) var coverage: [HydrangeaStandbyCoverage] = []

    /// Folds the host's current candidates and lanes in; true when the published set changed.
    mutating func update(
        isStandby: Bool, localDeviceID: String?, candidates: [HydrangeaStandbyCandidate],
        lanes: HydrangeaLaneCoverageState
    ) -> Bool {
        let next = isStandby
            ? Self.next(
                from: coverage, localDeviceID: localDeviceID, candidates: candidates, lanes: lanes)
            : []
        guard next != coverage else { return false }
        coverage = next
        return true
    }

    private static func next(
        from current: [HydrangeaStandbyCoverage], localDeviceID: String?,
        candidates: [HydrangeaStandbyCandidate], lanes: HydrangeaLaneCoverageState
    ) -> [HydrangeaStandbyCoverage] {
        var byID: [SessionID: HydrangeaStandbyCandidate] = [:]
        for candidate in candidates where candidate.ownerDeviceID != localDeviceID {
            byID[candidate.sessionID] = candidate
        }
        func matches(_ entry: HydrangeaStandbyCoverage) -> Bool {
            guard let candidate = byID[entry.sessionID] else { return false }
            return candidate.ownerDeviceID == entry.ownerDeviceID
                && candidate.ownerGeneration == entry.ownerGeneration
        }
        var kept = current.filter { matches($0) && lanes.held.contains($0.sessionID) }
        let held = Set(kept.map(\.sessionID))
        for entry in lanes.covered where matches(entry) && !held.contains(entry.sessionID) {
            kept.append(entry)
        }
        return HydrangeaStandbyCoverage.normalized(kept)
    }
}
