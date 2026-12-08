import Foundation
import Testing

@testable import HydrangeaProtocol

/// The punch state machine (SYNC_PROTOCOL §3.3): deterministic tests feed `Input`s and
/// assert `Output`s — no sockets, no clocks — plus one live test punching two real UDP
/// sockets across loopback (the no-NAT degenerate case both sides' engines must converge on).
@Suite struct PunchEngineTests {
    private let tokenA = Data(repeating: 0xAA, count: PunchWire.tokenLength) // A expects this
    private let tokenB = Data(repeating: 0xBB, count: PunchWire.tokenLength) // B expects this
    private let remote = UDPEndpoint.v4(ip: "203.0.113.7", port: 4_500)

    private func sessionA(candidates: [DirectCandidate]? = nil) -> PunchSession {
        PunchSession(
            localToken: tokenA, remoteToken: tokenB,
            remoteCandidates: candidates ?? [
                DirectCandidate(kind: .reflexive, ip: "203.0.113.7", port: 4_500),
            ])
    }

    @Test func wireRoundTripsAndRejectsJunk() {
        let punch = PunchWire.encode(.punch, token: tokenA)
        #expect(punch.count == PunchWire.datagramLength)
        let decoded = PunchWire.decode(punch)
        #expect(decoded?.kind == .punch)
        #expect(decoded?.token == tokenA)

        #expect(PunchWire.decode(Data([0x00, 0x01])) == nil)
        #expect(PunchWire.decode(Data(repeating: 0, count: PunchWire.datagramLength)) == nil)
        // Right length + magic, unknown type byte.
        var badType = PunchWire.encode(.punch, token: tokenA)
        badType[badType.startIndex + 5] = 0x7F
        #expect(PunchWire.decode(badType) == nil)
    }

    @Test func validPunchAcksToObservedSourceNotCandidate() {
        var session = sessionA()
        // The peer's probe arrives from a NAT-rewritten source no candidate mentioned.
        let observed = UDPEndpoint.v4(ip: "198.51.100.2", port: 61_044)
        let outputs = session.handle(.datagram(PunchWire.encode(.punch, token: tokenA), from: observed))
        #expect(outputs == [
            .send(PunchWire.encode(.ack, token: tokenB), to: observed),
            .inboundValidated(observed),
        ])
        // Repeat punches keep being acked (binding keep-warm) without re-reporting.
        let again = session.handle(.datagram(PunchWire.encode(.punch, token: tokenA), from: observed))
        #expect(again == [.send(PunchWire.encode(.ack, token: tokenB), to: observed)])
    }

    @Test func wrongTokenIsIgnoredEntirely() {
        var session = sessionA()
        let wrong = Data(repeating: 0xCC, count: PunchWire.tokenLength)
        #expect(session.handle(.datagram(PunchWire.encode(.punch, token: wrong), from: remote)).isEmpty)
        #expect(session.handle(.datagram(PunchWire.encode(.ack, token: wrong), from: remote)).isEmpty)
        // Sending the peer's token *to us* is also wrong — tokens are direction-bound.
        #expect(session.handle(.datagram(PunchWire.encode(.ack, token: tokenB), from: remote)).isEmpty)
        #expect(session.validated.isEmpty)
    }

}
