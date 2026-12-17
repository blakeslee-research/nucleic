/// A list row's identity for SwiftUI: the row's own key plus a generation that changes whenever the
/// row would otherwise have *moved*.
///
/// See ``MoveFreeListIdentity`` for why the sidebar needs this.
public struct MoveFreeListID<Key: Hashable & Sendable>: Hashable, Sendable {
    public let key: Key
    public let generation: UInt64

    public init(key: Key, generation: UInt64) {
        self.key = key
        self.generation = generation
    }
}

/// Assigns list identities under which a reordered list is never a *move*: every change SwiftUI
/// can infer between any two of the published lists is a removal, an insertion, or an in-place
/// update.
///
/// **Why.** SwiftUI's macOS `List` is an `NSOutlineView`. It reports a row whose identity changed
/// position as `moveItemAtIndex:inParent:toIndex:inParent:`, and AppKit's row-action (swipe)
/// machinery does not survive that move while the row's swipe is animating: the open, settle and
/// close animations run for about a second, and the first frame after the move raises
/// `NSInternalInconsistencyException: rowActionsGroupView should be populated` from
/// `-[NSTableRowData _updateActionButtonPositionsForRowView:edge:exposedPercentage:]`. The raise
/// comes from a display-link callback, so it terminates the app. Removals, insertions and content
/// updates are handled: AppKit stops the swipe for a row it is told was removed, and keeps
/// tracking the row across an index shift. Reproduced on macOS 27.2 (26B5101f), 2026-12-14, with a
/// bare `List` + `.swipeActions`.
///
/// In the sidebar a swiped row moves all the time. Favoriting re-sorts it into the pinned block,
/// archiving moves it into the expanded Archived group, and Recents re-ranks on activity while the
/// user's fingers are on the trackpad. So rather than avoid the moves, the identities avoid
/// *describing* them: the rows that kept their relative order keep their identity, and every other
/// row gets a fresh one, so SwiftUI removes it and inserts it again.
///
/// **The rule.** The kept rows are one longest run of the new list that is in the same relative
/// order as the previous one (a longest increasing subsequence of their previous positions), so
/// the fewest rows are re-keyed. A row that moved, and a row that was not in the previous list,
/// gets a generation that has never been issued (`nextGeneration` only counts up).
///
/// The fresh generation for a *returning* row is what makes this hold across updates SwiftUI
/// coalesces. A row removed in one publication and re-added in the next looks, to a renderer that
/// skipped the middle one, like a row that moved. Because generations are never reused, any
/// identity present in two published lists was kept at every step in between, and so stayed in the
/// same order relative to every other such identity. The same property makes identities unique
/// across lists that share one counter: a row leaving one group of a `List` for another never
/// arrives with the identity it left with.
public enum MoveFreeListIdentity {
    /// Identities for `keys` (in display order), given the identities assigned to the list last
    /// time. Duplicate keys are tolerated: each repeat after the first is treated as a new row.
    public static func assign<Key>(
        _ keys: [Key], previous: [MoveFreeListID<Key>], nextGeneration: inout UInt64
    ) -> [MoveFreeListID<Key>] {
        // Nothing moved, and nothing came or went: the common case for a re-derived list.
        if keys.count == previous.count, zip(keys, previous).allSatisfy({ $0 == $1.key }) {
            return previous
        }

        var previousSlot: [Key: (index: Int, generation: UInt64)] = [:]
        previousSlot.reserveCapacity(previous.count)
        for (index, id) in previous.enumerated() where previousSlot[id.key] == nil {
            previousSlot[id.key] = (index, id.generation)
        }

        // The rows that were in the previous list, in their new order, with their old positions.
        var seen = Set<Key>()
        var survivors: [(newIndex: Int, oldIndex: Int)] = []
        for (newIndex, key) in keys.enumerated() {
            guard seen.insert(key).inserted, let slot = previousSlot[key] else { continue }
            survivors.append((newIndex, slot.index))
        }
        var kept = Set<Int>()
        for position in longestIncreasingSubsequence(survivors.map(\.oldIndex)) {
            kept.insert(survivors[position].newIndex)
        }

        return keys.enumerated().map { newIndex, key in
            if kept.contains(newIndex), let slot = previousSlot[key] {
                return MoveFreeListID(key: key, generation: slot.generation)
            }
            nextGeneration += 1
            return MoveFreeListID(key: key, generation: nextGeneration)
        }
    }

    /// Positions in `values` of one longest strictly increasing subsequence, in order.
    /// Patience sorting, O(n log n).
    static func longestIncreasingSubsequence(_ values: [Int]) -> [Int] {
        // tails[length - 1] is the position of the smallest value that ends an increasing run of
        // that length; predecessor links rebuild the run from the last tail.
        var tails: [Int] = []
        var predecessor = [Int](repeating: -1, count: values.count)
        for (position, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let middle = (low + high) / 2
                if values[tails[middle]] < value { low = middle + 1 } else { high = middle }
            }
            if low > 0 { predecessor[position] = tails[low - 1] }
            if low == tails.count { tails.append(position) } else { tails[low] = position }
        }
        var run: [Int] = []
        var position = tails.last ?? -1
        while position >= 0 {
            run.append(position)
            position = predecessor[position]
        }
        return run.reversed()
    }
}
