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

}
