import Foundation
import Testing

@testable import HydrangeaProtocol

/// Credential vault V2, part W1 (vault plan §6.1.4, §6.1.8): the `vault-entry/<uuid>` kind helpers, the manifest filter, the
/// `canHoldVaultEntries` bit on both capability structs (encoded only when true, after T3's `canEnforceGuests`) and on
/// `PeerWireObservation`, and the `vault.audit` channel policy and its admission helper. Shaped on `CanEnforceGuestsCodingTests`.
@Suite struct VaultWireTests {
    private static let key = "canHoldVaultEntries"
    private static let id = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!
    private static let lower = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"

    private static func mapKeys(_ data: Data) throws -> [String] {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return [] }
        return pairs.compactMap { pair in
            if case .text(let key) = pair.0 { return key }
            return nil
        }
    }

    private static func removingKey(_ key: String, from data: Data) throws -> Data {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return data }
        return Data(CBORValue.map(pairs.filter { $0.0 != .text(key) }).serialized())
    }

    // MARK: - Kind helpers

    @Test func vaultEntryKindIsThePrefixAndTheLowercaseUUID() {
        let kind = CredentialKind.vaultEntry(Self.id)
        #expect(CredentialKind.vaultEntryPrefix == "vault-entry/")
        #expect(kind.rawValue == "vault-entry/" + Self.lower)
        #expect(kind.isVaultEntry)
        #expect(kind.vaultEntryID == Self.id)
        // A round trip through the wire keeps the raw string, so the id survives.
        let decoded = try? CBORDecoder().decode(CredentialKind.self, from: CBOREncoder().encode(kind))
        #expect(decoded?.vaultEntryID == Self.id)
    }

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

    @Test(arguments: [
        "claude-oauth", "github-token", "hydrangea-project-key-bundle", "vault-entry", "Vault-entry/x",
        "VAULT-ENTRY/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", "xvault-entry/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0",
        "vault-entries/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", "",
    ])
    func otherKindsAreNotVaultKinds(_ raw: String) {
        let kind = CredentialKind(rawValue: raw)
        #expect(!kind.isVaultEntry)
        #expect(kind.vaultEntryID == nil)
    }

    @Test func everyExistingKindIsNotAVaultKind() {
        let existing: [CredentialKind] = [
            .claudeOAuth, .anthropicAPIKey, .codexAuth, .openAIAPIKey, .grokConfig, .grokAuth, .xaiAPIKey, .githubToken,
            .gitCredentialBundle, .hydrangeaProjectKeyBundle,
        ]
        for kind in existing { #expect(!kind.isVaultEntry) }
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

    @Test(arguments: HydrangeaWireDialect.allCases)
    func wireCapabilitiesEncodesTheBitOnlyWhenTrue(_ dialect: HydrangeaWireDialect) throws {
        let encoder = CBOREncoder(wireDialect: dialect)
        let off = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canHoldGuests: true, canEnforceGuests: true)
        let on = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canHoldGuests: true, canEnforceGuests: true, canHoldVaultEntries: true)
        let offBytes = try encoder.encode(off)
        let onBytes = try encoder.encode(on)

        #expect(try !Self.mapKeys(offBytes).contains(Self.key))
        #expect(try Self.mapKeys(onBytes).contains(Self.key))
        // Removing the key gives exactly the bytes of the false value: nothing else moved.
        #expect(try Self.removingKey(Self.key, from: onBytes) == offBytes)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes).canHoldVaultEntries)
        #expect(try !CBORDecoder().decode(WireCapabilities.self, from: offBytes).canHoldVaultEntries)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes) == on)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func wireClientCapabilitiesEncodesTheBitOnlyWhenTrue(_ dialect: HydrangeaWireDialect) throws {
        let encoder = CBOREncoder(wireDialect: dialect)
        let off = WireClientCapabilities(
            mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true, canEnforceGuests: true)
        let on = WireClientCapabilities(
            mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true, canEnforceGuests: true,
            canHoldVaultEntries: true)
        let offBytes = try encoder.encode(off)
        let onBytes = try encoder.encode(on)

        #expect(try !Self.mapKeys(offBytes).contains(Self.key))
        #expect(try Self.mapKeys(onBytes).contains(Self.key))
        #expect(try Self.removingKey(Self.key, from: onBytes) == offBytes)
        #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: onBytes).canHoldVaultEntries)
        #expect(try !CBORDecoder().decode(WireClientCapabilities.self, from: offBytes).canHoldVaultEntries)
        #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: onBytes) == on)
    }

    /// The two bits are independent: either one alone round-trips without setting the other.
    @Test func vaultBitIsIndependentOfTheGuestBits() throws {
        let host = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [], canHoldVaultEntries: true)
        let decodedHost = try CBORDecoder().decode(WireCapabilities.self, from: CBOREncoder().encode(host))
        #expect(decodedHost.canHoldVaultEntries)
        #expect(!decodedHost.canEnforceGuests)
        #expect(!decodedHost.canHoldGuests)
        let client = WireClientCapabilities(canHoldVaultEntries: true)
        let decodedClient = try CBORDecoder().decode(WireClientCapabilities.self, from: CBOREncoder().encode(client))
        #expect(decodedClient.canHoldVaultEntries)
        #expect(!decodedClient.canEnforceGuests)
    }

    @Test func memberwiseDefaultIsFalse() {
        #expect(!WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []).canHoldVaultEntries)
        #expect(!WireClientCapabilities().canHoldVaultEntries)
    }

    /// A frame from a T3 build (`canEnforceGuests` set, no vault key) and one from before T2 decode false on both structs.
    @Test func olderFramesDecodeFalse() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let encoder = CBOREncoder(wireDialect: dialect)
            let hostT3 = try encoder.encode(WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canSyncRoster: true,
                canHoldGuests: true, canEnforceGuests: true))
            let hostPreT2 = try encoder.encode(WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canSyncRoster: true))
            let decodedHostT3 = try CBORDecoder().decode(WireCapabilities.self, from: hostT3)
            #expect(decodedHostT3.canEnforceGuests)
            #expect(!decodedHostT3.canHoldVaultEntries)
            #expect(try !CBORDecoder().decode(WireCapabilities.self, from: hostPreT2).canHoldVaultEntries)

            let clientT3 = try encoder.encode(WireClientCapabilities(
                mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true, canEnforceGuests: true))
            let decodedClientT3 = try CBORDecoder().decode(WireClientCapabilities.self, from: clientT3)
            #expect(decodedClientT3.canEnforceGuests)
            #expect(!decodedClientT3.canHoldVaultEntries)
            #expect(try !CBORDecoder().decode(
                WireClientCapabilities.self, from: encoder.encode(WireClientCapabilities())).canHoldVaultEntries)
        }
    }

    // MARK: - Observation

    @Test func observationRecordsTheBitLiveNotSticky() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var record = PeerWireObservation(observedAt: t0, lastAdvertisedCanHoldVaultEntries: true)
        #expect(record.lastAdvertisedCanHoldVaultEntries == true)
        // A later handshake without the bit clears it: live, not sticky.
        record.merge(PeerWireObservation(observedAt: t0 + 10, lastAdvertisedCanHoldVaultEntries: false))
        #expect(record.lastAdvertisedCanHoldVaultEntries == false)
        // An observation that did not record it keeps what is known.
        record.merge(PeerWireObservation(observedAt: t0 + 20))
        #expect(record.lastAdvertisedCanHoldVaultEntries == false)
        // A demonstrably older observation does not rewrite it.
        record.merge(PeerWireObservation(observedAt: t0 + 5, lastAdvertisedCanHoldVaultEntries: true))
        #expect(record.lastAdvertisedCanHoldVaultEntries == false)
        #expect(PeerWireObservation().lastAdvertisedCanHoldVaultEntries == nil)
    }

    @Test func observationCodingOmitsNilAndRoundTrips() throws {
        let absent = PeerWireObservation(observedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let absentJSON = try JSONEncoder().encode(absent)
        #expect(!String(decoding: absentJSON, as: UTF8.self).contains("lastAdvertisedCanHoldVaultEntries"))
        #expect(try JSONDecoder().decode(PeerWireObservation.self, from: absentJSON).lastAdvertisedCanHoldVaultEntries == nil)
        for value in [true, false] {
            let present = PeerWireObservation(lastAdvertisedCanHoldVaultEntries: value)
            let decoded = try JSONDecoder().decode(PeerWireObservation.self, from: JSONEncoder().encode(present))
            #expect(decoded == present)
            #expect(decoded.lastAdvertisedCanHoldVaultEntries == value)
        }
    }

    // MARK: - Channel

    @Test func vaultAuditPolicyIsAControlScopeStream() {
        #expect(MeshCastChannel.vaultAudit == "vault.audit")
        let policy = CastChannelRegistry.policy(for: MeshCastChannel.vaultAudit)
        #expect(policy == CastChannelPolicy(
            mode: .stream, minimumScope: .control, maxEvents: 20_000, maxAge: 90 * 24 * 3600, maxPayloadBytes: 4096))
        #expect(CastChannelRegistry.minimumScope(for: MeshCastChannel.vaultAudit) == .control)
    }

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
