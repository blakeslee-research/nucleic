import Foundation
import HydrangeaMesh
import HydrangeaProtocol

/// The host's half of the credential vault (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md
/// §6.1.4, §8 item 11; public SDK surface approved by the owner as V2-D11).
///
/// The node runs replication itself (`VaultReplicator`); the host supplies only what the node
/// cannot know: where entries are stored, the sealing key this device advertises, how to open a box
/// sealed to it, where audit events are published, and whether deleted entries are kept for 30
/// days. A vault secret never reaches `HydrangeaCredentialDelegate`: every `vault-entry/` kind is
/// routed to the replicator inside the node.
public protocol HydrangeaVaultHostDelegate: Sendable {
    /// The store for entries and `hydrangea.vault.local.*` items. nil: the node's own rooted
    /// persistence store (the internal `HydrangeaRootedFileSecretStore` under the persistence root,
    /// which `hydrangead` uses). With neither, the vault stays off.
    func vaultSecretStore() -> (any EnumerableSecretStore)?
    /// This device's credential-sealing public key: exactly the key its `credentialManifest` and
    /// `credentialNeeded` advertise. nil: the vault stays off and the bit is not advertised.
    func vaultSealingPublicKey() async -> Data?
    /// Opens a box sealed to that key, with `additionalData`. nil on any failure. Never logs the
    /// plaintext.
    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data?
    /// Hands one `vault.audit` cast to this host. true: the host has taken the event, by publishing
    /// it, or by holding it by design (`hydrangead` has no cast store and keeps its audit in its local
    /// chain and log, V2-D2). false: it could not take it now (on a Mac, no cast store yet, or the
    /// publish failed); the node keeps the signed event and offers it again, before newer ones.
    func vaultPublishAudit(_ payload: Data) async -> Bool
    /// true on a Mac (V2-D6), false on `hydrangead`.
    func vaultKeepsRecentlyDeleted() -> Bool
}
