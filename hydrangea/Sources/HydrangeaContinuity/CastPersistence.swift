import Foundation
import HydrangeaProtocol

// Keep the portable Continuity target independent of the app's logging shim.
#if canImport(os)
import os
#endif

/// Mesh-cast tracing (publish drops, catch-up failures) — Console.app category "cast" on
/// Darwin, stderr elsewhere. A function boundary keeps OSLog interpolation out of the portable
/// target while preserving the app's single cast-log choke point.
func logCastError(_ message: @autoclosure () -> String) {
    let rendered = message()
#if canImport(os)
    Logger(subsystem: "com.nucleic", category: "cast")
        .error("\(rendered, privacy: .public)")
#else
    FileHandle.standardError.write(Data("[com.nucleic.cast] error: \(rendered)\n".utf8))
#endif
}

/// The tip of one (origin, channel) this device holds — what a catch-up serve iterates and what
/// a subscriber sends as its cursors (`CastCursor(afterSeq: tipSeq)`).
public struct CastTip: Codable, Sendable, Equatable {
    public let originHostID: String
    public let channel: String
    public let mode: CastMode
    /// Highest retained `castSeq`.
    public let tipSeq: UInt64
    /// Lowest retained `castSeq` — the retention floor. A stream subscriber whose cursor is
    /// below `floorSeq - 1` has an unrecoverable gap here (⇒ `reset`).
    public let floorSeq: UInt64

    public init(
        originHostID: String, channel: String, mode: CastMode,
        tipSeq: UInt64, floorSeq: UInt64
    ) {
        self.originHostID = originHostID
        self.channel = channel
        self.mode = mode
        self.tipSeq = tipSeq
        self.floorSeq = floorSeq
    }
}

/// Durable storage for mesh casts — owned publishes and mirrored peers' casts in one table,
/// keyed by the mesh-wide identity `(originHostID, channel, castSeq)`. Implemented by
/// `GRDBMetadataStore` (the `cast_event` table, v27); a seam like `SessionMetadataStore` so
/// tests run it on the in-memory queue.
///
/// All writes are transactional and idempotent:
/// - `publishCast` assigns the next per-(origin, channel) seq, compacts state channels per key,
///   and sweeps stream retention, in one transaction.
/// - `ingestCasts` is INSERT-OR-IGNORE on the identity PK and returns ONLY the rows actually
///   inserted — the changed-guard that makes re-forward gossip loops terminate (a cast seen
///   twice inserts nothing ⇒ re-broadcasts nothing).
public protocol CastPersisting: Sendable {
    /// Publish one cast as `origin` (this device): assign the next castSeq durably, compact /
    /// sweep, and return the stored cast for fanout.
    func publishCast(
        origin: String, channel: String, mode: CastMode, key: String?,
        typeID: String, payload: Data, deleted: Bool, sentAt: Date
    ) async throws -> WireCast

    /// Idempotently store casts received from a peer; returns only the freshly inserted ones
    /// (state-compacted rows that were immediately superseded are still returned — the caller
    /// re-broadcasts what was new *to this device*, receivers compact for themselves).
    func ingestCasts(_ casts: [WireCast]) async throws -> [WireCast]

    /// Replace everything held for one (origin, channel) with `casts` — the `reset` apply path
    /// (a state snapshot from a fresher holder, or a stream re-baseline past a gap).
    func replaceCasts(origin: String, channel: String, with casts: [WireCast]) async throws

    /// Every (origin, channel) held, with tips + retention floors.
    func castTips() async throws -> [CastTip]

    /// Stream serve: ordered casts with `castSeq > afterSeq` for one (origin, channel).
    func castsAfter(origin: String, channel: String, afterSeq: UInt64) async throws -> [WireCast]

    /// State serve: the compacted latest-per-key set (excluding `deleted` tombstones older than
    /// live values is the writer's job; tombstones themselves are returned so late joiners drop
    /// the key too).
    func castStateSnapshot(origin: String, channel: String) async throws -> [WireCast]

    /// The state snapshot of one channel across every origin holding it (tombstones included),
    /// ordered by origin then seq. A bounded read for a launch-time seed: it touches only that
    /// channel's rows, where `castTips()` scans the whole table (stream channels included).
    func castStateSnapshot(channel: String) async throws -> [WireCast]

    /// `castStateSnapshot(channel:)` plus how long the read itself took, in milliseconds. A store
    /// that reads through a serial writer reports only the time inside its read closure (the SQL),
    /// so the caller can tell store time from the time spent waiting for the store's executor and
    /// the cooperative pool (the 1035 launch's 16.3 s "read" was mostly the latter).
    func castStateSnapshotTimed(channel: String) async throws -> (casts: [WireCast], readMilliseconds: Int)

    /// Drop everything from one origin — unpair/revoke cleanup.
    func removeCasts(origin: String) async throws
}

extension CastPersisting {
    /// Default for stores without a channel index: the tips, then each origin's snapshot.
    public func castStateSnapshot(channel: String) async throws -> [WireCast] {
        var result: [WireCast] = []
        for tip in try await castTips() where tip.channel == channel {
            result += try await castStateSnapshot(origin: tip.originHostID, channel: channel)
        }
        return result
    }

    /// Default: the whole call is the read (a store with no separate executor has no wait to
    /// separate out).
    public func castStateSnapshotTimed(
        channel: String
    ) async throws -> (casts: [WireCast], readMilliseconds: Int) {
        let clock = ContinuousClock()
        let began = clock.now
        let casts = try await castStateSnapshot(channel: channel)
        let parts = began.duration(to: clock.now).components
        return (casts, Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000))
    }
}
