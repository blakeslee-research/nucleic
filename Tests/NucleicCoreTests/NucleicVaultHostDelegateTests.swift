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

    // The failure mode itself (`DeviceSealingKeyStore.loadOrCreate` returning a fresh key it could
    // not save) is not reachable from a fixture: the store is private to `CredentialProvider` and
    // reads the process's one `SecretStores.default`. What that failure looks like to the delegate
    // is a reader whose answers differ from read to read, so the agreement check is tested through
    // an injected reader that does exactly that.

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

    // MARK: Audit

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

/// Records the audit payloads a delegate published.
private actor PublishedAuditRecorder {
    private(set) var payloads: [Data] = []

    func record(_ payload: Data) { payloads.append(payload) }
}
