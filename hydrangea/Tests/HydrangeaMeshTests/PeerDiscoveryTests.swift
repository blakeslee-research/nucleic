import Foundation
import Testing

@testable import HydrangeaMesh

private struct DiscoveryAnswer: PeerDiscovery {
    let delay: Duration
    let values: [PeerEndpoint]

    init(_ values: [PeerEndpoint], delay: Duration = .zero) {
        self.delay = delay
        self.values = values
    }

    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        _ = fingerprint
        if delay > .zero { try? await Task.sleep(for: delay) }
        return values
    }
}

@Suite struct PeerDiscoveryTests {

    @Test func aggregatorCapsHostileSource() async {
        let hundreds = (0..<500).map {
            PeerEndpoint.lan(host: "host-\($0).example", port: UInt16(10_000 + $0))
        }
        let discovery = PeerDiscoveryAggregator(sources: [DiscoveryAnswer(hundreds)])

        #expect(await discovery.endpoints(forFingerprint: "a1") == Array(hundreds.prefix(4)))
    }

    @Test func strictTXTMatchIgnoresLabelsAndRetainsEveryMatchingInstance() {
        let fingerprint = "a1b2c3d4"
        let records = [
            LANDiscoveryServiceRecord(
                serviceName: fingerprint, domain: "local.", txt: nil),
            LANDiscoveryServiceRecord(
                serviceName: fingerprint, domain: "local.", txt: ["other": fingerprint]),
            LANDiscoveryServiceRecord(
                serviceName: fingerprint, domain: "local.", txt: ["fp": "deadbeef"]),
            LANDiscoveryServiceRecord(
                serviceName: "peer-one", domain: "corp.example.", txt: ["fp": fingerprint]),
            LANDiscoveryServiceRecord(
                serviceName: "peer-two", domain: "corp.example.", txt: ["fp": fingerprint]),
        ]

        #expect(LANDiscoveryTXTMatcher.endpoints(
            forFingerprint: fingerprint, in: records) == [
                .bonjour(serviceName: "peer-one", domain: "corp.example."),
                .bonjour(serviceName: "peer-two", domain: "corp.example."),
            ])
        #expect(LANDiscoveryTXTMatcher.endpoints(
            forFingerprint: fingerprint.uppercased(), in: records).isEmpty)
    }

}

#if canImport(NucleicCore)
@Suite struct DiscoveryDomainSettingTests {
    private func defaults() -> UserDefaults {
        let suite = "DiscoveryDomainSettingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

}
#endif
