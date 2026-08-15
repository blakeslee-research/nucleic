import Foundation
import HydrangeaCore

/// Batch-shaped app/daemon boundary for node-owned durability capture. The node re-queries both
/// batches for every producer pass so no mutable app model or ambient closure crosses the facade.
public protocol HydrangeaDurabilityDataSource: Sendable {
    func capturableSessions() async -> [HydrangeaService.SessionInput]
    func projectInputs() async -> [HydrangeaService.ProjectInput]

    /// Every lock-relevant project and session this host knows, re-read per pass like the two
    /// batches above — the node caches none of it, because a stale context is a lock granted on
    /// facts that no longer hold.
    ///
    /// REQUIRED, deliberately not defaulted: a conformer that silently returned `[]` would report
    /// every session as non-local, and the §17.5 anti-laundering refusal keys on exactly that
    /// absence — so the default would turn a missing implementation into an authorization bypass
    /// rather than a compile error.
    func lockContexts() async -> [HydrangeaLockContext]

    /// Perform update-on-grant for a batch of about-to-be-granted locks (LOCKING §4.5) and report
    /// one outcome per item. Called before the grant is observable; a conflicted or failed item
    /// keeps only its own grant from proceeding.
    ///
    /// REQUIRED for the same reason: a defaulted no-op would read as `.clean` everywhere and grant
    /// locks over worktrees that were never re-grounded.
    func prepareWorktreesForLockGrant(_ batch: HydrangeaLockPreparationBatch) async
        -> HydrangeaLockPreparationBatchResult
}
