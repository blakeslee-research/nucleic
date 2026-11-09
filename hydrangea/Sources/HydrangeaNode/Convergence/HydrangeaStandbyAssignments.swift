import Foundation
import HydrangeaProtocol

/// The owner's standby assignments (B6), readable without awaiting: the host stamps them on
/// summaries it builds synchronously. A session the election ran for answers its elected standby
/// (nil when no peer qualifies); any other session answers the "Standby Mac" pin, as in B5.
public final class HydrangeaStandbyAssignments: @unchecked Sendable {
    private let lock = NSLock()
    private var assignments: [SessionID: String] = [:]
    private var elected: Set<SessionID> = []
    private var pin: String?
    private var misses: [SessionID: [String: [HydrangeaStandbyElection.Miss]]] = [:]
    /// B6 slice 2: how an arriving transfer reaches a standby lane staged at its destination;
    /// kept here, beside the other standby state the node holds from its initializer on.
    let stagedLaneYield = HydrangeaStagedLaneYield()

    public init(pin: String? = nil) { self.pin = pin }

    /// The standby `id`'s owner names: its elected one, or the pin for a session never elected.
    public func standby(for id: SessionID) -> String? {
        lock.withLock { elected.contains(id) ? assignments[id] : pin }
    }

    /// Every elected session's standby.
    public var all: [SessionID: String] { lock.withLock { assignments } }

    func setPin(_ value: String?) { lock.withLock { pin = value } }

    /// B9 W0: for each session the election ran for and no peer qualified, every peer's misses
    /// (an empty map: there were no peers). Readable without awaiting, so the app can render
    /// "Standby: none (why)" without re-running the election.
    public var standbyMisses: [SessionID: [String: [HydrangeaStandbyElection.Miss]]] {
        lock.withLock { misses }
    }

    /// `id`'s per-peer misses, or nil when it has a standby (or the election did not run for it).
    public func standbyMisses(for id: SessionID) -> [String: [HydrangeaStandbyElection.Miss]]? {
        lock.withLock { misses[id] }
    }

    func setMisses(_ next: [SessionID: [String: [HydrangeaStandbyElection.Miss]]]) {
        lock.withLock { misses = next }
    }

    /// Replaces the elected set; returns the sessions whose answer changed, sorted.
    func replace(_ next: [SessionID: String], elected sessions: Set<SessionID>) -> [SessionID] {
        lock.withLock {
            var changed = Set<SessionID>()
            for id in elected.union(sessions) {
                let before = elected.contains(id) ? assignments[id] : pin
                let after = sessions.contains(id) ? next[id] : pin
                if before != after { changed.insert(id) }
            }
            assignments = next.filter { sessions.contains($0.key) }
            elected = sessions
            return changed.sorted { $0.rawValue < $1.rawValue }
        }
    }
}

/// What one pass of the owner's election reads (B6).
struct HydrangeaStandbyElectionInputs: Sendable {
    var policy: HydrangeaStandbyElectionPolicy
    var localDeviceID: String
    var ownerPresence: RunnerPresence?
    var pin: String?
    var peers: [HydrangeaStandbyElection.Peer]
    /// What the owner's lanes say about a standby's first reset, per session and peer: when a
    /// frame of it last left the lane (the 1035 soak: a 56 MB reset over a 0.46 MB/s link takes
    /// about as long as `coverageGraceSeconds`, so the grace, started at election, ran out
    /// with the reset still going out, every 12 minutes). A peer with no entry has had no
    /// reset in flight.
    var resetProgress: [SessionID: [String: Date]] = [:]
    /// B9 W4: the peers that follow each session's lane as a mirror here (the owner's served
    /// mirror followers, `HydrangeaNodeLanes.servedMirrorHolders`), for the elector's tie-break:
    /// among peers the scorer ranks equal, one already holding the session's tree is elected
    /// (its switch to standby is in place, no re-pull).
    var mirroring: [SessionID: Set<String>] = [:]
}

/// The owner's election over time (B6): `HydrangeaStandbyElection` per session, plus the memory
/// the scorer has none of. It keeps each session's standby while it qualifies (the incumbent),
/// and sets aside a peer that has not published coverage of the session within the grace, so the
/// next one is tried. Times read the node clock.
struct HydrangeaStandbyElector: Sendable {
    private struct Assignment: Sendable {
        var deviceID: String
        var since: Date
        /// Grace already granted for a reset that was going out (see `resetExtensionCap`).
        var extended: TimeInterval = 0
        /// A reset to this peer was seen going out since it was assigned.
        var sawProgress = false
    }

    /// How recent a frame of a standby's reset must be for the reset to count as going out. A
    /// reset part is at most ~1.5 MB (`WireFraming`'s frame cap bounds it lower still) and one
    /// leaves the lane per admission, so on the slowest link the mesh keeps (~0.1 MB/s) a part
    /// leaves every ~15 s; 60 s is four of those, and still short enough that a reset that
    /// stopped (its peer wedged) is judged by the grace again within a minute.
    static let resetProgressWindow: TimeInterval = 60
    /// The most grace the owner grants one assignment for a reset that is going out, in all. A
    /// full reset of a large session (tens of MB) takes minutes on AWDL; 30 minutes is far more
    /// than any reset the ring bound allows needs at the slowest rate above, and bounds a peer
    /// that keeps receiving frames yet never covers (it is then set aside, for one pass).
    static let resetExtensionCap: TimeInterval = 1800

    private var current: [SessionID: Assignment] = [:]
    private var setAside: [SessionID: [String: Date]] = [:]
    /// Peers set aside so far, for the log and tests.
    private(set) var setAsideCount = 0
    /// Times a standby's grace was restarted because its reset was still going out.
    private(set) var graceExtensions = 0

    /// A line the last `run` wants logged, with a key the caller rate-limits on.
    struct Notice: Sendable, Equatable {
        var key: String
        var line: String
        /// Canary 1036b: a set-aside of a peer whose reset was seen going out names its session
        /// and peer, so the caller can append what the owner's lane holds for it.
        var resetSession: SessionID? = nil
        var resetPeer: String? = nil
    }

    /// The notices of the last `run`: a grace extended, a peer set aside (and why).
    private(set) var notices: [Notice] = []
    /// B9 W0: after the last `run`, each session left with no standby and every peer's misses
    /// for it (an empty map when there were no peers). Never changes who is elected.
    private(set) var noStandbyMisses: [SessionID: [String: [HydrangeaStandbyElection.Miss]]] = [:]

    /// The log line for a session with no standby (B9 W0): peers sorted by device ID, each peer's
    /// misses sorted, or "no eligible peers" when the owner has none.
    static func noStandbyLine(
        _ id: SessionID, misses: [String: [HydrangeaStandbyElection.Miss]]
    ) -> String {
        noStandbyLine([id], misses: misses)
    }

    private static func noStandbyReason(
        _ misses: [String: [HydrangeaStandbyElection.Miss]]
    ) -> String {
        let why = misses.keys.sorted().map { peer in
            "\(peer)=" + (misses[peer] ?? []).map(\.rawValue).sorted().joined(separator: ",")
        }.joined(separator: "; ")
        return why.isEmpty ? "no eligible peers" : why
    }

    /// The most session IDs a grouped no-standby line names before "+k more".
    static let noStandbyLineIDLimit = 5

    /// One line for sessions that share `misses`: the single-session form above, or
    /// `standby: <n> sessions (<id>, ..., +<k> more) have no standby: <peer>=<misses>; ...`.
    static func noStandbyLine(
        _ ids: [SessionID], misses: [String: [HydrangeaStandbyElection.Miss]]
    ) -> String {
        let reason = noStandbyReason(misses)
        guard ids.count > 1 else {
            return "standby: session \(ids.first?.rawValue ?? "?") has no standby: " + reason
        }
        var named = ids.prefix(noStandbyLineIDLimit).map(\.rawValue)
        if ids.count > noStandbyLineIDLimit { named.append("+\(ids.count - noStandbyLineIDLimit) more") }
        return "standby: \(ids.count) sessions (\(named.joined(separator: ", "))) have no standby: "
            + reason
    }

    /// The log lines for every session with no standby, sessions whose misses are identical
    /// grouped into one line; ordered by each group's first session ID.
    static func noStandbyLines(
        _ misses: [SessionID: [String: [HydrangeaStandbyElection.Miss]]]
    ) -> [String] {
        var groups: [String: [SessionID]] = [:]
        for id in misses.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            groups[noStandbyReason(misses[id] ?? [:]), default: []].append(id)
        }
        return groups.values.sorted { $0[0].rawValue < $1[0].rawValue }.map {
            noStandbyLine($0, misses: misses[$0[0]] ?? [:])
        }
    }

    /// One pass: the standby of every session in `sessions`, nil-free.
    mutating func run(
        sessions: [HydrangeaStandbySession], inputs: HydrangeaStandbyElectionInputs, now: Date
    ) -> [SessionID: String] {
        let live = Set(sessions.map(\.sessionID))
        current = current.filter { live.contains($0.key) }
        setAside = setAside.filter { live.contains($0.key) }
        var result: [SessionID: String] = [:]
        noStandbyMisses = [:]
        notices = []
        for session in sessions {
            let id = session.sessionID
            setAside[id] = setAside[id]?.filter { $0.value > now }
            if let assigned = current[id] {
                let covering = inputs.peers.first { $0.deviceID == assigned.deviceID }.map {
                    HydrangeaStandbyEvidence.covers(
                        $0.presence.standbyCoverage, sessionID: id,
                        ownerDeviceID: inputs.localDeviceID, generation: session.ownerGeneration)
                } ?? false
                // The grace is for a peer that does nothing: one whose reset is still going out
                // (a frame of it left the lane within `resetProgressWindow`) is slow, not silent.
                let progressAt = inputs.resetProgress[id]?[assigned.deviceID]
                let progressAge = progressAt.map { now.timeIntervalSince($0) }
                let progressing = progressAge.map { $0 <= Self.resetProgressWindow } ?? false
                // Canary 1036b: once per assignment, the owner's lanes reporting this peer's reset
                // (proof the progress keys match the elected peer); logged after this pass's
                // extension or set-aside line.
                let firstProgress = progressAt != nil && !assigned.sawProgress
                    ? Notice(
                        key: "progress|\(id.rawValue)|\(assigned.deviceID)",
                        line: "standby: reset to \(assigned.deviceID) for session \(id.rawValue) "
                            + "seen going out, last frame \(Int(progressAge ?? 0)) s ago, "
                            + "\(Int(now.timeIntervalSince(assigned.since))) s into its grace")
                    : nil
                defer { if let firstProgress { notices.append(firstProgress) } }
                if progressAt != nil { current[id]?.sawProgress = true }
                let elapsed = now.timeIntervalSince(assigned.since)
                if !covering, elapsed >= inputs.policy.coverageGraceSeconds {
                    if progressing, assigned.extended < Self.resetExtensionCap {
                        current[id]?.since = now
                        current[id]?.extended = assigned.extended + elapsed
                        graceExtensions += 1
                        notices.append(Notice(
                            key: "extend|\(id.rawValue)|\(assigned.deviceID)",
                            line: "standby: grace extended for \(assigned.deviceID) on session "
                                + "\(id.rawValue): reset in flight, last frame "
                                + "\(Int(progressAge ?? 0)) s ago, \(Int(assigned.extended + elapsed)) s "
                                + "of \(Int(Self.resetExtensionCap)) s granted"))
                    } else {
                        // A peer that never showed a reset going out is set aside for the full
                        // hold (it cannot open the lane, or has no path for it). One that did
                        // is set aside for this pass only: it was working, so it is tried again
                        // from a fresh grace rather than kept out for 10 minutes.
                        let worked = assigned.sawProgress || progressAt != nil
                        let hold = worked ? 0 : inputs.policy.setAsideSeconds
                        setAside[id, default: [:]][assigned.deviceID] = now.addingTimeInterval(hold)
                        setAsideCount += 1
                        current[id] = nil
                        var why = progressAt == nil
                            ? (worked ? "reset progress: none now (earlier frames seen)" : "reset progress: none")
                            : (progressing ? "reset progress: cap of \(Int(Self.resetExtensionCap)) s reached"
                                : "reset progress: stale, last frame \(Int(progressAge ?? 0)) s ago")
                        if worked {
                            // Canary 1036b: a reset was going out to it: say how far the grace
                            // went, so the set-aside reads against the lane's own facts.
                            why += "; extension \(Int(assigned.extended)) s of "
                                + "\(Int(Self.resetExtensionCap)) s granted, "
                                + "\(Int(assigned.extended + elapsed)) s since elected"
                        }
                        notices.append(Notice(
                            key: "aside|\(id.rawValue)|\(assigned.deviceID)",
                            line: "standby: set aside \(assigned.deviceID) for session "
                                + "\(id.rawValue) after \(Int(elapsed)) s without coverage "
                                + "(\(why)), held out \(Int(hold)) s",
                            resetSession: worked ? id : nil, resetPeer: worked ? assigned.deviceID : nil))
                    }
                } else if covering {
                    // Covering restarts the grace: a later stall is judged from here.
                    current[id]?.since = now
                    current[id]?.extended = 0
                }
            }
            guard let choice = HydrangeaStandbyElection.elect(
                session: session, ownerDeviceID: inputs.localDeviceID,
                ownerPresence: inputs.ownerPresence, peers: inputs.peers,
                incumbent: current[id]?.deviceID, pin: inputs.pin,
                setAside: Set((setAside[id] ?? [:]).keys)).map({
                    Self.breakingTie($0, session: session, inputs: inputs,
                        setAside: Set((setAside[id] ?? [:]).keys))
                })
            else {
                current[id] = nil
                noStandbyMisses[id] = HydrangeaStandbyElection.peerMisses(
                    session: session, ownerDeviceID: inputs.localDeviceID,
                    ownerPresence: inputs.ownerPresence, peers: inputs.peers,
                    setAside: Set((setAside[id] ?? [:]).keys))
                continue
            }
            if current[id]?.deviceID != choice.deviceID {
                current[id] = Assignment(deviceID: choice.deviceID, since: now)
            }
            result[id] = choice.deviceID
        }
        return result
    }

    /// B9 W4, the election tie-break: a ranked choice (no pin, incumbent or covering peer decided
    /// it) is replaced by the deterministic pick among the eligible peers the scorer cannot tell
    /// apart from it (same failure-domain standing, round trip, power and load,
    /// `HydrangeaStandbyElection.elect`'s order short of the device ID): first a peer already
    /// mirroring the session (`HydrangeaStandbyElectionInputs.mirroring`), whose switch to
    /// standby keeps its tree and cursor, then the lower device ID. A pure function of the
    /// inputs, so the owner names the same standby on every pass and the choice never flaps
    /// between equal peers; pinned and incumbent choices are returned as they are.
    static func breakingTie(
        _ choice: HydrangeaStandbyElection.Choice, session: HydrangeaStandbySession,
        inputs: HydrangeaStandbyElectionInputs, setAside: Set<String>
    ) -> HydrangeaStandbyElection.Choice {
        guard choice.reason == .ranked else { return choice }
        let ownerProject = inputs.ownerPresence?.projects.first {
            $0.projectID.rawValue == session.projectID
        }
        let eligible = inputs.peers.filter {
            HydrangeaStandbyElection.misses(
                $0, session: session, ownerDeviceID: inputs.localDeviceID,
                ownerProject: ownerProject, setAside: setAside
            ).isEmpty
        }
        guard let winner = eligible.first(where: { $0.deviceID == choice.deviceID }) else {
            return choice
        }
        let avoid = HydrangeaFailureDomain.normalized(inputs.ownerPresence?.failureDomain)
        func rank(_ peer: HydrangeaStandbyElection.Peer) -> TieRank {
            TieRank(
                sameDomain: avoid != nil
                    && HydrangeaFailureDomain.normalized(peer.presence.failureDomain) == avoid,
                rttMilliseconds: peer.rttMilliseconds, alwaysOn: peer.presence.alwaysOn,
                load: MeshDispatchScorer.effectiveLoad(peer.presence))
        }
        let winning = rank(winner)
        let mirroring = inputs.mirroring[session.sessionID] ?? []
        let tied = eligible.filter { rank($0) == winning }
        guard tied.count > 1,
            let pick = tied.min(by: { a, b in
                let (aMirrors, bMirrors) = (mirroring.contains(a.deviceID), mirroring.contains(b.deviceID))
                if aMirrors != bMirrors { return aMirrors }
                return a.deviceID < b.deviceID
            })
        else { return choice }
        return HydrangeaStandbyElection.Choice(deviceID: pick.deviceID, reason: .ranked)
    }

    /// What `elect` ranks a peer by, short of its device ID.
    private struct TieRank: Equatable {
        var sameDomain: Bool
        var rttMilliseconds: Double?
        var alwaysOn: Bool
        var load: Double
    }
}
