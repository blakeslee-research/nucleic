import Foundation
import Testing
import HydrangeaMesh

@testable import NucleicCore

/// `MCPSecretStore` is the only path by which a user's MCP credential reaches a launched server, so
/// its failure modes matter as much as its happy path: an unreadable keychain must never look like
/// an absent secret, and an absent secret must never resolve to an empty string.
@Suite("MCP secret store") struct MCPSecretStoreTests {
    @Test func roundTripsUnderItsOwnServiceKeyedByRefID() throws {
        let backing = InMemorySecretStore()
        let store = MCPSecretStore(store: backing)
        let ref = MCPSecretRef(id: "linear-token")

        #expect(try store.get(ref) == nil)
        try store.set("s3cr3t", for: ref)
        #expect(try store.get(ref) == "s3cr3t")

        // Namespaced away from every other Nucleic item, and keyed by the ref the config carries.
        #expect(backing.services == ["nucleic.mcp"])
        #expect(backing.accounts == ["linear-token"])

        try store.set("rotated", for: ref)
        #expect(try store.get(ref) == "rotated")

        try store.remove(ref)
        #expect(try store.get(ref) == nil)
    }

    @Test func resolveMixesLiteralsAndSecretsAndLeavesNoReferencesBehind() throws {
        let backing = InMemorySecretStore()
        let store = MCPSecretStore(store: backing)
        try store.set("bearer-value", for: MCPSecretRef(id: "api"))

        let resolved = try store.resolve([
            "MODE": .literal("production"),
            "API_TOKEN": .secret(MCPSecretRef(id: "api")),
        ])

        #expect(resolved == ["MODE": "production", "API_TOKEN": "bearer-value"])
    }

    @Test func resolveOfAnEnvironmentWithoutSecretsNeverTouchesTheStore() throws {
        let backing = InMemorySecretStore()
        let store = MCPSecretStore(store: backing)

        #expect(try store.resolve(["A": .literal("a")]) == ["A": "a"])
        #expect(try store.resolve([:]).isEmpty)
        #expect(backing.readCount == 0)
    }

    /// A missing secret fails the launch. Resolving it to an empty string would start the server
    /// unauthenticated, which is the failure that is hardest to notice.
    @Test func missingSecretFailsTheResolveInsteadOfBecomingAnEmptyValue() throws {
        let store = MCPSecretStore(store: InMemorySecretStore())

        #expect(throws: MCPSecretStoreError.missingSecret("absent")) {
            try store.resolve(["TOKEN": .secret(MCPSecretRef(id: "absent"))])
        }
    }

    /// The whole point of the verified store: a backend failure is distinct from absence, and it
    /// must stay distinct all the way up — otherwise a locked keychain silently becomes "no secret".
    @Test func readFailureIsNeverMistakenForAbsence() throws {
        let backing = InMemorySecretStore()
        backing.readFailure = SecretStoreFailure(
            operation: .read, code: -25308, message: "keychain is locked")
        let store = MCPSecretStore(store: backing)

        #expect(throws: MCPSecretStoreError.readFailed("keychain is locked")) {
            try store.get(MCPSecretRef(id: "api"))
        }
        #expect(throws: MCPSecretStoreError.readFailed("keychain is locked")) {
            try store.resolve(["TOKEN": .secret(MCPSecretRef(id: "api"))])
        }
    }

    @Test func nonUTF8StoredBytesAreRejectedRatherThanLossilyDecoded() throws {
        let backing = InMemorySecretStore()
        backing.values["api"] = Data([0xff, 0xfe, 0xfd])
        let store = MCPSecretStore(store: backing)

        #expect(throws: MCPSecretStoreError.invalidUTF8("api")) {
            try store.get(MCPSecretRef(id: "api"))
        }
    }

    @Test func writeAndRemoveFailuresAreReportedToTheCaller() throws {
        let backing = InMemorySecretStore()
        backing.writeFailure = SecretStoreFailure(
            operation: .write, message: "disk is full")
        backing.removeFailure = SecretStoreFailure(
            operation: .remove, message: "item is not ours")
        let store = MCPSecretStore(store: backing)

        #expect(throws: MCPSecretStoreError.writeFailed("disk is full")) {
            try store.set("value", for: MCPSecretRef(id: "api"))
        }
        #expect(throws: MCPSecretStoreError.removeFailed("item is not ours")) {
            try store.remove(MCPSecretRef(id: "api"))
        }
    }
}

private final class InMemorySecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var seenServices: Set<String> = []
    private var reads = 0

    var readFailure: SecretStoreFailure?
    var writeFailure: SecretStoreFailure?
    var removeFailure: SecretStoreFailure?

    var values: [String: Data] {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    var readCount: Int { lock.withLock { reads } }
    var services: Set<String> { lock.withLock { seenServices } }
    var accounts: Set<String> { lock.withLock { Set(storage.keys) } }

    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        if let readFailure { return .failure(readFailure) }
        return lock.withLock {
            reads += 1
            if let service { seenServices.insert(service) }
            return storage[account].map(SecretStoreReadStatus.present) ?? .absent
        }
    }

    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        if let writeFailure { return .failure(writeFailure) }
        lock.withLock {
            if let service { seenServices.insert(service) }
            storage[account] = data
        }
        return .success
    }

    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        if let removeFailure { return .failure(removeFailure) }
        lock.withLock {
            if let service { seenServices.insert(service) }
            storage[account] = nil
        }
        return .success
    }

    func get(service: String?, account: String) -> Data? {
        lock.withLock { storage[account] }
    }

    @discardableResult
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }

    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
    }
}
