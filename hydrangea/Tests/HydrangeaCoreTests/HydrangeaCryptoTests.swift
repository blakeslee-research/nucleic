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

    @Test func roundTrip() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let plaintext = Data((0..<4096).map { UInt8($0 % 251) })
        let sealed = try crypto.seal(plaintext)
        #expect(try crypto.open(sealed.ciphertext) == plaintext)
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

    /// The frozen cross-platform vector (spec §16): fixed key + fixed plaintext ⇒ exact blob
    /// bytes and ID, identical on Darwin (CryptoKit) and Linux (swift-crypto). If this test
    /// ever needs a new expectation, that is a **wire-breaking event**, not a test update.
    @Test func frozenVector() throws {
        let crypto = HydrangeaCrypto(projectKey: fixedKey())
        let sealed = try crypto.seal(Data("nucleic carbon vector 1".utf8))
        #expect(hex(sealed.ciphertext) == HydrangeaFrozenVectors.vector1BlobHex)
        #expect(sealed.id == HydrangeaFrozenVectors.vector1ID)
    }

    // MARK: - Sealed-blob envelope (SDK design §7.1)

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

    // MARK: - Project-key Keychain service migration (SDK design §7.1)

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

    func afterNextEnumeration(_ action: @escaping () -> Void) {
        afterEnumeration = action
    }

    func replaceOperations() -> [Operation] {
        operations.filter { $0.kind == .replace }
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
}

// MARK: - blobID hex formatting (Canary 1040)

extension HydrangeaCryptoTests {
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
