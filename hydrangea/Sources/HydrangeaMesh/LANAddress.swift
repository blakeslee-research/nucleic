import Foundation
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Listener-bound LAN addresses suitable for publishing to a remote pairing client.
public enum LANAddress {
    enum Family: Int, Sendable {
        case ipv4
        case ipv6
    }

    /// Injectable interface row used by the collector and its deterministic-ordering tests.
    struct InterfaceAddress: Sendable, Equatable {
        let interface: String
        let family: Family
        let host: String
    }

    private struct CanonicalAddress {
        let interface: String
        let family: Family
        let host: String
        let bytes: [UInt8]
    }

    /// Every usable address on an active, non-loopback interface, paired with the listener's
    /// single bound port. Private IPv4, IPv6 ULA, and globally routed addresses are retained;
    /// unspecified, multicast, loopback, and link-local addresses are not useful remotely.
    public static func candidates(port: UInt16) -> [WireLANEndpoint] {
        candidates(from: interfaceAddresses(), port: port)
    }

    /// The legacy single-IPv4 projection remains available to older publication paths. It now
    /// uses the same deterministic interface preference and filtering as the candidate collector.
    public static func primaryIPv4() -> String? {
        orderedAddresses(from: interfaceAddresses()).first { $0.family == .ipv4 }?.host
    }

    /// Ordering is deliberately stable: preferred interface class (`en*`, then `bridge*`, then
    /// everything else), interface name, family (IPv4 before IPv6), then numeric address bytes.
    /// Duplicate addresses exposed by more than one interface collapse to the first preferred row.
    static func candidates(
        from addresses: [InterfaceAddress], port: UInt16
    ) -> [WireLANEndpoint] {
        var seen: Set<String> = []
        return orderedAddresses(from: addresses).compactMap { address in
            guard seen.insert(address.host).inserted else { return nil }
            return WireLANEndpoint(host: address.host, port: port)
        }
    }

    private static func orderedAddresses(
        from addresses: [InterfaceAddress]
    ) -> [CanonicalAddress] {
        addresses.compactMap(canonicalAddress).sorted { lhs, rhs in
            let lhsPreference = interfacePreference(lhs.interface)
            let rhsPreference = interfacePreference(rhs.interface)
            if lhsPreference != rhsPreference { return lhsPreference < rhsPreference }
            if lhs.interface != rhs.interface { return lhs.interface < rhs.interface }
            if lhs.family != rhs.family { return lhs.family.rawValue < rhs.family.rawValue }
            return lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
        }
    }

    /// Darwin names its physical ports `en*`; Linux uses `eth*`, `en*` (predictable names) and
    /// `wl*`. Linux's container and VM plumbing (`docker0`, `br-*`, `veth*`, `virbr*`, `cni*`,
    /// `flannel*`, `podman*`, `lxc*`) sorts last: those addresses are reachable only from the same
    /// host, and alphabetically `docker0` would otherwise lead `eth0`.
    private static func interfacePreference(_ name: String) -> Int {
        if isSharingBridge(name) { return 4 }
        if name.hasPrefix("en") || name.hasPrefix("eth") || name.hasPrefix("wl") { return 0 }
        if name.hasPrefix("bridge") { return 1 }
        let hostLocal = ["docker", "br-", "veth", "virbr", "cni", "flannel", "podman", "lxc"]
        if hostLocal.contains(where: name.hasPrefix) { return 3 }
        return 2
    }

    /// macOS's virtual-machine plumbing, `vmenet*`/`vmnet*`: only this Mac's guests can reach
    /// those addresses, so they are never published.
    static func isVirtualMachineInterface(_ name: String) -> Bool {
        name.hasPrefix("vmenet") || name.hasPrefix("vmnet")
    }

    /// The `bridgeN` (N ≥ 100) that vmnet shared NAT and Internet Sharing create (`bridge100`
    /// carries the Virtualization framework's 192.168.64.1). A VM bridge is reachable only from
    /// this Mac's guests, so a peer that dials it first waits out its whole dial deadline
    /// (Canary 1025: 4 s per redial on `192.168.64.1`); but Internet Sharing's is a real link to
    /// the devices it serves, so it is ranked last rather than dropped. `bridge0`, the
    /// Thunderbolt Bridge between Macs, is an ordinary bridge.
    static func isSharingBridge(_ name: String) -> Bool {
        guard name.hasPrefix("bridge"), let unit = Int(name.dropFirst("bridge".count)) else {
            return false
        }
        return unit >= 100
    }

    private static func canonicalAddress(_ row: InterfaceAddress) -> CanonicalAddress? {
        guard !isVirtualMachineInterface(row.interface) else { return nil }
        // A scope identifier is only meaningful for link-local IPv6, which is filtered below.
        let unscoped = String(row.host.split(separator: "%", maxSplits: 1)[0])
        switch row.family {
        case .ipv4:
            var address = in_addr()
            guard unscoped.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
                return nil
            }
            let bytes = withUnsafeBytes(of: &address) { Array($0) }
            guard bytes.count == 4,
                  bytes != [0, 0, 0, 0],
                  bytes[0] != 127,
                  !(bytes[0] == 169 && bytes[1] == 254),
                  !(224 ... 239).contains(bytes[0]),
                  bytes != [255, 255, 255, 255]
            else { return nil }
            var output = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &output, socklen_t(output.count)) != nil else {
                return nil
            }
            return CanonicalAddress(
                interface: row.interface, family: row.family,
                host: String(cString: output), bytes: bytes)
        case .ipv6:
            var address = in6_addr()
            guard unscoped.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else {
                return nil
            }
            let bytes = withUnsafeBytes(of: &address) { Array($0) }
            guard bytes.count == 16,
                  bytes.contains(where: { $0 != 0 }),
                  !(bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1),
                  !(bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80),
                  bytes[0] != 0xff
            else { return nil }
            var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &output, socklen_t(output.count)) != nil else {
                return nil
            }
            return CanonicalAddress(
                interface: row.interface, family: row.family,
                host: String(cString: output), bytes: bytes)
        }
    }

    private static func interfaceAddresses() -> [InterfaceAddress] {
        #if canImport(Darwin) || canImport(Glibc)
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var result: [InterfaceAddress] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) == Int32(IFF_UP),
                  flags & Int32(IFF_LOOPBACK) == 0,
                  let address = ptr.pointee.ifa_addr
            else { continue }

            let family: Family
            let length: socklen_t
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                family = .ipv4
                #if canImport(Darwin)
                length = socklen_t(address.pointee.sa_len)
                #else
                length = socklen_t(MemoryLayout<sockaddr_in>.size)
                #endif
            case AF_INET6:
                family = .ipv6
                #if canImport(Darwin)
                length = socklen_t(address.pointee.sa_len)
                #else
                length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                #endif
            default:
                continue
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            result.append(InterfaceAddress(
                interface: String(cString: ptr.pointee.ifa_name),
                family: family,
                host: String(cString: host)))
        }
        return result
        #else
        return []
        #endif
    }
}
