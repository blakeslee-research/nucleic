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

    @Test("legacy-first secret writes verify both logical stores")
    func dualWriteReadBack() {
        let legacy = SecretTestStore()
        let node = SecretTestStore()
        let dual = DualWriteVerifiedSecretStore(legacy: legacy, node: node)
        let value = Data("host.secret".utf8)

        #expect(dual.writeSecret(service: nil, account: "relay", data: value) == .success)
        #expect(legacy.readSecret(service: nil, account: "relay") == .present(value))
        #expect(node.readSecret(service: nil, account: "relay") == .present(value))
        node.failWrites = true
        guard case .failure = dual.writeSecret(
            service: nil, account: "relay", data: Data("rotated.secret".utf8))
        else {
            Issue.record("node-side denial was acknowledged")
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
    @Test("absence, presence, replacement, and removal have distinct statuses")
    func statusRoundTrip() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSecretStore(baseDirectory: root)
        let first = Data([0x01, 0x02])
        let second = Data([0x03, 0x04, 0x05])

        #expect(store.readSecret(service: nil, account: "com.nucleic.test") == .absent)
        #expect(store.writeSecret(
            service: nil, account: "com.nucleic.test", data: first) == .success)
        #expect(store.readSecret(
            service: nil, account: "com.nucleic.test") == .present(first))
        #expect(store.writeSecret(
            service: "ignored-on-linux", account: "com.nucleic.test", data: second) == .success)
        #expect(store.readSecret(
            service: nil, account: "com.nucleic.test") == .present(second))
        #expect(store.removeSecret(service: nil, account: "com.nucleic.test") == .success)
        #expect(store.removeSecret(service: nil, account: "com.nucleic.test") == .success)
        #expect(store.readSecret(service: nil, account: "com.nucleic.test") == .absent)
    }

    @Test("legacy conflating methods retain their existing behavior")
    func legacySurfaceStillWorks() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store: any SecretStore = FileSecretStore(baseDirectory: root)
        let value = Data("legacy".utf8)

        #expect(store.get(service: nil, account: "account") == nil)
        #expect(store.set(service: nil, account: "account", data: value))
        #expect(store.get(service: "ignored", account: "account") == value)
        store.remove(service: nil, account: "account")
        #expect(store.get(service: nil, account: "account") == nil)
    }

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

/// A verified store that can read, write and remove but cannot enumerate: it forwards to a
/// `SecretTestStore` and deliberately does not conform to `EnumerableSecretStore`.
private struct NonEnumerableSecretTestStore: VerifiedSecretStore {
    let backing = SecretTestStore()

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        backing.readSecret(service: service, account: account)
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        backing.writeSecret(service: service, account: account, data: data)
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        backing.removeSecret(service: service, account: account)
    }

    func get(service: String?, account: String) -> Data? {
        backing.get(service: service, account: account)
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        backing.set(service: service, account: account, data: data)
    }

    func remove(service: String?, account: String) {
        backing.remove(service: service, account: account)
    }
}

@Suite("Enumerable secret store")
struct EnumerableSecretStoreTests {
    private static let prefix = "hydrangea.vault.entry."

    @Test("startup gate refuses list and presence before serving")
    func gateRefusesBeforeServing() {
        let backing = SecretTestStore()
        _ = backing.writeSecret(service: nil, account: Self.prefix + "a", data: Data([1]))
        let gated = StartupGatedVerifiedSecretStore(store: backing)

        guard case .failure(let listFailure) = gated.listAccounts(
            service: nil, accountPrefix: Self.prefix)
        else {
            Issue.record("closed serving fence listed accounts")
            return
        }
        #expect(listFailure.operation == .list)
        guard case .failure(let presenceFailure) = gated.secretPresence(
            service: nil, account: Self.prefix + "a")
        else {
            Issue.record("closed serving fence reported presence")
            return
        }
        #expect(presenceFailure.operation == .read)

        gated.enableServing()
        #expect(gated.listAccounts(service: nil, accountPrefix: Self.prefix)
            == .success([Self.prefix + "a"]))
        #expect(gated.secretPresence(service: nil, account: Self.prefix + "a") == .present)
        #expect(gated.secretPresence(service: nil, account: Self.prefix + "b") == .absent)
        gated.disableServing()
        guard case .failure = gated.listAccounts(service: nil, accountPrefix: Self.prefix) else {
            Issue.record("disabled serving fence kept listing")
            return
        }
    }

    @Test("list and presence failures do not close the serving fence")
    func listFailuresKeepTheFenceOpen() {
        let backing = SecretTestStore()
        _ = backing.writeSecret(service: nil, account: "relay", data: Data([1]))
        let gated = StartupGatedVerifiedSecretStore(store: backing)
        let failures = SecretFailureProbe()
        gated.setFailureHandler { failure in failures.record(failure) }
        gated.enableServing()
        backing.failLists = true
        backing.failPresence = true

        guard case .failure(let listFailure) = gated.listAccounts(
            service: nil, accountPrefix: "")
        else {
            Issue.record("list failure was reported as success")
            return
        }
        #expect(listFailure.operation == .list)
        guard case .failure(let presenceFailure) = gated.secretPresence(
            service: nil, account: "relay")
        else {
            Issue.record("presence failure was reported as present or absent")
            return
        }
        #expect(presenceFailure.operation == .read)
        #expect(gated.isServingEnabled())
        #expect(failures.count == 0)
        #expect(gated.readSecret(service: nil, account: "relay") == .present(Data([1])))
    }

    @Test("dual-write lists and reports presence from the node store")
    func dualWriteAnswersFromNode() {
        let legacy = SecretTestStore()
        let node = SecretTestStore()
        let dual = DualWriteVerifiedSecretStore(legacy: legacy, node: node)
        _ = legacy.writeSecret(service: nil, account: Self.prefix + "legacy-only", data: Data([1]))
        _ = node.writeSecret(service: nil, account: Self.prefix + "b", data: Data([2]))
        _ = node.writeSecret(service: nil, account: Self.prefix + "a", data: Data([3]))
        _ = node.writeSecret(service: nil, account: "other", data: Data([4]))

        #expect(dual.listAccounts(service: nil, accountPrefix: Self.prefix)
            == .success([Self.prefix + "a", Self.prefix + "b"]))
        #expect(dual.secretPresence(service: nil, account: Self.prefix + "a") == .present)
        #expect(dual.secretPresence(service: nil, account: Self.prefix + "legacy-only") == .absent)

        node.failLists = true
        node.failPresence = true
        guard case .failure = dual.listAccounts(service: nil, accountPrefix: Self.prefix),
            case .failure = dual.secretPresence(service: nil, account: Self.prefix + "a")
        else {
            Issue.record("node-side failure was masked by the legacy store")
            return
        }
    }

    @Test("non-enumerable inner store yields a failure, never an empty list")
    func nonEnumerableBackendFails() {
        let inner = NonEnumerableSecretTestStore()
        _ = inner.writeSecret(service: nil, account: Self.prefix + "a", data: Data([1]))

        let gated = StartupGatedVerifiedSecretStore(store: inner)
        gated.enableServing()
        let dual = DualWriteVerifiedSecretStore(legacy: SecretTestStore(), node: inner)

        let stores: [any EnumerableSecretStore] = [gated, dual]
        for store in stores {
            guard case .failure(let listFailure) = store.listAccounts(
                service: nil, accountPrefix: Self.prefix)
            else {
                Issue.record("a store that cannot enumerate answered a listing")
                return
            }
            #expect(listFailure.operation == .list)
            #expect(listFailure.message == "backend does not enumerate")
            guard case .failure(let presenceFailure) = store.secretPresence(
                service: nil, account: Self.prefix + "a")
            else {
                Issue.record("a store that cannot enumerate answered presence")
                return
            }
            #expect(presenceFailure.operation == .read)
        }
    }

    #if !canImport(Security)
    @Test("file store lists accounts by prefix without opening files")
    func listsByPrefixWithoutOpeningFiles() throws {
        let root = Self.temporaryRoot()
        defer {
            Self.restoreAccess(at: root)
            try? FileManager.default.removeItem(at: root)
        }
        let store = FileSecretStore(baseDirectory: root)
        for name in ["b", "a", "c"] {
            #expect(store.writeSecret(
                service: nil, account: Self.prefix + name, data: Data(name.utf8)) == .success)
        }
        #expect(store.writeSecret(
            service: nil, account: "hydrangea.other", data: Data([9])) == .success)
        // A file nobody can read: listing and presence must not need to open it.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: root.appendingPathComponent(Self.prefix + "a").path)

        #expect(store.listAccounts(service: nil, accountPrefix: Self.prefix)
            == .success([Self.prefix + "a", Self.prefix + "b", Self.prefix + "c"]))
        // `service` is ignored, as for reads.
        #expect(store.listAccounts(service: "ignored", accountPrefix: Self.prefix + "b")
            == .success([Self.prefix + "b"]))
        #expect(store.listAccounts(service: nil, accountPrefix: "")
            == .success(["hydrangea.other", Self.prefix + "a", Self.prefix + "b", Self.prefix + "c"]))
        #expect(store.listAccounts(service: nil, accountPrefix: "nothing.here.")
            == .success([]))
        #expect(store.secretPresence(service: nil, account: Self.prefix + "a") == .present)
    }

    @Test("listing skips dotfiles, temp files, directories and symlinks")
    func listingSkipsNonSecrets() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSecretStore(baseDirectory: root)
        #expect(store.writeSecret(
            service: nil, account: Self.prefix + "real", data: Data([1])) == .success)
        let manager = FileManager.default
        try Data([2]).write(
            to: root.appendingPathComponent(".\(Self.prefix)temp.\(UUID().uuidString).tmp"))
        try Data([3]).write(to: root.appendingPathComponent(".hidden"))
        try manager.createDirectory(
            at: root.appendingPathComponent(Self.prefix + "directory", isDirectory: true),
            withIntermediateDirectories: false)
        try manager.createSymbolicLink(
            at: root.appendingPathComponent(Self.prefix + "link"),
            withDestinationURL: root.appendingPathComponent(Self.prefix + "real"))

        #expect(store.listAccounts(service: nil, accountPrefix: Self.prefix)
            == .success([Self.prefix + "real"]))
        #expect(store.listAccounts(service: nil, accountPrefix: "")
            == .success([Self.prefix + "real"]))
        // A directory or symlink under the name is not a secret: a failure, not present or absent.
        for name in ["directory", "link"] {
            guard case .failure(let failure) = store.secretPresence(
                service: nil, account: Self.prefix + name)
            else {
                Issue.record("a non-regular entry was reported present or absent")
                return
            }
            #expect(failure.operation == .read)
        }
    }

    @Test("missing secrets directory lists empty")
    func missingDirectoryListsEmpty() {
        let root = Self.temporaryRoot()
        let store = FileSecretStore(baseDirectory: root)
        #expect(store.listAccounts(service: nil, accountPrefix: Self.prefix) == .success([]))
        #expect(store.secretPresence(service: nil, account: Self.prefix + "a") == .absent)
    }

    @Test("unreadable secrets directory is a list failure, never empty",
        .enabled(if: geteuid() != 0, "chmod 000 does not deny access to root"))
    func unreadableDirectoryFails() throws {
        let root = Self.temporaryRoot()
        defer {
            Self.restoreAccess(at: root)
            try? FileManager.default.removeItem(at: root)
        }
        let store = FileSecretStore(baseDirectory: root)
        #expect(store.writeSecret(
            service: nil, account: Self.prefix + "a", data: Data([1])) == .success)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: root.path)

        guard case .failure(let failure) = store.listAccounts(
            service: nil, accountPrefix: Self.prefix)
        else {
            Issue.record("an unreadable directory listed as empty")
            return
        }
        #expect(failure.operation == .list)
        #expect(failure.code != nil)
        #expect(!failure.message.contains(Self.prefix))
        guard case .failure(let presenceFailure) = store.secretPresence(
            service: nil, account: Self.prefix + "a")
        else {
            Issue.record("a denied presence check was reported as absent")
            return
        }
        #expect(presenceFailure.operation == .read)
        #expect(presenceFailure.code == Int(EACCES))
    }

    @Test("a secrets path that is not a directory is a list failure, never empty")
    func notADirectoryFails() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not a directory".utf8).write(to: root)
        let store = FileSecretStore(baseDirectory: root)

        guard case .failure(let failure) = store.listAccounts(
            service: nil, accountPrefix: Self.prefix)
        else {
            Issue.record("a non-directory listed as empty")
            return
        }
        #expect(failure.operation == .list)
        guard case .failure = store.secretPresence(service: nil, account: Self.prefix + "a") else {
            Issue.record("presence under a non-directory was reported as absent")
            return
        }
    }

    @Test("presence distinguishes absent, present and failure")
    func presenceStatuses() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileSecretStore(baseDirectory: root)
        let account = Self.prefix + "one"

        #expect(store.secretPresence(service: nil, account: account) == .absent)
        #expect(store.writeSecret(service: nil, account: account, data: Data()) == .success)
        // An empty item is present: presence never reads the data.
        #expect(store.secretPresence(service: nil, account: account) == .present)
        #expect(store.removeSecret(service: nil, account: account) == .success)
        #expect(store.secretPresence(service: nil, account: account) == .absent)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(account, isDirectory: true),
            withIntermediateDirectories: false)
        guard case .failure(let failure) = store.secretPresence(service: nil, account: account)
        else {
            Issue.record("a directory under the account name was reported present or absent")
            return
        }
        #expect(failure.operation == .read)
    }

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

    private static func restoreAccess(at root: URL) {
        let manager = FileManager.default
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        for name in (try? manager.contentsOfDirectory(atPath: root.path)) ?? [] {
            try? manager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: root.appendingPathComponent(name).path)
        }
    }
    #endif

    private static func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-secrets-\(UUID().uuidString)", isDirectory: true)
    }
}
