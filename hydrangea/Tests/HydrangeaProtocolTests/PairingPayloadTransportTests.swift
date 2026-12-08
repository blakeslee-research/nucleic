import Foundation
import Testing

@testable import HydrangeaProtocol

/// Wire compatibility for the transport fields added to the pairing QR (SYNC §4.2): new
/// fields must round-trip, old payloads must decode as LAN, and old decoders must ignore
/// the new keys — both directions of the version skew.
@Suite struct PairingPayloadTransportTests {
    private let key = Data(repeating: 7, count: 32)
    private let secret = Data(repeating: 9, count: 32)

    @Test func lanCandidatesRoundTripAndPopulateLegacyFields() throws {
        let candidates = [
            WireLANEndpoint(host: "192.168.1.7", port: 43_763),
            WireLANEndpoint(host: "fd00::7", port: 43_763),
        ]
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            lanCandidates: candidates)
        let decoded = try PairingPayload(qrString: payload.qrString())

        #expect(decoded == payload)
        #expect(decoded.lanCandidates == candidates)
        #expect(decoded.lanHost == candidates[0].host)
        #expect(decoded.lanPort == candidates[0].port)

        let addresses = PeerAddresses(lanCandidates: candidates)
        #expect(addresses.lanCandidates == candidates)
        #expect(addresses.lanHint == "192.168.1.7:43763")
        #expect(PeerAddresses(
            lanCandidates: [WireLANEndpoint(host: "fd00::7", port: 43_763)]
        ).lanHint == "[fd00::7]:43763")
    }

    /// The exact wire shape hosts encoded before transports existed.
    private struct LegacyPayload: Codable {
        var protocolVersion = SyncProtocol.legacyVersion
        let hostName: String
        let hostStaticKey: Data
        let pairingSecret: Data
        var lanHost: String?
        var lanPort: UInt16?
    }

    @Test func payloadFromPreTransportHostDecodesAsLAN() throws {
        let legacy = LegacyPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            lanHost: "192.168.1.5", lanPort: 4_242)
        let decoded = try CBORDecoder().decode(PairingPayload.self, from: CBOREncoder().encode(legacy))
        #expect(decoded.transport == nil)
        #expect(decoded.transportHint == .lan)
        #expect(decoded.lanHost == "192.168.1.5")
        #expect(decoded.lanCandidates == nil)
        #expect(decoded.tailnetHost == nil)
    }

    // MARK: Relay bootstrap fields (mesh P2)

}
