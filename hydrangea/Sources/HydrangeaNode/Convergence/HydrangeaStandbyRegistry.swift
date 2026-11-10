import Foundation
import HydrangeaProtocol

/// What this host's session lanes say about coverage, read from `HydrangeaNodeLanes`.
struct HydrangeaLaneCoverageState: Sendable, Equatable {
    /// Lanes whose first reset completed at the generation they follow.
    var covered: [HydrangeaStandbyCoverage] = []
    /// Every session this host holds a lane for, ready or not.
    var held: Set<SessionID> = []
    /// Canary 1037: the sessions covered through another session's lane (one lane per worktree):
    /// published after every session with a lane of its own when the card's cap is reached.
    var shared: Set<SessionID> = []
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
    /// Canary 1037: the sessions the last update covered but could not publish under the card's
    /// bound (`HydrangeaStandbyCoverage.maxEntries`), sorted; and how many of them are sharers.
    private(set) var droppedByCap: [SessionID] = []
    private(set) var droppedSharers = 0

    /// Folds the host's current candidates and lanes in; true when the published set changed.
    mutating func update(
        isStandby: Bool, localDeviceID: String?, candidates: [HydrangeaStandbyCandidate],
        lanes: HydrangeaLaneCoverageState
    ) -> Bool {
        var next: [HydrangeaStandbyCoverage] = []
        var dropped: [SessionID] = []
        if isStandby {
            let chosen = Self.next(
                from: coverage, localDeviceID: localDeviceID, candidates: candidates, lanes: lanes)
            next = chosen.coverage
            dropped = chosen.dropped
        }
        droppedByCap = dropped
        droppedSharers = dropped.filter { lanes.shared.contains($0) }.count
        guard next != coverage else { return false }
        coverage = next
        return true
    }

    /// Canary 1037: the line for coverage the card's bound left out, or nil when nothing was.
    var capLine: String? {
        guard !droppedByCap.isEmpty else { return nil }
        let cap = HydrangeaStandbyCoverage.maxEntries
        guard droppedSharers < droppedByCap.count else {
            return "standby: coverage card capped at \(cap), dropped \(droppedByCap.count) sharers"
        }
        let owners = droppedByCap.count - droppedSharers
        return "standby: coverage card capped at \(cap), dropped \(droppedByCap.count) sessions "
            + "(\(droppedSharers) sharers, \(owners) with a lane of their own)"
    }

    /// Canary 1037 (atlas, CAAF084B): the card carries at most `maxEntries` entries, and
    /// `HydrangeaStandbyCoverage.normalized` keeps the lowest session IDs. Atlas followed 7 lanes
    /// carrying 323 sessions, 255 of the sharers' IDs and four lane owners sorting below
    /// CAAF084B's, so CAAF084B itself never reached its owner's election, which set atlas aside
    /// after every grace. The entries are chosen here by rank first, so the cap drops sharers
    /// last of all: (0) a session whose owner elected this host, (1) one with a lane of its own
    /// otherwise designating this host (the "Standby Mac"), (2) a session sharing another's lane;
    /// by session ID within a rank.
    private static func next(
        from current: [HydrangeaStandbyCoverage], localDeviceID: String?,
        candidates: [HydrangeaStandbyCandidate], lanes: HydrangeaLaneCoverageState
    ) -> (coverage: [HydrangeaStandbyCoverage], dropped: [SessionID]) {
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
        // One entry per session (the first after sorting, as `normalized` keeps), then by rank.
        let unique = uncapped(kept)
        func rank(_ entry: HydrangeaStandbyCoverage) -> Int {
            if lanes.shared.contains(entry.sessionID) { return 2 }
            guard let localDeviceID, byID[entry.sessionID]?.standbyDeviceID == localDeviceID
            else { return 1 }
            return 0
        }
        let ranked = unique.enumerated().sorted {
            let (a, b) = (rank($0.element), rank($1.element))
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
        let cap = HydrangeaStandbyCoverage.maxEntries
        let dropped = ranked.dropFirst(cap).map(\.sessionID).sorted { $0.rawValue < $1.rawValue }
        return (HydrangeaStandbyCoverage.normalized(Array(ranked.prefix(cap))), dropped)
    }

    /// Canary 1039: `entries` sorted, one per session (the first after sorting, as
    /// `HydrangeaStandbyCoverage.normalized` keeps) and none with an empty owner, but NOT capped.
    /// What the lanes hand the registry (`HydrangeaNodeLanes.laneCoverage`): the cap is the
    /// registry's alone, after its ranking. The 1039 soak (atlas: 8 lanes, 324 sessions) lost
    /// lane owner CAAF084B because the lanes' list was already cut to the 256 lowest session IDs
    /// by `normalized`, so the ranking never saw it, and the cap line counted 9 of the 68 dropped.
    static func uncapped(_ entries: [HydrangeaStandbyCoverage]) -> [HydrangeaStandbyCoverage] {
        var seen = Set<SessionID>()
        var result: [HydrangeaStandbyCoverage] = []
        for entry in entries.sorted() where !entry.ownerDeviceID.isEmpty {
            if seen.insert(entry.sessionID).inserted { result.append(entry) }
        }
        return result
    }
}
