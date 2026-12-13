import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// OPT-0.3.3: the node's resolver join (`HydrangeaNodeTrace`, the kernel `connect` record) now
/// covers a datagram connect (`udp4 1.2.3.4:443`, `udp6 [::1]:443`) as it covers a stream one.
/// The producers' order is the one `HydrangeaNodeTraceResolverTests` uses: the guest resolver's
/// answer is observed (its own stream sequence) before the kernel record of the connect that
/// follows it, and the record's `aux` carries the port the gate read.
@Suite("Hydrangea node trace: UDP connects and the resolver join", .serialized)
struct HydrangeaNodeTraceUDPResolverTests {
    static let session = HydrangeaNodeTraceTests.session

    static func record(seq: UInt64, path: String, port: UInt32) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 7, cgroupID: 70, dropped: 0, pid: 4_242, type: .known(.connect),
            action: "observed", aux: port, comm: "dig", path: path, sessions: [session])
    }

    private func connects(
        answers: [(qname: String, addresses: [String], seq: UInt64)],
        records: [HydrangeaTraceKernelRecord]
    ) async throws -> [HydrangeaTraceNetworkConnect] {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var observations = HydrangeaNodeTraceResolverTests.openStep(Self.session, at: t0)
        for answer in answers {
            observations.append(.resolver(
                container: "ctr", generation: "g1", sourceSeq: answer.seq,
                answer: HydrangeaNodeTraceResolverTests.answer(answer.qname, answer.addresses),
                atMs: t0 + 2))
        }
        observations.append(.kernel(
            container: "ctr", generation: "g1", records: records, atMs: t0 + 5))
        await trace.process(observations)
        return HydrangeaNodeTraceResolverTests.connects(try await HydrangeaNodeTraceTests.stored(trace))
    }

    @Test func aUdp4ConnectToAnAnsweredAddressIsNamed() async throws {
        let found = try await connects(
            answers: [("quic.example", ["198.51.100.7"], 1)],
            records: [Self.record(seq: 10, path: "udp4 198.51.100.7:443", port: 443)])
        #expect(found.count == 1)
        #expect(found[0].family == .known(.udp4))
        #expect(found[0].address == "198.51.100.7" && found[0].port == 443)
        #expect(found[0].hostname == "quic.example")
        #expect(found[0].hostnameBasis == .known(.exactAnswer))
    }

    @Test func aUdp6ConnectToAnAnsweredAddressIsNamed() async throws {
        let found = try await connects(
            answers: [("quic6.example", ["2001:db8::7"], 1)],
            records: [Self.record(seq: 10, path: "udp6 [2001:db8::7]:443", port: 443)])
        #expect(found.count == 1)
        #expect(found[0].family == .known(.udp6))
        #expect(found[0].address == "2001:db8::7")
        #expect(found[0].hostname == "quic6.example")
        #expect(found[0].hostnameBasis == .known(.exactAnswer))
    }

    /// The same address joined the same way over either protocol: the join reads the address.
    @Test func theTcpTwinOfAUdpConnectIsNamedIdentically() async throws {
        let found = try await connects(
            answers: [("both.example", ["198.51.100.7"], 1)],
            records: [
                Self.record(seq: 10, path: "tcp4 198.51.100.7:443", port: 443),
                Self.record(seq: 11, path: "udp4 198.51.100.7:443", port: 443),
            ])
        #expect(found.count == 2)
        #expect(found[0].family == .known(.tcp4) && found[1].family == .known(.udp4))
        #expect(found[0].hostname == found[1].hostname)
        #expect(found[0].hostnameBasis == found[1].hostnameBasis)
        #expect(found[0].scope == found[1].scope)
    }

    /// A UDP connect cannot be named by an answer emitted after it.
    @Test func aUdpConnectBeforeTheAnswerIsNotNamed() async throws {
        let found = try await connects(
            answers: [("late.example", ["198.51.100.7"], 12)],
            records: [Self.record(seq: 10, path: "udp4 198.51.100.7:443", port: 443)])
        #expect(found.count == 1)
        #expect(found[0].family == .known(.udp4))
        #expect(found[0].hostname == nil)
        #expect(found[0].hostnameBasis == .known(.none))
    }

    /// Port 53 is the resolver itself: the guest's own lookup. Its target is the nameserver's
    /// address, which no answer names (answers carry the addresses of the names looked up, not of
    /// the server asked), so the join leaves it unnamed; the connect is still recorded as UDP and
    /// still scoped by its address (a private nameserver reads `privateNetwork`, which the summary
    /// counts as reaching the network, exactly as when this connect was labelled `tcp4`).
    @Test func aUdpConnectToThePortOfTheResolverItselfIsUnnamedButRecorded() async throws {
        let found = try await connects(
            answers: [("example.org", ["198.51.100.7"], 1)],
            records: [Self.record(seq: 10, path: "udp4 10.0.0.1:53", port: 53)])
        #expect(found.count == 1)
        #expect(found[0].family == .known(.udp4))
        #expect(found[0].address == "10.0.0.1" && found[0].port == 53)
        #expect(found[0].hostname == nil)
        #expect(found[0].hostnameBasis == .known(.none))
        #expect(found[0].scope == .known(.privateNetwork))
    }

    /// If a name was answered for the nameserver's own address, that connect is named like any other.
    @Test func aNameServersOwnAddressIsNamedIfAnAnswerCarriedIt() async throws {
        let found = try await connects(
            answers: [("dns.example", ["198.51.100.53"], 1)],
            records: [Self.record(seq: 10, path: "udp4 198.51.100.53:53", port: 53)])
        #expect(found.count == 1)
        #expect(found[0].hostname == "dns.example")
        #expect(found[0].hostnameBasis == .known(.exactAnswer))
        #expect(found[0].family == .known(.udp4))
    }

    /// Every family but IP ones is left out of the join, as before.
    @Test func unixAndUnreadableTargetsAreStillNotJoined() async throws {
        let found = try await connects(
            answers: [("example.org", ["198.51.100.7"], 1)],
            records: [
                Self.record(seq: 10, path: "unix", port: 0),
                Self.record(seq: 11, path: "af=17", port: 0),
            ])
        #expect(found.count == 2)
        #expect(found[0].family == .known(.unix) && found[0].hostname == nil)
        #expect(found[1].family == .known(.other) && found[1].hostname == nil)
    }
}
