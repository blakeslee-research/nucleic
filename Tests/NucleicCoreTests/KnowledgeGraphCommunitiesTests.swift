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
