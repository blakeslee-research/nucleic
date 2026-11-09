import Foundation
import GRDB
import HydrangeaProtocol
import os
import HydrangeaContinuity

/// Mesh-cast persistence (`CastPersisting`) over the `cast_event` table (v27). Every method is
/// one write transaction, so seq assignment, compaction, and retention can't tear.
extension GRDBMetadataStore: CastPersisting {
    public func publishCast(
        origin: String, channel: String, mode: CastMode, key: String?,
        typeID: String, payload: Data, deleted: Bool, sentAt: Date
    ) async throws -> WireCast {
        try await writer.write { db in
            let tip = try UInt64.fetchOne(
                db,
                sql: "SELECT MAX(cast_seq) FROM cast_event WHERE origin_host_id = ? AND channel = ?",
                arguments: [origin, channel]) ?? 0
            let cast = WireCast(
                originHostID: origin, channel: channel, castSeq: tip + 1, mode: mode,
                key: key, typeID: typeID, payload: payload, deleted: deleted, sentAt: sentAt)
            try Self.insert(cast, into: db, orIgnore: false)
            try Self.compactAndSweep(db, origin: origin, channel: channel, mode: mode, key: key)
            return cast
        }
    }

    public func ingestCasts(_ casts: [WireCast]) async throws -> [WireCast] {
        guard !casts.isEmpty else { return [] }
        return try await writer.write { db in
            var inserted: [WireCast] = []
            for cast in casts {
                try Self.insert(cast, into: db, orIgnore: true)
                if db.changesCount > 0 { inserted.append(cast) }
            }
            // Compact/sweep once per (origin, channel, key) actually touched.
            var seen = Set<String>()
            for cast in inserted {
                let sweepKey = "\(cast.originHostID)\u{1}\(cast.channel)\u{1}\(cast.key ?? "")"
                guard seen.insert(sweepKey).inserted else { continue }
                try Self.compactAndSweep(
                    db, origin: cast.originHostID, channel: cast.channel,
                    mode: cast.mode, key: cast.key)
            }
            return inserted
        }
    }

    public func replaceCasts(origin: String, channel: String, with casts: [WireCast]) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM cast_event WHERE origin_host_id = ? AND channel = ?",
                arguments: [origin, channel])
            for cast in casts where cast.originHostID == origin && cast.channel == channel {
                try Self.insert(cast, into: db, orIgnore: true)
            }
        }
    }

    public func castTips() async throws -> [CastTip] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT origin_host_id, channel, MIN(mode) AS mode,
                       MAX(cast_seq) AS tip, MIN(cast_seq) AS floor
                FROM cast_event GROUP BY origin_host_id, channel
                """)
            return rows.map { row in
                CastTip(
                    originHostID: row["origin_host_id"], channel: row["channel"],
                    mode: CastMode(rawValue: row["mode"]),
                    tipSeq: row["tip"], floorSeq: row["floor"])
            }
        }
    }

    public func castsAfter(
        origin: String, channel: String, afterSeq: UInt64
    ) async throws -> [WireCast] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM cast_event
                WHERE origin_host_id = ? AND channel = ? AND cast_seq > ?
                ORDER BY cast_seq ASC
                """, arguments: [origin, channel, afterSeq]).map(Self.cast(from:))
        }
    }

    public func castStateSnapshot(origin: String, channel: String) async throws -> [WireCast] {
        // Write-time compaction keeps exactly the latest row per key, so the snapshot is just
        // everything held (tombstones included — a late joiner must drop the key too).
        try await castsAfter(origin: origin, channel: channel, afterSeq: 0)
    }

    /// One indexed range read over `idx_cast_channel` (v57): only this channel's rows, never the
    /// table-wide scan `castTips()` does.
    public func castStateSnapshot(channel: String) async throws -> [WireCast] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: Self.channelSnapshotSQL, arguments: [channel])
                .map(Self.cast(from:))
        }
    }

    /// The one statement behind both channel reads; the tests run `EXPLAIN QUERY PLAN` over it.
    static let channelSnapshotSQL = """
        SELECT * FROM cast_event
        WHERE channel = ?
        ORDER BY origin_host_id ASC, cast_seq ASC
        """

    /// `castStateSnapshot(channel:)` with the SQL timed inside the read closure, which runs on the
    /// reader's own queue: `readMilliseconds` is the query and row decode only, never the time the
    /// caller spent waiting for a reader or for the cooperative pool.
    public func castStateSnapshotTimed(
        channel: String
    ) async throws -> (casts: [WireCast], readMilliseconds: Int) {
        try await writer.read { db in
            let clock = ContinuousClock()
            let began = clock.now
            let casts = try Row.fetchAll(db, sql: Self.channelSnapshotSQL, arguments: [channel])
                .map(Self.cast(from:))
            let parts = began.duration(to: clock.now).components
            let milliseconds = Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
            // The launch presence seed rides this read: a SQL that itself exceeds 1 s says the
            // store, not the node actor or the cooperative pool, is what held the seed.
            if channel == MeshCastChannel.runnerPresence, milliseconds > 1_000 {
                Logger(subsystem: "com.nucleic", category: "mesh-lifecycle").notice(
                    "presence seed read slow: sql=\(milliseconds, privacy: .public) ms rows=\(casts.count, privacy: .public)")
            }
            return (casts, milliseconds)
        }
    }

    /// `castStateSnapshotTimed` through GRDB's own asynchronous read (`asyncRead`: a reader-pool
    /// dispatch queue, no Swift concurrency anywhere in it). The read body runs on the reader's
    /// queue and `deliver` is called from that same queue, so a saturated cooperative pool delays
    /// neither the read nor the stamps: `enteredAt` is taken the moment the body starts (after the
    /// reader was acquired), `readMilliseconds` covers the SQL and decode only, `deliveredAt` is
    /// taken right before `deliver`. The 1037 launch's seed read 0 ms of SQL and still took 17.5 s;
    /// the caller can now tell the spawn, the reader acquisition and the pool apart.
    public func castStateSnapshotOnReaderQueue(
        channel: String,
        deliver: @escaping @Sendable (Result<CastStateSnapshotRead, Error>) -> Void
    ) {
        writer.asyncRead { dbResult in
            let clock = ContinuousClock()
            let entered = clock.now
            let db: Database
            do {
                db = try dbResult.get()
            } catch {
                deliver(.failure(error))
                return
            }
            do {
                let casts = try Row.fetchAll(db, sql: Self.channelSnapshotSQL, arguments: [channel])
                    .map(Self.cast(from:))
                let parts = entered.duration(to: clock.now).components
                let milliseconds = Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
                if channel == MeshCastChannel.runnerPresence, milliseconds > 1_000 {
                    Logger(subsystem: "com.nucleic", category: "mesh-lifecycle").notice(
                        "presence seed read slow: sql=\(milliseconds, privacy: .public) ms rows=\(casts.count, privacy: .public)")
                }
                deliver(.success(CastStateSnapshotRead(
                    casts: casts, readMilliseconds: milliseconds,
                    enteredAt: entered, deliveredAt: clock.now)))
            } catch {
                deliver(.failure(error))
            }
        }
    }

    public func removeCasts(origin: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM cast_event WHERE origin_host_id = ?", arguments: [origin])
        }
    }

    // MARK: - Internals

    private static func insert(_ cast: WireCast, into db: Database, orIgnore: Bool) throws {
        try db.execute(sql: """
            INSERT \(orIgnore ? "OR IGNORE " : "")INTO cast_event
              (origin_host_id, channel, cast_seq, mode, key, type_id, payload, deleted,
               sent_at, received_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [
                cast.originHostID, cast.channel, cast.castSeq, cast.mode.rawValue, cast.key,
                cast.typeID, cast.payload, cast.deleted, cast.sentAt, Date(),
            ])
    }

    private static func cast(from row: Row) -> WireCast {
        WireCast(
            originHostID: row["origin_host_id"], channel: row["channel"],
            castSeq: row["cast_seq"], mode: CastMode(rawValue: row["mode"]),
            key: row["key"], typeID: row["type_id"], payload: row["payload"],
            deleted: row["deleted"], sentAt: row["sent_at"])
    }

    /// State: keep only the newest row per compaction key. Stream: enforce the channel policy's
    /// count/age caps. Unknown channels use the cast's own stamped mode with the registry's
    /// conservative default caps.
    private static func compactAndSweep(
        _ db: Database, origin: String, channel: String, mode: CastMode, key: String?
    ) throws {
        let policy = CastChannelRegistry.policy(for: channel)
        let effectiveMode = policy.mode ?? mode
        if effectiveMode == .state {
            if let key {
                try db.execute(sql: """
                    DELETE FROM cast_event
                    WHERE origin_host_id = ? AND channel = ? AND key = ?
                      AND cast_seq < (SELECT MAX(cast_seq) FROM cast_event
                                      WHERE origin_host_id = ? AND channel = ? AND key = ?)
                    """, arguments: [origin, channel, key, origin, channel, key])
            }
        } else {
            // Count cap: keep the newest `maxEvents`.
            try db.execute(sql: """
                DELETE FROM cast_event
                WHERE origin_host_id = ? AND channel = ?
                  AND cast_seq <= (SELECT MAX(cast_seq) FROM cast_event
                                   WHERE origin_host_id = ? AND channel = ?) - ?
                """, arguments: [origin, channel, origin, channel, policy.maxEvents])
            // Age cap, on receipt time (local clock only — never the origin's `sentAt`).
            try db.execute(sql: """
                DELETE FROM cast_event
                WHERE origin_host_id = ? AND channel = ? AND received_at < ?
                """, arguments: [origin, channel, Date().addingTimeInterval(-policy.maxAge)])
        }
    }
}
