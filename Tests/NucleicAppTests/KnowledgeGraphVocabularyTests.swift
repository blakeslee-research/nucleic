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

    @Test func entityTypeStarterVocabularyMakesFeatureFirstClass() {
        let options = KnowledgeEntityTypeMenu.options(existing: [])
        #expect(options.used.isEmpty)
        #expect(options.suggested.first == "feature")
        #expect(options.suggested == KnowledgeEntityTypeVocabulary.suggested)
    }

    @Test func entityTypesAlreadyUsedComeFirstAndDoNotRepeatAsSuggestions() {
        let options = KnowledgeEntityTypeMenu.options(
            existing: ["decision", "Feature", " feature ", ""])
        #expect(options.used == ["decision", "Feature"])
        #expect(!options.suggested.contains("feature"))
        #expect(!options.suggested.contains("decision"))
        #expect(options.suggested.contains("component"))
    }

    // MARK: - Labels

    @Test func labelsReadAsPhrases() {
        #expect(KnowledgeRelationVocabulary.label("depends_on") == "depends on")
        #expect(KnowledgeRelationVocabulary.label("part-of") == "part of")
        #expect(KnowledgeRelationVocabulary.label("serializesWrites") == "serializes writes")
        #expect(KnowledgeRelationVocabulary.label("  supersedes  ") == "supersedes")
    }

    /// A decorative capital is flattened; one that carries meaning is not — "HTTP route" must not
    /// become "http route", and a version suffix must survive intact.
    @Test func labelsKeepCasingThatMeansSomething() {
        #expect(KnowledgeRelationVocabulary.label("Depends_On") == "depends on")
        #expect(KnowledgeRelationVocabulary.label("HTTP_route") == "HTTP route")
        #expect(KnowledgeRelationVocabulary.label("gRPC_calls") == "gRPC calls")
        #expect(KnowledgeRelationVocabulary.label("routes_v2") == "routes v2")
    }

    @Test func anEmptyTypeIsLabelledRatherThanBlank() {
        #expect(KnowledgeRelationVocabulary.label("") == "untyped")
        #expect(KnowledgeRelationVocabulary.label("   ") == "untyped")
    }

    // MARK: - Menu contents

    @Test func theGraphsOwnTypesComeFirstAndAreDeduplicated() {
        let options = KnowledgeRelationVocabulary.options(
            existing: ["serializes", "Depends_On", "depends_on", " serializes ", ""])
        // The graph's own first spelling is what the menu offers — re-casing it here would be the
        // viewer inventing a synonym of the thing it is trying to stop you inventing.
        #expect(options.used == ["Depends_On", "serializes"])
        // The graph's spelling of a suggested type wins; the suggestion isn't offered twice.
        #expect(!options.suggested.contains("depends_on"))
        #expect(options.suggested.contains("part_of"))
    }

    @Test func anEmptyGraphStillOffersTheStarterVocabulary() {
        let options = KnowledgeRelationVocabulary.options(existing: [])
        #expect(options.used.isEmpty)
        #expect(options.suggested == KnowledgeRelationVocabulary.suggested)
    }

    // MARK: - Entity search

    /// Prefix matches ahead of mere substring matches, and within a tier the better-connected
    /// entity first — a hub is the likelier thing to have meant.
    @Test func rankingPutsPrefixMatchesAheadOfSubstringMatches() {
        let names = KnowledgeEntitySearch.rank("merge", in: sample).map(\.name)
        #expect(names == ["Merge policy", "MergeQueue", "WorktreeMerge"])
    }

    @Test func anExactMatchOutranksAMoreConnectedPrefixMatch() {
        let names = KnowledgeEntitySearch.rank("mergequeue", in: sample).map(\.name)
        #expect(names.first == "MergeQueue")
    }

    @Test func typeMatchesRankBelowNameMatches() {
        let names = KnowledgeEntitySearch.rank("decision", in: sample).map(\.name)
        #expect(names == ["Merge policy", "Shared trunk"])
    }

    @Test func theExcludedEntityNeverAppears() {
        let names = KnowledgeEntitySearch.rank("merge", in: sample, excluding: "mergequeue")
            .map(\.name)
        #expect(!names.contains("MergeQueue"))
    }

    /// Before the first keystroke the field is a browse list, most-connected first, rather than
    /// empty.
    @Test func anEmptyQueryOffersTheHubs() {
        let names = KnowledgeEntitySearch.rank("", in: sample).map(\.name)
        #expect(names == ["Merge policy", "MergeQueue", "Shared trunk", "WorktreeMerge"])
    }

    @Test func theSuggestionListIsCapped() {
        let many = (0..<40).map { node("Entity \($0)") }
        #expect(KnowledgeEntitySearch.rank("entity", in: many).count == KnowledgeEntitySearch.limit)
    }

    /// The store folds names case-insensitively, so a field holding a different spelling of an
    /// existing name is pointing at that entity, not proposing a new one.
    @Test func exactMatchFoldsNamesTheWayTheStoreDoes() {
        #expect(KnowledgeEntitySearch.exactMatch(" mergequeue ", in: sample)?.name == "MergeQueue")
        #expect(KnowledgeEntitySearch.exactMatch("MergeQueu", in: sample) == nil)
        #expect(KnowledgeEntitySearch.exactMatch("  ", in: sample) == nil)
    }
}
