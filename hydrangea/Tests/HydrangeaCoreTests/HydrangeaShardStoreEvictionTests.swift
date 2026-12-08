import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea shard-store eviction")
struct HydrangeaShardStoreEvictionTests {
    private let project = UUID(uuidString: "C39CBE98-2F8B-45F6-A1FA-78E2F0B5B0BF")!
    private let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0) }))

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-eviction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func store(_ root: URL) -> HydrangeaShardStore {
        HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
    }

    private func projectDir(_ root: URL, _ project: UUID) -> URL {
        root.appendingPathComponent(project.uuidString)
    }

    private func headsURL(_ root: URL, _ project: UUID) -> URL {
        projectDir(root, project).appendingPathComponent("heads.json")
    }

    private func prepared(
        _ store: HydrangeaShardStore, project: UUID, digest: String
    ) async throws -> HydrangeaPreparedProjectEviction {
        switch await store.prepareEviction(project: project, expectedHeadsDigest: digest) {
        case .prepared(let value): return value
        case .busy: throw EvictionTestError.unexpected("busy")
        case .missing: throw EvictionTestError.unexpected("missing")
        case .changed: throw EvictionTestError.unexpected("changed")
        case .unreadable(let message): throw EvictionTestError.unexpected(message)
        }
    }

    private func populatedStore(
        root: URL, project: UUID? = nil
    ) async throws -> (
        store: HydrangeaShardStore, head: HydrangeaHead,
        manifest: HydrangeaManifest, manifestID: String, shardID: String
    ) {
        let project = project ?? self.project
        let store = store(root)
        let crypto = HydrangeaCrypto(projectKey: key)
        let shard = try crypto.seal(Data("eviction payload".utf8))
        try await store.putShard(
            ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .history, sessionID: nil,
            ownerDeviceID: "owner-A", ownerGeneration: 3, snapshotSeq: 7,
            payloadKind: .gitPack,
            shards: [.init(id: shard.id, byteCount: UInt64(shard.ciphertext.count))],
            createdAtMs: 1_800_000_000_000)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: project)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await store.advanceHead(head)
        return (store, head, manifest, sealedManifest.id, shard.id)
    }

    @Test func prepareIsBusyUnderExistingLeaseAndDetectsChangedHeads() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        let gate = HydrangeaEvictionTestGate()
        let lease = Task {
            await fixture.store.withProjectActivity(project: project) {
                await gate.park()
            }
        }
        await gate.waitUntilParked()
        guard case .busy = await fixture.store.prepareEviction(
            project: project, expectedHeadsDigest: digest)
        else {
            Issue.record("prepare did not refuse a live activity lease")
            await gate.release()
            await lease.value
            return
        }
        await gate.release()
        await lease.value

        guard case .changed = await fixture.store.prepareEviction(
            project: project, expectedHeadsDigest: "not-the-current-digest")
        else {
            Issue.record("prepare did not detect changed heads")
            return
        }
    }

    /// Reads already answer empty behind the pending-eviction gate. A *write* that slipped through
    /// would either be destroyed by the commit without its writer ever learning, or survive a
    /// cancel as content the restored heads do not describe — so every write is refused outright.
    @Test func everyWriteIsRefusedWhileAnEvictionIsPending() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        let token = try await prepared(fixture.store, project: project, digest: digest)

        let crypto = HydrangeaCrypto(projectKey: key)
        let shard = try crypto.seal(Data("written during eviction".utf8))
        let later = HydrangeaManifest(
            project: .init(uuid: project), stream: .history, sessionID: nil,
            ownerDeviceID: "owner-A", ownerGeneration: 3, snapshotSeq: 9,
            payloadKind: .gitPack, shards: [], createdAtMs: 1_800_000_000_001)
        let sealedLater = try later.sealed(with: crypto)

        await #expect(throws: HydrangeaStoreError.self) {
            try await fixture.store.putShard(
                ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
        }
        await #expect(throws: HydrangeaStoreError.self) {
            try await fixture.store.putManifest(
                ciphertext: sealedLater.ciphertext, expectedID: sealedLater.id,
                projectUUID: project)
        }
        await #expect(throws: HydrangeaStoreError.self) {
            try await fixture.store.advanceHead(later.head(manifestID: sealedLater.id))
        }
        #expect(!FileManager.default.fileExists(atPath: projectDir(root, project)
            .appendingPathComponent("objects").appendingPathComponent(shard.id).path))

        // Cancelling restores the project exactly, and the same writes are accepted again.
        try await fixture.store.cancelEviction(token)
        try await fixture.store.putShard(
            ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
        try await fixture.store.putManifest(
            ciphertext: sealedLater.ciphertext, expectedID: sealedLater.id, projectUUID: project)
        try await fixture.store.advanceHead(later.head(manifestID: sealedLater.id))
        #expect(await fixture.store.heads(projectUUID: project)[fixture.head.key]?.manifestID
            == sealedLater.id)
    }

    @Test func recoveryRestoresPresentDirectoryAndFinalizesAbsentDirectory() async throws {
        let restoreRoot = try tempRoot()
        let restoreFixture = try await populatedStore(root: restoreRoot)
        let originalHeads = try Data(contentsOf: headsURL(restoreRoot, project))
        let restoreDigest = try await restoreFixture.store.headsDigest(project: project)
        _ = try await prepared(restoreFixture.store, project: project, digest: restoreDigest)

        let reopened = store(restoreRoot)
        let restoreReport = try await reopened.recoverPendingEvictions()
        #expect(restoreReport.restored == [project])
        #expect(restoreReport.finalized.isEmpty)
        #expect(restoreReport.unresolved.isEmpty)
        #expect(try Data(contentsOf: headsURL(restoreRoot, project)) == originalHeads)
        guard case .present(let restoredHistory) = await reopened.evictionHistory() else {
            Issue.record("history disappeared during recovery")
            return
        }
        #expect(restoredHistory.records.isEmpty)

        let finalizeRoot = try tempRoot()
        let finalizeFixture = try await populatedStore(root: finalizeRoot)
        let finalizeDigest = try await finalizeFixture.store.headsDigest(project: project)
        let pending = try await prepared(
            finalizeFixture.store, project: project, digest: finalizeDigest)
        try FileManager.default.removeItem(at: projectDir(finalizeRoot, project))

        let crashReopened = store(finalizeRoot)
        let finalizeReport = try await crashReopened.recoverPendingEvictions()
        #expect(finalizeReport.restored.isEmpty)
        #expect(finalizeReport.finalized == [project])
        #expect(finalizeReport.unresolved.isEmpty)
        guard case .present(let finalizedHistory) = await crashReopened.evictionHistory(),
              let finalized = finalizedHistory.records.first(where: { $0.id == pending.token })
        else {
            Issue.record("absent prepared directory was not finalized")
            return
        }
        #expect(finalized.state == .completed)
        #expect(finalized.bytesFreed == pending.bytesBefore)
    }

}

private enum EvictionTestError: Error {
    case unexpected(String)
}

private actor HydrangeaEvictionTestGate {
    private var parked = false
    private var released = false
    private var parkWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func park() async {
        parked = true
        let waiters = parkWaiters
        parkWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilParked() async {
        guard !parked else { return }
        await withCheckedContinuation { parkWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
