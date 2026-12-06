import Foundation

/// How many candidates of each kind one side offered in a punch attempt. Counts only, never
/// addresses: this is what diagnostics, logs and Mesh Info carry.
public struct DirectCandidateCounts: Sendable, Codable, Equatable {
    public var ipv6: Int
    public var reflexive: Int
    public var local: Int

    public init(ipv6: Int = 0, reflexive: Int = 0, local: Int = 0) {
        self.ipv6 = ipv6
        self.reflexive = reflexive
        self.local = local
    }

    public init(_ candidates: [DirectCandidate]) {
        self.init()
        for candidate in candidates {
            switch candidate.kind {
            case .ipv6: ipv6 += 1
            case .reflexive: reflexive += 1
            case .local: local += 1
            }
        }
    }

    public var total: Int { ipv6 + reflexive + local }
}

/// The result of one direct-upgrade attempt (SYNC_PROTOCOL §3.3), as one side saw it. Built by
/// `DirectUpgradeDriver` on the client and `DirectHostUpgrader` on the host, then logged and
/// kept per connection so Mesh Info can say why a session is still on the relay
/// (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §2.4, D1). Carries no addresses.
public struct DirectAttemptOutcome: Sendable, Codable, Equatable {
    public enum Role: String, Sendable, Codable {
        case client
        case host
    }

    public enum Failure: Sendable, Codable, Equatable {
        /// This side had nothing to offer (no socket, no candidate).
        case noLocalCandidates
        /// Client: the host never answered the offer.
        case noAnswer
        /// The other side declined, with its reason (bounded to `maximumReasonLength`).
        case declined(String)
        /// Both ends classified as symmetric NAT, so the punch was not attempted.
        case bothSymmetric
        /// The other side's offer or answer was malformed.
        case malformedPeerOffer
        /// Client: punched for the whole budget and no acknowledgement came back.
        case noRoundTrip
        /// Host: the client never selected a path. `heardPeer` says whether any of its probes
        /// reached this host (one direction works) or none did.
        case noSelect(heardPeer: Bool)
        /// Client: the host never confirmed the switch.
        case noGo
        /// The punched path did not pass the authenticated probe.
        case verifyFailed
        /// Host: a newer offer on the same connection replaced this attempt.
        case superseded
        /// Bridged direct: the bridged leg worked but measured clearly slower than the relay
        /// (`BridgePathChoice`), so the session stayed on, or went back to, the relay.
        case slowerThanRelay
    }

    public enum Result: Sendable, Codable, Equatable {
        /// The session now rides a direct path that validated over this candidate kind.
        case direct(DirectCandidate.Kind)
        /// The session now rides a bridged leg through `bridgeDeviceID`
        /// (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3).
        case bridged
        case failed(Failure)
    }

    /// The longest decline reason kept. The reason is the peer's text.
    public static let maximumReasonLength = 120

    /// A duration as the `elapsedSeconds` value.
    public static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    public var role: Role
    /// 1-based attempt number on this connection.
    public var attempt: Int
    public var finishedAt: Date
    public var elapsedSeconds: Double
    public var localNAT: NATClass?
    public var remoteNAT: NATClass?
    public var localCandidates: DirectCandidateCounts?
    public var remoteCandidates: DirectCandidateCounts?
    /// For a bridge attempt: the Mac the leg goes (or would have gone) through. Nil for a punch.
    public var bridgeDeviceID: String?
    /// Median round-trip times measured on the attached leg and on the relay when the choice was
    /// made (bridge attempts), in milliseconds.
    public var legRTTMilliseconds: Double?
    public var relayRTTMilliseconds: Double?
    public var result: Result

    public init(
        role: Role,
        attempt: Int,
        finishedAt: Date = Date(),
        elapsedSeconds: Double,
        localNAT: NATClass? = nil,
        remoteNAT: NATClass? = nil,
        localCandidates: DirectCandidateCounts? = nil,
        remoteCandidates: DirectCandidateCounts? = nil,
        bridgeDeviceID: String? = nil,
        legRTTMilliseconds: Double? = nil,
        relayRTTMilliseconds: Double? = nil,
        result: Result
    ) {
        self.legRTTMilliseconds = legRTTMilliseconds
        self.relayRTTMilliseconds = relayRTTMilliseconds
        self.role = role
        self.attempt = attempt
        self.finishedAt = finishedAt
        self.elapsedSeconds = elapsedSeconds
        self.localNAT = localNAT
        self.remoteNAT = remoteNAT
        self.localCandidates = localCandidates
        self.remoteCandidates = remoteCandidates
        self.bridgeDeviceID = bridgeDeviceID
        if case .failed(.declined(let reason)) = result {
            self.result = .failed(.declined(String(reason.prefix(Self.maximumReasonLength))))
        } else {
            self.result = result
        }
    }

    public var succeeded: Bool {
        switch result {
        case .direct, .bridged: return true
        case .failed: return false
        }
    }

    /// The bridge's id as shown in summaries and logs: the first 8 characters.
    private var bridgeShortID: String? { bridgeDeviceID.map { String($0.prefix(8)) } }

    /// One line for Mesh Info, e.g. "Direct over IPv6" or "Direct failed: no round trip within
    /// the time limit · NAT here symmetric, peer cone · IPv6 offered by the peer only".
    public var summary: String {
        summary(bridgeName: nil)
    }

    /// The summary with the bridge Mac named (`bridgeName`, e.g. its label), when known.
    public func summary(bridgeName: String?) -> String {
        let bridge = bridgeName ?? bridgeShortID ?? "another Mac"
        switch result {
        case .direct(let kind):
            switch kind {
            case .ipv6: return "Direct over IPv6"
            case .reflexive: return "Direct (hole punch)"
            case .local: return "Direct over a local address"
            }
        case .bridged:
            return "Bridged via \(bridge)"
        case .failed(.slowerThanRelay):
            guard let leg = legRTTMilliseconds, let relay = relayRTTMilliseconds else {
                return "Relay kept: the bridge via \(bridge) was slower"
            }
            return "Relay kept: the bridge via \(bridge) was slower "
                + "(\(Int(leg.rounded())) ms vs \(Int(relay.rounded())) ms)"
        case .failed(let failure) where bridgeDeviceID != nil:
            return "Bridge via \(bridge) failed: \(Self.phrase(failure))"
        case .failed(let failure):
            var parts = ["Direct failed: \(Self.phrase(failure))"]
            if let localNAT, let remoteNAT {
                parts.append("NAT here \(localNAT.rawValue), peer \(remoteNAT.rawValue)")
            }
            if let ipv6 = ipv6Note { parts.append(ipv6) }
            return parts.joined(separator: " · ")
        }
    }

    /// Whether each side offered a global IPv6 candidate, when both offers are known.
    private var ipv6Note: String? {
        guard let localCandidates, let remoteCandidates else { return nil }
        switch (localCandidates.ipv6 > 0, remoteCandidates.ipv6 > 0) {
        case (true, true): return "IPv6 on both ends"
        case (true, false): return "IPv6 here only"
        case (false, true): return "IPv6 on the peer only"
        case (false, false): return "no IPv6"
        }
    }

    /// Key=value fields for a log line: no addresses, no peer identity (the caller adds a
    /// device-id prefix).
    public var logFields: String {
        var fields = [
            "role=\(role.rawValue)",
            "attempt=\(attempt)",
            "result=\(Self.resultToken(result))",
            "elapsed=\(String(format: "%.1f", elapsedSeconds))s",
        ]
        if let localNAT { fields.append("nat.local=\(localNAT.rawValue)") }
        if let remoteNAT { fields.append("nat.peer=\(remoteNAT.rawValue)") }
        if let c = localCandidates { fields.append("cand.local=v6:\(c.ipv6),refl:\(c.reflexive),lan:\(c.local)") }
        if let c = remoteCandidates { fields.append("cand.peer=v6:\(c.ipv6),refl:\(c.reflexive),lan:\(c.local)") }
        if let via = bridgeShortID { fields.append("via=\(via)") }
        if let leg = legRTTMilliseconds { fields.append("rtt.leg=\(Int(leg.rounded()))ms") }
        if let relay = relayRTTMilliseconds { fields.append("rtt.relay=\(Int(relay.rounded()))ms") }
        if case .failed(.declined(let reason)) = result { fields.append("reason=\"\(reason)\"") }
        return fields.joined(separator: " ")
    }

    static func resultToken(_ result: Result) -> String {
        switch result {
        case .direct(let kind): return "direct.\(kind.rawValue)"
        case .bridged: return "bridged"
        case .failed(let failure):
            switch failure {
            case .noLocalCandidates: return "failed.noLocalCandidates"
            case .noAnswer: return "failed.noAnswer"
            case .declined: return "failed.declined"
            case .bothSymmetric: return "failed.bothSymmetric"
            case .malformedPeerOffer: return "failed.malformed"
            case .noRoundTrip: return "failed.noRoundTrip"
            case .noSelect(let heard): return heard ? "failed.noSelect.heardPeer" : "failed.noSelect.silent"
            case .noGo: return "failed.noGo"
            case .verifyFailed: return "failed.verify"
            case .superseded: return "failed.superseded"
            case .slowerThanRelay: return "failed.slowerThanRelay"
            }
        }
    }

    static func phrase(_ failure: Failure) -> String {
        switch failure {
        case .noLocalCandidates: return "no usable addresses here"
        case .noAnswer: return "the peer didn't answer"
        case .declined(let reason): return "the peer declined (\(reason))"
        case .bothSymmetric: return "both ends are behind symmetric NAT"
        case .malformedPeerOffer: return "the peer's offer was malformed"
        case .noRoundTrip: return "no round trip within the time limit"
        case .noSelect(let heard):
            return heard
                ? "the peer's probes arrived but it never confirmed a path"
                : "no probes from the peer arrived"
        case .noGo: return "the peer never confirmed the switch"
        case .verifyFailed: return "the direct path failed verification"
        case .superseded: return "replaced by a newer attempt"
        case .slowerThanRelay: return "slower than the relay"
        }
    }

    /// The candidate kind a validated endpoint corresponds to among the peer's offered
    /// candidates. An IPv6 endpoint is always `.ipv6`; an IPv4 endpoint that matches no
    /// offered candidate (a symmetric NAT's per-destination port) is the punch, `.reflexive`.
    public static func kind(of endpoint: UDPEndpoint, among candidates: [DirectCandidate]) -> DirectCandidate.Kind {
        if endpoint.isIPv6 { return .ipv6 }
        return candidates.first { $0.endpoint == endpoint }?.kind ?? .reflexive
    }
}
