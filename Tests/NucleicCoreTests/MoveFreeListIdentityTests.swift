import Testing

@testable import NucleicCore

/// `MoveFreeListIdentity`: list identities under which no change between published lists is a
/// move — the property that keeps AppKit's swipe animation from raising when the sidebar
/// re-sorts under it.
@Suite("Move-free list identity")
struct MoveFreeListIdentityTests {
    private typealias ID = MoveFreeListID<String>

    /// Assigns `lists` in turn, as consecutive publications, and returns each one's identities.
    private func publish(_ lists: [[String]]) -> [[ID]] {
        var generation: UInt64 = 0
        var previous: [ID] = []
        return lists.map { keys in
            previous = MoveFreeListIdentity.assign(keys, previous: previous, nextGeneration: &generation)
            return previous
        }
    }

    /// Whether a diff from `before` to `after` could contain a move: the identities both share
    /// must be in the same relative order in each.
    private func isMoveFree(_ before: [ID], _ after: [ID]) -> Bool {
        let common = Set(before).intersection(after)
        return before.filter(common.contains) == after.filter(common.contains)
    }

    private func reKeyed(_ before: [ID], _ after: [ID]) -> Set<String> {
        let kept = Set(before)
        return Set(after.filter { !kept.contains($0) }.map(\.key))
    }

    @Test("an unchanged list keeps its identities and issues no generation")
    func unchangedListIsStable() {
        var generation: UInt64 = 0
        let first = MoveFreeListIdentity.assign(["a", "b", "c"], previous: [], nextGeneration: &generation)
        let issued = generation
        let again = MoveFreeListIdentity.assign(["a", "b", "c"], previous: first, nextGeneration: &generation)
        #expect(again == first)
        #expect(generation == issued)
    }

    /// `candidates`: the rows either of which may be the one re-keyed — one for a long move, both
    /// for an adjacent swap, where either row "moved".
    @Test("moving one row re-keys exactly one row, and only a row that moved", arguments: [
        (["a", "b", "c", "d", "e"], ["a", "c", "d", "e", "b"], Set(["b"])),       // to the end
        (["a", "b", "c", "d", "e"], ["d", "a", "b", "c", "e"], Set(["d"])),       // to the front
        (["a", "b", "c", "d", "e"], ["a", "b", "d", "c", "e"], Set(["c", "d"])),  // adjacent swap
    ])
    func singleMoveReKeysOneRow(before: [String], after: [String], candidates: Set<String>) {
        let published = publish([before, after])
        let changed = reKeyed(published[0], published[1])
        #expect(changed.count == 1)
        #expect(changed.isSubset(of: candidates))
        #expect(isMoveFree(published[0], published[1]))
    }

    @Test("removing rows keeps every other identity")
    func removalKeepsTheRest() {
        let published = publish([["a", "b", "c", "d"], ["a", "c"]])
        #expect(published[1] == published[0].filter { ["a", "c"].contains($0.key) })
    }

    /// SwiftUI can skip a publication. A row removed in one and re-added in the next must not come
    /// back under the identity it had before the removal, or the skipped-over diff is a move.
    @Test("a row that leaves and returns comes back under a new identity")
    func returningRowIsNew() {
        let published = publish([["a", "b", "c"], ["a", "c"], ["a", "c", "b"]])
        let before = published[0].first { $0.key == "b" }
        let after = published[2].first { $0.key == "b" }
        #expect(before != after)
        #expect(isMoveFree(published[0], published[2]))
    }

    @Test("duplicate keys are tolerated and stay distinct")
    func duplicateKeys() {
        let published = publish([["a", "a", "b"], ["b", "a", "a"]])
        for ids in published { #expect(Set(ids).count == ids.count) }
        #expect(isMoveFree(published[0], published[1]))
    }

    @Test("longest increasing subsequence", arguments: [
        ([Int](), 0), ([4], 1), ([0, 1, 2, 3], 4), ([3, 2, 1, 0], 1), ([0, 2, 3, 1, 4], 4),
        ([5, 1, 6, 2, 7, 3, 8], 4),
    ])
    func longestIncreasingSubsequence(values: [Int], length: Int) {
        let run = MoveFreeListIdentity.longestIncreasingSubsequence(values)
        #expect(run.count == length)
        #expect(run == run.sorted())                          // positions in order
        #expect(zip(run, run.dropFirst()).allSatisfy { values[$0] < values[$1] })  // increasing
    }

    /// The property itself, over random histories: for *every* pair of publications — not only
    /// consecutive ones, because SwiftUI may coalesce — the shared identities keep their order.
    @Test("no pair of publications ever differs by a move", arguments: 1...20)
    func randomHistoriesAreMoveFree(seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        var keys = (0..<12).map { "k\($0)" }
        var lists = [keys]
        var nextKey = 12
        for _ in 0..<40 {
            switch rng.next() % 4 {
            case 0 where keys.count > 1:   // move one row
                let row = keys.remove(at: Int(rng.next() % UInt64(keys.count)))
                keys.insert(row, at: Int(rng.next() % UInt64(keys.count + 1)))
            case 1 where !keys.isEmpty:    // remove one row
                keys.remove(at: Int(rng.next() % UInt64(keys.count)))
            case 2:                        // insert a row — sometimes one that was removed earlier
                let key = rng.next() % 3 == 0 ? "k\(rng.next() % UInt64(nextKey))" : "k\(nextKey)"
                if key == "k\(nextKey)" { nextKey += 1 }
                if !keys.contains(key) { keys.insert(key, at: Int(rng.next() % UInt64(keys.count + 1))) }
            default:                       // shuffle a few
                keys.shuffle(using: &rng)
            }
            lists.append(keys)
        }
        let published = publish(lists)
        for (ids, keys) in zip(published, lists) {
            #expect(ids.map(\.key) == keys)
            #expect(Set(ids).count == ids.count)
        }
        for i in published.indices {
            for j in published.indices where j > i {
                #expect(isMoveFree(published[i], published[j]), "publications \(i) → \(j)")
            }
        }
    }
}

/// A small seeded generator so the random histories are reproducible.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
