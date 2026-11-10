import Foundation
import HydrangeaProtocol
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
    ///
    /// Table-driven: one 64-byte string, written in place. The former per-byte
    /// `String(format: "%02x")` cost 32 formatter calls and allocations per id (77 samples of the
    /// GC worker's capture on Canary 1040, where every manifest read verifies its id). Output is
    /// byte-for-byte the same lowercase hex (`HydrangeaCryptoTests`).
    public static func blobID(_ blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        return String(unsafeUninitializedCapacity: 64) { buffer in
            var index = 0
            for byte in digest {
                buffer[index] = lowercaseHexDigits[Int(byte >> 4)]
                buffer[index + 1] = lowercaseHexDigits[Int(byte & 0x0F)]
                index += 2
            }
            return index
        }
    }

    /// ASCII `0`–`9`, `a`–`f`, indexed by nibble.
    private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)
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

/// Dormant local-ABI migration from the frozen Carbon Keychain service spelling. The
/// coordinator is platform-neutral so every ordering and failure path is testable on Linux;
/// only the Security adapter below knows how the items are actually stored.
public enum HydrangeaProjectKeyServiceMigration {
    /// The SDK cutover's `keychainDualWrite` switch (off by default; read once per launch). While
    /// false, no current-service query or migration pass is started and the legacy Keychain code
    /// below remains the path.
    public static let newServiceActivated = HydrangeaCutoverActivation.keychainDualWrite

    struct Item: Sendable, Equatable {
        let account: String
        let data: Data
    }

    struct Store: @unchecked Sendable {
        let read: (_ service: String, _ account: String?) throws -> [Item]
        let replace: (_ service: String, _ account: String, _ data: Data) throws -> Void
    }

    enum Failure: Error, Sendable, Equatable {
        case enumeration(service: String)
        case malformedItem(service: String, account: String)
        case distinctValues(service: String, account: String)
        case read(service: String, account: String)
        case write(service: String, account: String)
        case verification(service: String, account: String)

        var serviceAndAccount: (service: String, account: String)? {
            switch self {
            case .enumeration:
                return nil
            case .malformedItem(let service, let account),
                 .distinctValues(let service, let account),
                 .read(let service, let account),
                 .write(let service, let account),
                 .verification(let service, let account):
                return (service, account)
            }
        }
    }

    struct Report: Sendable, Equatable {
        let verifiedAccounts: [String]
        let failures: [Failure]
    }

    /// Verification state is process-local on purpose: every active launch recopies and verifies
    /// legacy-authoritative items before any account is allowed to prefer the current service.
    final class Coordinator: @unchecked Sendable {
        private let legacyService: String
        private let currentService: String
        private let store: Store
        private let stateLock = NSLock()
        private var verifiedAccounts: Set<String> = []
        private var accountLocks: [String: NSLock] = [:]

        init(legacyService: String, currentService: String, store: Store) {
            self.legacyService = legacyService
            self.currentService = currentService
            self.store = store
        }

        func isVerified(_ account: String) -> Bool {
            stateLock.lock()
            defer { stateLock.unlock() }
            return verifiedAccounts.contains(account)
        }

        func prepare(activated: Bool = true) -> Report {
            guard activated else { return Report(verifiedAccounts: [], failures: []) }
            replaceVerifiedAccounts(with: [])

            let legacyItems: [Item]
            do {
                legacyItems = try store.read(legacyService, nil)
            } catch {
                return Report(
                    verifiedAccounts: [], failures: [.enumeration(service: legacyService)])
            }

            let grouped = Dictionary(grouping: legacyItems, by: \.account)
            var verified: [String] = []
            var failures: [Failure] = []
            for account in grouped.keys.sorted() {
                guard let items = grouped[account] else { continue }
                if let failure = prepareAccount(account, enumeratedItems: items) {
                    failures.append(failure)
                } else {
                    verified.append(account)
                }
            }
            return Report(verifiedAccounts: verified, failures: failures)
        }

        func recover(account: String, activated: Bool = true) throws -> Data? {
            let operationLock = lockForAccount(account)
            operationLock.lock()
            defer { operationLock.unlock() }
            guard activated else { return try uniqueValue(in: legacyService, account: account) }
            if isVerified(account) {
                do {
                    if let current = try uniqueValue(in: currentService, account: account) {
                        return current
                    }
                } catch {
                    markUnsafe(account)
                    throw error
                }
            }
            return try uniqueValue(in: legacyService, account: account)
        }

        /// Active writes are deliberately legacy-first. A failure before the current replace
        /// leaves the fleet writer authoritative; a later preparation pass repairs any stale
        /// current item from that source.
        func escrow(_ data: Data, account: String, activated: Bool = true) throws {
            let operationLock = lockForAccount(account)
            operationLock.lock()
            defer { operationLock.unlock() }
            guard activated else {
                // A dark write advances legacy alone, so the current copy is stale from here on:
                // never let a later activated read trust a mark earned before it.
                markUnsafe(account)
                try store.replace(legacyService, account, data)
                return
            }

            markUnsafe(account)
            try store.replace(legacyService, account, data)
            guard try serviceContainsOnly(legacyService, account: account, expected: data) else {
                throw Failure.verification(service: legacyService, account: account)
            }
            try store.replace(currentService, account, data)
            guard try serviceContainsOnly(legacyService, account: account, expected: data) else {
                throw Failure.verification(service: legacyService, account: account)
            }
            guard try serviceContainsOnly(currentService, account: account, expected: data) else {
                throw Failure.verification(service: currentService, account: account)
            }
            markVerified(account)
        }

        /// Enumeration discovers account names only. Once this account's operation lock is held,
        /// legacy is re-read so an escrow or v1 writer that advanced it after enumeration cannot
        /// be overwritten by stale snapshot bytes.
        private func prepareAccount(_ account: String, enumeratedItems: [Item]) -> Failure? {
            let operationLock = lockForAccount(account)
            operationLock.lock()
            defer { operationLock.unlock() }
            markUnsafe(account)

            let enumeratedValues = Set(enumeratedItems.map(\.data))
            guard enumeratedValues.count == 1, let enumeratedValue = enumeratedValues.first else {
                return .distinctValues(service: legacyService, account: account)
            }
            guard enumeratedValue.count == 32 else {
                return .malformedItem(service: legacyService, account: account)
            }

            let legacyItems: [Item]
            do {
                legacyItems = try store.read(legacyService, account)
            } catch {
                return .read(service: legacyService, account: account)
            }
            guard !legacyItems.isEmpty else {
                return .verification(service: legacyService, account: account)
            }
            guard legacyItems.allSatisfy({ $0.account == account }) else {
                return .malformedItem(service: legacyService, account: account)
            }
            let legacyValues = Set(legacyItems.map(\.data))
            guard legacyValues.count == 1, let source = legacyValues.first else {
                return .distinctValues(service: legacyService, account: account)
            }
            guard source.count == 32 else {
                return .malformedItem(service: legacyService, account: account)
            }

            let currentItems: [Item]
            do {
                currentItems = try store.read(currentService, account)
            } catch {
                return .read(service: currentService, account: account)
            }
            if !currentItems.isEmpty
                && currentItems.allSatisfy({ $0.account == account && $0.data == source })
            {
                // Already copied. Still re-read both services below before trusting it.
            } else {
                do {
                    try store.replace(currentService, account, source)
                } catch {
                    return .write(service: currentService, account: account)
                }
            }

            do {
                guard try serviceContainsOnly(
                    legacyService, account: account, expected: source)
                else {
                    return .verification(service: legacyService, account: account)
                }
            } catch {
                return .read(service: legacyService, account: account)
            }
            do {
                guard try serviceContainsOnly(
                    currentService, account: account, expected: source)
                else {
                    return .verification(service: currentService, account: account)
                }
            } catch {
                return .read(service: currentService, account: account)
            }
            markVerified(account)
            return nil
        }

        private func uniqueValue(in service: String, account: String) throws -> Data? {
            let items = try store.read(service, account)
            guard !items.isEmpty else { return nil }
            guard items.allSatisfy({ $0.account == account }) else {
                throw Failure.malformedItem(service: service, account: account)
            }
            let values = Set(items.map(\.data))
            guard values.count == 1 else {
                throw Failure.distinctValues(service: service, account: account)
            }
            return values.first
        }

        private func serviceContainsOnly(
            _ service: String, account: String, expected: Data
        ) throws -> Bool {
            let items = try store.read(service, account)
            return !items.isEmpty
                && items.allSatisfy({ $0.account == account && $0.data == expected })
        }

        private func markVerified(_ account: String) {
            stateLock.lock()
            verifiedAccounts.insert(account)
            stateLock.unlock()
        }

        private func markUnsafe(_ account: String) {
            stateLock.lock()
            verifiedAccounts.remove(account)
            stateLock.unlock()
        }

        private func replaceVerifiedAccounts(with accounts: Set<String>) {
            stateLock.lock()
            verifiedAccounts = accounts
            stateLock.unlock()
        }

        private func lockForAccount(_ account: String) -> NSLock {
            stateLock.lock()
            defer { stateLock.unlock() }
            if let lock = accountLocks[account] { return lock }
            let lock = NSLock()
            accountLocks[account] = lock
            return lock
        }
    }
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
    public static let currentService = "nucleic.hydrangea.projectKey"

    private static let migrationCoordinator = HydrangeaProjectKeyServiceMigration.Coordinator(
        legacyService: service,
        currentService: currentService,
        store: HydrangeaProjectKeyServiceMigration.Store(
            read: { service, account in try readItems(service: service, account: account) },
            replace: { service, account, data in
                try replaceItem(service: service, account: account, data: data)
            }))

    /// Synchronous by design; the durability startup seam schedules this on a detached utility
    /// task. Reports are logged as counts only so account names and key bytes never escape.
    public static func prepareMigration(
        activated: Bool = HydrangeaProjectKeyServiceMigration.newServiceActivated
    ) {
        guard activated else { return }
        let report = migrationCoordinator.prepare()
        if !report.failures.isEmpty {
            NSLog(
                "Hydrangea project-key migration verified %d account(s), failed %d account(s)",
                report.verifiedAccounts.count, report.failures.count)
        }
    }

    /// The Keychain account one project key generation is filed under.
    ///
    /// Generation 1 is the bare UUID, byte for byte as it has always been: a Mac restoring from
    /// escrow after a total loss finds its pre-rotation keys only if this spelling never moved.
    /// Later generations get a suffix, and there is deliberately no other spelling — two devices
    /// that disagree about the account name for a generation simply cannot exchange that key.
    public static func account(projectUUID: UUID, generation: UInt64) -> String {
        generation > 1
            ? "\(projectUUID.uuidString)#\(generation)" : projectUUID.uuidString
    }

    public static func escrow(
        _ key: HydrangeaCrypto.ProjectKey, projectUUID: UUID, generation: UInt64 = 1
    ) throws {
        try escrow(
            key, projectUUID: projectUUID, generation: generation,
            activated: HydrangeaProjectKeyServiceMigration.newServiceActivated)
    }

    public static func escrow(
        _ key: HydrangeaCrypto.ProjectKey, projectUUID: UUID, generation: UInt64 = 1,
        activated: Bool
    ) throws {
        guard activated else {
            let account = account(projectUUID: projectUUID, generation: generation)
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
            return
        }

        let account = account(projectUUID: projectUUID, generation: generation)
        do {
            try migrationCoordinator.escrow(key.bytes, account: account)
        } catch let failure as HydrangeaProjectKeyServiceMigration.Failure {
            throw verificationError(for: failure, fallbackAccount: account)
        }
    }

    public static func recover(
        projectUUID: UUID, generation: UInt64 = 1
    ) throws -> HydrangeaCrypto.ProjectKey? {
        try recover(
            projectUUID: projectUUID, generation: generation,
            activated: HydrangeaProjectKeyServiceMigration.newServiceActivated)
    }

    public static func recover(
        projectUUID: UUID, generation: UInt64 = 1, activated: Bool
    ) throws -> HydrangeaCrypto.ProjectKey? {
        guard activated else {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account(
                    projectUUID: projectUUID, generation: generation),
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

        let account = account(projectUUID: projectUUID, generation: generation)
        do {
            guard let data = try migrationCoordinator.recover(account: account) else { return nil }
            return try HydrangeaCrypto.ProjectKey(bytes: data)
        } catch let failure as HydrangeaProjectKeyServiceMigration.Failure {
            throw verificationError(for: failure, fallbackAccount: account)
        }
    }

    private static func readItems(service: String, account: String?) throws
        -> [HydrangeaProjectKeyServiceMigration.Item]
    {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw HydrangeaEscrowError.keychain(status) }
        let dictionaries: [[String: Any]]
        if let many = out as? [[String: Any]] {
            dictionaries = many
        } else if let one = out as? [String: Any] {
            dictionaries = [one]
        } else {
            throw HydrangeaEscrowError.verificationFailed(
                service: service, account: account ?? "<unknown>")
        }
        return try dictionaries.map { item in
            guard let itemAccount = item[kSecAttrAccount as String] as? String,
                let data = item[kSecValueData as String] as? Data
            else {
                throw HydrangeaEscrowError.verificationFailed(
                    service: service, account: account ?? "<unknown>")
            }
            return HydrangeaProjectKeyServiceMigration.Item(
                account: itemAccount, data: data)
        }
    }

    private static func replaceItem(service: String, account: String, data: Data) throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
        query[kSecAttrSynchronizable as String] = true
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw HydrangeaEscrowError.keychain(status) }
    }

    private static func verificationError(
        for failure: HydrangeaProjectKeyServiceMigration.Failure,
        fallbackAccount: String
    ) -> HydrangeaEscrowError {
        let target = failure.serviceAndAccount ?? (currentService, fallbackAccount)
        return .verificationFailed(service: target.service, account: target.account)
    }
}

public enum HydrangeaEscrowError: Error, Equatable {
    case keychain(OSStatus)
    case verificationFailed(service: String, account: String)
}
#endif
