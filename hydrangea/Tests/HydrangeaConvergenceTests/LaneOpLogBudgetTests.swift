import Foundation
import Testing

@testable import HydrangeaConvergence
@testable import HydrangeaProtocol

@Suite struct LaneOpLogBudgetTests {
    private static let mib = 1024 * 1024

    private static func append(_ id: Int, bytes: Int) -> LaneOp {
        .nativeAppend(
            backendSessionID: "s", relativePath: "n.jsonl", offset: UInt64(id),
            bytes: Data(count: bytes))
    }

    @Test func inlineBytesCountAgainstTheBudget() {
        var log = LaneOpLog(epoch: 1)
        for i in 0..<4_096 { log.append([Self.append(i, bytes: Self.mib)]) }
        #expect(log.heldBytes <= LaneOpLog.defaultMaxChunkBytes)
        #expect(log.heldBytes <= log.maxBytes)
        #expect(log.evictions > 0)
        #expect(log.lastOpSeq == 4_096)
    }

    @Test func anOversizeCaptureIsHeldAsMetadataOnly() {
        var log = LaneOpLog(epoch: 1)
        let big = Data(count: 200 * Self.mib)
        log.append([.delete(path: "a")])
        log.append(
            [.write(path: "big", executable: false, size: 200 * UInt64(Self.mib), digest: "d", chunks: ["k"])],
            newChunks: ["k": big])
        #expect(log.chunk("k") == nil)
        #expect(log.droppedPayloads == 1)
        #expect(log.heldBytes < 1_024)
        #expect(log.canReplay(from: LaneCursor(epoch: 1, opSeq: 0)))
        #expect(log.records(after: 0)?.count == 2)
    }

    @Test func anOversizeInlineOpIsAReplayBarrier() {
        var log = LaneOpLog(epoch: 1, maxOps: 10, maxChunkBytes: 4_096)
        log.append([.delete(path: "a"), .delete(path: "b")])
        log.append([Self.append(0, bytes: 8_192)])
        log.append([.delete(path: "c")])
        #expect(!log.canReplay(from: LaneCursor(epoch: 1, opSeq: 0)))
        #expect(!log.canReplay(from: LaneCursor(epoch: 1, opSeq: 2)))
        #expect(log.canReplay(from: LaneCursor(epoch: 1, opSeq: 3)))
        #expect(log.firstRetainedOpSeq == 4)
        #expect(log.records(after: 3)?.map(\.opSeq) == [4])
        #expect(log.droppedPayloads == 1)
    }

    @Test func theChunkIndexFollowsEvictionAndReuse() {
        var log = LaneOpLog(epoch: 1, maxOps: 2, maxChunkBytes: 4_096)
        func write(_ path: String) -> LaneOp {
            .write(path: path, executable: false, size: 4, digest: "d", chunks: ["k"])
        }
        log.append([write("a")], newChunks: ["k": Data(count: 4)])
        log.append([write("b")], newChunks: ["k": Data(count: 4)])
        #expect(log.chunk("k")?.count == 4)
        log.append([.delete(path: "x"), .delete(path: "y")])
        #expect(log.chunk("k") == nil)
    }

    @Test func resetZeroesTheCounters() {
        var log = LaneOpLog(epoch: 1, maxOps: 2, maxChunkBytes: 4_096)
        log.append([Self.append(0, bytes: 8_192)])
        log.append([.delete(path: "a"), .delete(path: "b"), .delete(path: "c")])
        #expect(log.evictions > 0 && log.droppedPayloads > 0)
        log.reset(epoch: 2)
        #expect(log.heldBytes == 0)
        #expect(log.evictions == 0)
        #expect(log.droppedPayloads == 0)
        #expect(log.firstRetainedOpSeq == 1)
        #expect(log.canReplay(from: LaneCursor(epoch: 2, opSeq: 0)))
    }
}
