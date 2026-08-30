import Foundation
import Testing

@testable import HydrangeaProtocol

/// Wire compatibility for the transport fields added to the pairing QR (SYNC §4.2): new
/// fields must round-trip, old payloads must decode as LAN, and old decoders must ignore
/// the new keys — both directions of the version skew.
@Suite struct PairingPayloadTransportTests {
    private let key = Data(repeating: 7, count: 32)
    private let secret = Data(repeating: 9, count: 32)

    @Test func tailnetHintsRoundTripThroughQR() throws {
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            transport: SyncTransportHint.tailnet.rawValue,
            tailnetHost: "100.64.0.7", tailnetPort: 43_753)
        let decoded = try PairingPayload(qrString: payload.qrString())
        #expect(decoded == payload)
        #expect(decoded.transportHint == .tailnet)
        #expect(decoded.tailnetHost == "100.64.0.7")
        #expect(decoded.tailnetPort == 43_753)
    }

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

    @Test func pairingPayloadDefaultsToPreCutoverVersionButAcceptsV2() throws {
        let defaultPayload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret)
        #expect(defaultPayload.protocolVersion == SyncProtocol.defaultOutboundVersion)
        #expect(defaultPayload.protocolVersion == SyncProtocol.legacyVersion)

        let v2Payload = PairingPayload(
            protocolVersion: SyncProtocol.version,
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret)
        #expect(SyncProtocol.supports(v2Payload.protocolVersion))
        #expect(try PairingPayload(qrString: v2Payload.qrString()) == v2Payload)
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

    @Test func legacyPeerAddressesDecodeWithoutCandidates() throws {
        struct LegacyAddresses: Codable {
            let lanHint: String?
            let tailnet: String?
        }
        let legacy = LegacyAddresses(lanHint: "192.168.1.5:4242", tailnet: nil)
        let decoded = try CBORDecoder().decode(
            PeerAddresses.self, from: CBOREncoder().encode(legacy))
        #expect(decoded.lanHint == legacy.lanHint)
        #expect(decoded.lanCandidates == nil)
    }

    @Test func preTransportDecoderIgnoresNewFields() throws {
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            lanCandidates: [WireLANEndpoint(host: "192.168.1.7", port: 43_763)],
            transport: SyncTransportHint.tailnet.rawValue,
            tailnetHost: "100.64.0.7", tailnetPort: 43_753)
        let decoded = try CBORDecoder().decode(LegacyPayload.self, from: CBOREncoder().encode(payload))
        #expect(decoded.hostName == "Mac")
        #expect(decoded.pairingSecret == secret)
    }

    @Test func legacyPeerAddressesDecoderIgnoresCandidates() throws {
        struct LegacyAddresses: Codable {
            let lanHint: String?
            let tailnet: String?
        }
        let current = PeerAddresses(
            lanCandidates: [WireLANEndpoint(host: "192.168.1.7", port: 43_763)],
            tailnet: "100.64.0.7")
        let decoded = try CBORDecoder().decode(
            LegacyAddresses.self, from: CBOREncoder().encode(current))
        #expect(decoded.lanHint == "192.168.1.7:43763")
        #expect(decoded.tailnet == "100.64.0.7")
    }

    /// A transport this build doesn't know yields nil (callers say "update the app"), not a
    /// silent LAN fallback that would dial the wrong way.
    @Test func unknownFutureTransportIsNilNotLAN() {
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret, transport: "quic")
        #expect(payload.transportHint == nil)
    }

    /// `.direct` is a runtime upgrade state of a relay session (Hydrangea direct), never a
    /// stored method or QR hint — but it must still be a well-formed wire value with a label,
    /// so a peer that *reports* it in presence renders "Connected · Direct" everywhere.
    @Test func directHintIsAdditiveAndLabeled() {
        #expect(SyncTransportHint(rawValue: "direct") == .direct)
        #expect(SyncTransportHint.direct.label == "Direct")
        // Older builds treat it like any unknown future transport: nil, not a LAN fallback.
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            transport: SyncTransportHint.direct.rawValue)
        #expect(payload.transportHint == .direct)
    }

    // MARK: Relay bootstrap fields (mesh P2)

    @Test func relayFieldsRoundTripThroughQR() throws {
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            transport: SyncTransportHint.relay.rawValue,
            relayRoomID: "abc123", relayMembershipToken: "m.token", relayURL: "https://relay.example")
        let decoded = try PairingPayload(qrString: payload.qrString())
        #expect(decoded == payload)
        #expect(decoded.relayRoomID == "abc123")
        #expect(decoded.relayMembershipToken == "m.token")
        #expect(decoded.relayURL == "https://relay.example")
    }

    @Test func preRelayDecoderIgnoresRelayFields() throws {
        // A payload carrying relay fields must still decode on a build that predates them.
        let payload = PairingPayload(
            hostName: "Mac", hostStaticKey: key, pairingSecret: secret,
            relayRoomID: "abc123", relayMembershipToken: "m.token", relayURL: "https://relay.example")
        let decoded = try CBORDecoder().decode(LegacyPayload.self, from: CBOREncoder().encode(payload))
        #expect(decoded.hostName == "Mac")
        #expect(decoded.pairingSecret == secret)
    }

    @Test func payloadWithoutRelayFieldsDecodesThemAsNil() throws {
        let legacy = LegacyPayload(hostName: "Mac", hostStaticKey: key, pairingSecret: secret)
        let decoded = try CBORDecoder().decode(PairingPayload.self, from: CBOREncoder().encode(legacy))
        #expect(decoded.relayRoomID == nil)
        #expect(decoded.relayMembershipToken == nil)
        #expect(decoded.relayURL == nil)
    }
}
