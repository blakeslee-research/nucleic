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
}

/// The owner's election over time (B6): `HydrangeaStandbyElection` per session, plus the memory
/// the scorer has none of. It keeps each session's standby while it qualifies (the incumbent),
/// and sets aside a peer that has not published coverage of the session within the grace, so the
/// next one is tried. Times read the node clock.
struct HydrangeaStandbyElector: Sendable {
    private struct Assignment: Sendable {
        var deviceID: String
        var since: Date
    }

    private var current: [SessionID: Assignment] = [:]
    private var setAside: [SessionID: [String: Date]] = [:]
    /// Peers set aside so far, for the log and tests.
    private(set) var setAsideCount = 0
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
        for session in sessions {
            let id = session.sessionID
            setAside[id] = setAside[id]?.filter { $0.value > now }
            if let assigned = current[id] {
                let covering = inputs.peers.first { $0.deviceID == assigned.deviceID }.map {
                    HydrangeaStandbyEvidence.covers(
                        $0.presence.standbyCoverage, sessionID: id,
                        ownerDeviceID: inputs.localDeviceID, generation: session.ownerGeneration)
                } ?? false
                if !covering,
                    now.timeIntervalSince(assigned.since) >= inputs.policy.coverageGraceSeconds
                {
                    setAside[id, default: [:]][assigned.deviceID] =
                        now.addingTimeInterval(inputs.policy.setAsideSeconds)
                    setAsideCount += 1
                    current[id] = nil
                } else if covering {
                    // Covering restarts the grace: a later stall is judged from here.
                    current[id]?.since = now
                }
            }
            guard let choice = HydrangeaStandbyElection.elect(
                session: session, ownerDeviceID: inputs.localDeviceID,
                ownerPresence: inputs.ownerPresence, peers: inputs.peers,
                incumbent: current[id]?.deviceID, pin: inputs.pin,
                setAside: Set((setAside[id] ?? [:]).keys))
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
}
