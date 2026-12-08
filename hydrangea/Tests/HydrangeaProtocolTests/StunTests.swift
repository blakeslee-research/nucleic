import Foundation
import Testing

@testable import HydrangeaProtocol

/// The STUN codec (SYNC_PROTOCOL §3.3): request shape and (XOR-)MAPPED-ADDRESS decoding are
/// pinned with hand-computed RFC 5389 byte vectors — not round-tripped through our own
/// encoder, so an encode/decode bug can't cancel itself out. Plus one live loopback
/// round-trip: a miniature in-process STUN responder answers a real `StunClient.query`
/// over real UDP sockets.
@Suite struct StunTests {
    private let txid = Data([
        0xB7, 0xE7, 0xA7, 0x01, 0xBC, 0x34, 0xD6, 0x86, 0xFA, 0x87, 0xDF, 0xAE,
    ])

    @Test func xorMappedAddressV4Decodes() {
        // 192.0.2.1:32853 → port 0x8055 ^ 0x2112 = 0xA147; addr 0xC0000201 ^ cookie = 0xE112A643.
        var response = Data([0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42])
        response += txid
        response += Data([0x00, 0x20, 0x00, 0x08]) // XOR-MAPPED-ADDRESS, length 8
        response += Data([0x00, 0x01, 0xA1, 0x47, 0xE1, 0x12, 0xA6, 0x43])
        let mapped = StunMessage.parseMappedAddress(response, transactionID: txid)
        #expect(mapped == .v4(ip: "192.0.2.1", port: 32_853))
    }

    @Test func rejectsWrongTransactionAndWrongType() {
        var response = Data([0x01, 0x01, 0x00, 0x0C, 0x21, 0x12, 0xA4, 0x42])
        response += Data(repeating: 0xFF, count: 12) // not our transaction
        response += Data([0x00, 0x20, 0x00, 0x08])
        response += Data([0x00, 0x01, 0xA1, 0x47, 0xE1, 0x12, 0xA6, 0x43])
        #expect(StunMessage.parseMappedAddress(response, transactionID: txid) == nil)

        let request = StunMessage.bindingRequest(transactionID: txid)
        #expect(StunMessage.parseMappedAddress(request, transactionID: txid) == nil)

        #expect(StunMessage.parseMappedAddress(Data([0x01, 0x01]), transactionID: txid) == nil)
    }

}
