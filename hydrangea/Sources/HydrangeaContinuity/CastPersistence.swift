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

/// One channel snapshot read off the store's reader queue (`castStateSnapshotOnReaderQueue`).
public struct CastStateSnapshotRead: Sendable {
    public var casts: [WireCast]
    /// The SQL and row decode inside the read body, in whole milliseconds.
    public var readMilliseconds: Int
    /// When the read body began running on the store's reader (after the store's reader
    /// acquisition, so a caller measuring from its request sees the acquire time).
    public var enteredAt: ContinuousClock.Instant
    /// When the read finished and was handed to `deliver`, stamped on the delivering thread.
    public var deliveredAt: ContinuousClock.Instant

    public init(
        casts: [WireCast], readMilliseconds: Int,
        enteredAt: ContinuousClock.Instant, deliveredAt: ContinuousClock.Instant
    ) {
        self.casts = casts
        self.readMilliseconds = readMilliseconds
        self.enteredAt = enteredAt
        self.deliveredAt = deliveredAt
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

    /// `castStateSnapshotTimed(channel:)` through the store's own asynchronous read API, with the
    /// answer DELIVERED from the store's reader queue instead of resumed on the cooperative pool:
    /// `deliver` runs on whatever thread finished the read (GRDB: the reader's dispatch queue), so
    /// a cooperative pool saturated by other work cannot delay the read, nor the stamps taken in
    /// `deliver` (the 1037 launch's seed took 17.5 s with a 0 ms SQL while the durability pass held
    /// the pool). `enteredAt`/`readMilliseconds` of the result are stamped inside the read body.
    /// `deliver` is called exactly once and must be quick (stamp, hand off, return).
    func castStateSnapshotOnReaderQueue(
        channel: String,
        deliver: @escaping @Sendable (Result<CastStateSnapshotRead, Error>) -> Void)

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

    /// Default: a detached userInitiated task runs the plain timed read and delivers from it. A
    /// store with a real reader queue overrides this so the read never waits for the pool.
    public func castStateSnapshotOnReaderQueue(
        channel: String,
        deliver: @escaping @Sendable (Result<CastStateSnapshotRead, Error>) -> Void
    ) {
        Task.detached(priority: .userInitiated) {
            let entered = ContinuousClock.now
            do {
                let read = try await self.castStateSnapshotTimed(channel: channel)
                deliver(.success(CastStateSnapshotRead(
                    casts: read.casts, readMilliseconds: read.readMilliseconds,
                    enteredAt: entered, deliveredAt: ContinuousClock.now)))
            } catch {
                deliver(.failure(error))
            }
        }
    }

    /// `castStateSnapshotOnReaderQueue` as an async call: the continuation is resumed from the
    /// delivering thread, so the one cooperative step is the awaiting task's own resume (its
    /// stamps are already in the result).
    public func castStateSnapshotOnReaderQueue(
        channel: String
    ) async throws -> CastStateSnapshotRead {
        try await withCheckedThrowingContinuation { continuation in
            castStateSnapshotOnReaderQueue(channel: channel) { continuation.resume(with: $0) }
        }
    }
}
