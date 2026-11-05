import Foundation

/// Frequently reclaims generated build/dependency output from linked worktrees whose sessions
/// are not doing work. The loop is intentionally independent of auto-archive policy: one build can
/// add gigabytes during a single turn, so waiting hours or days to reclaim the checkout is too late.
public actor InactiveWorktreeArtifactSweeper {
    public static let defaultInterval: Duration = .seconds(60)

    private let database: any SessionMetadataStore
    private let worktrees: any WorktreeManaging
    private let interval: Duration
    /// B9 W3: the session whose lane the Hydrangea node keeps at a path (a staged standby's tree,
    /// or a session mirror's, which can sit at a tombstone's `<base>/<slug>`), or nil. Such a path
    /// is the node's, and never cleaned here. Nil: no node is asked.
    private let laneTreeOwner: (@Sendable (String) async -> SessionID?)?

    /// Last session mutation observed after a successful clean. The minute loop still notices an
    /// active→inactive transition promptly, but does not walk a large, unchanged checkout again on
    /// every pass. A later turn advances `updatedAt`, making it eligible again when that turn ends.
    private var cleanupWatermarks: [SessionID: Date] = [:]

    public init(
        database: any SessionMetadataStore, worktrees: any WorktreeManaging,
        interval: Duration = InactiveWorktreeArtifactSweeper.defaultInterval,
        laneTreeOwner: (@Sendable (String) async -> SessionID?)? = nil
    ) {
        self.database = database
        self.worktrees = worktrees
        self.interval = interval
        self.laneTreeOwner = laneTreeOwner
    }

    /// Start the process-lifetime sweep loop. The unstructured task retains this actor until the
    /// process exits, so callers do not need to add maintenance-only state to their app model.
    public nonisolated func start() {
        Task { await self.run() }
    }

    private func run() async {
        while !Task.isCancelled {
            await sweep()
            try? await Task.sleep(for: interval)
        }
    }

    /// Run one pass. Internal so the real-git tests can drive the lifecycle deterministically.
    ///
    /// A session remains protected while a turn is running, provisioning, blocked on approval, or
    /// while a background monitor is armed. Archived sessions use the same in-flight guard because
    /// the UI permits archiving a turn before it stops. Worktree-less/Nvrsion sessions are skipped:
    /// their checkout is the shared project trunk, where another session may build concurrently.
    func sweep() async {
        let transferring = Set((try? await database.allActiveTransfers())?.map(\.sessionID) ?? [])
        let sessions = (try? await database.loadAllSessions()) ?? []
        let knownIDs = Set(sessions.map(\.id))
        cleanupWatermarks = cleanupWatermarks.filter { knownIDs.contains($0.key) }

        for session in sessions {
            let inactive = !session.status.hasTurnInFlight
                && session.lastTurnDisposition != .waitingBackground
                && session.queuedMessages.isEmpty
            guard inactive,
                  !transferring.contains(session.id),
                  let path = session.worktreePath,
                  let branch = session.branch,
                  let baseSHA = session.baseSHA,
                  FileManager.default.fileExists(atPath: path),
                  cleanupWatermarks[session.id].map({ $0 < session.updatedAt }) ?? true
            else { continue }
            // The node's tree, not this row's: skipped until the row changes again.
            if let laneTreeOwner, await laneTreeOwner(path) != nil {
                cleanupWatermarks[session.id] = session.updatedAt
                continue
            }

            let worktree = Worktree(
                sessionID: session.id, path: path, branch: branch, baseSHA: baseSHA,
                createdAt: session.createdAt)
            do {
                try await worktrees.cleanBuildArtifacts(in: worktree)
                cleanupWatermarks[session.id] = session.updatedAt
            } catch {
                // Best-effort: leave the watermark unchanged so the next minute pass retries.
            }
        }
    }
}
