import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

@Suite("Dual-write mesh dispatch store")
struct MeshDispatchDualWriteTests {
    @Test("successful mutations verify both stores and clear durable intent")
    func successfulUpsertAndDelete() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = FileMeshDispatchStore(directory: root)
        let legacy = ScriptedMeshDispatchStore()
        let dual = DualWriteMeshDispatchStore(primary: primary, legacy: legacy)
        let record = meshDispatchTestRecord("one")

        try await dual.enqueueMeshDispatch(record)
        #expect(try await primary.queuedMeshDispatches() == [record])
        #expect(await legacy.snapshot() == [record])
        #expect(try await primary.pendingLegacyOperationCount() == 0)

        try await dual.removeMeshDispatch(id: record.id)
        #expect(try await primary.queuedMeshDispatches().isEmpty)
        #expect(await legacy.snapshot().isEmpty)
        #expect(try await primary.pendingLegacyOperationCount() == 0)
        #expect(try await primary.deletionTombstone(id: record.id) != nil)
    }

    @Test("legacy failure is logged, swallowed, and replayed before reconciliation")
    func legacyFailureRetainsIntentAcrossRelaunch() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatchDirectory = root.appendingPathComponent("dispatch")
        let settingsDirectory = root.appendingPathComponent("settings")
        let primary = FileMeshDispatchStore(directory: dispatchDirectory)
        let legacy = ScriptedMeshDispatchStore()
        await legacy.setMutationFailures(true)
        let failures = MeshDispatchFailureRecorder()
        let dual = DualWriteMeshDispatchStore(
            primary: primary, legacy: legacy, onLegacyFailure: failures.record)
        let record = meshDispatchTestRecord("pending")

        // The primary park succeeds even though the rollback mirror is unavailable.
        try await dual.enqueueMeshDispatch(record)
        #expect(try await primary.queuedMeshDispatches() == [record])
        #expect(await legacy.snapshot().isEmpty)
        #expect(try await primary.pendingLegacyOperationCount() == 1)
        #expect(failures.snapshot().count == 1)

        // Relaunch the file actor, restore legacy, and run startup. Pending intent is replayed
        // before the source is compared, then cleared only after an exact verification read.
        await legacy.setMutationFailures(false)
        let reopened = FileMeshDispatchStore(directory: dispatchDirectory)
        let importer = MeshDispatchImporter(
            legacy: legacy, node: reopened,
            markers: HydrangeaImportMarkerStore(directory: settingsDirectory))
        let outcome = await importer.importIfNeeded()
        #expect(outcome.completed)
        #expect(await legacy.snapshot() == [record])
        #expect(try await reopened.pendingLegacyOperationCount() == 0)

        // The same guarantee applies to deletion.
        await legacy.setMutationFailures(true)
        let reopenedDual = DualWriteMeshDispatchStore(primary: reopened, legacy: legacy)
        try await reopenedDual.removeMeshDispatch(id: record.id)
        #expect(try await reopened.queuedMeshDispatches().isEmpty)
        #expect(await legacy.snapshot() == [record])
        #expect(try await reopened.pendingLegacyOperationCount() == 1)

        await legacy.setMutationFailures(false)
        let afterDeleteRelaunch = FileMeshDispatchStore(directory: dispatchDirectory)
        let deleteOutcome = await MeshDispatchImporter(
            legacy: legacy, node: afterDeleteRelaunch,
            markers: HydrangeaImportMarkerStore(directory: settingsDirectory)).importIfNeeded()
        #expect(deleteOutcome.completed)
        #expect(await legacy.snapshot().isEmpty)
        #expect(try await afterDeleteRelaunch.pendingLegacyOperationCount() == 0)
    }

    @Test("unverified legacy success keeps intent pending")
    func silentLegacyMismatchKeepsIntent() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let legacy = ScriptedMeshDispatchStore()
        await legacy.setSilentlyDropsMutations(true)
        let failures = MeshDispatchFailureRecorder()
        let dual = DualWriteMeshDispatchStore(
            primary: primary, legacy: legacy, onLegacyFailure: failures.record)

        try await dual.enqueueMeshDispatch(meshDispatchTestRecord("not-mirrored"))

        #expect(try await primary.pendingLegacyOperationCount() == 1)
        #expect(failures.snapshot().count == 1)
    }

    @Test("an atomic primary failure throws before touching legacy")
    func primaryFailureNeverTouchesLegacy() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocked = root.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blocked)
        let primary = FileMeshDispatchStore(url: blocked.appendingPathComponent("queue.json"))
        let legacy = ScriptedMeshDispatchStore()
        let dual = DualWriteMeshDispatchStore(primary: primary, legacy: legacy)

        await #expect(throws: (any Error).self) {
            try await dual.enqueueMeshDispatch(meshDispatchTestRecord("never-legacy"))
        }
        #expect(await legacy.mutationCallCount == 0)
        #expect(await legacy.snapshot().isEmpty)
    }

    @Test("a tombstone removes stale legacy residue instead of resurrecting it")
    func tombstoneGuardsReconciliation() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = meshDispatchTestRecord("deleted")
        let legacy = ScriptedMeshDispatchStore([record])
        let primary = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(legacy: legacy, node: primary, markers: markers)
        #expect(await importer.importIfNeeded().completed)

        // Model stale rollback residue after a verified node-side delete. Reconciliation must
        // honor the deletion evidence rather than union-importing the legacy row again.
        try await primary.removeMeshDispatch(id: record.id)
        let outcome = await importer.reconcileParkedDispatches()

        #expect(outcome.completed)
        #expect(outcome.deletedFromLegacy == 1)
        #expect(try await primary.queuedMeshDispatches().isEmpty)
        #expect(await legacy.snapshot().isEmpty)
    }
}
