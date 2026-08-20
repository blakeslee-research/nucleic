import Foundation

/// Platform-neutral persistence for Nucleic-owned secrets, keyed by an optional service plus an
/// account string with `Data` values (docs/WINDOWS_PORT.md §4.2). One backend per platform:
///
///   • macOS — ``KeychainSecretStore``, a thin adapter over `KeychainOwnedAccess` (the
///     data-protection Keychain with the ad-hoc-build file fallback and silent legacy-item
///     adoption). The identity dictionaries it builds are byte-identical to what the call
///     sites built before this seam existed, so every already-stored item keeps resolving.
///   • Linux — ``FileSecretStore`` over `LinuxSecretStore` (0600 files keyed by account).
///   • Windows — the DPAPI `CredentialStore` (docs/WINDOWS_PORT.md §4.2) once it lands;
///     until then Windows shares the file backend.
///
/// `service` is optional and its **absence is load-bearing**: most existing items were stored
/// with no `kSecAttrService` at all (their reverse-DNS `account` string is the whole key), and
/// the Keychain + file-fallback naming both distinguish "no service" from any literal value.
/// Substituting a default service would orphan every existing item — callers that never set
/// one must keep passing `nil`. The Linux/file backend keys by account alone (as it always
/// has); callers there guarantee account uniqueness by convention.
///
/// Deliberately no `list` yet: no caller enumerates secrets today, and the Keychain backend
/// would need a separate query shape for it — add it with its first consumer.
public protocol SecretStore: Sendable {
    /// The stored value, or `nil` when absent (or unreadable without user interaction —
    /// no backend is ever allowed to raise authorization UI).
    @available(*, deprecated, message: "Use status-bearing VerifiedSecretStore.readSecret")
    func get(service: String?, account: String) -> Data?
    /// Create or replace the value. Returns `false` when the backend failed to persist it.
    @discardableResult
    @available(*, deprecated, message: "Use status-bearing VerifiedSecretStore.writeSecret")
    func set(service: String?, account: String, data: Data) -> Bool
    /// Remove the Nucleic-owned value (legacy/foreign items are never touched).
    @available(*, deprecated, message: "Use status-bearing VerifiedSecretStore.removeSecret")
    func remove(service: String?, account: String)
}

/// The operation that failed in a status-bearing secret-store call.
public enum SecretStoreOperation: String, Sendable, Equatable {
    case read
    case write
    case remove
}

/// A backend failure that remains distinct from an absent secret. `code` is an `OSStatus` on
/// Darwin and the underlying Foundation/POSIX error code on file-backed platforms.
public struct SecretStoreFailure: Error, Sendable, Equatable {
    public let operation: SecretStoreOperation
    public let code: Int?
    public let message: String

    public init(operation: SecretStoreOperation, code: Int? = nil, message: String) {
        self.operation = operation
        self.code = code
        self.message = message
    }
}

public enum SecretStoreReadStatus: Sendable, Equatable {
    case present(Data)
    case absent
    case failure(SecretStoreFailure)
}

public enum SecretStoreMutationStatus: Sendable, Equatable {
    case success
    case failure(SecretStoreFailure)
}

/// Strict refinement used by persistence import. Unlike `SecretStore.get`, a failed read can never
/// be mistaken for absence, and every mutation reports whether the backing medium accepted it.
public protocol VerifiedSecretStore: SecretStore {
    func readSecret(service: String?, account: String) -> SecretStoreReadStatus
    func writeSecret(service: String?, account: String, data: Data) -> SecretStoreMutationStatus
    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus
}

/// A synchronous serving fence around a verified secret medium. Persistence import owns the
/// switch: callers see a status-bearing failure until reconciliation has read both media back.
public final class StartupGatedVerifiedSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let store: any VerifiedSecretStore
    private let lock = NSLock()
    private var enabled = false
    private var failureHandler: (@Sendable (SecretStoreFailure) -> Void)?

    public init(store: any VerifiedSecretStore) {
        self.store = store
    }

    public func enableServing() {
        lock.lock()
        enabled = true
        lock.unlock()
    }

    public func disableServing() {
        lock.lock()
        enabled = false
        lock.unlock()
    }

    public func isServingEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    public func setFailureHandler(
        _ handler: @escaping @Sendable (SecretStoreFailure) -> Void
    ) {
        lock.lock()
        failureHandler = handler
        lock.unlock()
    }

    public func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        guard isServingEnabled() else { return .failure(notPrepared(.read)) }
        let status = store.readSecret(service: service, account: account)
        if case .failure(let failure) = status { failClosed(failure) }
        return status
    }

    public func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        guard isServingEnabled() else { return .failure(notPrepared(.write)) }
        let status = store.writeSecret(service: service, account: account, data: data)
        if case .failure(let failure) = status { failClosed(failure) }
        return status
    }

    public func removeSecret(
        service: String?, account: String
    ) -> SecretStoreMutationStatus {
        guard isServingEnabled() else { return .failure(notPrepared(.remove)) }
        let status = store.removeSecret(service: service, account: account)
        if case .failure(let failure) = status { failClosed(failure) }
        return status
    }

    public func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    public func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    public func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }

    private func notPrepared(_ operation: SecretStoreOperation) -> SecretStoreFailure {
        SecretStoreFailure(
            operation: operation,
            message: "secret persistence has not completed verified startup")
    }

    private func failClosed(_ failure: SecretStoreFailure) {
        let handler: (@Sendable (SecretStoreFailure) -> Void)?
        lock.lock()
        enabled = false
        handler = failureHandler
        lock.unlock()
        handler?(failure)
    }
}

/// Rollback-window secret mutations are legacy-first and acknowledged only after status-bearing
/// read-back from both logical stores. The stores may alias the same Keychain item in production.
public struct DualWriteVerifiedSecretStore: VerifiedSecretStore {
    private let legacy: any VerifiedSecretStore
    private let node: any VerifiedSecretStore

    public init(legacy: any VerifiedSecretStore, node: any VerifiedSecretStore) {
        self.legacy = legacy
        self.node = node
    }

    public func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        node.readSecret(service: service, account: account)
    }

    public func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        guard legacy.writeSecret(service: service, account: account, data: data) == .success,
              legacy.readSecret(service: service, account: account) == .present(data)
        else { return .failure(verificationFailure(.write, "legacy secret write did not verify")) }
        guard node.writeSecret(service: service, account: account, data: data) == .success,
              node.readSecret(service: service, account: account) == .present(data)
        else { return .failure(verificationFailure(.write, "node secret write did not verify")) }
        return .success
    }

    public func removeSecret(
        service: String?, account: String
    ) -> SecretStoreMutationStatus {
        guard legacy.removeSecret(service: service, account: account) == .success,
              legacy.readSecret(service: service, account: account) == .absent
        else { return .failure(verificationFailure(.remove, "legacy secret removal did not verify")) }
        guard node.removeSecret(service: service, account: account) == .success,
              node.readSecret(service: service, account: account) == .absent
        else { return .failure(verificationFailure(.remove, "node secret removal did not verify")) }
        return .success
    }

    public func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    public func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    public func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }

    private func verificationFailure(
        _ operation: SecretStoreOperation, _ message: String
    ) -> SecretStoreFailure {
        SecretStoreFailure(operation: operation, message: message)
    }
}

/// The process-wide store for the current platform.
public enum SecretStores {
    public static let `default`: any VerifiedSecretStore = {
        #if canImport(Security)
        return KeychainSecretStore()
        #else
        return FileSecretStore()
        #endif
    }()
}

#if canImport(Security)
import Security

/// macOS backend: `KeychainOwnedAccess` behind the seam. Builds exactly the generic-password
/// identity the call sites used to build inline — class + account, plus the service only when
/// the caller has one — so pre-seam items keep resolving without migration.
struct KeychainSecretStore: VerifiedSecretStore {
    private func identity(_ service: String?, _ account: String) -> [String: Any] {
        var identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
        ]
        if let service { identity[kSecAttrService as String] = service }
        return identity
    }

    func get(service: String?, account: String) -> Data? {
        KeychainOwnedAccess.copyData(identity(service, account))
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        var add = identity(service, account)
        add[kSecValueData as String] = data
        return KeychainOwnedAccess.set(add) == errSecSuccess
    }

    func remove(service: String?, account: String) {
        KeychainOwnedAccess.remove(identity(service, account))
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        KeychainOwnedAccess.copyDataStatus(identity(service, account))
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        var add = identity(service, account)
        add[kSecValueData as String] = data
        let status = KeychainOwnedAccess.setStatus(add)
        guard status == errSecSuccess else {
            return .failure(SecretStoreFailure(
                operation: .write, code: Int(status), message: "Keychain write failed"))
        }
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        let status = KeychainOwnedAccess.removeStatus(identity(service, account))
        guard status == errSecSuccess else {
            return .failure(SecretStoreFailure(
                operation: .remove, code: Int(status), message: "Keychain removal failed"))
        }
        return .success
    }
}
#else
/// Non-Darwin backend: the 0600-file `LinuxSecretStore`, keyed by account alone (`service` is
/// ignored — the reverse-DNS account strings are unique by convention, and existing installs'
/// files are named by account). Windows shares this until the DPAPI `CredentialStore` of
/// docs/WINDOWS_PORT.md §4.2 replaces it.
struct FileSecretStore: VerifiedSecretStore {
    private let backend: LinuxSecretStore

    init(baseDirectory: URL = LinuxSecretStore.defaultBaseDirectory) {
        backend = LinuxSecretStore(baseDirectory: baseDirectory)
    }

    func get(service: String?, account: String) -> Data? {
        backend.read(account: account)
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        backend.write(account: account, data: data)
    }

    func remove(service: String?, account: String) {
        backend.remove(account: account)
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        backend.readStatus(account: account)
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        backend.writeStatus(account: account, data: data)
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        backend.removeStatus(account: account)
    }
}
#endif
