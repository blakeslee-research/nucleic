import Foundation
import HydrangeaMesh
import Testing

@testable import HydrangeaVault

@Suite("Vault entry store")
struct VaultEntryStoreTests {
    private func putOrRecord(_ store: VaultEntryStore, _ entry: VaultEntry) {
        do throws(VaultEntryStoreError) {
            try store.put(entry)
        } catch {
            Issue.record("put failed: \(error)")
        }
    }

    private func putError(_ store: VaultEntryStore, _ entry: VaultEntry) -> VaultEntryStoreError? {
        do throws(VaultEntryStoreError) {
            try store.put(entry)
            return nil
        } catch {
            return error
        }
    }

    @Test("put writes the canonical record under the vault service and account")
    func putAndGet() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        let entry = VaultTestData.webLogin()
        putOrRecord(store, entry)

        let account = "hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-000000000001"
        #expect(backing.raw(account: account) == vaultCanonical(entry))
        #expect(backing.service(of: account) == .some("hydrangea.vault"))
        #expect(store.get(entry.id) == .present(entry))
        // Reading twice works: wiping the decode buffer never touches the stored item.
        #expect(store.get(entry.id) == .present(entry))
        #expect(store.presence(entry.id) == .present)
        #expect(store.get(VaultTestData.uuid(99)) == .absent)
        #expect(store.presence(VaultTestData.uuid(99)) == .absent)

        #expect(store.remove(entry.id) == .success)
        #expect(store.get(entry.id) == .absent)
    }

    @Test("an invalid entry is refused before anything is written")
    func putValidates() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        var entry = VaultTestData.minimal()
        entry.secret = .value(String(repeating: "x", count: 5000))
        #expect(
            putError(store, entry)
                == .invalid(VaultEntryValidationError(field: "secret.value", reason: .tooLong, length: 5000)))
        #expect(backing.writes == 0)
    }

    @Test("store list never reads secret data")
    func listNeverReads() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        let entries = [VaultTestData.minimal(), VaultTestData.webLogin(), VaultTestData.totp()]
        for entry in entries { putOrRecord(store, entry) }
        // Accounts that are not entries this module wrote.
        backing.seed(account: "hydrangea.vault.entry.NOT-A-UUID", data: Data("x".utf8))
        backing.seed(
            account: "hydrangea.vault.entry.0B5E3C2A-7D41-4F6E-9A10-000000000009", data: Data("x".utf8))
        backing.seed(account: "hydrangea.vault.local.buckets", data: Data("x".utf8))
        backing.seed(account: "unrelated.account", data: Data("x".utf8), service: nil)
        backing.resetCounters()

        let listed = store.listIDs()
        #expect(listed == .success([VaultTestData.uuid(1), VaultTestData.uuid(4), VaultTestData.uuid(7)]))
        for entry in entries { #expect(store.presence(entry.id) == .present) }
        #expect(backing.lists == 1)
        #expect(backing.presences == entries.count)
        #expect(backing.reads == 0)
    }

    @Test("an empty store lists no entries")
    func emptyList() {
        #expect(VaultEntryStore(store: VaultCountingSecretStore()).listIDs() == .success([]))
    }

    @Test("store failure is never absent or empty")
    func failuresStayFailures() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        let entry = VaultTestData.minimal()
        putOrRecord(store, entry)

        backing.failLists = true
        guard case .failure(let listFailure) = store.listIDs() else {
            Issue.record("a list failure became a listing")
            return
        }
        #expect(listFailure.operation == .list)

        backing.failReads = true
        guard case .failure(let readFailure) = store.get(entry.id) else {
            Issue.record("a read failure became a result")
            return
        }
        #expect(readFailure.operation == .read)
        // Also for an id that does not exist: the store cannot know, so neither can the caller.
        guard case .failure = store.get(VaultTestData.uuid(99)) else {
            Issue.record("a read failure became absent")
            return
        }

        backing.failPresence = true
        guard case .failure = store.presence(entry.id) else {
            Issue.record("a presence failure became an answer")
            return
        }

        backing.failWrites = true
        guard case .store(let writeFailure) = putError(store, entry) else {
            Issue.record("a write failure was not reported")
            return
        }
        #expect(writeFailure.operation == .write)

        backing.failRemoves = true
        guard case .failure = store.remove(entry.id) else {
            Issue.record("a removal failure was not reported")
            return
        }
    }

    @Test("a record that does not decode, or names another id, is corrupt")
    func corrupt() {
        let backing = VaultCountingSecretStore()
        let store = VaultEntryStore(store: backing)
        let id = VaultTestData.uuid(5)

        backing.seed(account: VaultStorage.account(for: id), data: Data("{\"id\":".utf8))
        #expect(store.get(id) == .corrupt(VaultEntryDecodingError(reason: .notJSON)))

        backing.seed(account: VaultStorage.account(for: id), data: vaultCanonical(VaultTestData.minimal()))
        #expect(store.get(id) == .corrupt(VaultEntryDecodingError(reason: .idMismatch, path: "id")))
    }
}
