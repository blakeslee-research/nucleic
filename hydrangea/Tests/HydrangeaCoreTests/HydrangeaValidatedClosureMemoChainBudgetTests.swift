import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The chain table's budget (canary 1033, host: `closureMemoChains=16` with ~16 entries most of
/// the time and misses climbing ~12/min while idle — 1-entry chains were evicting the ~1,000-entry
/// nucleic chain out of a 16-chain table). It is budgeted by total entries, never stores a chain
/// shorter than `defaultMinChainEntries`, and evicts the chain with the fewest entries per LRU
/// slot first.
@Suite("Hydrangea validated-closure memo chain budget")
struct HydrangeaValidatedClosureMemoChainBudgetTests {
    private let projectUUID = UUID(uuidString: "6E3A1C55-2B7D-4F10-9C8E-5A4B3C2D1E10")!

    /// `count` linked manifests named `<name>-0 … <name>-<count-1>`, oldest first.
    private func chain(_ name: String, _ count: Int) -> HydrangeaValidatedClosureMemo.ChainEntries {
        var entries: HydrangeaValidatedClosureMemo.ChainEntries = []
        for index in 0..<count {
            let manifest = HydrangeaManifest(
                project: .init(uuid: projectUUID), stream: .history, sessionID: nil,
                ownerDeviceID: "writer-A", ownerGeneration: 1, snapshotSeq: UInt64(index + 1),
                parentManifest: entries.last?.id, payloadKind: .gitPack, shards: [],
                createdAtMs: UInt64(index + 1))
            entries.append((id: "\(name)-\(index)", manifest: manifest))
        }
        return entries
    }

    private func head(_ name: String, _ count: Int) -> String { "\(name)-\(count - 1)" }

    private func token(_ memo: HydrangeaValidatedClosureMemo) -> HydrangeaValidatedClosureMemo.Token {
        memo.token(projectUUID: projectUUID, removalGeneration: 0)!
    }

    private func isHeld(
        _ memo: HydrangeaValidatedClosureMemo, _ name: String, _ count: Int
    ) -> Bool {
        memo.chain(projectUUID: projectUUID, headID: head(name, count), token: token(memo)) != nil
    }

    @Test func sixteenOneEntryChainsDoNotEvictAThousandEntryChain() {
        let memo = HydrangeaValidatedClosureMemo()
        memo.storeChain(chain("nucleic", 1_000), projectUUID: projectUUID, token: token(memo))
        for index in 0..<16 {
            memo.storeChain(
                chain("lane\(index)", 1), projectUUID: projectUUID, token: token(memo))
        }
        // And well past the old 16-chain cap.
        for index in 16..<64 {
            memo.storeChain(
                chain("lane\(index)", 1), projectUUID: projectUUID, token: token(memo))
        }

        #expect(isHeld(memo, "nucleic", 1_000))
        #expect(memo.stats.retainedChains == 1)
        #expect(memo.stats.retainedEntries == 1_000)
    }

    @Test func chainsShorterThanTheMinimumAreNotStored() {
        let minimum = HydrangeaValidatedClosureMemo.defaultMinChainEntries
        #expect(minimum == 8)
        let memo = HydrangeaValidatedClosureMemo()

        memo.storeChain(
            chain("short", minimum - 1), projectUUID: projectUUID, token: token(memo))
        #expect(memo.stats.retainedChains == 0)
        #expect(memo.stats.retainedEntries == 0)
        #expect(!isHeld(memo, "short", minimum - 1))

        memo.storeChain(chain("exact", minimum), projectUUID: projectUUID, token: token(memo))
        #expect(memo.stats.retainedChains == 1)
        #expect(memo.stats.retainedEntries == minimum)
        #expect(isHeld(memo, "exact", minimum))
    }

    @Test func aRejectedShortChainLeavesWhatItWouldHaveReplacedAlone() {
        let memo = HydrangeaValidatedClosureMemo()
        memo.storeChain(chain("lane", 20), projectUUID: projectUUID, token: token(memo))
        // A 3-entry chain that is a prefix-shaped sibling: rejected, nothing dropped.
        memo.storeChain(chain("other", 3), projectUUID: projectUUID, token: token(memo))
        #expect(memo.stats.retainedChains == 1)
        #expect(memo.stats.retainedEntries == 20)
        #expect(isHeld(memo, "lane", 20))
    }

    @Test func theTableIsBudgetedByEntriesNotByChainCount() {
        let memo = HydrangeaValidatedClosureMemo()
        // 40 chains: far past the old 16-chain cap, a few thousand entries of a 131,072 budget.
        for index in 0..<40 {
            memo.storeChain(chain("lane\(index)", 8), projectUUID: projectUUID, token: token(memo))
        }
        #expect(memo.stats.retainedChains == 40)
        #expect(memo.stats.retainedEntries == 320)

        // The entry budget still bounds it.
        let small = HydrangeaValidatedClosureMemo(maxChainEntries: 100)
        for index in 0..<20 {
            small.storeChain(
                chain("lane\(index)", 10), projectUUID: projectUUID, token: token(small))
        }
        #expect(small.stats.retainedEntries <= 100)
        #expect(small.stats.retainedChains == 10)
    }

    /// Eviction order is by entries per LRU slot, not plain LRU: when a new chain needs room, the
    /// older long chain outlives the more recently stored short one.
    @Test func theChainWithTheFewestEntriesPerLRUSlotGoesFirst() {
        let memo = HydrangeaValidatedClosureMemo(maxChainEntries: 30)
        memo.storeChain(chain("long", 20), projectUUID: projectUUID, token: token(memo))
        memo.storeChain(chain("short", 8), projectUUID: projectUUID, token: token(memo))
        // 28 held; 8 more needs room for 6. long: 20 / rank 2 = 10; short: 8 / rank 1 = 8.
        memo.storeChain(chain("newcomer", 8), projectUUID: projectUUID, token: token(memo))

        #expect(isHeld(memo, "long", 20))
        #expect(!isHeld(memo, "short", 8))
        #expect(isHeld(memo, "newcomer", 8))
        #expect(memo.stats.retainedEntries == 28)
        #expect(memo.stats.retainedChains == 2)
    }

    /// Among chains of equal length the rule is plain LRU.
    @Test func equalLengthChainsEvictLeastRecentlyUsedFirst() {
        let memo = HydrangeaValidatedClosureMemo(maxChainEntries: 24)
        for name in ["a", "b", "c"] {
            memo.storeChain(chain(name, 8), projectUUID: projectUUID, token: token(memo))
        }
        // `a` is the oldest, then used again: `b` is now the least recently used.
        #expect(isHeld(memo, "a", 8))
        memo.storeChain(chain("d", 8), projectUUID: projectUUID, token: token(memo))

        #expect(!isHeld(memo, "b", 8))
        #expect(isHeld(memo, "a", 8))
        #expect(isHeld(memo, "c", 8))
        #expect(isHeld(memo, "d", 8))
        #expect(memo.stats.retainedChains == 3)
    }

    @Test func aLongerHeadStillReplacesTheChainsItExtends() {
        let memo = HydrangeaValidatedClosureMemo()
        let longer = chain("lane", 12)
        memo.storeChain(Array(longer.prefix(9)), projectUUID: projectUUID, token: token(memo))
        memo.storeChain(longer, projectUUID: projectUUID, token: token(memo))

        #expect(memo.stats.retainedChains == 1)
        #expect(memo.stats.retainedEntries == 12)
        #expect(isHeld(memo, "lane", 12))
        #expect(!isHeld(memo, "lane", 9))
    }
}
