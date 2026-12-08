import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// The pure vocabulary and lookup pieces behind the viewer's entity and relation forms.
@Suite("Knowledge graph viewer — vocabularies and entity search")
struct KnowledgeGraphVocabularyTests {
    private func node(
        _ name: String, type: String = "component", relations: Int = 0
    ) -> KnowledgeGraphSnapshot.Node {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        return KnowledgeGraphSnapshot.Node(
            name: name, type: type, createdAt: stamp, updatedAt: stamp,
            observationCount: 1, anchorCount: 0, relationCount: relations)
    }

    private var sample: [KnowledgeGraphSnapshot.Node] {
        [
            node("MergeQueue", relations: 4),
            node("WorktreeMerge", relations: 1),
            node("Merge policy", type: "decision", relations: 7),
            node("Shared trunk", type: "decision", relations: 2),
        ]
    }

    // MARK: - Entity types

    // MARK: - Labels

    // MARK: - Menu contents

    // MARK: - Entity search

    /// The store folds names case-insensitively, so a field holding a different spelling of an
    /// existing name is pointing at that entity, not proposing a new one.
    @Test func exactMatchFoldsNamesTheWayTheStoreDoes() {
        #expect(KnowledgeEntitySearch.exactMatch(" mergequeue ", in: sample)?.name == "MergeQueue")
        #expect(KnowledgeEntitySearch.exactMatch("MergeQueu", in: sample) == nil)
        #expect(KnowledgeEntitySearch.exactMatch("  ", in: sample) == nil)
    }
}
