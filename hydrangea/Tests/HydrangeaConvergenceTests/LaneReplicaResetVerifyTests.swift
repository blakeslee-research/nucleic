import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// D15: a follower deletes what a reset omits, so a reset it cannot prove whole must delete
/// nothing. The parts must form `0...last`, repeat one tree ID that equals the reset's manifest ID,
/// and assemble to exactly that tree; anything else drops the reset and asks for a fresh listing.
@Suite("Lane replica, reset verification", .serialized)
struct LaneReplicaResetVerifyTests {
    typealias Stream = LaneOpStreamTests
    typealias Rig = LaneReplicaNonDestructiveTests.Rig

    static let owned = ["a.txt": "A\n", "b.txt": "B\n", "c.txt": "C\n"]

    /// A rig whose follower already holds the owner's files (seeded), plus `keep.txt` the owner
    /// does not have, so a reset that applied would delete it.
    static func rig() async throws -> Rig {
        try await LaneReplicaNonDestructiveTests.rig(
            policy: .destructive, ownerFiles: owned, localFiles: owned.merging(["keep.txt": "mine\n"]) { first, _ in first })
    }

    struct Parts {
        var reset: LaneReset
        var epoch: UInt64
        var paths: [String]
        var parts: [LaneSnapshotPart]
    }

    /// The owner's real reset, re-cut into one part per path (a part for each entry, in order).
    static func parts(_ rig: inout Rig) throws -> Parts {
        let frames = rig.publisher.attach(peer: "peer", request: rig.request(), now: Stream.at)
        let first = try #require(frames.first)
        let reset = try #require(first.reset)
        let batch = try Stream.sealer.open(try #require(first.sealedOps), keyGeneration: first.keyGeneration)
        let whole = try #require(batch.snapshot)
        let paths = whole.entries.keys.sorted()
        let parts = paths.enumerated().map { index, path in
            LaneSnapshotPart(
                entries: [path: whole.entries[path]!], base: whole.base, part: index,
                last: index == paths.count - 1, treeID: whole.treeID)
        }
        return Parts(reset: reset, epoch: first.epoch, paths: paths, parts: parts)
    }

    static func frame(_ parts: Parts, _ part: LaneSnapshotPart, seq: UInt64) throws -> LaneFrame {
        LaneFrame(
            subject: LaneReplicaNonDestructiveTests.subject, epoch: parts.epoch, frameSeq: seq,
            ownerGeneration: 1, sealedOps: try Stream.sealer.seal(LaneBatch(snapshot: part)),
            keyGeneration: Stream.sealer.wireKeyGeneration, reset: part.part == 0 ? parts.reset : nil)
    }

    /// Feeds `order` (indexes into the parts) straight to the replica, answering chunk requests
    /// from the publisher; returns every receipt.
    static func feed(_ rig: inout Rig, _ parts: Parts, order: [Int]) throws -> [LaneReceipt] {
        var receipts: [LaneReceipt] = []
        var queue: [LaneFrame] = try order.enumerated().map {
            try frame(parts, parts.parts[$1], seq: UInt64($0 + 1))
        }
        while !queue.isEmpty {
            let receipt = rig.replica.receive(queue.removeFirst(), sealer: Stream.sealer)
            receipts.append(receipt)
            if receipt.reattach { break }
            if let ack = receipt.ack, !ack.missingChunks.isEmpty {
                queue += rig.publisher.receive(ack, from: "peer", now: Stream.at)
            }
        }
        return receipts
    }

    @Test func aMultiPartResetArrivingOutOfOrderStillCompletes() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        let parts = try Self.parts(&rig)
        #expect(parts.parts.count >= 4)
        // Part 0 carries the reset; the middle parts may arrive in any order before `last`.
        var order = Array(0..<parts.parts.count)
        order.swapAt(1, 2)
        let receipts = try Self.feed(&rig, parts, order: order)
        #expect(receipts.contains { $0.completedReset })
        #expect(receipts.allSatisfy { !$0.reattach })
        #expect(rig.replica.resetsRejected == 0)
        #expect(rig.replica.treeID == parts.reset.manifestID)
        #expect(rig.local("keep.txt") == nil)
        #expect(rig.local("b.txt") == "B\n")
    }

    @Test func aDroppedMiddlePartLeavesTheSeededFileAndAsksForAReset() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        let parts = try Self.parts(&rig)
        let dropped = try #require(parts.paths.firstIndex(of: "b.txt"))
        #expect(dropped > 0 && dropped < parts.parts.count - 1)
        let order = Array(0..<parts.parts.count).filter { $0 != dropped }
        let receipts = try Self.feed(&rig, parts, order: order)
        let last = try #require(receipts.last)
        #expect(last.reattach && last.resetRequired)
        #expect(!receipts.contains { $0.completedReset })
        #expect(rig.replica.resetsRejected == 1)
        #expect(!rig.replica.isResetting)
        #expect(rig.local("b.txt") == "B\n")
        #expect(rig.local("keep.txt") == "mine\n")
    }

    @Test func aForgedTreeIDDeletesNothing() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        var parts = try Self.parts(&rig)
        // Every part repeats a tree ID that is not the reset's manifest ID.
        parts.parts = parts.parts.map {
            var part = $0
            part.treeID = "lane-tree:forged"
            return part
        }
        var receipts = try Self.feed(&rig, parts, order: Array(0..<parts.parts.count))
        #expect(receipts.last?.reattach == true && receipts.last?.resetRequired == true)
        #expect(rig.replica.resetsRejected == 1)
        #expect(rig.local("keep.txt") == "mine\n")

        // The right tree ID over entries that were tampered with does not match either.
        var tampered = try Self.parts(&rig)
        let path = tampered.paths[1]
        var entry = tampered.parts[1].entries[path]!
        entry.digest = String(repeating: "0", count: 64)
        tampered.parts[1].entries[path] = entry
        receipts = try Self.feed(&rig, tampered, order: Array(0..<tampered.parts.count))
        #expect(receipts.last?.reattach == true && receipts.last?.resetRequired == true)
        #expect(rig.replica.resetsRejected == 2)
        #expect(rig.local("keep.txt") == "mine\n")
        #expect(rig.local(path) != nil)
    }

    @Test func partsDisagreeingOnTheTreeIDAreRejected() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        var parts = try Self.parts(&rig)
        parts.parts[1].treeID = "lane-tree:other"
        let receipts = try Self.feed(&rig, parts, order: Array(0..<parts.parts.count))
        #expect(receipts.last?.reattach == true)
        #expect(rig.replica.resetsRejected == 1)
        #expect(rig.local("keep.txt") == "mine\n")
    }

    @Test func aDuplicatePartIndexIsDrift() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        let parts = try Self.parts(&rig)
        let receipts = try Self.feed(&rig, parts, order: [0, 1, 1, 2, 3])
        let drift = try #require(receipts.last)
        #expect(drift.reattach && drift.resetRequired)
        #expect(receipts.count == 3)
        #expect(rig.replica.resetsRejected == 1)
        #expect(!rig.replica.isResetting)
        #expect(rig.local("keep.txt") == "mine\n")
    }

    @Test func aPartAfterLastIsDrift() async throws {
        var rig = try await Self.rig()
        defer { rig.repo.cleanup() }
        let parts = try Self.parts(&rig)
        let count = parts.parts.count
        // `last` arrives before the middle: the stream is out of its contract, not just late.
        let receipts = try Self.feed(&rig, parts, order: [0, count - 1, 1])
        // The early `last` fails the proof at once (parts 1...count-2 are missing)...
        #expect(receipts.count == 2)
        #expect(receipts.last?.reattach == true && receipts.last?.resetRequired == true)
        #expect(rig.replica.resetsRejected == 1)
        #expect(rig.local("keep.txt") == "mine\n")
    }
}
