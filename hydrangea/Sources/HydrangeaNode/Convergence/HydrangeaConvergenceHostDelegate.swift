import Foundation
import HydrangeaProtocol

/// A project checkout this host holds, as live convergence follows it
/// (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §2.2).
public struct HydrangeaConvergenceProject: Sendable, Equatable {
    /// The host's own identifier for the project: the key convergence remembers applied pins
    /// under, and what its log lines name.
    public var projectID: String
    public var name: String
    /// The project's own namespace, and the fence the follower takes its writer lease on.
    public var projectUUID: UUID
    public var rootPath: String
    /// The origin namespaces this copy is bound to, beyond its own (a materialized copy).
    public var sourceNamespaces: [UUID]
    /// The one writer whose uncommitted root state this checkout follows (phase 1's
    /// `rootSource`): the device a materialized copy came from. Nil for an origin, which follows
    /// refs only.
    public var rootSourceDeviceID: String?

    public init(
        projectID: String, name: String, projectUUID: UUID, rootPath: String,
        sourceNamespaces: [UUID] = [], rootSourceDeviceID: String? = nil
    ) {
        self.projectID = projectID
        self.name = name
        self.projectUUID = projectUUID
        self.rootPath = rootPath
        self.sourceNamespaces = sourceNamespaces
        self.rootSourceDeviceID = rootSourceDeviceID
    }

    /// Every namespace convergence reads for this checkout: its own first, then each bound
    /// source once.
    public var namespaces: [UUID] {
        var result = [projectUUID]
        for namespace in sourceNamespaces where !result.contains(namespace) {
            result.append(namespace)
        }
        return result
    }
}

/// A peer session this host could rebuild, as the host's resuscitation ledger sees it now
/// (B5 §5.1). `complete` is the host's own eligibility check: the transcript mirror reaches the
/// owner's last stamped seq at a matching revert epoch, the project is here, and it is not opted
/// out.
public struct HydrangeaStandbyCandidate: Sendable, Equatable {
    public var sessionID: SessionID
    public var ownerDeviceID: String
    public var ownerGeneration: UInt64
    public var complete: Bool
    /// The session's project, whose key its lane is sealed under. Nil: the host cannot name it,
    /// and the standby follows no lane for the session (its coverage is the mirror only).
    public var projectUUID: UUID?

    public init(
        sessionID: SessionID, ownerDeviceID: String, ownerGeneration: UInt64, complete: Bool,
        projectUUID: UUID? = nil
    ) {
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
        self.complete = complete
        self.projectUUID = projectUUID
    }
}

/// The live worktree of a session this host owns, as its lane server streams it (B5 §2.2, §4.1).
public struct HydrangeaSessionWorktree: Sendable, Equatable {
    public var sessionID: SessionID
    public var path: String
    public var branch: String?
    public var projectUUID: UUID
    /// The session's owner generation here; a follower expecting another is ended `ownerChanged`.
    public var ownerGeneration: UInt64?
    /// The owner's own statement of its standby (`SessionSummary.standbyDeviceID`). Nil falls back
    /// to this host's "Standby Mac" setting.
    public var standbyDeviceID: String?

    public init(
        sessionID: SessionID, path: String, branch: String? = nil, projectUUID: UUID,
        ownerGeneration: UInt64? = nil, standbyDeviceID: String? = nil
    ) {
        self.sessionID = sessionID
        self.path = path
        self.branch = branch
        self.projectUUID = projectUUID
        self.ownerGeneration = ownerGeneration
        self.standbyDeviceID = standbyDeviceID
    }
}

/// What the host supplies to the node's live project convergence (B5 §2.2), in the pattern of
/// `HydrangeaStepHandoffDelegate`. The node runs the follow loop, watcher-triggered capture and
/// the standby registry; the host only says what it holds. Git runs in the node, through
/// `HydrangeaCore.GitRunner`, in the paths this returns.
///
/// The lane methods of §2.2 that wave 2's op stream needs are here (session worktrees, lane
/// paths); native transcripts and adoption paths arrive with promotion in a later wave.
public protocol HydrangeaConvergenceHostDelegate: Sendable {
    /// Every project this host holds as a checkout.
    func convergenceProjects() async -> [HydrangeaConvergenceProject]
    /// The host's file watcher (the FSEvents source on a Mac, inotify on Linux). Nil: the node
    /// scans each watched tree with `git status` every 2 s instead.
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)?
    /// Peer sessions this host could rebuild, for the standby registry. Read only while this host
    /// is the configured standby.
    func standbyCandidates() async -> [HydrangeaStandbyCandidate]
    /// A convergence log line, emitted on change only.
    func convergenceDidLog(_ line: String) async
    /// The live worktree of a session this host owns, or nil (no worktree, archived, moving):
    /// what its lane serves to the standby.
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree?
    /// Where a followed session's lane lives on this host. Nil: the node's own directory under
    /// its durability root.
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String?
    /// Devices holding a workspace lease on `id` (C5), which may follow its lane as `.lease`.
    func laneLeaseHolders(_ id: SessionID) async -> Set<String>
}

public extension HydrangeaConvergenceHostDelegate {
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { nil }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { [] }
    func convergenceDidLog(_ line: String) async {}
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? { nil }
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String? { nil }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> { [] }
}
