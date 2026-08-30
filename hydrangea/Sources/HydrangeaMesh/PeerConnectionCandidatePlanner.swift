import Foundation

/// The single transport-order policy shared by initial pairing and managed reconnects.
///
/// Discovery remains an input rather than an owned dependency: today's `PeerLANBrowsing` result
/// and a future multi-source `PeerDiscovery.endpoints(forFingerprint:)` result both feed the same
/// `[PeerEndpoint]` parameter without changing this API.
public struct PeerConnectionCandidatePlanner: Sendable {
    public enum Purpose: Sendable {
        case pair
        case reconnect
    }

    /// Per-candidate bounds plus the whole pairing-ceremony bound. Tests can inject short values
    /// by constructing the planner passed to `PeerClient`; production uses these defaults.
    public struct Deadlines: Sendable {
        public static let standard = Deadlines(
            connect: .seconds(8),
            pairHandshake: .seconds(130),
            reconnectHandshake: .seconds(10),
            pairCeremony: .seconds(120))

        public var connect: Duration
        public var pairHandshake: Duration
        public var reconnectHandshake: Duration
        public var pairCeremony: Duration

        public init(
            connect: Duration,
            pairHandshake: Duration,
            reconnectHandshake: Duration,
            pairCeremony: Duration = .seconds(120)
        ) {
            self.connect = connect
            self.pairHandshake = pairHandshake
            self.reconnectHandshake = reconnectHandshake
            self.pairCeremony = pairCeremony
        }
    }

    public let deadlines: Deadlines

    public init(deadlines: Deadlines = .standard) {
        self.deadlines = deadlines
    }

    /// Return live LAN, explicit/persisted LAN, Tailnet, then Relay candidates.
    ///
    /// The comparator is deliberately independent of the current system path: source rank, then
    /// transport-kind rank (`bonjour`, `lan`, `tailnet`, `relay`), live before persisted within a
    /// class, and then the caller's original array index. A case-folded canonical address/service
    /// string, port, and original spelling are only final stabilizers. This preserves interface
    /// preference encoded by `LANAddress.orderedAddresses` and `PairingPayload.lanCandidates`
    /// while remaining a total order. Hostnames are compared without brackets or a trailing root
    /// dot. An identical normalized host/port is tried only once even when discovery and
    /// persistence both supplied it; the earlier (live/better transport) entry wins. Bonjour
    /// services and Relay memberships use their own stable identities.
    public func candidates(
        explicitOrPersisted: [PeerEndpoint],
        liveDiscovered: [PeerEndpoint] = [],
        purpose: Purpose
    ) -> [PeerEndpoint] {
        // Pair and reconnect intentionally share one policy. Keeping the purpose in the API lets
        // later policy additions remain centralized rather than growing another call-site order.
        switch purpose {
        case .pair, .reconnect:
            break
        }

        var ranked: [RankedCandidate] = []
        ranked.reserveCapacity(liveDiscovered.count + explicitOrPersisted.count)
        for (originalIndex, endpoint) in liveDiscovered.enumerated()
            where endpoint.transport == .lan || endpoint.transport == .tailnet
        {
            ranked.append(RankedCandidate(
                endpoint: endpoint, isLive: true, originalIndex: originalIndex))
        }
        for (originalIndex, endpoint) in explicitOrPersisted.enumerated() {
            ranked.append(RankedCandidate(
                endpoint: endpoint, isLive: false, originalIndex: originalIndex))
        }
        ranked.sort(by: Self.precedes)

        var seen: Set<EndpointIdentity> = []
        return ranked.compactMap { candidate in
            guard seen.insert(candidate.identity).inserted else { return nil }
            return candidate.endpoint
        }
    }

    private struct RankedCandidate {
        let endpoint: PeerEndpoint
        let sourceRank: Int
        let kindRank: Int
        let liveRank: Int
        let originalIndex: Int
        let canonicalAddress: String
        let port: UInt16
        let originalSpelling: String
        let identity: EndpointIdentity

        init(endpoint: PeerEndpoint, isLive: Bool, originalIndex: Int) {
            self.endpoint = endpoint
            self.liveRank = isLive ? 0 : 1
            self.originalIndex = originalIndex
            switch endpoint {
            case .bonjour(let serviceName, let domain):
                sourceRank = isLive ? 0 : 1
                kindRank = 0
                canonicalAddress = "\(Self.normalize(serviceName))\u{0}\(Self.normalize(domain))"
                port = 0
                originalSpelling = "\(serviceName)\u{0}\(domain)"
                identity = .bonjour(
                    serviceName: Self.normalize(serviceName), domain: Self.normalize(domain))
            case .lan(let host, let endpointPort):
                sourceRank = isLive ? 0 : 1
                kindRank = 1
                canonicalAddress = Self.normalize(host)
                port = endpointPort
                originalSpelling = host
                identity = .socket(host: Self.normalize(host), port: endpointPort)
            case .tailnet(let host, let endpointPort):
                sourceRank = 2
                kindRank = 2
                canonicalAddress = Self.normalize(host)
                port = endpointPort
                originalSpelling = host
                identity = .socket(host: Self.normalize(host), port: endpointPort)
            case .relay(let baseURLString, let membershipToken):
                sourceRank = 3
                kindRank = 3
                canonicalAddress = "\(baseURLString ?? "")\u{0}\(membershipToken)"
                port = 0
                originalSpelling = canonicalAddress
                identity = .relay(baseURLString: baseURLString, membershipToken: membershipToken)
            }
        }

        private static func normalize(_ value: String) -> String {
            var normalized = value.lowercased()
            if normalized.hasPrefix("["), normalized.hasSuffix("]") {
                normalized = String(normalized.dropFirst().dropLast())
            }
            if normalized.hasSuffix(".") { normalized.removeLast() }
            return normalized
        }
    }

    private enum EndpointIdentity: Hashable {
        case socket(host: String, port: UInt16)
        case bonjour(serviceName: String, domain: String)
        case relay(baseURLString: String?, membershipToken: String)
    }

    private static func precedes(_ lhs: RankedCandidate, _ rhs: RankedCandidate) -> Bool {
        if lhs.sourceRank != rhs.sourceRank { return lhs.sourceRank < rhs.sourceRank }
        if lhs.kindRank != rhs.kindRank { return lhs.kindRank < rhs.kindRank }
        if lhs.liveRank != rhs.liveRank { return lhs.liveRank < rhs.liveRank }
        if lhs.originalIndex != rhs.originalIndex { return lhs.originalIndex < rhs.originalIndex }
        if lhs.canonicalAddress != rhs.canonicalAddress {
            return lhs.canonicalAddress < rhs.canonicalAddress
        }
        if lhs.port != rhs.port { return lhs.port < rhs.port }
        return lhs.originalSpelling < rhs.originalSpelling
    }
}
