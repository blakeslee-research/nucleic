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

    @Test func anEmptyQueryKeepsEverything() {
        #expect(names().count == sample.count)
    }

    @Test func theQueryMatchesNameSubstringsCaseInsensitively() {
        #expect(names(query: "merge") == ["MergeQueue", "WorktreeMerge"])
        #expect(names(query: "MERGEQUEUE") == ["MergeQueue"])
    }

    @Test func theQueryAlsoMatchesTheType() {
        #expect(names(query: "gotcha") == ["Never bare swift test"])
    }

    /// Two words narrow rather than widen — the "all tokens" rule, so typing more never returns more.
    @Test func everyTokenMustMatch() {
        #expect(names(query: "merge queue") == ["MergeQueue"])
        #expect(names(query: "merge component") == ["MergeQueue", "WorktreeMerge"])
        #expect(names(query: "merge decision").isEmpty)
    }

    @Test func surroundingWhitespaceIsIgnored() {
        #expect(names(query: "   merge   ") == ["MergeQueue", "WorktreeMerge"])
    }

    /// The store folds names for equality (`Café` == `CAFE\u{301}`); the filter has to fold the same
    /// way or a name the store considers one thing would be unfindable by one of its spellings.
    @Test func decomposedAndPrecomposedSpellingsFilterAlike() {
        let nodes = [node("Café", type: "reference")]
        let decomposed = KnowledgeGraphFilter.apply(
            to: nodes, query: "cafe\u{301}", type: nil, sort: .name)
        #expect(decomposed.map(\.name) == ["Café"])
    }

    @Test func theTypeFilterRestrictsToOneType() {
        #expect(names(type: "component") == ["MergeQueue", "WorktreeMerge"])
        #expect(names(type: "decision") == ["Shared trunk"])
    }

    /// Untyped is a real bucket, not "no filter" — which is why the filter is an Optional rather
    /// than an empty-string sentinel.
    @Test func theUntypedBucketIsSelectableAndDistinctFromNoFilter() {
        #expect(names(type: "") == ["loose note"])
        #expect(names(type: nil).count == 5)
    }

    @Test func queryAndTypeCompose() {
        #expect(names(query: "merge", type: "component") == ["MergeQueue", "WorktreeMerge"])
        #expect(names(query: "merge", type: "decision").isEmpty)
    }

    // MARK: - Sorting

    @Test func recentSortsByMostRecentlyUpdated() {
        #expect(names(sort: .recent) == [
            "Shared trunk", "loose note", "MergeQueue", "Never bare swift test", "WorktreeMerge",
        ])
    }

    @Test func nameSortsCaseInsensitively() {
        // A lowercased name interleaves with the capitalized ones rather than being exiled to the
        // end, which is what a raw `<` on Swift strings would do.
        #expect(names(sort: .name) == [
            "loose note", "MergeQueue", "Never bare swift test", "Shared trunk", "WorktreeMerge",
        ])
    }

    @Test func connectionsSortsByDegreeThenName() {
        #expect(names(sort: .connections) == [
            "MergeQueue", "Shared trunk", "WorktreeMerge", "loose note", "Never bare swift test",
        ])
    }

    @Test func tiesFallBackToNameSoTheListNeverReordersItself() {
        let tied = [node("Beta", minutes: 5), node("alpha", minutes: 5), node("Gamma", minutes: 5)]
        for sort in KnowledgeGraphSort.allCases {
            let ordered = KnowledgeGraphFilter.apply(to: tied, query: "", type: nil, sort: sort)
            #expect(ordered.map(\.name) == ["alpha", "Beta", "Gamma"])
        }
    }

    // MARK: - Modes

    @Test func viewModesRoundTripThroughAppStorage() {
        for mode in KnowledgeGraphViewMode.allCases {
            #expect(KnowledgeGraphViewMode(rawValue: mode.rawValue) == mode)
            #expect(!mode.label.isEmpty)
            #expect(!mode.symbol.isEmpty)
        }
        for sort in KnowledgeGraphSort.allCases {
            #expect(KnowledgeGraphSort(rawValue: sort.rawValue) == sort)
            #expect(!sort.label.isEmpty)
        }
        // An unrecognized stored value must fall back rather than crash the window open.
        #expect(KnowledgeGraphViewMode(rawValue: "chart") == nil)
        #expect(KnowledgeGraphSort(rawValue: "size") == nil)
    }
}
