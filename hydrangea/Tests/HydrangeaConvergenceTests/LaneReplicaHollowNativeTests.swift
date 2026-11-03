import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// B9 W1: an owner strips a mirror's native appends of their bytes (`LanePublisher.hollowed`), and
/// the mirror's replica (`ignoresNativeOps`) only moves its cursor past them. A lane that keeps the
/// native file never applies one: the owner's tail never sends an empty append, so a hollow one is
/// a stream meant for a mirror (a frame of it still in flight when a mirror became a standby), and
/// applying it would cut the file at its offset and leave the next append zeros. And ops held past
/// a hole go with the reattach, so only the replay fills it.
@Suite("Lane replica, hollow native appends", .serialized)
struct LaneReplicaHollowNativeTests {
    typealias Stream = LaneOpStreamTests

    static let relative = "projects/p/b-1.jsonl"

    static func append(_ text: String, at offset: UInt64) -> LaneOp {
        .nativeAppend(
            backendSessionID: "b-1", relativePath: relative, offset: offset, bytes: Data(text.utf8))
    }

    /// The publisher's next frame for the standby, its native appends emptied as a mirror's are.
    static func hollowed(_ frame: LaneFrame) throws -> LaneFrame {
        let batch = try Stream.sealer.open(
            try #require(frame.sealedOps), keyGeneration: frame.keyGeneration)
        var hollow = batch
        hollow.ops = batch.ops.map(LanePublisher.hollowed)
        return LaneFrame(
            subject: frame.subject, epoch: frame.epoch, frameSeq: frame.frameSeq,
            ownerGeneration: frame.ownerGeneration, sealedOps: try Stream.sealer.seal(hollow),
            keyGeneration: frame.keyGeneration, opSeqRange: frame.opSeqRange)
    }

    /// A standby's lane past its first reset, holding `abc` as its native copy.
    static func attached() async throws -> Stream.Pair {
        var pair = try await Stream.pair()
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &pair)
        Stream.pump(pair.publisher.publish(ops: [append("abc", at: 0)], now: Stream.at)["standby"] ?? [], &pair)
        #expect(native(pair.replica) == Data("abc".utf8))
        return pair
    }

    static func native(_ replica: LaneReplica) -> Data? {
        replica.nativeFile(relative).flatMap { FileManager.default.contents(atPath: $0.path) }
    }

    @Test func aHollowAppendIsDriftForALaneThatKeepsTheNativeFile() async throws {
        var pair = try await Self.attached()
        defer { pair.repo.cleanup() }
        let before = try #require(pair.replica.cursor)
        let frames = pair.publisher.publish(ops: [Self.append("def", at: 3)], now: Stream.at)["standby"] ?? []
        let receipt = pair.replica.receive(try Self.hollowed(try #require(frames.first)), sealer: Stream.sealer)
        // Not applied: the file is as it was, the cursor did not move, and a reset is asked for.
        #expect(receipt.reattach && receipt.resetRequired)
        #expect(receipt.opsApplied == 0 && receipt.ack == nil)
        #expect(pair.replica.cursor == before)
        #expect(Self.native(pair.replica) == Data("abc".utf8))
        // The reset (the node restarts the owner's native tail for it) brings the whole file back.
        pair.replica.dropCursor()
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at),
            &pair)
        Stream.pump(pair.publisher.publish(ops: [Self.append("abcdef", at: 0)], now: Stream.at)["standby"] ?? [], &pair)
        #expect(Self.native(pair.replica) == Data("abcdef".utf8))
        #expect(pair.replica.cursor == pair.publisher.cursor)
    }

    @Test func aMirrorTakesAHollowAppendAsItsOpSeqAlone() async throws {
        var pair = try await Stream.pair()
        defer { pair.repo.cleanup() }
        let base = URL(fileURLWithPath: pair.repo.container).appendingPathComponent("mirror")
        let mirror = LaneReplica(
            subject: Stream.subject, treeRoot: base.appendingPathComponent("tree"),
            stateRoot: base.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: base.appendingPathComponent("chunks")),
            options: LaneReplicaOptions(ignoresNativeOps: true))
        var queue = pair.publisher.attach(
            peer: "mirror",
            request: LaneFollowRequest(subject: Stream.subject, role: .mirror, ownerGeneration: 1),
            now: Stream.at)
        while !queue.isEmpty {
            let receipt = mirror.receive(queue.removeFirst(), sealer: Stream.sealer)
            if let ack = receipt.ack { queue += pair.publisher.receive(ack, from: "mirror", now: Stream.at) }
        }
        let frames = pair.publisher.publish(ops: [Self.append("abc", at: 0)], now: Stream.at)["mirror"] ?? []
        // The owner already sent it hollow; it applies as nothing but its opSeq.
        #expect(try Stream.sealer.open(
            try #require(frames.first?.sealedOps), keyGeneration: frames.first?.keyGeneration
        ).ops.allSatisfy {
            if case .nativeAppend(_, _, _, let bytes) = $0.op { return bytes.isEmpty }
            return true
        })
        let receipt = mirror.receive(try #require(frames.first), sealer: Stream.sealer)
        #expect(!receipt.reattach && receipt.opsApplied == 1)
        #expect(mirror.cursor == pair.publisher.cursor)
        #expect(mirror.nativeRelativePaths.isEmpty)
    }

    @Test func aHoleReattachDropsWhatWasHeldPastIt() async throws {
        var pair = try await Self.attached()
        defer { pair.repo.cleanup() }
        let start = try #require(pair.replica.cursor).opSeq
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: pair.repo.root).appendingPathComponent("x.txt"))
        let first = await Stream.publish(&pair, scope: ["x.txt"])
        try Data("y\n".utf8).write(to: URL(fileURLWithPath: pair.repo.root).appendingPathComponent("y.txt"))
        let second = await Stream.publish(&pair, scope: ["y.txt"])
        #expect(first.count == 1 && second.count == 1)
        // The later frame first: a hole, so the lane asks for a replay and keeps nothing past it.
        let hole = pair.replica.receive(try #require(second.first), sealer: Stream.sealer)
        #expect(hole.reattach && !hole.resetRequired)
        // The hole fills: only that op applies; what was held past it waits for the replay.
        let filled = pair.replica.receive(try #require(first.first), sealer: Stream.sealer)
        #expect(!filled.reattach && filled.opsApplied == 1)
        #expect(pair.replica.cursor?.opSeq == start + 1)
        #expect(pair.file("x.txt") == Data("x\n".utf8))
        #expect(pair.file("y.txt") == nil)
        // The replay from the cursor brings it.
        Stream.pump(
            pair.publisher.attach(
                peer: "standby", request: Stream.request(cursor: pair.replica.cursor), now: Stream.at),
            &pair)
        #expect(pair.file("y.txt") == Data("y\n".utf8))
        #expect(pair.replica.cursor == pair.publisher.cursor)
    }
}
