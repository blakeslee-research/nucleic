import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaContinuity

@Suite("Mesh dispatch upgrade round trip")
struct MeshDispatchUpgradeRoundTripTests {
    @Test("serving stays closed until import and reconciliation both complete")
    func startupServingGate() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = meshDispatchTestRecord("gated", createdAt: 1)
        let legacy = ScriptedMeshDispatchStore([record])
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markerURL = root.appendingPathComponent("settings/import-markers.json")
        try FileManager.default.createDirectory(
            at: markerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: combinedMarkerFixtureURL("phase6-import-markers.json"))
            .write(to: markerURL)
        let markers = HydrangeaImportMarkerStore(url: markerURL)
        let phaseSixBytes = try FileMeshDispatchStore.canonicalBytes([record])
        let phaseSixFingerprint = HydrangeaDispatchFingerprint.sha256Hex(phaseSixBytes)
        let verifiedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let importer = MeshDispatchImporter(
            legacy: legacy, node: node, markers: markers, now: { verifiedAt })
        let dual = DualWriteMeshDispatchStore(primary: node, legacy: legacy)
        let gated = StartupGatedMeshDispatchStore(store: dual)

        await #expect(throws: StartupGatedMeshDispatchStore.Error.startupIncomplete) {
            _ = try await gated.queuedMeshDispatches()
        }
        let preparation: any HydrangeaPersistencePreparing = importer
        let serving: any HydrangeaPersistenceServingGate = gated
        #expect(await preparation.preparePersistence())
        await serving.enablePersistenceServing()
        #expect(try await gated.queuedMeshDispatches() == [record])
        let marker = try #require(
            await markers.marker(for: MeshDispatchImporter.defaultSource))
        #expect(marker.fingerprint == phaseSixFingerprint)
        #expect(marker.destinationFingerprint == marker.fingerprint)
        #expect(marker.byteCount == phaseSixBytes.count)
        #expect(marker.completedAt == verifiedAt)
    }

    @Test("upgrade, downgrade mutation, and re-upgrade converge without resurrection")
    func upgradeDowngradeUpgrade() async throws {
        let root = meshDispatchTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = [
            meshDispatchTestRecord("one", createdAt: 1),
            meshDispatchTestRecord("two", createdAt: 2),
            meshDispatchTestRecord("three", createdAt: 3),
        ]
        let fourth = meshDispatchTestRecord("four", createdAt: 4)
        let fifth = meshDispatchTestRecord("five", createdAt: 5)
        let legacy = ScriptedMeshDispatchStore(initial)
        let node = FileMeshDispatchStore(directory: root.appendingPathComponent("dispatch"))
        let markers = HydrangeaImportMarkerStore(directory: root.appendingPathComponent("settings"))
        let importer = MeshDispatchImporter(legacy: legacy, node: node, markers: markers)

        let upgraded = await importer.importIfNeeded()
        #expect(upgraded.completed)
        #expect(try await node.queuedMeshDispatches() == initial)
        #expect(await legacy.snapshot() == initial) // import copied; rollback rows remain

        let dual = DualWriteMeshDispatchStore(primary: node, legacy: legacy)
        try await dual.enqueueMeshDispatch(fourth)
        #expect(try await node.queuedMeshDispatches().map(\.id) == ["one", "two", "three", "four"])
        #expect(await legacy.snapshot().map(\.id).sorted() == ["four", "one", "three", "two"])

        // A downgraded build drains one and parks five directly in the legacy table.
        try await legacy.removeMeshDispatch(id: "one")
        try await legacy.enqueueMeshDispatch(fifth)

        let reupgraded = await importer.importIfNeeded()
        #expect(reupgraded.completed)
        let expectedIDs = ["five", "four", "three", "two"]
        #expect(try await node.queuedMeshDispatches().map(\.id).sorted() == expectedIDs)
        #expect(await legacy.snapshot().map(\.id).sorted() == expectedIDs)
        #expect(try await node.deletionTombstone(id: "one") != nil)

        let before = try await node.canonicalRecordBytes()
        let markerBefore = try #require(
            await markers.marker(for: MeshDispatchImporter.defaultSource))
        let third = await importer.importIfNeeded()
        let markerAfter = try #require(
            await markers.marker(for: MeshDispatchImporter.defaultSource))
        #expect(third.completed)
        #expect(third.recordsWritten == 0)
        #expect(try await node.canonicalRecordBytes() == before)
        #expect(markerAfter.fingerprint == markerBefore.fingerprint)
        #expect(markerAfter.recordCount == 4)
    }

    private func combinedMarkerFixtureURL(_ name: String) throws -> URL {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [
            "Tests/HydrangeaNodeTests/Fixtures/Persistence",
            "hydrangea/Tests/HydrangeaNodeTests/Fixtures/Persistence",
            "Tests/NucleicHydrangeaTests/Node/Fixtures/Persistence",
        ]
        while directory.path != "/" {
            for candidate in candidates {
                let url = directory.appendingPathComponent(candidate)
                    .appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
            directory.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }
}
