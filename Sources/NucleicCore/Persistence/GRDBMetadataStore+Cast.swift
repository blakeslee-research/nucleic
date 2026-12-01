import Foundation
import GRDB
import HydrangeaProtocol
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
import HydrangeaCore
#if canImport(os)
import os
#endif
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

    /// A STATE channel's catch-up reset for one (origin, channel), merged per key into what is
    /// stored rather than replacing it, in one write transaction (so a live cast `ingestCasts`
    /// stores meanwhile is never deleted by it). The stored row of a key is the highest cast this
    /// device has seen for it, tombstones included (compaction keeps the newest row per key, a
    /// tombstone like any other):
    ///  - a stored key the batch has no row for is removed only when `absenceRemoves` (the
    ///    origin's own complete answer, `HydrangeaNode.resetAbsenceRemoves`: its snapshot lists
    ///    every key it holds) and its row is at or below `tipSeq`; one above the tip came after
    ///    the snapshot and stays. A mirror's reset, or one chunk of a chunked answer, can lack a
    ///    key for an innocent reason (a missed cast, a later chunk), so there it is left as it is;
    ///  - a batch row is kept only above the stored row for its key: an equal seq is the same cast
    ///    (ignored), a lower one is deleted again by the key's compaction, so a removal seen at a
    ///    higher seq is not undone by an older card.
    /// A removed key keeps its row, marked a tombstone in place (`deleted = 1`, same identity):
    /// a mirror's older row for it is then compacted away and an equal one ignored, as for any
    /// stored tombstone. A row carries nothing bound to its origin, so the tombstone is a valid row:
    /// this device serves it onward in its catch-up, a holder of the real cast at that seq ignores
    /// it (primary key), and any other drops the key, which is what the origin's snapshot says.
    /// Exception: when the batch has a row of ANOTHER key at the same seq (a re-created origin
    /// store reusing its sequence), the stored row is deleted, so the origin's row can take the
    /// primary key. Stored rows without a key are deleted, not marked (only a foreign writer makes
    /// them).
    /// Known limit: the tombstone sits at the removed row's own seq, not at the tip (the tip's
    /// key belongs to the origin's row), so a mirror's row for that key above it and at or below
    /// the tip (the origin cast the key again, then lost it) is stored again; the node keeps the
    /// host removed (its record is a tombstone at the tip).
    /// Batch rows without a key, or of another origin or channel, are ignored. Returns, in seq
    /// order, the batch rows that were inserted and are still stored, and the rows marked a
    /// tombstone here: what is new to this device.
    /// Internal: the app's reset path (`AppStore.mergePeerStateReset`), not `CastPersisting`.
    func mergeStateCastReset(
        origin: String, channel: String, rows: [WireCast], tipSeq: UInt64, absenceRemoves: Bool
    ) async throws -> [WireCast] {
        try await writer.write { db in
            let rows = rows
                .filter { $0.originHostID == origin && $0.channel == channel && $0.key != nil }
                .sorted { $0.castSeq < $1.castSeq }
            let rowKeys = Set(rows.compactMap(\.key))
            let rowSeqs = Set(rows.map(\.castSeq))
            var marked: [WireCast] = []
            var held: [Row] = []
            if absenceRemoves {
                held = try Row.fetchAll(db, sql: """
                    SELECT key, MAX(cast_seq) AS seq FROM cast_event
                    WHERE origin_host_id = ? AND channel = ? GROUP BY key
                    """, arguments: [origin, channel])
            }
            for row in held {
                let key: String? = row["key"]
                let seq: UInt64 = row["seq"]
                guard seq <= tipSeq else { continue }
                if let key {
                    guard !rowKeys.contains(key) else { continue }
                    if rowSeqs.contains(seq) {
                        try db.execute(sql: """
                            DELETE FROM cast_event
                            WHERE origin_host_id = ? AND channel = ? AND key = ?
                            """, arguments: [origin, channel, key])
                        continue
                    }
                    try db.execute(sql: """
                        UPDATE cast_event SET deleted = 1
                        WHERE origin_host_id = ? AND channel = ? AND key = ? AND cast_seq = ?
                          AND deleted = 0
                        """, arguments: [origin, channel, key, seq])
                    guard db.changesCount > 0 else { continue }
                    if let tombstone = try Row.fetchOne(db, sql: """
                        SELECT * FROM cast_event
                        WHERE origin_host_id = ? AND channel = ? AND cast_seq = ?
                        """, arguments: [origin, channel, seq]).map(Self.cast(from:)) {
                        marked.append(tombstone)
                    }
                } else {
                    try db.execute(sql: """
                        DELETE FROM cast_event
                        WHERE origin_host_id = ? AND channel = ? AND key IS NULL
                        """, arguments: [origin, channel])
                }
            }
            var inserted: [WireCast] = []
            for cast in rows {
                try Self.insert(cast, into: db, orIgnore: true)
                guard db.changesCount > 0 else { continue }
                try Self.compactAndSweep(
                    db, origin: origin, channel: channel, mode: cast.mode, key: cast.key)
                inserted.append(cast)
            }
            let kept = try inserted.filter { cast in
                try UInt64.fetchOne(db, sql: """
                    SELECT MAX(cast_seq) FROM cast_event
                    WHERE origin_host_id = ? AND channel = ? AND key = ?
                    """, arguments: [origin, channel, cast.key]) == cast.castSeq
            }
            return (marked + kept).sorted { $0.castSeq < $1.castSeq }
        }
    }

    /// Each of `keys`' newest stored cast sequence for (origin, channel); a key with no row is
    /// absent. One indexed read (`idx_cast_state_key`) of just those keys, never the origin's whole
    /// snapshot: `AppStore.composerTypingRowsKept` asks it for every typing batch.
    func newestStateCastSeqs(
        origin: String, channel: String, keys: Set<String>
    ) async throws -> [String: UInt64] {
        guard !keys.isEmpty else { return [:] }
        let sortedKeys = keys.sorted()
        return try await writer.read { db in
            var newest: [String: UInt64] = [:]
            // Well under SQLite's bound-parameter limit per statement.
            for start in stride(from: 0, to: sortedKeys.count, by: 500) {
                let chunk = Array(sortedKeys[start..<min(start + 500, sortedKeys.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT key, MAX(cast_seq) AS seq FROM cast_event
                    WHERE origin_host_id = ? AND channel = ? AND key IN (\(marks))
                    GROUP BY key
                    """, arguments: StatementArguments([origin, channel] + chunk))
                for row in rows {
                    guard let key: String = row["key"] else { continue }
                    newest[key] = row["seq"]
                }
            }
            return newest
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
        let read = try await writer.read(label: "castStateSnapshotTimed:\(channel)") { db in
            try Self.timedChannelRead(db, channel: channel, monitor: nil, ticket: nil)
        }
        return (read.casts, read.readMilliseconds)
    }

    /// One channel read, timed from its first line: the query and row decode only.
    private struct TimedChannelRead: Sendable {
        var casts: [WireCast]
        var enteredAt: ContinuousClock.Instant
        var readMilliseconds: Int
    }

    /// The read body shared by the pool and dedicated-reader paths. With a `monitor`/`ticket` it
    /// reports the read as started (ending the slow-acquire wait) and finished.
    private static func timedChannelRead(
        _ db: Database, channel: String, monitor: StoreReadMonitor?,
        ticket: StoreReadMonitor.Ticket?, holdsPoolReader: Bool = true
    ) throws -> TimedChannelRead {
        let clock = ContinuousClock()
        let entered = clock.now
        if let monitor, let ticket { monitor.entered(ticket, holdsPoolReader: holdsPoolReader) }
        defer { if let monitor, let ticket { monitor.finished(ticket) } }
        let casts = try Row.fetchAll(db, sql: Self.channelSnapshotSQL, arguments: [channel])
            .map(Self.cast(from:))
        let milliseconds = StoreReadMonitor.milliseconds(entered.duration(to: clock.now))
        // The launch presence seed rides this read: a SQL that itself exceeds 1 s says the
        // store, not the node actor or the cooperative pool, is what held the seed.
        if channel == MeshCastChannel.runnerPresence, milliseconds > 1_000 {
            Logger(subsystem: "com.nucleic", category: "mesh-lifecycle").notice(
                "presence seed read slow: sql=\(milliseconds, privacy: .public) ms rows=\(casts.count, privacy: .public)")
        }
        return TimedChannelRead(casts: casts, enteredAt: entered, readMilliseconds: milliseconds)
    }

    /// `castStateSnapshotTimed` for the launch presence seed, on the store's DEDICATED read-only
    /// connection (`LaunchReader`: a second `DatabaseQueue` on the same WAL file, GCD only), with
    /// the pool's `asyncRead` as the fallback when that connection is unavailable (an in-memory
    /// store, or the file could not be opened). Nothing here awaits: the read begins at once
    /// whatever the cooperative pool is doing, and it needs no pool reader — the 1037 and 1039
    /// launches' seed read 0 ms of SQL and still started 17.4 s late, behind the pool's readers.
    /// `deliver` runs once, from the reader's own queue and (on the dedicated connection) after
    /// the read transaction ended, with the read's stamps: `enteredAt` is taken the moment the
    /// body starts, `readMilliseconds` covers the SQL and decode only, `deliveredAt` is taken
    /// right before `deliver`.
    public func castStateSnapshotOnReaderQueue(
        channel: String,
        deliver: @escaping @Sendable (Result<CastStateSnapshotRead, Error>) -> Void
    ) {
        let monitor = readMonitor
        let ticket = monitor.begin(label: "castStateSnapshotOnReaderQueue:\(channel)")
        let base = writer.base
        @Sendable func deliverRead(_ read: TimedChannelRead) {
            deliver(.success(CastStateSnapshotRead(
                casts: read.casts, readMilliseconds: read.readMilliseconds,
                enteredAt: read.enteredAt, deliveredAt: ContinuousClock.now)))
        }
        launchReader.read({ db in
            try Self.timedChannelRead(
                db, channel: channel, monitor: monitor, ticket: ticket, holdsPoolReader: false)
        }, completion: { result in
            switch result {
            case let .success(read):
                deliverRead(read)
            case let .failure(error) where error is LaunchReader.Unavailable:
                base.asyncRead { dbResult in
                    switch dbResult {
                    case let .failure(error):
                        monitor.abandoned(ticket)
                        deliver(.failure(error))
                    case let .success(db):
                        do {
                            deliverRead(try Self.timedChannelRead(
                                db, channel: channel, monitor: monitor, ticket: ticket))
                        } catch {
                            deliver(.failure(error))
                        }
                    }
                }
            case let .failure(error):
                monitor.abandoned(ticket)
                deliver(.failure(error))
            }
        })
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
