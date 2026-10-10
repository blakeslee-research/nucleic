import Foundation

/// How soon an evacuation must finish (docs/AGENT_EVACUATION.md R4). Only `explicit` runs in B1;
/// `soon` and `imminent` are B3's automatic triggers. Raw-string-backed so a newer value decodes.
public struct HydrangeaEvacuationUrgency: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The user asked, and decides what waits.
    public static let explicit = Self(rawValue: "explicit")
    public static let soon = Self(rawValue: "soon")
    public static let imminent = Self(rawValue: "imminent")
}

public extension MeshDispatchScorer {
    /// One refuge a session can move to: the host, and its own ID for the session's project.
    struct RefugePick: Sendable, Equatable {
        public let hostID: String
        public let projectID: ProjectID

        public init(hostID: String, projectID: ProjectID) {
            self.hostID = hostID
            self.projectID = projectID
        }
    }

    /// Where a session can go when its host is leaving (AGENT_EVACUATION R6), best first. A
    /// ranked list rather than one pick, so a refusal falls through to the next refuge.
    ///
    /// Hard filters. A refuge:
    /// - is reachable now and advertised `canReceiveSessionTransfer`;
    /// - already holds the project: evacuation never clones or materializes;
    /// - passes every shared gate in `commonMisses`: it can own sessions and run agents, its
    ///   projection is ready, it can launch `backend`, and it is not departing, on low battery or
    ///   strained;
    /// - accepts mesh dispatch, unless it is `explicitRefuge`, the user's own pick;
    /// - has capacity, a hard limit at `explicit` and `soon` urgency and a soft one at `imminent`.
    ///
    /// Whether the host acknowledges dispatch is not a filter: a move rides the transfer engine,
    /// not the dispatch verb.
    ///
    /// Preference, in order:
    /// 1. in `preferred`, the user's preferred refuges;
    /// 2. on AC power or always on; a card that says nothing about power ranks above one on
    ///    battery, because missing information is never a penalty;
    /// 3. holds more of the session's shards (`residency`, falling back to the candidate's own);
    /// 4. outside `avoidFailureDomain`, when it is set;
    /// 5. less loaded, counting moves already planned onto it: ``effectiveLoad(_:demand:)`` plus
    ///    `plannedArrivals[host] / capacity` (unbounded capacity counts as 8), which spreads a
    ///    batch of sessions across refuges;
    /// 6. host ID.
    static func evacuationTargets(
        project: ProjectDescriptor, backend: BackendID?, candidates: [Candidate],
        excluding: Set<String> = [], preferred: [String] = [], explicitRefuge: String? = nil,
        avoidFailureDomain: String? = nil, plannedArrivals: [String: Int] = [:],
        urgency: HydrangeaEvacuationUrgency = .explicit,
        residency: [String: ShardResidency] = [:]
    ) -> [RefugePick] {
        struct Scored {
            let pick: RefugePick
            let preferred: Bool
            let powerTier: Int
            let residency: ShardResidency
            let sameDomain: Bool
            let load: Double
        }
        let preferredSet = Set(preferred)
        let avoid = HydrangeaFailureDomain.normalized(avoidFailureDomain)
        var waived: Set<MaterializerMiss> = [.cannotAcknowledgeDispatch]
        if urgency == .imminent { waived.insert(.atCapacity) }

        let scored: [Scored] = candidates.compactMap { candidate in
            guard candidate.canReceiveSessionTransfer,
                  let held = candidate.presence.projects.first(where: { $0.matches(project) })
            else { return nil }
            var allowed = waived
            if candidate.hostID == explicitRefuge { allowed.insert(.notAcceptingMeshDispatch) }
            let misses = commonMisses(candidate, backend: backend, excluding: excluding)
            guard misses.allSatisfy(allowed.contains) else { return nil }

            let presence = candidate.presence
            let powerTier = presence.isOnSteadyPower ? 0 : (presence.powerSource == nil ? 1 : 2)
            let capacity = max(Double(presence.maxConcurrent ?? 8), 1)
            let arrivals = Double(plannedArrivals[candidate.hostID] ?? 0)
            return Scored(
                pick: RefugePick(hostID: candidate.hostID, projectID: held.projectID),
                preferred: preferredSet.contains(candidate.hostID),
                powerTier: powerTier,
                residency: residency[candidate.hostID] ?? candidate.shardResidency,
                sameDomain: avoid != nil && presence.failureDomain == avoid,
                load: effectiveLoad(presence) + arrivals / capacity)
        }
        return scored.sorted { a, b in
            if a.preferred != b.preferred { return a.preferred }
            if a.powerTier != b.powerTier { return a.powerTier < b.powerTier }
            if a.residency != b.residency { return a.residency > b.residency }
            if a.sameDomain != b.sameDomain { return !a.sameDomain }
            if a.load != b.load { return a.load < b.load }
            return a.pick.hostID < b.pick.hostID
        }.map(\.pick)
    }
}
