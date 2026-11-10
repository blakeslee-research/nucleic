import Foundation
import Testing
import HydrangeaProtocol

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

    /// `capabilityKey` and the wire spelling are one fact stored in two files, and nothing but
    /// this test holds them together.
    ///
    /// `WireCapabilities` lives in the protocol module, which cannot see `HydrangeaCryptoFloor`
    /// (the dependency runs the other way), so its `CodingKeys` must spell the string literally.
    /// A rename on either side would compile perfectly and quietly stop the fleet gate from ever
    /// observing anything — every peer would read as "cannot open v2" forever, which looks exactly
    /// like a fleet that simply hasn't updated. This suite is the right home because it is the one
    /// that can import both modules.
    @Test func capabilityKeyIsTheEncodedWireSpelling() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let hostJSON = String(decoding: try encoder.encode(
            WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canOpenSealedV2: true)),
            as: UTF8.self)
        #expect(hostJSON.contains("\"\(HydrangeaCryptoFloor.capabilityKey)\":true"))

        let clientJSON = String(decoding: try encoder.encode(
            WireClientCapabilities(canOpenSealedV2: true)), as: UTF8.self)
        #expect(clientJSON.contains("\"\(HydrangeaCryptoFloor.capabilityKey)\":true"))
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
    // MARK: - Project-key Keychain service migration (SDK design §7.1)

    @Test func projectKeyServiceSwitchStartsDownWithoutTouchingCurrentService() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x11)], service: legacyService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)

        // The kill-switched state (runbook §5.3): the shipped default is now on (2026-10-10), so
        // this passes `activated: false` explicitly, as a device with the off-word set resolves.
        #expect(HydrangeaCutoverSwitch.keychainDualWrite.defaultEnabled == true)
        #expect(coordinator.prepare(activated: false).failures.isEmpty)
        #expect(try coordinator.recover(account: "project", activated: false) == key(0x11))
        try coordinator.escrow(key(0x12), account: "project", activated: false)
        #expect(fake.servicesReadOrWritten().contains(currentService) == false)
        #expect(fake.values(service: legacyService, account: "project") == [key(0x12)])
    }

    @Test func activatedProjectKeyMigrationCopiesAndVerifiesEveryLegacyItem() {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x21)], service: legacyService, account: "not-a-uuid")
        fake.set([key(0x22)], service: legacyService, account: "project-b")
        let coordinator = makeMigrationCoordinator(fake)

        let report = coordinator.prepare(activated: true)

        #expect(report.failures.isEmpty)
        #expect(report.verifiedAccounts == ["not-a-uuid", "project-b"])
        #expect(fake.values(service: currentService, account: "not-a-uuid") == [key(0x21)])
        #expect(fake.values(service: currentService, account: "project-b") == [key(0x22)])
        #expect(fake.values(service: legacyService, account: "not-a-uuid") == [key(0x21)])
        #expect(fake.values(service: legacyService, account: "project-b") == [key(0x22)])
    }

    @Test func activatedProjectKeyMigrationIsIdempotent() {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x31)], service: legacyService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)

        #expect(coordinator.prepare().failures.isEmpty)
        let writesAfterFirstPass = fake.replaceOperations().count
        #expect(coordinator.prepare().failures.isEmpty)

        #expect(writesAfterFirstPass == 1)
        #expect(fake.replaceOperations().count == writesAfterFirstPass)
        #expect(fake.values(service: legacyService, account: "project") == [key(0x31)])
    }

    @Test func activatedRecoveryPrefersCurrentThenFallsBackToLegacy() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x41)], service: legacyService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)
        #expect(coordinator.prepare().failures.isEmpty)

        fake.set([key(0x42)], service: currentService, account: "project")
        #expect(try coordinator.recover(account: "project") == key(0x42))

        fake.set([], service: currentService, account: "project")
        #expect(try coordinator.recover(account: "project") == key(0x41))
    }

    @Test func unsafeCurrentProjectKeyFallsBackToVerifiedLegacy() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x51)], service: legacyService, account: "project")
        fake.set([key(0x51)], service: currentService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)
        #expect(coordinator.prepare().failures.isEmpty)

        fake.failReplace(service: currentService, account: "project")
        #expect(throws: ProjectKeyMigrationStore.TestError.self) {
            try coordinator.escrow(key(0x52), account: "project")
        }
        #expect(coordinator.isVerified("project") == false)
        #expect(fake.values(service: currentService, account: "project") == [key(0x51)])
        #expect(try coordinator.recover(account: "project") == key(0x52))
    }

    @Test func activatedEscrowWritesLegacyBeforeCurrentAndVerifiesBoth() throws {
        let fake = ProjectKeyMigrationStore()
        let coordinator = makeMigrationCoordinator(fake)

        try coordinator.escrow(key(0x61), account: "project", activated: true)

        #expect(fake.replaceOperations().map(\.service) == [legacyService, currentService])
        #expect(fake.values(service: legacyService, account: "project") == [key(0x61)])
        #expect(fake.values(service: currentService, account: "project") == [key(0x61)])
        #expect(coordinator.isVerified("project"))
    }

    @Test func legacyWriteFailureNeverAdvancesCurrentService() {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x71)], service: legacyService, account: "project")
        fake.set([key(0x70)], service: currentService, account: "project")
        fake.failReplace(service: legacyService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)

        #expect(throws: ProjectKeyMigrationStore.TestError.self) {
            try coordinator.escrow(key(0x72), account: "project")
        }
        #expect(fake.replaceOperations().map(\.service) == [legacyService])
        #expect(fake.values(service: currentService, account: "project") == [key(0x70)])
        #expect(coordinator.isVerified("project") == false)
    }

    @Test func verificationFailureLeavesLegacyItemsUntouched() {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x81)], service: legacyService, account: "project")
        fake.ignoreReplace(service: currentService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)

        let report = coordinator.prepare()

        #expect(report.failures == [
            .verification(service: currentService, account: "project")
        ])
        #expect(fake.values(service: legacyService, account: "project") == [key(0x81)])
        #expect(coordinator.isVerified("project") == false)
    }

    @Test func distinctDuplicateLegacyValuesFailClosed() {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0x91), key(0x92)], service: legacyService, account: "project")
        fake.set([key(0x90)], service: currentService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)

        let report = coordinator.prepare()

        #expect(report.failures == [
            .distinctValues(service: legacyService, account: "project")
        ])
        #expect(fake.replaceOperations().isEmpty)
        #expect(fake.values(service: legacyService, account: "project") == [
            key(0x91), key(0x92),
        ])
        #expect(fake.values(service: currentService, account: "project") == [key(0x90)])
    }

    @Test func stalePreparationSnapshotCannotOverwriteConcurrentEscrow() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0xB0)], service: legacyService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)
        fake.afterNextEnumeration {
            try! coordinator.escrow(key(0xB1), account: "project")
        }

        let report = coordinator.prepare()

        #expect(report.failures.isEmpty)
        #expect(coordinator.isVerified("project"))
        #expect(fake.values(service: legacyService, account: "project") == [key(0xB1)])
        #expect(fake.values(service: currentService, account: "project") == [key(0xB1)])
        let recovered = try coordinator.recover(account: "project")
        #expect(recovered == fake.values(service: legacyService, account: "project").first)
    }

    @Test func verificationFailureClearsPreviouslyVerifiedMark() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0xC0)], service: legacyService, account: "project")
        fake.set([key(0xC0)], service: currentService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)
        #expect(coordinator.prepare().failures.isEmpty)
        #expect(coordinator.isVerified("project"))

        fake.ignoreReplace(service: currentService, account: "project")
        #expect(throws: HydrangeaProjectKeyServiceMigration.Failure.verification(
            service: currentService, account: "project"))
        {
            try coordinator.escrow(key(0xC1), account: "project")
        }

        #expect(coordinator.isVerified("project") == false)
        #expect(fake.values(service: currentService, account: "project") == [key(0xC0)])
        #expect(try coordinator.recover(account: "project") == key(0xC1))
    }

    @Test func rollbackLegacyWriteIsReconciledOnReactivation() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0xA0)], service: legacyService, account: "project")
        fake.set([key(0xA0)], service: currentService, account: "project")
        let coordinator = makeMigrationCoordinator(fake)
        #expect(coordinator.prepare().failures.isEmpty)

        fake.failReplace(service: currentService, account: "project")
        #expect(throws: ProjectKeyMigrationStore.TestError.self) {
            try coordinator.escrow(key(0xA1), account: "project")
        }
        #expect(fake.values(service: legacyService, account: "project") == [key(0xA1)])
        #expect(fake.values(service: currentService, account: "project") == [key(0xA0)])
        #expect(coordinator.isVerified("project") == false)

        fake.allowReplace(service: currentService, account: "project")
        #expect(coordinator.prepare(activated: true).failures.isEmpty)
        #expect(fake.values(service: legacyService, account: "project") == [key(0xA1)])
        #expect(fake.values(service: currentService, account: "project") == [key(0xA1)])
        #expect(try coordinator.recover(account: "project") == key(0xA1))
    }

    /// Runbook §9.2: the switch was up, then down for a while (the legacy item advanced alone),
    /// then up again. Re-raising must re-copy and re-verify rather than trust the earlier mark —
    /// across launches (a fresh coordinator) and within one coordinator alike.
    @Test func reraisingAfterADarkPeriodRecopiesTheAdvancedLegacyItem() throws {
        let fake = ProjectKeyMigrationStore()
        fake.set([key(0xB0)], service: legacyService, account: "project")

        // Launch 1, switch up: copied and verified.
        let first = makeMigrationCoordinator(fake)
        #expect(first.prepare(activated: true).failures.isEmpty)
        #expect(first.isVerified("project"))
        #expect(fake.values(service: currentService, account: "project") == [key(0xB0)])

        // Within that same coordinator, a dark write leaves the current copy stale and drops the
        // mark, so an activated read falls back to legacy instead of the stale copy.
        try first.escrow(key(0xB1), account: "project", activated: false)
        #expect(first.isVerified("project") == false)
        #expect(try first.recover(account: "project", activated: true) == key(0xB1))

        // Launch 2, switch down: legacy advances again; the current service is never touched.
        let dark = makeMigrationCoordinator(fake)
        try dark.escrow(key(0xB2), account: "project", activated: false)
        #expect(try dark.recover(account: "project", activated: false) == key(0xB2))
        #expect(fake.values(service: currentService, account: "project") == [key(0xB0)])

        // Launch 3, switch up again: nothing is trusted before preparation, and preparation
        // re-copies the advanced legacy bytes over the stale current item, then re-verifies.
        let reraised = makeMigrationCoordinator(fake)
        #expect(reraised.isVerified("project") == false)
        #expect(try reraised.recover(account: "project", activated: true) == key(0xB2))
        #expect(reraised.prepare(activated: true).failures.isEmpty)
        #expect(reraised.isVerified("project"))
        #expect(fake.values(service: currentService, account: "project") == [key(0xB2)])
        #expect(fake.values(service: legacyService, account: "project") == [key(0xB2)])
        #expect(try reraised.recover(account: "project", activated: true) == key(0xB2))
    }

    private var legacyService: String { "nucleic.carbon.projectKey" }
    private var currentService: String { "nucleic.hydrangea.projectKey" }

    private func key(_ byte: UInt8) -> Data {
        Data(repeating: byte, count: 32)
    }

    private func makeMigrationCoordinator(_ fake: ProjectKeyMigrationStore)
        -> HydrangeaProjectKeyServiceMigration.Coordinator
    {
        HydrangeaProjectKeyServiceMigration.Coordinator(
            legacyService: legacyService,
            currentService: currentService,
            store: fake.store)
    }
}

private final class ProjectKeyMigrationStore {
    enum TestError: Error {
        case injected
    }

    struct Operation: Equatable {
        enum Kind: Equatable {
            case read
            case replace
        }

        let kind: Kind
        let service: String
        let account: String?
    }

    private var items: [String: [String: [Data]]] = [:]
    private var operations: [Operation] = []
    private var failedReplaces: Set<String> = []
    private var ignoredReplaces: Set<String> = []
    private var afterEnumeration: (() -> Void)?

    var store: HydrangeaProjectKeyServiceMigration.Store {
        HydrangeaProjectKeyServiceMigration.Store(
            read: { [self] service, account in
                operations.append(Operation(kind: .read, service: service, account: account))
                let accounts = items[service] ?? [:]
                let result: [HydrangeaProjectKeyServiceMigration.Item]
                if let account {
                    result = (accounts[account] ?? []).map {
                        HydrangeaProjectKeyServiceMigration.Item(account: account, data: $0)
                    }
                } else {
                    result = accounts.flatMap { account, values in
                        values.map {
                            HydrangeaProjectKeyServiceMigration.Item(account: account, data: $0)
                        }
                    }
                }
                if account == nil, let action = afterEnumeration {
                    afterEnumeration = nil
                    action()
                }
                return result
            },
            replace: { [self] service, account, data in
                operations.append(Operation(kind: .replace, service: service, account: account))
                let target = Self.target(service: service, account: account)
                if failedReplaces.contains(target) { throw TestError.injected }
                guard !ignoredReplaces.contains(target) else { return }
                var accounts = items[service] ?? [:]
                accounts[account] = [data]
                items[service] = accounts
            })
    }

    func set(_ values: [Data], service: String, account: String) {
        var accounts = items[service] ?? [:]
        accounts[account] = values
        items[service] = accounts
    }

    func values(service: String, account: String) -> [Data] {
        items[service]?[account] ?? []
    }

    func failReplace(service: String, account: String) {
        failedReplaces.insert(Self.target(service: service, account: account))
    }

    func allowReplace(service: String, account: String) {
        failedReplaces.remove(Self.target(service: service, account: account))
    }

    func ignoreReplace(service: String, account: String) {
        ignoredReplaces.insert(Self.target(service: service, account: account))
    }

    func afterNextEnumeration(_ action: @escaping () -> Void) {
        afterEnumeration = action
    }

    func replaceOperations() -> [Operation] {
        operations.filter { $0.kind == .replace }
    }

    func readOperations() -> [Operation] {
        operations.filter { $0.kind == .read }
    }

    func servicesReadOrWritten() -> Set<String> {
        Set(operations.map(\.service))
    }

    private static func target(service: String, account: String) -> String {
        service + "\u{0}" + account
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

// MARK: - blobID hex formatting (Canary 1040)

extension HydrangeaCryptoTests {
    /// The table-driven `blobID` must spell every digest exactly as the old per-byte
    /// `String(format: "%02x")` did: known SHA-256 vectors (digests with `0x0_` bytes included,
    /// which a dropped zero pad would shorten), the frozen sealed-blob vectors, and a sweep whose
    /// every id round-trips through the old formatter byte for byte.
    @Test func blobIDHexMatchesTheOldPerByteFormatting() throws {
        #expect(
            HydrangeaCrypto.blobID(Data())
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // Contains 0x03 and 0x00 bytes: both nibbles of each must be written.
        #expect(
            HydrangeaCrypto.blobID(Data("abc".utf8))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(
            HydrangeaCrypto.blobID(Data("The quick brown fox jumps over the lazy dog".utf8))
                == "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592")
        #expect(
            HydrangeaCrypto.blobID(try Self.bytes(hex: HydrangeaFrozenVectors.vector1BlobHex))
                == HydrangeaFrozenVectors.vector1ID)
        #expect(
            HydrangeaCrypto.blobID(try Self.bytes(hex: HydrangeaFrozenVectors.emptyBlobHex))
                == HydrangeaFrozenVectors.emptyID)

        let lowercaseHex = Set("0123456789abcdef")
        for length in 0..<300 {
            let blob = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ length) })
            let id = HydrangeaCrypto.blobID(blob)
            #expect(id.utf8.count == 64, "length \(length)")
            #expect(id.allSatisfy { lowercaseHex.contains($0) }, "length \(length)")
            // The old spelling of the very digest this id names.
            let old = try Self.bytes(hex: id).map { String(format: "%02x", $0) }.joined()
            #expect(id == old, "length \(length)")
        }
    }

    private struct BadHex: Error {}

    private static func bytes(hex: String) throws -> Data {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { throw BadHex() }
        func nibble(_ c: UInt8) throws -> UInt8 {
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
            default: throw BadHex()
            }
        }
        var out = Data(capacity: digits.count / 2)
        var index = 0
        while index < digits.count {
            out.append(try nibble(digits[index]) << 4 | nibble(digits[index + 1]))
            index += 2
        }
        return out
    }
}
