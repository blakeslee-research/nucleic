import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace

/// Copies the host's legacy shell-event rows into each session's trace chain
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.8). Copy, never move: the host keeps dual-writing
/// `nash_event` through the rollback window, so a downgraded build still finds its viewer history.
///
/// - **Marker.** Its own file (``HydrangeaTraceImportMarkerStore``), never a row of the eight-source
///   `settings/import-markers.json`.
/// - **Watermark.** The first run records `importedThroughRowID = maxRowID()` and the current launch.
///   Rows at or below it are the backlog. A row above it from a launch in `traceLaunchIDs` is a
///   dual-write of an event ingested live, and is skipped; one from any other launch was written by
///   a downgraded build, and is imported on the next start. Upgrade → downgrade → upgrade loses
///   nothing.
/// - **Idempotent.** Each session is scanned in ascending row id. Before sealing, the chain is read
///   back once and every row at or below the newest legacy row it already holds is skipped, so a run
///   interrupted between a seal and its marker write never imports a row twice.
/// - **Verified.** A session is marked complete only when its chain's legacy event count equals the
///   rows imported; a mismatch leaves it incomplete, and the host keeps reading `nash_event` for it.
/// - **Fingerprint.** A marker written against a different table is never continued.
struct HydrangeaTraceLegacyImport: Sendable {
    struct Outcome: Sendable, Equatable {
        var imported = 0
        var skipped = 0
        var dualWrites = 0
        var completedSessions: [String] = []
        /// Sessions the node could not open (not owned here, or no key yet): retried next run.
        var pendingSessions: [String] = []
        /// Sessions whose chain count did not match: completion refused.
        var mismatchedSessions: [String] = []
        var fingerprintMismatch = false
    }

    /// What the import needs from the node: open a session's producer, seal a page, read back.
    struct Sink: Sendable {
        /// Opens the session for sealing; false when this host cannot produce for it.
        var prepare: @Sendable (SessionID) async -> Bool
        var seal: @Sendable ([HydrangeaTraceEvent], SessionID) async throws -> Void
        /// The legacy (`source: legacy`) events the session's chain holds.
        var legacyEvents: @Sendable (SessionID) async throws -> [HydrangeaTraceEvent]
    }

    let source: any HydrangeaTraceLegacyShellSource
    let markers: HydrangeaTraceImportMarkerStore
    let host: String
    var pageSize = 1_000
    var now: @Sendable () -> Date = Date.init

    func run(_ sink: Sink) async throws -> Outcome {
        var outcome = Outcome()
        let fingerprint = try await source.fingerprint()
        let launch = source.launchID
        var marker: HydrangeaTraceImportMarker
        if let existing = try await markers.read() {
            guard existing.fingerprint == fingerprint else {
                outcome.fingerprintMismatch = true
                return outcome
            }
            marker = existing
            if !marker.traceLaunchIDs.contains(launch) {
                marker.traceLaunchIDs.append(launch)
                marker.completedAt = now()
                try await markers.write(marker)
            }
        } else {
            marker = HydrangeaTraceImportMarker(
                fingerprint: fingerprint, importedThroughRowID: try await source.maxRowID(),
                traceLaunchIDs: [launch], completedAt: now())
            try await markers.write(marker)
        }
        let watermark = marker.importedThroughRowID
        let traceLaunches = Set(marker.traceLaunchIDs)

        for session in try await source.sessions().sorted() {
            let sessionID = SessionID(rawValue: session)
            var progress = marker.sessions[session] ?? .init()
            var chainChecked = false
            var changed = false
            var prepared: Bool?

            while true {
                let rows = try await source.rows(
                    session: session, afterRowID: progress.scannedThroughRowID, limit: pageSize)
                guard let last = rows.last else { break }
                var importable: [HydrangeaTraceLegacyRow] = []
                for row in rows {
                    if row.id > watermark, traceLaunches.contains(row.launchID) {
                        progress.dualWrites += 1
                        outcome.dualWrites += 1
                    } else {
                        importable.append(row)
                    }
                }
                if !importable.isEmpty {
                    if prepared == nil { prepared = await sink.prepare(sessionID) }
                    guard prepared == true else { break }
                    if !chainChecked {
                        // What a previous, interrupted run already sealed.
                        let held = try await sink.legacyEvents(sessionID)
                        let heldThrough = held.map(\.seq).max() ?? 0
                        progress.imported = held.count
                        importable.removeAll { UInt64(max($0.id, 0)) <= heldThrough }
                        chainChecked = true
                    }
                    let converted = HydrangeaTraceLegacyConverter.convert(importable, host: host)
                    if !converted.events.isEmpty {
                        try await sink.seal(converted.events, sessionID)
                    }
                    progress.imported += converted.events.count
                    progress.skipped += converted.skipped
                    outcome.imported += converted.events.count
                    outcome.skipped += converted.skipped
                    marker.recordCount += converted.events.count
                    changed = true
                }
                progress.scannedThroughRowID = last.id
                marker.sessions[session] = progress
                marker.completedAt = now()
                try await markers.write(marker)
                if rows.count < pageSize { break }
            }
            if prepared == false {
                outcome.pendingSessions.append(session)
                continue
            }
            guard changed || !progress.complete else { continue }

            // Verify against the chain before marking the session complete. A session that never
            // had a row to import (every row a dual-write) has nothing to verify.
            let held: Int
            if !changed, chainChecked || progress.imported == 0 {
                held = progress.imported
            } else {
                if prepared == nil { prepared = await sink.prepare(sessionID) }
                guard prepared == true else {
                    outcome.pendingSessions.append(session)
                    continue
                }
                held = try await sink.legacyEvents(sessionID).count
            }
            if held == progress.imported {
                progress.complete = true
                outcome.completedSessions.append(session)
            } else {
                progress.complete = false
                outcome.mismatchedSessions.append(session)
            }
            marker.sessions[session] = progress
            marker.completedAt = now()
            try await markers.write(marker)
        }
        return outcome
    }
}
