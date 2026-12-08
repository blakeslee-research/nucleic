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

}
