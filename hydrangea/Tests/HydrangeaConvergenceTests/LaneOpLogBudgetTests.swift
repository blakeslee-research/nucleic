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

}
