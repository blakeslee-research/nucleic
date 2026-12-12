import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// OPT-0.3.3: the gate's `connect` target now reads `udp4 1.2.3.4:53` / `udp6 [::1]:53` for a
/// datagram socket. The two parsers of the workspaces package that read the target (the lease
/// guest trace and the gate's resolver binding table) must map them, not drop them.
@Suite("UDP connect labels in the workspaces parsers (OPT-0.3.3)")
struct UDPConnectParsingTests {
    private let owner = SessionID(rawValue: "owner-chat")
    private let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private var workspace: LeaseHostedWorkspace {
        LeaseHostedWorkspace(
            leaseID: leaseID, owner: owner, workspaceClass: .linuxVM, guestWorktree: "/work/tree")
    }

    // MARK: Lease guest trace

    private func connectBody(
        gate target: String, port: UInt32? = nil
    ) throws -> HydrangeaTraceNetworkConnect {
        let event = HydrangeaGateEvent(
            containerID: "lease-owner-box", sessionID: owner, kind: .connect, target: target,
            verdict: .observed, timestamp: Date(timeIntervalSince1970: 1_800_000_000), seq: 1,
            pid: 7, command: "dig", port: port)
        let mapped = LeaseGuestTraceTap.traceEvents(
            [event], named: "lease-owner-box", workspace: workspace, host: "grantor",
            fallbackMs: 1)
        guard mapped.count == 1, case .networkConnect(let body) = mapped[0].body else {
            throw ParseError.notAConnect
        }
        return body
    }

    private func connectBody(observed target: String) throws -> HydrangeaTraceNetworkConnect {
        let event = LeaseGuestTraceTap.traceEvent(
            .connect(target: target, atMs: 5), named: "vm-1", workspace: workspace,
            host: "grantor", fallbackMs: 1, coverage: .shellOnly)
        guard case .networkConnect(let body)? = event?.body else { throw ParseError.notAConnect }
        return body
    }

    private enum ParseError: Error { case notAConnect }

    @Test func aGateUdp4ConnectIsUdp4() throws {
        let body = try connectBody(gate: "udp4 1.2.3.4:53", port: 53)
        #expect(body.family == .known(.udp4))
        #expect(body.address == "1.2.3.4")
        #expect(body.port == 53)
    }

    @Test func aGateUdp6ConnectIsUdp6() throws {
        let body = try connectBody(gate: "udp6 [2606:4700::1111]:53", port: 53)
        #expect(body.family == .known(.udp6))
        #expect(body.address == "2606:4700::1111")
        #expect(body.port == 53)
        let loopback = try connectBody(gate: "udp6 [::1]:53")
        #expect(loopback.family == .known(.udp6))
        #expect(loopback.address == "::1")
        #expect(loopback.scope == .known(.loopback))
    }

    @Test func anObservedUdpConnectIsUdp() throws {
        let four = try connectBody(observed: "udp4 1.2.3.4:53")
        #expect(four.family == .known(.udp4) && four.address == "1.2.3.4" && four.port == 53)
        let six = try connectBody(observed: "udp6 [fd00::9]:5353")
        #expect(six.family == .known(.udp6) && six.address == "fd00::9")
    }

    /// The scope of a guest connect this build cannot place is `unknown`, which B7 reads as
    /// reaching the network. A UDP connect keeps that, exactly like the TCP one to the same address.
    @Test func aUdpConnectIsScopedLikeTheTcpOneToTheSameAddress() throws {
        for address in ["1.2.3.4", "10.0.0.9", "127.0.0.1"] {
            let udp = try connectBody(gate: "udp4 \(address):53")
            let tcp = try connectBody(gate: "tcp4 \(address):53")
            #expect(udp.scope == tcp.scope, "\(address)")
            #expect(udp.address == tcp.address && udp.port == tcp.port)
        }
        #expect(try connectBody(gate: "udp4 1.2.3.4:53").scope == .known(.unknown))
    }

    @Test func theOldSpellingsAreUnchanged() throws {
        let tcp4 = try connectBody(gate: "tcp4 1.2.3.4:443")
        #expect(tcp4.family == .known(.tcp4) && tcp4.address == "1.2.3.4" && tcp4.port == 443)
        let tcp6 = try connectBody(gate: "tcp6 [::1]:443")
        #expect(tcp6.family == .known(.tcp6) && tcp6.address == "::1")
        let unix = try connectBody(gate: "unix")
        #expect(unix.family == .known(.unix))
        let other = try connectBody(gate: "af=17")
        #expect(other.family == .known(.other) && other.address == "af=17")
    }

    // MARK: Gate binding table (the resolver join's address)

    @Test func connectAddressReadsUdpTargets() {
        #expect(HydrangeaGateBindingTable.connectAddress("udp4 1.2.3.4:53") == "1.2.3.4")
        #expect(HydrangeaGateBindingTable.connectAddress("udp6 [2606:4700::1]:53") == "2606:4700::1")
        #expect(HydrangeaGateBindingTable.connectAddress("tcp4 1.2.3.4:443") == "1.2.3.4")
        #expect(HydrangeaGateBindingTable.connectAddress("tcp6 [::1]:443") == "::1")
        #expect(HydrangeaGateBindingTable.connectAddress("unix /run/x") == nil)
        #expect(HydrangeaGateBindingTable.connectAddress("af=17") == nil)
        #expect(HydrangeaGateBindingTable.connectAddress("udp4") == nil)
    }

    private func answer(_ qname: String, _ addresses: [String], after: UInt64)
        -> HydrangeaGateResolverRecord
    {
        .init(
            afterSeq: after, qname: qname, qtype: 1, cnameChain: [], addresses: addresses,
            ttlSeconds: 60, rcode: 0)
    }

    private func connect(_ target: String, seq: UInt64, pid: UInt32 = 10) -> HydrangeaGateEvent {
        .init(
            containerID: "ws", sessionID: nil, kind: .connect, target: target, verdict: .observed,
            timestamp: t0, seq: seq, pid: pid, command: "dig", cgroupID: 5)
    }

    /// A UDP connect to an address the resolver answered earlier is named, in stream order, and
    /// filed under its pid like a TCP one. (Naming rests on the address, not on the protocol.)
    @Test func aUdpConnectToAnAnsweredAddressIsNamed() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("quic.example", ["1.1.1.1", "2606:4700::1"], after: 1)), at: t0)
        let four = table.observe(connect("udp4 1.1.1.1:443", seq: 2), at: t0)
        #expect(four?.hostname == "quic.example")
        #expect(four?.basis == .exactAnswer)
        let six = table.observe(connect("udp6 [2606:4700::1]:443", seq: 3), at: t0)
        #expect(six?.hostname == "quic.example")
        #expect(table.contacts(pid: 10).map(\.address) == ["1.1.1.1", "2606:4700::1"])
    }

    /// A connect cannot be named by an answer that came after it, whatever its protocol.
    @Test func aUdpConnectBeforeTheAnswerIsNotNamed() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("late.example", ["1.1.1.1"], after: 4)), at: t0)
        #expect(table.observe(connect("udp4 1.1.1.1:53", seq: 4), at: t0) == nil)
        #expect(table.observe(connect("udp4 1.1.1.1:53", seq: 5), at: t0)?.hostname == "late.example")
    }
}
