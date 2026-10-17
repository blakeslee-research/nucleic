import Testing

@testable import HydrangeaMesh

@Suite struct LANAddressTests {
    @Test func candidatesAreCanonicalFilteredAndDeterministic() {
        let rows: [LANAddress.InterfaceAddress] = [
            .init(interface: "utun3", family: .ipv6, host: "FD00:0:0:0:0:0:0:9"),
            .init(interface: "en1", family: .ipv4, host: "10.0.1.2"),
            .init(interface: "en0", family: .ipv6, host: "2001:0DB8:0:0:0:0:0:2"),
            .init(interface: "en0", family: .ipv4, host: "192.168.1.10"),
            .init(interface: "en0", family: .ipv4, host: "192.168.1.2"),
            .init(interface: "bridge0", family: .ipv4, host: "172.16.0.4"),
            .init(interface: "en0", family: .ipv6, host: "fe80::1%en0"),
            .init(interface: "en0", family: .ipv4, host: "169.254.1.2"),
            .init(interface: "en0", family: .ipv4, host: "127.0.0.2"),
            .init(interface: "en0", family: .ipv6, host: "::1"),
            .init(interface: "en0", family: .ipv4, host: "192.168.1.2"),
        ]

        let expectedHosts = [
            "192.168.1.2", "192.168.1.10", "2001:db8::2",
            "10.0.1.2", "172.16.0.4", "fd00::9",
        ]
        let forward = LANAddress.candidates(from: rows, port: 43_763)
        let reversed = LANAddress.candidates(from: rows.reversed(), port: 43_763)

        #expect(forward.map(\.host) == expectedHosts)
        #expect(forward == reversed)
        #expect(forward.allSatisfy { $0.port == 43_763 })
    }

    @Test func linuxPhysicalInterfacesLeadContainerPlumbing() {
        let rows: [LANAddress.InterfaceAddress] = [
            .init(interface: "docker0", family: .ipv4, host: "172.17.0.1"),
            .init(interface: "br-3f2a", family: .ipv4, host: "172.18.0.1"),
            .init(interface: "veth12ab", family: .ipv4, host: "172.19.0.1"),
            .init(interface: "tailscale0", family: .ipv4, host: "100.64.0.7"),
            .init(interface: "wlan0", family: .ipv4, host: "192.168.4.20"),
            .init(interface: "eth0", family: .ipv4, host: "10.1.2.3"),
            .init(interface: "lo", family: .ipv4, host: "127.0.0.1"),
        ]

        let hosts = LANAddress.candidates(from: rows, port: 43_764).map(\.host)

        #expect(hosts == [
            "10.1.2.3", "192.168.4.20", "100.64.0.7", "172.18.0.1", "172.17.0.1", "172.19.0.1",
        ])
    }
}
