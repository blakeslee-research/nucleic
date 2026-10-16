import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// Seals and opens a lane's batches under the project key (B5 §3.2): the sealed-v2 envelope, so
/// a host that cannot open a frame's key generation cannot follow the lane.
///
/// The owner seals under one generation, its newest. A follower may hold several (`adding`), and
/// opens each frame under the generation the frame names, so a rotation on the owner reaches a
/// follower that has the new key as a reset, never a hole.
public struct LaneSealer: Sendable {
    /// What a batch's plaintext may hold so its sealed form stays under the frame cap: the
    /// envelope, nonce and tag, plus headroom for the header JSON of a large op list.
    public static let plaintextBudget = LaneFrame.maxSealedOpsBytes - 64 * 1024

    /// The generation this end seals under.
    public let key: HydrangeaLaneKey
    private var others: [UInt64: HydrangeaLaneKey] = [:]

    public init(key: HydrangeaLaneKey) {
        self.key = key
    }

    public var keyGeneration: UInt64 { key.generation }

    /// The frame's `keyGeneration` field: absent for generation 1, as the DTO defines it.
    public var wireKeyGeneration: UInt64? { key.generation == 1 ? nil : key.generation }

    /// Whether this end can open frames sealed under `generation`.
    public func holds(generation: UInt64) -> Bool {
        generation == key.generation || others[generation] != nil
    }

    /// The key for frames sealed under `generation`, when this end holds it.
    func opener(_ generation: UInt64) -> HydrangeaLaneKey? {
        generation == key.generation ? key : others[generation]
    }

    /// This sealer, also able to open frames under `other`'s generation.
    public func adding(_ other: HydrangeaLaneKey) -> LaneSealer {
        guard other.generation != key.generation else { return self }
        var copy = self
        copy.others[other.generation] = other
        return copy
    }

    public func seal(_ batch: LaneBatch) throws -> Data {
        try key.seal(try batch.encoded())
    }

    public func open(_ sealed: Data, keyGeneration: UInt64?) throws -> LaneBatch {
        let generation = keyGeneration ?? 1
        guard let opener = generation == key.generation ? key : others[generation] else {
            throw LaneBatchError.keyGeneration(frame: generation, held: key.generation)
        }
        return try LaneBatch.decode(try opener.open(sealed))
    }

    /// Splits `ops` and the chunk bytes they need into batches under the budget. Chunks always
    /// travel no later than the op that needs them: an op whose chunks alone overflow a batch is
    /// preceded by chunk-only batches, and the follower caches what arrives ahead of its op.
    public static func split(
        _ ops: [LaneOpRecord], chunks: [String: Data], budget: Int = plaintextBudget
    ) -> [LaneBatch] {
        var batches: [LaneBatch] = []
        var current = LaneBatch()
        var currentBytes = 0
        var placed = Set<String>()

        func flush() {
            guard !current.ops.isEmpty || !current.chunks.isEmpty else { return }
            batches.append(current)
            current = LaneBatch()
            currentBytes = 0
        }

        for record in ops {
            let needed = record.op.chunkIDs.filter { chunks[$0] != nil && !placed.contains($0) }
            var neededBytes = 0
            for id in Set(needed) { neededBytes += chunks[id]!.count }
            let opBytes = approximateSize(of: record)
            if currentBytes + neededBytes + opBytes > budget {
                flush()
            }
            for id in needed where !placed.contains(id) {
                let bytes = chunks[id]!
                if currentBytes + bytes.count + opBytes > budget, currentBytes > 0 {
                    flush()
                }
                current.chunks[id] = bytes
                currentBytes += bytes.count
                placed.insert(id)
            }
            current.ops.append(record)
            currentBytes += opBytes
        }
        // Chunks no op of this run names (a resend of missing chunks) go in chunk-only batches.
        for id in chunks.keys.sorted() where !placed.contains(id) {
            let bytes = chunks[id]!
            if currentBytes + bytes.count > budget, currentBytes > 0 { flush() }
            current.chunks[id] = bytes
            currentBytes += bytes.count
            placed.insert(id)
        }
        flush()
        return batches
    }

    /// A generous estimate of one op's share of the header JSON.
    static func approximateSize(of record: LaneOpRecord) -> Int {
        switch record.op {
        case .write(let path, _, _, _, let chunks):
            return 160 + path.utf8.count + (chunks?.count ?? 0) * 70
        case .symlink(let path, let target):
            return 96 + path.utf8.count + target.utf8.count
        case .delete(let path):
            return 64 + path.utf8.count
        case .rename(let from, let to):
            return 64 + from.utf8.count + to.utf8.count
        case .base:
            return 96
        case .nativeAppend(let id, let path, _, let bytes):
            return 128 + id.utf8.count + path.utf8.count + bytes.count * 4 / 3
        case .nativeReset(let id, let path):
            return 96 + id.utf8.count + path.utf8.count
        }
    }
}
