import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

@Suite("Mesh dispatch importer")
struct MeshDispatchImporterTests {
    @Test("initial import copies, verifies, fingerprints complete bytes, and is idempotent")
    func copyVerifyFingerprintAndRepeat() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let rows = [
            meshDispatchTestRecord("one", createdAt: 1),
            meshDispatchTestRecord("two", createdAt: 2),
            meshDispatchTestRecord("three", createdAt: 3),
        ]
        let legacy = ScriptedMeshDispatchStore(rows)
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(
            legacy: legacy, node: node, markers: markers,
            now: { Date(timeIntervalSince1970: 1_800_000_000) })

        let first = await importer.importIfNeeded()
        #expect(first == MeshDispatchImportOutcome(
            rowsRead: 3, recordsWritten: 3, alreadyPresent: 0, completed: true))
        #expect(try await node.queuedMeshDispatches() == rows)
        #expect(await legacy.snapshot() == rows) // copy, never move

        let marker = try #require(await markers.marker(for: MeshDispatchImporter.defaultSource))
        #expect(marker.recordCount == 3)
        #expect(marker.fingerprint.count == 64)
        #expect(HydrangeaDispatchFingerprint.sha256Hex(Data())
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        let second = await importer.importIfNeeded()
        #expect(second.rowsRead == 3)
        #expect(second.recordsWritten == 0)
        #expect(second.alreadyPresent == 3)
        #expect(second.completed)
        #expect(try await node.queuedMeshDispatches() == rows)
    }

    @Test("count, id, and byte mismatches never write a completion marker")
    func mismatchesFailClosed() async throws {
        // Count/id mismatch: an unrelated node-only row makes the complete sets differ.
        do {
            let root = meshDispatchTestRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let legacy = ScriptedMeshDispatchStore([meshDispatchTestRecord("legacy")])
            let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
            try await node.enqueueMeshDispatch(meshDispatchTestRecord("node-only"))
            let markers = HydrangeaImportMarkerStore(
                directory: root.appendingPathComponent("settings"))
            let outcome = await MeshDispatchImporter(
                legacy: legacy, node: node, markers: markers).importIfNeeded()
            #expect(!outcome.completed)
            #expect(await markers.marker(for: MeshDispatchImporter.defaultSource) == nil)
        }

        // Byte mismatch: an existing id with different immutable contents is not overwritten.
        do {
            let root = meshDispatchTestRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let legacyRecord = meshDispatchTestRecord("same", message: "legacy bytes")
            let legacy = ScriptedMeshDispatchStore([legacyRecord])
            let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
            try await node.enqueueMeshDispatch(
                meshDispatchTestRecord("same", message: "different node bytes"))
            let markers = HydrangeaImportMarkerStore(
                directory: root.appendingPathComponent("settings"))
            let outcome = await MeshDispatchImporter(
                legacy: legacy, node: node, markers: markers).importIfNeeded()
            #expect(outcome.rowsRead == 1)
            #expect(outcome.recordsWritten == 0)
            #expect(outcome.alreadyPresent == 0)
            #expect(!outcome.completed)
            #expect(try await node.queuedMeshDispatches() != [legacyRecord])
            #expect(await markers.marker(for: MeshDispatchImporter.defaultSource) == nil)
        }

        // Duplicate source ids make rows-read exceed the unique set and are refused.
        do {
            let root = meshDispatchTestRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let a = meshDispatchTestRecord("duplicate", message: "a")
            let b = meshDispatchTestRecord("duplicate", message: "b")
            let legacy = ScriptedMeshDispatchStore([a, b])
            let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
            let markers = HydrangeaImportMarkerStore(
                directory: root.appendingPathComponent("settings"))
            let outcome = await MeshDispatchImporter(
                legacy: legacy, node: node, markers: markers).importIfNeeded()
            #expect(outcome.rowsRead == 2)
            #expect(!outcome.completed)
            #expect(await markers.marker(for: MeshDispatchImporter.defaultSource) == nil)
        }
    }

    @Test("a marked source reconciles downgrade insertion and deletion as an exact set")
    func markedSourceReconcilesInsteadOfUnionImporting() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let one = meshDispatchTestRecord("one")
        let two = meshDispatchTestRecord("two")
        let three = meshDispatchTestRecord("three")
        let legacy = ScriptedMeshDispatchStore([one, two])
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(legacy: legacy, node: node, markers: markers)
        #expect(await importer.importIfNeeded().completed)

        // Model a downgraded build draining one and parking three.
        await legacy.replaceRows([two, three])
        let second = await importer.importIfNeeded()

        #expect(second.completed)
        #expect(try await node.queuedMeshDispatches().map(\.id) == ["three", "two"])
        #expect(await legacy.snapshot() == [two, three])
        #expect(try await node.deletionTombstone(id: one.id) != nil)
    }
}
