import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// A clock that hands out a distinct, increasing instant per reading, so `updated_at` ordering and
/// digest recency are exact rather than racing the wall clock. A minute per tick: GRDB stores dates
/// at millisecond precision, and a coarse step keeps the assertions readable.
private final class TestClock: @unchecked Sendable {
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

@Suite("KnowledgeStore — per-project knowledge graph")
struct KnowledgeStoreTests {
    private func makeStore() throws -> KnowledgeStore {
        try KnowledgeStore.inMemory(now: TestClock().now)
    }

    private func entity(
        _ name: String, type: String? = nil, observations: [String] = [],
        anchors: [KnowledgeAnchorUpsert] = []
    ) -> KnowledgeEntityUpsert {
        KnowledgeEntityUpsert(
            name: name, type: type, observations: observations, anchors: anchors)
    }

    private func detail(_ result: KnowledgeGetResult, _ name: String) -> KnowledgeEntityDetail? {
        for entry in result.entries {
            if case .found(let found) = entry, found.name == name { return found }
        }
        return nil
    }

    // MARK: - add

    @Test func addCreatesEntitiesWithObservationsAndAnchors() async throws {
        let store = try makeStore()
        let result = try await store.add(KnowledgeAddRequest(entities: [
            entity(
                "MergeQueue", type: "component",
                observations: ["Serializes worktree merges.", "Backed by GRDB."],
                anchors: [KnowledgeAnchorUpsert(
                    path: "Sources/NucleicCore/MergeQueue.swift", detail: "the actor")]),
        ]))

        #expect(result.createdEntities == ["MergeQueue"])
        #expect(result.existingEntities.isEmpty)
        #expect(result.addedObservations == 2)
        #expect(result.skippedDuplicateObservations == 0)
        #expect(result.addedAnchors == 1)

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeQueue"]))
        let merge = try #require(detail(found, "MergeQueue"))
        #expect(merge.type == "component")
        #expect(merge.observations.map(\.text)
            == ["Serializes worktree merges.", "Backed by GRDB."])
        #expect(merge.anchors.map(\.path) == ["Sources/NucleicCore/MergeQueue.swift"])
        #expect(merge.anchors.first?.detail == "the actor")
    }

    @Test func addAutoCreatesRelationEndpoints() async throws {
        let store = try makeStore()
        let result = try await store.add(KnowledgeAddRequest(
            entities: [entity("MergeQueue", type: "component")],
            relations: [KnowledgeRelationUpsert(
                from: "MergeQueue", to: "WorktreeStore", type: "depends_on")]))

        #expect(result.createdEntities == ["MergeQueue"])
        #expect(result.autoCreatedEntities == ["WorktreeStore"])
        #expect(result.addedRelations == 1)

        let found = try await store.get(KnowledgeGetRequest(names: ["WorktreeStore"]))
        #expect(detail(found, "WorktreeStore")?.type == "")
    }

    // MARK: - search

    @Test func searchRanksNameMatchesAboveObservationMatches() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("Sink", observations: ["Writes into the cache on flush."]),
            entity("CacheWarmer", type: "component"),
            entity("Cache", type: "component"),
        ]))

        let result = try await store.search(KnowledgeSearchRequest(query: "cache"))
        #expect(result.matches.map(\.name) == ["Cache", "CacheWarmer", "Sink"])
        #expect(result.totalEntityCount == 3)
        #expect(result.overview == nil)
        #expect(result.typeIndex == nil)
    }

    // MARK: - get

    @Test func getReturnsRelationsInBothDirections() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                entity("Hub", type: "component"),
                entity("Downstream", type: "component"),
                entity("Upstream", type: "decision"),
            ],
            relations: [
                KnowledgeRelationUpsert(from: "Hub", to: "Downstream", type: "depends_on"),
                KnowledgeRelationUpsert(from: "Upstream", to: "Hub", type: "motivates"),
            ]))

        let hub = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["Hub"])), "Hub"))
        #expect(hub.relations.count == 2)
        let outgoing = try #require(hub.relations.first { $0.direction == .outgoing })
        #expect(outgoing.type == "depends_on")
        #expect(outgoing.neighborName == "Downstream")
        #expect(outgoing.neighborType == "component")
        let incoming = try #require(hub.relations.first { $0.direction == .incoming })
        #expect(incoming.type == "motivates")
        #expect(incoming.neighborName == "Upstream")
        #expect(incoming.neighborType == "decision")
    }

    // MARK: - edit

    @Test func editDeleteEntityCascades() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                entity("MergeQueue", observations: ["Serializes merges."],
                       anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
                entity("WorktreeStore"),
            ],
            relations: [KnowledgeRelationUpsert(
                from: "MergeQueue", to: "WorktreeStore", type: "depends_on")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .deleteEntity(name: "MergeQueue"),
        ]))
        #expect(result.appliedCount == 1)

        let digest = try await store.digest()
        #expect(digest.entityCount == 1)
        #expect(digest.observationCount == 0)
        #expect(digest.relationCount == 0)
    }

    @Test func editMergesEntitiesKeepingProvenance() async throws {
        let store = try makeStore()
        _ = try await store.add(
            KnowledgeAddRequest(
                entities: [
                    entity(
                        "Merge queue", type: "component", observations: ["Serializes merges."],
                        anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift", detail: "the actor")]),
                    entity("MergeQueue", observations: ["Backed by GRDB."]),
                    entity("WorktreeStore"),
                ],
                relations: [
                    KnowledgeRelationUpsert(
                        from: "Merge queue", to: "WorktreeStore", type: "depends_on"),
                ]),
            sessionID: "session-1")
        let source = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["Merge queue"])), "Merge queue"))
        let movedID = source.observations[0].id

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .mergeEntities(source: "merge queue", into: "MergeQueue"),
        ]))
        #expect(result.appliedCount == 1)

        let after = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        // The survivor keeps its own name; everything the source held is now hanging off it.
        #expect(after.observations.map(\.text).sorted() == ["Backed by GRDB.", "Serializes merges."])
        #expect(after.anchors.map(\.path) == ["Sources/A.swift"])
        #expect(after.relations.map(\.neighborName) == ["WorktreeStore"])
        // An untyped survivor adopts the source's type rather than losing it.
        #expect(after.type == "component")
        // A move, not a copy: the observation keeps its id and the session that first wrote it.
        #expect(after.observations.contains { $0.id == movedID })
        #expect(try await store.observationSession(id: movedID) == "session-1")
        // And the source is gone, with nothing stranded behind it.
        let gone = try await store.get(KnowledgeGetRequest(names: ["Merge queue"]))
        #expect(detail(gone, "Merge queue") == nil)
        let digest = try await store.digest()
        #expect(digest.entityCount == 2)
        #expect(digest.observationCount == 2)
        #expect(digest.relationCount == 1)
    }

    @Test func editContinuesPastAFailureWithoutLosingEarlierWork() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .setEntityType(name: "MergeQueue", type: "component"),
            .deleteEntity(name: "Ghost"),
            .addAnchor(entity: "MergeQueue", path: "Sources/A.swift", detail: nil),
        ]))
        #expect(result.outcomes.map(\.isApplied) == [true, false, true])
        if case .failed(let reason) = result.outcomes[1] {
            #expect(reason.contains("Ghost"))
        } else {
            Issue.record("expected the middle operation to fail")
        }

        let merge = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        #expect(merge.type == "component")
        #expect(merge.anchors.map(\.path) == ["Sources/A.swift"])
    }

    // MARK: - digest

    // MARK: - persistence

    @Test func aReopenedStoreSeesEverythingWrittenBefore() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knowledge-store-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("knowledge.sqlite").path

        let first = try KnowledgeStore(databasePath: path, now: TestClock().now)
        _ = try await first.add(
            KnowledgeAddRequest(
                entities: [entity("MergeQueue", type: "component",
                                  observations: ["Serializes merges."])],
                relations: [KnowledgeRelationUpsert(
                    from: "MergeQueue", to: "WorktreeStore", type: "depends_on")]),
            sessionID: "session-1")
        try await first.close()

        // Re-running the migrator over a populated file must be a no-op, not a reset.
        let second = try KnowledgeStore(databasePath: path, now: TestClock().now)
        let digest = try await second.digest()
        #expect(digest.entityCount == 2)
        #expect(digest.observationCount == 1)
        #expect(digest.relationCount == 1)
        // And the index still answers queries against rows written by the previous connection.
        let search = try await second.search(KnowledgeSearchRequest(query: "serializes"))
        #expect(search.matches.map(\.name) == ["MergeQueue"])
        try await second.close()
    }

    // MARK: - FTS5 / LIKE parity

    // MARK: - name folding

    // MARK: - add result invariants

    // MARK: - cascade recency

    // MARK: - manager

}
