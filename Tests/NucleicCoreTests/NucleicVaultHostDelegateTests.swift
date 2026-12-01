import Foundation
import GRDB
import HydrangeaMesh
import HydrangeaProtocol
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

/// The app's half of the node's credential vault (vault plan §6.1.5 W5): `NucleicVaultHostDelegate`
/// exercised through `HydrangeaVaultHostDelegate`, the way the node calls it.
///
/// The key tests read the device sealing key through `CredentialProvider`, as the manifest does. On
/// a signed build that is the Keychain; on an ad-hoc build it is the 0600 fallback files the
/// Keychain access layer uses (see `HydrangeaSecretStoreIntegrationTests`), so none of this needs
/// the data-protection entitlement. The store test uses a service of its own
/// (`hydrangea.vault.tests.<uuid>`) and removes what it wrote: it never touches the real
/// `hydrangea.vault` service or a real vault account.
@MainActor
@Suite(
    "Nucleic vault host delegate", .serialized, .isolatedContainerSettings)
struct NucleicVaultHostDelegateTests {
    nonisolated private static let deviceID = "MAC-VAULT-DELEGATE"

    /// A delegate whose audit publisher records what it was handed.
    private func recordingDelegate(
        deviceID: String = NucleicVaultHostDelegateTests.deviceID,
        accepts: Bool = true
    ) -> (NucleicVaultHostDelegate, PublishedAuditRecorder) {
        let recorder = PublishedAuditRecorder()
        let delegate = NucleicVaultHostDelegate(deviceID: deviceID, publishAudit: { payload in
            await recorder.record(payload)
            return accepts
        })
        return (delegate, recorder)
    }

    // MARK: Sealing key and open

    @Test("the key it reports is the device sealing key the credential manifest advertises")
    func keyIsTheManifestKey() async {
        let (delegate, _) = recordingDelegate()
        let key = await delegate.vaultSealingPublicKey()

        #expect(key?.count == 32)
        #expect(key == CredentialProvider(deviceID: Self.deviceID).sealingPublicKey)
        // Whatever the provenance stamp is, it is the same key.
        let other = NucleicVaultHostDelegate(deviceID: "another-stamp", publishAudit: { _ in false })
        #expect(await other.vaultSealingPublicKey() == key)
        #expect(await delegate.vaultSealingPublicKey() == key)
    }

    // The failure mode itself (`DeviceSealingKeyStore.loadOrCreate` returning a fresh key it could
    // not save) is not reachable from a fixture: the store is private to `CredentialProvider` and
    // reads the process's one `SecretStores.default`. What that failure looks like to the delegate
    // is a reader whose answers differ from read to read, so the agreement check is tested through
    // an injected reader that does exactly that.

    @Test("a key that changes between two reads is not reported: the vault stays off")
    func anUnstableKeyIsNotReported() async {
        let reads = SealingKeyReads {
            Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        }
        let delegate = NucleicVaultHostDelegate(
            deviceID: Self.deviceID, sealingKeyReader: { reads.next() }, publishAudit: { _ in false })

        #expect(await delegate.vaultSealingPublicKey() == nil)
        #expect(reads.count == 2)
    }

    @Test("a key that agrees on both reads is reported, and only a stable one")
    func aStableKeyIsReported() async {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let stable = NucleicVaultHostDelegate(
            deviceID: Self.deviceID, sealingKeyReader: { key }, publishAudit: { _ in false })
        #expect(await stable.vaultSealingPublicKey() == key)

        // Stable from the second read on is still unstable: the first read is the one that differs.
        let other = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let reads = SealingKeyReads(sequence: [other, key, key])
        let late = NucleicVaultHostDelegate(
            deviceID: Self.deviceID, sealingKeyReader: { reads.next() }, publishAudit: { _ in false })
        #expect(await late.vaultSealingPublicKey() == nil)
    }

    @Test("no key at all is nil, as is a key that is empty on one read")
    func noKeyIsNil() async {
        let none = NucleicVaultHostDelegate(
            deviceID: Self.deviceID, sealingKeyReader: { Data() }, publishAudit: { _ in false })
        #expect(await none.vaultSealingPublicKey() == nil)

        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let reads = SealingKeyReads(sequence: [key, Data()])
        let flaky = NucleicVaultHostDelegate(
            deviceID: Self.deviceID, sealingKeyReader: { reads.next() }, publishAudit: { _ in false })
        #expect(await flaky.vaultSealingPublicKey() == nil)
    }

    @Test("a box sealed to that key opens, with the additional data it was sealed under")
    func aSealedBoxOpens() async throws {
        let (delegate, _) = recordingDelegate()
        let key = try #require(await delegate.vaultSealingPublicKey())
        let aad = Data("vault-entry/0b5e3c2a-7d41-4f6e-9a10-000000000001".utf8)
        let plaintext = Data("fixture-record-bytes".utf8)
        let box = try SealedCredentialBox.seal(plaintext, to: key, additionalData: aad)

        #expect(await delegate.vaultOpen(box, additionalData: aad) == plaintext)
    }

    @Test("a box that does not open yields nil: wrong additional data, wrong key, tampering, garbage")
    func aBoxThatDoesNotOpenIsNil() async throws {
        let (delegate, _) = recordingDelegate()
        let key = try #require(await delegate.vaultSealingPublicKey())
        let aad = Data("vault-entry/a".utf8)
        let box = try SealedCredentialBox.seal(Data("secret".utf8), to: key, additionalData: aad)

        #expect(await delegate.vaultOpen(box, additionalData: Data("vault-entry/b".utf8)) == nil)
        #expect(await delegate.vaultOpen(box, additionalData: Data()) == nil)

        let someoneElse = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let elsewhere = try SealedCredentialBox.seal(
            Data("secret".utf8), to: someoneElse, additionalData: aad)
        #expect(await delegate.vaultOpen(elsewhere, additionalData: aad) == nil)

        var flipped = box.ciphertext
        flipped[flipped.index(before: flipped.endIndex)] ^= 0x01
        let tampered = SealedCredentialBox(
            ephemeralPublicKey: box.ephemeralPublicKey, ciphertext: flipped)
        #expect(await delegate.vaultOpen(tampered, additionalData: aad) == nil)

        let garbage = SealedCredentialBox(ephemeralPublicKey: Data(), ciphertext: Data())
        #expect(await delegate.vaultOpen(garbage, additionalData: aad) == nil)
    }

    // MARK: Store

    @Test("the store it hands the node is the package's default store, enumerable, under the vault rule")
    func theStoreIsTheDefaultStore() throws {
        let (delegate, _) = recordingDelegate()
        let store = try #require(delegate.vaultSecretStore())

        // Same medium as `SecretStores.default`: what one writes, the other reads.
        let service = "hydrangea.vault.tests.\(UUID().uuidString.lowercased())"
        let account = "hydrangea.vault.entry.\(UUID().uuidString.lowercased())"
        let value = Data("vault-delegate-sentinel".utf8)
        defer { _ = SecretStores.default.removeSecret(service: service, account: account) }

        #expect(store.secretPresence(service: service, account: account) == .absent)
        #expect(store.writeSecret(service: service, account: account, data: value) == .success)
        #expect(SecretStores.default.readSecret(service: service, account: account) == .present(value))
        #expect(store.secretPresence(service: service, account: account) == .present)
        #expect(
            store.listAccounts(service: service, accountPrefix: "hydrangea.vault.entry.")
                == .success([account]))
        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.secretPresence(service: service, account: account) == .absent)
    }

    @Test("a Mac keeps recently-deleted copies")
    func aMacKeepsRecentlyDeleted() {
        let (delegate, _) = recordingDelegate()
        #expect(delegate.vaultKeepsRecentlyDeleted())
    }

    // MARK: Audit

    @Test("vaultPublishAudit hands the payload to the publisher and returns its answer")
    func auditGoesToThePublisher() async {
        let (accepting, acceptedRecorder) = recordingDelegate(accepts: true)
        let payload = Data("audit-payload".utf8)
        #expect(await accepting.vaultPublishAudit(payload))
        #expect(await acceptedRecorder.payloads == [payload])

        let (declining, declinedRecorder) = recordingDelegate(accepts: false)
        #expect(await declining.vaultPublishAudit(payload) == false)
        #expect(await declinedRecorder.payloads == [payload])
    }

    @Test("the app's delegate publishes one cast on vault.audit, typed, as this host")
    func auditIsPublishedOnTheCastChannel() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        fixture.store.syncHostID = "MAC-AUDIT-ORIGIN"
        let delegate = NucleicVaultHostDelegate(deviceID: "MAC-AUDIT-ORIGIN", store: fixture.store)
        let payload = Data(#"{"seq":1}"#.utf8)

        #expect(await delegate.vaultPublishAudit(payload))

        let casts = try await fixture.database.castsAfter(
            origin: "MAC-AUDIT-ORIGIN", channel: MeshCastChannel.vaultAudit, afterSeq: 0)
        #expect(casts.count == 1)
        #expect(casts.first?.typeID == VaultAuditEvent.typeID)
        #expect(casts.first?.payload == payload)
        #expect(MeshCastChannel.vaultAudit == "vault.audit")
        #expect(VaultAuditEvent.typeID == "hydrangea.vault.audit.v1")
    }

    @Test("a payload over the channel's cap is not published, and the answer says so")
    func anOversizePayloadIsNotPublished() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        fixture.store.syncHostID = "MAC-AUDIT-CAP"
        let delegate = NucleicVaultHostDelegate(deviceID: "MAC-AUDIT-CAP", store: fixture.store)
        let cap = CastChannelRegistry.policy(for: MeshCastChannel.vaultAudit).maxPayloadBytes

        #expect(await delegate.vaultPublishAudit(Data(repeating: 0x41, count: cap + 1)) == false)
        let casts = try await fixture.database.castsAfter(
            origin: "MAC-AUDIT-CAP", channel: MeshCastChannel.vaultAudit, afterSeq: 0)
        #expect(casts.isEmpty)
    }

    @Test("a cast table that fails the write is reported as not published")
    func aFailedStoreWriteIsNotReportedAsPublished() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        fixture.store.syncHostID = "MAC-AUDIT-FAIL"
        let delegate = NucleicVaultHostDelegate(deviceID: "MAC-AUDIT-FAIL", store: fixture.store)
        let payload = Data(#"{"seq":1}"#.utf8)

        // The cast table refuses every insert, as a full disk or a locked database would.
        try await fixture.database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER refuse_vault_audit_cast
                BEFORE INSERT ON cast_event
                BEGIN SELECT RAISE(ABORT, 'cast table refused'); END;
                """)
        }
        #expect(await delegate.vaultPublishAudit(payload) == false)
        var casts = try await fixture.database.castsAfter(
            origin: "MAC-AUDIT-FAIL", channel: MeshCastChannel.vaultAudit, afterSeq: 0)
        #expect(casts.isEmpty)

        // The same payload, once the store works again, is stored and reported as stored: the
        // answer follows the store, not the delegate's mood.
        try await fixture.database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER refuse_vault_audit_cast")
        }
        #expect(await delegate.vaultPublishAudit(payload))
        casts = try await fixture.database.castsAfter(
            origin: "MAC-AUDIT-FAIL", channel: MeshCastChannel.vaultAudit, afterSeq: 0)
        #expect(casts.count == 1)
    }

    // MARK: Which configurations get a delegate

    @Test("a cockpit Mac builds the vault delegate; a runner configuration builds none")
    func aRunnerBuildsNoVaultDelegate() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        store.syncHostID = "MAC-WHICH"
        #expect(store.runnerCredentialVault == nil)

        let cockpit = try #require(NucleicVaultHostDelegate.forHost(store))
        #expect(cockpit.deviceID == "MAC-WHICH")
        #expect(cockpit.vaultKeepsRecentlyDeleted())

        // A throwaway keypair, as the credential-mesh suites use: the vault is only a marker here,
        // so nothing is minted into this machine's secret store.
        let home = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-vault-delegate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        store.runnerCredentialVault = RunnerCredentialVault(
            home: home,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)

        #expect(NucleicVaultHostDelegate.forHost(store) == nil)

        store.runnerCredentialVault = nil
        #expect(NucleicVaultHostDelegate.forHost(store) != nil)
    }
}

/// A sealing-key reader that answers from a script or a generator and counts its reads.
private final class SealingKeyReads: @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: [Data]
    private let generator: (@Sendable () -> Data)?
    private var reads = 0

    init(_ generator: @escaping @Sendable () -> Data) {
        self.sequence = []
        self.generator = generator
    }

    init(sequence: [Data]) {
        self.sequence = sequence
        self.generator = nil
    }

    var count: Int { lock.withLock { reads } }

    func next() -> Data {
        lock.withLock {
            reads += 1
            if let generator { return generator() }
            return sequence.isEmpty ? Data() : sequence.removeFirst()
        }
    }
}

/// Records the audit payloads a delegate published.
private actor PublishedAuditRecorder {
    private(set) var payloads: [Data] = []

    func record(_ payload: Data) { payloads.append(payload) }
}
