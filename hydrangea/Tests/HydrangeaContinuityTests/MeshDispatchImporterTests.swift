import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaContinuity

@Suite("Mesh dispatch importer")
struct MeshDispatchImporterTests {
    private let markerDate = Date(timeIntervalSince1970: 1_800_000_000)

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
        // Count/id mismatch: a node-only row with no marker is not a mismatch to refuse. The
        // legacy table is authoritative (§6.2), so the row is removed and the import completes.
        do {
            let root = meshDispatchTestRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let legacyRecord = meshDispatchTestRecord("legacy")
            let legacy = ScriptedMeshDispatchStore([legacyRecord])
            let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
            try await node.enqueueMeshDispatch(meshDispatchTestRecord("node-only"))
            let markers = HydrangeaImportMarkerStore(
                directory: root.appendingPathComponent("settings"))
            let outcome = await MeshDispatchImporter(
                legacy: legacy, node: node, markers: markers).importIfNeeded()
            #expect(outcome.completed)
            #expect(try await node.queuedMeshDispatches() == [legacyRecord])
            #expect(await legacy.snapshot() == [legacyRecord])
            let marker = try #require(await markers.marker(for: MeshDispatchImporter.defaultSource))
            #expect(marker.recordCount == 1)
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

    @Test("a missing marker with an empty legacy table drains node-only rows and writes the marker")
    func missingMarkerWithEmptyLegacyDrainsNodeOnlyRows() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = ScriptedMeshDispatchStore([])
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        try await node.enqueueMeshDispatch(meshDispatchTestRecord("drained-by-downgrade"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(legacy: legacy, node: node, markers: markers)

        let outcome = await importer.importIfNeeded()

        #expect(outcome.completed)
        #expect(try await node.queuedMeshDispatches().isEmpty)
        #expect(await legacy.snapshot().isEmpty)
        #expect(try await node.deletionTombstone(id: "drained-by-downgrade") != nil)
        let marker = try #require(await markers.marker(for: MeshDispatchImporter.defaultSource))
        #expect(marker.recordCount == 0)
        #expect(marker.version == MeshDispatchImporter.markerVersion)

        // The repaired marker puts later starts on the ordinary marked reconcile path.
        #expect(await importer.preparePersistence())
    }

    @Test("a corrupt marker envelope reconciles legacy-authoritatively and is repaired to v1")
    func corruptMarkerReconcilesAndRepairs() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = meshDispatchTestRecord("kept")
        let legacy = ScriptedMeshDispatchStore([kept])
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        try await node.enqueueMeshDispatch(kept)
        try await node.enqueueMeshDispatch(meshDispatchTestRecord("drained-by-downgrade"))
        let markerURL = root.appendingPathComponent("import-markers.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not json at all".utf8).write(to: markerURL)
        let markers = HydrangeaImportMarkerStore(url: markerURL)
        #expect(await markers.marker(for: MeshDispatchImporter.defaultSource) == nil)

        let outcome = await MeshDispatchImporter(
            legacy: legacy, node: node, markers: markers).importIfNeeded()

        #expect(outcome.completed)
        #expect(outcome.alreadyPresent == 1)
        #expect(try await node.queuedMeshDispatches() == [kept])
        #expect(await legacy.snapshot() == [kept])
        let fresh = HydrangeaImportMarkerStore(url: markerURL)
        let marker = try #require(await fresh.marker(for: MeshDispatchImporter.defaultSource))
        #expect(marker.recordCount == 1)
        let envelope = try JSONDecoder().decode(
            PhaseSixMarkerEnvelope.self, from: Data(contentsOf: markerURL))
        #expect(envelope.version == 1)
    }

    @Test("a missing marker keeps a node row whose legacy write was still pending")
    func missingMarkerReplaysPendingIntentBeforeDeleting() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let parked = meshDispatchTestRecord("parked-before-crash")
        let legacy = ScriptedMeshDispatchStore([])
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        try await node.stageLegacyUpsert(parked)
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))

        let outcome = await MeshDispatchImporter(
            legacy: legacy, node: node, markers: markers).importIfNeeded()

        #expect(outcome.completed)
        #expect(await legacy.snapshot() == [parked])
        #expect(try await node.queuedMeshDispatches() == [parked])
        #expect(try await node.pendingLegacyOperationCount() == 0)
    }

    @Test("Phase-6 markers decode with nil extensions and the five-field initializer survives")
    func markerExtensionIsBackwardCompatible() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("import-markers.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = PhaseSixMarker(
            source: "old", version: 1, fingerprint: "source", recordCount: 2,
            completedAt: markerDate)
        try JSONEncoder().encode(PhaseSixMarkerEnvelope(version: 1, markers: ["old": old]))
            .write(to: url, options: .atomic)

        let store = HydrangeaImportMarkerStore(url: url)
        let decoded = try #require(await store.marker(for: "old"))
        #expect(decoded.destinationFingerprint == nil)
        #expect(decoded.byteCount == nil)

        let fiveField = HydrangeaImportMarker(
            source: "five", version: 1, fingerprint: "five", recordCount: 5,
            completedAt: markerDate)
        #expect(fiveField.destinationFingerprint == nil)
        #expect(fiveField.byteCount == nil)

        let extended = HydrangeaImportMarker(
            source: "extended", version: 1, fingerprint: "source", recordCount: 3,
            completedAt: markerDate, destinationFingerprint: "destination", byteCount: 42)
        let phaseSixView = try JSONDecoder().decode(
            PhaseSixMarker.self, from: JSONEncoder().encode(extended))
        #expect(phaseSixView.source == "extended")
        #expect(phaseSixView.recordCount == 3)
    }

    @Test("corrupt and future envelopes self-repair to envelope version 1")
    func markerStoreRepairsStickyLoadFailures() async throws {
        for initial in [Data("not json".utf8), Data(#"{"markers":{},"version":99}"#.utf8)] {
            let root = meshDispatchTestRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("import-markers.json")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try initial.write(to: url)

            let store = HydrangeaImportMarkerStore(url: url)
            #expect(await store.marker(for: "repaired") == nil)
            let replacement = HydrangeaImportMarker(
                source: "repaired", fingerprint: "verified", recordCount: 1,
                completedAt: markerDate)
            try await store.write(replacement)
            #expect(await store.marker(for: "repaired") == replacement)

            let fresh = HydrangeaImportMarkerStore(url: url)
            #expect(await fresh.marker(for: "repaired") == replacement)
            let envelope = try JSONDecoder().decode(
                PhaseSixMarkerEnvelope.self, from: Data(contentsOf: url))
            #expect(envelope.version == 1)
            #expect(envelope.markers.keys.sorted() == ["repaired"])
        }
    }

    @Test("multiple source markers are removed by one envelope replacement")
    func removesMultipleMarkersAtomically() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("import-markers.json")
        let store = HydrangeaImportMarkerStore(url: url)
        for source in ["identity", "pairings", "settings"] {
            try await store.write(HydrangeaImportMarker(
                source: source, fingerprint: source, recordCount: 1,
                completedAt: markerDate))
        }

        try await store.remove(sourceIDs: ["identity", "pairings"])
        #expect(await store.marker(for: "identity") == nil)
        #expect(await store.marker(for: "pairings") == nil)
        #expect(await store.marker(for: "settings") != nil)

        let fresh = HydrangeaImportMarkerStore(url: url)
        #expect(await fresh.marker(for: "identity") == nil)
        #expect(await fresh.marker(for: "pairings") == nil)
        #expect(await fresh.marker(for: "settings") != nil)
    }
}

private struct PhaseSixMarker: Codable {
    var source: String
    var version: Int
    var fingerprint: String
    var recordCount: Int
    var completedAt: Date
}

private struct PhaseSixMarkerEnvelope: Codable {
    var version: Int
    var markers: [String: PhaseSixMarker]
}
