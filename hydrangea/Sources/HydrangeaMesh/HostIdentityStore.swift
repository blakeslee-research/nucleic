import Foundation
import HydrangeaProtocol

/// Persists the host's long-term `DeviceIdentity` (SYNC §4.1) in the platform secret store —
/// the data-protection Keychain on macOS (see ``KeychainOwnedAccess``), the 0600-file store on
/// a Linux runner (part of the runner's checkpointed state, CLOUD_RUNTIME §3.5). Generated
/// once and reused, so paired devices keep recognizing this host across launches/restarts.
public enum HostIdentityStore {
    public static let account = "com.nucleic.host.identity"

    public enum Error: Swift.Error, Sendable, Equatable {
        case absent
        case readFailed(SecretStoreFailure)
        case invalidMaterial
        case removeFailed(SecretStoreFailure)
    }

    /// Serving never creates an identity. The persistence coordinator is the sole generator and
    /// enables this injected store only after exact legacy/node reconciliation has completed.
    public static func load(from store: any VerifiedSecretStore) throws -> DeviceIdentity {
        switch store.readSecret(service: nil, account: account) {
        case .present(let data):
            do { return try DeviceIdentity(importingRaw: data) }
            catch { throw Error.invalidMaterial }
        case .absent:
            throw Error.absent
        case .failure(let failure):
            throw Error.readFailed(failure)
        }
    }

    /// Reset is explicit about its injected medium and reports denial. Generation remains owned by
    /// the next coordinator preparation, after both logical stores verify absence.
    public static func reset(in store: any VerifiedSecretStore) throws {
        switch store.removeSecret(service: nil, account: account) {
        case .success:
            return
        case .failure(let failure):
            throw Error.removeFailed(failure)
        }
    }
}
