import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
// @preconcurrency: swift-crypto's SymmetricKey (unlike CryptoKit's) isn't marked Sendable;
// the stored subkeys are immutable value types, so the warning-not-error treatment is sound.
@preconcurrency import Crypto
#endif

/// Hydrangea's at-rest cryptography (docs/HYDRANGEA_SHARDING.md §4): a per-project master key,
/// HKDF-derived subkeys, and a **deterministic** (SIV-equivalent) AEAD, so that
///
/// - identical plaintext shards dedup to one stored blob and one wire transfer,
/// - a shard/manifest ID is derivable by re-encryption (no plaintext→ID map anywhere), and
/// - any holder — keyed or not — verifies a blob by re-hashing it (`blobID`), never by
///   decrypting.
///
/// swift-crypto has no AES-SIV, so this is the standard derived-nonce construction, which
/// gives the same guarantee (same plaintext ⇒ same ciphertext; nonce reuse impossible across
/// distinct plaintexts because the nonce is a PRF of the plaintext):
///
///     nonce   = HMAC-SHA256(K_siv, plaintext)[0..<12]
///     sealed  = AES-256-GCM.seal(plaintext, key: K_enc, nonce: nonce)
///     blob    = nonce ‖ ciphertext ‖ tag
///     blobID  = SHA256(blob).hex          // lowercase, 64 chars
///
/// Accepted leak (spec §4.2/§13): equality of identical plaintext within one project is
/// visible to non-key-holders. Replica members hold the key anyway.
///
/// ## Blob versions (SDK design §7.1)
///
/// The shape above is `BlobVersion.v1` and is what every blob written to date looks like: raw
/// bytes with no marker. `v2` prepends the cleartext envelope that lets a reader pick a key
/// schedule *before* decrypting, which is what makes respelling the frozen `nucleic.carbon.*`
/// HKDF info strings possible at all — the manifest's own version field is inside the
/// ciphertext and therefore unreachable at that moment.
///
///     header  = "HYDRA!" ‖ version(1) ‖ 0x00           // 8 bytes, cleartext, authenticated
///     nonce   = HMAC-SHA256(K_siv, header ‖ plaintext)[0..<12]
///     sealed  = AES-256-GCM.seal(plaintext, key: K_enc, nonce: nonce, authenticating: header)
///     blob    = header ‖ nonce ‖ ciphertext ‖ tag
///
/// The header is associated data, so flipping the version byte fails the tag rather than
/// silently selecting another schedule, and it is folded into the nonce PRF so determinism
/// holds per version. `blobID` is unchanged: SHA-256 over the whole stored blob, header
/// included, so content addressing and verify-on-read need no version awareness.
///
/// **Reading is safe to ship ahead of writing, and must be.** This type opens both versions;
/// nothing produces v2 until `HydrangeaCryptoFloor` says the fleet can read it (§7.1). An
/// already-shipped binary cannot be taught the envelope retroactively, so the reader has to be
/// in the field *first* — that is the whole mechanism by which the floor is ever allowed to
/// rise.
///
/// Accepted ambiguity: a v1 blob's first bytes are an HMAC-derived nonce, so it can in
/// principle begin with the magic. Misparsing needs all six magic bytes, a recognized version
/// byte and a zero reserved byte — ~2^-56 — and the consequence is a failed tag, which
/// `HydrangeaShardStore` already treats as a corrupt holder copy and quarantines. It cannot
/// produce wrong plaintext.
public struct HydrangeaCrypto: Sendable {
    /// Which sealed-blob format a blob is written in. Raw values are the envelope's version
    /// byte; `v1` never appears on disk as a marker (its absence *is* the marker).
    public enum BlobVersion: UInt8, Sendable, Equatable, CaseIterable {
        /// Unprefixed `nonce ‖ ciphertext ‖ tag` under the frozen `nucleic.carbon.*` schedule.
        case v1 = 1
        /// Enveloped, under the `nucleic.hydrangea.*` schedule.
        case v2 = 2
    }

    /// Cleartext discriminator prefix of an enveloped blob: ASCII `HYDRA!`.
    static let envelopeMagic = Data([0x48, 0x59, 0x44, 0x52, 0x41, 0x21])
    /// magic (6) + version (1) + reserved (1).
    static let envelopeLength = 8
    /// A project's 32-byte master key `K_p` (spec §4.1). Only subkeys derived from it are used
    /// by the store; the master key itself travels only key-custody paths (credential mesh /
    /// iCloud Keychain escrow).
    public struct ProjectKey: Sendable, Equatable {
        public let bytes: Data

        public init(bytes: Data) throws {
            guard bytes.count == 32 else { throw HydrangeaCryptoError.invalidKeyLength(bytes.count) }
            self.bytes = bytes
        }

        public static func random() -> ProjectKey {
            let raw = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            // Force-try is safe: the count is 32 by construction.
            return try! ProjectKey(bytes: raw)
        }
    }

    /// One version's derived subkey pair.
    private struct Schedule: Sendable {
        let enc: SymmetricKey
        let siv: SymmetricKey

        init(master: SymmetricKey, encInfo: String, sivInfo: String) {
            enc = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: master, info: Data(encInfo.utf8), outputByteCount: 32)
            siv = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: master, info: Data(sivInfo.utf8), outputByteCount: 32)
        }
    }

    private let v1: Schedule
    private let v2: Schedule

    public init(projectKey: ProjectKey) {
        let master = SymmetricKey(data: projectKey.bytes)
        // Frozen: these HKDF info strings are part of the key schedule. Respelling them derives
        // different subkeys, which orphans every shard already sealed on disk or on the mesh.
        // The brand moved to Hydrangea; the wire and the ciphertext did not. The v2 spelling
        // below does not change that — it is reachable only through the envelope, so v1 blobs
        // keep deriving v1 subkeys forever and are never re-encrypted.
        v1 = Schedule(
            master: master, encInfo: "nucleic.carbon.enc.v1", sivInfo: "nucleic.carbon.siv.v1")
        v2 = Schedule(
            master: master,
            encInfo: "nucleic.hydrangea.enc.v2", sivInfo: "nucleic.hydrangea.siv.v2")
        // Both schedules are derived eagerly because `open` cannot know which it needs until it
        // has looked at the blob, and four HKDF-SHA256 expansions on a 32-byte secret are far
        // cheaper than making this type's storage lazy and no longer trivially Sendable.
    }

    private func schedule(for version: BlobVersion) -> Schedule {
        switch version {
        case .v1: return v1
        case .v2: return v2
        }
    }

    /// A sealed blob and its content address. `id == blobID(ciphertext)` always.
    public struct Sealed: Sendable, Equatable {
        public let id: String
        public let ciphertext: Data
    }

    /// Deterministically encrypt `plaintext` (spec §4.2). Same plaintext ⇒ byte-identical
    /// result on every platform and every call.
    ///
    /// Defaults to `.v1` deliberately: this is the shape every peer in the fleet can read, and
    /// the default is what the whole store writes through today. Passing `.v2` is a decision
    /// about *fleet compatibility*, not about this call — route it through
    /// `HydrangeaCryptoFloor` rather than hardcoding it at a call site.
    public func seal(_ plaintext: Data, version: BlobVersion = .v1) throws -> Sealed {
        let keys = schedule(for: version)
        let header = version == .v1 ? Data() : Self.envelope(for: version)
        // The header joins the nonce PRF as well as the AEAD's associated data: same plaintext
        // under two versions must not land on the same nonce, even though the keys differ.
        let mac = HMAC<SHA256>.authenticationCode(for: header + plaintext, using: keys.siv)
        let nonceBytes = Data(mac).prefix(12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let box = try AES.GCM.seal(
            plaintext, using: keys.enc, nonce: nonce, authenticating: header)
        var blob = Data(capacity: header.count + 12 + box.ciphertext.count + box.tag.count)
        blob.append(header)
        blob.append(nonceBytes)
        blob.append(box.ciphertext)
        blob.append(box.tag)
        return Sealed(id: Self.blobID(blob), ciphertext: blob)
    }

    /// Decrypt and authenticate a sealed blob of any version this build knows. Any bit flip
    /// anywhere in the blob — envelope included, since it is associated data — fails the GCM
    /// tag; there is no partial trust path.
    ///
    /// A blob marked with a version this build does not know throws
    /// `unsupportedBlobVersion` rather than guessing. That is the error a peer below the crypto
    /// floor sees, and it is deliberately distinct from `integrityFailure`: the blob is fine,
    /// this reader is too old, and quarantining it as corrupt would be a lie.
    public func open(_ blob: Data) throws -> Data {
        // Data slices retain the parent's indices — re-wrap so ranges are zero-based.
        let bytes = Data(blob)
        let header: Data
        let keys: Schedule
        switch try Self.envelopedVersion(of: bytes) {
        case .some(let version):
            header = bytes.prefix(Self.envelopeLength)
            keys = schedule(for: version)
        case .none:
            header = Data()
            keys = v1
        }
        let body = bytes.dropFirst(header.count)
        guard body.count >= 12 + 16 else { throw HydrangeaCryptoError.malformedBlob }
        let nonce = try AES.GCM.Nonce(data: body.prefix(12))
        let box = try AES.GCM.SealedBox(
            nonce: nonce, ciphertext: body.dropFirst(12).dropLast(16), tag: body.suffix(16))
        do {
            return try AES.GCM.open(box, using: keys.enc, authenticating: header)
        } catch {
            throw HydrangeaCryptoError.integrityFailure
        }
    }

    /// The eight cleartext header bytes an enveloped blob of `version` carries.
    static func envelope(for version: BlobVersion) -> Data {
        var header = envelopeMagic
        header.append(version.rawValue)
        header.append(0x00)
        return header
    }

    /// `nil` when `bytes` is a legacy unprefixed v1 blob; the marked version when it is
    /// enveloped. Throws only when the envelope is present and names a version this build
    /// cannot open — never for legacy bytes, which have no envelope to be wrong about.
    static func envelopedVersion(of bytes: Data) throws -> BlobVersion? {
        guard bytes.count >= envelopeLength, bytes.prefix(envelopeMagic.count) == envelopeMagic,
            bytes[bytes.startIndex + envelopeLength - 1] == 0x00
        else { return nil }
        let raw = bytes[bytes.startIndex + envelopeMagic.count]
        guard let version = BlobVersion(rawValue: raw), version != .v1 else {
            // A recognized magic with an unusable version byte is a future format, not a v1
            // blob that happened to start with these bytes — `.v1` included, since v1 is
            // defined as *unenveloped* and marking it would be a writer that predates nothing.
            throw HydrangeaCryptoError.unsupportedBlobVersion(raw)
        }
        return version
    }

    /// The content address of a sealed blob: lowercase SHA-256 hex of its ciphertext bytes.
    /// Computable — and *verified on every write and read* (spec §7.2) — without the key.
    public static func blobID(_ blob: Data) -> String {
        SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
    }
}

public enum HydrangeaCryptoError: Error, Equatable {
    case invalidKeyLength(Int)
    case malformedBlob
    case integrityFailure
    /// The blob carries a sealed-blob envelope naming a version this build cannot open — a peer
    /// below the crypto floor meeting state written above it. Distinct from `integrityFailure`
    /// so callers do not quarantine a blob that is perfectly intact.
    case unsupportedBlobVersion(UInt8)
}

/// When this build may *write* `HydrangeaCrypto.BlobVersion.v2` (SDK design §7.1).
///
/// Reading v2 shipped first and unconditionally; writing it is the irreversible half. The
/// moment one v2 blob exists on the mesh, every peer that cannot open it has a permanent hole
/// in that project's state — the store is write-once, so there is no re-seal to undo it, only
/// deletion. That is why the floor is an explicit owner action and not a version check.
///
/// Two conditions gate a raise, and both are necessary:
///
/// 1. every paired device has been *seen* advertising `canOpenSealedV2` — a capability, so it
///    reports what a peer can do rather than what its version number implies; and
/// 2. `raised` is set deliberately, because (1) speaks only for devices seen recently, and a
///    Mac that has been shut in a drawer for a month is exactly the peer this protects.
///
/// Until then `current` is `.v1` and nothing in the store writes anything else.
public enum HydrangeaCryptoFloor {
    /// Flipped by the §7.1 phase-9 floor raise, not by a release. Compile-time today because
    /// there is no v2 writer to gate yet; it becomes negotiated state when one lands.
    public static let raised = false

    /// The version new blobs are sealed in on this device.
    public static var current: HydrangeaCrypto.BlobVersion { raised ? .v2 : .v1 }

    /// Capability key a peer advertises once it can *open* v2 — additive, and readable by v1
    /// peers that will never understand it, in the same shape as `canServeHydrangea`.
    public static let capabilityKey = "canOpenSealedV2"
}

#if canImport(Security)
import Security

/// iCloud Keychain escrow of project master keys (spec §4.4, D7): a synchronizable generic-
/// password item per project, so a replacement Mac that signs into iCloud and pairs can
/// recover every project key and decrypt back-filled shards. Linux runners never touch this —
/// they receive keys over the credential mesh (§4.3).
///
/// Failure here is non-fatal by design: enrollment proceeds and the durability chip shows
/// "key not escrowed" (§13). Never called from tests (a headless Keychain read can hang on an
/// invisible ACL prompt — see MESH_TRANSFER's test note).
public enum HydrangeaKeyEscrow {
    /// Frozen: the Keychain service name every already-escrowed project key is filed under.
    /// Respelling it hides those items and a replacement Mac recovers nothing.
    public static let service = "nucleic.carbon.projectKey"

    public static func escrow(_ key: HydrangeaCrypto.ProjectKey, projectUUID: UUID) throws {
        let account = projectUUID.uuidString
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
        query[kSecAttrSynchronizable as String] = true
        query[kSecValueData as String] = key.bytes
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw HydrangeaEscrowError.keychain(status) }
    }

    public static func recover(projectUUID: UUID) throws -> HydrangeaCrypto.ProjectKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: projectUUID.uuidString,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else {
            throw HydrangeaEscrowError.keychain(status)
        }
        return try HydrangeaCrypto.ProjectKey(bytes: data)
    }
}

public enum HydrangeaEscrowError: Error, Equatable {
    case keychain(OSStatus)
}
#endif
