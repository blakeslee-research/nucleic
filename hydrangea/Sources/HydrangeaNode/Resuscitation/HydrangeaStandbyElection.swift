import Foundation
import HydrangeaProtocol

/// How the owner elects its sessions' warm standbys (B6). On by default: every live session gets
/// a standby whenever an always-on or AC peer can hold its project (owner decision), unless the
/// host leaves its project out. Omitted from the node configuration while it equals the default,
/// so existing configuration bytes hold.
public struct HydrangeaStandbyElectionPolicy: Codable, Sendable, Equatable {
    /// Off: the owner names only the pinned "Standby Mac" (B5's behaviour).
    public var enabled: Bool
    /// How long an elected peer has to publish coverage of the session before the owner sets it
    /// aside and elects the next one. A pre-B5 peer, or one that cannot open the lane, never does.
    public var coverageGraceSeconds: Double
    /// How long a peer set aside that way stays out of this session's election.
    public var setAsideSeconds: Double

    public init(
        enabled: Bool = true, coverageGraceSeconds: Double = 120, setAsideSeconds: Double = 600
    ) {
        self.enabled = enabled
        self.coverageGraceSeconds = coverageGraceSeconds
        self.setAsideSeconds = setAsideSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, coverageGraceSeconds, setAsideSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        self.init(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled,
            coverageGraceSeconds: try c.decodeIfPresent(Double.self, forKey: .coverageGraceSeconds)
                ?? d.coverageGraceSeconds,
            setAsideSeconds: try c.decodeIfPresent(Double.self, forKey: .setAsideSeconds)
                ?? d.setAsideSeconds)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let d = Self()
        if enabled != d.enabled { try c.encode(enabled, forKey: .enabled) }
        if coverageGraceSeconds != d.coverageGraceSeconds {
            try c.encode(coverageGraceSeconds, forKey: .coverageGraceSeconds)
        }
        if setAsideSeconds != d.setAsideSeconds {
            try c.encode(setAsideSeconds, forKey: .setAsideSeconds)
        }
    }
}

/// The per-session standby scorer (B6; hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md §2). Pure:
/// the owner runs it over its peers' presence cards and paths, and stamps the winner on the
/// session (`HydrangeaSessionWorktree.standbyDeviceID`, `SessionSummary.standbyDeviceID`), so every
/// observer, and the resuscitation ledger after the owner dies, reads one designation.
///
/// **Hard filters.** A standby:
/// - is not the owner;
/// - is reachable over a live direct path now (lanes never ride the relay, B5 §8);
/// - can own sessions and run agents, and is not departing;
/// - is on steady power: always on, or on AC;
/// - shows no strain this build knows (Low Power Mode, serious heat, a critically low disk);
/// - holds the project (a descriptor matching the owner's), and the key its lane is sealed under.
///
/// **Preference**, in order:
/// 1. the pinned "Standby Mac" (the owner's setting), when it passes the filters;
/// 2. the incumbent: the peer already covering this session at this generation, or the one the
///    owner last elected. A change costs the new standby a full lane reset, so a better peer
///    appearing never displaces a working one;
/// 3. outside the owner's failure domain, when the owner names one;
/// 4. a lower round trip on the path (a peer with none measured ranks after every measured one);
/// 5. always on, before AC alone;
/// 6. less loaded (`MeshDispatchScorer.effectiveLoad`);
/// 7. device ID.
public enum HydrangeaStandbyElection {
    /// One peer as the owner sees it.
    public struct Peer: Sendable, Equatable {
        public var deviceID: String
        public var presence: RunnerPresence
        /// A live connection that is not the relay.
        public var directPath: Bool
        /// The path's median heartbeat round trip, when the low-latency tier measures it.
        public var rttMilliseconds: Double?

        public init(
            deviceID: String, presence: RunnerPresence, directPath: Bool,
            rttMilliseconds: Double? = nil
        ) {
            self.deviceID = deviceID
            self.presence = presence
            self.directPath = directPath
            self.rttMilliseconds = rttMilliseconds
        }
    }

    public enum Reason: String, Sendable, Equatable {
        case pinned, incumbent, ranked
    }

    public struct Choice: Sendable, Equatable {
        public var deviceID: String
        public var reason: Reason
    }

    /// Why a peer is not a standby for the session. Diagnostic only.
    public enum Miss: String, Sendable, Equatable {
        case owner, noDirectPath, cannotOwnSessions, departing, notOnSteadyPower, strained
        case projectNotHeld, projectKeyNotHeld, setAside
    }

    /// The session's standby, or nil when no peer qualifies.
    ///
    /// - Parameters:
    ///   - session: the owner's live session.
    ///   - ownerDeviceID: this host.
    ///   - ownerPresence: this host's own card: its project descriptor and failure domain.
    ///   - incumbent: the standby the owner elected last, if any.
    ///   - pin: the owner's "Standby Mac".
    ///   - setAside: peers that never covered the session within the grace.
    public static func elect(
        session: HydrangeaStandbySession, ownerDeviceID: String, ownerPresence: RunnerPresence?,
        peers: [Peer], incumbent: String? = nil, pin: String? = nil, setAside: Set<String> = []
    ) -> Choice? {
        let ownerProject = ownerPresence?.projects.first {
            $0.projectID.rawValue == session.projectID
        }
        let eligible = peers.filter {
            misses($0, session: session, ownerDeviceID: ownerDeviceID,
                   ownerProject: ownerProject, setAside: setAside).isEmpty
        }
        if let pin, eligible.contains(where: { $0.deviceID == pin }) {
            return Choice(deviceID: pin, reason: .pinned)
        }
        if let incumbent, eligible.contains(where: { $0.deviceID == incumbent }) {
            return Choice(deviceID: incumbent, reason: .incumbent)
        }
        // A peer that already holds a ready lane of the session (the owner relaunched, or lost
        // its record of the election) keeps it.
        if let covering = eligible.filter({ HydrangeaStandbyEvidence.covers(
            $0.presence.standbyCoverage, sessionID: session.sessionID, ownerDeviceID: ownerDeviceID,
            generation: session.ownerGeneration) }).map(\.deviceID).sorted().first
        {
            return Choice(deviceID: covering, reason: .incumbent)
        }
        let avoid = HydrangeaFailureDomain.normalized(ownerPresence?.failureDomain)
        let ranked = eligible.sorted { a, b in
            let aSame = avoid != nil && HydrangeaFailureDomain.normalized(a.presence.failureDomain) == avoid
            let bSame = avoid != nil && HydrangeaFailureDomain.normalized(b.presence.failureDomain) == avoid
            if aSame != bSame { return !aSame }
            switch (a.rttMilliseconds, b.rttMilliseconds) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            if a.presence.alwaysOn != b.presence.alwaysOn { return a.presence.alwaysOn }
            let aLoad = MeshDispatchScorer.effectiveLoad(a.presence)
            let bLoad = MeshDispatchScorer.effectiveLoad(b.presence)
            if aLoad != bLoad { return aLoad < bLoad }
            return a.deviceID < b.deviceID
        }
        return ranked.first.map { Choice(deviceID: $0.deviceID, reason: .ranked) }
    }

    /// Every peer's misses for `session` (B9 W0), keyed by device ID, under the same filters
    /// `elect` applies. Empty when `peers` is empty. Diagnostic only: it never changes who is
    /// elected.
    public static func peerMisses(
        session: HydrangeaStandbySession, ownerDeviceID: String, ownerPresence: RunnerPresence?,
        peers: [Peer], setAside: Set<String> = []
    ) -> [String: [Miss]] {
        let ownerProject = ownerPresence?.projects.first {
            $0.projectID.rawValue == session.projectID
        }
        var result: [String: [Miss]] = [:]
        for peer in peers {
            result[peer.deviceID] = misses(
                peer, session: session, ownerDeviceID: ownerDeviceID,
                ownerProject: ownerProject, setAside: setAside)
        }
        return result
    }

    /// Every hard filter `peer` fails for `session`, in a fixed order.
    public static func misses(
        _ peer: Peer, session: HydrangeaStandbySession, ownerDeviceID: String,
        ownerProject: ProjectDescriptor?, setAside: Set<String> = []
    ) -> [Miss] {
        var misses: [Miss] = []
        let presence = peer.presence
        if peer.deviceID == ownerDeviceID { misses.append(.owner) }
        if !peer.directPath { misses.append(.noDirectPath) }
        if !presence.canRunAgents || !presence.kind.canOwnSessions {
            misses.append(.cannotOwnSessions)
        }
        if presence.departing != nil { misses.append(.departing) }
        if !presence.isOnSteadyPower { misses.append(.notOnSteadyPower) }
        if presence.isStrained { misses.append(.strained) }
        let holds = presence.projects.contains {
            $0.projectID.rawValue == session.projectID || (ownerProject.map($0.matches) ?? false)
        }
        if !holds { misses.append(.projectNotHeld) }
        if !presence.decryptableProjectKeyGenerations.contains(where: {
            $0.projectUUID == session.projectUUID
        }) {
            misses.append(.projectKeyNotHeld)
        }
        if setAside.contains(peer.deviceID) { misses.append(.setAside) }
        return misses
    }
}
