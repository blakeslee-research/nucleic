import Foundation
import Testing

@testable import NucleicCore

/// Distinct, increasing instants so `updated_at` ordering is exact rather than racing the wall
/// clock — the same device `KnowledgeStoreTests` uses, since snapshot order depends on it.
private final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var tick = 0

    var now: @Sendable () -> Date {
        { [self] in
            lock.lock()
            defer { lock.unlock() }
            tick += 1
            return Date(timeIntervalSince1970: 1_700_000_000 + Double(tick * 60))
        }
    }
}

/// The two reads the Knowledge Graph viewer needs and the MCP tools don't provide: a whole-graph
/// snapshot for the canvas, and one entity in full *with its provenance*.
@Suite("KnowledgeStore — graph snapshot and entity record")
struct KnowledgeGraphSnapshotTests {
    private func makeStore() throws -> KnowledgeStore {
        try KnowledgeStore.inMemory(now: StepClock().now)
    }

    // MARK: - graphSnapshot

    @Test func snapshotTruncatesAtTheLimitAndDropsEdgesLeavingIt() async throws {
        let store = try makeStore()
        // Oldest first, so the two nodes that survive a limit of 2 are the newest two.
        for name in ["Alpha", "Beta", "Gamma", "Delta"] {
            _ = try await store.add(KnowledgeAddRequest(entities: [
                KnowledgeEntityUpsert(name: name, observations: ["about \(name)"]),
            ]))
        }
        // Recording a relation touches both its endpoints, so these go in separate calls: the two
        // newest entities are then exactly Gamma and Delta, and Alpha falls outside the cap.
        _ = try await store.add(KnowledgeAddRequest(relations: [
            KnowledgeRelationUpsert(from: "Alpha", to: "Delta", type: "far"),
        ]))
        _ = try await store.add(KnowledgeAddRequest(relations: [
            KnowledgeRelationUpsert(from: "Gamma", to: "Delta", type: "near"),
        ]))

        let snapshot = try await store.graphSnapshot(limit: 2)

        #expect(snapshot.nodes.map(\.name).sorted() == ["Delta", "Gamma"])
        #expect(snapshot.totalEntities == 4)
        #expect(snapshot.isTruncated)
        #expect(snapshot.hiddenEntityCount == 2)
        #expect(snapshot.totalRelations == 2)
        // Only the edge with both endpoints in the snapshot can be drawn.
        #expect(snapshot.edges.map(\.type) == ["near"])
        #expect(snapshot.hiddenRelationCount == 1)
    }

    // MARK: - entityRecord

    @Test func entityRecordCarriesBothRelationDirectionsWithProvenance() async throws {
        let store = try makeStore()
        _ = try await store.add(
            KnowledgeAddRequest(
                entities: [
                    KnowledgeEntityUpsert(name: "MergeQueue", type: "component"),
                    KnowledgeEntityUpsert(name: "WorktreeMerge", type: "component"),
                    KnowledgeEntityUpsert(name: "SessionStore", type: "component"),
                ],
                relations: [
                    KnowledgeRelationUpsert(
                        from: "MergeQueue", to: "WorktreeMerge", type: "serializes"),
                    KnowledgeRelationUpsert(
                        from: "SessionStore", to: "MergeQueue", type: "depends_on"),
                ]),
            sessionID: "session-7")

        let record = try #require(try await store.entityRecord(name: "MergeQueue"))
        #expect(record.relations.count == 2)

        let outgoing = try #require(record.relations.first { $0.direction == .outgoing })
        #expect(outgoing.type == "serializes")
        #expect(outgoing.neighborName == "WorktreeMerge")
        #expect(outgoing.neighborType == "component")
        #expect(outgoing.createdBySession == "session-7")
        let outEnds = outgoing.endpoints(for: "MergeQueue")
        #expect(outEnds.from == "MergeQueue")
        #expect(outEnds.to == "WorktreeMerge")

        let incoming = try #require(record.relations.first { $0.direction == .incoming })
        #expect(incoming.type == "depends_on")
        #expect(incoming.neighborName == "SessionStore")
        // The endpoints have to flip for an incoming edge, or the inspector's delete button would
        // ask the store to remove an edge that doesn't exist.
        let inEnds = incoming.endpoints(for: "MergeQueue")
        #expect(inEnds.from == "SessionStore")
        #expect(inEnds.to == "MergeQueue")
    }

}
