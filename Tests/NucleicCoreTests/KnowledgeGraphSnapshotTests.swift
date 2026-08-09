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

    private func node(
        _ snapshot: KnowledgeGraphSnapshot, _ name: String
    ) -> KnowledgeGraphSnapshot.Node? {
        snapshot.nodes.first { $0.name == name }
    }

    // MARK: - graphSnapshot

    @Test func snapshotCarriesNodesEdgesAndCounts() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                KnowledgeEntityUpsert(
                    name: "MergeQueue", type: "component",
                    observations: ["Serializes worktree merges.", "Backed by GRDB."],
                    anchors: [KnowledgeAnchorUpsert(path: "Sources/MergeQueue.swift", detail: nil)]),
                KnowledgeEntityUpsert(
                    name: "WorktreeMerge", type: "component", observations: ["Applies a diff."]),
            ],
            relations: [
                KnowledgeRelationUpsert(from: "MergeQueue", to: "WorktreeMerge", type: "serializes"),
            ]))

        let snapshot = try await store.graphSnapshot()

        #expect(snapshot.totalEntities == 2)
        #expect(snapshot.totalObservations == 3)
        #expect(snapshot.totalRelations == 1)
        #expect(!snapshot.isTruncated)
        #expect(snapshot.types == ["component"])

        let queue = try #require(node(snapshot, "MergeQueue"))
        #expect(queue.type == "component")
        #expect(queue.observationCount == 2)
        #expect(queue.anchorCount == 1)
        #expect(queue.relationCount == 1)

        let merge = try #require(node(snapshot, "WorktreeMerge"))
        #expect(merge.observationCount == 1)
        #expect(merge.anchorCount == 0)
        // Degree counts both directions: the far end of the edge is connected too.
        #expect(merge.relationCount == 1)

        let edge = try #require(snapshot.edges.first)
        #expect(edge.from == "MergeQueue")
        #expect(edge.to == "WorktreeMerge")
        #expect(edge.type == "serializes")
    }

    @Test func snapshotOrdersByMostRecentlyUpdated() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "First", observations: ["a"]),
        ]))
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "Second", observations: ["b"]),
        ]))
        // Touching First moves it back to the head of the list.
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "First", observations: ["c"]),
        ]))

        let snapshot = try await store.graphSnapshot()
        #expect(snapshot.nodes.map(\.name) == ["First", "Second"])
    }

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

    @Test func snapshotOfAnEmptyGraphIsEmptyNotAnError() async throws {
        let store = try makeStore()
        let snapshot = try await store.graphSnapshot()
        #expect(snapshot.isEmpty)
        #expect(snapshot.nodes.isEmpty)
        #expect(snapshot.edges.isEmpty)
        #expect(snapshot.totalEntities == 0)
        #expect(!snapshot.isTruncated)
    }

    @Test func snapshotSortsUntypedEntitiesLast() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "A", type: "reference"),
            KnowledgeEntityUpsert(name: "B", type: ""),
            KnowledgeEntityUpsert(name: "C", type: "component"),
        ]))
        let snapshot = try await store.graphSnapshot()
        #expect(snapshot.types == ["component", "reference", ""])
    }

    // MARK: - entityRecord

    @Test func entityRecordSurfacesObservationProvenance() async throws {
        let store = try makeStore()
        _ = try await store.add(
            KnowledgeAddRequest(entities: [
                KnowledgeEntityUpsert(
                    name: "MergeQueue", type: "component", observations: ["Written by an agent."]),
            ]),
            sessionID: "session-42")
        // A viewer edit is written without a session — the record has to show that as absent
        // provenance rather than inventing one.
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "MergeQueue", observations: ["Written by a person."]),
        ]))

        let record = try #require(try await store.entityRecord(name: "MergeQueue"))
        #expect(record.name == "MergeQueue")
        #expect(record.type == "component")
        #expect(record.observations.count == 2)
        #expect(record.observations[0].text == "Written by an agent.")
        #expect(record.observations[0].createdBySession == "session-42")
        #expect(record.observations[1].createdBySession == nil)
        #expect(record.observations[0].id != record.observations[1].id)
    }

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

    @Test func entityRecordCarriesAnchors() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(
                name: "MergeQueue",
                anchors: [
                    KnowledgeAnchorUpsert(path: "Sources/MergeQueue.swift", detail: "the actor"),
                    KnowledgeAnchorUpsert(path: "docs/MERGE.md", detail: nil),
                ]),
        ]))

        let record = try #require(try await store.entityRecord(name: "MergeQueue"))
        #expect(record.anchors.map(\.path).sorted()
            == ["Sources/MergeQueue.swift", "docs/MERGE.md"].sorted())
        #expect(record.anchors.first { $0.path == "Sources/MergeQueue.swift" }?.detail == "the actor")
    }

    @Test func entityRecordResolvesNamesByTheSameFoldAsTheTools() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "MergeQueue", observations: ["a"]),
        ]))

        let folded = try await store.entityRecord(name: "  mergequeue ")
        #expect(folded?.name == "MergeQueue")
    }

    @Test func entityRecordIsNilForAnUnknownName() async throws {
        let store = try makeStore()
        #expect(try await store.entityRecord(name: "NeverRecorded") == nil)
    }

    @Test func deletingAnEntityRemovesItFromTheSnapshot() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                KnowledgeEntityUpsert(name: "MergeQueue"),
                KnowledgeEntityUpsert(name: "WorktreeMerge"),
            ],
            relations: [
                KnowledgeRelationUpsert(from: "MergeQueue", to: "WorktreeMerge", type: "serializes"),
            ]))
        _ = try await store.edit(
            KnowledgeEditRequest(operations: [.deleteEntity(name: "MergeQueue")]))

        let snapshot = try await store.graphSnapshot()
        #expect(snapshot.nodes.map(\.name) == ["WorktreeMerge"])
        // The cascade takes the edge with it, so the canvas can't be left drawing a dangling arrow.
        #expect(snapshot.edges.isEmpty)
        #expect(snapshot.totalRelations == 0)
        #expect(try await store.entityRecord(name: "MergeQueue") == nil)
    }
}
