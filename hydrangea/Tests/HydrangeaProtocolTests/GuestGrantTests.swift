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

    @Test func scopeFloorIsHighestGrantFloor() throws {
        #expect(DeviceGrant.meshView.scopeFloor == .view)
        #expect(DeviceGrant.meshDispatch.scopeFloor == .control)
        #expect(DeviceGrant.meshRunner.scopeFloor == .control)
        #expect(DeviceGrant.credentialsReceive.scopeFloor == .approve)
        #expect(DeviceGrant(rawValue: "mesh.future").scopeFloor == .view)

        let unknown = DeviceGrant(rawValue: "mesh.future")
        let cases: [([DeviceGrant], DeviceScope)] = [
            ([], .view),
            ([.meshView], .view),
            ([unknown], .view),
            ([.meshView, .credentialsReceive], .approve),
            ([unknown, .credentialsReceive], .approve),
            ([.credentialsReceive, .meshDispatch], .control),
            ([.meshRunner], .control),
            ([.meshView, .meshDispatch, .meshRunner, .credentialsReceive], .control),
        ]
        for (grants, floor) in cases {
            let grant = GuestGrant(
                deviceID: "guest-1", grants: grants, projects: ["all"], revision: 1,
                grantedBy: "mac-a", grantedAtMilliseconds: Self.grantedAt)
            #expect(grant.scopeFloor == floor, "\(grants.map(\.rawValue))")
            #expect(GuestGrantTerms(grants: grants).scopeFloor == floor)
        }
    }

    // MARK: Open string sets

    @Test func unknownDeviceGrantRoundTrips() throws {
        let future = DeviceGrant(rawValue: "mesh.future")
        #expect(try CBORDecoder().decode(
            DeviceGrant.self, from: CBOREncoder().encode(future)) == future)
        #expect(try ProtocolJSON.decode(DeviceGrant.self, from: ProtocolJSON.encode(future)) == future)

        // Inside a signed grant it survives the wire and still verifies.
        let identity = DeviceIdentity()
        let grant = try Self.issue([.meshView, future], by: identity)
        #expect(grant.holds(future))
        #expect(grant.scopeFloor == .view)
        let decoded = try CBORDecoder().decode(GuestGrant.self, from: CBOREncoder().encode(grant))
        #expect(decoded == grant)
        #expect(decoded.grants.contains(future))
        #expect(decoded.verify(signingPublicKey: identity.signingPublicKey))

        // And as a request in `Hello`.
        let hello = Hello(
            deviceID: "guest-1", deviceLabel: "Agent box", scopeClaim: .view,
            deviceKind: PeerKind.headless.rawValue, requestedGrants: [future, .meshView])
        let decodedHello = try CBORDecoder().decode(Hello.self, from: CBOREncoder().encode(hello))
        #expect(decodedHello.requestedGrants == [future, .meshView])
    }

    @Test func unknownDeviceTrustRoundTripsAndCountsAsGuest() throws {
        let future = DeviceTrust(rawValue: "observer")
        #expect(try CBORDecoder().decode(
            DeviceTrust.self, from: CBOREncoder().encode(future)) == future)
        #expect(future.isGuest)
        #expect(DeviceTrust.guest.isGuest)
        #expect(!DeviceTrust.member.isGuest)
        #expect(DeviceTrust.member.rawValue == "member")
        #expect(DeviceTrust.guest.rawValue == "guest")
        #expect(DeviceTrust.resolved(nil) == .member)
        #expect(DeviceTrust.resolved(.guest) == .guest)
    }

    // MARK: Normalization and signing

    @Test func canonicalBytesNormalizeOrderAndDuplicates() throws {
        let a = GuestGrant(
            deviceID: "guest-1", grants: [.meshDispatch, .meshView, .meshDispatch],
            projects: ["b", "a", "b"], kinds: ["z", "y"], revision: 2, grantedBy: "mac-a",
            grantedAtMilliseconds: Self.grantedAt)
        let b = GuestGrant(
            deviceID: "guest-1", grants: [.meshView, .meshDispatch],
            projects: ["a", "b"], kinds: ["y", "z", "z"], revision: 2, grantedBy: "mac-a",
            grantedAtMilliseconds: Self.grantedAt)
        #expect(a == b)
        #expect(try a.canonicalBytes() == b.canonicalBytes())
        #expect(a.grants == [.meshDispatch, .meshView])
        #expect(a.projects == ["a", "b"])
        #expect(a.kinds == ["y", "z"])
        // Sorted by UTF-8 bytes, so upper case sorts before lower case.
        #expect(GuestGrantTerms(grants: [], projects: ["b", "B", "a"]).projects == ["B", "a", "b"])
        // The signing bytes are the domain followed by the canonical bytes.
        #expect(try a.canonicalSigningBytes() == GuestGrant.signingDomain + a.canonicalBytes())
    }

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

    @Test func termsDecodeEnforcesCapsAndNormalizes() throws {
        let terms = GuestGrantTerms(
            grants: [.meshDispatch, .meshView, .meshView], projects: ["all"], kinds: [])
        let decoded = try CBORDecoder().decode(
            GuestGrantTerms.self, from: CBOREncoder().encode(terms))
        #expect(decoded == terms)
        #expect(decoded.grants == [.meshDispatch, .meshView])

        var raw = RawGrant()
        raw.grants = (0...GuestGrant.maximumGrantCount).map { "g.\($0)" }
        #expect(throws: (any Error).self) {
            try CBORDecoder().decode(GuestGrantTerms.self, from: CBOREncoder().encode(raw))
        }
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

    /// A malformed grant on one roster entry reads as nil instead of failing the whole push; the
    /// merge then drops a `trust: guest` entry that carries no grant.
    @Test func meshMemberWithMalformedGrantDecodesWithoutIt() throws {
        var grant = RawGrant()
        grant.grants = (0...GuestGrant.maximumGrantCount).map { "g.\($0)" }
        let member = RawGuestMember(grant: grant)
        let decoded = try CBORDecoder().decode(MeshMember.self, from: CBOREncoder().encode(member))
        #expect(decoded.kind == .headless)
        #expect(decoded.trust == .guest)
        #expect(decoded.grant == nil)

        // A well-formed one survives.
        let wellFormed = try CBORDecoder().decode(
            MeshMember.self, from: CBOREncoder().encode(RawGuestMember(grant: RawGrant())))
        #expect(wellFormed.grant?.grants == [.meshView])
    }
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

private struct RawGuestMember: Encodable {
    var deviceID = "guest-1"
    var label = "Agent box"
    var kind = "headless"
    var staticPublicKey = Data(repeating: 0x0C, count: 32)
    var pairedAt = Date(timeIntervalSince1970: 1_700_000_000)
    var trust = "guest"
    var grant: RawGrant
}
