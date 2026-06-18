import Foundation

// Value types for the sidebar "Control" panel — the cross-session view of the whole Nucleic
// Control subsystem (the shared sandbox container, autoship/merge-queue, file locks, and the
// git-interceptor activity feed). All four are Control-only by design, so the panel is the one
// place that gathers them. `AppStore.controlSnapshot()` builds a `ControlSnapshot`; the view
// polls it.

/// One git operation the in-container interceptor shim observed for a Nucleic Control session,
/// recorded for the Control panel's activity feed. Every mutating op the shim reports (POST
/// `/git-event`) becomes one of these, newest-first and capped — so the feed shows what the
/// agents' own git did (the merges/commits/rebases Nucleic detects with certainty), not a guess.
public struct GitInterceptorEvent: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sessionID: SessionID
    public let sessionTitle: String
    /// Normalized subcommand from `GitCommandSummary.classify` (`merge`, `commit`, `rebase`, …).
    public let kind: String
    /// Human one-liner (e.g. "Merge feature/x", "Commit: Fix the bug").
    public let label: String
    /// SF Symbol for the op's glyph (shared with the step-list rendering).
    public let symbol: String
    /// `git merge` specifically — the op autoship + lock-release care about most.
    public let isMerge: Bool
    /// The real git's exit code (0 = succeeded). A non-zero op is shown as failed.
    public let exitCode: Int
    public let at: Date

    public var succeeded: Bool { exitCode == 0 }

    public init(
        id: UUID = UUID(), sessionID: SessionID, sessionTitle: String, kind: String,
        label: String, symbol: String, isMerge: Bool, exitCode: Int, at: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.kind = kind
        self.label = label
        self.symbol = symbol
        self.isMerge = isMerge
        self.exitCode = exitCode
        self.at = at
    }
}

/// The autoship state of one Nucleic Control session, for the Control panel. A session appears
/// when it has autoship armed (`Session.autoShip`) or the merge queue has acted on it (a non-nil
/// `status`), so the section reads as "armed → in-flight → landed/failed".
public struct AutoshipEntry: Identifiable, Sendable, Equatable {
    public let id: SessionID
    public let title: String
    /// The branch this session ships into (e.g. `dev`).
    public let target: String
    /// Latest merge-queue status, or nil for "armed, nothing in flight yet".
    public let status: ShipStatus?

    public init(id: SessionID, title: String, target: String, status: ShipStatus?) {
        self.id = id
        self.title = title
        self.target = target
        self.status = status
    }
}

/// Health of the shared Nucleic Control container, for the Control panel's container section and
/// the header rollup. Resources come from settings; `running`/`exists` are a best-effort probe of
/// the `container` runtime; the session/project counts come from `AppStore`'s own state.
public struct ControlContainerInfo: Sendable, Equatable {
    /// The app-wide container-service master switch. When off, Control features are inert.
    public let serviceEnabled: Bool
    /// A shared control container exists (running or stopped).
    public let exists: Bool
    /// It is currently running.
    public let running: Bool
    public let name: String
    public let cpus: Int
    public let memoryGiB: Int
    /// Live (non-archived) sessions across Nucleic Control projects.
    public let activeSessions: Int
    /// Number of Nucleic Control projects.
    public let controlProjects: Int

    public init(
        serviceEnabled: Bool, exists: Bool, running: Bool, name: String, cpus: Int,
        memoryGiB: Int, activeSessions: Int, controlProjects: Int
    ) {
        self.serviceEnabled = serviceEnabled
        self.exists = exists
        self.running = running
        self.name = name
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.activeSessions = activeSessions
        self.controlProjects = controlProjects
    }
}

/// Everything the Control sidebar panel renders, gathered in one call so the view polls a single
/// `@MainActor` entry point (`AppStore.controlSnapshot()`).
public struct ControlSnapshot: Sendable, Equatable {
    public let container: ControlContainerInfo
    public let autoship: [AutoshipEntry]
    public let locks: LockQueueSnapshot
    public let activity: [GitInterceptorEvent]

    public init(
        container: ControlContainerInfo, autoship: [AutoshipEntry],
        locks: LockQueueSnapshot, activity: [GitInterceptorEvent]
    ) {
        self.container = container
        self.autoship = autoship
        self.locks = locks
        self.activity = activity
    }
}
