import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// OPT-0.3.3: the gate labels a datagram socket's `connect` `udp4` / `udp6` (it used to say `tcp4` /
/// `tcp6`). The trace is the evidence of what a step did on the network, so what these pin is
/// that a UDP connect is (1) parsed as UDP, with the same address and port a TCP one gets, (2)
/// scoped exactly like the TCP connect to the same address, and (3) still counted as reaching the
/// network by the step summary. And that a reader built before the two cases existed keeps the
/// event and re-encodes it byte for byte.
@Suite struct HydrangeaTraceUDPConnectTests {
    // MARK: Parsing

    @Test func parseConnectMapsUdp4() {
        let parsed = HydrangeaTraceScopes.parseConnect("udp4 1.2.3.4:53")
        #expect(parsed.family == .udp4)
        #expect(parsed.address == "1.2.3.4")
        #expect(parsed.port == 53)
    }

    @Test func parseConnectMapsUdp6() {
        let parsed = HydrangeaTraceScopes.parseConnect("udp6 [2606:4700::1111]:53")
        #expect(parsed.family == .udp6)
        #expect(parsed.address == "2606:4700::1111")
        #expect(parsed.port == 53)
        let loopback = HydrangeaTraceScopes.parseConnect("udp6 [::1]:5353")
        #expect(loopback.family == .udp6)
        #expect(loopback.address == "::1")
        #expect(loopback.port == 5353)
    }

    @Test func tcpSpellingsAreUnchanged() {
        let four = HydrangeaTraceScopes.parseConnect("tcp4 1.2.3.4:443")
        #expect(four.family == .tcp4 && four.address == "1.2.3.4" && four.port == 443)
        let six = HydrangeaTraceScopes.parseConnect("tcp6 [::1]:443")
        #expect(six.family == .tcp6 && six.address == "::1" && six.port == 443)
        #expect(HydrangeaTraceScopes.parseConnect("unix /run/x.sock").family == .unix)
        #expect(HydrangeaTraceScopes.parseConnect("af=17").family == .other)
    }

    @Test func aMalformedUdpTargetKeepsItsFamilyAndLosesOnlyThePort() {
        let noPort = HydrangeaTraceScopes.parseConnect("udp4 1.2.3.4")
        #expect(noPort.family == .udp4)
        #expect(noPort.address == "1.2.3.4")
        #expect(noPort.port == nil)
        let bare = HydrangeaTraceScopes.parseConnect("udp6")
        #expect(bare.family == .udp6)
        #expect(bare.address == nil)
    }

    /// A UDP connect is scoped like a TCP one to the same address: the scope reads the address,
    /// never the family.
    @Test(arguments: [
        ("1.2.3.4", HydrangeaTraceNetworkConnect.Scope.internet),
        ("10.0.0.9", .privateNetwork),
        ("127.0.0.1", .loopback),
    ])
    func udpAndTcpShareAScope(address: String, scope: HydrangeaTraceNetworkConnect.Scope) {
        let udp = HydrangeaTraceScopes.parseConnect("udp4 \(address):53")
        let tcp = HydrangeaTraceScopes.parseConnect("tcp4 \(address):53")
        #expect(
            HydrangeaTraceScopes.networkScope(
                family: udp.family, address: udp.address, port: udp.port, layout: nil) == scope)
        #expect(
            HydrangeaTraceScopes.networkScope(
                family: tcp.family, address: tcp.address, port: tcp.port, layout: nil) == scope)
    }

    // MARK: The summary still counts a UDP connect as reaching the network

    private static func connectEvent(_ target: String) -> HydrangeaTraceBody {
        let parsed = HydrangeaTraceScopes.parseConnect(target)
        return .networkConnect(HydrangeaTraceNetworkConnect(
            family: .known(parsed.family), address: parsed.address, port: parsed.port,
            scope: .known(HydrangeaTraceScopes.networkScope(
                family: parsed.family, address: parsed.address, port: parsed.port, layout: nil))))
    }

    /// Turn 0, step 0 holds one connect to `target`; the step is closed and covered, so the only
    /// thing that can make `networkReach` read `observed` is that connect.
    private func networkReach(of target: String) -> HydrangeaTraceEvidence {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.attach(.containerWithShell, at: 1)
        t.agent(
            .stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "Bash")), at: 10)
        t.observe(Self.connectEvent(target), at: 11)
        t.agent(
            .stepCompleted(StepCompleted(
                stepIndex: 0, toolCallID: "c0", toolName: "Bash",
                durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
            at: 20)
        t.agent(
            .stepStarted(StepStarted(stepIndex: 1, toolCallID: "c1", toolName: "Bash")), at: 30)
        return HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 0, completeness: .sealedThrough(t.events.last!.cursor)
        ).networkReach
    }

    @Test(arguments: ["udp4 93.184.216.34:53", "udp6 [2606:4700::1111]:53", "udp4 10.0.0.9:443"])
    func aUdpConnectIsStillNetworkReach(target: String) {
        guard case .observed(let ids) = networkReach(of: target) else {
            Issue.record("a UDP connect (\(target)) did not count as reaching the network")
            return
        }
        #expect(ids.count == 1)
    }

    @Test func aTcpConnectCountsTheSameAndALoopbackUdpOneDoesNot() {
        guard case .observed = networkReach(of: "tcp4 93.184.216.34:53") else {
            Issue.record("the TCP control did not count")
            return
        }
        #expect(networkReach(of: "udp4 127.0.0.1:53") == .notObserved)
        #expect(networkReach(of: "tcp4 127.0.0.1:53") == .notObserved)
    }

    /// An unreadable UDP target (a spelling this build cannot parse) is `unknown` scope, which the
    /// summary reads as reaching the network: the unsafe direction stays closed.
    @Test func anUnparsableUdpTargetStillCounts() {
        guard case .observed = networkReach(of: "udp4 not-an-address:53") else {
            Issue.record("an unparsable UDP target did not count as reaching the network")
            return
        }
    }

    // MARK: An older reader

    /// What `HydrangeaTraceNetworkConnect.Family` was before `udp4` / `udp6`. The body is held
    /// exactly as the trace declares it (`HydrangeaTraceOpen<Family>`, a single-value string), so
    /// this is the old reader's decode of the same bytes.
    private enum OldFamily: String, Sendable, Hashable, CaseIterable {
        case tcp4, tcp6, unix, other
    }

    private struct OldNetworkConnect: Codable, Equatable {
        let family: HydrangeaTraceOpen<OldFamily>
        let address: String?
        let port: Int?
        let hostname: String?
        let hostnameBasis: HydrangeaTraceOpen<HydrangeaTraceNetworkConnect.HostnameBasis>
        let candidates: [String]?
        let scope: HydrangeaTraceOpen<HydrangeaTraceNetworkConnect.Scope>
    }

    @Test func anOldReaderKeepsAUdpFamilyAsAnOpenUnknownValueByteForByte() throws {
        for (family, address) in [("udp4", "93.184.216.34"), ("udp6", "2606:4700::1111")] {
            let body = HydrangeaTraceNetworkConnect(
                family: .known(family == "udp4" ? .udp4 : .udp6), address: address, port: 53,
                scope: .known(.internet))
            let written = try ProtocolJSON.encode(body)
            #expect(String(decoding: written, as: UTF8.self).contains("\"family\":\"\(family)\""))

            let old = try ProtocolJSON.decode(OldNetworkConnect.self, from: written)
            #expect(old.family == .unknown(family))
            #expect(old.family.known == nil)
            #expect(old.address == address)
            #expect(old.port == 53)
            #expect(old.scope == .known(.internet))
            #expect(try ProtocolJSON.encode(old) == written, "an old node re-encodes \(family) byte for byte")
        }
    }

    @Test func aNewReaderReadsWhatAnOldWriterWroteAsTcp() throws {
        let written = try ProtocolJSON.encode(OldNetworkConnect(
            family: .known(.tcp4), address: "1.2.3.4", port: 53, hostname: nil,
            hostnameBasis: .known(.none), candidates: nil, scope: .known(.internet)))
        let body = try ProtocolJSON.decode(HydrangeaTraceNetworkConnect.self, from: written)
        #expect(body.family == .known(.tcp4))
        #expect(try ProtocolJSON.encode(body) == written)
    }

    @Test func theTwoNewSpellingsRoundTripAsKnownCases() throws {
        for family in [HydrangeaTraceNetworkConnect.Family.udp4, .udp6] {
            let body = HydrangeaTraceNetworkConnect(
                family: .known(family), address: "1.2.3.4", port: 53, scope: .known(.internet))
            let written = try ProtocolJSON.encode(body)
            let back = try ProtocolJSON.decode(HydrangeaTraceNetworkConnect.self, from: written)
            #expect(back == body)
            #expect(back.family.known == family)
        }
        #expect(HydrangeaTraceNetworkConnect.Family(rawValue: "udp4") == .udp4)
        #expect(HydrangeaTraceNetworkConnect.Family(rawValue: "udp6") == .udp6)
    }
}
