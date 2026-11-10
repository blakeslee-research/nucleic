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
    /// Canary 1037: when the owner's lanes last saw each standby's reset acked (nothing in flight
    /// for it any more, frames sent, nothing pending in its outbox), per session and peer. From
    /// then the standby still applies the reset and republishes its card with the coverage, so
    /// the elector waits `HydrangeaStandbyElector.coverageSettleSeconds` for it before a set-aside.
    var resetAcked: [SessionID: [String: Date]] = [:]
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
        /// Canary 1037: the "awaiting coverage" line was logged for this assignment.
        var settleNoted = false
    }

    /// Canary 1037: a standby that worked (a reset was seen going out to it), was set aside, and is
    /// still named because no other peer qualifies.
    private struct Kept: Sendable {
        var deviceID: String
        /// Since when it has been named without covering.
        var since: Date
        /// When the keep line was last logged.
        var notedAt: Date
        /// Canary 1039: graces it ran out without coverage since the keep began. Each is judged
        /// as a set-aside (so a peer that qualifies takes over), but neither logged as one nor
        /// counted in `setAsideCount` / `keepsWithoutAlternative` while the keep is in force.
        var graces = 0
    }

    /// Canary 1037: how long the owner waits, from a standby's reset ack, for the coverage its
    /// presence card then carries (the standby applies the reset, folds it into its coverage and
    /// republishes the card behind a 2 s debounce): a peer still inside it is not set aside. The
    /// 1037 launch set atlas aside 66 s after the ack of a 36-frame, 59 MB reset, and the reset
    /// repeated from the start.
    static let coverageSettleSeconds: TimeInterval = 120
    /// Canary 1037: how often the keep line for a set-aside standby with no alternative repeats.
    static let keepNoticeInterval: TimeInterval = 600

    /// How recent a frame of a standby's reset must be for the reset to count as going out. A
    /// reset part is at most ~1.5 MB (`WireFraming`'s frame cap bounds it lower still) and one
    /// leaves the lane per admission, so on the slowest link the mesh keeps (~0.1 MB/s) a part
    /// leaves every ~15 s; 60 s is four of those, and still short enough that a reset that
    /// stopped (its peer wedged) is judged by the grace again within a minute.
    static let resetProgressWindow: TimeInterval = 60
    /// The most grace the owner grants one assignment for a reset that is going out, in all. A
    /// full reset of a large session (tens of MB) takes minutes on AWDL; 30 minutes is far more
    /// than any reset the ring bound allows needs at the slowest rate above, and bounds a peer
    /// that keeps receiving frames yet never covers (it is then set aside, and kept only when no
    /// other peer qualifies).
    static let resetExtensionCap: TimeInterval = 1800

    private var current: [SessionID: Assignment] = [:]
    private var setAside: [SessionID: [String: Date]] = [:]
    private var kept: [SessionID: Kept] = [:]
    /// Peers set aside so far, for the log and tests. Canary 1039: a kept standby's later graces
    /// (see `Kept.graces`) are not counted again.
    private(set) var setAsideCount = 0
    /// Canary 1037: set-asides of a standby that worked overridden because no other peer
    /// qualified (it stays named rather than nobody), for the log, the soak and tests. Canary
    /// 1039: one per keep begun, not one per grace the keep then runs through.
    private(set) var keepsWithoutAlternative = 0

    /// Canary 1037: each session named on a set-aside standby for want of another, with the peer
    /// and since when it has been named without covering.
    var keptWithoutCoverage: [SessionID: (deviceID: String, since: Date)] {
        kept.mapValues { (deviceID: $0.deviceID, since: $0.since) }
    }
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
        kept = kept.filter { live.contains($0.key) }
        var result: [SessionID: String] = [:]
        noStandbyMisses = [:]
        notices = []
        for session in sessions {
            let id = session.sessionID
            setAside[id] = setAside[id]?.filter { $0.value > now }
            // Canary 1037: a peer that worked and was set aside this pass, with why, for the
            // keep below when no other peer qualifies.
            var asideWorked: (deviceID: String, elapsed: TimeInterval)?
            // Canary 1039: the set-aside of a standby already kept for want of another, logged
            // and counted only if the keep does not go on (another peer, or nobody, is named).
            var repeatAside: (notice: Notice, peer: String)?
            if let assigned = current[id] {
                let assignedPeer = inputs.peers.first { $0.deviceID == assigned.deviceID }
                let covering = assignedPeer.map {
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
                // Canary 1037: the reset acked, the standby still applies it and republishes.
                let ackAge = inputs.resetAcked[id]?[assigned.deviceID].map { now.timeIntervalSince($0) }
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
                    } else if let ackAge, ackAge >= 0, ackAge < Self.coverageSettleSeconds {
                        // Canary 1037: its reset was acked; the coverage that follows it has
                        // `coverageSettleSeconds` from the ack to arrive before a set-aside.
                        if !assigned.settleNoted {
                            current[id]?.settleNoted = true
                            notices.append(Notice(
                                key: "settle|\(id.rawValue)|\(assigned.deviceID)",
                                line: "standby: awaiting coverage from \(assigned.deviceID) for session "
                                    + "\(id.rawValue): its reset was acked \(Int(ackAge)) s ago, "
                                    + "up to \(Int(Self.coverageSettleSeconds)) s from the ack, "
                                    + "\(Int(elapsed)) s into its grace"))
                        }
                    } else {
                        // Every peer set aside is held out for the full hold. One that never
                        // showed a reset going out cannot open the lane, or has no path for it;
                        // one that did (it worked) is kept named below while no other peer
                        // qualifies (Canary 1037: the one-pass nil this replaced made its
                        // standby stop as unwanted and throw a complete replica away).
                        let worked = assigned.sawProgress || progressAt != nil
                        let hold = inputs.policy.setAsideSeconds
                        setAside[id, default: [:]][assigned.deviceID] = now.addingTimeInterval(hold)
                        current[id] = nil
                        if worked { asideWorked = (assigned.deviceID, assigned.extended + elapsed) }
                        var why = ackAge != nil
                            ? "reset acked \(Int(ackAge ?? 0)) s ago"
                            : progressAt == nil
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
                        if ackAge != nil {
                            why += "; coverage never published within "
                                + "\(Int(Self.coverageSettleSeconds)) s of the reset ack"
                        }
                        // Canary 1039: what the owner holds of the peer's card, so the line
                        // tells a card that never arrived from an entry that does not match.
                        why += "; " + Self.peerCardFacts(
                            assignedPeer, sessionID: id, ownerDeviceID: inputs.localDeviceID,
                            generation: session.ownerGeneration, now: now)
                        let aside = Notice(
                            key: "aside|\(id.rawValue)|\(assigned.deviceID)",
                            line: "standby: set aside \(assigned.deviceID) for session "
                                + "\(id.rawValue) after \(Int(elapsed)) s without coverage "
                                + "(\(why)), held out \(Int(hold)) s",
                            resetSession: worked ? id : nil, resetPeer: worked ? assigned.deviceID : nil)
                        if kept[id]?.deviceID == assigned.deviceID {
                            // Kept for want of another: its set-aside was logged once, when the
                            // keep began; this grace is judged again but said only by the keep
                            // line (at most every `keepNoticeInterval`), unless the keep ends.
                            repeatAside = (aside, assigned.deviceID)
                        } else {
                            setAsideCount += 1
                            notices.append(aside)
                        }
                    }
                } else if covering {
                    // Covering restarts the grace: a later stall is judged from here.
                    current[id]?.since = now
                    current[id]?.extended = 0
                    // Canary 1037: and proves the peer: a set-aside it was kept through is over.
                    setAside[id]?[assigned.deviceID] = nil
                    if kept[id]?.deviceID == assigned.deviceID { kept[id] = nil }
                }
            }
            var choice = HydrangeaStandbyElection.elect(
                session: session, ownerDeviceID: inputs.localDeviceID,
                ownerPresence: inputs.ownerPresence, peers: inputs.peers,
                incumbent: current[id]?.deviceID, pin: inputs.pin,
                setAside: Set((setAside[id] ?? [:]).keys)).map({
                    Self.breakingTie($0, session: session, inputs: inputs,
                        setAside: Set((setAside[id] ?? [:]).keys))
                })
            if choice == nil, let keep = keepingWithoutAlternative(
                session, inputs: inputs, asideWorked: asideWorked, now: now)
            {
                choice = keep
            }
            if let repeatAside, choice?.deviceID != repeatAside.peer {
                // Canary 1039: the keep is over (another peer qualifies, or none does): the
                // set-aside stands on its own and is logged and counted as one.
                setAsideCount += 1
                notices.append(repeatAside.notice)
            }
            guard let choice else {
                current[id] = nil
                kept[id] = nil
                noStandbyMisses[id] = HydrangeaStandbyElection.peerMisses(
                    session: session, ownerDeviceID: inputs.localDeviceID,
                    ownerPresence: inputs.ownerPresence, peers: inputs.peers,
                    setAside: Set((setAside[id] ?? [:]).keys))
                continue
            }
            if kept[id].map({ $0.deviceID != choice.deviceID }) == true { kept[id] = nil }
            if current[id]?.deviceID != choice.deviceID {
                // A peer kept for want of another starts a fresh grace, still counted as having
                // worked, so its next set-aside keeps it again rather than naming nobody.
                current[id] = Assignment(
                    deviceID: choice.deviceID, since: now,
                    sawProgress: kept[id]?.deviceID == choice.deviceID)
            }
            result[id] = choice.deviceID
        }
        return result
    }

    /// Canary 1037: no peer qualifies for `session` short of the set-asides. A standby that worked
    /// (set aside on this pass, or kept on an earlier one) and qualifies but for its set-aside is
    /// named still, rather than nobody: its follower would see itself unnamed, stop the lane as
    /// unwanted and throw a complete replica away, and the next election starts its reset over.
    /// Logs `standby: keeping <peer> for session <id> despite ... (no alternative)` when it starts,
    /// then at most once per `keepNoticeInterval`.
    private mutating func keepingWithoutAlternative(
        _ session: HydrangeaStandbySession, inputs: HydrangeaStandbyElectionInputs,
        asideWorked: (deviceID: String, elapsed: TimeInterval)?, now: Date
    ) -> HydrangeaStandbyElection.Choice? {
        let id = session.sessionID
        guard let peer = asideWorked?.deviceID ?? kept[id]?.deviceID else { return nil }
        var others = Set((setAside[id] ?? [:]).keys)
        others.remove(peer)
        guard let again = HydrangeaStandbyElection.elect(
            session: session, ownerDeviceID: inputs.localDeviceID,
            ownerPresence: inputs.ownerPresence, peers: inputs.peers,
            incumbent: peer, pin: inputs.pin, setAside: others),
            again.deviceID == peer
        else { return nil }
        let previous = kept[id].flatMap { $0.deviceID == peer ? $0 : nil }
        let since = previous?.since ?? now.addingTimeInterval(-(asideWorked?.elapsed ?? 0))
        var entry = previous ?? Kept(deviceID: peer, since: since, notedAt: .distantPast)
        // Canary 1039: one keep counted per keep begun; each later grace it runs out is a
        // grace of the keep, not another set-aside overridden.
        if previous == nil {
            keepsWithoutAlternative += 1
        } else if asideWorked?.deviceID == peer {
            entry.graces += 1
        }
        if previous == nil || now.timeIntervalSince(entry.notedAt) >= Self.keepNoticeInterval {
            entry.notedAt = now
            let despite = asideWorked.map { "no coverage after \(Int($0.elapsed)) s" }
                ?? "its set-aside"
            let card = Self.peerCardFacts(
                inputs.peers.first { $0.deviceID == peer }, sessionID: id,
                ownerDeviceID: inputs.localDeviceID, generation: session.ownerGeneration, now: now)
            notices.append(Notice(
                key: "keep|\(id.rawValue)|\(peer)",
                line: "standby: keeping \(peer) for session \(id.rawValue) despite \(despite) "
                    + "(no alternative); named \(Int(now.timeIntervalSince(since))) s without "
                    + "coverage, \(entry.graces) graces since its set-aside; \(card)"))
        }
        kept[id] = entry
        return again
    }

    /// Canary 1039: what the owner holds of a standby's presence card for session `sessionID`,
    /// for its set-aside and keep lines: `peer card: <n> coverage entries, session absent, card
    /// age <s> s`, or with the session present `..., session present, entry owner=<8> gen=<g> vs
    /// expected owner=<8> gen=<g>, card age <s> s` (owner device IDs cut to 8 characters), or
    /// `peer card: none` when the owner holds no card for the peer. The card's age reads its
    /// `updatedAt` (the peer's clock when it composed the card) against `now`.
    static func peerCardFacts(
        _ peer: HydrangeaStandbyElection.Peer?, sessionID: SessionID, ownerDeviceID: String,
        generation: UInt64, now: Date
    ) -> String {
        guard let peer else { return "peer card: none" }
        let coverage = peer.presence.standbyCoverage
        var facts = "peer card: \(coverage.count) coverage entries"
        if let entry = coverage.first(where: { $0.sessionID == sessionID }) {
            facts += ", session present, entry owner=\(entry.ownerDeviceID.prefix(8)) "
                + "gen=\(entry.ownerGeneration) vs expected owner=\(ownerDeviceID.prefix(8)) "
                + "gen=\(generation)"
        } else {
            facts += ", session absent"
        }
        let age = now.timeIntervalSince(peer.presence.updatedAt)
        return facts + ", card age \(age.isFinite ? Int(age.rounded(.down)) : 0) s"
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
