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

    @Test func addReportsExistingEntitiesAndSkipsDuplicates() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", type: "component", observations: ["Serializes merges."],
                   anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
        ]))
        let second = try await store.add(KnowledgeAddRequest(entities: [
            entity(
                "mergequeue", observations: ["Serializes merges.", "Uses WAL."],
                anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
        ]))

        #expect(second.createdEntities.isEmpty)
        #expect(second.existingEntities == ["MergeQueue"])
        #expect(second.addedObservations == 1)
        #expect(second.skippedDuplicateObservations == 1)
        #expect(second.addedAnchors == 0)
    }

    @Test func anchorPathsReturnsDistinctSortedFileIndex() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("Zed", anchors: [
                KnowledgeAnchorUpsert(path: "Sources/Z.swift"),
                KnowledgeAnchorUpsert(path: "Sources/A.swift"),
            ]),
            entity("Another", anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
        ]))

        #expect(try await store.anchorPaths() == ["Sources/A.swift", "Sources/Z.swift"])
    }

    @Test func addNeverReclassifiesAnExistingEntity() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", type: "component"),
        ]))
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", type: "decision"),
        ]))

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeQueue"]))
        #expect(detail(found, "MergeQueue")?.type == "component")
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

    @Test func addSkipsDuplicateRelationTriples() async throws {
        let store = try makeStore()
        let request = KnowledgeAddRequest(relations: [
            KnowledgeRelationUpsert(from: "A", to: "B", type: "depends_on"),
        ])
        _ = try await store.add(request)
        let second = try await store.add(request)

        #expect(second.addedRelations == 0)
        #expect(second.skippedDuplicateRelations == 1)
        // The endpoints exist now, so nothing is auto-created the second time round.
        #expect(second.autoCreatedEntities.isEmpty)
        #expect(second.existingEntities.isEmpty)
    }

    @Test func addSurfacesConnectivityDebtUntilTheEntityIsLinked() async throws {
        let store = try makeStore()
        let standalone = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", type: "component"),
        ]))
        #expect(standalone.unlinkedEntityCount == 1)
        #expect(standalone.unlinkedEntities == ["MergeQueue"])

        let linked = try await store.add(KnowledgeAddRequest(
            entities: [entity("WorktreeMerge", type: "component")],
            relations: [KnowledgeRelationUpsert(
                from: "MergeQueue", to: "WorktreeMerge", type: "serializes")]))
        #expect(linked.unlinkedEntityCount == 0)
        #expect(linked.unlinkedEntities.isEmpty)
    }

    @Test func editSurfacesNeighborsDisconnectedByRelationDeletion() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [entity("A"), entity("B")],
            relations: [KnowledgeRelationUpsert(from: "A", to: "B", type: "depends_on")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .deleteRelation(from: "A", to: "B", type: "depends_on"),
        ]))
        #expect(result.unlinkedEntityCount == 2)
        #expect(Set(result.unlinkedEntities) == ["A", "B"])
    }

    @Test func addStampsProvenance() async throws {
        let store = try makeStore()
        _ = try await store.add(
            KnowledgeAddRequest(
                entities: [entity("MergeQueue", observations: ["Serializes merges."])],
                relations: [KnowledgeRelationUpsert(
                    from: "MergeQueue", to: "WorktreeStore", type: "depends_on")]),
            sessionID: "session-42")

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeQueue"]))
        let observationID = try #require(detail(found, "MergeQueue")?.observations.first?.id)
        #expect(try await store.observationSession(id: observationID) == "session-42")
        #expect(try await store.relationSession(
            from: "MergeQueue", to: "WorktreeStore", type: "depends_on") == "session-42")
    }

    @Test func addTouchesUpdatedAtOnlyWhenContentChanges() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", observations: ["Serializes merges."]),
        ]))
        let first = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))

        // A no-op add (every observation already present) leaves the timestamp alone.
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", observations: ["Serializes merges."]),
        ]))
        let unchanged = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        #expect(unchanged.updatedAt == first.updatedAt)

        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", observations: ["Uses WAL."]),
        ]))
        let touched = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        #expect(touched.updatedAt > first.updatedAt)
        #expect(touched.createdAt == first.createdAt)
    }

    @Test func entityNamesAreUniqueCaseInsensitively() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MERGEQUEUE")]))

        #expect(try await store.digest().entityCount == 1)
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

    @Test func searchMatchesTypeText() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("PickWAL", type: "decision"),
            entity("Unrelated", type: "component"),
        ]))

        let result = try await store.search(KnowledgeSearchRequest(query: "decision"))
        #expect(result.matches.map(\.name) == ["PickWAL"])
    }

    @Test func searchFiltersByEntityType() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("CacheWarmer", type: "component"),
            entity("CachePolicy", type: "decision"),
        ]))

        let result = try await store.search(
            KnowledgeSearchRequest(query: "cache", entityType: "DECISION"))
        #expect(result.matches.map(\.name) == ["CachePolicy"])
    }

    @Test func searchFiltersByAnchorPath() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("CacheWarmer", anchors: [
                KnowledgeAnchorUpsert(path: "Sources/NucleicCore/CacheWarmer.swift"),
            ]),
            entity("CachePolicy", anchors: [KnowledgeAnchorUpsert(path: "docs/CACHE.md")]),
        ]))

        let result = try await store.search(
            KnowledgeSearchRequest(query: "cache", path: "Sources/NucleicCore"))
        #expect(result.matches.map(\.name) == ["CacheWarmer"])
    }

    @Test func searchAppliesTheClampedLimit() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: (1...5).map {
            entity("Cache\($0)", type: "component")
        }))

        let limited = try await store.search(KnowledgeSearchRequest(query: "cache", limit: 2))
        #expect(limited.matches.count == 2)
        #expect(limited.totalEntityCount == 5)

        // The request clamps an over-large limit to `maxLimit`; the store honors whatever survives.
        let huge = try await store.search(KnowledgeSearchRequest(query: "cache", limit: 5_000))
        #expect(huge.matches.count == 5)
    }

    @Test func searchLeadsWithMatchedObservationsAndCapsThem() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("Widget", observations: (1...6).map { "plain observation \($0)" }
                   + ["the zebra case is special"]),
        ]))

        let result = try await store.search(KnowledgeSearchRequest(query: "zebra"))
        let match = try #require(result.matches.first)
        #expect(match.observationCount == 7)
        #expect(match.observations.count == KnowledgeSearchMatch.observationLimit)
        #expect(match.observations.first?.text == "the zebra case is special")
        // Then the newest of the rest, most recent first.
        #expect(match.observations.dropFirst().first?.text == "plain observation 6")
    }

    @Test func searchCountsRelationsInBothDirections() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [entity("Hub", type: "component")],
            relations: [
                KnowledgeRelationUpsert(from: "Hub", to: "A", type: "depends_on"),
                KnowledgeRelationUpsert(from: "B", to: "Hub", type: "depends_on"),
            ]))

        let result = try await store.search(KnowledgeSearchRequest(query: "Hub"))
        #expect(result.matches.first?.relationCount == 2)
    }

    @Test func searchReturnsNothingForAnUnknownQuery() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.search(KnowledgeSearchRequest(query: "nonexistent"))
        #expect(result.matches.isEmpty)
        #expect(result.totalEntityCount == 1)
    }

    @Test func overviewSearchReturnsDigestAndTypeIndex() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue", type: "component", observations: ["Serializes merges."]),
            entity("Cache", type: "component"),
            entity("PickWAL", type: "decision"),
        ]))

        let result = try await store.search(KnowledgeSearchRequest(query: "   "))
        #expect(result.matches.isEmpty)
        #expect(result.totalEntityCount == 3)
        let overview = try #require(result.overview)
        #expect(overview.entityCount == 3)
        #expect(overview.observationCount == 1)
        let index = try #require(result.typeIndex)
        let components = try #require(index.first { $0.type == "component" })
        #expect(components.names == ["Cache", "MergeQueue"])
        #expect(index.contains { $0.type == "decision" && $0.names == ["PickWAL"] })
    }

    @Test func overviewSearchOnAnEmptyGraphIsEmptyButWellFormed() async throws {
        let store = try makeStore()
        let result = try await store.search(KnowledgeSearchRequest())

        #expect(result.matches.isEmpty)
        #expect(result.totalEntityCount == 0)
        #expect(result.overview?.isEmpty == true)
        #expect(result.typeIndex?.isEmpty == true)
    }

    @Test func overviewSearchWithAFilterListsThatSlice() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("PickWAL", type: "decision"),
            entity("Cache", type: "component"),
        ]))

        let result = try await store.search(KnowledgeSearchRequest(entityType: "decision"))
        #expect(result.matches.map(\.name) == ["PickWAL"])
        // Still an overview: the digest and index come along.
        #expect(result.overview?.entityCount == 2)
        #expect(result.typeIndex?.isEmpty == false)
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

    @Test func getIsCaseInsensitiveAndPreservesRequestOrder() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue"), entity("Cache"),
        ]))

        let result = try await store.get(
            KnowledgeGetRequest(names: ["cache", "MERGEQUEUE", "Ghost"]))
        #expect(result.entries.map(\.requestedName) == ["Cache", "MergeQueue", "Ghost"])
        if case .notFound = result.entries[2] {} else {
            Issue.record("expected the third entry to be a miss")
        }
    }

    @Test func getSuggestsNearestNamesOnAMiss() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue"), entity("MergeQueueMetrics"), entity("Cache"),
        ]))

        let result = try await store.get(KnowledgeGetRequest(names: ["MergeQeue"]))
        guard case .notFound(let name, let suggestions) = result.entries[0] else {
            Issue.record("expected a miss"); return
        }
        #expect(name == "MergeQeue")
        #expect(suggestions.contains("MergeQueue"))
        #expect(!suggestions.contains("Cache"))
        #expect(suggestions.count <= KnowledgeStore.suggestionLimit)
    }

    // MARK: - edit

    @Test func editRenamesAnEntity() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "mergequeue", newName: "MergeCoordinator"),
        ]))
        #expect(result.appliedCount == 1)
        #expect(result.outcomes.first == .applied(
            description: "renamed MergeQueue -> MergeCoordinator"))

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeCoordinator"]))
        #expect(detail(found, "MergeCoordinator") != nil)
    }

    @Test func editRenameFailsOnACaseInsensitiveCollision() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("MergeQueue"), entity("Cache"),
        ]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "MergeQueue", newName: "cache"),
        ]))
        #expect(result.failedCount == 1)

        // Re-casing an entity to itself is not a collision.
        let recase = try await store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "MergeQueue", newName: "MERGEQUEUE"),
        ]))
        #expect(recase.appliedCount == 1)
    }

    @Test func editSetsEntityType() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .setEntityType(name: "MergeQueue", type: "component"),
        ]))
        #expect(result.appliedCount == 1)

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeQueue"]))
        #expect(detail(found, "MergeQueue")?.type == "component")
    }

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

    @Test func editMergeDropsDuplicatesAndEdgesBetweenTheTwo() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                entity(
                    "Old", observations: ["Shared fact.", "Only on the source."],
                    anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
                entity(
                    "New", observations: ["Shared fact."],
                    anchors: [KnowledgeAnchorUpsert(path: "Sources/A.swift")]),
                entity("Cache"),
            ],
            relations: [
                // The "these two are related" link the merge is about to make vacuous.
                KnowledgeRelationUpsert(from: "Old", to: "New", type: "related_to"),
                // A link both ends already have: one row survives, not two.
                KnowledgeRelationUpsert(from: "Old", to: "Cache", type: "depends_on"),
                KnowledgeRelationUpsert(from: "New", to: "Cache", type: "depends_on"),
            ]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .mergeEntities(source: "Old", into: "New"),
        ]))
        #expect(result.appliedCount == 1)

        let after = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["New"])), "New"))
        #expect(after.observations.map(\.text).sorted() == ["Only on the source.", "Shared fact."])
        #expect(after.anchors.count == 1)
        #expect(after.relations.map(\.neighborName) == ["Cache"])
        let digest = try await store.digest()
        #expect(digest.relationCount == 1)
    }

    @Test func editMergeRefusesToFoldAnEntityIntoItself() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            // Same entity, different spelling — the store folds names, so this is a self-merge.
            .mergeEntities(source: "mergequeue", into: "MergeQueue"),
            .mergeEntities(source: "Ghost", into: "MergeQueue"),
        ]))
        #expect(result.failedCount == 2)
        #expect(try await store.digest().entityCount == 1)
    }

    @Test func editUpdatesAndDeletesObservations() async throws {
        let store = try makeStore()
        _ = try await store.add(
            KnowledgeAddRequest(entities: [
                entity("MergeQueue", observations: ["Serialises merges.", "Uses WAL."]),
            ]),
            sessionID: "session-1")
        let before = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        let first = before.observations[0].id
        let second = before.observations[1].id

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .updateObservation(id: first, text: "Serializes merges."),
            .deleteObservation(id: second),
            .deleteObservation(id: 9_999),
        ]))
        #expect(result.appliedCount == 2)
        #expect(result.failedCount == 1)

        let after = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["MergeQueue"])), "MergeQueue"))
        #expect(after.observations.map(\.text) == ["Serializes merges."])
        // An in-place correction keeps the id and the provenance of the original claim.
        #expect(after.observations[0].id == first)
        #expect(try await store.observationSession(id: first) == "session-1")
        #expect(after.updatedAt > before.updatedAt)
    }

    @Test func editDeletesARelationByName() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(relations: [
            KnowledgeRelationUpsert(from: "MergeQueue", to: "WorktreeStore", type: "depends_on"),
        ]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .deleteRelation(from: "mergequeue", to: "worktreestore", type: "depends_on"),
            .deleteRelation(from: "MergeQueue", to: "WorktreeStore", type: "depends_on"),
        ]))
        #expect(result.appliedCount == 1)
        #expect(result.failedCount == 1)
        #expect(try await store.digest().relationCount == 0)
    }

    @Test func editAddsAndRemovesAnchors() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .addAnchor(entity: "MergeQueue", path: "Sources/A.swift", detail: "the actor"),
            .addAnchor(entity: "MergeQueue", path: "Sources/A.swift", detail: nil),
            .removeAnchor(entity: "MergeQueue", path: "Sources/A.swift"),
            .removeAnchor(entity: "MergeQueue", path: "Sources/A.swift"),
        ]))
        #expect(result.outcomes.map(\.isApplied) == [true, false, true, false])

        let found = try await store.get(KnowledgeGetRequest(names: ["MergeQueue"]))
        #expect(detail(found, "MergeQueue")?.anchors.isEmpty == true)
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

    @Test func digestOrdersTypeCountsAndRecency() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("PickWAL", type: "decision"),
            entity("Cache", type: "component"),
            entity("MergeQueue", type: "component", observations: ["Serializes merges."]),
            entity("Sink", type: "component"),
        ]))
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("PickWAL", observations: ["WAL beats a rollback journal here."]),
        ]))

        let digest = try await store.digest()
        #expect(digest.entityCount == 4)
        #expect(digest.observationCount == 2)
        #expect(digest.typeCounts.map(\.type) == ["component", "decision"])
        #expect(digest.typeCounts.first?.count == 3)
        // The second add touched PickWAL, so it is the most recently updated entity.
        #expect(digest.recentlyUpdated.first?.name == "PickWAL")
        #expect(digest.recentlyUpdated.count == 4)
    }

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

    /// The fixture both search paths are asked about: diacritics, mixed case, and the characters
    /// LIKE would otherwise read as wildcards.
    private func parityFixture() -> KnowledgeAddRequest {
        KnowledgeAddRequest(
            entities: [
                entity("Café", type: "component", observations: ["Serves café au lait."]),
                entity("CacheWarmer", type: "component",
                       observations: ["Warms the cache on boot.", "100% of keys, cache_hit only."]),
                entity("Sink", observations: ["Unrelated."]),
            ],
            relations: [KnowledgeRelationUpsert(from: "Café", to: "Sink", type: "feeds")])
    }

    /// Every match of a search, flattened to something two stores can be compared on.
    private func shape(_ result: KnowledgeSearchResult) -> [String] {
        result.matches.map { match in
            "\(match.name)|\(match.type)|\(match.observationCount)|"
                + match.observations.map(\.text).joined(separator: "~")
        }
    }

    @Test func searchAnswersIdenticallyWithAndWithoutTheFullTextIndex() async throws {
        let indexed = try KnowledgeStore.inMemory(now: TestClock().now)
        let plain = try KnowledgeStore.inMemoryWithoutFullTextIndex(now: TestClock().now)
        // Otherwise both stores would be running the same path and the comparison would be empty.
        let indexedUsesFTS = await indexed.ftsEnabled, plainUsesFTS = await plain.ftsEnabled
        #expect(indexedUsesFTS)
        #expect(!plainUsesFTS)
        _ = try await indexed.add(parityFixture())
        _ = try await plain.add(parityFixture())

        // `cafe` is the case the index gets wrong on its own: unicode61 folds the accent away and
        // reports `café` as a hit, which the contract does not consider a match.
        for query in ["cafe", "café", "CAFÉ", "Café au", "cache", "100%", "cache_hit", "warms"] {
            let withIndex = try await indexed.search(KnowledgeSearchRequest(query: query))
            let without = try await plain.search(KnowledgeSearchRequest(query: query))
            #expect(shape(withIndex) == shape(without), "results differ for \(query)")
        }
    }

    @Test func searchDoesNotFoldDiacriticsOnEitherPath() async throws {
        for store in [
            try KnowledgeStore.inMemory(now: TestClock().now),
            try KnowledgeStore.inMemoryWithoutFullTextIndex(now: TestClock().now),
        ] {
            _ = try await store.add(parityFixture())

            // Neither the name nor the observation is reachable by the unaccented spelling —
            // the index would report both, its tokenizer having thrown the accent away.
            #expect(try await store.search(KnowledgeSearchRequest(query: "cafe")).matches.isEmpty)
            #expect(try await store.search(KnowledgeSearchRequest(query: "cafe lait")).matches
                .map(\.name) == ["Café"])  // via `lait` alone; `cafe` still matches nothing.
            // …and the accented spelling finds it in any case.
            #expect(try await store.search(KnowledgeSearchRequest(query: "CAFÉ")).matches
                .map(\.name) == ["Café"])
            let phrase = try await store.search(KnowledgeSearchRequest(query: "café au"))
            #expect(phrase.matches.map(\.name) == ["Café"])
            #expect(phrase.matches.first?.observations.first?.text == "Serves café au lait.")
        }
    }

    @Test func searchTreatsLikeWildcardsAsLiteralsOnEitherPath() async throws {
        for store in [
            try KnowledgeStore.inMemory(now: TestClock().now),
            try KnowledgeStore.inMemoryWithoutFullTextIndex(now: TestClock().now),
        ] {
            _ = try await store.add(parityFixture())

            #expect(try await store.search(KnowledgeSearchRequest(query: "100%")).matches
                .map(\.name) == ["CacheWarmer"])
            #expect(try await store.search(KnowledgeSearchRequest(query: "cache_hit")).matches
                .map(\.name) == ["CacheWarmer"])
            // `_` is LIKE's single-character wildcard; escaped, it cannot match the space.
            #expect(try await store.search(KnowledgeSearchRequest(query: "cache_on")).matches
                .isEmpty)
        }
    }

    // MARK: - name folding

    @Test func entityNamesFoldUnicodeCaseNotJustASCII() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("Café", type: "component", observations: ["Serves coffee."]),
        ]))
        let second = try await store.add(KnowledgeAddRequest(entities: [
            entity("CAFÉ", type: "decision", observations: ["Also serves tea."]),
        ]))

        // One entity, keeping the casing and the type it was created with.
        #expect(second.createdEntities.isEmpty)
        #expect(second.existingEntities == ["Café"])
        #expect(try await store.digest().entityCount == 1)
        let found = try #require(
            detail(try await store.get(KnowledgeGetRequest(names: ["cAfÉ"])), "Café"))
        #expect(found.type == "component")
        #expect(found.observations.count == 2)
    }

    @Test func editRoutesEveryNamedEntityThroughTheSameFold() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("Café"), entity("Latte")]))

        // A rename onto another entity's name collides across the fold, then the same entity is
        // reachable by any spelling for every other operation.
        let collision = try await store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "Latte", newName: "CAFÉ"),
        ]))
        #expect(collision.failedCount == 1)

        let applied = try await store.edit(KnowledgeEditRequest(operations: [
            .setEntityType(name: "CAFÉ", type: "component"),
            .addAnchor(entity: "cafÉ", path: "Sources/Cafe.swift", detail: nil),
            .renameEntity(name: "café", newName: "CAFÉ BAR"),
            .deleteEntity(name: "café bar"),
        ]))
        #expect(applied.outcomes.map(\.isApplied) == [true, true, true, true])
        #expect(try await store.digest().entityCount == 1)
        #expect(detail(try await store.get(KnowledgeGetRequest(names: ["Latte"])), "Latte") != nil)
    }

    @Test func aRenamedEntityIsFoundUnderItsNewNameOnly() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("Café")]))
        _ = try await store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "café", newName: "Kaffee"),
        ]))

        let result = try await store.get(KnowledgeGetRequest(names: ["CAFÉ", "kaffee"]))
        guard case .notFound = result.entries[0] else {
            Issue.record("the old name should no longer resolve"); return
        }
        #expect(detail(result, "Kaffee") != nil)
    }

    // MARK: - add result invariants

    @Test func addReportsARepeatedNameInExactlyOneList() async throws {
        let store = try makeStore()
        let result = try await store.add(KnowledgeAddRequest(
            entities: [
                entity("MergeQueue", type: "component", observations: ["Serializes merges."]),
                entity("mergequeue", observations: ["Uses WAL."]),
                entity("MERGEQUEUE", observations: ["Serializes merges."]),
            ],
            relations: [KnowledgeRelationUpsert(
                from: "MergeQueue", to: "WorktreeStore", type: "depends_on")]))

        #expect(result.createdEntities == ["MergeQueue"])
        #expect(result.existingEntities.isEmpty)
        #expect(result.autoCreatedEntities == ["WorktreeStore"])
        #expect(result.addedObservations == 2)
        #expect(result.skippedDuplicateObservations == 1)

        // The invariant itself: no name in two lists, and none twice in one.
        let all = result.createdEntities + result.existingEntities + result.autoCreatedEntities
        #expect(Set(all.map { $0.lowercased() }).count == all.count)

        // And a second call reports the same entity as existing, exactly once.
        let again = try await store.add(KnowledgeAddRequest(entities: [
            entity("mergequeue", observations: ["Backed by GRDB."]),
            entity("MergeQueue", observations: ["Backed by GRDB."]),
        ]))
        #expect(again.createdEntities.isEmpty)
        #expect(again.existingEntities == ["MergeQueue"])
    }

    @Test func addDoesNotReportARelationEndpointItAlreadyCreated() async throws {
        let store = try makeStore()
        let result = try await store.add(KnowledgeAddRequest(
            entities: [entity("MergeQueue", type: "component")],
            relations: [KnowledgeRelationUpsert(
                from: "mergequeue", to: "MergeQueue", type: "supersedes")]))

        #expect(result.createdEntities == ["MergeQueue"])
        #expect(result.existingEntities.isEmpty)
        #expect(result.autoCreatedEntities.isEmpty)
        #expect(result.addedRelations == 1)
    }

    // MARK: - cascade recency

    @Test func deletingAnEntityTouchesTheNeighborsItLeavesBehind() async throws {
        let store = try makeStore()
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                entity("Hub"), entity("Downstream"), entity("Upstream"), entity("Bystander"),
            ],
            relations: [
                KnowledgeRelationUpsert(from: "Hub", to: "Downstream", type: "depends_on"),
                KnowledgeRelationUpsert(from: "Upstream", to: "Hub", type: "motivates"),
                KnowledgeRelationUpsert(from: "Hub", to: "Hub", type: "supersedes"),
            ]))
        // Bystander is the most recently touched entity going in, so any reordering is the delete's.
        _ = try await store.add(KnowledgeAddRequest(entities: [
            entity("Bystander", observations: ["Not attached to anything."]),
        ]))
        #expect(try await store.digest().recentlyUpdated.first?.name == "Bystander")

        let result = try await store.edit(KnowledgeEditRequest(operations: [
            .deleteEntity(name: "hub"),
        ]))
        #expect(result.appliedCount == 1)

        // Both surviving endpoints moved to the front; the bystander did not.
        let digest = try await store.digest()
        #expect(Set(digest.recentlyUpdated.prefix(2).map(\.name)) == ["Downstream", "Upstream"])
        #expect(digest.recentlyUpdated.map(\.name).last == "Bystander")
        // Same instant for both, since one operation is one stamp.
        #expect(digest.recentlyUpdated[0].updatedAt == digest.recentlyUpdated[1].updatedAt)
        #expect(digest.entityCount == 3)
        #expect(digest.relationCount == 0)
    }

    // MARK: - manager

    @Test func managerCachesOneStorePerProjectAndRemovesIt() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knowledge-manager-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = KnowledgeStoreManager()
        await manager.setRootDirectory(root)
        let projectID = ProjectID.generate()

        let store = try await manager.store(for: projectID)
        _ = try await store.add(KnowledgeAddRequest(entities: [entity("MergeQueue")]))
        let again = try await manager.store(for: projectID)
        #expect(try await again.digest().entityCount == 1)

        let path = await manager.databasePath(for: projectID)
        #expect(path.hasSuffix("projects/\(projectID.rawValue)/knowledge.sqlite"))
        #expect(FileManager.default.fileExists(atPath: path))

        await manager.removeStore(for: projectID)
        // A fresh store for the same project starts empty.
        let reopened = try await manager.store(for: projectID)
        #expect(try await reopened.digest().entityCount == 0)
    }

    @Test func managerAnchorLookupDoesNotCreateAnAbsentGraph() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("knowledge-manager-anchor-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = KnowledgeStoreManager()
        await manager.setRootDirectory(root)
        let projectID = ProjectID.generate()

        #expect(try await manager.existingAnchorPaths(for: projectID).isEmpty)
        let path = await manager.databasePath(for: projectID)
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
