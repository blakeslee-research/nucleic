import Foundation

/// The explicit orphan-session inventory (`SessionOrphanInventory`). Nothing calls this on its
/// own: it is run on request, as a dry run unless `quarantine` is true, and it never deletes.
extension AppStore {
    struct SessionOrphanInventoryResult: Sendable {
        var report: SessionOrphanInventory.Report
        var moved: [SessionOrphanInventory.Manifest] = []
        var skipped: [(sessionID: String, reason: String)] = []
    }

    /// Capture who owns what. A failed DB query is recorded, not swallowed: it makes ownership
    /// unknown and so blocks every move.
    private func captureOrphanOwnership() async -> (ownership: SessionOrphanInventory.Ownership, roots: [URL]) {
        var ownership = SessionOrphanInventory.Ownership()
        ownership.writable = !dataRootVerdict.isReadOnly
        var roots = [storageLocations.sessions]
        do {
            let sessions = try await database.loadAllSessions()
            for session in sessions {
                ownership.rowIDs.insert(session.id.rawValue)
                for related in [session.parentSessionID, session.spawnedBySessionID, session.rootSpawnedBySessionID] {
                    if let related { ownership.lineageIDs.insert(related.rawValue) }
                }
                let dir = URL(fileURLWithPath: session.transcriptPath).deletingLastPathComponent()
                if dir.lastPathComponent == session.id.rawValue { roots.append(dir.deletingLastPathComponent()) }
            }
        } catch {
            ownership.queryFailures.append("session rows: \(error)")
        }
        do {
            ownership.transferringIDs = Set(try await database.allActiveTransfers().map(\.sessionID.rawValue))
        } catch {
            ownership.queryFailures.append("transfers: \(error)")
        }
        // Read after the awaits: the live set is main-actor state that can change across them.
        ownership.liveIDs = liveStorageSessionIDs
        if !integrityScanFinished { ownership.queryFailures.append("integrity scan not finished") }
        return (ownership, roots)
    }

    /// Inventory storage entries no session row owns. With `quarantine` true, proven-unowned
    /// entries are then revalidated against a fresh ownership snapshot and moved (atomic rename
    /// plus a durable manifest) into `sessions/.orphans/`.
    func inventorySessionOrphans(quarantine: Bool = false) async -> SessionOrphanInventoryResult {
        let (ownership, roots) = await captureOrphanOwnership()
        let report = await Task.detached(priority: .utility) {
            SessionOrphanInventory.scan(roots: roots, ownership: ownership)
        }.value
        var result = SessionOrphanInventoryResult(report: report)
        Self.noteSessionStorageIntegrity(
            "Session orphan inventory: \(report.entries.count) entries without a row — "
                + "\(report.provenUnowned.count) proven unowned, \(report.ambiguous.count) ambiguous"
                + (report.ownershipUnknown ? " (ownership unknown: " + ownership.queryFailures.joined(separator: "; ") + ")" : ""))
        guard quarantine, !report.provenUnowned.isEmpty else { return result }

        // Revalidate with a snapshot taken now, then move; the move re-checks each entry again
        // under its storage lock and requires its on-disk fingerprint to be unchanged.
        let (fresh, freshRoots) = await captureOrphanOwnership()
        let moveTime = now()
        let outcome = await Task.detached(priority: .utility) {
            SessionOrphanInventory.quarantine(report: report, roots: freshRoots, fresh: fresh, now: moveTime)
        }.value
        result.moved = outcome.moved
        result.skipped = outcome.skipped
        for manifest in outcome.moved {
            Self.noteSessionStorageIntegrity(
                "Session orphan inventory: quarantined \(manifest.sessionID) to \(manifest.quarantinePath)")
        }
        return result
    }
}
