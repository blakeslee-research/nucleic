import Foundation

/// What one manual "Clean Up" pass found and freed, per subsystem.
///
/// Nucleic's automatic maintenance is deliberately timid: every sweep is capped per pass (a couple
/// of compressions a minute), the shard collector visits **one project an hour**, and several
/// reclaimers only ever ran at launch. That is the right shape for a background loop on a Mac
/// someone is working on — and the wrong shape for an install that accumulated a backlog *before*
/// those sweeps existed. Each fix shipped forward-looking; none of them went back and drained what
/// was already on disk. This report is the accounting for the pass that does.
///
/// Byte figures are measured, not estimated: each subsystem's storage root is walked for its
/// allocated size immediately before and after its stage, so the numbers reflect what the volume
/// actually got back (including the sparse-file and clone savings a logical-size sum would
/// overstate). A stage that couldn't run — no container engine, Hydrangea store absent — reports
/// zero rather than being omitted, so a total is always the sum of the parts.
public struct StorageReclamationReport: Sendable, Equatable {
    /// Shard-store project directories that belonged to no project this Mac still knows about —
    /// deleted projects whose Hydrangea history was never evicted (nothing in the app called
    /// `HydrangeaShardStore.evict(project:)`, so these leaked permanently).
    public var orphanedProjectStoresEvicted = 0
    /// Projects the shard collector ran over in this pass. The hourly producer does one; this
    /// does all of them.
    public var shardProjectsCollected = 0
    /// Session history chains re-cut as one thin pack ahead of the collector, whose superseded
    /// packs the collector then frees.
    public var sessionHistoriesCompacted = 0
    /// Chats deleted before deletion removed their Hydrangea data, whose streams this pass
    /// retired so the collector could free them.
    public var deletedSessionHistoriesRemoved = 0
    /// Chats archived longer than the archived-chat history retention setting allows, whose
    /// Hydrangea history this pass retired (the chats themselves stay).
    public var archivedSessionHistoriesRemoved = 0
    /// Blobs (manifests + shards + quarantine) the collector actually removed.
    public var shardFilesRemoved = 0
    /// Sessions whose `sessions/<id>/` directory was packed into `sessions/<id>.tar.gz`.
    public var sessionsCompressed = 0
    /// Sessions whose historic agent-runtime residue was pruned in place.
    public var sessionsRuntimePruned = 0
    /// Ephemeral scratch directories with no live owner that were removed.
    public var orphanedScratchDirsRemoved = 0

    public var hydrangeaBytesReclaimed: Int64 = 0
    public var containerBytesReclaimed: Int64 = 0
    public var virtualMachineBytesReclaimed: Int64 = 0
    public var sessionBytesReclaimed: Int64 = 0

    /// True while the pass is still running (the UI shows a progress row rather than a result).
    public var inProgress = false
    /// What the pass is doing right now, for the UI's status line. Empty when idle.
    public var stage: String = ""
    public var finishedAt: Date?

    public init() {}

    public var totalBytesReclaimed: Int64 {
        max(0, hydrangeaBytesReclaimed) + max(0, containerBytesReclaimed)
            + max(0, virtualMachineBytesReclaimed) + max(0, sessionBytesReclaimed)
    }

    /// Whether the pass found anything at all, so the UI can say "Nothing to clean up" instead of
    /// "Reclaimed 0 bytes" — the two read very differently after a five-minute wait.
    public var foundNothing: Bool {
        totalBytesReclaimed == 0 && orphanedProjectStoresEvicted == 0 && shardFilesRemoved == 0
            && sessionHistoriesCompacted == 0 && deletedSessionHistoriesRemoved == 0
            && archivedSessionHistoriesRemoved == 0
            && sessionsCompressed == 0 && sessionsRuntimePruned == 0
            && orphanedScratchDirsRemoved == 0
    }
}
