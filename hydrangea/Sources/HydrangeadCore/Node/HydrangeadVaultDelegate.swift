import Foundation
import HydrangeaMesh
import HydrangeaNode
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// `hydrangead`'s half of the credential vault (credential vault plan §6.1.5, W4 step 7).
///
/// - **Store.** None of its own: nil, so the node keeps entries in its rooted persistence store,
///   the 0600 files under `<state>/node/hydrangea/secrets/`, beside every other daemon secret.
/// - **Sealing key.** The daemon's credential sealing key, read through
///   ``HydrangeadCredentialDelegate``: exactly the key its credential manifest and need advertise,
///   so a Mac seals vault records and provider logins to the same key.
/// - **Audit.** The daemon has no cast store (V2-D2): its audit is its local chain and its log,
///   which the node writes for every event, so `vaultPublishAudit` publishes nothing and answers
///   true (see the method).
/// - **Recently deleted.** Not kept: a daemon deletes outright (V2-D6, V2-D10 are Mac rules).
struct HydrangeadVaultDelegate: HydrangeaVaultHostDelegate {
    let credentials: HydrangeadCredentialDelegate

    func vaultSecretStore() -> (any EnumerableSecretStore)? { nil }

    func vaultSealingPublicKey() async -> Data? {
        await credentials.sealingPublicKey()
    }

    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data? {
        await credentials.vaultOpen(box, additionalData: additionalData)
    }

    /// true: under V2-D2 a `hydrangead` has no cast store, and its audit is its local chain (the
    /// saved head) and its log, which the node writes for every event it takes. V2 does not
    /// replicate a daemon's audit, so there is nothing to publish and nothing has failed; answering
    /// false would make the node keep and re-offer every event forever.
    func vaultPublishAudit(_ payload: Data) async -> Bool { true }

    func vaultKeepsRecentlyDeleted() -> Bool { false }
}

extension HydrangeadCredentialDelegate {
    /// Opens a vault record's box with the sealing key. On the actor, because the key is
    /// actor-isolated state; nil on any failure, and nothing about the box or its contents is logged.
    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) -> Data? {
        guard let key = sealingPrivateKey() else { return nil }
        return try? box.open(with: key, additionalData: additionalData)
    }
}
