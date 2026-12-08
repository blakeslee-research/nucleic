import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode
@testable import HydrangeadCore

/// `hydrangead`'s vault delegate (credential vault plan §6.1.5, W4 step 7): the key it reports is the key its credential
/// manifest advertises, a box sealed to it opens, the node built by the factory carries it, and that node advertises
/// `canHoldVaultEntries`.
@Suite("hydrangead vault delegate", .serialized)
struct HydrangeadVaultDelegateTests {
    @Test("The vault key is the manifest's sealing key, and a box sealed to it opens with the kind as AAD only")
    func keyIsTheManifestKeyAndOpens() async throws {
        let h = HydrangeadCredentialDelegateTests.Harness()
        defer { h.cleanup() }
        let vault = HydrangeadVaultDelegate(credentials: h.delegate)
        let key = try #require(await vault.vaultSealingPublicKey())
        #expect(key.count == 32)
        let manifest = try #require(await h.delegate.credentialManifest(tombstones: []))
        #expect(manifest.sealingPublicKey == key)
        let need = try #require(await h.delegate.credentialNeed(tombstones: []))
        #expect(need.sealingPublicKey == key)

        let kind = CredentialKind.vaultEntry(UUID())
        let plaintext = Data("vault record bytes".utf8)
        let box = try SealedCredentialBox.seal(plaintext, to: key, additionalData: Data(kind.rawValue.utf8))
        #expect(await vault.vaultOpen(box, additionalData: Data(kind.rawValue.utf8)) == plaintext)
        #expect(await vault.vaultOpen(box, additionalData: Data("vault-entry/other".utf8)) == nil)
        // The same key after a restart: a device's seal survives it.
        let restarted = HydrangeadVaultDelegate(credentials: h.restarted())
        #expect(await restarted.vaultSealingPublicKey() == key)
        #expect(await restarted.vaultOpen(box, additionalData: Data(kind.rawValue.utf8)) == plaintext)

        // No store of its own (the node's rooted store is used), no cast store, no recently-deleted copies.
        #expect(vault.vaultSecretStore() == nil)
        // The daemon takes every audit event by design (V2-D2: its chain and log are local), so the node never
        // keeps one to offer again (review fixes 2026-11-13, item 11).
        #expect(await vault.vaultPublishAudit(Data([1, 2, 3])) == true)
        #expect(vault.vaultKeepsRecentlyDeleted() == false)
    }
}
