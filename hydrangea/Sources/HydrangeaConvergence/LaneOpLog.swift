import Foundation
import HydrangeaProtocol

/// The owner's in-memory ring of one lane's recent ops (B5 §3.2): 4,096 ops or 64 MiB of held
/// bytes, whichever is reached first. A follower whose cursor is still in the ring catches
/// up by replay; one that fell out of it, or that holds another epoch, is reset.
///
/// - `opSeq` is dense from 1 within an epoch; a cursor names the last op applied (0: none).
/// - The oldest ops are evicted at the limits. The epoch moves only on `reset(epoch:)`: when the
///   process starts, the owner generation changes, or the owner throws the ring away.
/// - Each op keeps the chunk bytes that were new when it was captured, so a replay can carry
///   them without re-reading the tree.
/// - The byte budget counts every byte an entry holds: its chunks, its inline bytes, and its
///   header share. An entry bigger than the whole budget never stays whole: a write keeps its
///   record and drops its chunk bytes (the publisher re-reads them from the tree), and an op
///   with inline bytes becomes a replay barrier, since its record cannot be replayed without them.
public struct LaneOpLog: Sendable {
    public static let defaultMaxOps = 4_096
    public static let defaultMaxChunkBytes = 64 * 1024 * 1024

    private struct Entry: Sendable {
        var record: LaneOpRecord
        var chunks: [String: Data]
        var bytes: Int
    }

    public private(set) var epoch: UInt64
    /// The last op appended in this epoch; 0 before any.
    public private(set) var lastOpSeq: UInt64 = 0
    public let maxOps: Int
    public let maxBytes: Int
    /// The same limit under its older name.
    public var maxChunkBytes: Int { maxBytes }
    private var entries: [Entry] = []
    /// Chunk ID to the opSeq of the newest entry holding it; entries are dense in opSeq, so that
    /// names a position.
    private var chunkIndex: [String: UInt64] = [:]
    /// Ops at or below this can no longer be replayed, because one of them was too big to keep.
    private var replayFloor: UInt64 = 0
    /// Every byte the ring holds: chunks, inline bytes, and header estimates.
    public private(set) var heldBytes = 0
    /// How many entries the ring evicted, for diagnostics and tests.
    public private(set) var evictions = 0
    /// How many ops were over the whole budget and lost their bytes (or, with inline bytes, the ring behind them).
    public private(set) var droppedPayloads = 0

    public init(
        epoch: UInt64, maxOps: Int = defaultMaxOps, maxChunkBytes: Int = defaultMaxChunkBytes
    ) {
        self.epoch = epoch
        self.maxOps = max(1, maxOps)
        self.maxBytes = max(0, maxChunkBytes)
    }

    public var cursor: LaneCursor { LaneCursor(epoch: epoch, opSeq: lastOpSeq) }

    /// The oldest op a replay can still start from; `lastOpSeq + 1` when the ring is empty.
    public var firstRetainedOpSeq: UInt64 {
        max(entries.first?.record.opSeq ?? lastOpSeq + 1, replayFloor + 1)
    }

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
            let overhead = LaneSealer.approximateSize(of: record)
            var bytes = mine.values.reduce(0) { $0 + $1.count } + op.payloadBytes + overhead
            records.append(record)
            if bytes > maxBytes {
                droppedPayloads += 1
                if op.payloadBytes > 0 {
                    // Its record cannot be replayed without its bytes: nothing up to it can be.
                    replayFloor = lastOpSeq
                    dropEntries(through: lastOpSeq)
                    continue
                }
                mine = [:]
                bytes = overhead
            }
            entries.append(Entry(record: record, chunks: mine, bytes: bytes))
            heldBytes += bytes
            for id in mine.keys { chunkIndex[id] = lastOpSeq }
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
        guard let seq = chunkIndex[id], let first = entries.first?.record.opSeq, seq >= first
        else { return nil }
        let position = Int(seq - first)
        guard position < entries.count else { return nil }
        return entries[position].chunks[id]
    }

    /// Starts a new epoch with an empty ring.
    public mutating func reset(epoch: UInt64) {
        self.epoch = epoch
        lastOpSeq = 0
        replayFloor = 0
        entries.removeAll()
        chunkIndex.removeAll()
        heldBytes = 0
        evictions = 0
        droppedPayloads = 0
    }

    private mutating func evict() {
        while !entries.isEmpty, entries.count > maxOps || heldBytes > maxBytes {
            removeFirstEntry()
        }
    }

    private mutating func dropEntries(through opSeq: UInt64) {
        while let first = entries.first, first.record.opSeq <= opSeq { removeFirstEntry() }
    }

    private mutating func removeFirstEntry() {
        let entry = entries.removeFirst()
        heldBytes -= entry.bytes
        for id in entry.chunks.keys where chunkIndex[id] == entry.record.opSeq {
            chunkIndex.removeValue(forKey: id)
        }
        evictions += 1
    }
}
