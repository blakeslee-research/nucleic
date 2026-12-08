import Foundation
import Testing

@testable import HydrangeaMesh

@Suite("Verified secret store")
struct SecretStoreTests {
    @Test("serving fence rejects reads and writes until explicitly enabled")
    func servingFence() {
        let backing = SecretTestStore()
        let gated = StartupGatedVerifiedSecretStore(store: backing)
        let value = Data("identity".utf8)

        guard case .failure = gated.readSecret(service: nil, account: "account") else {
            Issue.record("closed serving fence reported absence")
            return
        }
        guard case .failure = gated.writeSecret(
            service: nil, account: "account", data: value)
        else {
            Issue.record("closed serving fence accepted a write")
            return
        }
        gated.enableServing()
        #expect(gated.writeSecret(service: nil, account: "account", data: value) == .success)
        #expect(gated.readSecret(service: nil, account: "account") == .present(value))
        gated.disableServing()
        guard case .failure = gated.readSecret(service: nil, account: "account") else {
            Issue.record("disabled serving fence remained readable")
            return
        }
    }

    @Test("a live backend failure closes the serving fence and reports it")
    func liveFailureClosesServingFence() {
        let backing = SecretTestStore()
        let gated = StartupGatedVerifiedSecretStore(store: backing)
        let failures = SecretFailureProbe()
        gated.setFailureHandler { failure in failures.record(failure) }
        gated.enableServing()
        backing.failWrites = true

        guard case .failure = gated.writeSecret(
            service: nil, account: "relay", data: Data("denied".utf8))
        else {
            Issue.record("backend denial was acknowledged")
            return
        }
        #expect(!gated.isServingEnabled())
        #expect(failures.count == 1)
    }

    @Test("identity status failure is never interpreted as absence")
    func identityReadFailureDoesNotCreate() {
        let store = SecretTestStore()
        store.failReads = true
        #expect(throws: HostIdentityStore.Error.self) {
            _ = try HostIdentityStore.load(from: store)
        }
        #expect(store.writeCount == 0)
    }

    #if !canImport(Security)
    @Test("file-backed writes harden directories and files to owner-only")
    func ownerOnlyPermissions() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSecretStore(baseDirectory: root)
        #expect(store.writeSecret(
            service: nil, account: "com.nucleic.permissions", data: Data([0xAA])) == .success)

        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: root.path)
        let fileAttributes = try FileManager.default.attributesOfItem(
            atPath: root.appendingPathComponent("com.nucleic.permissions").path)
        let directoryMode = try #require(
            (directoryAttributes[.posixPermissions] as? NSNumber)?.intValue)
        let fileMode = try #require((fileAttributes[.posixPermissions] as? NSNumber)?.intValue)
        #expect(directoryMode & 0o777 == 0o700)
        #expect(fileMode & 0o777 == 0o600)
    }

    @Test("backend I/O failures never masquerade as absence or success")
    func failuresAreStatusBearing() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not a directory".utf8).write(to: root)
        let store = FileSecretStore(baseDirectory: root)

        guard case .failure(let readFailure) = store.readSecret(
            service: nil, account: "account")
        else {
            Issue.record("read failure was reported as absence")
            return
        }
        #expect(readFailure.operation == .read)
        guard case .failure(let writeFailure) = store.writeSecret(
            service: nil, account: "account", data: Data([0x01]))
        else {
            Issue.record("write failure was reported as success")
            return
        }
        #expect(writeFailure.operation == .write)
        guard case .failure(let removeFailure) = store.removeSecret(
            service: nil, account: "account")
        else {
            Issue.record("remove failure was reported as success")
            return
        }
        #expect(removeFailure.operation == .remove)
    }
    #endif

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-secrets-\(UUID().uuidString)", isDirectory: true)
    }
}

private final class SecretTestStore: EnumerableSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    var failReads = false
    var failWrites = false
    var failLists = false
    var failPresence = false
    private(set) var writeCount = 0

    func listAccounts(
        service: String?, accountPrefix: String
    ) -> Result<[String], SecretStoreFailure> {
        lock.lock()
        defer { lock.unlock() }
        if failLists {
            return .failure(SecretStoreFailure(operation: .list, message: "injected denial"))
        }
        return .success(values.keys.filter { $0.hasPrefix(accountPrefix) }.sorted())
    }

    func secretPresence(service: String?, account: String) -> SecretStorePresence {
        lock.lock()
        defer { lock.unlock() }
        if failPresence {
            return .failure(SecretStoreFailure(operation: .read, message: "injected denial"))
        }
        return values[account] == nil ? .absent : .present
    }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.lock()
        defer { lock.unlock() }
        if failReads {
            return .failure(SecretStoreFailure(
                operation: .read, message: "injected denial"))
        }
        return values[account].map(SecretStoreReadStatus.present) ?? .absent
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.lock()
        defer { lock.unlock() }
        writeCount += 1
        if failWrites {
            return .failure(SecretStoreFailure(
                operation: .write, message: "injected denial"))
        }
        values[account] = data
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.lock()
        values[account] = nil
        lock.unlock()
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}

private final class SecretFailureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [SecretStoreFailure] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return failures.count
    }

    func record(_ failure: SecretStoreFailure) {
        lock.lock()
        failures.append(failure)
        lock.unlock()
    }
}

@Suite("Enumerable secret store")
struct EnumerableSecretStoreTests {
    private static let prefix = "hydrangea.vault.entry."

    #if !canImport(Security)

    @Test("prefix with a path separator is refused")
    func pathSeparatorRefused() {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSecretStore(baseDirectory: root)
        #expect(store.writeSecret(
            service: nil, account: "a_b", data: Data([1])) == .success)

        guard case .failure(let failure) = store.listAccounts(
            service: nil, accountPrefix: "a/b")
        else {
            Issue.record("a prefix with a separator was accepted")
            return
        }
        #expect(failure.operation == .list)
        #expect(!failure.message.contains("a/b"))
        guard case .failure(let presenceFailure) = store.secretPresence(
            service: nil, account: "a/b")
        else {
            Issue.record("an account with a separator was reported present or absent")
            return
        }
        #expect(presenceFailure.operation == .read)
        #expect(!presenceFailure.message.contains("a/b"))
    }

    #endif

    private static func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-secrets-\(UUID().uuidString)", isDirectory: true)
    }
}
