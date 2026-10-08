import Foundation
import HydrangeaProtocol

/// Where the session fence's stamps persist (docs/AGENT_RESUSCITATION.md §4.3). The node defines
/// it and the host implements it beside its session rows, the same split as
/// `HydrangeaTransferPersistence`, so a demotion can share a transaction with the transfer
/// tombstone it reuses.
public protocol HydrangeaSessionOwnershipPersistence: Sendable {
    /// The stored stamp, or `nil` when this host has no row for the session.
    func sessionOwnership(id: SessionID) async throws -> SessionOwnership?

    /// Atomic compare-and-set: stores `claim` only if it outranks the stored stamp
    /// (`SessionOwnership.outranks`). Returns the stamp stored afterwards, so a claimant that lost
    /// learns the winner from the same call. `nil` when this host has no row for the session.
    ///
    /// A claim that takes the session away from this host must, in the same transaction, mark it
    /// moved to the claim's owner at `at` (the transfer tombstone). A crash after the claim then
    /// cannot leave a session this host no longer owns looking runnable on relaunch.
    func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership?
}
