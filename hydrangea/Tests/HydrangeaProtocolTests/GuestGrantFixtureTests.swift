import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the signed guest grant (`hydrangea/fixtures/guest-grant/v1/`, tenancy
/// plan §6 item 3). Its own corpus, not `protocol-abi`: a grant is a signed record carried inside
/// `MeshMember` and `Welcome`, not a message discriminator.
///
/// Generate or refresh it from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_GUEST_GRANT_FIXTURES=1 swift test --filter GuestGrantFixtureTests
///
/// The updater rewrites every file from the fixed seeds below **except** `grant.signature.hex`,
/// which it writes only when the file does not exist. CryptoKit's Ed25519 signatures are
/// randomized, so re-signing on Darwin would churn the corpus; the stored signature is created once
/// and afterwards only verified. If an intentional change to the canonical bytes invalidates it,
/// the updater fails: delete `grant.signature.hex` deliberately and run it again, then review the
/// diff as a wire change.
@Suite struct GuestGrantFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/guest-grant/v1", isDirectory: true)

    static let updateVariable = "HYDRANGEA_UPDATE_GUEST_GRANT_FIXTURES"

    /// The verdict every tamper case must reach: `verify(signingPublicKey:)` with the granter's
    /// key returns `false`.
    static let rejectedVerdict = "rejected"

    /// One field of the signed grant changed while keeping the original signature.
    enum TamperCase: String, CaseIterable, Sendable {
        case widenedKinds = "widened-kinds"
        case addedGrant = "added-grant"
        case changedDeviceID = "changed-device-id"
        case changedGrantedBy = "changed-granted-by"
        case raisedRevision = "raised-revision"
        case truncatedSignature = "truncated-signature"

        func apply(to grant: GuestGrant) -> GuestGrant {
            var deviceID = grant.deviceID
            var grants = grant.grants
            var kinds = grant.kinds
            var revision = grant.revision
            var grantedBy = grant.grantedBy
            var signature = grant.signature
            switch self {
            case .widenedKinds: kinds.append("ssh-private-key")
            case .addedGrant: grants.append(.meshRunner)
            case .changedDeviceID: deviceID = String(repeating: "e", count: 64)
            case .changedGrantedBy: grantedBy = String(repeating: "a", count: 64)
            case .raisedRevision: revision += 1
            case .truncatedSignature: signature = Data(signature.prefix(63))
            }
            return GuestGrant(
                deviceID: deviceID, grants: grants, projects: grant.projects, kinds: kinds,
                revision: revision, grantedBy: grantedBy,
                grantedAtMilliseconds: grant.grantedAtMilliseconds, signature: signature)
        }
    }

    /// Every file the corpus holds; a stray or missing file fails `corpusHasExactlyThePinnedFiles`.
    static let pinnedFiles: Set<String> = Set(
        [
            "README.md", "grant.json", "grant.cbor.hex", "grant.canonical.cbor.hex",
            "grant.signature.hex", "granter.signing-public-key.hex",
        ] + TamperCase.allCases.flatMap { ["\($0.rawValue).cbor.hex", "\($0.rawValue).verdict"] })

    // MARK: Fixed inputs

    /// The granting member. Fixed seeds, so the public key and `grantedBy` never move.
    static func granter() throws -> DeviceIdentity {
        DeviceIdentity(
            staticKey: try Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x40 })),
            signingKey: try Curve25519.Signing.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x10 })))
    }

    /// The guest the grant is for; only its device ID is used.
    static func guestDeviceID() throws -> String {
        DeviceIdentity.hostID(ofStaticKey: try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0xA0 })
        ).publicKey.rawRepresentation)
    }

    /// The grant before signing. The lists are deliberately out of order and padded with a
    /// duplicate, so the corpus also pins normalization.
    static func unsignedGrant() throws -> GuestGrant {
        GuestGrant(
            deviceID: try guestDeviceID(),
            grants: [.meshDispatch, .credentialsReceive, .meshView, .meshDispatch],
            projects: ["example.org/acme/widgets", "example.org/acme/gadgets"],
            kinds: ["provider-api-key", "mcp-secret-bundle"],
            revision: 3,
            grantedBy: try granter().hostID,
            grantedAtMilliseconds: 1_793_664_000_000)
    }

    /// The unsigned grant carrying the stored signature: what every other file is derived from.
    static func storedGrant() throws -> GuestGrant {
        let unsigned = try unsignedGrant()
        return GuestGrant(
            deviceID: unsigned.deviceID, grants: unsigned.grants, projects: unsigned.projects,
            kinds: unsigned.kinds, revision: unsigned.revision, grantedBy: unsigned.grantedBy,
            grantedAtMilliseconds: unsigned.grantedAtMilliseconds,
            signature: try readHex("grant.signature.hex"))
    }

    // MARK: Updater

    /// Runs the updater at most once per process, before any test reads the corpus. `nil` when it
    /// did not run or succeeded; otherwise the failure, which every test reports.
    static let updateFailure: String? = {
        guard ProcessInfo.processInfo.environment[GuestGrantFixtureTests.updateVariable] == "1"
        else { return nil }
        do {
            try GuestGrantFixtureTests.updateCorpus()
            return nil
        } catch {
            return "\(error)"
        }
    }()

    private static func updateCorpus() throws {
        let files = FileManager.default
        try files.createDirectory(at: corpus, withIntermediateDirectories: true)
        let identity = try Self.granter()
        let unsigned = try Self.unsignedGrant()
        try writeHex(identity.signingPublicKey, to: "granter.signing-public-key.hex")
        try writeHex(try unsigned.canonicalBytes(), to: "grant.canonical.cbor.hex")

        // Signed once, never again: an existing signature is kept and must still verify.
        let signatureURL = corpus.appendingPathComponent("grant.signature.hex")
        if !files.fileExists(atPath: signatureURL.path) {
            try writeHex(try unsigned.signed(by: identity).signature, to: "grant.signature.hex")
        }
        let grant = try Self.storedGrant()
        guard grant.verify(signingPublicKey: identity.signingPublicKey) else {
            throw UpdateError.storedSignatureNoLongerVerifies
        }

        try ProtocolJSON.encode(grant).write(
            to: corpus.appendingPathComponent("grant.json"), options: .atomic)
        try writeHex(try CBOREncoder(wireDialect: .v1).encode(grant), to: "grant.cbor.hex")
        for tamper in TamperCase.allCases {
            try writeHex(
                try CBOREncoder(wireDialect: .v1).encode(tamper.apply(to: grant)),
                to: "\(tamper.rawValue).cbor.hex")
            try Data((rejectedVerdict + "\n").utf8).write(
                to: corpus.appendingPathComponent("\(tamper.rawValue).verdict"), options: .atomic)
        }
    }

    enum UpdateError: Error, CustomStringConvertible {
        case storedSignatureNoLongerVerifies

        var description: String {
            "grant.signature.hex no longer verifies against the canonical bytes; if the change is "
                + "intentional, delete it and rerun the updater (it never re-signs on its own)"
        }
    }

    // MARK: Tests

    @Test func guestGrantCanonicalBytesMatchCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let unsigned = try Self.unsignedGrant()
        let canonical = try unsigned.canonicalBytes()
        let storedCanonical = try Self.readHexString("grant.canonical.cbor.hex")
        #expect(canonical.guestGrantHex == storedCanonical, "grant.canonical.cbor.hex drift")

        // The signature is not part of the signed bytes.
        let grant = try Self.storedGrant()
        #expect(try grant.canonicalBytes() == canonical)

        // The key order is the encoder's bytewise order of the encoded keys (RFC 8949 §4.2.1).
        let tree = try CBORValue.parse(Array(canonical))
        guard case .map(let pairs) = tree else {
            Issue.record("canonical bytes are not a CBOR map")
            return
        }
        #expect(pairs.map { $0.0 } == [
            "kinds", "grants", "deviceID", "projects", "revision", "grantedBy",
            "grantedAtMilliseconds",
        ].map { CBORValue.text($0) })
        // Normalized: sorted by UTF-8 bytes, the duplicate `mesh.dispatch` removed.
        #expect(grant.grants == [.credentialsReceive, .meshDispatch, .meshView])
        #expect(grant.projects == ["example.org/acme/gadgets", "example.org/acme/widgets"])
        #expect(grant.kinds == ["mcp-secret-bundle", "provider-api-key"])

        // The JSON and the full wire form (with the signature) are pinned too and decode back.
        let json = try Data(contentsOf: try Self.corpusFile("grant.json"))
        #expect(try ProtocolJSON.encode(grant) == json, "grant.json drift")
        #expect(try ProtocolJSON.decode(GuestGrant.self, from: json) == grant)
        let wire = try CBOREncoder(wireDialect: .v1).encode(grant)
        let storedWire = try Self.readHexString("grant.cbor.hex")
        #expect(wire.guestGrantHex == storedWire, "grant.cbor.hex drift")
        #expect(try CBORDecoder().decode(GuestGrant.self, from: wire) == grant)
    }

    @Test func guestGrantSignatureVerifiesWithGranterKey() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let granter = try Self.granter()
        let storedKey = try Self.readHex("granter.signing-public-key.hex")
        #expect(storedKey == granter.signingPublicKey)

        let grant = try Self.storedGrant()
        #expect(grant.signature.count == GuestGrant.signatureByteCount)
        #expect(grant.verify(signingPublicKey: storedKey))
        // Independent of the encoder: the stored canonical bytes, behind the domain, verify.
        let canonical = try Self.readHex("grant.canonical.cbor.hex")
        #expect(DeviceIdentity.verify(
            grant.signature, of: GuestGrant.signingDomain + canonical, publicKey: storedKey))
        #expect(GuestGrant.signingDomain == Data("hydrangea-guest-grant-v1\u{0}".utf8))

        // The decoded wire form verifies; any other key does not.
        let decoded = try CBORDecoder().decode(
            GuestGrant.self, from: try Self.readHex("grant.cbor.hex"))
        #expect(decoded.verify(signingPublicKey: storedKey))
        #expect(!grant.verify(signingPublicKey: DeviceIdentity().signingPublicKey))
    }

    @Test(arguments: TamperCase.allCases)
    func tamperedGrantFailsVerification(_ tamper: TamperCase) throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let granterKey = try Self.readHex("granter.signing-public-key.hex")
        let expected = try CBOREncoder(wireDialect: .v1).encode(
            tamper.apply(to: try Self.storedGrant()))
        let stored = try Self.readHex("\(tamper.rawValue).cbor.hex")
        #expect(stored == expected, "\(tamper.rawValue).cbor.hex drift")
        let verdict = try String(
            contentsOf: try Self.corpusFile("\(tamper.rawValue).verdict"),
            encoding: .utf8
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(verdict == Self.rejectedVerdict)

        let decoded = try CBORDecoder().decode(GuestGrant.self, from: stored)
        #expect(!decoded.verify(signingPublicKey: granterKey))
    }

    /// The corpus is exactly the files above: a stray or missing file fails loudly.
    @Test func corpusHasExactlyThePinnedFiles() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        let missing = Self.pinnedFiles.subtracting(names)
        #expect(
            missing.isEmpty,
            "missing \(missing.sorted()); generate them with: \(Self.updaterCommand)")
        #expect(names == Self.pinnedFiles)
        #expect(names.count == 18)
    }

    // MARK: Hex files

    private static func writeHex(_ data: Data, to name: String) throws {
        try Data((data.guestGrantHex + "\n").utf8).write(
            to: corpus.appendingPathComponent(name), options: .atomic)
    }

    /// The command that generates the corpus, named by every failure caused by a missing file.
    static let updaterCommand =
        "HYDRANGEA_UPDATE_GUEST_GRANT_FIXTURES=1 swift test --filter GuestGrantFixtureTests"

    /// The URL of a corpus file that must exist. A missing file is a failure that names the
    /// updater, never a silent pass.
    static func corpusFile(_ name: String) throws -> URL {
        let url = corpus.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CorpusError.missing(name)
        }
        return url
    }

    private static func readHexString(_ name: String) throws -> String {
        try String(contentsOf: try corpusFile(name), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readHex(_ name: String) throws -> Data {
        let text = try readHexString(name)
        guard let data = Data(guestGrantHex: text) else { throw CorpusError.malformed(name) }
        return data
    }

    enum CorpusError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String)

        var description: String {
            switch self {
            case .missing(let name):
                return "fixtures/guest-grant/v1/\(name) is missing; generate the corpus from the "
                    + "hydrangea/ package root with: \(GuestGrantFixtureTests.updaterCommand)"
            case .malformed(let name):
                return "fixtures/guest-grant/v1/\(name) is not valid hex"
            }
        }
    }
}

private extension Data {
    var guestGrantHex: String { map { String(format: "%02x", $0) }.joined() }

    init?(guestGrantHex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16)
            else { return nil }
            bytes.append(byte)
            index += 2
        }
        self = Data(bytes)
    }
}
