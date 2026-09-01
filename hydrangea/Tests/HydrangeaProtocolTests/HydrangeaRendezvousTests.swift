import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

@Suite struct HydrangeaRendezvousTests {
    private static let now: UInt64 = 1_700_000_000_000

    private static func identity(seed: UInt8 = 0) throws -> DeviceIdentity {
        let staticBytes = Data((0..<32).map { seed &+ UInt8($0) &+ 32 })
        let signingBytes = Data((0..<32).map { seed &+ UInt8($0) })
        return DeviceIdentity(
            staticKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: staticBytes),
            signingKey: try Curve25519.Signing.PrivateKey(rawRepresentation: signingBytes))
    }

    private static func record(
        identity: DeviceIdentity,
        sequence: UInt64 = 7,
        issued: UInt64 = now,
        expires: UInt64 = now + 120_000
    ) -> HydrangeaRendezvousRecord {
        HydrangeaRendezvousRecord(
            hostID: identity.hostID,
            signingPublicKey: identity.signingPublicKey,
            generationID: 42,
            sequence: sequence,
            issuedAtMilliseconds: issued,
            expiresAtMilliseconds: expires,
            endpoints: [
                .init(kind: "tailnet", host: "FD7A:115C:A1E0::2", port: 51_901),
                .init(kind: "lan", host: "EXAMPLE.COM.", port: 51_900),
                .init(kind: "lan", host: "example.com", port: 51_900),
            ])
    }

    @Test func canonicalBytesAndSignatureArePinned() throws {
        let identity = try Self.identity()
        let record = Self.record(identity: identity)
        let signingBytes = try record.canonicalSigningBytes()
        let envelope = try HydrangeaRendezvousEnvelope(signing: record, with: identity)

        #expect(signingBytes.hexString == "6e75636c6569632d72656e64657a766f75732d7265636f72642d763100a866686f737449447840613032383938313030333265623431373237346565626334613338653638393962393335333231643533353534653332656336333232663066613165373234656776657273696f6e016873657175656e63650769656e64706f696e747382a364686f73746b6578616d706c652e636f6d646b696e64636c616e64706f727419cabca364686f737471666437613a313135633a613165303a3a32646b696e64677461696c6e657464706f727419cabd6c67656e65726174696f6e4944182a707369676e696e675075626c69634b6579782b41364548765f504f454c3464634e3059353076416d57666b316a436270513166486479475a424a564d62677469737375656441744d696c6c697365636f6e64731b0000018bcfe56800756578706972657341744d696c6c697365636f6e64731b0000018bcfe73cc0")
        #expect(record.signingPublicKey == "A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg")
        let signature = try #require(HydrangeaRendezvousEncoding.data(
            fromBase64URL: envelope.signature))
        #expect(signature.count == 64)
        #expect(DeviceIdentity.verify(
            signature, of: signingBytes, publicKey: identity.signingPublicKey))
        #expect(try envelope.verifiedRecord(
            pinnedSigningPublicKey: identity.signingPublicKey,
            expectedHostID: identity.hostID,
            nowMilliseconds: Self.now) == record)
    }

    @Test func endpointNormalizationFiltersOrdersDeduplicatesAndCaps() throws {
        var endpoints = (0..<20).map {
            HydrangeaRendezvousEndpoint(
                kind: "LAN", host: "Host-\(String(format: "%02d", $0)).EXAMPLE.", port: 5000)
        }
        endpoints += [
            .init(kind: "lan", host: "HOST-00.example", port: 5000),
            .init(kind: "lan", host: "127.0.0.1", port: 5000),
            .init(kind: "lan", host: "0.0.0.0", port: 5000),
            .init(kind: "lan", host: "169.254.1.2", port: 5000),
            .init(kind: "lan", host: "224.0.0.1", port: 5000),
            .init(kind: "lan", host: "fe80::1%en0", port: 5000),
            .init(kind: "lan", host: "::1", port: 5000),
            .init(kind: "bogus", host: "example.com", port: 5000),
        ]
        let normalized = HydrangeaRendezvousRecord.normalizedEndpoints(endpoints)
        #expect(normalized.count == 16)
        #expect(normalized.first?.host == "host-00.example")
        #expect(normalized.last?.host == "host-15.example")
        #expect(Set(normalized).count == normalized.count)
    }

    @Test func envelopeJSONHasExactlyTheServerContractFields() throws {
        let identity = try Self.identity()
        let envelope = try HydrangeaRendezvousEnvelope(
            signing: Self.record(identity: identity), with: identity)
        let data = try JSONEncoder().encode(envelope)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == [
            "record", "signature", "hostID", "generationID", "sequence",
            "expiresAtMilliseconds",
        ])
        #expect(try JSONDecoder().decode(HydrangeaRendezvousEnvelope.self, from: data) == envelope)
    }

    @Test func verificationRejectsWrongKeyExpiryFutureReplayAndOversize() throws {
        let identity = try Self.identity()
        let wrongIdentity = try Self.identity(seed: 1)
        let valid = try HydrangeaRendezvousEnvelope(
            signing: Self.record(identity: identity), with: identity)

        #expect(throws: HydrangeaRendezvousError.signingKeyMismatch) {
            try valid.verifiedRecord(
                pinnedSigningPublicKey: wrongIdentity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now)
        }
        let expired = try HydrangeaRendezvousEnvelope(
            signing: Self.record(
                identity: identity, issued: Self.now - 120_000, expires: Self.now - 1),
            with: identity)
        #expect(throws: HydrangeaRendezvousError.expired) {
            try expired.verifiedRecord(
                pinnedSigningPublicKey: identity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now)
        }
        let future = try HydrangeaRendezvousEnvelope(
            signing: Self.record(
                identity: identity,
                issued: Self.now + 30_001,
                expires: Self.now + 30_001 + 120_000),
            with: identity)
        #expect(throws: HydrangeaRendezvousError.futureIssued) {
            try future.verifiedRecord(
                pinnedSigningPublicKey: identity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now)
        }
        #expect(throws: HydrangeaRendezvousError.replayedSequence) {
            try valid.verifiedRecord(
                pinnedSigningPublicKey: identity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now,
                lastAcceptedSequence: 7)
        }
        let mismatchedEnvelope = HydrangeaRendezvousEnvelope(
            record: valid.record,
            signature: valid.signature,
            hostID: valid.hostID,
            generationID: valid.generationID,
            sequence: valid.sequence + 1,
            expiresAtMilliseconds: valid.expiresAtMilliseconds)
        #expect(throws: HydrangeaRendezvousError.envelopeMismatch) {
            try mismatchedEnvelope.verifiedRecord(
                pinnedSigningPublicKey: identity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now)
        }
        let oversized = HydrangeaRendezvousEnvelope(
            record: HydrangeaRendezvousEncoding.base64URL(Data(repeating: 0, count: 4_097)),
            signature: HydrangeaRendezvousEncoding.base64URL(Data(repeating: 0, count: 64)),
            hostID: identity.hostID,
            generationID: 1,
            sequence: 1,
            expiresAtMilliseconds: Self.now + 1)
        #expect(throws: HydrangeaRendezvousError.recordTooLarge) {
            try oversized.verifiedRecord(
                pinnedSigningPublicKey: identity.signingPublicKey,
                expectedHostID: identity.hostID,
                nowMilliseconds: Self.now)
        }
    }

    @Test func newSigningFieldsDecodeAsNilFromLegacyCBOR() throws {
        let payload = try CBORDecoder().decode(PairingPayload.self, from: CBOREncoder().encode(
            LegacyPairingPayload(
                protocolVersion: 1, hostName: "Mac", hostStaticKey: Data(repeating: 1, count: 32),
                pairingSecret: Data(repeating: 2, count: 32))))
        #expect(payload.hostSigningPublicKey == nil)

        let hello = try CBORDecoder().decode(Hello.self, from: CBOREncoder().encode(
            LegacyHello(
                protocolVersion: 1, deviceID: "device", deviceLabel: "Mac",
                scopeClaim: .control)))
        #expect(hello.signingPublicKey == nil)

        let host = try CBORDecoder().decode(HostInfo.self, from: CBOREncoder().encode(
            LegacyHostInfo(hostID: "host", hostName: "Mac")))
        #expect(host.signingPublicKey == nil)

        let member = try CBORDecoder().decode(MeshMember.self, from: CBOREncoder().encode(
            LegacyMeshMember(
                deviceID: "device", label: "Mac", staticPublicKey: Data(repeating: 3, count: 32))))
        #expect(member.signingPublicKey == nil)
    }
}

private struct LegacyPairingPayload: Codable {
    let protocolVersion: Int
    let hostName: String
    let hostStaticKey: Data
    let pairingSecret: Data
}

private struct LegacyHello: Codable {
    let protocolVersion: Int
    let deviceID: String
    let deviceLabel: String
    let scopeClaim: DeviceScope
}

private struct LegacyHostInfo: Codable {
    let hostID: String
    let hostName: String
}

private struct LegacyMeshMember: Codable {
    let deviceID: String
    let label: String
    let staticPublicKey: Data
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
