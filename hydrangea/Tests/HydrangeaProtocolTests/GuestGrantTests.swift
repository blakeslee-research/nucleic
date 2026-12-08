import Foundation
import Testing

@testable import HydrangeaProtocol

/// `DeviceTrust`, `DeviceGrant`, `GuestGrantTerms` and `GuestGrant` (tenancy plan §3.3, §3.4):
/// scope floors, normalization, signing, caps and fail-closed verification. The byte pins live in
/// `GuestGrantFixtureTests`.
@Suite struct GuestGrantTests {
    private static let grantedAt: UInt64 = 1_793_664_000_000

    private static func issue(
        _ grants: [DeviceGrant], projects: [String] = ["all"], kinds: [String] = [],
        revision: UInt64 = 1, to deviceID: String = "guest-1", by identity: DeviceIdentity
    ) throws -> GuestGrant {
        try GuestGrant.issue(
            to: deviceID,
            terms: GuestGrantTerms(grants: grants, projects: projects, kinds: kinds),
            revision: revision, grantedAtMilliseconds: grantedAt, by: identity)
    }

    // MARK: Scope floors

    // MARK: Open string sets

    // MARK: Normalization and signing

    @Test func signedGrantVerifiesAcrossEncodings() throws {
        let identity = DeviceIdentity()
        let grant = try Self.issue(
            [.meshView, .credentialsReceive], projects: ["example.org/acme/widgets"],
            kinds: ["mcp-secret-bundle"], by: identity)
        #expect(grant.grantedBy == identity.hostID)
        #expect(grant.signature.count == GuestGrant.signatureByteCount)
        #expect(grant.verify(signingPublicKey: identity.signingPublicKey))
        #expect(!grant.verify(signingPublicKey: DeviceIdentity().signingPublicKey))

        for dialect in HydrangeaWireDialect.allCases {
            for options: CBOREncoder.Options in [[], .dataAsByteString] {
                let bytes = try CBOREncoder(wireDialect: dialect, options: options).encode(grant)
                let decoded = try CBORDecoder().decode(GuestGrant.self, from: bytes)
                #expect(decoded == grant)
                #expect(decoded.verify(signingPublicKey: identity.signingPublicKey))
            }
        }
        let json = try ProtocolJSON.decode(GuestGrant.self, from: ProtocolJSON.encode(grant))
        #expect(json.verify(signingPublicKey: identity.signingPublicKey))

        // `terms` and the terms initializer agree with the signed lists.
        #expect(grant.terms == GuestGrantTerms(
            grants: [.credentialsReceive, .meshView], projects: ["example.org/acme/widgets"],
            kinds: ["mcp-secret-bundle"]))
        let rebuilt = GuestGrant(
            deviceID: grant.deviceID, terms: grant.terms, revision: grant.revision,
            grantedBy: grant.grantedBy, grantedAtMilliseconds: grant.grantedAtMilliseconds,
            signature: grant.signature)
        #expect(rebuilt == grant)
        #expect(rebuilt.verify(signingPublicKey: identity.signingPublicKey))
    }

    @Test func verifyFailsClosedOnMalformedInput() throws {
        let identity = DeviceIdentity()
        let grant = try Self.issue([.meshView], by: identity)
        let key = identity.signingPublicKey

        // Wrong key or signature lengths.
        #expect(!grant.verify(signingPublicKey: Data()))
        #expect(!grant.verify(signingPublicKey: Data(key.prefix(31))))
        #expect(!grant.verify(signingPublicKey: key + Data([0])))
        func withSignature(_ signature: Data) -> GuestGrant {
            GuestGrant(
                deviceID: grant.deviceID, grants: grant.grants, projects: grant.projects,
                kinds: grant.kinds, revision: grant.revision, grantedBy: grant.grantedBy,
                grantedAtMilliseconds: grant.grantedAtMilliseconds, signature: signature)
        }
        #expect(!withSignature(Data()).verify(signingPublicKey: key))
        #expect(!withSignature(Data(grant.signature.prefix(63))).verify(signingPublicKey: key))
        #expect(!withSignature(grant.signature + Data([0])).verify(signingPublicKey: key))
        var flipped = grant.signature
        flipped[flipped.startIndex] ^= 0x01
        #expect(!withSignature(flipped).verify(signingPublicKey: key))

        // A grant over a cap, built in memory, neither signs nor verifies.
        let tooMany = GuestGrant(
            deviceID: "guest-1",
            grants: (0...GuestGrant.maximumGrantCount).map { DeviceGrant(rawValue: "g.\($0)") },
            projects: ["all"], revision: 1, grantedBy: identity.hostID,
            grantedAtMilliseconds: Self.grantedAt, signature: grant.signature)
        #expect(throws: GuestGrantError.self) { try tooMany.canonicalBytes() }
        #expect(throws: GuestGrantError.self) { try tooMany.signed(by: identity) }
        #expect(!tooMany.verify(signingPublicKey: key))

        let emptyDevice = GuestGrant(
            deviceID: "", grants: [.meshView], projects: ["all"], revision: 1,
            grantedBy: identity.hostID, grantedAtMilliseconds: Self.grantedAt,
            signature: grant.signature)
        #expect(throws: GuestGrantError.emptyValue(field: "deviceID")) {
            try emptyDevice.canonicalBytes()
        }
        #expect(!emptyDevice.verify(signingPublicKey: key))

        // Every list within its count cap, but the whole encoding over 16 KiB.
        let long = String(repeating: "p", count: GuestGrant.maximumEntryBytes - 4)
        let huge = GuestGrant(
            deviceID: "guest-1", grants: [.meshView],
            projects: (0..<GuestGrant.maximumProjectCount).map { "\(long)\($0)" },
            revision: 1, grantedBy: identity.hostID, grantedAtMilliseconds: Self.grantedAt)
        #expect(throws: GuestGrantError.self) { try huge.canonicalBytes() }
        #expect(throws: GuestGrantError.self) { try huge.signed(by: identity) }
    }

    @Test func decodeEnforcesCaps() throws {
        func decode(_ raw: RawGrant) throws -> GuestGrant {
            try CBORDecoder().decode(GuestGrant.self, from: CBOREncoder().encode(raw))
        }
        // The baseline decodes.
        #expect(try decode(RawGrant()).grants == [.meshView])

        var raw = RawGrant()
        raw.grants = (0...GuestGrant.maximumGrantCount).map { "g.\($0)" }
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.projects = (0...GuestGrant.maximumProjectCount).map { "p\($0)" }
        #expect(throws: (any Error).self) { try decode(raw) }

        // Counted before de-duplication: padding is refused, not silently shrunk.
        raw = RawGrant()
        raw.kinds = Array(repeating: "k", count: GuestGrant.maximumKindCount + 1)
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.projects = [String(repeating: "x", count: GuestGrant.maximumEntryBytes + 1)]
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.kinds = [""]
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.deviceID = String(repeating: "d", count: GuestGrant.maximumIdentifierBytes + 1)
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.grantedBy = ""
        #expect(throws: (any Error).self) { try decode(raw) }

        raw = RawGrant()
        raw.signature = Data(repeating: 7, count: GuestGrant.signatureByteCount + 1)
        #expect(throws: (any Error).self) { try decode(raw) }

        // Every key is required.
        #expect(throws: (any Error).self) {
            try CBORDecoder().decode(GuestGrant.self, from: CBOREncoder().encode(RawGrantWithoutKinds()))
        }

        // At the caps exactly, it decodes.
        raw = RawGrant()
        raw.grants = (0..<GuestGrant.maximumGrantCount).map { "g.\($0)" }
        raw.kinds = (0..<GuestGrant.maximumKindCount).map { "k\($0)" }
        raw.projects = [String(repeating: "x", count: GuestGrant.maximumEntryBytes)]
        #expect(try decode(raw).grants.count == GuestGrant.maximumGrantCount)
    }

    // MARK: Revisions and coverage

    @Test func supersedesRequiresSameGuestAndStrictlyHigherRevision() throws {
        let identity = DeviceIdentity()
        let first = try Self.issue([.meshView], revision: 1, by: identity)
        let second = try Self.issue([.meshView, .meshDispatch], revision: 2, by: identity)
        let otherGuest = try Self.issue([.meshView], revision: 9, to: "guest-2", by: identity)
        #expect(second.supersedes(first))
        #expect(!first.supersedes(second))
        #expect(!first.supersedes(first))
        #expect(!otherGuest.supersedes(first))
    }

    @Test func projectCoverage() throws {
        let all = GuestGrant(
            deviceID: "guest-1", grants: [.meshView], projects: [GuestGrant.allProjects],
            revision: 1, grantedBy: "mac-a", grantedAtMilliseconds: Self.grantedAt)
        #expect(all.coversAllProjects)
        #expect(all.covers(project: "anything"))
        let some = GuestGrant(
            deviceID: "guest-1", grants: [.meshView], projects: ["repo-a"],
            revision: 1, grantedBy: "mac-a", grantedAtMilliseconds: Self.grantedAt)
        #expect(!some.coversAllProjects)
        #expect(some.covers(project: "repo-a"))
        #expect(!some.covers(project: "repo-b"))
        #expect(!some.holds(.meshDispatch))
        #expect(some.holds(.meshView))
    }

    // MARK: Roster tolerance

}

/// `GuestGrant`'s wire shape with no caps applied, for feeding the decoder.
private struct RawGrant: Encodable {
    var deviceID = "guest-1"
    var grants: [String] = ["mesh.view"]
    var projects: [String] = ["all"]
    var kinds: [String] = []
    var revision: UInt64 = 1
    var grantedBy = "mac-a"
    var grantedAtMilliseconds: UInt64 = 1_793_664_000_000
    var signature = Data(repeating: 7, count: 64)
}

private struct RawGrantWithoutKinds: Encodable {
    var deviceID = "guest-1"
    var grants: [String] = ["mesh.view"]
    var projects: [String] = ["all"]
    var revision: UInt64 = 1
    var grantedBy = "mac-a"
    var grantedAtMilliseconds: UInt64 = 1_793_664_000_000
    var signature = Data(repeating: 7, count: 64)
}
