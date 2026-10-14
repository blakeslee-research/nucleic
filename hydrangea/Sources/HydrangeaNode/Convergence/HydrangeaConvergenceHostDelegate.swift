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

    public init(sessionID: SessionID, ownerDeviceID: String, ownerGeneration: UInt64, complete: Bool) {
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
        self.complete = complete
    }
}

/// What the host supplies to the node's live project convergence (B5 §2.2), in the pattern of
/// `HydrangeaStepHandoffDelegate`. The node runs the follow loop, watcher-triggered capture and
/// the standby registry; the host only says what it holds. Git runs in the node, through
/// `HydrangeaCore.GitRunner`, in the paths this returns.
///
/// The lane methods of §2.2 (session worktrees, native transcripts, lane and adoption paths)
/// arrive with the lane stream in a later wave.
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
}

public extension HydrangeaConvergenceHostDelegate {
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { nil }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { [] }
    func convergenceDidLog(_ line: String) async {}
}
