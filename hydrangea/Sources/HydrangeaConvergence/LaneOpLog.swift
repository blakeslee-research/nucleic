import Foundation
import HydrangeaProtocol

/// The owner's in-memory ring of one lane's recent ops (B5 §3.2): 4,096 ops or 64 MiB of new
/// chunk bytes, whichever is reached first. A follower whose cursor is still in the ring catches
/// up by replay; one that fell out of it, or that holds another epoch, is reset.
///
/// - `opSeq` is dense from 1 within an epoch; a cursor names the last op applied (0: none).
/// - The oldest ops are evicted at the limits. The epoch moves only on `reset(epoch:)`: when the
///   process starts, the owner generation changes, or the owner throws the ring away.
/// - Each op keeps the chunk bytes that were new when it was captured, so a replay can carry
///   them without re-reading the tree.
public struct LaneOpLog: Sendable {
    public static let defaultMaxOps = 4_096
    public static let defaultMaxChunkBytes = 64 * 1024 * 1024

    private struct Entry: Sendable {
        var record: LaneOpRecord
        var chunks: [String: Data]
        var chunkBytes: Int
    }

    public private(set) var epoch: UInt64
    /// The last op appended in this epoch; 0 before any.
    public private(set) var lastOpSeq: UInt64 = 0
    public let maxOps: Int
    public let maxChunkBytes: Int
    private var entries: [Entry] = []
    private var heldChunkBytes = 0
    /// How many times the ring evicted, for diagnostics and tests.
    public private(set) var evictions = 0

    public init(
        epoch: UInt64, maxOps: Int = defaultMaxOps, maxChunkBytes: Int = defaultMaxChunkBytes
    ) {
        self.epoch = epoch
        self.maxOps = max(1, maxOps)
        self.maxChunkBytes = max(0, maxChunkBytes)
    }

    public var cursor: LaneCursor { LaneCursor(epoch: epoch, opSeq: lastOpSeq) }

    /// The oldest op a replay can still start from; `lastOpSeq + 1` when the ring is empty.
    public var firstRetainedOpSeq: UInt64 { entries.first?.record.opSeq ?? lastOpSeq + 1 }

    /// Appends `ops` in order, attributing each new chunk to the first op that names it.
    @discardableResult
    public mutating func append(_ ops: [LaneOp], newChunks: [String: Data] = [:]) -> [LaneOpRecord] {
        var unattributed = newChunks
        var records: [LaneOpRecord] = []
        for op in ops {
            lastOpSeq += 1
            let record = LaneOpRecord(opSeq: lastOpSeq, op: op)
            var mine: [String: Data] = [:]
            for id in op.chunkIDs {
                if let bytes = unattributed.removeValue(forKey: id) { mine[id] = bytes }
            }
            let bytes = mine.values.reduce(0) { $0 + $1.count }
            entries.append(Entry(record: record, chunks: mine, chunkBytes: bytes))
            heldChunkBytes += bytes
            records.append(record)
        }
        evict()
        return records
    }

    /// Whether a follower at `cursor` can be served by replay rather than a reset.
    public func canReplay(from cursor: LaneCursor?) -> Bool {
        guard let cursor, cursor.epoch == epoch, cursor.opSeq <= lastOpSeq else { return false }
        return cursor.opSeq + 1 >= firstRetainedOpSeq
    }

    /// Every op after `opSeq`, or nil when the ring no longer reaches back that far.
    public func records(after opSeq: UInt64) -> [LaneOpRecord]? {
        guard canReplay(from: LaneCursor(epoch: epoch, opSeq: opSeq)) else { return nil }
        return entries.filter { $0.record.opSeq > opSeq }.map(\.record)
    }

    /// The bytes of a chunk an op in the ring brought, if it is still held.
    public func chunk(_ id: String) -> Data? {
        for entry in entries.reversed() {
            if let bytes = entry.chunks[id] { return bytes }
        }
        return nil
    }

    /// Starts a new epoch with an empty ring.
    public mutating func reset(epoch: UInt64) {
        self.epoch = epoch
        lastOpSeq = 0
        entries.removeAll()
        heldChunkBytes = 0
    }

    private mutating func evict() {
        while entries.count > maxOps || (heldChunkBytes > maxChunkBytes && entries.count > 1) {
            heldChunkBytes -= entries.removeFirst().chunkBytes
            evictions += 1
        }
    }
}
