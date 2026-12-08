import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaContinuity

@Suite("Dual-write mesh dispatch store")
struct MeshDispatchDualWriteTests {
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
}
