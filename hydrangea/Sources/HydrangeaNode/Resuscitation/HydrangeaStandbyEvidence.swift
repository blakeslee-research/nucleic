import Foundation
import HydrangeaProtocol

/// B4's election inputs from standby coverage (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §5.3). B5 changes what the monitor is fed, not the monitor.
///
/// A peer becomes an election member only when its last presence lists a `standbyCoverage` entry
/// for exactly this session, owner and owner generation. Every peer without one stays out, as
/// every peer did before B5, so a pre-B5 mesh elects exactly as it did. A member that covers the
/// session ranks as the newest replica, which the election prefers after a designated backup.
///
/// Until the lane wire lands, an entry is evidence of a complete mirror and a checkpoint slot
/// only. It is never read as lane capability; the winner still re-checks its own mirror before it
/// acts, and the owner fence settles any race.
public enum HydrangeaStandbyEvidence {
    /// One peer as presence shows it.
    public struct Peer: Sendable, Equatable {
        public var deviceID: String
        public var presence: RunnerPresence
        /// Seen on a live path in the last 60 s, or present in the relay room now.
        public var fresh: Bool

        public init(deviceID: String, presence: RunnerPresence, fresh: Bool) {
            self.deviceID = deviceID
            self.presence = presence
            self.fresh = fresh
        }
    }

    public struct Result: Sendable, Equatable {
        public var members: [HydrangeaResuscitationMember]
        /// The standby the observer was told of, when it is among the members as a covering one.
        public var designatedBackup: String?
        /// The designated standby covers this session: the monitor takes its 3 s standby debounce
        /// rather than the 45 s fallback.
        public var standbyCovered: Bool
    }

    /// How long a peer that dropped off every live path still counts as reachable.
    public static let freshnessWindow: TimeInterval = 60

    /// - Parameters:
    ///   - local: this host's own member, judged on what it verifies itself.
    ///   - localCoverage: what this host itself publishes, so every observer ranks it the same way
    ///     whether it is looking at itself or at a peer.
    ///   - designatedStandby: the standby this observer was told of (the "Standby Mac" setting),
    ///     used when the owner's summary names none (`SessionSummary.standbyDeviceID`).
    public static func members(
        candidate: HydrangeaResuscitationCandidate,
        local: HydrangeaResuscitationMember,
        localCoverage: [HydrangeaStandbyCoverage] = [],
        peers: [Peer],
        designatedStandby: String? = nil
    ) -> Result {
        var members: [HydrangeaResuscitationMember] = []
        var covering = Set<String>()
        var localMember = local
        if covers(localCoverage, candidate) {
            localMember.newestDurableSnapshotReplica = true
            covering.insert(local.deviceID)
        }
        members.append(localMember)

        let ownerProject = peers.first { $0.deviceID == candidate.ownerDeviceID }?
            .presence.projects.first { $0.projectID.rawValue == candidate.summary.projectID }
        for peer in peers.sorted(by: { $0.deviceID < $1.deviceID })
        where peer.deviceID != local.deviceID && peer.deviceID != candidate.ownerDeviceID
            && covers(peer.presence.standbyCoverage, candidate)
        {
            let holdsProject = peer.presence.projects.contains {
                $0.projectID.rawValue == candidate.summary.projectID
                    || (ownerProject.map($0.matches) ?? false)
            }
            members.append(HydrangeaResuscitationMember(
                deviceID: peer.deviceID,
                canResuscitate: peer.presence.canRunAgents,
                holdsProject: holdsProject,
                // Coverage is a complete mirror by definition; the winner re-checks it locally.
                mirrorComplete: true,
                relayReachable: peer.fresh,
                newestDurableSnapshotReplica: true))
            covering.insert(peer.deviceID)
        }

        // The owner's own statement wins: the ledger keeps its last stamped summary, so every
        // observer reads the same one. The observer's setting stands in for an owner that has none.
        let named = candidate.summary.standbyDeviceID ?? designatedStandby
        let designated = named.flatMap { covering.contains($0) ? $0 : nil }
        return Result(
            members: members, designatedBackup: designated, standbyCovered: designated != nil)
    }

    static func covers(
        _ coverage: [HydrangeaStandbyCoverage], _ candidate: HydrangeaResuscitationCandidate
    ) -> Bool {
        covers(
            coverage, sessionID: candidate.sessionID, ownerDeviceID: candidate.ownerDeviceID,
            generation: candidate.ownership.generation)
    }

    static func covers(
        _ coverage: [HydrangeaStandbyCoverage], sessionID: SessionID, ownerDeviceID: String,
        generation: UInt64
    ) -> Bool {
        coverage.contains {
            $0.sessionID == sessionID && $0.ownerDeviceID == ownerDeviceID
                && $0.ownerGeneration == generation
        }
    }
}
