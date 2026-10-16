import Foundation
import GRDB
import HydrangeaNode

/// Frozen: Hydrashell Viewer persistence keeps the pre-rename `nash_event` table name from v35.
/// Writes are one transaction per batch — insert then evict — so the table is never observably over budget,
/// and a torn flush can't leave rows the retention pass skipped.
extension GRDBMetadataStore: HydrashellEventPersisting {
    public func saveHydrashellEvents(_ records: [HydrashellEventRecord], retention: HydrashellRetention) async throws {
        guard !records.isEmpty else { return }
        let rows = records.compactMap(HydrashellEventRow.init(record:))
        guard !rows.isEmpty else { return }
        let sessions = Set(rows.map(\.session_id))
        try await writer.write { db in
            for row in rows { try row.insert(db) }
            for session in sessions {
                try Self.trimHydrashellSession(db, sessionID: session, rows: retention.rowsPerSession)
            }
            if let budget = retention.previewByteBudget {
                try Self.sweepHydrashellPreviewBudget(db, budget: budget)
            }
        }
    }

    public func loadHydrashellEvents(
        sessionID: SessionID, excludingLaunch: String, limit: Int
    ) async throws -> [HydrashellEventRecord] {
        guard limit > 0 else { return [] }
        let id = sessionID.rawValue
        let rows = try await writer.read { db in
            // Newest `limit` — the tail is what a viewer wants when history exceeds the ring.
            try HydrashellEventRow.fetchAll(db, sql: """
                SELECT * FROM nash_event
                WHERE session_id = ? AND launch_id <> ?
                ORDER BY id DESC LIMIT ?
                """, arguments: [id, excludingLaunch, limit])
        }
        // Back to oldest-first: the ring, and the panel's reading order, are chronological.
        return rows.reversed().compactMap { $0.toRecord() }
    }

    public func hydrashellEventTotals(
        sessionID: SessionID, excludingLaunch: String
    ) async throws -> [HydrashellEvent.Kind: Int] {
        let id = sessionID.rawValue
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT kind, COUNT(*) AS n FROM nash_event
                WHERE session_id = ? AND launch_id <> ?
                GROUP BY kind
                """, arguments: [id, excludingLaunch])
                .reduce(into: [HydrashellEvent.Kind: Int]()) { acc, row in
                    guard let kind = HydrashellEvent.Kind(rawValue: row["kind"]) else { return }
                    acc[kind] = row["n"]
                }
        }
    }

    public func deleteHydrashellEvents(sessionID: SessionID) async throws {
        let id = sessionID.rawValue
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM nash_event WHERE session_id = ?", arguments: [id])
        }
    }

    // MARK: - Retention (docs/HYDRASHELL.md §9.4)

    /// Row cap for one session: keep the newest `rows`, drop the rest.
    private static func trimHydrashellSession(_ db: Database, sessionID: String, rows: Int) throws {
        try db.execute(sql: """
            DELETE FROM nash_event
            WHERE session_id = :session AND id NOT IN (
              SELECT id FROM nash_event WHERE session_id = :session ORDER BY id DESC LIMIT :keep
            )
            """, arguments: ["session": sessionID, "keep": rows])
    }

    /// Global payload budget: walk the table newest-first, accumulating preview sizes, and drop
    /// everything past the point the running total crosses `budget`. Rows without a preview cost
    /// nothing here — they are bounded by the per-session row cap instead, so a session of bare
    /// `cd` lines is never evicted to make room for one noisy pipe.
    private static func sweepHydrashellPreviewBudget(_ db: Database, budget: Int) throws {
        try db.execute(sql: """
            DELETE FROM nash_event WHERE id IN (
              SELECT id FROM (
                SELECT id, SUM(LENGTH(COALESCE(preview, ''))) OVER (
                  ORDER BY id DESC ROWS UNBOUNDED PRECEDING
                ) AS running
                FROM nash_event
              ) WHERE running > ?
            )
            """, arguments: [budget])
    }
}

// MARK: - Legacy trace import (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.8)

/// A watermarked, read-only view of `nash_event` for the Hydrangea node's trace import: raw frozen
/// columns, ascending by row id, app-scoped origins (`buildrun:*`, `env_kind = 'app'`) excluded —
/// they have no session trace and stay in this table. Copy, never move: nothing here deletes.
extension GRDBMetadataStore {
    /// The database this table lives in, so an import is never continued against another one.
    public func hydrashellLegacyFingerprint() -> String {
        "nash_event.v35@" + writer.path
    }

    /// The highest row id, or 0 for an empty table.
    public func hydrashellLegacyMaxRowID() async throws -> Int64 {
        try await writer.read { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM nash_event") ?? 0
        }
    }

    /// Every session id with rows, ascending.
    public func hydrashellLegacySessionIDs() async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT session_id FROM nash_event
                WHERE env_kind <> 'app' AND session_id NOT LIKE 'buildrun:%'
                ORDER BY session_id
                """)
        }
    }

    /// Up to `limit` of the session's rows with `id > afterRowID`, ascending, as the frozen columns.
    public func hydrashellLegacyRows(
        sessionID: String, afterRowID: Int64, limit: Int
    ) async throws -> [HydrangeaTraceLegacyRow] {
        guard limit > 0 else { return [] }
        let rows = try await writer.read { db in
            try HydrashellEventRow.fetchAll(db, sql: """
                SELECT * FROM nash_event
                WHERE session_id = ? AND id > ? AND env_kind <> 'app'
                ORDER BY id ASC LIMIT ?
                """, arguments: [sessionID, afterRowID, limit])
        }
        return rows.compactMap { row in
            guard let id = row.id else { return nil }
            return HydrangeaTraceLegacyRow(
                id: id, sessionID: row.session_id, launchID: row.launch_id,
                atMs: UInt64(max(0, (row.at.timeIntervalSince1970 * 1_000).rounded(.down))),
                envKind: row.env_kind, envID: row.env_id, envLabel: row.env_label,
                shellID: row.shell_id, kind: row.kind, summary: row.summary, detail: row.detail,
                details: row.details, preview: row.preview, bytes: row.bytes,
                truncated: row.truncated, hash: row.hash)
        }
    }
}

/// The database row. `details` holds ``HydrashellEvent/Details`` as JSON — the viewer draws a
/// genuinely different layout per kind and cannot do it from the flat `summary` alone, and the
/// shape is too kind-dependent to spread across columns.
private struct HydrashellEventRow: Codable, FetchableRecord, PersistableRecord {
    // Frozen: existing databases use this pre-rename table name.
    static let databaseTableName = "nash_event"
    /// Assigned by SQLite on insert; nil on the way in.
    var id: Int64?
    var session_id: String
    var launch_id: String
    var at: Date
    var env_kind: String
    var env_id: String
    var env_label: String
    var shell_id: String
    var kind: String
    var summary: String
    var detail: String?
    var details: String
    var preview: String?
    var bytes: Int?
    var truncated: Bool
    var hash: String?

    /// nil when the details won't encode — a row whose structure can't be stored is not worth
    /// storing half of, and dropping it costs one line of history rather than the whole flush.
    init?(record: HydrashellEventRecord) {
        guard let json = try? JSONEncoder().encode(record.details),
            let details = String(data: json, encoding: .utf8)
        else { return nil }
        id = nil
        session_id = record.sessionID.rawValue
        launch_id = record.launchID
        at = record.at
        env_kind = record.environment.kind.rawValue
        env_id = record.environment.id
        env_label = record.environment.label
        shell_id = record.shellID
        kind = record.kind.rawValue
        summary = record.summary
        detail = record.detail
        self.details = details
        preview = record.preview
        bytes = record.bytes
        truncated = record.truncated
        hash = record.hash
    }

    /// nil for a row this build can't read — a kind or a `details` shape written by a newer
    /// version. Skipping it loses one row of history; failing the load would lose all of it.
    func toRecord() -> HydrashellEventRecord? {
        guard let kind = HydrashellEvent.Kind(rawValue: kind),
            let environment = HydrashellEnvironment.fromWire(kind: env_kind, id: env_id, label: env_label),
            let details = try? JSONDecoder().decode(
                HydrashellEvent.Details.self, from: Data(details.utf8))
        else { return nil }
        return HydrashellEventRecord(
            sessionID: SessionID(rawValue: session_id), launchID: launch_id, at: at,
            environment: environment, shellID: shell_id, kind: kind, summary: summary,
            detail: detail, details: details, preview: preview, bytes: bytes,
            truncated: truncated, hash: hash)
    }
}
