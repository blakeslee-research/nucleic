import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// The Knowledge Graph viewer's filter field and sort menu. Pure functions over the snapshot, so
/// they are testable without opening the window.
@Suite("Knowledge graph viewer — filter and sort")
struct KnowledgeGraphFilterTests {
    private func node(
        _ name: String, type: String = "component", relations: Int = 0, minutes: Double = 0
    ) -> KnowledgeGraphSnapshot.Node {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000 + minutes * 60)
        return KnowledgeGraphSnapshot.Node(
            name: name, type: type, createdAt: stamp, updatedAt: stamp,
            observationCount: 1, anchorCount: 0, relationCount: relations)
    }

    private var sample: [KnowledgeGraphSnapshot.Node] {
        [
            node("MergeQueue", type: "component", relations: 3, minutes: 30),
            node("WorktreeMerge", type: "component", relations: 1, minutes: 10),
            node("Shared trunk", type: "decision", relations: 2, minutes: 50),
            node("Never bare swift test", type: "gotcha", relations: 0, minutes: 20),
            node("loose note", type: "", relations: 0, minutes: 40),
        ]
    }

    private func names(
        query: String = "", type: String? = nil, sort: KnowledgeGraphSort = .name
    ) -> [String] {
        KnowledgeGraphFilter.apply(to: sample, query: query, type: type, sort: sort).map(\.name)
    }

    // MARK: - Filtering

    /// Two words narrow rather than widen — the "all tokens" rule, so typing more never returns more.
    @Test func everyTokenMustMatch() {
        #expect(names(query: "merge queue") == ["MergeQueue"])
        #expect(names(query: "merge component") == ["MergeQueue", "WorktreeMerge"])
        #expect(names(query: "merge decision").isEmpty)
    }

    // MARK: - Sorting

    // MARK: - Modes

}
