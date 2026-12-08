import Foundation
import Testing

@testable import HydrangeaProtocol

/// Credential vault V2, part W1 (vault plan §6.1.4, §6.1.8): the `vault-entry/<uuid>` kind helpers, the manifest filter, the
/// `canHoldVaultEntries` bit on both capability structs (encoded only when true, after T3's `canEnforceGuests`) and on
/// `PeerWireObservation`, and the `vault.audit` channel policy and its admission helper. Shaped on `CanEnforceGuestsCodingTests`.
@Suite struct VaultWireTests {
    private static let id = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!

    // MARK: - Kind helpers

    /// Malformed suffixes give no id but are still vault kinds (row S2): the vault refuses them, and the transport filters
    /// them like any vault kind, so a malformed one never reaches a delegate or a peer without the bit.
    @Test(arguments: [
        "vault-entry/0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0",  // uppercase
        "vault-entry/0f1e2d3c-4b5a-6978-8796-A5b4c3d2e1f0",  // one uppercase character
        "vault-entry/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0x",  // an extra character
        "vault-entry/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0/",  // a trailing slash
        "vault-entry/ 0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0",  // a leading space
        "vault-entry/0f1e2d3c4b5a69788796a5b4c3d2e1f0",  // no hyphens
        "vault-entry/{0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0}",  // braces
        "vault-entry/not-a-uuid",
        "vault-entry/",  // empty
        "vault-entry//0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0",
    ])
    func malformedSuffixIsStillAVaultKindWithNoID(_ raw: String) {
        let kind = CredentialKind(rawValue: raw)
        #expect(kind.isVaultEntry)
        #expect(kind.vaultEntryID == nil)
    }

    // MARK: - Manifest filter

    @Test func removingVaultEntryKindsDropsOnlyVaultDescriptorsLeasesAndTombstones() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let vault = CredentialKind.vaultEntry(Self.id)
        let malformed = CredentialKind(rawValue: "vault-entry/NOT-CANONICAL")
        let manifest = CredentialManifest(
            records: [
                CredentialRecordDescriptor(kind: .claudeOAuth, updatedAt: now, provenanceDeviceID: "mac-a"),
                CredentialRecordDescriptor(kind: vault, updatedAt: now, provenanceDeviceID: "mac-a"),
                CredentialRecordDescriptor(kind: malformed, updatedAt: now, provenanceDeviceID: "mac-a"),
                CredentialRecordDescriptor(kind: .githubToken, updatedAt: now, provenanceDeviceID: "mac-b"),
            ],
            leases: [
                CredentialRefreshLease(
                    kind: .claudeOAuth, holderDeviceID: "mac-a", acquiredAt: now, expiresAt: now + 60),
                CredentialRefreshLease(kind: vault, holderDeviceID: "mac-a", acquiredAt: now, expiresAt: now + 60),
            ],
            sealingPublicKey: Data(repeating: 7, count: 32),
            tombstones: [
                CredentialTombstone(kind: .codexAuth, deletedAt: now, originDeviceID: "mac-a"),
                CredentialTombstone(kind: vault, deletedAt: now, originDeviceID: "mac-a"),
            ],
            landedProjectKeyRevisions: ["mac-a": 4])
        let stripped = manifest.removingVaultEntryKinds()
        #expect(stripped.records.map(\.kind) == [.claudeOAuth, .githubToken])
        #expect(stripped.leases.map(\.kind) == [.claudeOAuth])
        #expect(stripped.tombstones.map(\.kind) == [.codexAuth])
        #expect(stripped.sealingPublicKey == manifest.sealingPublicKey)
        #expect(stripped.landedProjectKeyRevisions == ["mac-a": 4])
        // A manifest with no vault kind comes back equal, byte for byte on the wire.
        #expect(stripped.removingVaultEntryKinds() == stripped)
        #expect(
            try CBOREncoder().encode(stripped.removingVaultEntryKinds()) == (try CBOREncoder().encode(stripped)))
        let empty = CredentialManifest()
        #expect(empty.removingVaultEntryKinds() == empty)
    }

    // MARK: - Capability bit

    // MARK: - Observation

    // MARK: - Channel

    @Test func vaultAdmitsGatesOnlyVaultAudit() {
        for isGuest in [false, true] {
            for holds in [false, true] {
                // Every other channel passes whatever the recipient: the scope test and T3's guest rule decide those.
                for channel in [
                    MeshCastChannel.activity, MeshCastChannel.messages, MeshCastChannel.runnerPresence,
                    MeshCastChannel.composerTyping, "some.future.channel", "vault.audit.v2", "Vault.audit",
                ] {
                    #expect(CastChannelRegistry.vaultAdmits(channel: channel, isGuest: isGuest, holdsVaultEntries: holds))
                }
                // `vault.audit`: a member with the bit only.
                #expect(
                    CastChannelRegistry.vaultAdmits(
                        channel: MeshCastChannel.vaultAudit, isGuest: isGuest, holdsVaultEntries: holds)
                        == (!isGuest && holds))
            }
        }
    }
}
