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

    @Test func headsDigestIsOrderStableAndChangesWithHead() async throws {
        let root = try tempRoot()
        let project = self.project
        let dir = projectDir(root, project)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = HydrangeaHead(
            key: .init(projectUUID: project, stream: .history),
            manifestID: "manifest-A", ownerGeneration: 1, snapshotSeq: 2,
            // Synthetic writer heads must name their lane or migration correctly seeks proof.
            ownerDeviceID: "owner-A")
        let second = HydrangeaHead(
            key: .init(projectUUID: project, stream: .worktreeSnapshot, sessionID: "session"),
            manifestID: "manifest-B", ownerGeneration: 4, snapshotSeq: 5,
            ownerDeviceID: "owner-B")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode([first, second]).write(to: headsURL(root, project))
        let store = store(root)
        let digest = try await store.headsDigest(project: project)
        try encoder.encode([second, first]).write(to: headsURL(root, project))
        #expect(try await store.headsDigest(project: project) == digest)

        let changed = HydrangeaHead(
            key: second.key, manifestID: "manifest-C",
            ownerGeneration: second.ownerGeneration, snapshotSeq: second.snapshotSeq,
            ownerDeviceID: second.ownerDeviceID)
        try encoder.encode([changed, first]).write(to: headsURL(root, project))
        // Same inode and size as the previous write; the store memoizes on (inode, size, mtime),
        // so make the mtime differ rather than rely on filesystem timestamp granularity.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(5)],
            ofItemAtPath: headsURL(root, project).path)
        #expect(try await store.headsDigest(project: project) != digest)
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

    @Test func pendingProjectServesEmptyAndCancelRestoresExactHeads() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let originalHeads = try Data(contentsOf: headsURL(root, project))
        let digest = try await fixture.store.headsDigest(project: project)
        let token = try await prepared(fixture.store, project: project, digest: digest)

        #expect(await fixture.store.heads(projectUUID: project).isEmpty)
        #expect(await fixture.store.shard(id: fixture.shardID, projectUUID: project) == nil)
        #expect(!(await fixture.store.hasShard(id: fixture.shardID, projectUUID: project)))
        #expect(await fixture.store.manifestBlob(
            id: fixture.manifestID, projectUUID: project) == nil)
        #expect(await fixture.store.missingShards(for: fixture.manifest) == [fixture.shardID])
        #expect(try JSONDecoder().decode(
            [HydrangeaHead].self, from: Data(contentsOf: headsURL(root, project))).isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: projectDir(root, project).appendingPathComponent("heads.evicting.json").path))
        await #expect(throws: HydrangeaStoreError.self) {
            try await fixture.store.evict(project: project)
        }

        try await fixture.store.cancelEviction(token)
        #expect(try Data(contentsOf: headsURL(root, project)) == originalHeads)
        #expect(await fixture.store.heads(projectUUID: project)[fixture.head.key] == fixture.head)
        #expect(await fixture.store.shard(id: fixture.shardID, projectUUID: project) != nil)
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

    @Test func leaseAfterPrepareMakesCommitBusyThenCommitSucceedsAfterLease() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        let first = try await prepared(fixture.store, project: project, digest: digest)
        let gate = HydrangeaEvictionTestGate()
        let lease = Task {
            await fixture.store.withProjectActivity(project: project) {
                #expect(await fixture.store.heads(projectUUID: project).isEmpty)
                await gate.park()
            }
        }
        await gate.waitUntilParked()
        await #expect(throws: HydrangeaStoreError.self) {
            _ = try await fixture.store.commitEviction(first)
        }
        #expect(FileManager.default.fileExists(atPath: projectDir(root, project).path))
        #expect(FileManager.default.fileExists(
            atPath: projectDir(root, project).appendingPathComponent("heads.evicting.json").path))
        await gate.release()
        await lease.value
        try await fixture.store.cancelEviction(first)
        #expect(await fixture.store.heads(projectUUID: project)[fixture.head.key] == fixture.head)

        let secondDigest = try await fixture.store.headsDigest(project: project)
        let second = try await prepared(fixture.store, project: project, digest: secondDigest)
        let result = try await fixture.store.commitEviction(second)
        #expect(result.projectUUID == project)
        #expect(result.bytesFreed == second.bytesBefore)
        #expect(!FileManager.default.fileExists(atPath: projectDir(root, project).path))
        guard case .present(let history) = await fixture.store.evictionHistory(),
              let record = history.records.first(where: { $0.id == second.token })
        else {
            Issue.record("completed eviction was not journaled")
            return
        }
        #expect(record.state == .completed)
        #expect(record.bytesFreed == second.bytesBefore)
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

    /// §7.3.1 live cancel. A confirmation that comes back short is the *ordinary* outcome of an
    /// eviction pass, and the data it was about to reclaim is still untouched on disk — so cancel
    /// puts the parked heads back exactly, with no audit standing between them and the project.
    ///
    /// The audit belongs to crash recovery, where the process died mid-eviction and the directory
    /// may genuinely be half-deleted. Running it here destroyed the very projects it was meant to
    /// protect: a keyless mirror (no project key, so nothing to verify with) failed the audit by
    /// construction, and a failed confirmation retracted its heads permanently.
    @Test func liveCancelRestoresParkedHeadsWithoutAuditing() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let originalHeads = try Data(contentsOf: headsURL(root, project))

        // A key-less mirror: it holds the ciphertext another device produced and cannot open any
        // of it, so it can prepare and cancel — both key-less questions — but verifies nothing.
        let keyless = HydrangeaShardStore(root: root, keyProvider: { _ in nil })
        let digest = try await keyless.headsDigest(project: project)
        let token = try await prepared(keyless, project: project, digest: digest)

        try await keyless.cancelEviction(token)

        #expect(try Data(contentsOf: headsURL(root, project)) == originalHeads)
        #expect(await keyless.heads(projectUUID: project)[fixture.head.key] == fixture.head)
        #expect(!FileManager.default.fileExists(atPath: projectDir(root, project)
            .appendingPathComponent("heads.evicting.json").path))
        #expect(await keyless.locallyEvictedProjects() == [])
        guard case .present(let history) = await keyless.evictionHistory() else {
            Issue.record("history disappeared during cancel")
            return
        }
        #expect(history.records.contains { $0.id == token.token } == false)
    }

    /// A rollback is only honest if the saved heads still describe blobs this store holds. A crash
    /// mid-eviction can leave the directory and the sidecar standing with the manifests already
    /// gone; restoring those heads would republish a durable claim we cannot serve, so the record
    /// is finalized as locally evicted (empty heads) instead.
    @Test func savedHeadsThatNoLongerVerifyAreFinalizedInsteadOfRestored() async throws {
        let recoverRoot = try tempRoot()
        let recoverFixture = try await populatedStore(root: recoverRoot)
        let recoverDigest = try await recoverFixture.store.headsDigest(project: project)
        _ = try await prepared(recoverFixture.store, project: project, digest: recoverDigest)
        try FileManager.default.removeItem(
            at: projectDir(recoverRoot, project).appendingPathComponent("manifests"))

        let reopened = store(recoverRoot)
        let report = try await reopened.recoverPendingEvictions()
        #expect(report.restored.isEmpty)
        #expect(report.finalized == [project])
        #expect(report.unresolved.isEmpty)
        #expect(await reopened.heads(projectUUID: project).isEmpty)
        #expect(await reopened.locallyEvictedProjects() == [project])
    }

    /// Presence is not integrity. A removal interrupted mid-write leaves a blob standing at its
    /// content address with bytes that no longer hash to it, and `fileExists` calls that serveable.
    /// The audit takes every blob in the closure through the verifying read, so the corrupt shard
    /// is caught (and quarantined) and the heads are finalized instead of republished.
    @Test func recoveryFinalizesWhenASavedShardIsCorruptRatherThanAbsent() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        _ = try await prepared(fixture.store, project: project, digest: digest)

        let shardURL = projectDir(root, project)
            .appendingPathComponent("objects", isDirectory: true)
            .appendingPathComponent(String(fixture.shardID.prefix(2)), isDirectory: true)
            .appendingPathComponent(fixture.shardID)
        #expect(FileManager.default.fileExists(atPath: shardURL.path))
        try Data("not the bytes this address names".utf8).write(to: shardURL)

        let reopened = store(root)
        let report = try await reopened.recoverPendingEvictions()
        #expect(report.restored.isEmpty)
        #expect(report.finalized == [project])
        #expect(report.unresolved.isEmpty)
        #expect(await reopened.heads(projectUUID: project).isEmpty)
        #expect(await reopened.locallyEvictedProjects() == [project])
        // The failed verify also stopped this holder claiming the blob at all.
        #expect(!FileManager.default.fileExists(atPath: shardURL.path))
    }

    /// A retained restore root is a durable promise the head republishes on restore, so it is part
    /// of the closure the audit walks. Restoring a head whose pinned root this store no longer
    /// holds would advertise a segment nobody can serve — worse than the retraction, because the
    /// mesh would stop keeping its own copies of it.
    @Test func recoveryFinalizesWhenARetainedRestoreRootIsAbsent() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        _ = try await prepared(fixture.store, project: project, digest: digest)

        // Written straight into the sidecar: `advanceHead` would (rightly) refuse to adopt a root
        // with no provenance, and the case under test is a head that was legitimately retaining a
        // segment when the crash removed it.
        let parked = fixture.head
        let doomed = HydrangeaHead(
            key: parked.key, manifestID: parked.manifestID,
            ownerGeneration: parked.ownerGeneration, snapshotSeq: parked.snapshotSeq,
            keyMissing: parked.keyMissing,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: [
                .init(
                    manifestID: String(repeating: "a", count: 64), ownerGeneration: 2,
                    snapshotSeq: 1, successorCheckpointManifestID: parked.manifestID)
            ]))
        try JSONEncoder().encode([doomed]).write(
            to: projectDir(root, project).appendingPathComponent("heads.evicting.json"))

        let reopened = store(root)
        let report = try await reopened.recoverPendingEvictions()
        #expect(report.restored.isEmpty)
        #expect(report.finalized == [project])
        #expect(report.unresolved.isEmpty)
        #expect(await reopened.heads(projectUUID: project).isEmpty)
        #expect(await reopened.locallyEvictedProjects() == [project])
    }

    /// A cancellation writes twice — heads back, then record gone, then sidecar gone — and the
    /// order decides what a crash in the middle means. Record-first leaves a sidecar with no
    /// record: residue describing heads that are already live again. The reverse order left a
    /// *record with no sidecar*, which the next recovery reads as "prepare crashed before parking
    /// the heads" and finalizes — retracting an intact project's heads. Recovery sweeps the
    /// residue, so a sidecar that survives always belongs to a record that is still prepared.
    @Test func recoverySweepsTheSidecarAnInterruptedCancelLeavesBehind() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        let token = try await prepared(fixture.store, project: project, digest: digest)
        try await fixture.store.cancelEviction(token)

        let liveHeads = try Data(contentsOf: headsURL(root, project))
        let sidecar = projectDir(root, project).appendingPathComponent("heads.evicting.json")
        // The crash window, reproduced: the record is already gone, the sidecar is not.
        try liveHeads.write(to: sidecar)

        let reopened = store(root)
        let report = try await reopened.recoverPendingEvictions()
        #expect(report.restored.isEmpty)
        #expect(report.finalized.isEmpty)
        #expect(report.unresolved.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        #expect(try Data(contentsOf: headsURL(root, project)) == liveHeads)
        #expect(await reopened.heads(projectUUID: project)[fixture.head.key] == fixture.head)
        #expect(await reopened.locallyEvictedProjects() == [])
    }

    /// Recovery resolves each prepared record on its own. A record that cannot be resolved keeps
    /// its serving gate on and is reported — abandoning the remaining records would leave the
    /// store half-recovered, with projects whose heads are retracted and nobody left to restore
    /// them.
    @Test func recoveryResolvesEachRecordIndependently() async throws {
        let root = try tempRoot()
        let unresolvable = UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
        let restorable = UUID(uuidString: "B0000000-0000-0000-0000-000000000002")!
        let broken = try await populatedStore(root: root, project: unresolvable)
        let intact = try await populatedStore(root: root, project: restorable)
        let session = intact.store
        // Captured before preparation, which is what retracts the heads file we expect back.
        let originalHeads = try Data(contentsOf: headsURL(root, restorable))
        _ = try await prepared(
            session, project: unresolvable,
            digest: try await session.headsDigest(project: unresolvable))
        _ = try await prepared(
            session, project: restorable,
            digest: try await session.headsDigest(project: restorable))
        // Not decodable as a head list: this record cannot be audited either way.
        try Data("{".utf8).write(
            to: projectDir(root, unresolvable).appendingPathComponent("heads.evicting.json"))

        let reopened = store(root)
        let report = try await reopened.recoverPendingEvictions()

        #expect(report.restored == [restorable])
        #expect(report.finalized.isEmpty)
        let failure = try #require(report.unresolved.first)
        #expect(failure.projectUUID == unresolvable)
        #expect(!failure.message.isEmpty)
        #expect(try Data(contentsOf: headsURL(root, restorable)) == originalHeads)
        #expect(await reopened.heads(projectUUID: restorable)[intact.head.key] == intact.head)
        // The unresolved project keeps its gate: it still serves nothing and refuses writes.
        #expect(await reopened.heads(projectUUID: unresolvable).isEmpty)
        await #expect(throws: HydrangeaStoreError.self) {
            try await reopened.advanceHead(broken.head)
        }
    }

    @Test func locallyEvictedMarkerClearsOnBackfill() async throws {
        let root = try tempRoot()
        let fixture = try await populatedStore(root: root)
        let digest = try await fixture.store.headsDigest(project: project)
        let pending = try await prepared(fixture.store, project: project, digest: digest)
        _ = try await fixture.store.commitEviction(pending)
        #expect(await fixture.store.locallyEvictedProjects() == [project])
        try await fixture.store.markBackfilled(
            project: project, at: Date().addingTimeInterval(1))
        #expect(await fixture.store.locallyEvictedProjects() == [])

        try Data("broken".utf8).write(
            to: root.appendingPathComponent("eviction-history.json"))
        #expect(await fixture.store.locallyEvictedProjects() == nil)
    }

    /// A completed record with no `backfilledAt` *is* the locally-evicted marker, so the 32-record
    /// cap must never reach one: trimming it would silently re-admit capture of a project whose
    /// data this store deliberately dropped.
    @Test func historyNeverTrimsLocallyEvictedMarkers() async throws {
        let root = try tempRoot()
        let store = store(root)
        var projects: [UUID] = []
        for index in 0..<33 {
            let project = try await evictOne(store, root: root, index: index)
            projects.append(project)
        }
        guard case .present(let history) = await store.evictionHistory() else {
            Issue.record("expected eviction history")
            return
        }
        #expect(history.records.filter { $0.state == .completed }.count == 33)
        #expect(await store.locallyEvictedProjects() == Set(projects))
    }

    @Test func historyRetainsNewestThirtyTwoBackfilledRecords() async throws {
        let root = try tempRoot()
        let store = store(root)
        var projects: [UUID] = []
        for index in 0..<33 {
            let project = try await evictOne(store, root: root, index: index)
            projects.append(project)
            try await store.markBackfilled(
                project: project, at: Date().addingTimeInterval(Double(index)))
        }
        guard case .present(let history) = await store.evictionHistory() else {
            Issue.record("expected eviction history")
            return
        }
        let completed = history.records.filter { $0.state == .completed }
        #expect(completed.count == 32)
        // The oldest back-filled record is the one that was dropped.
        #expect(!completed.contains { $0.projectUUID == projects[0] })
        #expect(completed.contains { $0.projectUUID == projects[32] })
        #expect(await store.locallyEvictedProjects() == [])
    }

    private func evictOne(
        _ store: HydrangeaShardStore, root: URL, index: Int
    ) async throws -> UUID {
        let project = UUID(uuidString: String(
            format: "00000000-0000-0000-0000-%012X", index + 1))!
        let dir = projectDir(root, project)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: headsURL(root, project))
        let digest = try await store.headsDigest(project: project)
        let pending = try await prepared(store, project: project, digest: digest)
        _ = try await store.commitEviction(pending)
        return project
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
