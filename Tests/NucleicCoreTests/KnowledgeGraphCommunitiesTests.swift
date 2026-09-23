import Foundation
import Testing

@testable import NucleicCore

/// The grouping the whole viewer hangs off. Two things are being checked, and they pull in opposite
/// directions: that the partition actually *finds* the structure planted in the graph, and that it
/// finds the identical structure every single time. The viewer re-reads the store every two seconds
/// and re-partitions what it finds, so a modularity optimizer that answered "nearly the same" would
/// reshuffle the lobes of the picture continuously — the failure this suite exists to catch, and one
/// that would never show up in a single-run eyeball check.
@Suite("KnowledgeGraphCommunities — deterministic modularity grouping")
struct KnowledgeGraphCommunitiesTests {
    /// Every pair inside `range`, which is the densest thing a community can be.
    private func clique(_ range: Range<Int>) -> [(a: Int, b: Int)] {
        var edges: [(a: Int, b: Int)] = []
        for a in range {
            for b in range where b > a { edges.append((a, b)) }
        }
        return edges
    }

    /// Members by community, for asking questions about the shape of the answer rather than about
    /// particular ids.
    private func groups(_ ids: [Int]) -> [[Int]] {
        var members = [[Int]](repeating: [], count: (ids.max() ?? -1) + 1)
        for (node, id) in ids.enumerated() { members[id].append(node) }
        return members
    }

    /// Two dense groups joined by a single relation — the textbook case, and the one a reader would
    /// answer instantly by eye. Anything that cannot split this cannot split a real graph.
    @Test func aBridgedPairOfCliquesSplitsInTwo() {
        let edges = clique(0..<16) + clique(16..<32) + [(a: 15, b: 16)]
        let ids = KnowledgeGraphCommunities.partition(count: 32, springs: edges)
        let members = groups(ids)
        #expect(members.count == 2)
        #expect(Set(members[0]) == Set(0..<16))
        #expect(Set(members[1]) == Set(16..<32))
    }

    /// Ids come out in node order and contiguous from 0, the same contract `clusterIDs` has — the
    /// layout indexes arrays by them.
    @Test func idsAreContiguousAndInNodeOrder() {
        let edges = clique(0..<16) + clique(16..<32) + [(a: 15, b: 16)]
        let ids = KnowledgeGraphCommunities.partition(count: 32, springs: edges)
        #expect(ids.count == 32)
        #expect(ids[0] == 0, "the first node must open community 0")
        var highest = -1
        for id in ids {
            #expect(id <= highest + 1, "ids are not handed out in node order")
            highest = max(highest, id)
        }
    }

    @Test func repeatedRunsAgreeExactly() {
        let edges = Self.planted().edges
        let first = KnowledgeGraphCommunities.partition(count: Self.planted().count, springs: edges)
        for _ in 0..<4 {
            #expect(KnowledgeGraphCommunities.partition(
                count: Self.planted().count, springs: edges) == first)
        }
    }

    /// The snapshot's relation order comes out of SQLite and is not the graph's. Reversing it must
    /// not move a single node: the sorted collapse in `level` and the lowest-id tie-break are what
    /// make that true, and both are easy to lose in a refactor that "just" uses a dictionary.
    @Test func relationOrderDoesNotChangeTheGrouping() {
        let planted = Self.planted()
        let forward = KnowledgeGraphCommunities.partition(
            count: planted.count, springs: planted.edges)
        let backward = KnowledgeGraphCommunities.partition(
            count: planted.count, springs: planted.edges.reversed())
        #expect(forward == backward)
        // And with each relation written the other way round, which is the same undirected graph.
        let flipped = planted.edges.map { (a: $0.b, b: $0.a) }
        #expect(KnowledgeGraphCommunities.partition(count: planted.count, springs: flipped)
            == forward)
    }

    /// Modularity is happy to group two entities with no path between them if the arithmetic works
    /// out. The picture would then draw a lobe whose members cannot reach each other, which is a lie
    /// about the one thing the graph is for. Components are the hard boundary.
    @Test func aCommunityNeverSpansTwoComponents() {
        // One component big enough to subdivide, one small one, and a loose node.
        let big = clique(0..<16) + clique(16..<32) + [(a: 15, b: 16)]
        let small: [(a: Int, b: Int)] = [(32, 33), (33, 34)]
        let count = 36
        let ids = KnowledgeGraphCommunities.partition(count: count, springs: big + small)
        let components = KnowledgeGraphLayout.clusterIDs(count: count, springs: big + small)
        for members in groups(ids) {
            let spanned = Set(members.map { components[$0] })
            #expect(spanned.count == 1, "a community reaches across a component boundary")
        }
        // The small component and the loose node keep their own identity rather than being merged
        // into the big one's communities.
        #expect(ids[32] == ids[33] && ids[33] == ids[34])
        #expect(ids[35] != ids[32])
        #expect(!(0..<32).map { ids[$0] }.contains(ids[32]))
    }

    /// A component too small to have topics is left exactly as `clusterIDs` had it, so a young graph
    /// of small islands is grouped by this pass identically to how it was before it existed.
    @Test func aSmallComponentIsNotSubdivided() {
        let edges = clique(0..<20)
        let ids = KnowledgeGraphCommunities.partition(count: 20, springs: edges)
        #expect(Set(ids) == [0])
    }

    /// A two-node tassel is part of its neighbour, not a lobe of its own with a ball, a gap and a
    /// caption to itself.
    @Test func noCommunitySurvivesBelowTheMinimum() {
        let planted = Self.planted()
        let ids = KnowledgeGraphCommunities.partition(
            count: planted.count, springs: planted.edges)
        for (id, members) in groups(ids).enumerated() {
            #expect(members.count >= KnowledgeGraphCommunities.minimumSize,
                "community \(id) has only \(members.count) members")
        }
    }

    /// The point of the whole exercise, at the size that prompted it: a real project's graph is one
    /// connected component, and grouping it by component gave exactly one group and a featureless
    /// ball. It has to come back as a readable number of lobes — not one, and not one per entity.
    @Test func aProjectSizedGraphBreaksIntoReadableLobes() {
        let planted = Self.planted()
        #expect(KnowledgeGraphLayout.clusterIDs(count: planted.count, springs: planted.edges).max()
            == 0, "the fixture is not one component, so it is not testing the case that broke")
        let ids = KnowledgeGraphCommunities.partition(
            count: planted.count, springs: planted.edges)
        let count = (ids.max() ?? -1) + 1
        #expect(count >= 5 && count <= 40, "\(count) lobes is not a readable picture")
    }

    @Test func anEmptyGraphPartitionsToNothing() {
        #expect(KnowledgeGraphCommunities.partition(count: 0, springs: []).isEmpty)
    }

    /// A relation from an entity to itself carries no information about grouping and must not crash
    /// the weight bookkeeping, where it lands in the self-loop rather than the neighbour lists.
    @Test func selfRelationsAreHarmless() {
        var edges = clique(0..<16) + clique(16..<32) + [(a: 15, b: 16)]
        edges.append((a: 3, b: 3))
        edges.append((a: 20, b: 20))
        let ids = KnowledgeGraphCommunities.partition(count: 32, springs: edges)
        #expect(Set(groups(ids)[0]) == Set(0..<16))
    }

    // MARK: - Fixture

    /// A graph the size and shape of a mature project's: 360 entities in twelve topics that are
    /// dense inside and sparse between, wired into one connected component. Built from a fixed
    /// recurrence rather than a random generator so the fixture itself is reproducible — a flaky
    /// fixture under a determinism suite would be its own kind of joke.
    static func planted() -> (count: Int, edges: [(a: Int, b: Int)]) {
        let topics = 12
        let size = 30
        let count = topics * size
        var edges: [(a: Int, b: Int)] = []
        var state = 12345
        func step(_ modulo: Int) -> Int {
            state = (state &* 1_103_515_245 &+ 12345) & 0x7FFF_FFFF
            return state % modulo
        }
        for topic in 0..<topics {
            let base = topic * size
            // A ring keeps the topic connected; the chords are what make it dense enough to be one.
            for i in 0..<size { edges.append((base + i, base + (i + 1) % size)) }
            for _ in 0..<(size * 2) {
                let a = step(size), b = step(size)
                if a != b { edges.append((base + a, base + b)) }
            }
            // One relation on to the next topic: one component, twelve lobes.
            if topic + 1 < topics { edges.append((base, base + size)) }
        }
        return (count, edges)
    }
}
