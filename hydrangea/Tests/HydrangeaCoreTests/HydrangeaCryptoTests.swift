import Foundation
import Testing

@testable import HydrangeaCore

/// HYDRANGEA_SHARDING §16 "Crypto": determinism, tamper detection, frozen cross-platform
/// vectors. The frozen constants below were captured on macOS and must decode identically on
/// Linux (swift-crypto) — byte-stability across platforms is the acceptance bar for phase 1.
@Suite("Hydrangea crypto")
struct HydrangeaCryptoTests {
    /// A fixed 32-byte master key: 00 01 02 … 1f.
    private func fixedKey() -> HydrangeaCrypto.ProjectKey {
        try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test func keyLengthIsEnforced() {
        #expect(throws: HydrangeaCryptoError.invalidKeyLength(16)) {
            _ = try HydrangeaCrypto.ProjectKey(bytes: Data(count: 16))
        }
        #expect((try? HydrangeaCrypto.ProjectKey(bytes: Data(count: 32))) != nil)
    }

    @Test func sealingIsDeterministic() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data("the same plaintext, sealed twice".utf8)
        let a = try crypto.seal(plaintext)
        let b = try crypto.seal(plaintext)
        #expect(a.ciphertext == b.ciphertext)
        #expect(a.id == b.id)
        #expect(a.id == HydrangeaCrypto.blobID(a.ciphertext))
    }

    @Test func roundTrip() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data((0..<4096).map { UInt8($0 % 251) })
        let sealed = try crypto.seal(plaintext)
        #expect(try crypto.open(sealed.ciphertext) == plaintext)
    }

    @Test func distinctPlaintextsProduceDistinctBlobs() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let a = try crypto.seal(Data("shard A".utf8))
        let b = try crypto.seal(Data("shard B".utf8))
        #expect(a.id != b.id)
        // Derived nonces differ too — nonce reuse across distinct plaintexts is impossible.
        #expect(a.ciphertext.prefix(12) != b.ciphertext.prefix(12))
    }

    @Test func distinctKeysProduceDistinctBlobs() throws {
        let plaintext = Data("same plaintext, different projects".utf8)
        let a = try HydrangeaCrypto(projectKey: fixedKey()).seal(plaintext)
        let otherKey = try HydrangeaCrypto.ProjectKey(bytes: Data((1...32).map { UInt8($0) }))
        let b = try HydrangeaCrypto(projectKey: otherKey).seal(plaintext)
        #expect(a.id != b.id)
    }

    @Test func anyFlippedBitFailsOpen() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let sealed = try crypto.seal(Data("tamper with me".utf8))
        // One flip in each region: nonce, ciphertext body, GCM tag.
        for index in [0, 12, sealed.ciphertext.count - 1] {
            var tampered = sealed.ciphertext
            tampered[index] ^= 0x01
            #expect(throws: (any Error).self) { _ = try crypto.open(tampered) }
        }
    }

    @Test func malformedBlobIsRejected() {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        #expect(throws: HydrangeaCryptoError.malformedBlob) {
            _ = try crypto.open(Data(count: 27))  // below nonce+tag minimum
        }
    }

    @Test func blobIDIsLowercaseSHA256Hex() {
        // Known SHA-256("abc") — proves the ID is plain SHA-256 of the bytes, hex-lowercase.
        #expect(
            HydrangeaCrypto.blobID(Data("abc".utf8))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func openRejectsCrossKeyBlob() throws {
        let sealed = try HydrangeaCrypto(projectKey: fixedKey()).seal(Data("secret".utf8))
        let otherKey = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0xAA, count: 32))
        #expect(throws: HydrangeaCryptoError.integrityFailure) {
            _ = try HydrangeaCrypto(projectKey: otherKey).open(sealed.ciphertext)
        }
    }

    /// The frozen cross-platform vector (spec §16): fixed key + fixed plaintext ⇒ exact blob
    /// bytes and ID, identical on Darwin (CryptoKit) and Linux (swift-crypto). If this test
    /// ever needs a new expectation, that is a **wire-breaking event**, not a test update.
    @Test func frozenVector() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let sealed = try crypto.seal(Data("nucleic carbon vector 1".utf8))
        #expect(hex(sealed.ciphertext) == HydrangeaFrozenVectors.vector1BlobHex)
        #expect(sealed.id == HydrangeaFrozenVectors.vector1ID)
    }

    @Test func frozenEmptyPlaintextVector() throws {
        let sealed = try HydrangeaCrypto(projectKey: fixedKey()).seal(Data())
        #expect(hex(sealed.ciphertext) == HydrangeaFrozenVectors.emptyBlobHex)
        #expect(sealed.id == HydrangeaFrozenVectors.emptyID)
    }

    // MARK: - Sealed-blob envelope (SDK design §7.1)

    /// Nothing writes v2 yet, and that is the shipped state the floor exists to change — a
    /// reader-first rollout is the only way the fleet can ever be allowed to.
    @Test func theCryptoFloorStartsDown() {
        #expect(HydrangeaCryptoFloor.raised == false)
        #expect(HydrangeaCryptoFloor.current == .v1)
    }

    /// The default `seal` is byte-for-byte the legacy shape — no envelope, no behavior change
    /// from adding v2. `frozenVector` above is the stronger form of this; this one names why.
    @Test func defaultSealingStaysUnenveloped() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let sealed = try crypto.seal(Data("still v1".utf8))
        #expect(sealed.ciphertext.prefix(6) != HydrangeaCrypto.envelopeMagic)
        #expect(try crypto.seal(Data("still v1".utf8), version: .v1).ciphertext
            == sealed.ciphertext)
    }

    @Test func envelopedBlobsRoundTripAndCarryTheirVersion() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data((0..<4096).map { UInt8($0 % 251) })
        let sealed = try crypto.seal(plaintext, version: .v2)
        #expect(sealed.ciphertext.prefix(6) == HydrangeaCrypto.envelopeMagic)
        #expect(sealed.ciphertext[6] == HydrangeaCrypto.BlobVersion.v2.rawValue)
        #expect(sealed.ciphertext[7] == 0x00)
        #expect(try crypto.open(sealed.ciphertext) == plaintext)
        // Content addressing covers the header, so no caller needs version awareness.
        #expect(sealed.id == HydrangeaCrypto.blobID(sealed.ciphertext))
    }

    /// Determinism is per-version: the SIV property must survive the envelope, and the two
    /// versions must not collide on a nonce for the same plaintext.
    @Test func envelopedSealingIsDeterministicAndVersionSeparated() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data("the same plaintext, two versions".utf8)
        #expect(try crypto.seal(plaintext, version: .v2).ciphertext
            == crypto.seal(plaintext, version: .v2).ciphertext)
        let v1Nonce = try crypto.seal(plaintext, version: .v1).ciphertext.prefix(12)
        let v2Nonce = try crypto.seal(plaintext, version: .v2).ciphertext
            .dropFirst(HydrangeaCrypto.envelopeLength).prefix(12)
        #expect(Data(v1Nonce) != Data(v2Nonce))
    }

    /// The v2 schedule is a genuinely different key schedule — the point of the whole exercise
    /// is respelling the frozen `nucleic.carbon.*` info strings.
    @Test func theTwoVersionsDeriveDifferentSubkeys() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data("schedule separation".utf8)
        let v1Body = try crypto.seal(plaintext, version: .v1).ciphertext
        let v2Body = try crypto.seal(plaintext, version: .v2).ciphertext
            .dropFirst(HydrangeaCrypto.envelopeLength)
        #expect(Data(v1Body) != Data(v2Body))
    }

    /// The header is associated data, so retagging a v2 blob as some other version cannot
    /// silently select another schedule.
    @Test func tamperingWithTheVersionByteFailsTheTag() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        var tampered = try crypto.seal(Data("authenticated header".utf8), version: .v2).ciphertext
        tampered[6] = 0x09
        // Unknown version wins before the tag is ever checked — an honest "too old to read".
        #expect(throws: HydrangeaCryptoError.unsupportedBlobVersion(0x09)) {
            _ = try crypto.open(tampered)
        }
        // Flipping the reserved byte instead leaves the envelope unrecognized, so the blob is
        // read as legacy v1 and dies on the tag rather than decrypting to anything.
        var reserved = try crypto.seal(Data("authenticated header".utf8), version: .v2).ciphertext
        reserved[7] = 0x01
        #expect(throws: HydrangeaCryptoError.integrityFailure) { _ = try crypto.open(reserved) }
    }

    /// What a peer below the floor sees. It must be distinguishable from corruption, or a
    /// too-old reader would quarantine perfectly good blobs and stop claiming them on the mesh.
    @Test func aFutureVersionIsRejectedAsUnsupportedNotCorrupt() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        var future = HydrangeaCrypto.envelopeMagic
        future.append(0x7F)
        future.append(0x00)
        future.append(Data(count: 28))
        #expect(throws: HydrangeaCryptoError.unsupportedBlobVersion(0x7F)) {
            _ = try crypto.open(future)
        }
    }

    /// v1 is defined as *unenveloped*; a blob that marks itself v1 was written by nothing this
    /// project has ever shipped, so it is a future format rather than a legacy blob.
    @Test func anEnvelopeClaimingV1IsNotTreatedAsLegacy() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        var marked = HydrangeaCrypto.envelope(for: .v1)
        marked.append(Data(count: 28))
        #expect(throws: HydrangeaCryptoError.unsupportedBlobVersion(1)) {
            _ = try crypto.open(marked)
        }
    }

    /// A truncated enveloped blob is malformed, not unsupported — the envelope parsed fine.
    @Test func aTruncatedEnvelopedBlobIsMalformed() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let short = try crypto.seal(Data("truncate me".utf8), version: .v2).ciphertext.prefix(30)
        #expect(throws: HydrangeaCryptoError.malformedBlob) { _ = try crypto.open(Data(short)) }
    }
}

/// Captured once (macOS, swift-crypto-compatible construction) and frozen. Linux must match.
enum HydrangeaFrozenVectors {
    static let vector1BlobHex =
        "e9387e1492cbafdbf992f20ba8d702e1c6b0cea4ad6911289cb31ea80c7f381e3616c079a15e26a83604c43e324ec3e11299e0"
    static let vector1ID = "3c292ad63f604497ae8bf9a13907053c524886b59f4dc0cd6a8368d2be7b3ec5"
    static let emptyBlobHex = "c45e7d3d189d01c8ccdb8d0b0b1b158af00269400dd6594dea9d8b5f"
    static let emptyID = "ca35ccd5d12cde196d25db0bf5a4de3fae8e570a033673970340d3cb5ff55703"
}
