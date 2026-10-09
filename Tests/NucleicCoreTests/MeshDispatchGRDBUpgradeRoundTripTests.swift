import Foundation
import Testing
import HydrangeaTestSupport

@testable import HydrangeaContinuity
@testable import NucleicCore

@Suite("Mesh dispatch GRDB upgrade round trip", .serialized)
struct MeshDispatchGRDBUpgradeRoundTripTests {
    @Test("real mesh_dispatch rows survive upgrade, downgrade mutation, and re-upgrade")
    func realGRDBRoundTrip() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = root.appendingPathComponent("metadata.sqlite")
        let legacy = try GRDBMetadataStore(path: databaseURL.path)
        let initial = [
            meshDispatchTestRecord("one", createdAt: 1),
            meshDispatchTestRecord("two", createdAt: 2),
            meshDispatchTestRecord("three", createdAt: 3),
        ]
        for record in initial { try await legacy.enqueueMeshDispatch(record) }

        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(legacy: legacy, node: node, markers: markers)
        #expect(await importer.importIfNeeded().completed)
        #expect(try await node.queuedMeshDispatches() == initial)
        #expect(try await legacy.queuedMeshDispatches() == initial) // copy, never move

        let four = meshDispatchTestRecord("four", createdAt: 4)
        try await DualWriteMeshDispatchStore(primary: node, legacy: legacy)
            .enqueueMeshDispatch(four)

        // Direct legacy writes model the downgrade window: one row drained and another parked.
        try await legacy.removeMeshDispatch(id: "one")
        try await legacy.enqueueMeshDispatch(meshDispatchTestRecord("five", createdAt: 5))

        #expect(await importer.importIfNeeded().completed)
        let expected = ["five", "four", "three", "two"]
        #expect(try await node.queuedMeshDispatches().map(\.id).sorted() == expected)
        #expect(try await legacy.queuedMeshDispatches().map(\.id).sorted() == expected)
        #expect(try await node.deletionTombstone(id: "one") != nil)

        // A genuinely reopened GRDB pool and file actor see the verified same set.
        let reopenedLegacy = try GRDBMetadataStore(path: databaseURL.path)
        let reopenedNode = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let third = await MeshDispatchImporter(
            legacy: reopenedLegacy, node: reopenedNode,
            markers: HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings")))
            .importIfNeeded()
        #expect(third.completed)
        #expect(try await reopenedNode.queuedMeshDispatches().map(\.id).sorted() == expected)
    }
}
