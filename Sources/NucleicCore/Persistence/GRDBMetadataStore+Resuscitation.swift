import Foundation
import GRDB
import HydrangeaNode
import HydrangeaTransfer

/// A claim `activateResuscitation` refuses to evaluate, as opposed to one that merely loses.
public enum ResuscitationActivationError: Error, Equatable {
    /// The claim is not exactly `expectedOwner.generation + 1` (which also rejects overflow), or
    /// names no destination. The node never builds one; this is a caller bug, so it throws
    /// rather than reporting a lost race.
    case invalidClaim
}

/// The automatic failover commit boundary on the session table (AGENT_RESUSCITATION §4.3, §6).
///
/// The destination is whoever the claim names: the node builds it with
/// `SessionOwnership.claim(by: localDeviceID, over: candidate.ownership)`, so the claim's owner is
/// the device ID that resolves this Mac's NULL "this host" owner column.
extension GRDBMetadataStore: HydrangeaResuscitationActivationPersistence {
    /// One writer transaction: read the row's resolved `(owner, generation)`, compare it with
    /// `expectedOwner`, and only on equality install the arrival row, `owner_device_id` and
    /// `owner_generation = claimingOwner.generation` together.
    ///
    /// - A stored owner other than `expectedOwner` loses, even one `claimingOwner` would outrank:
    ///   a stale election must not leapfrog a previous rescue.
    /// - A replay finds the stored stamp already at `claimingOwner`, so it also loses, untouched.
    /// - With no local row (a mirror-only rescue) the arrival row is created at `claimingOwner`;
    ///   the stamped candidate is the baseline, and the writer's serialization plus the unique
    ///   session key arbitrate two insertions.
    /// - A row that is a "Moved to" tombstone, or was superseded by another device's fence claim,
    ///   is replaced by the arrival and its moved columns cleared in the same write, so a crash
    ///   cannot relaunch a superseded row.
    public func activateResuscitation(
        _ activation: TransferDestinationActivation,
        expectedOwner: SessionOwnership, claimingOwner: SessionOwnership
    ) async throws -> Bool {
        guard expectedOwner.generation < UInt64.max,
              claimingOwner.generation == expectedOwner.generation + 1,
              !claimingOwner.ownerDeviceID.isEmpty,
              claimingOwner.generation <= UInt64(Int64.max)
        else { throw ResuscitationActivationError.invalidClaim }
        let localDeviceID = claimingOwner.ownerDeviceID
        let sessionID = activation.manifest.record.sessionID
        let session = Self.session(from: activation)
        return try await writer.write { db in
            if let stored = try Self.storedOwnership(id: sessionID, localDeviceID: localDeviceID, in: db) {
                guard stored == expectedOwner else { return false }
                // `writeArrivedSession` replaces only a "Moved to" tombstone; a row another
                // device's fence claim superseded is replaced the same way once it reads as one.
                try db.execute(
                    sql: """
                        UPDATE session SET moved_to_device_id = ?
                        WHERE id = ? AND moved_to_device_id IS NULL
                        """,
                    arguments: [stored.ownerDeviceID, sessionID.rawValue])
            }
            try Self.writeArrivedSession(session, in: db)
            try db.execute(
                sql: "UPDATE session SET owner_device_id = NULL, owner_generation = ? WHERE id = ?",
                arguments: [Int64(claimingOwner.generation), sessionID.rawValue])
            try db.execute(
                sql: "UPDATE session_transfer SET state = ?, updated_at = ? WHERE transfer_id = ?",
                arguments: [
                    SessionTransferState.activated.rawValue,
                    activation.activatedAt,
                    activation.manifest.transferID,
                ])
            return true
        }
    }
}
