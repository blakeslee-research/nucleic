import Foundation
import HydrangeaConvergence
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
    /// and the standby follows no lane for the session, so it covers nothing.
    public var projectUUID: UUID?
    /// The session's branch, as its owner's summary names it: what a promoted lane attaches to.
    public var branch: String?
    /// The standby the owner's last summary names (`SessionSummary.standbyDeviceID`, B6's elected
    /// standby). This host follows the session's lane when it names this host; when it names none,
    /// when this host's own "Standby Mac" names this host (B5's rule, for a pre-B6 owner).
    public var standbyDeviceID: String?
    /// The session's worktree on its owner (`SessionSummary.worktreePath`), as published: the
    /// sessions of one owner and project in one worktree share one lane
    /// (`HydrangeaSessionLaneGroups`). Nil: the summary names none, and the session has a lane of
    /// its own, as before.
    public var worktreePath: String?
    /// Who spawned the session and when it was created (`SessionSummary.workerParentSessionID`,
    /// `createdAt`): what picks the lane owner of its worktree.
    public var workerParentSessionID: SessionID?
    public var createdAt: Date?
    /// The owner's status and last activity: a finished session has no lane, and past the
    /// per-peer bound the lanes left out are the oldest idle ones.
    public var status: SessionStatus?
    public var updatedAt: Date?

    public init(
        sessionID: SessionID, ownerDeviceID: String, ownerGeneration: UInt64, complete: Bool,
        projectUUID: UUID? = nil, branch: String? = nil, standbyDeviceID: String? = nil,
        worktreePath: String? = nil, workerParentSessionID: SessionID? = nil,
        createdAt: Date? = nil, status: SessionStatus? = nil, updatedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
        self.complete = complete
        self.projectUUID = projectUUID
        self.branch = branch
        self.standbyDeviceID = standbyDeviceID
        self.worktreePath = worktreePath
        self.workerParentSessionID = workerParentSessionID
        self.createdAt = createdAt
        self.status = status
        self.updatedAt = updatedAt
    }

    /// Whether this host stands by for the session: the owner named it, or named nobody and this
    /// host's "Standby Mac" names it.
    func designates(_ localDeviceID: String?, pin: String?) -> Bool {
        guard let localDeviceID, ownerDeviceID != localDeviceID else { return false }
        if let standbyDeviceID { return standbyDeviceID == localDeviceID }
        return pin == localDeviceID
    }
}

/// A live session this host owns that wants a warm standby (B6): what the owner's election scores
/// peers for. The host leaves out sessions whose project opts out of resuscitation.
public struct HydrangeaStandbySession: Sendable, Equatable {
    public var sessionID: SessionID
    /// The host's project ID, as its presence card and the session's summary name it.
    public var projectID: String
    /// The namespace the session's lane is sealed under: a standby must hold its key.
    public var projectUUID: UUID
    public var ownerGeneration: UInt64
    /// The session's worktree and what picks its lane owner, as `HydrangeaStandbyCandidate`
    /// carries them on a standby: the election runs once per worktree, for the lane owner, and
    /// the sessions sharing its lane name the same standby. Nil path: a lane of its own.
    public var worktreePath: String?
    public var workerParentSessionID: SessionID?
    public var createdAt: Date?
    /// The session runs in its project's root checkout or the nvrsion trunk: it has no session
    /// lane, so it names no standby.
    public var laneless: Bool

    public init(
        sessionID: SessionID, projectID: String, projectUUID: UUID,
        ownerGeneration: UInt64 = SessionOwnership.baselineGeneration,
        worktreePath: String? = nil, workerParentSessionID: SessionID? = nil,
        createdAt: Date? = nil, laneless: Bool = false
    ) {
        self.sessionID = sessionID
        self.projectID = projectID
        self.projectUUID = projectUUID
        self.ownerGeneration = ownerGeneration
        self.worktreePath = worktreePath
        self.workerParentSessionID = workerParentSessionID
        self.createdAt = createdAt
        self.laneless = laneless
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
    /// The owner's own statement of its standby (`SessionSummary.standbyDeviceID`): the node's
    /// election (`HydrangeaNode.electedStandby(for:)`), the "Standby Mac" pinning it. Nil falls back
    /// to this host's "Standby Mac" setting.
    public var standbyDeviceID: String?
    /// One standby lane per worktree: the session whose lane carries this worktree when that is
    /// another session (`HydrangeaSessionLaneGroups`), so a standby asking for this session's own
    /// lane is turned away. Nil: the lane is this session's.
    public var laneOwnerSessionID: SessionID?
    /// The session runs in its project's root checkout or the nvrsion trunk: no standby lane.
    public var laneless: Bool

    public init(
        sessionID: SessionID, path: String, branch: String? = nil, projectUUID: UUID,
        ownerGeneration: UInt64? = nil, standbyDeviceID: String? = nil,
        laneOwnerSessionID: SessionID? = nil, laneless: Bool = false
    ) {
        self.sessionID = sessionID
        self.path = path
        self.branch = branch
        self.projectUUID = projectUUID
        self.ownerGeneration = ownerGeneration
        self.standbyDeviceID = standbyDeviceID
        self.laneOwnerSessionID = laneOwnerSessionID
        self.laneless = laneless
    }
}

/// One standby lane per worktree (canary 1028: an Orchestra supervisor and its workers each had
/// a lane, every one a copy of the same tree). The sessions of one project that run in one
/// worktree (`worktreePath` as the owner publishes it, compared verbatim: a worker inherits its
/// supervisor's string) share the lane of one of them, the lane owner: a session no worker
/// spawned, then the earliest created (to the millisecond), then the lowest ID. The owner and its
/// standby both compute it, from its live sessions and from the summaries in the standby's
/// ledger; where they differ, the owner's refusal steers the standby (`HydrangeaNodeLanes`).
public enum HydrangeaSessionLaneGroups {
    /// A session as the grouping reads it.
    public struct Member: Sendable, Equatable {
        public var sessionID: SessionID
        public var projectUUID: UUID
        public var worktreePath: String
        public var workerParentSessionID: SessionID?
        public var createdAt: Date?

        public init(
            sessionID: SessionID, projectUUID: UUID, worktreePath: String,
            workerParentSessionID: SessionID? = nil, createdAt: Date? = nil
        ) {
            self.sessionID = sessionID
            self.projectUUID = projectUUID
            self.worktreePath = worktreePath
            self.workerParentSessionID = workerParentSessionID
            self.createdAt = createdAt
        }
    }

    /// What one lane serves: a project's worktree, by its path as published.
    public struct Key: Sendable, Hashable {
        public var projectUUID: UUID
        public var worktreePath: String

        public init(projectUUID: UUID, worktreePath: String) {
            self.projectUUID = projectUUID
            self.worktreePath = worktreePath
        }
    }

    /// Whether `a` owns its worktree's lane before `b` would.
    public static func precedes(_ a: Member, _ b: Member) -> Bool {
        let (aSpawned, bSpawned) = (a.workerParentSessionID != nil, b.workerParentSessionID != nil)
        if aSpawned != bSpawned { return !aSpawned }
        switch (a.createdAt.map(milliseconds), b.createdAt.map(milliseconds)) {
        case let (x?, y?) where x != y: return x < y
        case (.some, nil): return true
        case (nil, .some): return false
        default: return a.sessionID.rawValue < b.sessionID.rawValue
        }
    }

    /// Every worktree's members, its lane owner first.
    public static func groups(_ members: [Member]) -> [Key: [Member]] {
        Dictionary(grouping: members) { Key(projectUUID: $0.projectUUID, worktreePath: $0.worktreePath) }
            .mapValues { $0.sorted(by: precedes) }
    }

    /// Each member's lane owner; a lane owner maps to itself.
    public static func laneOwners(_ members: [Member]) -> [SessionID: SessionID] {
        var owners: [SessionID: SessionID] = [:]
        for group in groups(members).values {
            guard let owner = group.first?.sessionID else { continue }
            for member in group { owners[member.sessionID] = owner }
        }
        return owners
    }

    /// Whether `path` is an nvrsion trunk checkout (`<project root>/.nucleic/trunk`), which every
    /// nvrsion session of its project runs in and which has no session lane. A standby tells it
    /// by the path alone.
    public static func isTrunkPath(_ path: String) -> Bool {
        var trimmed = Substring(path)
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        return trimmed.hasSuffix("/.nucleic/trunk")
    }

    /// The worktree's directory name, for log lines.
    public static func basename(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }
}

/// Where an elected standby stages a peer session (B6 slice 2): the lane lives at the session's
/// final worktree path, the one a promotion leaves it at, and the lane's native resume file is
/// kept where the backend resumes it from there, so a warm backend can attach before promotion
/// and promotion moves nothing.
public struct HydrangeaStandbyStaging: Sendable {
    /// The session's worktree path on this host after a promotion (the resuscitator's
    /// `<worktree base>/<slug>`).
    public var worktreePath: String
    /// Where the backend resumes a native file the lane carries, named by its path under the
    /// owner's backend home, once the session lives at `worktreePath`. Nil: that file is not
    /// staged (and the lane does not count as prepared).
    public var nativePlacement: @Sendable (_ relativePath: String) -> HydrangeaStagedNativePlacement?

    public init(
        worktreePath: String,
        nativePlacement: @escaping @Sendable (String) -> HydrangeaStagedNativePlacement? = { _ in nil }
    ) {
        self.worktreePath = worktreePath
        self.nativePlacement = nativePlacement
    }
}

/// A staged native resume file: where it goes and the backend session it resumes.
public struct HydrangeaStagedNativePlacement: Sendable, Equatable {
    public var url: URL
    public var backendSessionID: String

    public init(url: URL, backendSessionID: String) {
        self.url = url
        self.backendSessionID = backendSessionID
    }
}

/// What the host supplies to the node's live project convergence (B5 §2.2), in the pattern of
/// `HydrangeaStepHandoffDelegate`. The node runs the follow loop, watcher-triggered capture and
/// the standby registry; the host only says what it holds. Git runs in the node, through
/// `HydrangeaCore.GitRunner`, in the paths this returns.
///
/// Every lane method is defaulted, so a host that implements none of them serves no session
/// lane, follows no root lane, and streams no native file.
public protocol HydrangeaConvergenceHostDelegate: Sendable {
    /// Every project this host holds as a checkout.
    func convergenceProjects() async -> [HydrangeaConvergenceProject]
    /// The host's file watcher (the FSEvents source on a Mac, inotify on Linux). Nil: the node
    /// scans each watched tree with `git status` every 2 s instead.
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)?
    /// Peer sessions this host could rebuild, for the standby registry and the lanes it follows:
    /// each names the standby its owner elected.
    func standbyCandidates() async -> [HydrangeaStandbyCandidate]
    /// The live sessions this host owns that want a warm standby (B6), for the owner's election.
    /// Empty: this host elects no standby, and names only its "Standby Mac".
    func standbySessions() async -> [HydrangeaStandbySession]
    /// The owner's election moved: these sessions' standbys changed (`HydrangeaNode.electedStandby`
    /// reads the new ones). The host republishes their summaries, which is how a newly elected
    /// standby learns to follow.
    func standbyAssignmentsChanged(_ sessions: [SessionID]) async
    /// A convergence log line, emitted on change only.
    func convergenceDidLog(_ line: String) async
    /// The live worktree of a session this host owns, or nil (no worktree, archived, moving):
    /// what its lane serves to the standby.
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree?
    /// B9 W3, settled mirroring: the worktree of a session this host owns that has *settled*
    /// (finished, interrupted or errored) but is not archived, moving or in a project root, or nil.
    /// `sessionWorktree` answers nil for it, so a standby or lease holder is never served a
    /// finished chat; a mirror follower, though, is served it once: it takes the settled state and
    /// detaches (`stop`) after its first completed reset. Only the mirror role reads this.
    func mirrorWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree?
    /// B9 W4: the node adopted `path`, this Mac's mirror tree of `session`, as an owner-less local
    /// tree because the session was tombstoned here (`localRowIsTombstoned`: moved away, or
    /// superseded after a failover) and its owner's ledger no longer offers it. A host row of the
    /// session that still names `path` as its worktree stops doing so, so a sweep of the row's
    /// worktree never reclaims what the node keeps now.
    func mirrorAdoptedTree(session: SessionID, path: String) async
    /// B9 W4: whether this Mac holds a local row of `session` that moved away from here or was
    /// superseded after a failover: the one case in which the node adopts its mirror tree of the
    /// session, once the ledger stops offering it, instead of removing it (B9 plan, "Collisions").
    /// A session that only left the ledger (archived or deleted by its owner) answers false, and
    /// its mirror is set down and removed. False by default.
    func localRowIsTombstoned(session: SessionID) async -> Bool
    /// A counter that moves whenever anything ``sessionWorktree(_:)`` reads may have changed: the
    /// session set, a session's worktree or status, the projects. Synchronous and safe to read
    /// from any context, so the lane service's 2 s tick can ask whether its cached answers are
    /// still good without hopping to the host's actor (canary 1033: 24-48 main-actor hops per
    /// 5 s from `serveTick` alone). A host may bump it more often than needed — that only costs a
    /// refresh — but never less. Nil, the default: the host offers none, and the lane service
    /// asks `sessionWorktree` every time, as before.
    var sessionWorktreeGeneration: UInt64? { get }
    /// Where a followed session's lane lives on this host. Nil: the node's own directory under
    /// its durability root.
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String?
    /// B6 slice 2: where this host stages a peer session whose owner elected it standby (the
    /// owner's summary names this host; the "Standby Mac" fallback never stages). Nil: the lane
    /// stays at `laneCheckoutPath` and nothing is staged. A staged lane adopts into what is
    /// already at the path: a local version that differs from what the lane last applied there
    /// is parked, never overwritten.
    func standbyStaging(project: UUID, session: SessionID, branch: String?) async
        -> HydrangeaStandbyStaging?
    /// Devices holding a workspace lease on `id` (C5), which may follow its lane as `.lease`.
    func laneLeaseHolders(_ id: SessionID) async -> Set<String>
    /// Where the backend keeps the native resume file of a session this host owns, which its
    /// lane streams to the standby as `nativeAppend` (B5 §3.5). Nil: nothing is streamed.
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation?
    /// Whether a materialized checkout follows its root source's root lane (B5 §3.2): ops apply
    /// to the root checkout as they happen, a local version they replace backed up first. Off
    /// by default; phase 1's pin follow is the root's only follower then.
    func followsRootLanes() async -> Bool
    /// Whether this host's root lane streams a device-user edit only while this device holds the
    /// path's implicit lock (B5 phase 4, `nucleic.convergence.implicitLocks`). Off by default: an
    /// edit another holder's lock keeps out is parked, which reads as lost work until the status
    /// surface exists.
    func implicitPathLocks() async -> Bool
    /// Whether this host keeps session worktree mirrors (B9,
    /// hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md): it follows, as a read-only mirror,
    /// the worktree lane of each live peer session of a project it holds, and serves its own
    /// sessions' worktree lanes to such holders. Off by default, like `followsRootLanes`, so a
    /// host that does not implement it neither mirrors nor advertises `canServeLaneMirrors`.
    func followsSessionMirrors() async -> Bool
    /// The shared project settings this Mac publishes (Track S, S3,
    /// hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §6): one record per repo it holds settings
    /// for, keyed by repo identity, each field under the stamp it was written with. Empty by
    /// default: a host that implements none neither serves nor consumes
    /// `org.hydrangea.project.settings`. The node re-reads this every few seconds and republishes
    /// to each open view when it changed, so the host does the debouncing.
    func sharedProjectSettingsRecords() async -> [SharedProjectSettingsRecord]
    /// Records another Mac published, as one page of its snapshot arrived. The host folds them
    /// into its ledger per field, applies the winners to the projects it has registered, and keeps
    /// the rest dormant. `deviceID` is the paired Mac the view is open on, as the transport
    /// authenticated it: the source a host records for an entry it holds, since it differs from
    /// the writer an entry names when that Mac relays one it adopted.
    func applySharedProjectSettings(_ records: [SharedProjectSettingsRecord], from deviceID: String)
        async
    /// The shared app preferences this Mac publishes (Track S, S2,
    /// hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §5): one record per Mac it holds, its own
    /// first, each key under the stamp it was written with. Empty by default: a host that
    /// implements none neither serves nor consumes `org.hydrangea.shared.values`. The node
    /// re-reads this every few seconds and republishes to each open view when it changed, so the
    /// host does the debouncing.
    func sharedPreferencesRecords() async -> [SharedPreferencesRecord]
    /// Records another Mac published, as one page of its snapshot arrived. The host folds them
    /// into its ledger per key and applies the winners to the preferences it shares. `deviceID` is
    /// the paired Mac the view is open on, as the transport authenticated it: the source a host
    /// records for an entry it holds, since it differs from the writer an entry names when that
    /// Mac relays one it adopted.
    func applySharedPreferences(_ records: [SharedPreferencesRecord], from deviceID: String) async
}

public extension HydrangeaConvergenceHostDelegate {
    func sharedProjectSettingsRecords() async -> [SharedProjectSettingsRecord] { [] }
    func applySharedProjectSettings(_ records: [SharedProjectSettingsRecord], from deviceID: String)
        async {}
    func sharedPreferencesRecords() async -> [SharedPreferencesRecord] { [] }
    func applySharedPreferences(_ records: [SharedPreferencesRecord], from deviceID: String) async {}
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { nil }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { [] }
    func standbySessions() async -> [HydrangeaStandbySession] { [] }
    func standbyAssignmentsChanged(_ sessions: [SessionID]) async {}
    func convergenceDidLog(_ line: String) async {}
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? { nil }
    func mirrorWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? { nil }
    func mirrorAdoptedTree(session: SessionID, path: String) async {}
    func localRowIsTombstoned(session: SessionID) async -> Bool { false }
    var sessionWorktreeGeneration: UInt64? { nil }
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String? { nil }
    func standbyStaging(project: UUID, session: SessionID, branch: String?) async
        -> HydrangeaStandbyStaging? { nil }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> { [] }
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? { nil }
    func followsRootLanes() async -> Bool { false }
    func implicitPathLocks() async -> Bool { false }
    func followsSessionMirrors() async -> Bool { false }
}
