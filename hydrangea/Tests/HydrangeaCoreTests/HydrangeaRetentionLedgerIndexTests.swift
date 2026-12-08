import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// `HydrangeaRetentionStreamLedger` keeps a manifestID index so `rehydratedRetention` and
/// `record` are not a linear scan per call. These pin that the index changes cost, not meaning:
/// every answer equals the one the original `first(where:)` / `firstIndex(where:)` predicates
/// gave over the same data.
@Suite("Hydrangea retention ledger index")
struct HydrangeaRetentionLedgerIndexTests {
    private let streamKey = HydrangeaStreamKey(
        projectUUID: UUID(uuidString: "1B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0")!,
        stream: .worktreeSnapshot)

    private func root(_ id: String, seq: UInt64 = 1, successor: String = "cp") -> HydrangeaRetainedRestoreRoot {
        HydrangeaRetainedRestoreRoot(
            manifestID: id, ownerGeneration: 1, snapshotSeq: seq,
            successorCheckpointManifestID: successor)
    }

    private func record(
        _ id: String, seq: UInt64 = 1, state: HydrangeaRetainedRootState = .active
    ) -> HydrangeaRetainedRootRecord {
        HydrangeaRetainedRootRecord(root: root(id, seq: seq), state: state)
    }

    /// The pre-index implementation, verbatim, as the oracle.
    private func referenceRehydrated(
        advertised: [String], ledger: [HydrangeaRetainedRootRecord]
    ) -> HydrangeaHeadRetention? {
        guard !advertised.isEmpty else { return nil }
        var roots: [HydrangeaRetainedRestoreRoot] = []
        for id in advertised {
            guard let record = ledger.first(where: { $0.root.manifestID == id }) else {
                return nil
            }
            roots.append(record.root)
        }
        return HydrangeaHeadRetention(retainedRestoreRoots: roots)
    }

    @Test func largeLedgerRehydratesLinearlyAndMatchesTheOriginalPredicate() {
        let total = 50_000
        let advertisedCount = 10_000
        var records: [HydrangeaRetainedRootRecord] = []
        records.reserveCapacity(total + 100)
        for i in 0..<total {
            // Long shared prefix: the shape that made the linear scan memcmp-bound.
            records.append(
                record(
                    "manifest-\(String(repeating: "0123456789abcdef", count: 4))-\(i)",
                    seq: UInt64(i), state: i % 7 == 0 ? .retirementEligible : .active))
        }
        // Duplicates of early ids with different payloads: the first one must keep winning.
        for i in stride(from: 0, to: 100, by: 10) {
            records.append(
                record(
                    "manifest-\(String(repeating: "0123456789abcdef", count: 4))-\(i)",
                    seq: 9_000_000 + UInt64(i), state: .retired))
        }
        // Advertised ids spread across the whole ledger, in a non-ledger order.
        let advertised = (0..<advertisedCount).map { n -> String in
            let i = (n * 9973) % total
            return "manifest-\(String(repeating: "0123456789abcdef", count: 4))-\(i)"
        }
        let page = HydrangeaRetentionStreamLedger(
            key: streamKey, advertisedRoots: advertised, ledger: records)

        let clock = ContinuousClock()
        var result: HydrangeaHeadRetention?
        let elapsed = clock.measure { result = page.rehydratedRetention() }

        // The quadratic version does 10k scans of up to 50k records each (hundreds of millions of
        // string compares: ~1.8 s optimised, tens of seconds in debug); the indexed one is a
        // single pass (~30 ms optimised).
        #expect(elapsed < .milliseconds(500), "rehydration took \(elapsed)")
        #expect(result != nil)
        // The oracle is itself quadratic, so run it on a slice small enough to stay quick but
        // wide enough to cover duplicates, the tail, and out-of-order ids.
        let slice = Array(advertised.prefix(100)) + ["manifest-\(String(repeating: "0123456789abcdef", count: 4))-0"]
        let slicePage = HydrangeaRetentionStreamLedger(
            key: streamKey, advertisedRoots: slice, ledger: records)
        #expect(
            slicePage.rehydratedRetention()
                == referenceRehydrated(advertised: slice, ledger: records))
        // And the full answer, element for element, against a dictionary-free direct lookup.
        var firstByID: [String: HydrangeaRetainedRestoreRoot] = [:]
        for r in records where firstByID[r.root.manifestID] == nil {
            firstByID[r.root.manifestID] = r.root
        }
        #expect(result?.retainedRestoreRoots == advertised.map { firstByID[$0]! })
    }

    @Test func externalLedgerMutationInvalidatesTheIndex() {
        var page = HydrangeaRetentionStreamLedger(key: streamKey)
        page.record(root("a", seq: 1), as: .active)
        page.record(root("b", seq: 2), as: .active)  // index is now warm

        // Append from outside, rename a record in place, then sort: each must be reflected.
        page.ledger.append(record("c", seq: 3))
        page.advertisedRoots = ["a", "b", "c"]
        #expect(page.rehydratedRetention()?.retainedRestoreRoots.map(\.snapshotSeq) == [1, 2, 3])

        page.ledger[0] = record("z", seq: 10)
        #expect(page.rehydratedRetention() == nil)  // "a" is gone
        page.advertisedRoots = ["z", "b", "c"]
        #expect(page.rehydratedRetention()?.retainedRestoreRoots.map(\.snapshotSeq) == [10, 2, 3])

        page.ledger.sort { $0.root.snapshotSeq > $1.root.snapshotSeq }
        #expect(page.ledger.map(\.root.manifestID) == ["z", "c", "b"])
        // After the reorder, `record` must replace by manifest ID, not by a stale position.
        page.record(root("b", seq: 20), as: .retirementEligible)
        #expect(page.ledger.map(\.root.snapshotSeq) == [10, 3, 20])
        page.record(root("z", seq: 30), as: .active)
        #expect(page.ledger.map(\.root.snapshotSeq) == [30, 3, 20])
        // A fresh record after replace-in-place is appended and found.
        page.record(root("n", seq: 40), as: .active)
        page.advertisedRoots = ["n"]
        #expect(page.rehydratedRetention()?.retainedRestoreRoots.map(\.snapshotSeq) == [40])
    }

}
