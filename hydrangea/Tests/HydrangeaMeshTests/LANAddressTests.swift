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

    /// Canary 1025: octopus published `192.168.64.1` (bridge100, the Virtualization framework's
    /// shared NAT) first, and atlas spent 4 s timing it out on every redial before the real
    /// address. `vmenet*`/`vmnet*` are dropped; `bridge100+` (also Internet Sharing's, a real link)
    /// is ranked after everything else.
    @Test func virtualMachineInterfacesAreDroppedAndSharingBridgesRankLast() {
        let rows: [LANAddress.InterfaceAddress] = [
            .init(interface: "bridge100", family: .ipv4, host: "192.168.64.1"),
            .init(interface: "bridge100", family: .ipv6, host: "fd9b:5b4f:3a39::1"),
            .init(interface: "bridge101", family: .ipv4, host: "192.168.65.1"),
            .init(interface: "vmenet0", family: .ipv4, host: "192.168.64.2"),
            .init(interface: "vmnet8", family: .ipv4, host: "172.16.128.1"),
            .init(interface: "en0", family: .ipv4, host: "192.168.87.20"),
            .init(interface: "bridge0", family: .ipv4, host: "169.254.0.0"),
            .init(interface: "bridge0", family: .ipv4, host: "10.10.0.2"),
            .init(interface: "docker0", family: .ipv4, host: "172.17.0.1"),
        ]

        let hosts = LANAddress.candidates(from: rows, port: 43_763).map(\.host)

        #expect(hosts == [
            "192.168.87.20", "10.10.0.2", "172.17.0.1",
            "192.168.64.1", "fd9b:5b4f:3a39::1", "192.168.65.1",
        ])
    }

    @Test func onlyVirtualMachineInterfaceNamesAreExcluded() {
        for name in ["vmenet0", "vmenet12", "vmnet1"] {
            #expect(LANAddress.isVirtualMachineInterface(name), "\(name)")
        }
        for name in ["bridge0", "bridge1", "bridge99", "bridge100", "bridge", "bridgeX", "en0",
                     "eth0", "wlan0", "utun3", "awdl0", "docker0"] {
            #expect(!LANAddress.isVirtualMachineInterface(name), "\(name)")
        }
        for name in ["bridge100", "bridge101", "bridge255"] {
            #expect(LANAddress.isSharingBridge(name), "\(name)")
        }
        for name in ["bridge0", "bridge1", "bridge99", "bridge", "bridgeX", "en0"] {
            #expect(!LANAddress.isSharingBridge(name), "\(name)")
        }
    }
}
