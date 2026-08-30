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
    @Test func aggregatorRunsConcurrentlyButPreservesSourcePriority() async {
        let local = PeerEndpoint.bonjour(serviceName: "local", domain: "local.")
        let wide = PeerEndpoint.bonjour(serviceName: "wide", domain: "corp.example.")
        let discovery = PeerDiscoveryAggregator(
            sources: [
                DiscoveryAnswer([local], delay: .milliseconds(40)),
                DiscoveryAnswer([wide]),
            ],
            sourceDeadline: .seconds(1))

        #expect(await discovery.endpoints(forFingerprint: "a1") == [local, wide])
    }

    @Test func aggregatorDeduplicatesFirstWins() async {
        let duplicate = PeerEndpoint.bonjour(serviceName: "peer", domain: "local.")
        let later = PeerEndpoint.bonjour(serviceName: "peer", domain: "corp.example.")
        let discovery = PeerDiscoveryAggregator(sources: [
            DiscoveryAnswer([duplicate]),
            DiscoveryAnswer([duplicate, later]),
        ])

        #expect(await discovery.endpoints(forFingerprint: "a1") == [duplicate, later])
    }

    @Test func aggregatorDeadlineDoesNotWaitForSlowSource() async {
        let fast = PeerEndpoint.bonjour(serviceName: "fast", domain: "corp.example.")
        let discovery = PeerDiscoveryAggregator(
            sources: [
                DiscoveryAnswer([], delay: .seconds(2)),
                DiscoveryAnswer([fast]),
            ],
            sourceDeadline: .milliseconds(30))
        let clock = ContinuousClock()
        let started = clock.now

        #expect(await discovery.endpoints(forFingerprint: "a1") == [fast])
        #expect(started.duration(to: clock.now) < .milliseconds(500))
    }

    @Test func aggregatorCapsHostileSource() async {
        let hundreds = (0..<500).map {
            PeerEndpoint.lan(host: "host-\($0).example", port: UInt16(10_000 + $0))
        }
        let discovery = PeerDiscoveryAggregator(sources: [DiscoveryAnswer(hundreds)])

        #expect(await discovery.endpoints(forFingerprint: "a1") == Array(hundreds.prefix(4)))
    }

    @Test func aggregatorReservesCapacityForEveryContributingSource() async {
        let early = (0..<10).map {
            PeerEndpoint.bonjour(serviceName: "dns-\($0)", domain: "corp.example.")
        }
        let laterDNS = PeerEndpoint.bonjour(
            serviceName: "branch", domain: "branch.example.")
        let rendezvous = PeerEndpoint.lan(host: "198.51.100.42", port: 41_000)
        let discovery = PeerDiscoveryAggregator(sources: [
            DiscoveryAnswer(early),
            DiscoveryAnswer([laterDNS]),
            DiscoveryAnswer([rendezvous]),
        ])

        #expect(await discovery.endpoints(forFingerprint: "a1") == [
            early[0], laterDNS, rendezvous, early[1],
        ])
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

    @Test func endpointReportsWhetherDiscoveryWasWideArea() {
        #expect(!PeerEndpoint.bonjour(
            serviceName: "peer", domain: "local.").isWideAreaDiscovery)
        #expect(PeerEndpoint.bonjour(
            serviceName: "peer", domain: "Corp.Example.").isWideAreaDiscovery)
        #expect(!PeerEndpoint.lan(host: "10.0.0.2", port: 41_000).isWideAreaDiscovery)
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

    @Test func defaultModeIsOff() {
        #expect(DiscoveryDomainSetting.resolveMode(
            environment: [:], defaults: defaults()) == .off)
        #expect(DiscoveryDomainSetting.resolveDomains(
            environment: [:], defaults: defaults()).isEmpty)
    }

    @Test func normalizationAndParsingAreStrictAndStable() {
        #expect(DiscoveryDomainSetting.normalize("  CORP.Example..  ") == "corp.example.")
        #expect(DiscoveryDomainSetting.normalize("local.") == nil)
        #expect(DiscoveryDomainSetting.normalize("bad..example") == nil)
        #expect(DiscoveryDomainSetting.normalize("") == nil)
        #expect(DiscoveryDomainSetting.normalize(
            String(repeating: "a", count: 250) + ".com") == nil)
        #expect(DiscoveryDomainSetting.parseDomains(
            " Corp.Example,branch.example.,corp.example.,local.,bad..example") == [
                "corp.example.", "branch.example.",
            ])
    }

    @Test func environmentTakesPrecedenceOverDefaults() {
        let defaults = defaults()
        DiscoveryDomainSetting.save(
            domains: ["defaults.example"], mode: .manual, defaults: defaults)
        #expect(DiscoveryDomainSetting.resolveDomains(
            environment: [
                DiscoveryDomainSetting.domainsEnvironmentKey: "ENV.Example",
            ], defaults: defaults) == ["env.example."])
        #expect(DiscoveryDomainSetting.resolveDomains(
            environment: [
                DiscoveryDomainSetting.modeEnvironmentKey: "off",
                DiscoveryDomainSetting.domainsEnvironmentKey: "env.example",
            ], defaults: defaults).isEmpty)
    }
}
#endif
