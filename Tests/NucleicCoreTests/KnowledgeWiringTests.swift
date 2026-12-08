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

    // MARK: - Provenance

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

    // MARK: - Briefing section

}
