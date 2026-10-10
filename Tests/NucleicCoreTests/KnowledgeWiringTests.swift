import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The wiring between a project's ``KnowledgeStore`` and the session that uses it: the four tool
/// closures AppStore installs on a controller (``KnowledgeWiring``), and the environment-briefing
/// paragraph those sessions carry (``SessionController/knowledgeSystemPrompt(briefing:)``).
///
/// The store itself is covered by `KnowledgeStoreTests`; what is under test here is only the
/// bridge — that each tool reaches the right store method, that provenance is stamped, that a
/// store failure comes back as a readable `.failed` rather than a thrown error, and that a
/// digest that can't be read simply costs the briefing its paragraph.
@Suite("Knowledge wiring — tool handlers and briefing")
struct KnowledgeWiringTests {
    private static let session = SessionID(rawValue: "session-under-test")

    /// Handlers over a live in-memory store, built exactly as AppStore builds them.
    private func makeHandlers(
        _ store: KnowledgeStore, sessionID: SessionID = KnowledgeWiringTests.session
    ) -> KnowledgeToolHandlers {
        KnowledgeWiring.handlers(resolveStore: { store }, sessionID: sessionID)
    }

    /// Handlers whose store never resolves — the shape a project whose SQLite file won't open has.
    private func failingHandlers() -> KnowledgeToolHandlers {
        KnowledgeWiring.handlers(
            resolveStore: { throw ResolveFailure() }, sessionID: Self.session)
    }

    private struct ResolveFailure: Error, CustomStringConvertible {
        var description: String { "knowledge store unavailable" }
    }

    // MARK: - Routing

    @Test func addRoutesToTheStoreAndSearchSeesIt() async throws {
        let store = try KnowledgeStore.inMemory()
        let handlers = makeHandlers(store)

        let added = await handlers.add(KnowledgeAddRequest(
            entities: [KnowledgeEntityUpsert(
                name: "MergeQueue", type: "component",
                observations: ["Serializes worktree merges."],
                anchors: [KnowledgeAnchorUpsert(
                    path: "Sources/NucleicCore/MergeQueue.swift", detail: nil)])],
            relations: [KnowledgeRelationUpsert(
                from: "MergeQueue", to: "WorktreeMerge", type: "depends_on")]))
        guard case .result(let addResult) = added else {
            Issue.record("add did not return a result: \(added)")
            return
        }
        #expect(addResult.createdEntities == ["MergeQueue"])
        #expect(addResult.autoCreatedEntities == ["WorktreeMerge"])
        #expect(addResult.addedRelations == 1)

        let searched = await handlers.search(KnowledgeSearchRequest(query: "merges"))
        guard case .result(let searchResult) = searched else {
            Issue.record("search did not return a result: \(searched)")
            return
        }
        #expect(searchResult.matches.map(\.name) == ["MergeQueue"])
    }

    @Test func getRoutesToTheStore() async throws {
        let store = try KnowledgeStore.inMemory()
        let handlers = makeHandlers(store)
        _ = await handlers.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "MergeQueue", type: "component"),
        ]))

        let got = await handlers.get(KnowledgeGetRequest(names: ["MergeQueue", "Nonexistent"]))
        guard case .result(let result) = got else {
            Issue.record("get did not return a result: \(got)")
            return
        }
        #expect(result.entries.map(\.requestedName) == ["MergeQueue", "Nonexistent"])
        if case .notFound = result.entries[0] { Issue.record("MergeQueue should have been found") }
        if case .found = result.entries[1] { Issue.record("Nonexistent should not have been found") }
    }

    @Test func editRoutesToTheStore() async throws {
        let store = try KnowledgeStore.inMemory()
        let handlers = makeHandlers(store)
        _ = await handlers.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "MergeQueue", type: "component"),
        ]))

        let edited = await handlers.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "MergeQueue", newName: "MergeCoordinator"),
            .deleteObservation(id: 9_999),
        ]))
        guard case .result(let result) = edited else {
            Issue.record("edit did not return a result: \(edited)")
            return
        }
        // The batch ran: the rename applied, and the stale id failed on its own without taking
        // the rename with it.
        #expect(result.appliedCount == 1)
        #expect(result.failedCount == 1)

        let got = await handlers.get(KnowledgeGetRequest(names: ["MergeCoordinator"]))
        guard case .result(let getResult) = got, case .found = getResult.entries[0] else {
            Issue.record("the rename did not reach the store: \(got)")
            return
        }
    }

    // MARK: - Provenance

    @Test func addStampsTheSessionOnObservations() async throws {
        let store = try KnowledgeStore.inMemory()
        let handlers = makeHandlers(store, sessionID: SessionID(rawValue: "abc-123"))
        _ = await handlers.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(
                name: "MergeQueue", type: "component",
                observations: ["Serializes worktree merges."]),
        ]))

        let searched = await handlers.search(KnowledgeSearchRequest(query: "merges"))
        guard case .result(let result) = searched,
              let observation = result.matches.first?.observations.first
        else {
            Issue.record("no observation came back to identify: \(searched)")
            return
        }
        #expect(try await store.observationSession(id: observation.id) == "abc-123")
    }

    // MARK: - Failure mapping

    @Test func aStoreThatWillNotResolveFailsEveryToolReadably() async throws {
        let handlers = failingHandlers()

        guard case .failed(let searchMessage) = await handlers.search(KnowledgeSearchRequest())
        else {
            Issue.record("search should have failed")
            return
        }
        #expect(searchMessage.contains("knowledge store unavailable"))

        guard case .failed = await handlers.get(KnowledgeGetRequest(names: ["MergeQueue"])) else {
            Issue.record("get should have failed")
            return
        }
        guard case .failed = await handlers.add(KnowledgeAddRequest()) else {
            Issue.record("add should have failed")
            return
        }
        guard case .failed = await handlers.edit(
            KnowledgeEditRequest(operations: [.deleteEntity(name: "MergeQueue")]))
        else {
            Issue.record("edit should have failed")
            return
        }
    }

    // MARK: - Digest provider

    @Test func digestProviderRendersTheBriefing() async throws {
        let store = try KnowledgeStore.inMemory()
        let handlers = makeHandlers(store)
        _ = await handlers.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(
                name: "MergeQueue", type: "component",
                observations: ["Serializes worktree merges."]),
        ]))

        let briefing = await KnowledgeWiring.digestProvider(resolveStore: { store })()
        let text = try #require(briefing)
        #expect(text.contains("MergeQueue"))
        #expect(text.contains("nucleic_knowledge_search"))
    }

    @Test func digestProviderReturnsNilWhenTheStoreIsUnavailable() async {
        let provider = KnowledgeWiring.digestProvider(resolveStore: { throw ResolveFailure() })
        #expect(await provider() == nil)
    }

    @Test func anEmptyGraphStillBriefs() async throws {
        let store = try KnowledgeStore.inMemory()
        let briefing = await KnowledgeWiring.digestProvider(resolveStore: { store })()
        let text = try #require(briefing)
        // The empty graph is exactly the case that needs telling — a session never told the store
        // exists will never seed it.
        #expect(text.contains("knowledge graph"))
        #expect(text.contains("empty"))
        #expect(text.contains("`feature`"))
        #expect(text.contains("implementation progress"))
    }

    @Test func briefingAutomaticallyCarriesNamesAndConnectivityDebt() async throws {
        let store = try KnowledgeStore.inMemory()
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: "MergeQueue", type: "component"),
            KnowledgeEntityUpsert(name: "PickWAL", type: "decision"),
        ]))

        let briefing = await KnowledgeWiring.digestProvider(resolveStore: { store })()
        let text = try #require(briefing)
        #expect(text.contains("known entities by type"))
        #expect(text.contains("component: MergeQueue"))
        #expect(text.contains("decision: PickWAL"))
        #expect(text.contains("unlinked entities needing relation review (2)"))
        #expect(text.contains("MergeQueue"))
        #expect(text.contains("PickWAL"))
    }

    // MARK: - Briefing section

    @Test func briefingSectionCarriesTheDigestText() {
        let digest = KnowledgeDigest(
            entityCount: 2, relationCount: 1, observationCount: 4,
            typeCounts: [KnowledgeTypeCount(type: "component", count: 2)])
        let rendered = digest.renderBriefing()
        #expect(rendered.contains("`feature` entity"))
        #expect(rendered.contains("update superseded observations"))
        #expect(SessionController.knowledgeSystemPrompt(briefing: rendered) == rendered)
    }

    @Test func briefingSectionIsOmittedWhenTheDigestIsMissingOrBlank() {
        #expect(SessionController.knowledgeSystemPrompt(briefing: nil) == nil)
        #expect(SessionController.knowledgeSystemPrompt(briefing: "") == nil)
        #expect(SessionController.knowledgeSystemPrompt(briefing: "   \n  ") == nil)
    }
}
