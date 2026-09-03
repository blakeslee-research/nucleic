import Foundation
import HydrangeaCore

/// Launch-local retention facts. Stage 1 uses project rows only to schedule the reachability
/// planner; lifecycle is carried now so the later capability-gated full mode has a fail-closed,
/// complete batch and never needs to infer archived state from capturable (live-only) sessions.
public struct HydrangeaRetentionProjectInventory: Sendable, Equatable {
    public enum Lifecycle: String, Sendable, Equatable {
        case active
        case archived
        case unknown
    }

    public struct Session: Sendable, Equatable {
        public var sessionID: String
        public var lifecycle: Lifecycle

        public init(sessionID: String, lifecycle: Lifecycle) {
            self.sessionID = sessionID
            self.lifecycle = lifecycle
        }
    }

    public var projectUUID: UUID
    public var lifecycle: Lifecycle
    public var sessions: [Session]

    public init(projectUUID: UUID, lifecycle: Lifecycle, sessions: [Session]) {
        self.projectUUID = projectUUID
        self.lifecycle = lifecycle
        self.sessions = sessions.sorted { $0.sessionID < $1.sessionID }
    }
}

/// Batch-shaped app/daemon boundary for node-owned durability capture. The node re-queries both
/// batches for every producer pass so no mutable app model or ambient closure crosses the facade.
public protocol HydrangeaDurabilityDataSource: Sendable {
    func capturableSessions() async -> [HydrangeaService.SessionInput]
    func projectInputs() async -> [HydrangeaService.ProjectInput]

    /// Complete storage-policy inventory. Nil or `isComplete == false` disables destructive
    /// eviction for the pass.
    func storageInventory() async -> HydrangeaStorageInventorySnapshot?

    /// Every persisted project/session lifecycle row, including archived sessions. Returning no
    /// rows is fail-safe: no project is scheduled for collection.
    func retentionInventory() async -> [HydrangeaRetentionProjectInventory]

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

public extension HydrangeaDurabilityDataSource {
    /// Older embedding adapters fail closed until they can supply a complete inventory.
    func storageInventory() async -> HydrangeaStorageInventorySnapshot? { nil }
}
