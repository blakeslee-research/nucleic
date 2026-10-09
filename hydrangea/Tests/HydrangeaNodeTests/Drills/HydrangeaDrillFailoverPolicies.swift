import Foundation
import HydrangeaProtocol

// Reference failover policies for the drill harness's own tests. They are NOT node behaviour:
// the node has no detection or election yet (platform plan B4). They exist so the harness is
// proven able to pass a correct takeover and to fail an unsafe one, and as the shape B4's real
// monitor plugs into: when it lands, the runner drives it instead, and the liveness expectations
// written in the scenario files start to count.

/// Claims every session whose owner it cannot reach. Deliberately unsafe: an observer's own
/// outage looks exactly like everyone else dying, so this seizes sessions from healthy hosts.
struct DrillNaiveFailoverPolicy: DrillFailoverPolicy {
    var capabilities: Set<HydrangeaDrillCapability> { [.automaticFailover] }

    func claims(_ view: DrillHostView) -> [SessionID] {
        view.sessions.filter {
            $0.storedOwner != view.deviceID && !view.linkedPeers.contains($0.storedOwner)
        }.map(\.id)
    }
}

/// The general tier, in the shape AGENT_RESUSCITATION §6 describes: only a refuge claims; only a
/// candidate session; only once the manual gate confirms the owner gone (relay `hostAbsent` and no
/// live connection) and nothing has been heard from it for `tDeadSeconds`; and only the
/// lowest-ID refuge this host can see, so two refuges rarely race (the fence settles it when
/// they do).
struct DrillConfirmedGoneElectionPolicy: DrillFailoverPolicy {
    var tDeadSeconds: Double = 45

    var capabilities: Set<HydrangeaDrillCapability> { [.automaticFailover] }

    func claims(_ view: DrillHostView) -> [SessionID] {
        guard view.isRefuge, isElected(view) else { return [] }
        return view.sessions.filter { session in
            session.isCandidate && session.storedOwner != view.deviceID
                && view.confirmedGone.contains(session.storedOwner)
                && silence(of: session.storedOwner, in: view) >= tDeadSeconds - 1e-9
        }.map(\.id)
    }

    func isElected(_ view: DrillHostView) -> Bool {
        let visible = view.refugeDeviceIDs.filter {
            $0 == view.deviceID || view.linkedPeers.contains($0)
        }
        return visible.min() == view.deviceID
    }

    func silence(of deviceID: String, in view: DrillHostView) -> Double {
        guard let last = view.lastContact[deviceID] else { return .infinity }
        return view.now.timeIntervalSince(last)
    }
}

/// The low-latency tier (platform plan B4): on a qualifying direct path (wired or LAN, measured
/// RTT and jitter under thresholds, both ends on AC) a standby refuge claims after `misses`
/// heartbeats go unanswered. Anything else falls back to the general tier. The thresholds are
/// placeholders until F4 measures real distributions.
struct DrillSubSecondTierPolicy: DrillFailoverPolicy {
    var heartbeatSeconds: Double = 0.1
    var misses: Int = 3
    var maxRTTMilliseconds: Double = 5
    var maxJitterMilliseconds: Double = 1
    var general = DrillConfirmedGoneElectionPolicy()

    var capabilities: Set<HydrangeaDrillCapability> { [.automaticFailover, .subSecondDetection] }

    func qualifies(_ owner: String, in view: DrillHostView) -> Bool {
        guard let path = view.directPaths[owner] else { return false }
        return (path.medium == .wired || path.medium == .lan)
            && path.rttMilliseconds <= maxRTTMilliseconds
            && path.jitterMilliseconds <= maxJitterMilliseconds
            && view.simulatedPower[owner] == "ac" && view.simulatedPower[view.deviceID] == "ac"
    }

    func claims(_ view: DrillHostView) -> [SessionID] {
        guard view.isRefuge, general.isElected(view) else { return [] }
        let budget = heartbeatSeconds * Double(misses)
        let fast = view.sessions.filter { session in
            session.isCandidate && session.storedOwner != view.deviceID
                && qualifies(session.storedOwner, in: view)
                && general.silence(of: session.storedOwner, in: view) >= budget - 1e-9
        }.map(\.id)
        return Array(Set(fast).union(general.claims(view)))
            .sorted { $0.rawValue < $1.rawValue }
    }
}
