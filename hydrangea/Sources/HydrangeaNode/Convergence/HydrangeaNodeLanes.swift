import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
@_spi(HostSafety) import HydrangeaHostSafety

/// The standby's transcript mirror, as the lane follower writes it (B5 §3.5): the same
/// `TranscriptMirrorStore` the 90 s coordinator fills, through its `append` and `truncate`.
struct HydrangeaLaneMirrorPort: Sendable {
    /// The mirror's held seq and revert epoch, or nil when the session has no mirror here yet
    /// (the coordinator writes the first full copy; the stream only appends to it).
    var held: @Sendable (SessionID) async -> (seq: UInt64, epoch: UInt64?)?
    var append: @Sendable (SessionID, [AgentEvent]) async -> UInt64?
    var truncate: @Sendable (SessionID, _ throughSeq: UInt64, _ revertEpoch: UInt64) async -> UInt64?
}

/// What `HydrangeaNodeLanes` runs on. The node builds it from its own ports (key custody, the
/// client runtime, configuration); tests build it from fakes on a virtual clock.
struct HydrangeaNodeLanesEnvironment: Sendable {
    var clock: HydrangeaNodeClock
    var delegate: any HydrangeaConvergenceHostDelegate
    var localDeviceID: @Sendable () -> String?
    /// The "Standby Mac" setting: the standby a session has when its summary names none.
    var standbyDeviceID: @Sendable () async -> String?
    /// The devices lending this host's session a workspace (`HydrangeaNode.leaseGrantorIDs`, the
    /// `SessionSummary.leaseGrantorIDs` stamp), which may follow its lane as `.lease` (C5).
    var leaseGrantorIDs: @Sendable (SessionID) -> [String] = { _ in [] }
    /// The lane key for a project at a key generation, or at its newest held generation when nil;
    /// nil when this host lacks it.
    var laneKey: @Sendable (UUID, UInt64?) async -> HydrangeaLaneKey?
    /// `<durabilityStoreRoot>/convergence`: lane state, default lane trees and the chunk cache.
    var root: URL
    /// Peers with a live connection now: a followed owner missing from it dropped its stream.
    var connectedPeerIDs: @Sendable () async -> Set<String>
    var sendFollow: @Sendable (LaneFollowRequest, String) async -> Bool
    var sendAck: @Sendable (LaneAck, String) async -> Bool
    /// Installs this service's frame handler on the current client runtime unless the generation
    /// passed in already has it; returns the generation now installed.
    var installFrameHandler: @Sendable (UInt64?) async -> UInt64?
    var log: @Sendable (String) async -> Void
    /// The owner's transcript after a seq, from the same source `fetchTranscript` serves: its
    /// revert epoch and events. Nil: this host serves no transcript.
    var transcriptEvents: @Sendable (SessionID, UInt64) async
        -> (revertEpoch: UInt64?, events: [AgentEvent])? = { _, _ in nil }
    /// The standby's mirror. Nil: no transcript is streamed into this host.
    var mirror: HydrangeaLaneMirrorPort?
    /// Sessions whose mirror this service writes now, which the 90 s coordinator must skip
    /// (B5 §3.5). Called with the whole set whenever it changes, or the client generation does.
    var setStreamedSessions: @Sendable (Set<SessionID>) async -> Void = { _ in }
    /// A followed lane finished its first reset, or lost it: coverage may have changed.
    var readinessChanged: @Sendable () async -> Void = {}
    /// The host's `HostMsg.events` fan-out (B5 §3.5's live tap). Nil: transcripts go out on the
    /// tick and before every fence only.
    var transcriptTap: HydrangeaLaneTranscriptTap?
    /// The op ring's length; the drills shrink it to force a reset.
    var ringOps: Int = LaneOpLog.defaultMaxOps
    var tickInterval: Duration = .seconds(1)
    /// A root lane wrote files into the checkout at the path: phase 1's applied marker for the
    /// writer moves with it. `touched` nil: the whole root equals the writer's (a finished
    /// reset). `floor` is the newest root pin seen when the ops applied.
    var rootLaneApplied: @Sendable (
        _ writer: String, _ repoPath: String, _ floor: ProjectConvergenceFollower.LaneFloor?,
        _ touched: [String: String?]?
    ) async -> Void = { _, _, _, _ in }
    /// The newest root pin phase 1 has seen from a writer in a namespace.
    var latestRootPin: @Sendable (UUID, String) async -> ProjectConvergenceFollower.LaneFloor? =
        { _, _ in nil }
    /// Phase 4 (B5 L1): the implicit path locks of the project in this namespace, which gate what
    /// its root lane streams. Nil, the default: every edit streams, as before. The node answers
    /// only when the host switched implicit locks on and the project has a lock domain.
    var implicitLocks: @Sendable (UUID) async -> ImplicitPathLocks? = { _ in nil }
    /// B5 lane tail, owner side: the session's open trace tail while this host produces it
    /// (`HydrangeaNodeTrace.laneTail`). Nil: no tail goes out.
    var traceTail: @Sendable (SessionID) async -> HydrangeaTraceTail? = { _ in nil }
    /// Standby side: a tail frame from the owner of a followed session, with its project
    /// (`HydrangeaNodeTrace.receiveFollowedTail`).
    var followedTraceTail: @Sendable (HydrangeaTraceTail, UUID) async -> Void = { _, _ in }
    /// C5 workspace leases: the lease roles' view of the lanes (the leases to follow and serve
    /// for, and where lane progress is reported). Nil: this node has no leases.
    var leaseLanes: HydrangeaLeaseLanePort?
    /// What a follower of a subject may do to files already on its disk. The default is
    /// `LaneFollowerPolicy.default(for:)`: root lanes are non-destructive (the D4-D6 pause,
    /// 2026-10-25), so a delete or an overwrite of an existing local file is parked as pending
    /// reconcile; session and lease lanes are unchanged. Only root lanes read this today.
    var followerPolicy: @Sendable (LaneSubject) -> LaneFollowerPolicy = {
        LaneFollowerPolicy.default(for: $0)
    }
    /// The outbound byte budget lane frames are reserved on before they are produced, per
    /// follower device. The default is the process budget every connection binds its backlog to,
    /// so the lanes and the transports share one per-peer and one per-process cap.
    var outboundBudget: OutboundByteBudget = .process
    /// The op ring's byte bound (every payload byte it holds); the outbox tests shrink it so a
    /// parked follower falls behind it.
    var ringBytes: Int = LaneOpLog.defaultMaxChunkBytes
    /// The most lanes one peer may have in their first reset (the listing and the chunk fill
    /// that follows it) at once; further cold attaches wait for a slot, session and lease lanes
    /// ahead of root lanes, each in attach order. A cursor-replayable attach is not counted.
    /// Canary 1027: ~25 lanes reset at once.
    var maxConcurrentFirstResets: Int = 3
    /// The most session lanes this host follows from one owner (one per worktree, so far more
    /// sessions): a safety net, past which the oldest idle lanes are left out.
    var maxSessionLanesPerPeer: Int = 64
    /// B9 W1 session worktree mirrors, owner side: whether `peer` may follow a session's worktree
    /// lane as a mirror, from its presence card (a Mac that holds the session's project and its
    /// key, the election's checks). The default refuses, so a node that does not wire it serves
    /// no mirror.
    var mirrorPeerEligible: @Sendable (
        _ session: SessionID, _ projectUUID: UUID, _ peer: String
    ) async -> Bool = { _, _, _ in false }
    /// Follower side: whether `peer`'s last Welcome advertised `canServeLaneMirrors`; nil while
    /// none of it is held. A follower asks only such an owner for `.mirror`.
    var peerServesMirrors: @Sendable (String) async -> Bool? = { _ in nil }
    /// B9 W4, follower side: announces an in-place role switch to the lane's owner
    /// (`ClientMsg.laneRoleSwitch`). False when nothing was sent: the owner does not take one now
    /// (no `canSwitchLaneRoles`, offline, relay). The default sends nothing, so a node that does
    /// not wire it drops and reopens a lane that switches role, as before.
    var sendRoleSwitch: @Sendable (LaneRoleSwitch, String) async -> Bool = { _, _ in false }
    /// The mirror caps (proposed defaults, B9 §3.6): the most mirror lanes this host follows, past
    /// which the oldest idle groups are left out; the most mirror followers one lane serves; and
    /// the most this host serves in all. Past either owner cap a mirror is refused `overloaded`.
    var maxMirrorLanes: Int = 32
    var maxMirrorsPerGroup: Int = 4
    var maxMirrorsPerOwner: Int = 64
    /// The mirror admission ceiling (B9 §3.3), below the standby's budgets: a mirror frame is
    /// admitted only while its follower device's charge stays under the first and the process's
    /// under the second (an eighth of each default budget), and a mirror never waits for budget.
    var mirrorPeerCeiling: Int = 32 * 1024 * 1024
    var mirrorProcessCeiling: Int = 128 * 1024 * 1024
    /// B9 W2, the mirror pause: the free and total bytes of the volume holding a path (a mirror's
    /// tree, or its nearest existing ancestor). The default asks the file system.
    var volumeCapacity: @Sendable (_ path: String) -> (free: Int64?, total: Int64?) = {
        HydrangeaNodeLanes.volumeCapacity($0)
    }
    /// B9 W2, the mirror pause: the strains this host shows now (`HydrangeaHostStrain.strains(of:)`
    /// of the node's host condition). Empty, the default: none.
    var hostStrains: @Sendable () async -> [HydrangeaHostStrain] = { [] }
    /// B9 W3, the no-cwd guard: whether a process has its working directory in a tree or below it
    /// (a shell someone opened in a mirror), so the tree is never deleted under it. The default
    /// reads the host's process table, with no lsof (`processWorkingDirectoryInside`).
    var treeInUse: @Sendable (_ tree: URL) -> Bool = {
        HydrangeaNodeLanes.processWorkingDirectoryInside($0)
    }
    /// Canary 1036, follower side: whether the launch window is quiet
    /// (`HydrangeaActiveTasks.isLaunchWindowQuiet`). A settled one-shot follow (B9 W3) starts only
    /// then: at launch the owner is already sending every cold lane's first reset on the same
    /// connection. Tests that pace one-shots pin it.
    var launchWindowQuiet: @Sendable () -> Bool = { HydrangeaActiveTasks.shared.isLaunchWindowQuiet }
    /// Canary 1041, owner side: whether this process's standby election has run for a session
    /// (named a standby, or found none qualified). False holds a `.standby` attach naming nobody
    /// for `HydrangeaNodeLanes.standbyAttachStartupHold` instead of refusing it. The default,
    /// true, never holds one, as before.
    var standbyElectionRan: @Sendable (SessionID) -> Bool = { _ in true }
}

/// A session lane this host turned into the session's worktree (B5 §3.6), waiting for the
/// session's activation to commit it or for an abort to put it back.
public struct HydrangeaLanePromotion: Sendable {
    public let sessionID: SessionID
    public let adopted: HydrangeaLaneAdoption.Adopted
}

/// Live lanes in the node (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.2–3.6, §4.1): the
/// owner's lane server, the standby's session-lane follower and the holders' root-lane follower
/// on one actor.
///
/// **Serving.** A `laneFollow` for a session subject is served only to the session's designated
/// standby (its summary's `standbyDeviceID`, else this host's "Standby Mac") asking as `.standby`,
/// or to a C5 lease holder asking as `.lease`, over a direct path with control scope; anyone
/// else gets `end: notDesignated`. A root subject is served to any paired direct peer, for a
/// root this host writes. A served lane is watched only while it has a follower:
/// - every watcher batch settles after 150 ms quiet (1 s at most) and goes out as one capture;
///   without a watcher the tree is scanned every 2 s;
/// - a standby also receives the transcript (from where it holds it) and the native resume
///   file's bytes, within one 50 ms window of an append the host's event fan-out reports (the
///   live tap), and in any case every tick and before every fence;
/// - a standby also receives the session's open trace tail while this host traces it, after the
///   rest of each pump and in one bounded frame (B5 lane tail); the trace's recorded events open a
///   tap window too. The standby's trace joins it to its sealed segments (`receiveFollowedTail`);
/// - `noteStepCheckpoint` and `noteSessionSettled` flush the tree, the native file and the
///   transcript, then send a step fence;
/// - a follower nothing reached for 5 s gets a keepalive.
///
/// **Following sessions.** It follows the lane of every peer session its ledger offers
/// (`standbyCandidates`) whose owner elected this host its standby (B6), or names none while this
/// host's "Standby Mac" is itself (B5), from its cursor when it has one.
/// The lane is a git worktree of this host's checkout of the project once the lane's base is
/// here (`LaneWorktree`), with an undo journal; the transcript goes into the mirror, which the
/// 90 s coordinator then skips. Three missed keepalives (15 s, doubling to 120 s while re-attaches
/// bring nothing) re-attach from the cursor; an
/// unassigned session, or one whose owner or generation moved, loses its lane.
/// An elected standby's lane is staged at the session's final path instead (B6 slice 2, the
/// host's `standbyStaging`): it adopts into what is there, parking a local version against what it
/// last applied, keeps the native file where the backend resumes it, and is set down, not removed,
/// when this host stops standing by.
///
/// **One lane per worktree.** Sessions of one owner and project in one worktree (an Orchestra
/// supervisor and its workers) share one session lane, followed under the group's lane owner
/// (`HydrangeaSessionLaneGroups`); the others are covered by it, and their own lanes, this run's or
/// an earlier one's, go. When the lane owner goes, both sides move the lane to the next member
/// with its ring and cursor (`adoptWorktreeLane`, `rekeyFollowed`), so no reset follows. A
/// session in a project root or an nvrsion trunk has no session lane.
///
/// **Mirrors** (B9 W1, while the host's `followsSessionMirrors` is on). The lane of each worktree
/// group is also served, as `.mirror`, to any other paired Mac on a direct path that holds the
/// project and its key, up to the caps; and this host follows one mirror per worktree group of
/// every other Mac's live sessions in the projects it holds, from owners advertising
/// `canServeLaneMirrors`, unless it stands by for or leases the group. A mirror takes tree ops
/// only (native ops hollow, no transcript, trace tail or checkpoint), lives under the host's lane
/// path, backs up a local edit before replacing it, is admitted under its own ceiling, and is
/// never promoted or counted as coverage.
///
/// **Following roots** (when the host opts in, `followsRootLanes`). A materialized checkout follows
/// the root lane of the writer its root comes from (phase 1's `rootSource`), over a direct path:
/// ops apply straight to the root checkout, a local version they replace is backed up first, and
/// what they write is an apply echo for this host's own root lane.
///
/// **Promotion** (`promote`). A frozen lane is adopted as the session's worktree.
///
/// Frames for one follower leave in the order they were produced, through one outbox each.
actor HydrangeaNodeLanes {
    static let scanInterval: TimeInterval = 2
    /// What `serveTick` validates served session lanes against, between host generation bumps.
    let sessionWorktreeCache = HydrangeaSessionWorktreeCache()
    static let stallTimeout: TimeInterval = 15
    /// The silence after which a follower re-attaches, having re-attached `strikes` times since
    /// its last frame: 15, 30, 60, then 120 s.
    static func stallAllowance(_ strikes: Int) -> TimeInterval {
        stallTimeout * Double(1 << min(max(0, strikes), 3))
    }
    /// The longest a lane may be silent while its owner is demonstrably delivering other lanes'
    /// bulk frames on the same connection: its own keepalive is queued behind them, not lost.
    static let stallCeiling: TimeInterval = 120
    /// The silence after which a follower re-attaches: `stallAllowance`, stretched to
    /// `stallCeiling` while a bulk frame (a reset part or ops) of another lane of the same owner
    /// arrived within the last `stallTimeout`. One connection carries every lane, so another
    /// lane's multi-MB reset ahead of this lane's keepalive left five quiet lanes silent for their
    /// whole allowance every 12 minutes (the 1035 soak). Another lane's keepalives do not count:
    /// they would hold every lane's detection at the ceiling whenever any one lane is healthy.
    static func stallThreshold(strikes: Int, otherLaneBulkAge: TimeInterval?) -> TimeInterval {
        let allowance = stallAllowance(strikes)
        guard let age = otherLaneBulkAge, age < stallTimeout else { return allowance }
        return max(allowance, stallCeiling)
    }
    /// Canary 1036: as above, and also stretched to `stallCeiling` while `ownerDelivering`: a bulk
    /// frame of another lane of the owner arrived during this lane's silence, or within
    /// `stallTimeout` before it began. With the owner's connection paused behind a saturated
    /// outbox one 1.5-2.8 MB frame can take longer than `stallTimeout` to cross, so the age rule
    /// alone lapsed between two frames and every quiet lane of the owner re-attached at 15 s and
    /// again at 30 s (atlas, 17:06:57-17:07:48), though its keepalive was only queued behind them.
    static func stallThreshold(
        strikes: Int, otherLaneBulkAge: TimeInterval?, ownerDelivering: Bool
    ) -> TimeInterval {
        guard ownerDelivering else {
            return stallThreshold(strikes: strikes, otherLaneBulkAge: otherLaneBulkAge)
        }
        return max(stallAllowance(strikes), stallCeiling)
    }
    static let endedRetry: TimeInterval = 30
    /// How long a served lane outlives its last follower, still capturing into its ring, so a
    /// follower back from a short partition resumes by cursor instead of a reset.
    static let idleGrace: TimeInterval = 30
    static let quiet: TimeInterval = 0.15
    static let maxLatency: TimeInterval = 1
    /// The least time between two reset-requiring re-attaches of one lane.
    static let resetBackoff: TimeInterval = 1

    struct Stats: Sendable, Equatable {
        var attaches = 0
        var stallReattaches = 0
        var checkpointsAccepted = 0
        var ends: [LaneEndReason] = []
        var transcriptEventsApplied = 0
        var worktreesAttached = 0
        var promotions = 0
        var promotionFailures: [String] = []
        var localBackups = 0
        /// 50 ms windows the live transcript tap pumped.
        var tappedPumps = 0
        /// Lanes found under the old default directory after the host placed lanes elsewhere,
        /// and dropped so they are rebuilt where they now belong.
        var relocatedLanes = 0
        /// Trace tail frames a followed session's owner sent that this host opened (B5 lane tail).
        var traceTailFrames = 0
        /// Guest writes a write-back lane parked instead of applying (C5 P8).
        var leaseParked = 0
        /// Local versions a standby lane staged at the final path kept, parking the lane's (B6).
        var standbyParked = 0
        /// Times a staged lane's native file was written where the backend resumes it (B6).
        var stagedNativeWrites = 0
        /// Staged lanes that made way for an arriving transfer of their session (B6).
        var stagedLanesYielded = 0
        /// Deletes and overwrites a non-destructive root lane held back instead of applying.
        var reconcilesParked = 0
        /// Outbox admission (memory brief F): frames the outbox refused to admit (its window was
        /// full, or the follower's peer or the process budget was spent), the times a follower
        /// went from producing to parked on such a refusal, and the times a parked follower was
        /// caught up again because its window drained or its budget freed.
        var outboxRefusals = 0
        var outboxParks = 0
        var outboxReadmits = 0
        /// Queued frames dropped unsent because their outbox was superseded by a re-attach,
        /// detached, or its lane ended or stopped; their reservations went back to the budget.
        var outboxFramesCancelled = 0
        /// Pumps that left the native file unread because a parked follower's outbox was full.
        var nativePollsDeferred = 0
        /// Cold attaches that had to wait for one of the peer's first-reset slots, and the
        /// waiting ones later given a slot.
        var firstResetsDeferred = 0
        var firstResetsPromoted = 0
        /// B9 W1: mirror followers this host served (a follower's first mirror attach to a lane),
        /// mirror lanes it opened, and mirror frames the mirror ceiling held back.
        var mirrorsServed = 0
        var mirrorsFollowed = 0
        var mirrorCeilingRefusals = 0
        /// B9 W2, follower side: resets completed from this host's own tree with no listing, resets
        /// its own git filled in part, and the chunks and bytes it filled; follow passes that held
        /// a new mirror back for disk or strain.
        var seededListingOnly = 0
        var seededFromGit = 0
        var chunksSeeded = 0
        var bytesSeeded = 0
        var mirrorStartsPaused = 0
        /// B9 W3: mirrors set down because every session of their worktree settled, mirror trees
        /// moved aside whole rather than deleted under a process working in them, and removals
        /// of one put off for that reason.
        var mirrorsSetDown = 0
        var mirrorTreesSetAside = 0
        var mirrorRemovalsDeferred = 0
    }

    private let environment: HydrangeaNodeLanesEnvironment
    private let worktrees = LaneWorktree()
    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): lane folders an operation of this node left alone because they are not
    /// reached from their anchor without passing a link (`LaneFolder.refusal`), by folder path; shown with the blocked
    /// applies (`laneApplyBlocks`) until an operation on the same folder goes through.
    /// h3-sdk-fix-5-q1 (review sdk-2, B-4): one record per folder (by its bytes) AND operation, cleared when that same
    /// operation on that folder later goes through (`clearFolderLeftAlone(_:doing:)`); a removal that goes through
    /// clears every record of the folder.
    private var laneFoldersLeftAlone: [FolderLeftAloneKey: HydrangeaLaneApplyBlock] = [:]
    /// Lanes whose worktree attach is in flight: it awaits git, so a second caller must not start another.
    private var attachingWorktrees = Set<LaneSubject>()
    private var loopTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var tapTask: Task<Void, Never>?
    private var stopped = false
    private var source: (any HydrangeaTreeChangeSource)?
    private var sourceResolved = false
    private var installedGeneration: UInt64?
    private var lastEpoch: UInt64 = 0
    private(set) var stats = Stats()

    // Serving.
    private struct Served {
        var publisher: LanePublisher
        var path: String
        var watch: Task<Void, Never>?
        /// Changed paths waiting for a capture; nil means the whole tree (a rescan).
        var pending: Set<String>? = []
        var firstPending: Date?
        var lastPending: Date?
        var lastScan: Date
        var flush: Task<Void, Never>?
        /// When the last follower left; nil while one is attached.
        var idleSince: Date?
        var lastValidated: Date
        var native = LaneNativeTail()
        var resetsSeen = 0
        /// What its watch leaves out, relative to its tree (`rootWatchExclusions`).
        var excludedPrefixes: [String] = []
    }

    private struct OutboxKey: Hashable {
        var subject: LaneSubject
        var peer: String
    }

    /// A frame waiting in an outbox, with the bytes reserved for it on the follower's budget
    /// before it was produced (nil for a frame nothing admitted: a header, keepalive or end).
    private struct OutboxItem: Sendable {
        var frame: LaneFrame
        var reservation: ByteReservation?
    }

    /// One follower's frames, in production order, held by the actor (memory brief F): an
    /// explicit FIFO rather than a stream, so a superseded outbox can drop what it still holds.
    /// One drain task per generation takes items (`nextItem`), hands each to the sink, then
    /// releases its reservation: by then the connection has charged the bytes to the same
    /// account as in-flight (charge, then release).
    private struct Outbox {
        /// Unique across the actor: a drain, a waiter or a budget grant names the outbox it
        /// belongs to by it, and is ignored once a re-attach replaced that outbox.
        var generation: UInt64
        /// The follower device's share of `environment.outboundBudget`.
        var account: OutboundByteAccount
        /// It follows as a mirror (B9): its frames are admitted under the mirror ceiling.
        var mirror = false
        /// Waiting for the drain: at most `outboxWindow` admitted frames, plus header-sized ones.
        var items: [OutboxItem] = []
        /// The drain, parked for the next item.
        var waiter: CheckedContinuation<OutboxItem?, Never>?
        /// An end frame is queued: the drain sends what is left and the outbox goes.
        var closing = false
        /// The last production for this follower was refused: it has frames left to produce
        /// (`LanePublisher.isParked`) and is caught up when its window or budget frees.
        var parked = false
        /// A wait for budget after a refusal on the peer or process limit, and its grant once it
        /// came, which the next admission for this follower spends first.
        var budgetWait: Task<Void, Never>?
        var granted: ByteReservation?
        /// Frames queued and handed to the sink, for `waitForOutbox` (C5 P8).
        var queued = 0
        var sent = 0
        // Diagnostics only (`outboxDiagnostics`). Bytes are the frames' sealed payload
        // (`sealedOps` + `traceTail`); a frame of events counts as a frame with no bytes, since
        // sizing it would mean encoding it.
        var queuedBytes = 0
        var sentBytes = 0
        /// Canary 1039: the frames behind `sentBytes` (those that carried payload bytes), so a
        /// figure of bytes and frames reads one counter (`servedResetFacts`).
        var sentPayloadFrames = 0
        var peakPendingBytes = 0
        var peakPendingFrames = 0
        var refusals = 0

        /// What the frame in the sink still reserves (until the sink returns).
        var inSinkReserved = 0

        var pending: Int { queued - sent }
        var waitingForBudget: Bool { budgetWait != nil }
        /// Bytes still reserved for this follower: the frames waiting here, the one in the sink,
        /// and an unspent grant.
        var reservedBytes: Int {
            items.reduce(0) { $0 + ($1.reservation?.bytes ?? 0) } + inSinkReserved + (granted?.bytes ?? 0)
        }
    }

    /// Callers waiting for an outbox (by generation) to hand off its frames up to a count.
    private var outboxWaiters: [UInt64: [(count: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var lastOutboxGeneration: UInt64 = 0

    private var served: [LaneSubject: Served] = [:]
    private var outboxes: [OutboxKey: Outbox] = [:]
    /// B9 W2: what each follower device holds, or is about to, of this host's chunks across every
    /// lane served to it, shared by those lanes' publishers: a chunk one lane carries to a device
    /// goes from another lane as a reference.
    private let followerChunks = LaneFollowerChunks()

    /// What a root lane wrote into the checkout since phase 1's applied marker last moved
    /// (B5 root lanes): the marker follows the lane, not just the pins.
    private struct RootMarker {
        /// The whole root equals the writer's (a finished reset): the marker is the root's tree.
        var full = false
        var touched: [String: String?] = [:]
        var floor: ProjectConvergenceFollower.LaneFloor?
        var dirty: Bool { full || !touched.isEmpty }
    }

    private var implicitLockSets: [UUID: ImplicitPathLocks] = [:]
    private var rootMarkers: [LaneSubject: RootMarker] = [:]
    private var markerWrites: [LaneSubject: Task<Void, Never>] = [:]
    /// Marker writes started. Read by tests.
    private(set) var markerWritesStarted = 0

    // Following.
    private struct Followed {
        var owner: String
        var replica: LaneReplica
        var sealer: LaneSealer
        var projectUUID: UUID
        var ownerGeneration: UInt64?
        /// The local checkout the lane is a worktree of (session lanes), or the root it writes
        /// (root lanes). Nil: this host has no checkout of the project, and the lane stays a
        /// plain directory.
        var repo: String?
        var branch: String?
        var attached = false
        var lastFrameAt: Date = .distantPast
        /// Stall re-attaches since the last frame: each doubles the next silence allowed
        /// (`stallTimeout` 15 s, then 30, 60, 120 s), so a slow owner is not flooded with replays.
        var stallStrikes = 0
        var endedAt: Date?
        /// Whether the current attach asked for the transcript (a mirror existed then).
        var transcriptStreaming = false
        /// Stopped following for an adoption: frames are dropped and nothing re-attaches.
        var frozen = false
        var promoted = false
        var lastResetAttach: Date?
        /// Why this host follows: `.standby` (B5/B6), `.lease` (the grantor of a C5 lease following
        /// the owner's session lane), or `.follower` (a root lane, or a lease's write-back lane).
        var role: LaneFollowRole = .follower
        /// A write-back lane (`.lease` subject): the session whose worktree it writes into.
        var writeBackSession: SessionID?
        /// A write-back lane's view of the owner's own session lane (C5 P8): what the owner had
        /// published at the last look (nil until the baseline was first taken), in which epoch,
        /// and the versions published since that the grantor has not yet acked. A version joins
        /// the replica's baseline once the grantor's checkout has it.
        var published: [String: LaneEntry]?
        var publishedEpoch: UInt64?
        var pendingBaseline: [String: PendingBaseline] = [:]
        /// B6 slice 2: an elected standby's lane, staged at the session's final path and adopting
        /// into it (`parkRoot`), with its native file kept where the backend resumes it. Nil:
        /// unstaged (the lane lives at `laneCheckoutPath` and promotion moves it).
        var staging: HydrangeaStandbyStaging?
        var stagedNative: StagedNative?
        /// The staged workspace's generation: moves when the tree is placed afresh or a reset
        /// rewrites it, so a warm backend attached to an older instance is not reused.
        var workspaceGeneration: UInt64 = 0
        /// Something was parked since the last accepted checkpoint. The undo journal does not see
        /// a parked path, so a promotion keeps the tip rather than roll back across it.
        var parkedSinceCheckpoint = false
        /// One lane per worktree: the worktree this session lane carries for its group, and
        /// whether the lane owner's summary named this host (rather than this host's own
        /// "Standby Mac" standing in). Nil group: a lane of the session's own.
        var laneGroup: SessionLaneGroup?
        var elected = false
        /// B9 W2: the commit this host's checkout holds for the session's branch, found when a
        /// mirror's lane opened with no base of its own: what its attach declares as its base.
        var localBase: String?
    }

    /// A staged lane's native resume file at its placement (B6 slice 2): which lane copy, where,
    /// and the exact bytes written there (size, source mtime, SHA-256).
    struct StagedNative: Sendable, Equatable {
        var relativePath: String
        var placement: HydrangeaStagedNativePlacement
        var size: UInt64
        var sourceModified: Date?
        var revision: String
    }

    struct PendingBaseline: Sendable, Equatable {
        var entry: LaneEntry?
        /// The owner's session-lane position when the version was seen: published at or before it.
        var opSeq: UInt64
    }

    private var followed: [LaneSubject: Followed] = [:]
    /// B6 slice 2: staged lanes this host stopped following (demoted, or the owner moved on),
    /// whose tree and state stay at the final path, so nothing local is lost and a re-election
    /// resumes them by cursor. Gone once the session leaves the ledger or a transfer needs the path.
    private var setDownStaged: [SessionID: SetDownLane] = [:]
    /// Sessions whose staged lane made way for an arriving transfer, at the owner generation then:
    /// not staged again at that generation (the arrival's worktree has the path).
    private var stagingYielded: [SessionID: UInt64?] = [:]
    /// What staged lanes parked, newest last (B6 slice 2). Read by tests.
    private(set) var stagedParked: [SessionID: [LaneParked]] = [:]
    /// Every session the ledger offered on the last pass, designating this host or not; nil
    /// until a pass read the ledger.
    private var standbyCandidateSessions: Set<SessionID>?

    struct SetDownLane: Sendable {
        var tree: URL
        var stateRoot: URL
        var repo: String?
    }

    /// Write-back conflicts parked for the leases this owner held (C5 P8).
    private var leaseParked: HydrangeaLeaseParkedEdits
    /// Grantor (C5 P8): the owner's last ack of each write-back lane served here, and since when a
    /// forward lane's frames are held for it (`flushWriteBackBeforeApply`).
    private var writeBackAcks: [LaneSubject: LaneCursor] = [:]
    private var forwardHeldSince: [LaneSubject: Date] = [:]
    /// Owner (C5 P9): since when a write-back lane's frames are held for a causal stamp.
    private var writeBackStampHeldSince: [LaneSubject: Date] = [:]
    /// Grantor (C5 P9): each write-back lane's position after the flush that preceded the forward
    /// frame being applied to a checkout (keyed by the checkout's path): the causal stamp's
    /// write-back half, sent once the frame has landed.
    private var writeBackStampsBeforeApply: [String: [UUID: LaneCursor]] = [:]
    /// Grantor (C5, the lost-write gap, plan §8.17): the paths whose guest version a forward frame
    /// replaced before the owner ever followed the write-back lane. The guest's version stays in the
    /// lane's shadow (its bytes in the op log), withheld from capture, until the owner's first
    /// reset is acked: that reset then carries it, and the owner parks it.
    private var leasePreserved: [LaneSubject: Set<String>] = [:]
    /// The paths the guest changed in an unfollowed write-back lane, withheld from capture only
    /// while a forward frame is being applied to its tree (the frame's receipt settles them).
    private var leaseProvisional: [LaneSubject: Set<String>] = [:]
    /// Leases whose write-back lane was started when their checkout first became ready.
    private var leaseLanesStarted: Set<UUID> = []
    private var cache: LaneChunkCache?
    private var promotions: [SessionID: HydrangeaLanePromotion] = [:]
    private var lastStreamed: Set<SessionID>?
    private var lastStreamedGeneration: UInt64?
    private var lastReady: [HydrangeaStandbyCoverage] = []

    init(environment: HydrangeaNodeLanesEnvironment) {
        self.environment = environment
        serviceStartedAt = environment.clock.now()
        leaseParked = HydrangeaLeaseParkedEdits(
            root: environment.root.appendingPathComponent("lease-parked", isDirectory: true))
    }

    func start() {
        guard loopTask == nil else { return }
        stopped = false
        loopTask = Task { [weak self, clock = environment.clock, interval = environment.tickInterval] in
            // B9 W4: the per-session layout, before anything opens a lane over it.
            await self?.migrateSessionDirectories()
            while !Task.isCancelled {
                await self?.tick()
                do { try await clock.sleep(interval) } catch { return }
            }
        }
        if let tap = environment.transcriptTap {
            let windows = tap.windows()
            tapTask = Task { [weak self, clock = environment.clock] in
                for await _ in windows {
                    // Gather every append in the window, then pump them in one pass.
                    do { try await clock.sleep(HydrangeaLaneTranscriptTap.window) } catch { return }
                    await self?.pumpTapped()
                }
            }
        }
    }

    func stop() async {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        wakeTask?.cancel()
        wakeTask = nil
        tapTask?.cancel()
        tapTask = nil
        environment.transcriptTap?.setWatched([])
        environment.transcriptTap?.finish()
        // Canary 1041: held standby attaches go unanswered; their followers re-attach.
        deferredAttaches.removeAll()
        // Canary 1041: the open reset windows are logged, and the lines land before stop returns.
        flushOpenResetSummaries()
        await laneLogTail?.value
        for (_, stream) in served {
            stream.watch?.cancel()
            stream.flush?.cancel()
        }
        served.removeAll()
        // Queued frames go back to the budget unsent; a closing outbox's end frame with them.
        for key in Array(outboxes.keys) { removeOutbox(key) }
        for subject in Array(followed.keys) {
            if case .projectRoot(let namespace, let writer) = subject {
                await flushRootMarker(namespace, writer: writer)
            }
        }
        // Followed lanes stay on disk with their cursors; the next start resumes them.
        followed.removeAll()
        installedGeneration = nil
        source = nil
        sourceResolved = false
        // A restart logs each condition afresh.
        notServedLogged.removeAll()
        cannotFollowLogged.removeAll()
        forgetWorktreeLanes()
        forgetMirrors()
        if lastStreamed?.isEmpty == false { await environment.setStreamedSessions([]) }
        lastStreamed = nil
    }

    /// One pass: the frame handler, keepalives and scans for served lanes, and the follows. The
    /// timer calls it; a virtual-time test may call it directly.
    func tick() async {
        installedGeneration = await environment.installFrameHandler(installedGeneration)
        await resolveSource()
        await retryDeferredStandbyAttaches()
        await serveTick()
        await followTick()
        await reportLeaseProgress()
        writeRootMarkers()
        await publishStreamed()
        await publishReadiness()
        refreshTapWatch()
    }

    private func resolveSource() async {
        guard !sourceResolved else { return }
        source = await environment.delegate.treeChangeSource()
        sourceResolved = true
    }

    // MARK: - Serving

    private enum Resolution {
        case refused(LaneEndReason)
        case serve(path: String, ownerGeneration: UInt64?, key: HydrangeaLaneKey)
        /// Canary 1041: a standby attach while this process names nobody yet (see
        /// `standbyAttachStartupHold`); answered when a standby is named or the hold runs out.
        case deferred
    }

    /// Canary 1041: how long after this service started a `.standby` attach for a session that
    /// names no standby at all (no "Standby Mac", and the election has not run for it,
    /// `standbyElectionRan`) is held unanswered rather than refused `notDesignated`. A relaunched owner's first elections name nobody until the
    /// peers' presence cards arrive (octopus named atlas 24 s after its mesh started, and its
    /// early refusals cost two lanes their standby for 14 minutes). Two passes of the 2 s
    /// election past that, with margin; well inside the election's own 120 s coverage grace.
    static let standbyAttachStartupHold: TimeInterval = 60
    /// When this service was made: the start of `standbyAttachStartupHold`.
    private var serviceStartedAt: Date?

    /// Canary 1041: standby attaches held by `standbyAttachStartupHold`, by lane and peer, each
    /// re-resolved every tick (`retryDeferredStandbyAttaches`). A newer attach or a stop from the
    /// same peer replaces it.
    private struct DeferredAttach {
        var request: LaneFollowRequest
        var peer: SyncLanePeer
        var sink: @Sendable (LaneFrame) async -> Bool
    }
    private var deferredAttaches: [OutboxKey: DeferredAttach] = [:]

    /// Canary 1041: re-serves every held standby attach; each is answered once a standby is named
    /// (served if it is the peer, refused `notDesignated` if another) or the hold has run out
    /// (refused as before), and held again otherwise.
    private func retryDeferredStandbyAttaches() async {
        guard !deferredAttaches.isEmpty else { return }
        let held = deferredAttaches
        deferredAttaches.removeAll()
        // A peer whose connection dropped abandoned its attach: nothing of it stays queued.
        let connected = await environment.connectedPeerIDs()
        for key in held.keys.sorted(by: { ($0.peer, Self.describe($0.subject)) < ($1.peer, Self.describe($1.subject)) }) {
            // A newer attach or a stop from the peer arrived while this pass awaited.
            guard deferredAttaches[key] == nil, let attach = held[key], connected.contains(key.peer)
            else { continue }
            await serve(attach.request, from: attach.peer, sink: attach.sink)
        }
    }

    /// Canary 1041: the standby attaches held for the start-up hold now. Read by tests.
    var deferredStandbyAttachCount: Int { deferredAttaches.count }

    /// B9 W0: why each owned session was last found not served, so each reason logs once and
    /// again only when it changes. The host's reason (`noteSessionNotServed`) owns the slot; a
    /// refused follower's generic reason fills it only while the host has none, and only the
    /// host clears it (`noteSessionServable`), so the two never flip each other's line.
    private var notServedLogged: [SessionID: String] = [:]

    /// Logs `lanes: session <id> not served: <reason>` once per change of `reason`. The host
    /// calls it (through `HydrangeaNode.noteSessionNotServed`) for the capturable predicate it
    /// owns.
    func noteSessionNotServed(_ sessionID: SessionID, reason: String) async {
        guard notServedLogged[sessionID] != reason else { return }
        notServedLogged[sessionID] = reason
        await logAfterQueued("lanes: session \(sessionID.rawValue) not served: \(reason)")
    }

    /// The session is capturable again: a later loss logs again.
    func noteSessionServable(_ sessionID: SessionID) {
        notServedLogged[sessionID] = nil
    }

    /// A `laneFollow` from `peer` (B5 §4.1). Returns once the follower is attached and its first
    /// frames are queued; they leave through `sink` in order.
    func serve(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        guard !peer.isRelay, !stopped else { return }
        let subject = request.subject
        // Canary 1041: this attach or stop supersedes one held for the start-up hold.
        deferredAttaches[OutboxKey(subject: subject, peer: peer.deviceID)] = nil
        if request.stop {
            if served[subject]?.publisher.followers[peer.deviceID] != nil {
                noteServedEnd(subject, peer: peer.deviceID, cause: "stop-by-follower")
            }
            detach(subject, peer: peer.deviceID)
            return
        }
        let path: String
        let ownerGeneration: UInt64?
        let key: HydrangeaLaneKey
        switch await resolve(request, peer: peer) {
        case .refused(let reason):
            // The host's own reason (terminal, archived, transferring) already names it.
            if case .session(let sessionID) = subject, notServedLogged[sessionID] == nil {
                if reason == .sessionGone {
                    await noteSessionNotServed(
                        sessionID, reason: "not capturable (no controller, terminal, or transferring)")
                } else if reason == .stopped {
                    await noteSessionNotServed(sessionID, reason: "no lane key")
                }
            }
            noteServedEnd(
                subject, peer: peer.deviceID, cause: "refused:\(reason.rawValue):\(request.role.effective.rawValue)",
                refused: true)
            _ = await sink(LaneFrame(subject: subject, epoch: 0, frameSeq: 0, end: LaneEnd(reason: reason)))
            return
        case .deferred:
            let key = OutboxKey(subject: subject, peer: peer.deviceID)
            if allowLaneLog("defer|\(Self.describe(subject))|\(peer.deviceID)", now: environment.clock.now()) {
                logLaneLine(
                    "lanes: \(Self.describe(subject)) attach from \(Self.peerLabel(peer.deviceID)) "
                        + "role=standby held: no standby named yet, answered once one is or "
                        + "\(Int(Self.standbyAttachStartupHold)) s after start")
            }
            deferredAttaches[key] = DeferredAttach(request: request, peer: peer, sink: sink)
            return
        case .serve(let resolvedPath, let generation, let resolvedKey):
            path = resolvedPath
            ownerGeneration = generation
            key = resolvedKey
        }
        if case .session(let sessionID) = subject, served[subject] == nil,
            request.role.effective == .standby || request.role.effective == .mirror
        {
            // One lane per worktree: the lane of the session this one takes the worktree over
            // from carries on under it, ring and all, so the standby resumes from its cursor,
            // also when a mirror (B9) attaches before it.
            await adoptWorktreeLane(sessionID, path: path, ownerGeneration: ownerGeneration, key: key)
        }
        if let existing = served[subject],
            existing.path != path || existing.publisher.ownerGeneration != ownerGeneration
                || existing.publisher.sealer.keyGeneration != key.generation
        {
            // The worktree moved, the generation changed or the key rotated: a new epoch. The
            // other followers (a standby, when a mirror's attach saw it first) are ended as
            // `serveTick` would end them, not left to stall on a stream that is gone.
            let reason: LaneEndReason = existing.path != path
                ? .sessionGone
                : existing.publisher.ownerGeneration != ownerGeneration ? .ownerChanged : .stopped
            for other in existing.publisher.followers.keys.sorted() where other != peer.deviceID {
                endFollower(subject, peer: other, reason: reason)
            }
            tearDown(subject)
        }
        if served[subject] != nil {
            // Back within the grace: take in whatever changed since, so a replay reaches the tip.
            // With a watcher that is what it collected meanwhile (nil after a rescan: the whole
            // tree); only without one does every re-attach list the whole tree.
            served[subject]?.idleSince = nil
            await flushNow(subject, scope: source == nil ? nil : takePending(subject))
        }
        if served[subject] == nil {
            await startServing(subject, path: path, ownerGeneration: ownerGeneration, key: key)
        }
        guard served[subject] != nil else { return }
        let mirror = request.role.effective == .mirror
        // A re-attach supersedes the follower's outbox: what it still held is dropped and its
        // bytes released, and the replay runs through the catch-up under admission instead.
        openOutbox(subject, peer: peer.deviceID, sink: sink, mirror: mirror)
        let peerID = peer.deviceID
        if mirror, served[subject]?.publisher.followers[peerID] == nil { stats.mirrorsServed += 1 }
        // A cold attach (listing and chunk fill) takes one of the peer's first-reset slots, or
        // waits for one; a replayable cursor does not count, nor does a follower that declared
        // the tree the lane holds (B9 W2: its reset is one small frame and no chunk fill; a
        // standby's native file may still go out again after it, paced by `pumpSession`).
        let resetReason = served[subject].flatMap { stream in
            stream.publisher.attachSeedsFromTree(request)
                ? nil : stream.publisher.attachResetReason(for: request)
        }
        let admittedResets = noteAttach(
            subject, peer: peerID, reason: resetReason, role: request.role.effective)
        if let stream = served[subject] {
            // What this attach costs, read before the publisher takes it: a cursor its ring
            // replays resumes, anything else resets and says why.
            noteServedAttach(
                subject, peer: peerID, role: request.role.effective,
                outcome: stream.publisher.attachResetReason(for: request).map { "reset:\($0.rawValue)" }
                    ?? "resume",
                epoch: stream.publisher.cursor.epoch)
        }
        if let made = produce(subject, { publisher, admit, now in
            publisher.attach(peer: peerID, request: request, now: now, admit: admit)
        }) {
            enqueue(subject, peer: peerID, made.frames, made.gate)
            settleAdmissions(subject, made.gate)
        }
        // Lanes the attach's own bookkeeping gave a slot start now, in slot order.
        startFirstResets(admittedResets.filter { $0 != subject }, peer: peerID)
        if case .session(let sessionID) = subject {
            noteResets(subject)
            await pumpSession(sessionID)
        }
        refreshTapWatch()
    }

    /// Starts capturing `subject` from the tree at `path`, with no follower yet.
    private func startServing(
        _ subject: LaneSubject, path: String, ownerGeneration: UInt64?, key: HydrangeaLaneKey
    ) async {
        await resolveSource()
        // A root with an edit parked (D14): the disk holds what the lane must not carry, and the
        // locks that parked it were lost with the process. Read them back first, so the seed
        // keeps the lane's version of each parked path instead of the edit.
        var retaining: [String: LaneEntry?] = [:]
        if case .projectRoot(let namespace, _) = subject,
            let locks = await implicitLocks(for: namespace)
        {
            retaining = await locks.restoredParked()
            if let problem = await locks.restoreProblem {
                await environment.log("lanes: \(Self.describe(subject)) parked edits: \(problem)")
            }
            if !retaining.isEmpty {
                await environment.log(
                    "lanes: \(Self.describe(subject)) keeps \(retaining.count) parked edit(s) out of its seed")
            }
        }
        let seedTask = HydrangeaActiveTasks.shared.begin("lane-seed \(Self.outboxLaneLabel(subject))")
        defer { HydrangeaActiveTasks.shared.end(seedTask) }
        let excluded = await rootWatchExclusions(subject, root: path)
        let listing = await LaneCapturer.list(root: path)
        if served[subject] == nil, !stopped {
            guard let local = environment.localDeviceID() else { return }
            var publisher = LanePublisher(
                subject: subject, writerDeviceID: local, ownerGeneration: ownerGeneration,
                sealer: LaneSealer(key: key), capturer: LaneCapturer(root: path, key: key),
                log: LaneOpLog(
                    epoch: nextEpoch(), maxOps: environment.ringOps,
                    maxChunkBytes: environment.ringBytes))
            // A degraded listing would reset every follower to a tree missing what it missed.
            if case .refused(let reason) = publisher.seed(listing, retaining: retaining) {
                await environment.log("lanes: not serving \(Self.describe(subject)) from \(path): seed refused (\(reason))")
                return
            }
            publisher.sharedChunks = followerChunks
            served[subject] = Served(
                publisher: publisher, path: path, lastScan: environment.clock.now(),
                lastValidated: environment.clock.now(), excludedPrefixes: excluded)
            startWatch(subject, path: path)
            await environment.log("lanes: serving \(Self.describe(subject)) from \(path)")
        }
    }

    private func resolve(_ request: LaneFollowRequest, peer: SyncLanePeer) async -> Resolution {
        let projectUUID: UUID
        let path: String
        var ownerGeneration: UInt64?
        switch request.subject {
        case .session(let sessionID):
            guard peer.grantedScope >= .control else { return .refused(.notDesignated) }
            // B9 W3, settled mirroring: a finished, unarchived session has no `sessionWorktree`
            // (a standby is not served a finished chat), but a mirror follower is served it, once:
            // the host answers `mirrorWorktree`, and the follower detaches after its first reset.
            var found = await environment.delegate.sessionWorktree(sessionID)
            if found == nil, request.role.effective == .mirror {
                found = await environment.delegate.mirrorWorktree(sessionID)
            }
            guard let worktree = found else {
                return .refused(.sessionGone)
            }
            if let expected = request.ownerGeneration, let current = worktree.ownerGeneration,
                expected != current
            {
                return .refused(.ownerChanged)
            }
            let role = request.role.effective
            var authorized = false
            if role == .standby, let why = Self.sharedLaneRefusal(sessionID, worktree) {
                // One lane per worktree: a session sharing another's worktree is followed through
                // that session's lane, and one in a project root or the trunk has none. The
                // host's own reason (opted out, archived) keeps its slot.
                if notServedLogged[sessionID].map(Self.isSharedLaneNote) ?? true {
                    await noteSessionNotServed(sessionID, reason: why)
                }
                return .refused(.notDesignated)
            }
            if role == .standby {
                let designated: String?
                if let named = worktree.standbyDeviceID {
                    designated = named
                } else {
                    designated = await environment.standbyDeviceID()
                }
                // Canary 1041: nobody named yet, so soon after start that the election has not
                // had the peers' cards to name one: held, not refused (`standbyAttachStartupHold`).
                // Named, it is answered as before, a peer the election did not name refused.
                if designated == nil, !environment.standbyElectionRan(sessionID),
                    let started = serviceStartedAt,
                    environment.clock.now().timeIntervalSince(started) < Self.standbyAttachStartupHold
                {
                    return .deferred
                }
                authorized = designated == peer.deviceID
            } else if role == .lease {
                // The devices this node borrowed from for the session (the stamps on its
                // summary), and whatever else the host names as holding a lease on it.
                authorized = environment.leaseGrantorIDs(sessionID).contains(peer.deviceID)
                if !authorized {
                    authorized = await environment.delegate.laneLeaseHolders(sessionID)
                        .contains(peer.deviceID)
                }
            } else if role == .mirror {
                // B9: the worktree's lane owner serves a paired Mac holding the project and its
                // key, while mirrors are on here and the caps hold (`mirrorRefusal`).
                if let refusal = await mirrorRefusal(sessionID, worktree, peer: peer.deviceID) {
                    return .refused(refusal)
                }
                authorized = true
            }
            guard authorized else { return .refused(.notDesignated) }
            projectUUID = worktree.projectUUID
            path = worktree.path
            ownerGeneration = worktree.ownerGeneration
        case .projectRoot(let uuid, let writer):
            guard writer == environment.localDeviceID(),
                let project = await environment.delegate.convergenceProjects()
                    .first(where: { $0.projectUUID == uuid })
            else { return .refused(.notDesignated) }
            projectUUID = uuid
            path = project.rootPath
        case .lease(let leaseID):
            // A leased workspace's write-back (C5): the grantor serves the tree its guest writes,
            // to the lease's borrower alone.
            guard peer.grantedScope >= .control,
                let grant = await leaseGrant(leaseID), grant.borrowerDeviceID == peer.deviceID
            else { return .refused(.notDesignated) }
            if let expected = request.ownerGeneration, let current = grant.ownerGeneration,
                expected != current
            {
                return .refused(.ownerChanged)
            }
            // The tree is the checkout of the owner's session lane. Until its first reset has
            // finished it holds a partial copy, which a follower must not take for the baseline.
            guard let tree = leaseCheckoutTree(grant.sessionID) else { return .refused(.stopped) }
            projectUUID = grant.projectUUID
            path = tree.path
            ownerGeneration = grant.ownerGeneration
        }
        guard let key = await environment.laneKey(projectUUID, nil) else { return .refused(.stopped) }
        return .serve(path: path, ownerGeneration: ownerGeneration, key: key)
    }

    // MARK: - Leases (C5)

    /// The follows the lease roles ask for. A grantor follows the owner's session lane as
    /// `.lease`, unless it already follows that lane as the session's standby (which carries
    /// everything a lease does, and whose checkout the lease then shares). An owner follows the
    /// write-back lane of each lease it holds, into the session's own worktree.
    private func addLeaseFollows(
        to desired: inout [LaneSubject: Desired], projects: [HydrangeaConvergenceProject]
    ) async {
        guard let port = environment.leaseLanes else { return }
        let live = await port.grants()
        // A fenced lease's guest stays warm for adoption (C5 P9): its forward follow, and with it
        // the checkout the guest mounts, stays too, until the adopting lease re-points it.
        let warm = await port.warm()
        for grant in live + warm {
            let subject = LaneSubject.session(sessionID: grant.sessionID)
            guard desired[subject] == nil else { continue }
            if live.contains(grant) {
                // An adopted lease follows its new owner: the existing checkout is reset in
                // place from the new owner's lane, never rebuilt (the guest's mount stays valid).
                await retargetLeaseFollow(
                    session: grant.sessionID, owner: grant.borrowerDeviceID,
                    generation: grant.ownerGeneration)
            }
            desired[subject] = Desired(
                owner: grant.borrowerDeviceID, projectUUID: grant.projectUUID,
                ownerGeneration: grant.ownerGeneration,
                repo: projects.first { $0.namespaces.contains(grant.projectUUID) }?.rootPath,
                role: .lease)
        }
        for borrow in await port.borrowed() {
            guard let worktree = await environment.delegate.sessionWorktree(borrow.sessionID)
            else { continue }
            desired[.lease(leaseID: borrow.leaseID)] = Desired(
                owner: borrow.grantorDeviceID, projectUUID: worktree.projectUUID,
                ownerGeneration: borrow.ownerGeneration,
                tree: URL(fileURLWithPath: worktree.path), role: .follower,
                writeBackSession: borrow.sessionID)
        }
    }

    /// Adoption (C5 P9): a lease granted to a new owner (or the same one at a newer generation)
    /// over a fenced lease's warm guest re-points the session's `.lease` follow in place. The
    /// checkout directory is kept, since the guest mounts it; the replica forgets its cursor so
    /// the next attach resets the tree to the new owner's lane (the promoted worktree), which
    /// discards whatever the interrupted step left in it. Until that reset completes the
    /// checkout reports no cursor, so a command waits at the exec barrier.
    func retargetLeaseFollow(session: SessionID, owner: String, generation: UInt64?) async {
        let subject = LaneSubject.session(sessionID: session)
        guard let seen = followed[subject], seen.role == .lease, !seen.frozen, !seen.promoted,
            seen.owner != owner || seen.ownerGeneration != generation,
            let key = await environment.laneKey(seen.projectUUID, nil)
        else { return }
        // The tree holds whatever the guest wrote since the lane last applied: the reset must
        // remove what the new owner's lane lacks, so the replica's baseline is the tree as it is.
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): a folder reached through a link is never listed (git would run in it,
        // its files read by path): no baseline is taken; the lane's own gate blocks it meanwhile.
        let listedFolder = seen.replica.folder
        if let refusal = listedFolder.refusal {
            await noteFolderLeftAlone(listedFolder, refusal, doing: "the listing", project: seen.projectUUID)
            return
        }
        clearFolderLeftAlone(listedFolder, doing: "the listing")
        // h3-sdk-fix-5-q1 (review sdk-2, B-2): read through the folder's walk; discarded (no baseline, as for a degraded
        // listing) when the folder changed while it was listed.
        let seeded = await seedFolder(listedFolder, key: key, doing: "the listing")
        guard let follow = followed[subject], follow.role == .lease, !follow.frozen,
            !follow.promoted, follow.owner != owner || follow.ownerGeneration != generation
        else { return }
        // A degraded listing is no baseline: the replica keeps the one it has.
        if let seeded, case .seeded = seeded.outcome {
            follow.replica.adoptBaseline(seeded.capturer.entries.mapValues { $0 as LaneEntry? }, replacing: true)
        }
        followed[subject]?.owner = owner
        followed[subject]?.ownerGeneration = generation
        follow.replica.setOwnerGeneration(generation)
        follow.replica.dropCursor()
        followed[subject]?.attached = false
        followed[subject]?.endedAt = nil
        followed[subject]?.lastFrameAt = environment.clock.now()
        followed[subject]?.lastResetAttach = nil
        forwardHeldSince[subject] = nil
    }

    /// Whether the owner may take its first reset of a write-back lane. A reset makes the
    /// session's worktree equal to the grantor's checkout, so it waits until the grantor has
    /// applied the whole of the owner's lane: then the two differ by the guest's writes alone.
    private func writeBackAttachReady(_ follow: Followed) -> Bool {
        guard let session = follow.writeBackSession,
            let stream = served[.session(sessionID: session)],
            let peer = stream.publisher.followers[follow.owner]
        else { return false }
        return peer.resetOpSeq == nil && peer.ackedOpSeq >= stream.publisher.cursor.opSeq
    }

    /// Reports lane progress to the lease roles: the grantor's checkouts (the exec barrier) and
    /// the owner's applied write-back lanes (the write-back fence). Every tick as well as every
    /// frame, since an exit can arrive after the lane it waits for has been applied for a while.
    private func reportLeaseProgress() async {
        guard let port = environment.leaseLanes else { return }
        let grants = await port.grants()
        let granted = Set(grants.map(\.sessionID))
        maintainGuestWritePreservation()
        for (subject, follow) in followed where !follow.frozen && follow.replica.cursor != nil
            && !follow.replica.isResetting
        {
            guard let opSeq = follow.replica.cursor?.opSeq else { continue }
            switch subject {
            case .session(let session) where granted.contains(session):
                // The write-back lane is served from the moment the checkout is ready, before any
                // command can write in it: the guest's writes are then ops in the lane's log, and a
                // forward frame that would replace one finds it captured (§8.17).
                for grant in grants where grant.sessionID == session
                    && !leaseLanesStarted.contains(grant.leaseID)
                {
                    leaseLanesStarted.insert(grant.leaseID)
                    _ = await startLeaseWriteBackLane(grant.leaseID)
                }
                // The standby's lane is the lease's checkout when this host is both.
                await port.laneApplied(session, opSeq)
                if follow.role != .lease {
                    await stampForwardApplied(session, follow: follow, port: port)
                }
            case .lease(let leaseID):
                await port.writeBackApplied(leaseID, opSeq)
            default:
                break
            }
        }
    }

    private func leaseGrant(_ leaseID: UUID) async -> HydrangeaLeaseLaneGrant? {
        await environment.leaseLanes?.grants().first { $0.leaseID == leaseID }
    }

    /// The checkout this node keeps of a session's lane for a lease it grants, once its first
    /// reset completed: the tree the guest mounts and the write-back lane is captured from.
    func leaseCheckoutTree(_ session: SessionID) -> URL? {
        // A mirror (B9) is no checkout a lease or a warm backend may use.
        guard let follow = followed[.session(sessionID: session)], !follow.frozen, !follow.promoted,
            follow.role != .mirror, follow.replica.cursor != nil, !follow.replica.isResetting
        else { return nil }
        return follow.replica.treeRoot
    }

    /// How far the grantor's checkout of `session` has applied the owner's lane; nil while it has
    /// none (no follow, or a reset in progress), which holds a command at the exec barrier.
    func leaseCheckoutApplied(_ session: SessionID) -> UInt64? {
        guard leaseCheckoutTree(session) != nil else { return nil }
        return followed[.session(sessionID: session)]?.replica.cursor?.opSeq
    }

    /// The write-back fence of a finished command (C5 §1.5): everything the guest wrote into the
    /// checkout is captured and published on the lease's reverse lane, and the lane's position
    /// after it is what the owner must have applied before the command's exit is reported. Nil
    /// when the lane has nothing to wait for (no lane, or no change ever).
    func leaseWriteBackFence(_ leaseID: UUID) async -> UInt64? {
        let subject = LaneSubject.lease(leaseID: leaseID)
        // The owner has not followed yet, or let the lane lapse: capture from here, so the fence
        // has a position and the owner's first follow resets to it.
        guard await startLeaseWriteBackLane(leaseID) else { return nil }
        await flushNow(subject, scope: takePending(subject))
        await flushNow(subject, scope: nil)
        guard let opSeq = served[subject]?.publisher.cursor.opSeq, opSeq > 0 else { return nil }
        return opSeq
    }

    /// Serves a lease's write-back lane if it is not yet: a capture of the checkout from here.
    private func startLeaseWriteBackLane(_ leaseID: UUID) async -> Bool {
        let subject = LaneSubject.lease(leaseID: leaseID)
        if served[subject] != nil { return true }
        guard let grant = await leaseGrant(leaseID), let tree = leaseCheckoutTree(grant.sessionID),
            let key = await environment.laneKey(grant.projectUUID, nil)
        else { return false }
        await startServing(
            subject, path: tree.path, ownerGeneration: grant.ownerGeneration, key: key)
        return served[subject] != nil
    }

    /// A checkout of a session's lane as one consistent reading (C5 P8's prepared seam, and B6's
    /// prepared-lane query): the tree, the cursor it has applied, and the owner and generation it
    /// follows, all from the same instant. Nil under the same conditions as `leaseCheckoutTree`.
    struct PreparedCheckout: Sendable, Equatable {
        var tree: URL
        var cursor: LaneCursor
        var ownerDeviceID: String
        var ownerGeneration: UInt64?
        var role: LaneFollowRole
        /// B6 slice 2: the staged workspace's generation; nil for a lane not staged at the final
        /// path (a lease checkout, or a standby lane promotion would move).
        var workspaceGeneration: UInt64? = nil
        /// The native file staged where the backend resumes it, when it is there whole: with it,
        /// the checkout is material a warm backend can attach to.
        var native: StagedNative? = nil
    }

    func preparedCheckout(_ session: SessionID) -> PreparedCheckout? {
        guard let tree = leaseCheckoutTree(session),
            let follow = followed[.session(sessionID: session)], let cursor = follow.replica.cursor
        else { return nil }
        return PreparedCheckout(
            tree: tree, cursor: cursor, ownerDeviceID: follow.owner,
            ownerGeneration: follow.ownerGeneration, role: follow.role,
            workspaceGeneration: follow.staging == nil ? nil : follow.workspaceGeneration,
            native: stagedNativeIfWhole(follow))
    }

    // MARK: - Write-back adoption and parking (C5 P8)

    /// Takes a write-back lane's baseline before an attach that will reset it: the owner's own
    /// published state, which is what the grantor's checkout holds of the owner's (the attach waits
    /// for the grantor to be caught up). The reset is then adopted three ways: a path the guest
    /// did not change is not written, an owner change the guest did not touch stays, and a path
    /// both changed is parked. No capture first: an owner edit not yet published is exactly what
    /// differs from the baseline, and must be kept. False when the grantor is not caught up.
    ///
    /// An owner edit the grantor's causal stamps do not vouch for (§8.17) is left out of the
    /// baseline, as a version that matches nothing, until the reset has been applied: the guest may
    /// have written the path before it saw the edit and the grantor kept that version for this
    /// reset to carry, so the reset must find the owner's version and the guest's both unlike the
    /// baseline and park the guest's, not apply it over the edit.
    private func seedWriteBackBaseline(_ subject: LaneSubject) async -> Bool {
        guard case .lease(let leaseID) = subject, let session = followed[subject]?.writeBackSession
        else { return false }
        let sessionSubject = LaneSubject.session(sessionID: session)
        guard let before = followed[subject], before.replica.cursor == nil,
            before.replica.options.parkRoot != nil, writeBackAttachReady(before),
            let ready = served[sessionSubject]
        else { return false }
        // What the grantor's stamps say about each path's newest published op (asked before the
        // baseline is read, so nothing suspends between reading it and setting it).
        let epoch = ready.publisher.cursor.epoch
        var newest: [String: UInt64] = [:]
        var covers: [UInt64: HydrangeaLeaseCausalCover] = [:]
        if let port = environment.leaseLanes, let records = ready.publisher.log.records(after: 0),
            await port.writeBackCover(leaseID, LaneCursor(epoch: epoch, opSeq: 0)) != .unstamped
        {
            for record in records { for path in record.op.paths { newest[path] = record.opSeq } }
            for opSeq in Set(newest.values) {
                covers[opSeq] = await port.writeBackCover(
                    leaseID, LaneCursor(epoch: epoch, opSeq: opSeq))
            }
        }
        guard let follow = followed[subject], follow.replica.cursor == nil,
            follow.replica.options.parkRoot != nil, writeBackAttachReady(follow),
            let stream = served[sessionSubject], stream.publisher.cursor.epoch == epoch
        else { return false }
        let now = environment.clock.now()
        if covers.values.contains(.awaiting),
            now.timeIntervalSince(writeBackStampHeldSince[subject] ?? now)
                < Self.writeBackStampHoldLimit
        {
            // A stamp still on the lease channel (its events ride the mux's flush ticks).
            if writeBackStampHeldSince[subject] == nil { writeBackStampHeldSince[subject] = now }
            return false
        }
        writeBackStampHeldSince[subject] = nil
        let published = stream.publisher.capturer.entries
        var baseline = published.mapValues { $0 as LaneEntry? }
        var pending: [String: PendingBaseline] = [:]
        for (path, opSeq) in newest {
            switch covers[opSeq] ?? .awaiting {
            case .unstamped: continue
            case .requires(let needed) where needed.opSeq == 0: continue
            case .requires, .awaiting: break
            }
            baseline[path] = Self.unvouchedBaseline
            pending[path] = PendingBaseline(entry: published[path], opSeq: opSeq)
        }
        follow.replica.adoptBaseline(baseline, replacing: true)
        followed[subject]?.published = published
        followed[subject]?.publishedEpoch = epoch
        followed[subject]?.pendingBaseline = pending
        return true
    }

    /// A baseline entry no version of a path is equal to: the owner's edit to the path is not yet
    /// vouched for by the grantor's stamps.
    private static let unvouchedBaseline = LaneEntry(
        kind: .file, size: 0, digest: "unvouched-owner-edit", chunks: [])

    /// Moves a write-back lane's baseline with the owner's own edits: a version the owner published
    /// joins it once the grantor acked the session-lane op that carried it (its checkout has it,
    /// so a later guest write to the path is based on it and applies). Until then a guest write to
    /// that path is concurrent with the owner's and is parked.
    ///
    /// The grantor's ack alone is not trusted when the grantor stamps (C5 P9): its frames and its
    /// acks travel on different connections and can arrive in either order, so an ack proves
    /// nothing about the write-back frames behind it. The owner's edit joins the baseline only
    /// once the grantor's causal stamp for it says the guest's earlier writes are at or below a
    /// write-back position, and this owner has applied (or parked) the lane through it.
    ///
    /// Returns true while an edit the grantor has acked is waiting only for its stamp: the lease
    /// channel's events are batched by the live-view mux, so a stamp can trail the lane frame of a
    /// guest write that was based on the edit. A frame that arrives in that window is held for
    /// the stamp (briefly), rather than parked as if the guest had not seen the edit.
    @discardableResult
    private func refreshWriteBackBaseline(_ subject: LaneSubject) async -> Bool {
        guard case .lease(let leaseID) = subject, let snapshot = followed[subject],
            snapshot.replica.options.parkRoot != nil, snapshot.published != nil,
            let session = snapshot.writeBackSession,
            let epoch = served[.session(sessionID: session)]?.publisher.cursor.epoch
        else { return false }
        var covers: [UInt64: HydrangeaLeaseCausalCover] = [:]
        var stamped = false
        if let port = environment.leaseLanes,
            await port.writeBackCover(leaseID, LaneCursor(epoch: epoch, opSeq: 0)) != .unstamped
        {
            stamped = true
            for opSeq in Set(snapshot.pendingBaseline.values.map(\.opSeq)) {
                covers[opSeq] = await port.writeBackCover(
                    leaseID, LaneCursor(epoch: epoch, opSeq: opSeq))
            }
        }
        return refreshWriteBackBaselineNow(subject, stamped: stamped, covers: covers)
    }

    /// How long a write-back frame is held for a stamp that has not arrived before it is applied
    /// as it stands (a stamp that never comes parks, which is safe, rather than wedging the lane).
    static let writeBackStampHoldLimit: TimeInterval = 3

    /// Whether the owner has applied the write-back lane as far as a stamp requires.
    private func writeBackCovered(_ cover: HydrangeaLeaseCausalCover?, _ follow: Followed) -> Bool {
        switch cover {
        case .none, .awaiting?: return false
        case .unstamped?: return true
        case .requires(let needed)?:
            guard let have = follow.replica.cursor else { return false }
            return have.epoch != needed.epoch || have.opSeq >= needed.opSeq
        }
    }

    private func refreshWriteBackBaselineNow(
        _ subject: LaneSubject, stamped: Bool, covers: [UInt64: HydrangeaLeaseCausalCover]
    ) -> Bool {
        guard case .lease = subject, let follow = followed[subject],
            follow.replica.options.parkRoot != nil, var published = follow.published,
            let session = follow.writeBackSession,
            let stream = served[.session(sessionID: session)]
        else { return false }
        var awaitingStamp = false
        let cursor = stream.publisher.cursor
        var pending = follow.pendingBaseline
        if follow.publishedEpoch != cursor.epoch {
            // The owner's lane started over: its op numbers did too.
            published = [:]
            pending = pending.mapValues { PendingBaseline(entry: $0.entry, opSeq: cursor.opSeq) }
        }
        let current = stream.publisher.capturer.entries
        for (path, entry) in current where published[path] != entry {
            pending[path] = PendingBaseline(entry: entry, opSeq: cursor.opSeq)
        }
        for path in published.keys where current[path] == nil {
            pending[path] = PendingBaseline(entry: nil, opSeq: cursor.opSeq)
        }
        var ready: [String: LaneEntry?] = [:]
        if let peer = stream.publisher.followers[follow.owner], peer.resetOpSeq == nil {
            for (path, item) in pending where item.opSeq <= peer.ackedOpSeq {
                if stamped, !writeBackCovered(covers[item.opSeq], follow) {
                    if covers[item.opSeq] == .awaiting { awaitingStamp = true }
                    continue
                }
                ready[path] = item.entry
                pending[path] = nil
            }
        }
        follow.replica.adoptBaseline(ready)
        followed[subject]?.published = current
        followed[subject]?.publishedEpoch = cursor.epoch
        followed[subject]?.pendingBaseline = pending
        return awaitingStamp
    }

    /// Grantor: before the owner's ops land in a lease checkout, what the guest wrote there goes out
    /// on the lease's write-back lane and is handed off before the frame is applied (and acked).
    /// The owner then sees a guest write an owner op is about to replace before it learns that the
    /// checkout took its own version, and parks the write instead of applying it later over its
    /// own; and a guest write is never lost unseen under an owner op.
    ///
    /// Returns false while the owner, which has followed a write-back lane of this tree in its
    /// current epoch, has not yet acked all of it (it is re-attaching after a partition): the
    /// caller then holds the forward frame, so the owner gets the guest's writes before it can see
    /// the forward ack that would make them look based on its own version.
    ///
    /// Each lane's position after the flush is recorded under the tree, for the causal stamp
    /// (`noteLeaseApplied`) the grantor sends once the forward frame has landed. A write-back lane
    /// is served from the moment its checkout is ready (`reportLeaseProgress`), so the guest's writes
    /// are always in its log here; for a lane the owner has never followed, the paths the guest
    /// changed are also withheld from capture until the frame has landed (§8.17).
    private func flushWriteBackBeforeApply(_ tree: URL) async -> Bool {
        let path = tree.path
        let lanes = served.compactMap { subject, stream -> LaneSubject? in
            guard case .lease = subject, stream.path == path else { return nil }
            return subject
        }
        var ownerHasAll = true
        var stamped: [UUID: LaneCursor] = [:]
        for subject in lanes {
            leaseProvisional[subject] = nil
            _ = takePending(subject)
            await flushNow(subject, scope: nil)
            await waitForOutboxes(subject)
            if case .lease(let leaseID) = subject, let cursor = served[subject]?.publisher.cursor {
                stamped[leaseID] = cursor
            }
            // No follower has ever taken this lane (§8.17): what the guest wrote is now in its log,
            // but the owner's first follow is a reset to the lane's state, so a guest version the
            // frame is about to replace is kept in the shadow (withheld) until the frame has landed
            // and `settleGuestWritePreservation` decides which it replaced.
            let atRisk = unfollowedGuestPaths(subject)
            leaseProvisional[subject] = atRisk.isEmpty ? nil : atRisk
            guard let cursor = served[subject]?.publisher.cursor, let acked = writeBackAcks[subject],
                acked.epoch == cursor.epoch
            else { continue }
            if acked.opSeq < cursor.opSeq { ownerHasAll = false }
        }
        writeBackStampsBeforeApply[path] = stamped
        return ownerHasAll
    }

    /// How long a forward frame may be held for the owner's write-back acks before it is applied
    /// anyway (the exec barrier's own deadline): a write-back follower that never comes back must
    /// not wedge the checkout.
    static let writeBackHoldLimit: TimeInterval = 5

    // MARK: - Guest-write preservation (C5, plan §8.17)

    /// The paths the guest changed in `subject`'s write-back lane when no owner follower has ever
    /// taken it: every path with an op in its log (the lane is served from before the first
    /// command, so the log holds all the guest wrote). Empty once the owner follows (the ordinary
    /// P8/P9 hand-off covers it then), or when the ring no longer reaches back to the start.
    private func unfollowedGuestPaths(_ subject: LaneSubject) -> Set<String> {
        guard case .lease = subject, let stream = served[subject], stream.publisher.isEmpty,
            writeBackAcks[subject] == nil, let records = stream.publisher.log.records(after: 0)
        else { return [] }
        return Set(records.flatMap { $0.op.paths })
    }

    /// A forward frame has landed in `tree` (or was held): of the paths withheld for it, the ones it
    /// replaced with a version other than the guest's stay preserved (the shadow keeps the guest's
    /// version and the lane withholds the path); the rest are captured again.
    private func settleGuestWritePreservation(_ tree: URL, touched: [String: String?]?) {
        for subject in Array(leaseProvisional.keys) {
            guard let stream = served[subject], stream.path == tree.path else { continue }
            let candidates = leaseProvisional.removeValue(forKey: subject) ?? []
            guard let touched else { continue }
            let shadow = stream.publisher.capturer.entries
            var kept = leasePreserved[subject] ?? []
            for path in candidates {
                guard let landed = touched[path] else { continue }
                if shadow[path]?.digest != landed { kept.insert(path) }
            }
            leasePreserved[subject] = kept.isEmpty ? nil : kept
        }
    }

    /// Per tick: a preserved path is released once the owner's reset of the lane is acked (it then
    /// holds the guest's version), dropped with its lane, and dropped when the guest's bytes are no
    /// longer held to serve (an owner could not finish a reset that names them).
    private func maintainGuestWritePreservation() {
        for subject in Array(leasePreserved.keys) {
            guard let stream = served[subject] else {
                leasePreserved[subject] = nil
                continue
            }
            if stream.publisher.followers.values.contains(where: { $0.resetOpSeq == nil }) {
                leasePreserved[subject] = nil
                continue
            }
            let shadow = stream.publisher.capturer.entries
            let held = (leasePreserved[subject] ?? []).filter { path in
                (shadow[path]?.chunks ?? []).allSatisfy {
                    stream.publisher.log.chunk($0) != nil
                        || stream.publisher.capturer.chunkBytes($0) != nil
                }
            }
            leasePreserved[subject] = held.isEmpty ? nil : held
        }
    }

    /// What is kept for a write-back lane now. Read by tests.
    func preservedGuestPaths(_ leaseID: UUID) -> Set<String> {
        leasePreserved[.lease(leaseID: leaseID)] ?? []
    }

    /// Records what a write-back frame parked, with its provenance, before the frame is acked.
    private func recordLeaseParked(_ subject: LaneSubject, _ parked: [LaneParked]) async {
        guard case .lease(let leaseID) = subject, !parked.isEmpty, let follow = followed[subject],
            let session = follow.writeBackSession
        else { return }
        leaseParked.add(
            parked, leaseID: leaseID, grantorDeviceID: follow.owner, sessionID: session,
            namespace: follow.projectUUID, ownerGeneration: follow.ownerGeneration,
            at: environment.clock.now())
        stats.leaseParked += parked.count
        await environment.log(
            "lanes: \(Self.describe(subject)) parked the guest's version of "
                + parked.map(\.path).joined(separator: ", ") + " (the owner's stays)")
    }

    /// The write-back conflicts parked here, oldest first; they outlive their lease.
    func leaseParkedEdits() -> [HydrangeaLeaseParkedEdits.Record] { leaseParked.all() }

    /// Where a parked guest version was set aside, when its copy is there.
    func leaseParkedAside(_ record: HydrangeaLeaseParkedEdits.Record) -> URL? {
        leaseParked.asideURL(record)
    }

    /// Drops the parked guest versions of `path`; the owner's version stays. False when none.
    func discardLeaseParkedEdit(_ namespace: UUID, path: String) -> Bool {
        leaseParked.discard(namespace: namespace, path: path)
    }

    /// A follower's ack: its cursor and any chunks its cache lacks.
    func receiveAck(_ ack: LaneAck, from peer: SyncLanePeer) {
        guard !peer.isRelay else { return }
        if case .lease = ack.subject, served[ack.subject] != nil {
            writeBackAcks[ack.subject] = LaneCursor(epoch: ack.epoch, opSeq: ack.appliedOpSeq)
        }
        let peerID = peer.deviceID
        // An ack is also what moves a parked follower on: the catch-up runs under admission.
        guard let made = produce(ack.subject, { publisher, admit, now in
            publisher.receive(ack, from: peerID, now: now, admit: admit)
        }) else { return }
        enqueue(ack.subject, peer: peerID, made.frames, made.gate)
        settleAdmissions(ack.subject, made.gate)
        if !ack.missingChunks.isEmpty {
            logMissingChunks(ack.subject, peer: peerID, ids: ack.missingChunks)
        }
        // The ack may be the one that finishes this lane's first reset and frees a slot.
        settleFirstResets(peer: peerID)
    }

    /// A durable step on a session this host owns (B5 §3.5): every pending change goes out
    /// first (files, native bytes, transcript), then one fence frame per follower. With no
    /// checkpoint and no cut, the fence is the turn boundary. With no `transcriptSeq`, the fence
    /// names the last transcript event already sent.
    func noteStepCheckpoint(
        _ sessionID: SessionID, stepIndex: Int?, transcriptSeq: UInt64?,
        checkpoint: AgentStepCheckpoint?, nativeCut: NativeCut?
    ) async {
        let subject = LaneSubject.session(sessionID: sessionID)
        guard served[subject] != nil else { return }
        // The watcher's paths are hashed; the whole-tree scan then catches anything it missed.
        await flushNow(subject, scope: takePending(subject))
        await flushNow(subject, scope: nil)
        let sentSeq = await pumpSession(sessionID)
        // A follower that is not caught up (or not admitted) is owed the fence at its cut.
        guard let made = produce(subject, { publisher, admit, now in
            publisher.fence(
                stepIndex: stepIndex, transcriptSeq: transcriptSeq ?? sentSeq,
                checkpoint: checkpoint, nativeCut: nativeCut, now: now, admit: admit)
        }) else { return }
        deliver(subject, made.frames, made.gate)
        settleAdmissions(subject, made.gate)
    }

    // Back-pressure pacing (the 2026-10-22 backlog-shed loop). A follower's connection holds its
    // lane frames while that connection's backlog is above its high-water mark (the sink waits),
    // so a deep outbox means a slow link. A pump produces native bytes and transcript events
    // only for followers whose outbox holds at most `outboxWindow` unsent frames (the shard
    // fetch's 4-frame window), and at most about a window's worth per pump; what it leaves goes
    // out on the next pump, from the native tail's offset and the follower's transcript cursor.
    // The next pump comes as soon as a paced follower's outbox drains (`resumePacedPump`), so a
    // fast link is not held to the 1 s tick.
    //
    // Memory brief F (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, M1/M2): every frame the
    // publisher produces is admitted first (`produce`). Admission reserves the frame's estimated
    // bytes on the follower device's account of `environment.outboundBudget` and refuses when
    // the peer or the process budget would pass its bulk limit, or when the outbox already holds
    // `outboxWindow` frames (the latency bound). A refused follower is parked in the publisher
    // (it produces nothing, moves nothing) and caught up again, from the ring in opSeq order,
    // when its outbox drains (`outboxSent`) or its budget frees (`budgetWait`). A parked
    // follower never holds up another: each one's admission is its own. Keepalives and end
    // frames are not admitted (header-sized); keepalives go only to an empty outbox.
    static let outboxWindow = 4
    static let nativeBytesPerPump = outboxWindow * LaneNativeTail.maxAppendBytes
    static let transcriptEventsPerPump = outboxWindow * LanePublisher.maxEventsPerFrame
    /// Sessions whose last pump left native bytes or transcript events for later.
    private var pacedSessions: Set<SessionID> = []
    private var resumingPumps: Set<SessionID> = []
    /// Pumps that held output back, and pumps run because a paced outbox drained. Read by tests.
    private(set) var pacedPumps = 0
    private(set) var resumedPumps = 0

    /// The native file's new bytes and the transcript's new events for a served session's
    /// followers, paced to their outboxes. Returns the highest transcript seq any standby has
    /// been sent.
    @discardableResult
    private func pumpSession(_ sessionID: SessionID) async -> UInt64? {
        let subject = LaneSubject.session(sessionID: sessionID)
        guard served[subject] != nil else { return nil }
        var paced = false
        // B9: the native file is read only while a standby or a lease holder follows; a lane
        // only mirrors follow never reads it (native ops reach a mirror hollow).
        var location: HydrangeaNativeTranscriptLocation?
        if served[subject]?.publisher.wantsNative == true {
            location = await environment.delegate.nativeTranscript(sessionID)
        }
        if location != nil, var native = served[subject]?.native {
            // The native ops go to every follower alike (one tail, restarted on any reset), so
            // they are read only while no parked follower's outbox is full: a follower that
            // cannot take them would otherwise fall behind the ring and reset everyone's tail.
            // One whose first reset waits for a slot counts as full: its reset lists the tip
            // when it starts, and the tail starts over then (`startFirstResets`). A parked
            // mirror never holds them up: it takes them hollow, and its reset restarts nothing.
            let parked = (served[subject]?.publisher.parkedPeers ?? []).filter {
                served[subject]?.publisher.followers[$0]?.role != .mirror
            }
            if !parked.isEmpty, parked.contains(where: { outboxSaturated(subject, peer: $0) }) {
                paced = true
                stats.nativePollsDeferred += 1
            } else {
                let ops = native.poll(location, maxBytes: Self.nativeBytesPerPump)
                served[subject]?.native = native
                if Self.appendedBytes(ops) >= Self.nativeBytesPerPump { paced = true }
                if let made = produce(subject, { publisher, admit, now in
                    publisher.publish(ops: ops, now: now, admit: admit)
                }) {
                    deliver(subject, made.frames, made.gate)
                    if !made.gate.refused.isEmpty { paced = true }
                    settleAdmissions(subject, made.gate)
                }
            }
        }
        guard let cursors = served[subject]?.publisher.transcriptCursors, !cursors.isEmpty
        else {
            notePaced(sessionID, paced)
            await pumpTraceTail(sessionID)
            return nil
        }
        var fetched: [UInt64: (revertEpoch: UInt64?, events: [AgentEvent])] = [:]
        var highest: UInt64?
        var steps: [(seq: UInt64, step: StepCompleted)] = []
        for (peer, cursor) in cursors.sorted(by: { $0.key < $1.key }) {
            if outboxSaturated(subject, peer: peer) {
                paced = true
                highest = max(highest ?? 0, cursor.afterSeq)
                continue
            }
            guard let current = await fetchTranscript(sessionID, after: cursor.afterSeq, &fetched)
            else { continue }
            var events = current.events
            var revert: LaneTranscriptRevert?
            if let held = cursor.revertEpoch, let now = current.revertEpoch, held != now {
                // A revert this follower missed: start its copy over at the owner's epoch.
                revert = LaneTranscriptRevert(throughSeq: 0, revertEpoch: now)
                events = (await fetchTranscript(sessionID, after: 0, &fetched))?.events ?? []
            }
            // Oldest first, as the follower appends them: the rest goes on the next pump, from
            // the cursor these move.
            let held = revert == nil ? cursor.afterSeq : 0
            let pending = events.filter { $0.seq > held }.sorted { $0.seq < $1.seq }
            if pending.count > Self.transcriptEventsPerPump {
                events = Array(pending.prefix(Self.transcriptEventsPerPump))
                paced = true
            }
            guard served[subject] != nil else { return highest }
            let toSend = events
            guard let made = produce(subject, { publisher, admit, now in
                publisher.transcriptFrames(
                    for: peer, events: toSend, revert: revert, now: now, admit: admit)
            }) else { return highest }
            enqueue(subject, peer: peer, made.frames, made.gate)
            // A refusal ends the run: the rest goes from the cursor once the outbox frees.
            if !made.gate.refused.isEmpty { paced = true }
            settleAdmissions(subject, made.gate)
            let sentThrough = served[subject]?.publisher.transcriptCursors[peer]?.afterSeq
            if let seq = sentThrough { highest = max(highest ?? 0, seq) }
            for event in events where event.seq <= sentThrough ?? 0 {
                if case .stepCompleted(let completed) = event.kind {
                    steps.append((event.seq, completed))
                }
            }
        }
        notePaced(sessionID, paced)
        await pumpTraceTail(sessionID)
        await fenceCompletedSteps(sessionID, steps)
        return highest
    }

    private func notePaced(_ sessionID: SessionID, _ paced: Bool) {
        if paced {
            pacedPumps += 1
            pacedSessions.insert(sessionID)
        } else {
            pacedSessions.remove(sessionID)
        }
    }

    private static func appendedBytes(_ ops: [LaneOp]) -> Int {
        ops.reduce(0) { total, op in
            if case .nativeAppend(_, _, _, let bytes) = op { return total + bytes.count }
            return total
        }
    }

    /// The session's open trace tail for its standbys (B5 lane tail), after the files, native
    /// bytes and transcript of the same pump: at most one bounded frame per standby, so a chatty
    /// step never holds the rest up; what does not fit goes on the next pump.
    private func pumpTraceTail(_ sessionID: SessionID) async {
        let subject = LaneSubject.session(sessionID: sessionID)
        // Not admitted, so not produced into a full outbox either: a standby whose outbox is full
        // takes the tail (from its last position) on the pump its drain brings, and one whose
        // first reset waits for a slot takes it once that reset has started.
        guard served[subject]?.publisher.wantsTraceTail == true,
            served[subject]?.publisher.followers.contains(where: {
                $0.value.role == .standby && outboxSaturated(subject, peer: $0.key)
            }) == false,
            let tail = await environment.traceTail(sessionID), tail.sessionID == sessionID
        else { return }
        // One bounded frame per standby per pump, produced without admission (outside the
        // catch-up engine): counted in the outbox, not reserved.
        let frames = served[subject]?.publisher.traceTailFrames(
            tail, now: environment.clock.now()) ?? [:]
        deliver(subject, frames, nil)
    }

    // MARK: - Rolling checkpoints (B5 §3.5)

    /// The newest step of a session this host fenced, so a step is fenced once however many
    /// standbys, pumps and re-attaches see it.
    private var fencedStep: [SessionID: Int] = [:]
    private var fencingSteps = false
    /// Step fences sent for `stepCompleted` events the transcript carried, and steps a later
    /// one in the same pump took the place of. Read by tests.
    private(set) var stepFencesSent = 0
    private(set) var stepFencesCoalesced = 0

    /// A durable step at the controller is a `stepCompleted` in the transcript this host already
    /// streams: the fence follows it with no hook in the controller (B5 A2). Of the steps one
    /// pump carries only the newest is fenced: the files are as they stand now, and an older
    /// step's cut would claim a tree that no longer exists. The native cut is the file's prefix
    /// the event names (`durability.byteOffset`), read when the event arrives and digested; none
    /// when the host cannot name the file or the event carries no offset (a turn-boundary
    /// fence, which is still a consistent cut of files and transcript).
    private func fenceCompletedSteps(
        _ sessionID: SessionID, _ steps: [(seq: UInt64, step: StepCompleted)]
    ) async {
        guard !fencingSteps else { return }
        let fresh = steps.filter { $0.step.stepIndex > (fencedStep[sessionID] ?? -1) }
        guard let latest = fresh.max(by: { $0.step.stepIndex < $1.step.stepIndex }) else { return }
        stepFencesCoalesced += Set(fresh.map(\.step.stepIndex)).count - 1
        fencedStep[sessionID] = latest.step.stepIndex
        fencingSteps = true
        defer { fencingSteps = false }
        let location = await environment.delegate.nativeTranscript(sessionID)
        let cut = Self.nativeCut(for: latest.step, location: location)
        stepFencesSent += 1
        await noteStepCheckpoint(
            sessionID, stepIndex: latest.step.stepIndex, transcriptSeq: latest.seq,
            checkpoint: nil, nativeCut: cut)
    }

    static func nativeCut(
        for step: StepCompleted, location: HydrangeaNativeTranscriptLocation?
    ) -> NativeCut? {
        // No link followed at the native file's name, no blocking on a FIFO, a bounded prefix:
        // anything else names no cut, as an unreadable file does.
        guard let location, let length = step.durability.byteOffset,
            length <= UInt64(LaneNativeTail.nativeByteLimit),
            let handle = try? TranscriptFileOpen.openExisting(location.url, .read)
        else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: Int(length)), UInt64(prefix.count) == length
        else { return nil }
        let backend: BackendID = step.durability.source == .codexRollout ? .codex : .claudeCode
        return NativeCut(
            backend: backend, backendSessionID: location.backendSessionID,
            relativePath: location.relativePath, byteLength: length,
            sha256: HydrangeaLaneKey.digest(prefix), stepIndex: step.stepIndex,
            lastToolCallID: step.toolCallID)
    }

    private func fetchTranscript(
        _ id: SessionID, after seq: UInt64,
        _ cache: inout [UInt64: (revertEpoch: UInt64?, events: [AgentEvent])]
    ) async -> (revertEpoch: UInt64?, events: [AgentEvent])? {
        if let hit = cache[seq] { return hit }
        guard let result = await environment.transcriptEvents(id, seq) else { return nil }
        cache[seq] = result
        return result
    }

    /// A follower was reset: the native file goes out again from its start, since the ring that
    /// carried its earlier bytes may be gone. It goes a pump's budget at a time, paced to the
    /// followers' outboxes (`pumpSession`), not as one burst of the whole file. Counted per role
    /// (B9): a mirror's reset restarts nothing, since it holds no native file.
    private func noteResets(_ subject: LaneSubject) {
        guard let stream = served[subject],
            stream.publisher.stats.nativeTailResets != stream.resetsSeen
        else { return }
        served[subject]?.resetsSeen = stream.publisher.stats.nativeTailResets
        served[subject]?.native = LaneNativeTail()
    }

    private func serveTick() async {
        let now = environment.clock.now()
        retiredLanes = retiredLanes.filter { now.timeIntervalSince($0.value.at) < Self.retiredLaneGrace }
        // The process's charge, read once a parked mirror asks (`mirrorOverCeiling`).
        var processCharge: Int?
        for subject in Array(served.keys) {
            // Before any capture: a session that went away (archived, moving, its worktree gone)
            // must end its stream, not stream the removal of every file.
            if case .session(let sessionID) = subject, let stream = served[subject],
                now.timeIntervalSince(stream.lastValidated) >= Self.scanInterval
            {
                served[subject]?.lastValidated = now
                let worktree = await sessionWorktreeCache.worktree(
                    sessionID, delegate: environment.delegate, now: now)
                if worktree == nil, let stream = served[subject], !stream.publisher.followers.isEmpty,
                    stream.publisher.followers.values.allSatisfy({ $0.role == .mirror }),
                    let settled = await environment.delegate.mirrorWorktree(sessionID),
                    settled.path == stream.path,
                    settled.ownerGeneration == stream.publisher.ownerGeneration
                {
                    // B9 W3, settled mirroring: the session settled, which `sessionWorktree`
                    // reads as gone, but only mirror followers are on the lane and the host still
                    // answers the same worktree: it serves on, so the follower's first reset
                    // finishes. The follower detaches itself after it (`setDownMirror`).
                    await endMirrorsSwitchedOff(subject)
                    continue
                }
                if worktree == nil {
                    // One lane per worktree: the group's next lane owner may take it over, while
                    // another session lives in the worktree; with none left, the lane just ends.
                    if let path = served[subject]?.path,
                        await liveSessionShares(path, besides: sessionID)
                    {
                        retireSessionLane(subject, reason: .sessionGone)
                    } else {
                        end(subject, reason: .sessionGone)
                    }
                    continue
                }
                var reason: LaneEndReason?
                if worktree?.path != served[subject]?.path {
                    reason = .sessionGone
                } else if worktree?.ownerGeneration != served[subject]?.publisher.ownerGeneration {
                    reason = .ownerChanged
                }
                if let reason {
                    end(subject, reason: reason)
                    continue
                }
                if let worktree, Self.sharedLaneRefusal(sessionID, worktree) != nil,
                    releaseSharedLane(subject, laneless: worktree.laneless)
                {
                    // It shares another session's worktree lane now, or has none: its standby
                    // moves to the lane owner's. While a lease follows its own lane, that lane
                    // keeps serving (`releaseSharedLane`).
                    continue
                }
                // B9: mirrors switched off here end their followers; the lane serves on.
                await endMirrorsSwitchedOff(subject)
            }
            // A write-back lane lives as long as its lease, over the checkout it was started on.
            if case .lease(let leaseID) = subject, let stream = served[subject],
                now.timeIntervalSince(stream.lastValidated) >= Self.scanInterval
            {
                served[subject]?.lastValidated = now
                var reason: LaneEndReason?
                if let grant = await leaseGrant(leaseID) {
                    let tree = followed[.session(sessionID: grant.sessionID)]?.replica.treeRoot.path
                    if tree != stream.path { reason = .stopped }
                } else {
                    reason = .sessionGone
                }
                if let reason {
                    end(subject, reason: reason)
                    continue
                }
            }
            if source == nil, let stream = served[subject],
                now.timeIntervalSince(stream.lastScan) >= Self.scanInterval, stream.flush == nil
            {
                served[subject]?.lastScan = now
                await flushNow(subject, scope: nil)
            }
            if let idleSince = served[subject]?.idleSince,
                environment.clock.now().timeIntervalSince(idleSince) > Self.idleGrace
            {
                // No follower came back: a lane nobody follows is not watched.
                noteLaneIdleTeardown(subject)
                tearDown(subject)
                continue
            }
            if case .session(let sessionID) = subject { await pumpSession(sessionID) }
            await tickImplicitLocks(subject)
            // A parked follower whose outbox has room, with no budget wait out and no first reset
            // waiting for a slot: catch it up now (its drain or grant normally does; this is the
            // backstop). Not a mirror while it is over its ceiling (B9): that catch-up would read
            // the bytes of what it is owed only to be refused again.
            for peer in served[subject]?.publisher.parkedPeers ?? []
            where !outboxSaturated(subject, peer: peer) {
                if mirrorOverCeiling(subject, peer: peer, processCharge: &processCharge) { continue }
                catchUp(OutboxKey(subject: subject, peer: peer))
            }
            // A keepalive only into an empty outbox: it never jumps a queued frame, and one
            // waiting behind a full outbox would not tell the follower anything.
            let frames = served[subject]?.publisher.keepalives(
                now: environment.clock.now(),
                eligible: { [outboxes] peer in
                    outboxes[OutboxKey(subject: subject, peer: peer)].map { $0.pending == 0 } ?? false
                }) ?? [:]
            deliver(subject, frames, nil)
        }
        // Finished or vanished first resets give their slots to the lanes waiting for them.
        settleFirstResets()
        flushResetLogs(now: now)
    }

    private func startWatch(_ subject: LaneSubject, path: String) {
        guard let source else { return }
        // A lane lists its tree through git, which never reads a nested working tree's files: a
        // shared source leaves another watch's tree under this one out of this stream. A root
        // lane's leaves out the host's worktree base too (B9 W3, `rootWatchExclusions`).
        let stream = source.changes(
            under: path, options: HydrangeaTreeWatchOptions(
                excludedPrefixes: served[subject]?.excludedPrefixes ?? [], excludesNestedWatches: true))
        served[subject]?.watch = Task { [weak self] in
            for await batch in stream {
                await self?.noteChanges(subject, batch)
            }
        }
    }

    /// A watcher batch under a served lane: one pending change, settled by the debounce.
    func noteChanges(_ subject: LaneSubject, _ batch: [HydrangeaTreeChange]) {
        guard var stream = served[subject] else { return }
        if batch.contains(where: { $0.kind == .rescan }) {
            stream.pending = nil
        } else {
            let excluded = HydrangeaTreeWatchOptions(excludedPrefixes: stream.excludedPrefixes)
            let paths = batch.map(\.path).filter {
                !$0.isEmpty && !HydrangeaTreeChange.isGitInternal($0) && !excluded.excludes($0)
                    // Build output in the worktree (`.build`, `node_modules`, ...) is no lane
                    // content: it must neither set a capture pending nor wake the debounce
                    // (the registry drops it first; this keeps another source honest).
                    && !LaneCapturer.isInExcludedDirectory($0)
            }
            guard !paths.isEmpty else { return }
            stream.pending?.formUnion(paths)
        }
        let now = environment.clock.now()
        if stream.firstPending == nil { stream.firstPending = now }
        stream.lastPending = now
        served[subject] = stream
        scheduleWake()
    }

    private func takePending(_ subject: LaneSubject) -> Set<String>? {
        guard let stream = served[subject] else { return [] }
        let pending = stream.pending
        served[subject]?.pending = []
        served[subject]?.firstPending = nil
        served[subject]?.lastPending = nil
        return pending
    }

    private func dueAt(_ stream: Served) -> Date? {
        guard stream.flush == nil, let first = stream.firstPending, let last = stream.lastPending
        else { return nil }
        return min(last + Self.quiet, first + Self.maxLatency)
    }

    private func scheduleWake() {
        wakeTask?.cancel()
        wakeTask = nil
        guard !stopped, let due = served.values.compactMap(dueAt).min() else { return }
        let delay = max(0, due.timeIntervalSince(environment.clock.now()))
        wakeTask = Task { [weak self, clock = environment.clock] in
            do { try await clock.sleep(.milliseconds(Int64((delay * 1000).rounded(.up)))) } catch {
                return
            }
            await self?.flushDue()
        }
    }

    private func flushDue() {
        let now = environment.clock.now()
        for (subject, stream) in served {
            guard let due = dueAt(stream), now >= due else { continue }
            let scope = takePending(subject)
            served[subject]?.flush = Task<Void, Never>(priority: .utility) { [weak self] in
                await self?.capture(subject, scope: scope)
            }
        }
        scheduleWake()
    }

    /// Waits out a flush in flight, then captures `scope` now.
    private func flushNow(_ subject: LaneSubject, scope: Set<String>?) async {
        while let running = served[subject]?.flush { await running.value }
        guard served[subject] != nil else { return }
        let task = Task<Void, Never> { [weak self] in await self?.capture(subject, scope: scope) }
        served[subject]?.flush = task
        await task.value
    }

    private func capture(_ subject: LaneSubject, scope: Set<String>?) async {
        guard let path = served[subject]?.path else { return }
        let activeTask = HydrangeaActiveTasks.shared.begin(
            "lane-capture \(Self.outboxLaneLabel(subject))")
        defer { HydrangeaActiveTasks.shared.end(activeTask) }
        // One listing per served lane would otherwise run at once; the gate bounds them.
        let listing = await LaneCaptureGate.shared.run {
            await LaneCapturer.list(root: path, scope: scope)
        }
        guard served[subject] != nil else { return }
        // Phase 4: a root lane streams a device-user edit only while this device holds the
        // path's implicit lock. An edit it cannot take stays out of the lane (parked).
        var withheld: Set<String> = []
        if case .projectRoot(let namespace, _) = subject,
            let locks = await implicitLocks(for: namespace)
        {
            if let publisher = served[subject]?.publisher {
                let changed = publisher.changedPaths(listing)
                if !changed.isEmpty {
                    withheld = await locks.authorize(
                        changed, laneEntries: { paths in
                            publisher.capturer.entries.filter { paths.contains($0.key) }
                        }
                    ).parked
                }
            }
            // Every parked path stays out, those a restart brought back included.
            withheld.formUnion(await locks.parkedPaths())
            guard served[subject] != nil else { return }
        }
        // A leased workspace's write-back lane keeps a guest version a forward frame replaced
        // (C5 §8.17) in its shadow until the owner's first reset has carried it.
        if case .lease = subject {
            withheld.formUnion(leasePreserved[subject] ?? [])
            withheld.formUnion(leaseProvisional[subject] ?? [])
        }
        // Into the ring, then out to each follower its admission allows; a parked one takes the
        // capture from the ring later, coalesced with whatever follows it.
        let withholding = withheld
        if let made = produce(subject, { publisher, admit, now in
            publisher.publish(listing, withholding: withholding, now: now, admit: admit)
        }) {
            deliver(subject, made.frames, made.gate)
            settleAdmissions(subject, made.gate)
        }
        served[subject]?.flush = nil
        scheduleWake()
    }

    /// The implicit locks of a namespace's root, kept for the life of the service while the host
    /// keeps them on. A nil answer is not remembered: the setting or the project's lock domain
    /// may change.
    private func implicitLocks(for namespace: UUID) async -> ImplicitPathLocks? {
        if let existing = implicitLockSets[namespace] { return existing }
        guard let made = await environment.implicitLocks(namespace) else { return nil }
        guard implicitLockSets[namespace] == nil else { return implicitLockSets[namespace] }
        implicitLockSets[namespace] = made
        return made
    }

    private func releaseImplicitLocks(_ namespace: UUID) async {
        await implicitLockSets.removeValue(forKey: namespace)?.releaseAll()
    }

    /// The implicit locks of a namespace now, if any. Read by tests.
    func implicitLockStatus(_ namespace: UUID) async -> ImplicitPathLocks.Status? {
        await implicitLockSets[namespace]?.status
    }

    /// Phase 4's clock for a served root lane: idle holds start releasing against the lane's
    /// current op, finished fences go back to the authority, and a path that was parked and is
    /// granted now is captured at once.
    private func tickImplicitLocks(_ subject: LaneSubject, askNow: Bool = false) async {
        guard case .projectRoot(let namespace, _) = subject,
            let locks = await implicitLocks(for: namespace),
            let publisher = served[subject]?.publisher
        else { return }
        let granted: Set<String>
        if askNow {
            granted = await locks.retryNow(
                fence: publisher.cursor.opSeq,
                fenceApplied: { publisher.allFollowersApplied(through: $0) })
        } else {
            granted = await locks.tick(
                fence: publisher.cursor.opSeq,
                fenceApplied: { publisher.allFollowersApplied(through: $0) })
        }
        if !granted.isEmpty { await flushNow(subject, scope: granted) }
    }

    // MARK: - Parked edits (B5 L1, the operator surface)

    /// The served root lane of a namespace, if this host serves one.
    private func rootSubject(_ namespace: UUID) -> LaneSubject? {
        served.keys.first {
            if case .projectRoot(let uuid, _) = $0 { return uuid == namespace }
            return false
        }
    }

    /// Every namespace's parked edits, as the locks hold them now.
    func parkedEditStates() async -> [UUID: [ImplicitPathLocks.ParkedEditState]] {
        var result: [UUID: [ImplicitPathLocks.ParkedEditState]] = [:]
        for (namespace, locks) in implicitLockSets {
            let edits = await locks.parkedEdits()
            if !edits.isEmpty { result[namespace] = edits }
        }
        return result
    }

    /// Asks for a namespace's parked paths now rather than at the next 2 s tick; whatever is
    /// granted streams at once. False when this host serves no implicit locks for it.
    @discardableResult
    func retryParkedEdits(_ namespace: UUID) async -> Bool {
        guard implicitLockSets[namespace] != nil, let subject = rootSubject(namespace) else {
            return false
        }
        await tickImplicitLocks(subject, askNow: true)
        return true
    }

    /// What a discard did.
    enum DiscardOutcome: Sendable, Equatable {
        /// The file is the lane's version again, the aside copies are gone, the path is not parked.
        case discarded
        /// The path was not parked (granted or discarded meanwhile).
        case notParked
        /// The lane's version could not be rebuilt (its chunks are no longer held and git does not
        /// have it): nothing was changed, the edit stays parked and its aside copy kept.
        case laneVersionUnavailable
    }

    /// Drops one parked edit: puts the lane's version of the path back in the checkout (a path the
    /// lane does not have is removed; a deleted one is written back), then takes the path out of
    /// the parked set and removes its aside copies. The aside copy survives until the re-seat has
    /// succeeded, and the re-seat writes the version the capture's shadow already holds, so the
    /// watcher's next look finds no difference to stream or park.
    ///
    /// h3-sdk-fix-10 (P10-4, H3-D235): the checkout is reached only through the replica's descriptor gate
    /// (`LaneFolder`: every component opened from a held folder descriptor without following a link, the
    /// file made as a temp beside the path and renamed over it, a link made with `symlinkat`, a removal by
    /// descriptors), never by path. A link standing on any folder of the path (an agent or the user
    /// replaced `d` by a link while `d/f` was parked) is never followed: the file and link branches
    /// answer `.laneVersionUnavailable` with nothing changed (the edit stays parked, its aside copy kept),
    /// and the branch for a path the lane does not have skips its removal and goes on as a failed
    /// removal always did.
    func discardParkedEdit(_ namespace: UUID, path: String) async -> DiscardOutcome {
        guard let locks = implicitLockSets[namespace], await locks.isParked(path),
            let subject = rootSubject(namespace), let stream = served[subject]
        else { return .notParked }
        let root = stream.path
        let capturer = stream.publisher.capturer
        let log = stream.publisher.log
        // h3-sdk-fix-10 (P10-4): a root lane's root, opened by its own path (its own anchor, as the replica's:
        // `anchor: tree`); everything below it is reached from that descriptor, no link followed.
        let folder = LaneFolder(root: URL(fileURLWithPath: root), anchor: nil)
        guard let entry = capturer.entries[path] else {
            // Not in the lane: a file only this edit made. Gone with the edit (a link on the path's folders
            // leaves it where it is: nothing is followed to remove it).
            try? folder.removeItem(path)
            return await locks.discard(path) ? .discarded : .notParked
        }
        switch entry.kind {
        case .symlink:
            guard let target = entry.target else { return .laneVersionUnavailable }
            // A folder at the path goes first (a link cannot be renamed over it); a file or a link there is
            // replaced by the gate's rename. A link on the path's folders reads as "no folder" here and the
            // creation below refuses.
            if (try? folder.kind(at: path)) == .directory { try? folder.removeItem(path) }
            do {
                try folder.createSymbolicLink(path, target: target)
            } catch {
                return .laneVersionUnavailable
            }
        case .file:
            var bytes: Data?
            if let ids = entry.chunks {
                var joined = Data()
                var complete = true
                for id in ids {
                    guard let chunk = log.chunk(id) ?? capturer.chunkBytes(id) else {
                        complete = false
                        break
                    }
                    joined.append(chunk)
                }
                if complete, HydrangeaLaneKey.digest(joined) == entry.digest { bytes = joined }
            }
            if bytes == nil { bytes = await Self.committedBlob(root: root, path: path, entry: entry) }
            guard let bytes else { return .laneVersionUnavailable }
            // The gate makes the temp beside the path (`LaneReplica.temporaryPrefix`, which the capture
            // ignores), sets the mode, syncs, and renames it over the path in one step; on any failure
            // (a link on the way, a folder at the path) the edited file is left alone.
            do {
                try folder.writeFile(path, contents: bytes, permissions: entry.executable ? 0o755 : 0o644)
            } catch {
                return .laneVersionUnavailable
            }
        }
        return await locks.discard(path) ? .discarded : .notParked
    }

    /// The bytes git has at `HEAD` for `path`, when they are the lane's version (same digest).
    private static func committedBlob(root: String, path: String, entry: LaneEntry) async -> Data? {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-reseat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // h3-sdk-fix-9 (S8-1): at most the lane entry's own size is written and read back (only bytes of that digest,
        // so of that size, are of use); a larger planted blob is refused by the runner and reads as "not the lane's".
        guard let result = try? await GitRunner().runRedirected(
            ["cat-file", "blob", "HEAD:\(path)"], in: root, stdoutFile: scratch, timeout: 30,
            outputLimit: Int(clamping: entry.size)),
            result.ok, let data = FileManager.default.contents(atPath: scratch.path),
            HydrangeaLaneKey.digest(data) == entry.digest
        else { return nil }
        return data
    }

    // MARK: - First-reset pacing (canary 1027's reset storm)

    // After a relaunch every lane a peer follows attaches with no cursor: ~25 listings and their
    // chunk requests (each follower's dedup is per lane, while the follower's cache is shared)
    // went out at once, 0.75-1.2 GB a reconnect. A cold attach now takes one of the peer's
    // `maxConcurrentFirstResets` slots, and the lanes beyond them wait, held back in the publisher
    // (their admission refuses everything): session and lease lanes ahead of root lanes, each in
    // attach order. A slot is freed when the publisher's reset is complete (`resetOpSeq` cleared:
    // the follower acked the listing and then the chunks it named missing, so the first fill is
    // over), or the follower or its lane is gone, or `firstResetHoldLimit` passed since it was
    // granted. A follower that waits is sent nothing (no keepalive or trace tail before a reset's
    // first part, and its pumps read nothing for it: `outboxSaturated`), so it re-attaches on its
    // stall timer, keeping its place. A session lane given a slot starts its native tail over:
    // its reset lists the tree at the tip, and the native file goes out again after it.

    /// The longest a lane holds a first-reset slot, from when it was granted (a re-attach does
    /// not renew it): a follower that never finishes frees it.
    static let firstResetHoldLimit: TimeInterval = 120

    /// Per peer: the lanes in their first reset, and since when.
    private var firstResets: [String: [LaneSubject: Date]] = [:]
    /// Per peer: the lanes waiting for a slot, in the order they get one.
    private var firstResetQueue: [String: [LaneSubject]] = [:]

    private var firstResetCap: Int { max(1, environment.maxConcurrentFirstResets) }

    private func isFirstResetWaiting(_ subject: LaneSubject, peer: String) -> Bool {
        firstResetQueue[peer]?.contains(subject) == true
    }

    /// The lanes of `peer` in their first reset and those waiting for a slot. Read by tests.
    func firstResetState(peer: String) -> (active: Set<LaneSubject>, waiting: [LaneSubject]) {
        (Set(firstResets[peer].map { Array($0.keys) } ?? []), firstResetQueue[peer] ?? [])
    }

    /// A follower attached: with a reset (`reason`) it holds a slot or joins the line; without,
    /// it is not counted and gives up whatever it held. Returns the lanes that got a slot.
    private func noteAttach(
        _ subject: LaneSubject, peer: String, reason: LaneResetReason?, role: LaneFollowRole
    ) -> [LaneSubject] {
        guard reason != nil else {
            dropFirstReset(subject, peer: peer)
            return promoteFirstResets(peer)
        }
        // The follower's role, before its publisher holds it: a mirror's (B9) waits last and
        // holds at most all but one slot (`promoteFirstResets`).
        let key = OutboxKey(subject: subject, peer: peer)
        let wasMirror = mirrorFirstResets.contains(key)
        if role == .mirror { mirrorFirstResets.insert(key) } else { mirrorFirstResets.remove(key) }
        // Attached again within its reset: it keeps the slot, held since it was granted.
        if firstResets[peer]?[subject] != nil { return [] }
        if isFirstResetWaiting(subject, peer: peer), wasMirror != (role == .mirror) {
            // Its role changed while it waits: it waits again in its new place.
            firstResetQueue[peer]?.removeAll { $0 == subject }
        }
        if !isFirstResetWaiting(subject, peer: peer) {
            var line = firstResetQueue[peer] ?? []
            // A session or lease lane (a standby's, a borrowed workspace's) goes ahead of every
            // root lane, behind those of its kind already waiting; a mirror (B9) behind both.
            let rank = firstResetRank(subject, peer: peer, role: role)
            let place = line.firstIndex { firstResetRank($0, peer: peer) > rank } ?? line.endIndex
            line.insert(subject, at: place)
            firstResetQueue[peer] = line
        }
        let promoted = promoteFirstResets(peer)
        if isFirstResetWaiting(subject, peer: peer),
            deferredFirstResets.insert(OutboxKey(subject: subject, peer: peer)).inserted
        {
            stats.firstResetsDeferred += 1
            updateResetSummary(peer, now: environment.clock.now()) { $0.deferred += 1 }
        }
        return promoted
    }

    /// Whether `subject` waits for a first-reset slot ahead of root lanes: a session or lease
    /// lane is what a takeover or a borrowed workspace needs, and a peer follows few of them.
    private static func waitsAhead(_ subject: LaneSubject) -> Bool {
        if case .projectRoot = subject { return false }
        return true
    }

    /// Where `subject` waits in `peer`'s first-reset line: session and lease lanes (0), then root
    /// lanes (1), then mirrors (2, B9), each class in attach order. `role` is the attaching
    /// follower's; a waiting lane's is the one its attach recorded (`mirrorFirstResets`).
    private func firstResetRank(
        _ subject: LaneSubject, peer: String, role: LaneFollowRole? = nil
    ) -> Int {
        let mirror = role.map { $0 == .mirror }
            ?? mirrorFirstResets.contains(OutboxKey(subject: subject, peer: peer))
        if mirror { return 2 }
        return Self.waitsAhead(subject) ? 0 : 1
    }

    /// The lanes and peers whose first reset (waiting or in progress) is a mirror's (B9).
    private var mirrorFirstResets: Set<OutboxKey> = []

    /// The most first-reset slots of one peer its mirrors hold at once: all but one, so a
    /// standby's or a lease's cold attach finds one free (one, when the peer has only one).
    private var mirrorFirstResetCap: Int { max(1, firstResetCap - 1) }

    /// Whether `subject` is a session lane: a follower attaches those first (`followTick`), so an
    /// owner's slots go to them before its roots.
    private static func isSession(_ subject: LaneSubject) -> Bool {
        if case .session = subject { return true }
        return false
    }

    /// The lanes and peers already counted in `stats.firstResetsDeferred` for this wait, so a
    /// re-attach while waiting does not count twice.
    private var deferredFirstResets: Set<OutboxKey> = []

    /// Moves lanes from the front of `peer`'s line into free slots. A mirror (last in the line)
    /// takes one only while the peer's mirrors hold fewer than `mirrorFirstResetCap`.
    private func promoteFirstResets(_ peer: String) -> [LaneSubject] {
        var promoted: [LaneSubject] = []
        let now = environment.clock.now()
        // Canary 1036: no new first (or stale-cursor) reset while the peer's connection is
        // backlogged; the lanes keep their place in line, and `settleFirstResets` (every serve
        // tick) promotes them once it drains.
        if firstResetQueue[peer]?.isEmpty == false, let backlog = connectionBacklog(peer) {
            backlogHeldFirstResets.insert(peer)
            noteBacklogDeferral("reset", peer: peer, backlog: backlog, now: now)
            return promoted
        }
        // Drained after a hold: the lanes it held come back one at a time, the next once the last
        // released reset has sent its first part (`advanceHeldResets`), not all into the
        // connection that just emptied.
        let staggered = backlogHeldFirstResets.contains(peer)
        defer { if firstResetQueue[peer] == nil { backlogHeldFirstResets.remove(peer) } }
        if staggered {
            advanceHeldResets(peer)
            if releasedReset(peer) != nil { return promoted }
        }
        while (firstResets[peer]?.count ?? 0) < firstResetCap, let next = firstResetQueue[peer]?.first {
            if mirrorFirstResets.contains(OutboxKey(subject: next, peer: peer)),
                (firstResets[peer] ?? [:]).keys.filter({
                    mirrorFirstResets.contains(OutboxKey(subject: $0, peer: peer))
                }).count >= mirrorFirstResetCap
            {
                break
            }
            firstResetQueue[peer]?.removeFirst()
            if firstResetQueue[peer]?.isEmpty == true { firstResetQueue[peer] = nil }
            firstResets[peer, default: [:]][next] = now
            if deferredFirstResets.remove(OutboxKey(subject: next, peer: peer)) != nil {
                stats.firstResetsPromoted += 1
                updateResetSummary(peer, now: now) { $0.promoted += 1 }
            }
            promoted.append(next)
            if staggered {
                releaseHeldReset(next, peer: peer, now: now)
                break
            }
        }
        return promoted
    }

    /// The peers whose first resets a connection backlog held since their line last emptied.
    private var backlogHeldFirstResets: Set<String> = []

    // MARK: - Reset admission under connection backlog (canary 1036)

    // The 1036 launch: the host's one connection to atlas sat paused with 28 MB queued
    // (`paused=1 queuedBytes=28045486 connBacklogBytes=5670254`), two 11.2 MB session resets at
    // the top, while ~94 more 1.5-2.8 MB lane frames went out behind them. Every other lane's
    // keepalive waited in the same transport queue, so the follower saw silence on all of them.
    // A new bulk reset (a first or stale-cursor attach's, or one begun in a catch-up) does not
    // start into a connection whose backlog is past `resetBacklogThreshold`; it waits, and starts
    // once the backlog drains. A reset under way goes on.

    /// The transport backlog (bytes handed to the peer's connections and not yet written, the
    /// footprint's `connBacklogBytes`) past which no new bulk reset starts for a peer. A paused
    /// connection is always past it: the bulk gate engages at 8 MiB and releases at 4 MiB.
    static let resetBacklogThreshold = 2 * 1024 * 1024
    /// The least time between two `lanes: deferred` lines of one kind for one peer.
    static let backlogDeferralLogInterval: TimeInterval = 60

    /// The peer's transport backlog when it is past `resetBacklogThreshold`, else nil. Read from
    /// the device's account on the outbound budget, which every connection to the device charges
    /// its unwritten bytes to (`OutboundBacklog`), so no connection needs asking.
    private func connectionBacklog(_ peer: String) -> Int? {
        let backlog = environment.outboundBudget.account(peer: peer).inFlightBytes
        return backlog > Self.resetBacklogThreshold ? backlog : nil
    }

    /// When each `lanes: deferred <kind> for <peer>` line was last logged.
    private var backlogDeferralLogged: [String: Date] = [:]

    /// Per peer, the lanes whose reset start was held (by a backlog, or behind a release), oldest
    /// first: once the backlog is under `resetBacklogThreshold` they go one at a time.
    private var heldResetQueue: [String: [LaneSubject]] = [:]
    /// Per peer, the held reset released last whose first part has not gone out yet: until it has
    /// (or `releasedResetLimit` passed), no other reset of the peer starts.
    private var releasedResets: [String: (subject: LaneSubject, at: Date)] = [:]
    private func releasedReset(_ peer: String) -> LaneSubject? { releasedResets[peer]?.subject }
    /// The longest a released reset holds its peer's others back without sending its first part
    /// (its admission refused, a mirror over its ceiling): then the next one goes anyway.
    static let releasedResetLimit: TimeInterval = 30

    private func hasUnstartedReset(_ subject: LaneSubject, peer: String) -> Bool {
        served[subject]?.publisher.followers[peer]?.hasUnstartedReset == true
    }

    /// `subject`'s held reset may start: `lanes: resumed reset for <peer> after backlog hold`.
    private func releaseHeldReset(_ subject: LaneSubject, peer: String, now: Date) {
        releasedResets[peer] = (subject, now)
        logLaneLine("lanes: resumed reset for \(Self.peerLabel(peer)) after backlog hold")
    }

    /// With `peer`'s backlog under the threshold: the released reset that sent its first part (or
    /// is gone, or has held the others for `releasedResetLimit`) lets the oldest held one go next,
    /// one line per release. Lanes whose reset started or went meanwhile leave the queue.
    private func advanceHeldResets(_ peer: String) {
        let now = environment.clock.now()
        if let released = releasedResets[peer],
            !hasUnstartedReset(released.subject, peer: peer)
                || now.timeIntervalSince(released.at) >= Self.releasedResetLimit
        {
            releasedResets[peer] = nil
        }
        guard releasedResets[peer] == nil, var queue = heldResetQueue[peer] else { return }
        queue.removeAll { !hasUnstartedReset($0, peer: peer) }
        if !queue.isEmpty { releaseHeldReset(queue.removeFirst(), peer: peer, now: now) }
        heldResetQueue[peer] = queue.isEmpty ? nil : queue
    }

    private func noteBacklogDeferral(_ kind: String, peer: String, backlog: Int, now: Date) {
        let key = "\(kind)|\(peer)"
        if let last = backlogDeferralLogged[key],
            now.timeIntervalSince(last) < Self.backlogDeferralLogInterval
        {
            return
        }
        backlogDeferralLogged[key] = now
        logLaneLine(
            "lanes: deferred \(kind) for \(Self.peerLabel(peer)): connection backlog \(backlog) B")
    }

    private func dropFirstReset(_ subject: LaneSubject, peer: String) {
        firstResets[peer]?[subject] = nil
        if firstResets[peer]?.isEmpty == true { firstResets[peer] = nil }
        firstResetQueue[peer]?.removeAll { $0 == subject }
        if firstResetQueue[peer]?.isEmpty == true { firstResetQueue[peer] = nil }
        deferredFirstResets.remove(OutboxKey(subject: subject, peer: peer))
        mirrorFirstResets.remove(OutboxKey(subject: subject, peer: peer))
    }

    /// Starts the first resets of lanes just given a slot, in slot order: a session lane's native
    /// tail starts over (the reset lists the tree at the tip, and the native file goes out again
    /// after it, from its first byte), then the follower is caught up.
    private func startFirstResets(_ subjects: [LaneSubject], peer: String) {
        for subject in subjects {
            // A mirror's (B9) holds no native file: the tail stays where the others have it.
            if case .session = subject, served[subject]?.publisher.followers[peer]?.role != .mirror {
                served[subject]?.native = LaneNativeTail()
            }
            catchUp(OutboxKey(subject: subject, peer: peer))
        }
    }

    /// Gives free slots of `peer` to the lanes waiting, and starts their resets now.
    private func advanceFirstResets(_ peer: String) {
        startFirstResets(promoteFirstResets(peer), peer: peer)
    }

    /// Frees the slots of first resets that finished, vanished or outlived the hold limit, and
    /// forgets waiting lanes whose follower is gone; then starts the next waiting lanes. All
    /// peers, or one.
    private func settleFirstResets(peer only: String? = nil) {
        let now = environment.clock.now()
        let peers = only.map { [$0] } ?? Array(Set(firstResets.keys).union(firstResetQueue.keys))
        for peer in peers {
            for (subject, since) in firstResets[peer] ?? [:] {
                let finished: Bool
                if let follower = served[subject]?.publisher.followers[peer] {
                    // `resetOpSeq` clears when the follower's ack of the listing, and then of
                    // every chunk it named missing, names none.
                    finished = follower.resetOpSeq == nil
                        || now.timeIntervalSince(since) > Self.firstResetHoldLimit
                } else {
                    finished = true
                }
                if finished { dropFirstReset(subject, peer: peer) }
            }
            for subject in firstResetQueue[peer] ?? []
            where served[subject]?.publisher.followers[peer] == nil {
                dropFirstReset(subject, peer: peer)
            }
            advanceFirstResets(peer)
        }
    }

    // MARK: - Reset log lines (capped)

    /// Least time between two reset (or missing-chunk) lines of one lane for one peer.
    static let resetLogInterval: TimeInterval = 10
    /// The window of a peer's reset summary line.
    static let resetSummaryInterval: TimeInterval = 60

    /// When each lane-and-peer line kind was last logged.
    private var laneLogLast: [String: Date] = [:]

    private struct ResetSummary {
        var start: Date
        var lanes: Set<LaneSubject> = []
        var resets = 0
        var bytes = 0
        var reasons: [LaneResetReason: Int] = [:]
        /// Cold attaches that began waiting for a first-reset slot, and waiting ones given one.
        var deferred = 0
        var promoted = 0
        /// B9 W2: resets seeded from what the follower declared, and chunks sent it as references
        /// (another lane carried them), with their bytes.
        var seeded = 0
        var refs = 0
        var refBytes = 0
        /// Canary 1041: the bytes of the chunks acks named missing and the lane sent again, every
        /// one, not only those the per-lane line had room to log.
        var missingBytes = 0
    }

    private var resetSummaries: [String: ResetSummary] = [:]

    /// Canary 1041: logs every open summary window now, so a burst just before the lanes stop
    /// (a quit, a node stop) is still summarised (a 19 MB burst was not).
    private func flushOpenResetSummaries() {
        let now = environment.clock.now()
        for peer in resetSummaries.keys.sorted() {
            guard let summary = resetSummaries[peer] else { continue }
            emitResetSummary(peer: peer, summary, now: now)
        }
        resetSummaries.removeAll()
    }

    /// Applies `change` to `peer`'s summary of the window open at `now`, logging and starting
    /// over a window that has elapsed.
    private func updateResetSummary(
        _ peer: String, now: Date, _ change: (inout ResetSummary) -> Void
    ) {
        var summary = resetSummaries[peer] ?? ResetSummary(start: now)
        if now.timeIntervalSince(summary.start) >= Self.resetSummaryInterval {
            emitResetSummary(peer: peer, summary, now: now)
            summary = ResetSummary(start: now)
        }
        change(&summary)
        resetSummaries[peer] = summary
    }

    /// The last queued lane line: each new one waits for it, so the lines keep their order, and
    /// `logAfterQueued` puts an awaited line behind them.
    private var laneLogTail: Task<Void, Never>?

    private func logLaneLine(_ line: String) {
        let log = environment.log
        let previous = laneLogTail
        laneLogTail = Task {
            await previous?.value
            await log(line)
        }
    }

    private func logAfterQueued(_ line: String) async {
        await laneLogTail?.value
        await environment.log(line)
    }

    private func allowLaneLog(_ key: String, now: Date) -> Bool {
        if let last = laneLogLast[key], now.timeIntervalSince(last) < Self.resetLogInterval {
            return false
        }
        laneLogLast[key] = now
        return true
    }

    private static func peerLabel(_ peer: String) -> String { String(peer.prefix(16)) }

    /// Logs the resets `subject`'s publisher started (first part out) since the last look: one
    /// line per lane and peer per `resetLogInterval`, and a per-peer summary per
    /// `resetSummaryInterval`. A reset waiting for a first-reset slot logs once it starts.
    private func logResets(_ subject: LaneSubject) {
        // B9 W2: chunks the lane sent as references count in each peer's summary.
        if let deduped = served[subject]?.publisher.drainDedupe(), !deduped.isEmpty {
            let now = environment.clock.now()
            for (peer, count) in deduped {
                updateResetSummary(peer, now: now) { summary in
                    summary.refs += count.chunks
                    summary.refBytes += count.bytes
                }
            }
        }
        guard let events = served[subject]?.publisher.drainResetEvents(), !events.isEmpty else {
            return
        }
        let now = environment.clock.now()
        for event in events {
            let peer = Self.peerLabel(event.peer)
            updateResetSummary(event.peer, now: now) { summary in
                summary.lanes.insert(subject)
                summary.resets += 1
                summary.bytes += event.bytes
                summary.reasons[event.reason, default: 0] += 1
                if event.seed != nil { summary.seeded += 1 }
            }
            if allowLaneLog("reset|\(Self.describe(subject))|\(event.peer)", now: now) {
                logLaneLine(
                    "lanes: reset \(Self.describe(subject)) for \(peer): "
                        + "reason=\(event.reason.rawValue) parts=\(event.parts) bytes=\(event.bytes)"
                        + (event.seed.map { " seed=\($0.rawValue)" } ?? ""))
            }
        }
    }

    private func emitResetSummary(peer: String, _ summary: ResetSummary, now: Date) {
        let seconds = Int(now.timeIntervalSince(summary.start).rounded())
        let reasons = [LaneResetReason.firstAttach, .staleCursor, .missingChunks, .budget]
            .map { "\($0.rawValue)=\(summary.reasons[$0] ?? 0)" }.joined(separator: " ")
        // B9 W2, only when there were any: seeded resets, and chunks sent as references.
        var seeding = summary.seeded > 0 ? "seeded=\(summary.seeded) " : ""
        if summary.refs > 0 { seeding += "refs=\(summary.refs) refBytes=\(summary.refBytes) " }
        logLaneLine(
            "lanes: resets for \(Self.peerLabel(peer)) in \(seconds)s: resets=\(summary.resets) "
                + "lanes=\(summary.lanes.count) bytes=\(summary.bytes) \(reasons) " + seeding
                + "deferred=\(summary.deferred) promoted=\(summary.promoted) "
                + "missingBytes=\(summary.missingBytes)")
    }

    /// Ends summary windows that elapsed, and forgets limiter entries older than they need be.
    private func flushResetLogs(now: Date) {
        for (peer, summary) in resetSummaries
        where now.timeIntervalSince(summary.start) >= Self.resetSummaryInterval {
            emitResetSummary(peer: peer, summary, now: now)
            resetSummaries[peer] = nil
        }
        laneLogLast = laneLogLast.filter {
            now.timeIntervalSince($0.value) < Self.resetSummaryInterval
        }
    }

    /// An ack named chunks missing: one line per lane and peer per `resetLogInterval`.
    private func logMissingChunks(_ subject: LaneSubject, peer: String, ids: [String]) {
        let now = environment.clock.now()
        // Canary 1041: every missing-chunk send counts in the peer's window, logged or not.
        let bytes = served[subject]?.publisher.missingChunkBytes(ids) ?? 0
        updateResetSummary(peer, now: now) { $0.missingBytes += bytes }
        guard allowLaneLog("missing|\(Self.describe(subject))|\(peer)", now: now) else { return }
        logLaneLine(
            "lanes: \(Self.describe(subject)) for \(Self.peerLabel(peer)) "
                + "missing chunks=\(ids.count) bytes=\(bytes)")
    }

    // MARK: - Outboxes (memory brief F)

    /// What a sealed frame's reservation settles to on top of its ciphertext: the envelope and
    /// frame header around it.
    static let frameHeaderBytes = 1024

    /// What one production call admitted, per peer: a reservation for every frame the publisher
    /// was allowed to produce, in the order it asked, and the first refusal and why. Built from
    /// the outboxes before the call, so the publisher's `admit` touches nothing of the actor's
    /// while `served` is being mutated.
    private final class LaneAdmissions {
        enum Refusal: Equatable {
            /// The outbox already holds `outboxWindow` frames.
            case window
            /// The peer or the process budget would pass its bulk limit (or a wait for it is out).
            case budget(bytes: Int)
            /// The follower has no outbox to queue into.
            case noOutbox
            /// The follower's first reset waits for one of its peer's slots
            /// (`HydrangeaNodeLanesEnvironment.maxConcurrentFirstResets`): nothing is produced.
            case firstResetCap
            /// A mirror's frame would pass the mirror ceiling, or the budget refused it (B9): no
            /// budget wait, the tick's backstop asks again.
            case mirrorCeiling
        }

        struct Peer {
            var account: OutboundByteAccount
            /// Frames the window still takes.
            var room: Int
            /// A budget wait's grant, spent first.
            var granted: ByteReservation?
            /// A budget wait is out: the budget would refuse (this account's requests queue).
            var waiting: Bool
            /// The follower's first reset has no slot yet: everything is refused.
            var gated = false
            /// It follows as a mirror (B9): admitted only under the mirror ceiling.
            var mirror = false
            var admitted = 0
        }

        private(set) var peers: [String: Peer]
        private var reservations: [String: [ByteReservation]] = [:]
        private(set) var refused: [String: Refusal] = [:]
        /// The largest bulk admission the budget can ever make; a bigger frame goes alone.
        let bulkCap: Int
        /// The mirror ceiling (B9): a mirror's device charge, and the process's, stay under these.
        let mirrorCeiling: (peer: Int, process: Int)
        /// The process's charge, read once in a call when a mirror first asks, then moved with
        /// every reservation the call makes.
        private let processCharge: () -> Int
        private var processCharged: Int?

        init(
            peers: [String: Peer], bulkCap: Int,
            mirrorCeiling: (peer: Int, process: Int) = (.max, .max),
            processCharge: @escaping () -> Int = { 0 }
        ) {
            self.peers = peers
            self.bulkCap = bulkCap
            self.mirrorCeiling = mirrorCeiling
            self.processCharge = processCharge
        }

        /// `LanePublisher.Admission`: reserves `bytes` for `peer`'s next frame, or refuses.
        func admit(_ peer: String, _ bytes: Int) -> Bool {
            guard var state = peers[peer] else { return refuse(peer, .noOutbox) }
            guard !state.gated else { return refuse(peer, .firstResetCap) }
            guard state.room > 0 else { return refuse(peer, .window) }
            let wanted = max(0, bytes)
            // A mirror goes only under its ceiling, asked before any grant is spent (B9).
            if state.mirror, !underMirrorCeiling(state.account, wanted) {
                return refuse(peer, .mirrorCeiling)
            }
            guard !state.waiting else { return refuse(peer, .budget(bytes: wanted)) }
            var reservation: ByteReservation?
            if let granted = state.granted {
                state.granted = nil
                if granted.bytes >= wanted {
                    granted.settle(actual: wanted)
                    reservation = granted
                } else {
                    granted.release()
                }
            }
            var charging = false
            if reservation == nil {
                charging = true
                if wanted > bulkCap {
                    // No bulk admission is ever this large: the frame goes once the account can
                    // take the largest one, and grows past it (forced, and logged by the budget).
                    reservation = state.account.tryReserve(bulkCap)
                    reservation?.grow(by: wanted - bulkCap)
                } else {
                    reservation = state.account.tryReserve(wanted)
                }
            }
            guard let reservation else {
                peers[peer] = state
                // A mirror never waits for budget: it must not queue ahead of a standby's frame.
                return refuse(peer, state.mirror ? .mirrorCeiling : .budget(bytes: wanted))
            }
            state.room -= 1
            state.admitted += 1
            peers[peer] = state
            reservations[peer, default: []].append(reservation)
            if charging, let charged = processCharged { processCharged = charged + reservation.bytes }
            return true
        }

        /// Whether a mirror's frame of `bytes` keeps its device's charge under the peer ceiling
        /// and the process's under the process ceiling. A frame with nothing charged before it
        /// always goes, so a ceiling below one frame cannot wedge the mirror.
        private func underMirrorCeiling(_ account: OutboundByteAccount, _ bytes: Int) -> Bool {
            let charged = account.charged
            if charged > 0, bytes > mirrorCeiling.peer - charged { return false }
            let process = processCharged ?? processCharge()
            processCharged = process
            return process == 0 || bytes <= mirrorCeiling.process - process
        }

        private func refuse(_ peer: String, _ why: Refusal) -> Bool {
            if refused[peer] == nil { refused[peer] = why }
            return false
        }

        /// The reservations for the first `count` frames produced for `peer`, in order. Any
        /// beyond them (a frame admitted but not sealed) go back to the budget.
        func take(_ peer: String, count: Int) -> [ByteReservation] {
            let held = reservations.removeValue(forKey: peer) ?? []
            for extra in held.dropFirst(count) { extra.release() }
            return Array(held.prefix(count))
        }

        /// Releases every reservation no frame took, and hands back the unspent grants.
        func finish() -> [String: ByteReservation] {
            for (_, held) in reservations { for reservation in held { reservation.release() } }
            reservations.removeAll()
            return peers.compactMapValues(\.granted)
        }
    }

    /// The bulk admission ceiling of `environment.outboundBudget`.
    private var bulkAdmissionCap: Int {
        let budget = environment.outboundBudget
        return max(0, min(
            budget.peerLimit - budget.peerHeadroom, budget.processLimit - budget.processHeadroom))
    }

    /// Runs one producing call of `subject`'s publisher under admission: `body` gets the
    /// publisher, the `admit` to pass it, and the time. Nil when the lane is not served.
    private func produce<T>(
        _ subject: LaneSubject,
        _ body: (inout LanePublisher, LanePublisher.Admission, Date) -> T
    ) -> (frames: T, gate: LaneAdmissions)? {
        guard served[subject] != nil else { return nil }
        var peers: [String: LaneAdmissions.Peer] = [:]
        for (key, outbox) in outboxes where key.subject == subject && !outbox.closing {
            peers[key.peer] = LaneAdmissions.Peer(
                account: outbox.account, room: max(0, Self.outboxWindow - outbox.pending),
                granted: outbox.granted, waiting: outbox.waitingForBudget,
                gated: isFirstResetWaiting(subject, peer: key.peer), mirror: outbox.mirror)
            outboxes[key]?.granted = nil
        }
        let budget = environment.outboundBudget
        let gate = LaneAdmissions(
            peers: peers, bulkCap: bulkAdmissionCap,
            mirrorCeiling: (environment.mirrorPeerCeiling, environment.mirrorProcessCeiling),
            processCharge: { budget.snapshot().processCharged })
        let now = environment.clock.now()
        // Canary 1036: a new bulk reset does not start into a backlogged connection
        // (`LanePublisher.resetStartHeld`); the serve tick's backstop catches the follower up.
        // Once the backlog is under the threshold the held resets go one at a time per peer
        // (`advanceHeldResets`): released together they refilled the connection at once.
        var backlogs: [String: Int] = [:]
        var held: Set<String> = []
        for peer in peers.keys {
            if let backlog = connectionBacklog(peer) {
                backlogs[peer] = backlog
                held.insert(peer)
                continue
            }
            advanceHeldResets(peer)
            if let released = releasedReset(peer), released != subject { held.insert(peer) }
        }
        served[subject]!.publisher.resetStartHeld = held
        let heldBefore = served[subject]!.publisher.stats.resetStartsHeld
        let frames = body(&served[subject]!.publisher, gate.admit, now)
        if let stream = served[subject], stream.publisher.stats.resetStartsHeld > heldBefore {
            for peer in held.sorted()
            where stream.publisher.followers[peer]?.hasUnstartedReset == true {
                // One still in the first-reset line is released by its promotion instead.
                if releasedReset(peer) != subject, !isFirstResetWaiting(subject, peer: peer),
                    heldResetQueue[peer]?.contains(subject) != true
                {
                    heldResetQueue[peer, default: []].append(subject)
                }
                if let backlog = backlogs[peer] {
                    noteBacklogDeferral("reset", peer: peer, backlog: backlog, now: now)
                }
            }
        }
        return (frames, gate)
    }

    /// After a producing call's frames were queued: unspent grants go back to their outbox,
    /// unused reservations to the budget; a refused follower is parked (and waits for budget
    /// when that is what refused it), an admitted one is no longer.
    private func settleAdmissions(_ subject: LaneSubject, _ gate: LaneAdmissions) {
        for (peer, grant) in gate.finish() {
            let key = OutboxKey(subject: subject, peer: peer)
            if outboxes[key] != nil, outboxes[key]?.granted == nil {
                outboxes[key]?.granted = grant
            } else {
                grant.release()
            }
        }
        for (peer, state) in gate.peers {
            let key = OutboxKey(subject: subject, peer: peer)
            guard var outbox = outboxes[key] else { continue }
            if gate.refused[peer] == .firstResetCap {
                // Waiting for a first-reset slot: neither a refusal nor a park; the slot's
                // release catches the follower up.
                releaseIdleGrant(key)
                continue
            }
            if let refusal = gate.refused[peer] {
                stats.outboxRefusals += 1
                outbox.refusals += 1
                if refusal == .mirrorCeiling { stats.mirrorCeilingRefusals += 1 }
                if !outbox.parked {
                    outbox.parked = true
                    stats.outboxParks += 1
                }
                outboxes[key] = outbox
                if case .budget(let bytes) = refusal { startBudgetWait(key, bytes: bytes) }
            } else if outbox.parked, state.admitted > 0 {
                outbox.parked = false
                stats.outboxReadmits += 1
                outboxes[key] = outbox
            } else if outbox.parked, served[subject]?.publisher.isParked(peer) != true {
                // Nothing left to produce (a later call took it): not parked any more.
                outbox.parked = false
                outboxes[key] = outbox
            }
            releaseIdleGrant(key)
        }
        // A reset (a budget reset among them) restarts the session's native tail.
        noteResets(subject)
        logResets(subject)
    }

    /// Waits on the follower's account for the bytes it was refused; the grant is spent on the
    /// next admission and the follower caught up at once. One wait per outbox; cancelled with it.
    private func startBudgetWait(_ key: OutboxKey, bytes: Int) {
        guard !stopped, var outbox = outboxes[key], outbox.budgetWait == nil else { return }
        let generation = outbox.generation
        let account = outbox.account
        let wanted = min(max(0, bytes), bulkAdmissionCap)
        outbox.budgetWait = Task { [weak self] in
            let grant = await account.reserve(wanted)
            await self?.budgetGranted(key, generation: generation, grant)
        }
        outboxes[key] = outbox
    }

    private func budgetGranted(_ key: OutboxKey, generation: UInt64, _ grant: ByteReservation?) {
        guard var outbox = outboxes[key], outbox.generation == generation else {
            grant?.release()
            return
        }
        outbox.budgetWait = nil
        guard let grant else {
            // The account was closed (or the wait cancelled): the next admission asks a live
            // one, from the tick's backstop.
            if outbox.account.isClosed {
                outbox.account = environment.outboundBudget.account(peer: key.peer)
            }
            outboxes[key] = outbox
            return
        }
        outbox.granted?.release()
        outbox.granted = grant
        outboxes[key] = outbox
        catchUp(key)
        releaseIdleGrant(key)
        resumePacedPump(key)
    }

    /// A grant is kept only for a follower that still has something to produce.
    private func releaseIdleGrant(_ key: OutboxKey) {
        guard outboxes[key]?.granted != nil,
            served[key.subject]?.publisher.isParked(key.peer) != true
        else { return }
        outboxes[key]?.granted?.release()
        outboxes[key]?.granted = nil
    }

    /// Produces what a parked follower is owed, for as long as its admission allows.
    private func catchUp(_ key: OutboxKey) {
        guard !stopped, outboxes[key]?.closing == false,
            served[key.subject]?.publisher.isParked(key.peer) == true
        else { return }
        let peer = key.peer
        guard let made = produce(key.subject, { publisher, admit, now in
            publisher.catchUp(peer: peer, now: now, admit: admit)
        }) else { return }
        enqueue(key.subject, peer: peer, made.frames, made.gate)
        settleAdmissions(key.subject, made.gate)
    }

    private func deliver(
        _ subject: LaneSubject, _ frames: [String: [LaneFrame]], _ gate: LaneAdmissions?
    ) {
        for (peer, list) in frames { enqueue(subject, peer: peer, list, gate) }
    }

    /// Queues `frames` for `peer`, each with the reservation `gate` made for it (in order). A
    /// sealed frame's reservation settles to its real size; others keep their estimate.
    private func enqueue(
        _ subject: LaneSubject, peer: String, _ frames: [LaneFrame], _ gate: LaneAdmissions?
    ) {
        let key = OutboxKey(subject: subject, peer: peer)
        let reservations = gate?.take(peer, count: frames.count) ?? []
        guard outboxes[key] != nil else {
            for reservation in reservations { reservation.release() }
            return
        }
        for (index, frame) in frames.enumerated() {
            let reservation = index < reservations.count ? reservations[index] : nil
            if let sealed = frame.sealedOps {
                reservation?.settle(
                    actual: sealed.count + (frame.traceTail?.count ?? 0) + Self.frameHeaderBytes)
            }
            push(key, OutboxItem(frame: frame, reservation: reservation))
        }
    }

    private func push(_ key: OutboxKey, _ item: OutboxItem) {
        guard var outbox = outboxes[key] else {
            item.reservation?.release()
            return
        }
        outbox.queued += 1
        outbox.queuedBytes += Self.outboxPayloadBytes(item.frame)
        outbox.peakPendingBytes = max(outbox.peakPendingBytes, outbox.queuedBytes - outbox.sentBytes)
        outbox.peakPendingFrames = max(outbox.peakPendingFrames, outbox.pending)
        if let waiter = outbox.waiter {
            // The drain is idle: hand the frame straight to it.
            outbox.waiter = nil
            outbox.inSinkReserved = item.reservation?.bytes ?? 0
            outboxes[key] = outbox
            waiter.resume(returning: item)
        } else {
            outbox.items.append(item)
            outboxes[key] = outbox
        }
    }

    /// The drain's next frame: nil once the outbox was superseded or removed, or it is closing
    /// and empty. Waits while it is empty.
    private func nextItem(_ key: OutboxKey, generation: UInt64) async -> OutboxItem? {
        guard var outbox = outboxes[key], outbox.generation == generation else { return nil }
        if !outbox.items.isEmpty {
            // At most `outboxWindow` admitted frames (plus header-sized ones) wait here.
            let item = outbox.items.removeFirst()
            outbox.inSinkReserved = item.reservation?.bytes ?? 0
            outboxes[key] = outbox
            return item
        }
        if outbox.closing { return nil }
        return await withCheckedContinuation { continuation in
            outboxes[key]?.waiter = continuation
        }
    }

    /// The payload bytes a frame holds in memory while it waits in an outbox.
    private static func outboxPayloadBytes(_ frame: LaneFrame) -> Int {
        (frame.sealedOps?.count ?? 0) + (frame.traceTail?.count ?? 0)
    }

    /// Every open outbox's depth, reservation and high-water marks, for the process footprint
    /// line.
    func outboxDiagnostics() -> [HydrangeaLaneOutboxSnapshot] {
        let now = environment.clock.now()
        return outboxes.map { key, outbox in
            // The frame in the sink is the oldest this outbox holds: the rest queued behind it.
            let inSinkSince = sinkCalls[outbox.generation]?.startedAt
            return HydrangeaLaneOutboxSnapshot(
                lane: Self.outboxLaneLabel(key.subject), peer: String(key.peer.prefix(16)),
                pendingFrames: outbox.pending,
                pendingBytes: outbox.queuedBytes - outbox.sentBytes,
                queuedBytes: outbox.queuedBytes, sentBytes: outbox.sentBytes,
                peakPendingFrames: outbox.peakPendingFrames,
                peakPendingBytes: outbox.peakPendingBytes,
                reservedBytes: outbox.reservedBytes,
                parked: outbox.parked || outbox.waitingForBudget,
                admissionsRefused: outbox.refusals,
                oldestQueuedAgeMs: inSinkSince.map {
                    max(0, Int((now.timeIntervalSince($0) * 1000).rounded()))
                })
        }
    }

    /// What one followed lane's re-attaches have cost: how many, the last reason, and the resets
    /// its replica refused to verify (`rejectedSeen`: the replica's count when last noted).
    private struct FollowerResetCounters {
        var reattaches = 0
        var lastReason: String?
        var rejectedSeen = 0
    }

    private var followerResets: [LaneSubject: FollowerResetCounters] = [:]

    /// How often a lane's stream ended or was refused, and why last (`laneResets`' `ended=`,
    /// `refused=`, `end=`), kept past the lane's teardown: a lane served for two minutes and gone
    /// has no follower record left to read (the 1035 soak's CAAF084B cycle).
    private struct LaneEndCounters {
        var ended = 0
        var refused = 0
        var lastEnd: String?
        var lastAttach: String?
    }

    /// Serving side, per lane and follower peer.
    private var servedEnds: [OutboxKey: LaneEndCounters] = [:]
    /// Following side, per lane.
    private var followedEnds: [LaneSubject: LaneEndCounters] = [:]
    private static let maxEndCounters = 512

    /// A stream this host serves ended for `peer` (`cause`: why), was refused, or attached.
    /// Logged once per lane, peer and cause per `resetLogInterval`.
    private func noteServedEnd(
        _ subject: LaneSubject, peer: String, cause: String, refused: Bool = false
    ) {
        let key = OutboxKey(subject: subject, peer: peer)
        if servedEnds[key] == nil, servedEnds.count >= Self.maxEndCounters,
            let drop = servedEnds.keys.first
        {
            servedEnds[drop] = nil
        }
        var counters = servedEnds[key] ?? LaneEndCounters()
        if refused { counters.refused += 1 } else { counters.ended += 1 }
        counters.lastEnd = cause
        servedEnds[key] = counters
        let now = environment.clock.now()
        guard allowLaneLog("end|\(Self.describe(subject))|\(peer)|\(cause)", now: now) else { return }
        logLaneLine(
            "lanes: \(Self.describe(subject)) \(refused ? "refused" : "ended") for "
                + "\(Self.peerLabel(peer)): \(cause) (ended=\(counters.ended) refused=\(counters.refused))")
    }

    /// A follower's attach outcome on a lane this host serves: `resume` from its cursor or
    /// `reset:<reason>`, at the lane's epoch.
    private func noteServedAttach(
        _ subject: LaneSubject, peer: String, role: LaneFollowRole, outcome: String, epoch: UInt64?
    ) {
        let key = OutboxKey(subject: subject, peer: peer)
        if servedEnds[key] == nil, servedEnds.count >= Self.maxEndCounters,
            let drop = servedEnds.keys.first
        {
            servedEnds[drop] = nil
        }
        var counters = servedEnds[key] ?? LaneEndCounters()
        counters.lastAttach = outcome
        // Canary 1041: an end or refusal before this attach is no longer the lane's latest
        // event; `end=` reads `none` until the next one (the counts keep the history).
        counters.lastEnd = nil
        servedEnds[key] = counters
        let now = environment.clock.now()
        guard allowLaneLog("attach|\(Self.describe(subject))|\(peer)|\(outcome)", now: now) else { return }
        logLaneLine(
            "lanes: \(Self.describe(subject)) attach from \(Self.peerLabel(peer)) role=\(role.rawValue) "
                + "outcome=\(outcome) epoch=\(epoch.map(String.init) ?? "none")")
    }

    /// A lane this host follows ended, or this host stopped following it (`cause`).
    private func noteFollowedEnd(_ subject: LaneSubject, cause: String) {
        if followedEnds[subject] == nil, followedEnds.count >= Self.maxEndCounters,
            let drop = followedEnds.keys.first
        {
            followedEnds[drop] = nil
        }
        var counters = followedEnds[subject] ?? LaneEndCounters()
        counters.ended += 1
        counters.lastEnd = cause
        followedEnds[subject] = counters
    }

    /// A served lane nobody came back to was torn down after `idleGrace`: its ring and epoch are
    /// gone, so the next follower, whatever cursor it holds, is reset.
    private func noteLaneIdleTeardown(_ subject: LaneSubject) {
        let now = environment.clock.now()
        guard allowLaneLog("idle|\(Self.describe(subject))", now: now) else { return }
        logLaneLine(
            "lanes: \(Self.describe(subject)) idle past \(Int(Self.idleGrace)) s, torn down (ring and "
                + "epoch dropped; the next attach resets)")
    }

    private func noteReattach(_ subject: LaneSubject, reason: String, rejected: Int? = nil) {
        var counters = followerResets[subject] ?? FollowerResetCounters()
        counters.reattaches += 1
        counters.lastReason = reason
        if let rejected { counters.rejectedSeen = rejected }
        followerResets[subject] = counters
    }

    /// Per lane, how many resets this host began for each follower (`resetsSent`, on the serving
    /// side), and how many times it re-attached a lane it follows, with the last reason and the
    /// resets its replica rejected (the following side). Only lanes that reset more than once,
    /// re-attached or rejected a reset: a healthy lane resets once on its first attach. A loop
    /// shows as a number that climbs between footprint lines.
    func laneResetDiagnostics() -> [HydrangeaLaneResetSnapshot] {
        var out: [HydrangeaLaneResetSnapshot] = []
        var listed = Set<OutboxKey>()
        for (subject, stream) in served {
            for (peer, follower) in stream.publisher.followers {
                let ends = servedEnds[OutboxKey(subject: subject, peer: peer)]
                guard follower.resetsBegun > 1 || (ends?.ended ?? 0) + (ends?.refused ?? 0) > 0
                else { continue }
                listed.insert(OutboxKey(subject: subject, peer: peer))
                out.append(HydrangeaLaneResetSnapshot(
                    lane: Self.outboxLaneLabel(subject), peer: String(peer.prefix(16)),
                    serving: true, resetsSent: follower.resetsBegun, ended: ends?.ended ?? 0,
                    refused: ends?.refused ?? 0, lastEnd: ends?.lastEnd, lastAttach: ends?.lastAttach))
            }
        }
        // A lane torn down (or a follower gone) keeps its counters: the cycle that ends a lane
        // every two minutes shows here, not in a follower record that no longer exists.
        for (key, ends) in servedEnds where !listed.contains(key) && ends.ended + ends.refused > 0 {
            out.append(HydrangeaLaneResetSnapshot(
                lane: Self.outboxLaneLabel(key.subject), peer: String(key.peer.prefix(16)),
                serving: true, ended: ends.ended, refused: ends.refused, lastEnd: ends.lastEnd,
                lastAttach: ends.lastAttach))
        }
        for (subject, follow) in followed {
            let counters = followerResets[subject]
            let rejected = follow.replica.resetsRejected
            let ends = followedEnds[subject]
            guard (counters?.reattaches ?? 0) > 0 || rejected > 0 || (ends?.ended ?? 0) > 0
            else { continue }
            out.append(HydrangeaLaneResetSnapshot(
                lane: Self.outboxLaneLabel(subject), peer: String(follow.owner.prefix(16)),
                serving: false, resetsRejected: rejected, reattaches: counters?.reattaches ?? 0,
                lastReattachReason: counters?.lastReason, ended: ends?.ended ?? 0,
                lastEnd: ends?.lastEnd))
        }
        return out.sorted { ($0.lane, $0.peer, $0.serving ? 0 : 1) < ($1.lane, $1.peer, $1.serving ? 0 : 1) }
    }

    private static func outboxLaneLabel(_ subject: LaneSubject) -> String {
        switch subject {
        case .projectRoot(let projectUUID, _): "root:\(projectUUID.uuidString.prefix(8))"
        case .session(let sessionID): "session:\(sessionID.rawValue.prefix(8))"
        case .lease(let leaseID): "lease:\(leaseID.uuidString.prefix(8))"
        }
    }

    /// Frames queued for `peer`'s outbox on `subject` and not yet taken by its sink.
    private func outboxDepth(_ subject: LaneSubject, peer: String) -> Int {
        outboxes[OutboxKey(subject: subject, peer: peer)]?.pending ?? 0
    }

    /// Whether `peer`'s outbox on `subject` would refuse its next frame: its window is full, it
    /// waits for budget, or its first reset waits for a slot (its admission refuses everything,
    /// so a pump reads nothing for it: native bytes, transcript events or the trace tail).
    private func outboxSaturated(_ subject: LaneSubject, peer: String) -> Bool {
        if isFirstResetWaiting(subject, peer: peer) { return true }
        guard let outbox = outboxes[OutboxKey(subject: subject, peer: peer)] else { return false }
        return outbox.pending >= Self.outboxWindow || outbox.waitingForBudget
    }

    /// A paced session's outbox drained to half its window: pump it again now rather than at the
    /// next tick, so a link that keeps up streams at its own pace.
    private func resumePacedPump(_ key: OutboxKey) {
        guard case .session(let sessionID) = key.subject, pacedSessions.contains(sessionID),
            !resumingPumps.contains(sessionID), !stopped,
            outboxDepth(key.subject, peer: key.peer) <= Self.outboxWindow / 2
        else { return }
        resumingPumps.insert(sessionID)
        Task { [weak self] in await self?.runResumedPump(sessionID) }
    }

    private func runResumedPump(_ sessionID: SessionID) async {
        resumedPumps += 1
        await pumpSession(sessionID)
        resumingPumps.remove(sessionID)
    }

    /// Opens `peer`'s outbox on `subject`, superseding any it had: the old one's queued frames
    /// are dropped and their bytes released, its drain resumes with nothing, and at most the one
    /// frame already in its sink still goes out (stale; the follower ignores ops at or below its
    /// cursor). The new attach replays through the catch-up, under admission.
    private func openOutbox(
        _ subject: LaneSubject, peer: String, sink: @escaping @Sendable (LaneFrame) async -> Bool,
        mirror: Bool = false
    ) {
        let key = OutboxKey(subject: subject, peer: peer)
        removeOutbox(key)
        lastOutboxGeneration += 1
        let generation = lastOutboxGeneration
        outboxes[key] = Outbox(
            generation: generation, account: environment.outboundBudget.account(peer: peer),
            mirror: mirror)
        Task { [weak self] in
            while let item = await self?.nextItem(key, generation: generation) {
                let call = LaneSinkCall(reservation: item.reservation)
                guard await self?.sinkStarted(key, generation: generation, call) == true else {
                    item.reservation?.release()
                    break
                }
                // Nil: the peer went (`peerGone`) with the frame still in the sink, which already
                // released its bytes; the sink may still finish, unwatched.
                guard let delivered = await call.run(sink, item.frame) else { break }
                // Charge, then release: the connection's send has counted these bytes in flight
                // on the same account by now.
                item.reservation?.release()
                guard delivered else {
                    await self?.sinkClosed(key, generation: generation)
                    break
                }
                await self?.outboxSent(
                    key, generation: generation, bytes: Self.outboxPayloadBytes(item.frame))
            }
            await self?.outboxEnded(key, generation: generation)
        }
    }

    /// The frame each drain has in its sink, by outbox generation: what `peerGone` cancels, and
    /// what the footprint line ages.
    private var sinkCalls: [UInt64: LaneSinkCall] = [:]

    /// One frame handed to a sink. Settles once: with what the sink returned, or with nil when
    /// `cancel` comes first, which also releases the frame's reservation. The sink runs in its own
    /// task (cancelled with the call, for a sink that honours it) so the drain need not wait on a
    /// sink that never returns.
    private final class LaneSinkCall: @unchecked Sendable {
        private let lock = NSLock()
        private let reservation: ByteReservation?
        private var settled = false
        private var waiter: CheckedContinuation<Bool?, Never>?
        private var task: Task<Void, Never>?
        /// When the drain handed the frame over (the lanes actor's clock; read and written there).
        var startedAt: Date?

        init(reservation: ByteReservation?) { self.reservation = reservation }

        func run(_ sink: @escaping @Sendable (LaneFrame) async -> Bool, _ frame: LaneFrame) async
            -> Bool?
        {
            await withCheckedContinuation { continuation in
                let cancelled = lock.withLock { () -> Bool in
                    if settled { return true }
                    waiter = continuation
                    return false
                }
                if cancelled {
                    continuation.resume(returning: nil)
                    return
                }
                // Canary 1036: the frame's own reservation, held until the sink returns, is not
                // charged a second time by the connection's control admission of that frame.
                let task = ByteReservation.$handingOff.withValue(reservation) {
                    Task { [self] in
                        let delivered = await sink(frame)
                        settle(delivered)
                    }
                }
                lock.withLock { self.task = task }
            }
        }

        /// Cancels the call unless it already settled; returns whether this cancelled it.
        func cancel() -> Bool {
            guard settle(nil) else { return false }
            reservation?.release()
            lock.withLock { task }?.cancel()
            return true
        }

        @discardableResult
        private func settle(_ value: Bool?) -> Bool {
            let (won, waiter) = lock.withLock { () -> (Bool, CheckedContinuation<Bool?, Never>?) in
                guard !settled else { return (false, nil) }
                settled = true
                defer { self.waiter = nil }
                return (true, self.waiter)
            }
            waiter?.resume(returning: value)
            return won
        }
    }

    /// Records the drain's next sink call; false once its outbox was removed meanwhile.
    private func sinkStarted(_ key: OutboxKey, generation: UInt64, _ call: LaneSinkCall) -> Bool {
        guard outboxes[key]?.generation == generation else { return false }
        call.startedAt = environment.clock.now()
        sinkCalls[generation] = call
        return true
    }

    /// Every connection from `peer` has ended (`SyncHost` saw its last one close). Its outboxes
    /// go: queued frames and grants are released as on any removal, and the frame each sink still
    /// holds is cancelled and its bytes released now rather than when (if ever) that sink returns.
    /// Its followers are detached; a later `laneFollow` opens a fresh outbox. Idempotent, and
    /// harmless after the sinks themselves reported the connection closed: that path removes the
    /// same outboxes and finds nothing left here.
    func peerGone(_ peer: String) {
        for key in Array(outboxes.keys) where key.peer == peer {
            removeOutbox(key, cancellingSink: true)
            detach(key.subject, peer: peer)
        }
        // B9 W2: nothing more is coming to it, and what it acked is asked afresh.
        followerChunks.forget(peer: peer)
    }

    private func outboxSent(_ key: OutboxKey, generation: UInt64, bytes: Int) {
        sinkCalls[generation] = nil
        guard var outbox = outboxes[key], outbox.generation == generation else { return }
        outbox.sent += 1
        outbox.sentBytes += bytes
        if bytes > 0 { outbox.sentPayloadFrames += 1 }
        outbox.inSinkReserved = 0
        outboxes[key] = outbox
        let sent = outbox.sent
        if var waiters = outboxWaiters[generation] {
            for waiter in waiters where waiter.count <= sent { waiter.continuation.resume() }
            waiters.removeAll { $0.count <= sent }
            outboxWaiters[generation] = waiters.isEmpty ? nil : waiters
        }
        // The window has room again: a parked follower takes the next of what it is owed.
        if !outbox.waitingForBudget, outbox.pending < Self.outboxWindow { catchUp(key) }
        resumePacedPump(key)
    }

    /// The drain of an outbox generation is over. A closing outbox that drained goes; whoever
    /// waited on that generation stops waiting.
    private func outboxEnded(_ key: OutboxKey, generation: UInt64) {
        if outboxes[key]?.generation == generation { removeOutbox(key) }
        for waiter in outboxWaiters.removeValue(forKey: generation) ?? [] { waiter.continuation.resume() }
    }

    /// Removes `key`'s outbox: queued frames are dropped and their reservations released, the
    /// budget wait cancelled, the drain resumed with nothing, and its waiters let go. The frame
    /// already in the sink keeps its reservation until the sink returns (a superseded outbox's
    /// last frame still goes out), unless `cancellingSink`: the peer is gone, so the call is
    /// cancelled and its bytes released here, once (`LaneSinkCall.cancel`).
    private func removeOutbox(_ key: OutboxKey, cancellingSink: Bool = false) {
        guard let outbox = outboxes.removeValue(forKey: key) else { return }
        if let call = sinkCalls.removeValue(forKey: outbox.generation), cancellingSink,
           call.cancel()
        {
            stats.outboxFramesCancelled += 1
        }
        stats.outboxFramesCancelled += outbox.items.count
        for item in outbox.items { item.reservation?.release() }
        outbox.budgetWait?.cancel()
        outbox.granted?.release()
        outbox.waiter?.resume(returning: nil)
        for waiter in outboxWaiters.removeValue(forKey: outbox.generation) ?? [] {
            waiter.continuation.resume()
        }
    }

    /// Waits until every frame queued so far for `subject` has been handed to its sinks.
    private func waitForOutboxes(_ subject: LaneSubject) async {
        for key in outboxes.keys where key.subject == subject {
            // Read afresh after every wait: an outbox replaced or closed meanwhile has no waiter.
            guard let outbox = outboxes[key], outbox.sent < outbox.queued else { continue }
            await withCheckedContinuation { continuation in
                outboxWaiters[outbox.generation, default: []].append((outbox.queued, continuation))
            }
        }
    }

    private func sinkClosed(_ key: OutboxKey, generation: UInt64) {
        sinkCalls[generation] = nil
        guard outboxes[key]?.generation == generation else { return }
        if served[key.subject]?.publisher.followers[key.peer] != nil {
            noteServedEnd(key.subject, peer: key.peer, cause: "sink-closed")
        }
        detach(key.subject, peer: key.peer)
    }

    private func detach(_ subject: LaneSubject, peer: String) {
        removeOutbox(OutboxKey(subject: subject, peer: peer))
        served[subject]?.publisher.detach(peer: peer)
        // A lane with no follower is not watched: its owner pays nothing beyond phase 2.
        if served[subject]?.publisher.isEmpty == true, served[subject]?.idleSince == nil {
            served[subject]?.idleSince = environment.clock.now()
        }
        refreshTapWatch()
        // Its first-reset slot (or place in the line) goes, and the next waiting lane starts.
        dropFirstReset(subject, peer: peer)
        advanceFirstResets(peer)
    }

    /// Tells every follower the stream is over, then drops it. What a follower's outbox still
    /// held is dropped (its bytes released): the end frame goes next, and the outbox closes once
    /// its drain has sent it.
    private func end(_ subject: LaneSubject, reason: LaneEndReason) {
        guard let stream = served[subject] else { return }
        for peer in stream.publisher.followers.keys {
            noteServedEnd(subject, peer: peer, cause: "end:\(reason.rawValue)")
            let key = OutboxKey(subject: subject, peer: peer)
            guard var outbox = outboxes[key] else { continue }
            stats.outboxFramesCancelled += outbox.items.count
            for item in outbox.items { item.reservation?.release() }
            outbox.queued -= outbox.items.count
            outbox.queuedBytes -= outbox.items.reduce(0) { $0 + Self.outboxPayloadBytes($1.frame) }
            outbox.items.removeAll()
            outbox.budgetWait?.cancel()
            outbox.budgetWait = nil
            outbox.granted?.release()
            outbox.granted = nil
            outbox.parked = false
            outboxes[key] = outbox
            push(key, OutboxItem(
                frame: LaneFrame(
                    subject: subject, epoch: stream.publisher.cursor.epoch, frameSeq: 0,
                    ownerGeneration: stream.publisher.ownerGeneration, end: LaneEnd(reason: reason)),
                reservation: nil))
            outboxes[key]?.closing = true
        }
        tearDown(subject)
    }

    private func tearDown(_ subject: LaneSubject) {
        guard let stream = served.removeValue(forKey: subject) else { return }
        stream.watch?.cancel()
        stream.flush?.cancel()
        // B9 W2: what it claimed or had in flight to any device is not coming.
        followerChunks.forget(lane: subject)
        if case .projectRoot(let namespace, _) = subject {
            // Nobody streams this root any more: its implicit holds go back now.
            Task { [weak self] in await self?.releaseImplicitLocks(namespace) }
        }
        // A closing outbox keeps draining its end frame; every other one goes now.
        for key in Array(outboxes.keys)
        where key.subject == subject && outboxes[key]?.closing != true {
            removeOutbox(key)
        }
        refreshTapWatch()
    }

    // MARK: - The live transcript tap (B5 §3.5)

    /// Served sessions with a standby that takes the transcript or the trace tail: the ones the
    /// tap watches (the trace notes recorded events on it too).
    private func refreshTapWatch() {
        guard let tap = environment.transcriptTap else { return }
        var sessions = Set<SessionID>()
        for (subject, stream) in served
        where !stream.publisher.transcriptCursors.isEmpty || stream.publisher.wantsTraceTail {
            if case .session(let id) = subject { sessions.insert(id) }
        }
        if sessions != tap.watchedSessions { tap.setWatched(sessions) }
    }

    /// One closed window: every session that appended events in it sends them (and its native
    /// file's new bytes) to its standbys now.
    func pumpTapped() async {
        guard let tap = environment.transcriptTap, !stopped else { return }
        let sessions = tap.take()
        guard !sessions.isEmpty else { return }
        stats.tappedPumps += 1
        for id in sessions.sorted(by: { $0.rawValue < $1.rawValue }) {
            await pumpSession(id)
        }
    }

    private func nextEpoch() -> UInt64 {
        let millis = UInt64(max(0, environment.clock.now().timeIntervalSince1970 * 1000))
        lastEpoch = max(millis, lastEpoch + 1)
        return lastEpoch
    }

    /// The publisher's counters for a served lane. Read by tests and the drills.
    func servedStats(_ subject: LaneSubject) -> LanePublisherStats? {
        served[subject]?.publisher.stats
    }

    func servedCursor(_ subject: LaneSubject) -> LaneCursor? { served[subject]?.publisher.cursor }

    /// Capture same-tick owner edits before forming the remote command's exact barrier.
    func leaseExecCursor(_ session: SessionID) async -> UInt64? {
        let subject = LaneSubject.session(sessionID: session)
        if served[subject] == nil {
            guard let worktree = await environment.delegate.sessionWorktree(session),
                let key = await environment.laneKey(worktree.projectUUID, nil) else { return nil }
            await startServing(subject, path: worktree.path,
                               ownerGeneration: worktree.ownerGeneration, key: key)
        }
        await flushNow(subject, scope: nil)
        return served[subject]?.publisher.cursor.opSeq
    }
    func servedTreeID(_ subject: LaneSubject) -> String? { served[subject]?.publisher.treeID }
    var servedSubjects: Set<LaneSubject> { Set(served.keys) }

    // MARK: - Following

    private struct Desired {
        var owner: String
        var projectUUID: UUID
        var ownerGeneration: UInt64?
        var repo: String?
        var branch: String?
        var tree: URL?
        var role: LaneFollowRole = .follower
        var writeBackSession: SessionID?
        /// The owner's summary names this host its standby (B6's election), rather than naming
        /// nobody while this host's "Standby Mac" is itself: only then is the lane staged.
        var elected = false
        /// The worktree the session lane carries for its group (one lane per worktree).
        var laneGroup: SessionLaneGroup?
    }

    private func desiredFollows() async -> [LaneSubject: Desired] {
        let local = environment.localDeviceID()
        let pin = await environment.standbyDeviceID()
        var desired: [LaneSubject: Desired] = [:]
        let projects = await environment.delegate.convergenceProjects()
        var candidates: [HydrangeaStandbyCandidate] = []
        if local != nil {
            // B6: the owner's summary names the session's elected standby; a summary naming none
            // falls back to this host's "Standby Mac" (B5). One lane per worktree: the sessions
            // in one worktree are followed under their lane owner (`planSessionLanes`).
            candidates = await environment.delegate.standbyCandidates()
            standbyCandidateSessions = Set(candidates.map(\.sessionID))
            standbyCandidateOwners = Dictionary(
                candidates.map { ($0.sessionID, $0.ownerDeviceID) }, uniquingKeysWith: { a, _ in a })
            standbyCandidateGenerations = Dictionary(
                candidates.map { ($0.sessionID, $0.ownerGeneration) }, uniquingKeysWith: { a, _ in a })
            for (candidate, group) in await planSessionLanes(candidates, local: local, pin: pin) {
                guard let projectUUID = candidate.projectUUID else { continue }
                let repo = projects.first { $0.namespaces.contains(projectUUID) }?.rootPath
                desired[.session(sessionID: candidate.sessionID)] = Desired(
                    owner: candidate.ownerDeviceID, projectUUID: projectUUID,
                    ownerGeneration: candidate.ownerGeneration, repo: repo,
                    branch: candidate.branch, role: .standby,
                    elected: candidate.standbyDeviceID != nil && candidate.standbyDeviceID == local,
                    laneGroup: group)
            }
        }
        await addLeaseFollows(to: &desired, projects: projects)
        if let local, await environment.delegate.followsRootLanes() {
            for project in projects {
                guard let writer = project.rootSourceDeviceID, writer != local else { continue }
                let namespaces = project.sourceNamespaces.isEmpty
                    ? [project.projectUUID] : project.sourceNamespaces
                for namespace in namespaces {
                    desired[.projectRoot(projectUUID: namespace, writerDeviceID: writer)] = Desired(
                        owner: writer, projectUUID: namespace, repo: project.rootPath,
                        tree: URL(fileURLWithPath: project.rootPath))
                }
            }
        }
        // B9 W1: one role per Mac per worktree group, standby, then lease, then mirror.
        await addMirrorFollows(
            to: &desired, candidates: candidates, local: local, pin: pin, projects: projects)
        return desired
    }

    private func followTick() async {
        let now = environment.clock.now()
        let desired = await desiredFollows()
        // Canary 1041: every candidate of one owner gone in a single pass is held for a retry.
        noteVanishedStandbyOwners(now: now)
        // Canary 1041: since when each peer has been connected, for `noteLaneRefused`.
        let up = await environment.connectedPeerIDs()
        ownerConnectedSince = ownerConnectedSince.filter { up.contains($0.key) }
        for peer in up where ownerConnectedSince[peer] == nil { ownerConnectedSince[peer] = now }
        // One lane per worktree: a lane whose session shares another member's lane now moves to
        // that member, tree and cursor and all; the lanes an earlier run kept for such sessions go.
        let (moving, moveTargets) = await rekeySharedLanes(desired)
        await collectEarlierLanes(desired)
        // Canary 1036: a hold for a reset in flight lasts only while the lane stays unwanted.
        unwantedHeldSince = unwantedHeldSince.filter { desired[$0.key] == nil && followed[$0.key] != nil }
        unwantedCompleteHeld = unwantedCompleteHeld.filter { unwantedHeldSince[$0] != nil }
        mirrorEndedSinceAttach = mirrorEndedSinceAttach.filter { followed[$0] != nil }
        standbyEndedSinceAttach = standbyEndedSinceAttach.filter { followed[$0] != nil }
        for (subject, follow) in followed {
            if follow.promoted, case .session(let id) = subject,
                let promoted = promotedSession(onLane: id),
                let adopted = promotions[promoted]?.adopted,
                !FileManager.default.fileExists(atPath: adopted.worktree.path)
            {
                // The activation failed and its cleanup removed the adopted worktree: start over
                // from a fresh lane (a reset) at the next pass.
                promotions[promoted] = nil
                promotionLanes[promoted] = nil
                forget(subject)
                continue
            }
            if follow.frozen && !follow.promoted { continue }
            // Moving to its worktree's lane owner on the next pass: not discarded meanwhile.
            if moving.contains(subject) { continue }
            let wanted = desired[subject]
            // A staged lane whose owner no longer names this host is set down (B6 slice 2).
            let demoted = follow.staging != nil && wanted?.elected != true
            // B9 W1: a mirror whose group this host now stands by for or leases, or a lane that
            // becomes a mirror, is opened again in its new role (their replicas' options differ),
            // over the same tree when the new role's is the same path (`switchRole`).
            let switching = wanted.map { ($0.role == .mirror) != (follow.role == .mirror) } ?? false
            if follow.role == .mirror, let wanted, wanted.role == .mirror, wanted.owner == follow.owner,
                wanted.ownerGeneration != follow.ownerGeneration
            {
                // B9: its owner stamped the session anew: the mirror keeps its tree and asks at the
                // new generation, and the owner resets it over the same files.
                followed[subject]?.ownerGeneration = wanted.ownerGeneration
                follow.replica.setOwnerGeneration(wanted.ownerGeneration)
                followed[subject]?.attached = false
                followed[subject]?.endedAt = nil
                continue
            }
            guard wanted?.owner != follow.owner
                || wanted?.ownerGeneration != follow.ownerGeneration || demoted || switching
            else { continue }
            // Canary 1041: its owner's candidates all vanished in one pass (an unreceived session
            // list read as empty): neither stopped, discarded nor set down while the hold lasts.
            if wanted == nil, heldForVanishedOwner(follow) { continue }
            if follow.promoted {
                // Adopted and activated here: the lane is the session's worktree now.
                if case .session(let id) = subject, let promoted = promotedSession(onLane: id) {
                    promotions[promoted] = nil
                    promotionLanes[promoted] = nil
                }
                forget(subject)
                continue
            }
            // Canary 1036: a mirror is not stopped as unwanted with its reset in flight while its
            // session is still in the ledger (not archived, removed or tombstoned) and mirrors are
            // on here: the reset finishes, and the next pass sets it down or stops it with the
            // tree complete. Bounded by `unwantedResetHoldLimit`.
            // Canary 1036b: a standby too. Its owner's election may name nobody for a pass (the
            // peer set aside at its grace with no other peer to try) and name it again the next;
            // stopping then threw the reset's tree and state away (`discard`), and the re-election
            // started over at `reset:first-attach` (octopus, every 12 min 02 s).
            if wanted == nil {
                let inFlight = resetInFlight(subject, follow)
                if follow.role == .mirror || follow.role == .standby, inFlight,
                    keepsUnwantedMidReset(subject, now: now)
                {
                    continue
                }
                // Canary 1037: a standby whose replica is complete is held the same way (the
                // election set atlas aside 66 s after its reset was acked and named nobody for a
                // pass; the stop threw 59 MB away and the re-election reset it all again). A
                // staged lane is set down instead, which keeps its tree as it is.
                if follow.role == .standby, !inFlight, follow.staging == nil,
                    follow.replica.cursor != nil,
                    keepsUnwantedMidReset(subject, now: now, complete: true)
                {
                    continue
                }
                let held = unwantedHeldSince[subject].map {
                    unwantedCompleteHeld.contains(subject)
                        ? " (kept \(Int(now.timeIntervalSince($0))) s)"
                        : " (kept \(Int(now.timeIntervalSince($0))) s for its reset in flight)"
                } ?? ""
                unwantedHeldSince[subject] = nil
                unwantedCompleteHeld.remove(subject)
                logLaneLine(
                    "lanes: stop \(Self.describe(subject)) unwanted: \(unwantedReason(subject, follow))"
                        + held)
            }
            noteFollowedEnd(
                subject,
                cause: "stop-sent:" + (demoted ? "demoted" : switching ? "switching"
                    : wanted == nil ? "unwanted" : "owner-or-generation"))
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: follow.role, stop: true), follow.owner)
            if follow.staging != nil {
                setDown(subject)
                await environment.log(
                    "lanes: stopped following \(Self.describe(subject)); its staged tree stays at "
                        + follow.replica.treeRoot.path)
                continue
            }
            if switching, let wanted, wanted.owner == follow.owner,
                wanted.ownerGeneration == follow.ownerGeneration
            {
                await switchRole(subject, to: wanted)
                continue
            }
            // B9 W3, settled mirroring: every session of its worktree finished, so the mirror is
            // set down, tree and state kept, until one is live again or the group leaves the
            // ledger (`collectMirrors`).
            if follow.role == .mirror, wanted == nil, let group = follow.laneGroup,
                settledMirrors[group] != nil
            {
                await setDownMirror(subject, follow)
                continue
            }
            await discard(subject)
            await environment.log("lanes: stopped following \(Self.describe(subject))")
        }
        await collectSetDownStaged()
        await collectMirrors(desired)
        // B9 W3: every mirror tree kept here stays locked, held and set down ones included, and
        // what was moved aside is pruned.
        await relockMirrors()
        await pruneMirrorAsidesIfDue()
        let connected = desired.isEmpty ? [] : await environment.connectedPeerIDs()
        // B9 W2: why new mirrors wait this pass (disk, strain); a volume is probed once in
        // `volumeProbeLifetime`, and each mirror started is taken off it until the next probe.
        var mirrorPause = MirrorPauseCheck()
        // B9 W3: the mirrors this pass held back, for the Mesh Viewer (`mirrorReport`).
        waitingMirrors = [:]
        // Session lanes attach first: an owner gives a peer's cold attaches their first-reset
        // slots in the order they come, and a standby's lane should not queue behind every root.
        // Mirrors (B9) attach last.
        for subject in desired.keys.sorted(by: {
            let (one, other) = (Self.attachRank($0, desired[$0]!), Self.attachRank($1, desired[$1]!))
            return one != other ? one < other : Self.describe($0) < Self.describe($1)
        }) {
            let wanted = desired[subject]!
            var opened = false
            if followed[subject] == nil {
                // B9 W2: no new mirror while its volume is low or this host is strained.
                if wanted.role == .mirror, case .session(let id) = subject,
                    await mirrorStartPaused(
                        await mirrorDirectories(project: wanted.projectUUID, session: id).tree,
                        &mirrorPause)
                {
                    noteMirrorWaiting(subject, wanted, mirrorPause)
                    continue
                }
                // A lane moving here on the next pass (`rekeySharedLanes`) is not opened afresh.
                guard !moveTargets.contains(subject), await open(subject, wanted) else { continue }
                opened = true
            }
            guard var follow = followed[subject], !follow.frozen, !follow.promoted else { continue }
            // B9 W2: nor the first reset of one kept from before (it holds no cursor yet); one
            // under way, or with a cursor, carries on, and one just let in is not asked twice.
            if !opened, follow.role == .mirror, wanted.role == .mirror, !follow.attached,
                follow.replica.cursor == nil,
                await mirrorStartPaused(follow.replica.treeRoot, &mirrorPause)
            {
                noteMirrorWaiting(subject, wanted, mirrorPause)
                continue
            }
            if follow.laneGroup != wanted.laneGroup || follow.elected != wanted.elected {
                followed[subject]?.laneGroup = wanted.laneGroup
                followed[subject]?.elected = wanted.elected
            }
            if follow.role != wanted.role {
                // The same lane for another reason (the grantor was named standby, or a lease
                // ended under a standby): attach again in the new role, from the cursor.
                followed[subject]?.role = wanted.role
                followed[subject]?.attached = false
                followed[subject]?.transcriptStreaming = false
                follow = followed[subject]!
            }
            if let endedAt = follow.endedAt, now.timeIntervalSince(endedAt) < Self.endedRetry {
                continue
            }
            // B9: a mirror its owner turned away waits out its hold or back-off, and one that
            // cannot be followed now (`heldMirrors`) waits too, tree and cursor kept.
            if follow.role == .mirror, let until = mirrorRetryAt[subject], now < until { continue }
            if follow.role == .mirror, heldMirrors.contains(subject) { continue }
            guard connected.contains(follow.owner) else {
                // The connection the stream rode is gone, and its frames with it: attach again,
                // from the cursor, once the owner is back.
                followed[subject]?.attached = false
                continue
            }
            if case .lease = subject, !follow.attached, follow.replica.cursor == nil {
                guard await seedWriteBackBaseline(subject) else { continue }
            }
            await refreshWriteBackBaseline(subject)
            if !follow.attached {
                await attach(subject)
            } else if case let bulkAge = otherLaneBulkAge(follow.owner, besides: subject, now: now),
                case let delivering = ownerDeliveringBulk(
                    follow.owner, besides: subject, silentSince: follow.lastFrameAt),
                now.timeIntervalSince(follow.lastFrameAt)
                    > Self.stallThreshold(
                        strikes: follow.stallStrikes, otherLaneBulkAge: bulkAge,
                        ownerDelivering: delivering)
            {
                stats.stallReattaches += 1
                // Canary 1036: silent while the owner was demonstrably delivering other lanes'
                // bulk on the same connection, the lane was queued, not stalled: it re-attaches
                // at the ceiling but takes no strike, so its back-off is its own silence's alone.
                if !delivering, !(bulkAge.map({ $0 < Self.stallTimeout }) ?? false) {
                    followed[subject]?.stallStrikes = follow.stallStrikes + 1
                }
                noteReattach(subject, reason: "stall")
                await attach(subject)
            } else if case .session(let id) = subject, follow.role == .standby,
                !follow.transcriptStreaming, await environment.mirror?.held(id) != nil
            {
                // The coordinator wrote the first copy: re-attach (a cursor resume) to stream it.
                await attach(subject)
            }
            await attachWorktreeIfDue(subject)
            stageNative(subject)
        }
        await noteMirrorPause(mirrorPause)
        // B9 W2: a lane whose wait for chunks another lane carries ran out asks for them itself.
        await resumeAwaitingLanes(landed: [])
    }

    /// Canary 1036: the longest an unwanted mirror (1036b: or standby) is kept for its reset in flight, from the pass
    /// that first found it unwanted.
    static let unwantedResetHoldLimit: TimeInterval = 300
    /// Since when each mirror or standby kept for its reset in flight has been unwanted.
    private var unwantedHeldSince: [LaneSubject: Date] = [:]
    /// Why `addMirrorFollows` last left each group out, for the `lanes: stop <lane> unwanted:`
    /// line. Only the reasons it can tell; anything else reads as no longer planned.
    private var mirrorUnwantedReasons: [SessionLaneGroup: String] = [:]

    /// Canary 1036b: each session the ledger offered on the last pass, and its owner then.
    private var standbyCandidateOwners: [SessionID: String] = [:]
    /// Canary 1036b: the lane owners the bound left out on the last plan (`planSessionLanes`).
    private var boundLeftOutSessions: Set<SessionID> = []

    /// Whether an unwanted mirror or standby with its reset in flight is kept this pass: its
    /// session is still in the ledger, and it has not been held past `unwantedResetHoldLimit`; a
    /// mirror also needs mirrors on here, and a standby the ledger still naming the owner it
    /// follows (a session that moved owner is not held). Logs `lanes: keep <lane> for its reset in
    /// flight, though unwanted: <reason>` once a hold; kept, it sends no stop and keeps its tree,
    /// state and attach, so a re-election carries on where the reset is.
    ///
    /// Canary 1037, `complete`: a standby whose replica is complete (a cursor, no reset in flight)
    /// is held on the same terms and the same clock (one held mid-reset that completes carries
    /// its hold on), logging `lanes: keep <lane> for its complete replica, though unwanted:
    /// <reason>` once; a re-election then resumes it by cursor instead of resetting it again.
    /// Mirrors keep their own rules.
    private func keepsUnwantedMidReset(
        _ subject: LaneSubject, now: Date, complete: Bool = false
    ) -> Bool {
        guard case .session(let id) = subject,
            standbyCandidateSessions?.contains(id) == true, let follow = followed[subject]
        else { return false }
        if follow.role == .mirror {
            guard !complete, mirrorSwitch == true else { return false }
        } else if follow.role == .standby {
            // Left out by this host's own bound (`maxSessionLanesPerPeer`): set down at once, as
            // before 1036b; the hold is for the owner's election naming nobody for a pass.
            // 1038: nor a session that now rides another session's lane (its worktree's
            // summaries name it a sharer): its own lane goes on both sides, as before the hold.
            guard standbyCandidateOwners[id] == follow.owner, !boundLeftOutSessions.contains(id),
                sharedLanes[id] == nil
            else { return false }
        } else {
            return false
        }
        if let since = unwantedHeldSince[subject] {
            guard now.timeIntervalSince(since) <= Self.unwantedResetHoldLimit else { return false }
            if complete, unwantedCompleteHeld.insert(subject).inserted {
                logLaneLine(
                    "lanes: keep \(Self.describe(subject)) for its complete replica, though "
                        + "unwanted: " + unwantedReason(subject, follow))
            }
            return true
        }
        unwantedHeldSince[subject] = now
        if complete {
            unwantedCompleteHeld.insert(subject)
            logLaneLine(
                "lanes: keep \(Self.describe(subject)) for its complete replica, though unwanted: "
                    + unwantedReason(subject, follow))
        } else {
            logLaneLine(
                "lanes: keep \(Self.describe(subject)) for its reset in flight, though unwanted: "
                    + unwantedReason(subject, follow))
        }
        return true
    }

    /// Canary 1037: the standbys held unwanted for their complete replica (`keepsUnwantedMidReset`
    /// with `complete`), so the hold's stop line reads `(kept N s)`.
    private var unwantedCompleteHeld: Set<LaneSubject> = []

    /// Canary 1041: since when each peer has been connected, as the follow passes saw it; a peer
    /// not seen connected yet counts as just connected.
    private var ownerConnectedSince: [String: Date] = [:]

    /// Canary 1041: each owner the ledger offered sessions of on the last follow pass, by session.
    private var standbyOwnersLastPass: [SessionID: String] = [:]
    /// Canary 1041: owners all of whose standby candidates vanished in one pass while this host
    /// held cursor-bearing standby lanes of theirs, since when, and the sessions they had offered.
    private var vanishedStandbyOwners: [String: (since: Date, sessions: Set<SessionID>)] = [:]

    /// Canary 1041: a freshly connected owner's unreceived (empty) session list wiped the ledger,
    /// and the next pass stopped and discarded all seven standby lanes, cursors and all, so every
    /// one re-attached at `reset:first-attach`. When every candidate of one owner disappears in a
    /// single pass and this host holds cursor-bearing standby lanes for it, those lanes, and the
    /// set-down staged and retained earlier lanes of the sessions it offered, are kept for one
    /// `endedRetry` interval: logged once, `lanes: holding <n> standby lane(s) of <owner>: all
    /// candidates vanished in one pass`, and re-evaluated each pass. Candidates back end the hold
    /// at once; still gone past it, the lanes go as before (the unwanted hold's first guard fails,
    /// the session being out of the ledger). One session leaving while others of its owner stay
    /// never starts it, nor does an owner with fewer than two offered sessions or fewer than two
    /// cursor-bearing standby lanes here (see the guard below).
    ///
    /// Checked before `keepsUnwantedMidReset`, so a lane under this hold starts no unwanted-hold
    /// clock and logs no `keep` line; one already on that clock keeps it. `collectSetDownStaged`
    /// and `resolveRetainedEarlierLanes` skip the held owner's earlier sessions meanwhile.
    private func noteVanishedStandbyOwners(now: Date) {
        guard let offered = standbyCandidateSessions else { return }
        let owners = Set(standbyCandidateOwners.values)
        vanishedStandbyOwners = vanishedStandbyOwners.filter {
            !owners.contains($0.key) && now.timeIntervalSince($0.value.since) < Self.endedRetry
        }
        let earlier = standbyOwnersLastPass
        standbyOwnersLastPass = standbyCandidateOwners.filter { offered.contains($0.key) }
        for owner in Set(earlier.values).subtracting(owners).sorted()
        where vanishedStandbyOwners[owner] == nil {
            // Only a wipe of several: the owner offered at least two sessions on the last pass and
            // this host holds at least two cursor-bearing standby lanes of its. An owner with a
            // single followed lane has no backstop (its one session leaving reads like an
            // archive); the cause, an unreceived list read as empty, is removed by the ledger's
            // received-list check (`HydrangeaResuscitationPeerView.listed`).
            guard earlier.values.filter({ $0 == owner }).count >= 2 else { continue }
            let lanes = followed.values.filter {
                $0.role == .standby && $0.owner == owner && !$0.promoted && $0.replica.cursor != nil
            }
            guard lanes.count >= 2 else { continue }
            vanishedStandbyOwners[owner] = (
                now, Set(earlier.filter { $0.value == owner }.keys))
            logLaneLine(
                "lanes: holding \(lanes.count) standby lane(s) of \(owner.prefix(8)): all "
                    + "candidates vanished in one pass")
        }
    }

    /// Canary 1041: whether `follow` is kept this pass by its owner's vanish hold.
    private func heldForVanishedOwner(_ follow: Followed) -> Bool {
        follow.role == .standby && !follow.promoted && follow.replica.cursor != nil
            && vanishedStandbyOwners[follow.owner] != nil
    }

    /// Canary 1041: whether `session` was offered by an owner under a vanish hold.
    private func heldForVanishedOwner(_ session: SessionID) -> Bool {
        vanishedStandbyOwners.values.contains { $0.sessions.contains(session) }
    }

    /// Why a followed lane is no longer wanted here, as far as this host can tell.
    private func unwantedReason(_ subject: LaneSubject, _ follow: Followed) -> String {
        if case .session(let id) = subject, standbyCandidateSessions?.contains(id) == false {
            return "the session left the ledger (archived, removed or tombstoned)"
        }
        if follow.role == .mirror {
            if mirrorSwitch != true { return "mirrors are off here" }
            if let group = follow.laneGroup {
                if settledMirrors[group] != nil {
                    return "every session of its worktree settled; set down"
                }
                if case .session(let id) = subject,
                    let dropped = setDownDropped[Self.directoryName(id.rawValue)]
                {
                    return "every session of its worktree settled; not kept: \(dropped)"
                }
                if let why = mirrorUnwantedReasons[group] { return why }
            }
            return "no longer planned as a mirror (its group is followed in another role, "
                + "made way for a transfer, or its lane moved)"
        }
        if follow.role == .standby { return "this host no longer stands by for it" }
        if follow.role == .lease { return "its lease is no longer held here" }
        return "it is no longer followed from this owner"
    }

    /// B9 W0: why `open` last returned false per subject, so each condition logs once and again
    /// only when it changes (the follow tick runs every second).
    private var cannotFollowLogged: [LaneSubject: String] = [:]

    private func noteCannotFollow(_ subject: LaneSubject, _ why: String) async {
        guard cannotFollowLogged[subject] != why else { return }
        cannotFollowLogged[subject] = why
        await logAfterQueued("lanes: cannot follow \(Self.describe(subject)): \(why)")
    }

    /// Opens `subject`'s lane in `wanted`'s role. `dropsCursor`: opened in place of a mirror (B9
    /// W1), it drops any cursor it reopens (a set-down staged lane's), so its attach is a reset:
    /// a frame meant for the mirror may still be in flight, and only a reset restarts the owner's
    /// native tail for it.
    private func open(_ subject: LaneSubject, _ wanted: Desired, dropsCursor: Bool = false) async -> Bool {
        guard let key = await environment.laneKey(wanted.projectUUID, nil) else {
            guard followed[subject] == nil else { return false }
            let generation = wanted.ownerGeneration.map { String($0) } ?? "unknown"
            await noteCannotFollow(subject, "no lane key (generation \(generation))")
            return false
        }
        guard followed[subject] == nil else { return false }
        let openTask = HydrangeaActiveTasks.shared.begin(
            "lane-replica-open \(Self.outboxLaneLabel(subject))")
        defer { HydrangeaActiveTasks.shared.end(openTask) }
        let replica: LaneReplica
        var staged: (staging: HydrangeaStandbyStaging, generation: UInt64)?
        switch subject {
        case .session(let sessionID):
            if wanted.role == .mirror {
                // B9 W3: at the group's final path when it is free, else under the host's lane
                // path (`mirrorPlacement`); never staged, and no native file.
                replica = await mirrorReplica(sessionID, wanted)
                break
            }
            if let placed = await stagedReplica(sessionID, wanted) {
                // B6 slice 2: at the session's final path, adopting into what is there.
                replica = placed.replica
                staged = (placed.staging, placed.generation)
                break
            }
            let (treeRoot, stateRoot) = await laneDirectories(
                project: wanted.projectUUID, session: sessionID, repo: wanted.repo)
            // H3 (h3-lane-fix-1, S1-2): reached from the checkout (or the base, or the node's directory) with no link
            // followed below it.
            replica = LaneReplica(
                subject: subject, treeRoot: treeRoot,
                anchor: LaneReplica.anchor(for: treeRoot, checkout: wanted.repo, nodeRoot: environment.root),
                stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(journal: true))
        case .projectRoot(let uuid, let writer):
            guard let tree = wanted.tree else {
                await noteCannotFollow(subject, "no local project")
                return false
            }
            let stateRoot = environment.root.appendingPathComponent("roots")
                .appendingPathComponent(Self.directoryName("\(uuid.uuidString)-\(writer)"))
            // H3 (h3-lane-fix-1, S1-2): a root lane writes the checkout itself (its own anchor) and never `.nucleic`
            // (the replica reserves it), nor the configured base of this project's other lanes when that lies inside
            // the checkout: the host's placement of a lane (`laneCheckoutPath`, which only computes a path) asked
            // for a placeholder session, less its `.lanes/<id>`, is that base.
            //
            // h3-sdk-fix-4-p1 (lane review 2, S1-B, S5-1; review 10 S2-4): the probe is cut at BYTES, and "the base is
            // inside the checkout" is decided by `LaneFolder.components(of:below:)` (lexical bytes, else the identity of
            // the folders: a base spelled through `/private`, in another case or normal form, or through a symlinked
            // project folder is still found), never by `String.hasPrefix`. The replica compares the reserved prefix
            // under the follower's folding and also refuses to make any proper ancestor of it a file or a link. When
            // the base IS the checkout, its `.lanes` (every standby, mirror fallback and the set-aside folder) is
            // reserved; the staged lanes and mirrors at `<checkout>/<slug>` cannot be (any top-level folder could be
            // one), which is said once in the log. When the base cannot be placed (no probe, or it lies outside the
            // checkout), only `.nucleic` is reserved, at any depth.
            var reservedPrefixes: [[String]] = []
            if let probe = await environment.delegate.laneCheckoutPath(
                project: wanted.projectUUID, session: SessionID(rawValue: "lane-base-probe")),
                let probePath = HydrangeaPathBytes.lexical(probe),
                let lanes = HydrangeaPathBytes.parent(probePath),
                HydrangeaPathBytes.same(HydrangeaPathBytes.lastComponent(lanes), HydrangeaLanePlacement.directory),
                let base = HydrangeaPathBytes.parent(lanes)
            {
                switch LaneFolder.components(of: base, below: tree.path) {
                case .some(let parts) where parts.isEmpty:
                    reservedPrefixes.append([HydrangeaLanePlacement.directory])
                    await environment.log(
                        "lanes: \(Self.describe(subject)): this project's lanes live in its checkout itself; the root "
                            + "lane never writes \(HydrangeaLanePlacement.directory), but staged lanes and mirrors at "
                            + "the checkout's top level are not reserved")
                case .some(let parts):
                    reservedPrefixes.append(parts)
                case .none:
                    break
                }
            }
            replica = LaneReplica(
                subject: subject, treeRoot: tree, anchor: tree, reservedPrefixes: reservedPrefixes,
                stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(
                    backupRoot: stateRoot.appendingPathComponent("backup"),
                    followerPolicy: environment.followerPolicy(subject)))
        case .lease(let leaseID):
            // A lease's write-back, into the session's own worktree (C5): a tree the owner edits,
            // so the replica adopts what it receives against the owner's published state (P8): a
            // guest write to a path the owner also changed is parked, never written over the
            // owner's version. Parked versions sit beside the lane's state, not in it: the state
            // goes with the lease, they stay.
            guard let tree = wanted.tree else {
                await noteCannotFollow(subject, "no local project")
                return false
            }
            let stateRoot = environment.root.appendingPathComponent("leases")
                .appendingPathComponent(leaseID.uuidString)
            replica = LaneReplica(
                subject: subject, treeRoot: tree,
                anchor: LaneReplica.anchor(for: tree, checkout: wanted.repo, nodeRoot: environment.root),
                stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(parkRoot: leaseParked.parkRoot(leaseID)))
        }
        // B9 W3: the lock a move holds across its rename, left by a crash, goes; the move is
        // finished first (`LaneWorktree.clearMovingLock`).
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): through the replica's own walk; a folder reached through a link is
        // left alone here, and neither listed nor read for the seed (git would run in it, the files read by path).
        let folder = replica.folder
        let folderRefusal = folder.refusal
        if let folderRefusal {
            await noteFolderLeftAlone(folder, folderRefusal, doing: "opening", project: wanted.projectUUID)
        } else {
            clearFolderLeftAlone(folder, doing: "opening")
            if case .session = subject { LaneWorktree.clearMovingLock(folder) }
        }
        // A write-back lane's baseline is the owner's published state, taken before its attach.
        if folderRefusal == nil, replica.needsSeed, replica.options.parkRoot == nil {
            // Files already there (a root checkout, or a lane from an earlier run): the first
            // reset rewrites only what differs.
            // A degraded listing seeds nothing: the replica stays unseeded rather than take a
            // baseline missing what the listing missed.
            // h3-sdk-fix-5-q1 (review sdk-2, B-2): read through the folder's own walk, and discarded when the folder
            // changed while git listed it (`seedThroughFolder`); it used to be listed and read BY PATH after the check.
            if let seeded = await seedFolder(folder, key: key, doing: "opening"), case .seeded = seeded.outcome {
                replica.seed(seeded.capturer.entries)
            }
        }
        if dropsCursor, replica.cursor != nil { replica.dropCursor() }
        replica.setOwnerGeneration(wanted.ownerGeneration)
        // B9 W2: a reference waits on the node's clock; a fresh mirror's lane (no base of its own)
        // declares the commit this host's checkout holds for the session's branch.
        replica.now = environment.clock.now
        var localBase: String?
        if wanted.role == .mirror, case .session = subject, replica.localBase == nil {
            localBase = await localBranchCommit(wanted.branch, repo: wanted.repo)
        }
        guard followed[subject] == nil else { return false }
        cannotFollowLogged[subject] = nil
        followed[subject] = Followed(
            owner: wanted.owner, replica: replica, sealer: LaneSealer(key: key),
            projectUUID: wanted.projectUUID, ownerGeneration: wanted.ownerGeneration,
            repo: wanted.repo, branch: wanted.branch, role: wanted.role,
            writeBackSession: wanted.writeBackSession)
        followed[subject]?.laneGroup = wanted.laneGroup
        followed[subject]?.elected = wanted.elected
        followed[subject]?.localBase = localBase
        if wanted.role == .mirror { stats.mirrorsFollowed += 1 }
        if let staged {
            followed[subject]?.staging = staged.staging
            followed[subject]?.workspaceGeneration = staged.generation
        }
        if case .lease = subject, replica.cursor != nil {
            // Resumed from an earlier run: the owner's whole published state joins the baseline
            // as the grantor acks it.
            followed[subject]?.published = [:]
        }
        // Canary 1039: the lane an earlier run left, retained since the relaunch, opened over
        // what it holds: its attach offers the cursor (`attach=resume`, or a reset seeded from
        // the tree when the owner's ring moved on), never a first attach.
        if case .session(let sessionID) = subject,
            let retained = retainedEarlierLanes.removeValue(forKey: sessionID)
        {
            await noteRetainedEarlierLaneOpened(
                sessionID, retained, cursor: replica.cursor, staged: staged != nil, repo: wanted.repo)
        }
        return true
    }

    /// Canary 1039: a retained lane (`RetainedEarlierLane`) opened again: the resume line, with
    /// the cursor it attaches with. Retained staged and opened unstaged (the owner names nobody
    /// now and this host's "Standby Mac" stands in), the staged state describes no lane any more
    /// and goes, as it did at the start before 1039.
    private func noteRetainedEarlierLaneOpened(
        _ id: SessionID, _ retained: RetainedEarlierLane, cursor: LaneCursor?, staged: Bool,
        repo: String?
    ) async {
        if let cursor {
            await environment.log(
                "lanes: resumed session \(id.rawValue) from the state an earlier run left "
                    + "(cursor \(cursor.epoch)/\(cursor.opSeq))")
        } else {
            await environment.log(
                "lanes: session \(id.rawValue)'s lane from an earlier run held no cursor for the "
                    + "lane opened now; it resets over the tree it holds")
        }
        if retained.staged, !staged {
            await removeEarlierLane(
                id, project: retained.project, repo: repo, desired: [:],
                reason: "the session is followed unstaged now", unstaged: false)
        }
    }

    private func attach(_ subject: LaneSubject) async {
        guard let follow = followed[subject], !follow.frozen else { return }
        var transcript: LaneTranscriptCursor?
        if case .session(let id) = subject, follow.role == .standby,
            let held = await environment.mirror?.held(id)
        {
            transcript = LaneTranscriptCursor(afterSeq: held.seq, revertEpoch: held.epoch)
        }
        // B9 W2: what a standby's or a mirror's lane holds already seeds the reset its attach
        // begins, and such a lane, or a root lane, takes a chunk another lane carries from the
        // shared cache.
        let declares = Self.declaresLocalTree(subject, follow.role)
        let takesRefs = Self.takesChunkRefs(subject, follow.role)
        let localBase = declares ? follow.replica.localBase ?? follow.localBase : nil
        follow.replica.takesChunkRefs = takesRefs
        // The base it declares is the one its own git fills a first reset from.
        follow.replica.seedBase = localBase
        let request = LaneFollowRequest(
            subject: subject, role: follow.role, ownerGeneration: follow.ownerGeneration,
            cursor: follow.replica.cursor, transcript: transcript,
            wantsCheckpoints: follow.role == .standby,
            localTreeID: declares ? follow.replica.localTreeID : nil, localBase: localBase,
            chunkRefs: takesRefs)
        // Cleared before the send, so an `end` that answers this very request keeps its mark.
        mirrorEndedSinceAttach.remove(subject)
        standbyEndedSinceAttach.remove(subject)
        let sent = await environment.sendFollow(request, follow.owner)
        guard followed[subject] != nil else { return }
        // Canary 1036: an owner that ended this very request while it was being sent (a mirror
        // turned away `overloaded` or `notDesignated` at once) already left the lane detached
        // with its `endedAt` (`settleReceipt`): kept, so the lane waits out its hold and asks
        // again, rather than reading as attached until a stall re-attach, which the owner's bulk
        // on other lanes now stretches to the ceiling.
        if !mirrorEndedSinceAttach.contains(subject) {
            followed[subject]?.attached = sent
            followed[subject]?.endedAt = nil
            followed[subject]?.transcriptStreaming = sent && transcript != nil
        }
        if sent {
            followed[subject]?.lastFrameAt = environment.clock.now()
            stats.attaches += 1
        }
    }

    /// B9 W2: whether `subject`'s lane declares what it holds on attach (`localTreeID`,
    /// `localBase`): a session lane followed as standby or mirror.
    private static func declaresLocalTree(_ subject: LaneSubject, _ role: LaneFollowRole) -> Bool {
        guard case .session = subject else { return false }
        return role == .standby || role == .mirror
    }

    /// B9 W2: whether `subject`'s lane takes chunk references (`LaneFollowRequest.chunkRefs`): a
    /// session lane followed as standby or mirror, or a root lane. Never a lease's lanes, either
    /// way: a lane waiting on a reference drains outside a frame (`resumeAwaitingLanes`, a
    /// keepalive), which skips the write-back flush, baseline and stamp hold a lease frame runs.
    static func takesChunkRefs(_ subject: LaneSubject, _ role: LaneFollowRole) -> Bool {
        switch subject {
        case .session: return role == .standby || role == .mirror
        case .projectRoot: return true
        case .lease: return false
        }
    }

    /// B9 W2: the commit this host's checkout holds for a session's branch (phase 1 fast-forwards
    /// the owner's refs there), which a lane with no base of its own declares.
    private func localBranchCommit(_ branch: String?, repo: String?) async -> String? {
        guard let branch, !branch.isEmpty, let repo,
            let result = try? await worktrees.git.run(
                ["rev-parse", "--verify", "-q", "refs/heads/\(branch)^{commit}"], in: repo,
                timeout: 30),
            result.ok
        else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// Per owner and lane, when a frame carrying bulk (a reset part or ops) last arrived, for
    /// `stallThreshold`: the lanes of one owner share a connection.
    private var ownerBulkAt: [String: [LaneSubject: Date]] = [:]

    /// How long ago the newest bulk frame of a lane of `owner` other than `subject` arrived.
    private func otherLaneBulkAge(_ owner: String, besides subject: LaneSubject, now: Date) -> TimeInterval? {
        guard let lanes = ownerBulkAt[owner] else { return nil }
        var newest: Date?
        for (lane, at) in lanes where lane != subject {
            if newest.map({ at > $0 }) ?? true { newest = at }
        }
        return newest.map { now.timeIntervalSince($0) }
    }

    /// Canary 1036: whether a bulk frame of a lane of `owner` other than `subject` arrived after
    /// `silentSince - stallTimeout`, the moment a lane silent since `silentSince` would have last
    /// been reached had its keepalive not queued behind it. Another lane's bulk arriving while
    /// this one is silent is what a connection paused behind megabytes looks like from here: the
    /// bytes still flow, a frame at a time, and every quiet lane's keepalive waits behind them.
    private func ownerDeliveringBulk(
        _ owner: String, besides subject: LaneSubject, silentSince: Date
    ) -> Bool {
        guard let lanes = ownerBulkAt[owner] else { return false }
        let since = silentSince.addingTimeInterval(-Self.stallTimeout)
        return lanes.contains { $0.key != subject && $0.value > since }
    }

    /// A frame from `peer`. Ignored unless it is the owner this host follows the subject from.
    func receive(_ frame: LaneFrame, from peer: String) async {
        if frame.reset != nil || frame.sealedOps != nil {
            // Stamped for every frame of the owner, before any await and whether or not this host
            // follows the lane: it only tells the other lanes the connection is moving bytes.
            ownerBulkAt[peer, default: [:]][frame.subject] = environment.clock.now()
        }
        guard let follow = followed[frame.subject], follow.owner == peer, !follow.frozen else {
            return
        }
        if let generation = frame.ownerGeneration, let expected = follow.ownerGeneration,
            generation != expected
        {
            return
        }
        // One lane per worktree: the lane does not move to another session of its worktree while
        // a frame of it is being received (`rekeyFollowed` waits).
        receiving[frame.subject, default: 0] += 1
        defer {
            let left = (receiving[frame.subject] ?? 1) - 1
            receiving[frame.subject] = left > 0 ? left : nil
        }
        // Any frame proves the owner is there (`lastFrameAt`), but only progress lifts the stall
        // back-off (`stallStrikes`, below the replica's receive): a reset's parts arriving one per
        // 20-40 s over a slow link are not progress, and zeroing the back-off on each of them
        // re-attached the lane at 15 s forever, restarting a multi-MB reset that never finished
        // (the 1033 soak's laneFrame every ~21 s, ~4 MB/min idle).
        followed[frame.subject]?.lastFrameAt = environment.clock.now()
        var sealer = follow.sealer
        // An absent `keyGeneration` on a sealed frame is generation 1.
        if frame.sealedOps != nil || frame.traceTail != nil,
            case let generation = frame.keyGeneration ?? 1,
            !sealer.holds(generation: generation),
            let key = await environment.laneKey(follow.projectUUID, generation)
        {
            // The owner rotated to a generation this host also holds.
            sealer = sealer.adding(key)
            followed[frame.subject]?.sealer = sealer
        }
        var held: UInt64?
        if case .session(let id) = frame.subject, let mirror = environment.mirror {
            held = await applyTranscript(frame, id, mirror)
        }
        if case .session(let id) = frame.subject, let sealedTail = frame.traceTail {
            // Only the tail is lost to a frame this host cannot open: the next delta that does
            // not continue what it holds starts its tail over.
            if let tail = try? sealer.openTail(sealedTail, keyGeneration: frame.keyGeneration),
                tail.sessionID == id
            {
                stats.traceTailFrames += 1
                await environment.followedTraceTail(tail, follow.projectUUID)
            }
        }
        let streaming = follow.transcriptStreaming
        let heldNow = held ?? 0
        if case .session = frame.subject, frame.sealedOps != nil || frame.reset != nil {
            let now = environment.clock.now()
            if await flushWriteBackBeforeApply(follow.replica.treeRoot) {
                forwardHeldSince[frame.subject] = nil
            } else if now.timeIntervalSince(forwardHeldSince[frame.subject] ?? now)
                < Self.writeBackHoldLimit
            {
                // Not applied, not acked: the next pass re-attaches from the cursor and replays.
                if forwardHeldSince[frame.subject] == nil { forwardHeldSince[frame.subject] = now }
                followed[frame.subject]?.attached = false
                settleGuestWritePreservation(follow.replica.treeRoot, touched: nil)
                return
            }
        }
        // A write-back frame is adopted against the owner's latest acked state.
        let awaitingStamp = await refreshWriteBackBaseline(frame.subject)
        if case .lease = frame.subject, frame.sealedOps != nil || frame.reset != nil {
            let now = environment.clock.now()
            if awaitingStamp,
                now.timeIntervalSince(writeBackStampHeldSince[frame.subject] ?? now)
                    < Self.writeBackStampHoldLimit
            {
                // The guest may have written on top of an edit of ours whose stamp is still on
                // the lease channel: not applied, not acked; the next pass replays from the cursor.
                if writeBackStampHeldSince[frame.subject] == nil {
                    writeBackStampHeldSince[frame.subject] = now
                }
                followed[frame.subject]?.attached = false
                return
            }
            writeBackStampHeldSince[frame.subject] = nil
        }
        // The awaits above let the actor run other work: the lane may have been discarded,
        // reopened, moved to another session of its worktree, or frozen for a promotion. A frame
        // applied to a replica that is no longer the subject's would recreate its directories and
        // persist its whole state there; it is dropped, and the cursor replays it.
        guard let current = followed[frame.subject], current.replica === follow.replica,
            !current.frozen
        else { return }
        let applyTask = HydrangeaActiveTasks.shared.begin(
            "lane-apply \(Self.outboxLaneLabel(frame.subject))")
        let ready: (LaneAcceptedCheckpoint) -> Bool = { accepted in
            guard streaming, let wanted = accepted.transcriptSeq else { return true }
            return heldNow >= wanted
        }
        // The registry drops the events this apply's own writes cause (a reset can rewrite
        // hundreds of roots); a source that is not the shared registry has nothing to tell.
        if let registry = source as? HydrangeaTreeWatchRegistry {
            Self.announceSelfWrites(follow.replica, frame.subject, role: follow.role, to: registry)
        }
        let listedOnlyBefore = follow.replica.seededListingOnly
        var receipt = follow.replica.receive(frame, sealer: sealer, ready: ready)
        HydrangeaActiveTasks.shared.end(applyTask)
        if frame.reset != nil || frame.sealedOps != nil {
            // Canary 1036: stamped again once applied. A multi-MB apply holds this actor (atlas's
            // 11 MB `lane-apply session:CAAF084B`), and the other lanes' frames that crossed
            // meanwhile wait for it: their silence is this apply's, not their owner's.
            ownerBulkAt[peer, default: [:]][frame.subject] = environment.clock.now()
        }
        // Progress: a frame the lane took with no reset still waiting on parts or chunks (a
        // keepalive or ops of a caught-up lane, or the frame that completed a reset). Not the
        // parts of a reset that is still coming, nor one that was rejected.
        if !follow.replica.isResetting, !receipt.reattach {
            followed[frame.subject]?.stallStrikes = 0
        }
        settleWrites(frame.subject, follow, receipt)
        var landed = receipt.landedChunks
        while let request = receipt.localSeed {
            // B9 W2: the reset lacks what this host's own git may hold at the base it declared:
            // that fills first, and the owner is asked for the rest.
            guard let seeded = await seedFromLocalGit(
                frame.subject, follow, request, key: sealer.key, ready: ready)
            else { return }
            receipt = seeded
            landed.formUnion(seeded.landedChunks)
        }
        receipt.landedChunks = landed
        if follow.replica.seededListingOnly > listedOnlyBefore {
            stats.seededListingOnly += follow.replica.seededListingOnly - listedOnlyBefore
            let now = environment.clock.now()
            if allowLaneLog("seeded|\(Self.describe(frame.subject))", now: now) {
                logLaneLine(
                    "lanes: \(Self.describe(frame.subject)) reset from the tree it holds; "
                        + "no listing travelled")
            }
        }
        // B9 W2: chunks this frame landed in the shared cache may be what other lanes wait for.
        if !receipt.landedChunks.isEmpty {
            await resumeAwaitingLanes(landed: receipt.landedChunks, except: frame.subject)
        }
        await settleReceipt(receipt, frame: frame, follow: follow, sealer: sealer, from: peer)
    }

    /// B9 W2: lanes waiting on chunks another lane carries (`LaneReplica.resume`) drain again once
    /// `landed` brings some, or their wait ran out (`landed` empty: the tick's sweep); each
    /// receipt is settled as a frame's would be, and what a git fill it asked for lands wakes the
    /// others in turn. A lease's lanes never wait so (`takesChunkRefs`), and are never drained
    /// outside a frame.
    private func resumeAwaitingLanes(landed: Set<String>, except: LaneSubject? = nil) async {
        var filled = Set<String>()
        for subject in followed.keys.sorted(by: { Self.describe($0) < Self.describe($1) })
        where subject != except {
            guard let follow = followed[subject], !follow.frozen,
                Self.takesChunkRefs(subject, follow.role), follow.replica.isAwaitingChunks,
                var receipt = follow.replica.resume(landed: landed, ready: { _ in false })
            else { continue }
            settleWrites(subject, follow, receipt)
            var abandoned = false
            while let request = receipt.localSeed {
                guard let seeded = await seedFromLocalGit(
                    subject, follow, request, key: follow.sealer.key, ready: { _ in false })
                else {
                    abandoned = true
                    break
                }
                receipt = seeded
                filled.formUnion(seeded.landedChunks)
            }
            if abandoned { continue }
            await settleReceipt(
                receipt, frame: LaneFrame(subject: subject, epoch: 0, frameSeq: 0), follow: follow,
                sealer: follow.sealer, from: follow.owner)
        }
        if !filled.isEmpty { await resumeAwaitingLanes(landed: filled) }
    }

    /// Canary 1039: wires `replica`'s self-write announcements to the shared registry. 1038 told
    /// it only a reset's paths, under the replica's own spelling of its tree; atlas still stormed
    /// (8829 and 15750 events) through root-lane and session applies. Now:
    /// - each path's temporary entry (`LaneReplica.temporaryPrefix`, written beside it then
    ///   renamed into place) is announced with it: half of every file write's events;
    /// - ordinary ops (after a cursor resume, a root lane's steady stream) are announced as they
    ///   apply (`announcesAppliedOps`), except a lease's write-back lane or a lane followed as a
    ///   lease, whose writes into a worktree the owner serves a capture there must still see;
    /// - the tree is announced under its canonical spelling too (standardized, symlinks resolved:
    ///   `/var` against `/private/var`, a staged tree under a linked worktree base) when that
    ///   differs, since a watch matches the spelling its subscriber gave, not the replica's.
    /// Pure: what it captures is copied in, and it changes nothing of the service's.
    private static func announceSelfWrites(
        _ replica: LaneReplica, _ subject: LaneSubject, role: LaneFollowRole,
        to registry: HydrangeaTreeWatchRegistry
    ) {
        let given = replica.treeRoot.path
        let canonical = canonicalTreePath(given)
        let roots = canonical == given ? [given] : [given, canonical]
        let prefix = LaneReplica.temporaryPrefix
        replica.announcesWrites = { paths in
            for root in roots {
                registry.expectSelfWrites(root: root, paths: paths, for: 120, temporaryPrefix: prefix)
            }
        }
        if case .lease = subject {
            replica.announcesAppliedOps = false
        } else {
            replica.announcesAppliedOps = role != .lease
        }
    }

    /// What an apply wrote, settled right after it, before anything else may run: guest-write
    /// preservation (C5) for a session lane's tree while a write-back lane of it waits.
    private func settleWrites(_ subject: LaneSubject, _ follow: Followed, _ receipt: LaneReceipt) {
        if case .session = subject, !leaseProvisional.isEmpty {
            settleGuestWritePreservation(follow.replica.treeRoot, touched: receipt.touched)
        }
    }

    /// B9 W2: fills a reset's chunks from this host's own checkout of the project at the base the
    /// request names (`LaneGitSeeder`, a batch at a time), then ends the seed, which drains the
    /// reset: the receipt to settle in place of the frame's. Nil when the lane changed meanwhile:
    /// the fill is given up (`LaneReplica.cancelLocalSeed`), so the reset never waits on it, and
    /// the cursor replays.
    private func seedFromLocalGit(
        _ subject: LaneSubject, _ follow: Followed, _ request: LaneLocalSeedRequest,
        key: HydrangeaLaneKey, ready: ((LaneAcceptedCheckpoint) -> Bool)?
    ) async -> LaneReceipt? {
        let task = HydrangeaActiveTasks.shared.begin("lane-git-seed \(Self.outboxLaneLabel(subject))")
        defer { HydrangeaActiveTasks.shared.end(task) }
        var filled = (chunks: 0, bytes: 0)
        if let repo = follow.repo {
            let blobs = await LaneGitSeeder.blobs(for: request, repo: repo, git: worktrees.git)
            for (index, batch) in LaneGitSeeder.batches(blobs).enumerated() {
                let file = LaneGitSeeder.batchFile(
                    in: follow.replica.stateRoot, token: request.token, index: index)
                defer { try? FileManager.default.removeItem(at: file) }
                guard await LaneGitSeeder.export(batch, repo: repo, to: file, git: worktrees.git),
                    followed[subject]?.replica === follow.replica
                else { break }
                let got = follow.replica.ingestLocalSeed(file, blobs: batch, key: key)
                filled.chunks += got.chunks
                filled.bytes += got.bytes
            }
        }
        guard let current = followed[subject], current.replica === follow.replica, !current.frozen
        else {
            follow.replica.cancelLocalSeed(request)
            return nil
        }
        if filled.chunks > 0 {
            stats.seededFromGit += 1
            stats.chunksSeeded += filled.chunks
            stats.bytesSeeded += filled.bytes
        }
        // Ended before anything else may run, and what its drain wrote settled at once.
        let receipt = follow.replica.finishLocalSeed(request, ready: ready)
        settleWrites(subject, follow, receipt)
        await environment.log(
            "lanes: \(Self.describe(subject)) filled \(filled.chunks) chunks (\(filled.bytes) bytes) "
                + "of its reset from this host's git at \(String(request.base.prefix(12))); "
                + "the owner sends the rest")
        return receipt
    }

    /// What a lane's receipt (a frame's, or a drain outside one) asks of the node: logs, echoes,
    /// the ack, a re-attach, the worktree's HEAD. Its writes were settled right after the apply
    /// (`settleWrites`).
    private func settleReceipt(
        _ receipt: LaneReceipt, frame: LaneFrame, follow: Followed, sealer: LaneSealer,
        from peer: String
    ) async {
        if let reason = receipt.ended {
            followed[frame.subject]?.attached = false
            followed[frame.subject]?.endedAt = environment.clock.now()
            followed[frame.subject]?.transcriptStreaming = false
            stats.ends.append(reason)
            if stats.ends.count > Self.maxRecordedEnds {
                stats.ends.removeFirst(stats.ends.count - Self.maxRecordedEnds)
            }
            noteFollowedEnd(frame.subject, cause: "end:\(reason.rawValue)")
            if follow.role == .mirror {
                await noteMirrorEnded(frame.subject, reason: reason, by: peer)
                return
            }
            standbyEndedSinceAttach.insert(frame.subject)
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) ended by \(peer): \(reason.rawValue)")
            await noteLaneRefused(frame.subject, reason: reason, by: peer)
            return
        }
        // The owner serves this worktree's lane: a later refusal starts a new round.
        if let group = followed[frame.subject]?.laneGroup { laneRefusalRound[group] = nil }
        standbyEndedSinceAttach.remove(frame.subject)
        if follow.role == .mirror {
            noteMirrorServed(frame.subject)
            if receipt.completedReset { await noteMirrorReset(frame.subject) }
        }
        if receipt.accepted != nil { stats.checkpointsAccepted += 1 }
        // h3-sdk-fix-5-q1 (review sdk-2, S5): the paths below are a peer's (its ops' names): each escaped and bounded
        // (`HydrangeaPathBytes.printable`), so a name holding a newline or a terminal sequence cannot forge a line.
        if !receipt.backedUp.isEmpty {
            stats.localBackups += receipt.backedUp.count
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) backed up local "
                    + receipt.backedUp.map { HydrangeaPathBytes.printable($0) }.joined(separator: ", "))
        }
        // A deferred apply (D6) is retried with every frame; it is logged when it begins or moves.
        // (`LaneApplyBlock.logLine` escapes its path and reason itself.)
        if let blocked = receipt.blocked, receipt.blockChanged {
            await environment.log("lanes: \(Self.describe(frame.subject)) \(blocked.logLine)")
        }
        if let unblocked = receipt.unblocked {
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) apply unblocked on "
                    + HydrangeaPathBytes.printable(unblocked.path))
        }
        if !receipt.partial.isEmpty {
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) kept local bytes of digest-only "
                    + receipt.partial.sorted { $0.key < $1.key }
                    .map { "\(HydrangeaPathBytes.printable($0.key)) (\(HydrangeaPathBytes.printable("\($0.value)")))" }
                    .joined(separator: ", "))
        }
        await noteReconciles(frame.subject, receipt.reconciles)
        if !receipt.touched.isEmpty { noteEchoes(follow.replica.treeRoot, receipt.touched) }
        await noteRootApplied(frame.subject, follow: follow, receipt: receipt)
        await recordLeaseParked(frame.subject, receipt.parked)
        await noteStagedReceipt(frame.subject, receipt)
        if let ack = receipt.ack { _ = await environment.sendAck(ack, peer) }
        if receipt.reattach {
            if frame.sealedOps != nil, !sealer.holds(generation: frame.keyGeneration ?? 1) {
                // Sealed under a key generation this host does not hold: following again would
                // only fail again. Back off as after an `end`, and try once the key may be here.
                followed[frame.subject]?.attached = false
                followed[frame.subject]?.endedAt = environment.clock.now()
                followed[frame.subject]?.transcriptStreaming = false
                await environment.log(
                    "lanes: \(Self.describe(frame.subject)) is sealed under key generation "
                        + "\(frame.keyGeneration ?? 1), which this host does not hold")
                return
            }
            // A reset the replica refused to verify, a frame it could not open or an epoch it
            // never reset into (`resetRequired`), or a hole in the ops (a replay).
            noteReattach(
                frame.subject,
                reason: receipt.resetRequired
                    ? (follow.replica.resetsRejected > (followerResets[frame.subject]?.rejectedSeen ?? 0)
                        ? "rejected-reset" : "reset-required")
                    : "replay",
                rejected: follow.replica.resetsRejected)
            if receipt.resetRequired { follow.replica.dropCursor() }
            if receipt.resetRequired, case .lease = frame.subject {
                // A write-back reset is adopted against a fresh baseline: the next pass takes it
                // once the grantor has caught up, then attaches.
                followed[frame.subject]?.attached = false
                return
            }
            if receipt.resetRequired, follow.role == .mirror {
                // B9 W2: a mirror with no cursor starts over like a new one: the next pass
                // attaches it, under the disk and strain pause (`mirrorStartPaused`).
                followed[frame.subject]?.attached = false
                return
            }
            let now = environment.clock.now()
            if receipt.resetRequired, let last = follow.lastResetAttach,
                now.timeIntervalSince(last) < Self.resetBackoff
            {
                // Two resets in a row without time passing: let the next pass attach, rather
                // than loop on a frame that keeps failing.
                followed[frame.subject]?.attached = false
                return
            }
            if receipt.resetRequired { followed[frame.subject]?.lastResetAttach = now }
            await attach(frame.subject)
        }
        if receipt.completedReset || receipt.opsApplied > 0 {
            await attachWorktreeIfDue(frame.subject)
            await noteLeaseApplied(frame.subject)
        }
    }

    /// Every followed lane stopped at an apply it would not make (D6), for a viewer: the lane holds
    /// its cursor there until the apply goes through or an operator discards it.
    func laneApplyBlocks() -> [HydrangeaLaneApplyBlock] {
        let applies = followed.compactMap { subject, follow -> HydrangeaLaneApplyBlock? in
            guard let block = follow.replica.state.blocked else { return nil }
            var writer: String?
            if case .projectRoot(_, let device) = subject { writer = device }
            return HydrangeaLaneApplyBlock(
                lane: Self.describe(subject), projectUUID: follow.projectUUID, writerDeviceID: writer,
                path: block.path, opSeq: block.opSeq, reason: block.reason, errno: block.errno,
                since: block.since, duringReset: block.reset)
        }
        // h3-sdk-fix-4-p1 (S1-A): and every lane folder an operation left alone (reached through a link).
        return (applies + Array(laneFoldersLeftAlone.values)).sorted { $0.lane < $1.lane }
    }

    /// A lease lane applied frames: the grantor's checkout of the owner's lane moved (a command
    /// held at the exec barrier may run), or the owner's worktree took more of the write-back
    /// (an exit held for it may be reported).
    private func noteLeaseApplied(_ subject: LaneSubject) async {
        guard let port = environment.leaseLanes, let follow = followed[subject],
            !follow.frozen, !follow.replica.isResetting, let opSeq = follow.replica.cursor?.opSeq
        else { return }
        switch subject {
        case .lease(let leaseID):
            await port.writeBackApplied(leaseID, opSeq)
        case .session(let session) where follow.role == .lease:
            await port.laneApplied(session, opSeq)
            await stampForwardApplied(session, follow: follow, port: port)
        default:
            break
        }
    }

    /// The causal stamp (C5 P9): the checkout applied the owner's lane through its cursor, and each
    /// write-back lane of the session stood at the position recorded before the frame landed (a
    /// lane not served stood at nothing). It rides the lease channel, which the owner reads
    /// whichever order the lane frames and acks arrive in.
    private func stampForwardApplied(
        _ session: SessionID, follow: Followed, port: HydrangeaLeaseLanePort
    ) async {
        guard let cursor = follow.replica.cursor else { return }
        let before = writeBackStampsBeforeApply.removeValue(forKey: follow.replica.treeRoot.path) ?? [:]
        var stamped: [UUID: LaneCursor] = [:]
        for grant in await port.grants() where grant.sessionID == session {
            stamped[grant.leaseID] = before[grant.leaseID]
                ?? served[.lease(leaseID: grant.leaseID)]?.publisher.cursor
                ?? LaneCursor(epoch: 0, opSeq: 0)
        }
        guard !stamped.isEmpty else { return }
        await port.forwardApplied(session, cursor, stamped)
    }

    // MARK: - Pending reconcile (non-destructive root lanes)

    /// The window a lane's pending-reconcile log lines are rate-limited over: the first
    /// `reconcileLogBurst` held operations of each window get a line (path redacted to its last
    /// two components), the rest are counted and summarised in one line when the window ends.
    private struct ReconcileLogWindow {
        var start: Date
        var logged = 0
        var suppressed = 0
    }

    private var reconcileLogWindows: [LaneSubject: ReconcileLogWindow] = [:]
    static let reconcileLogBurst = 5
    static let reconcileLogInterval: TimeInterval = 60

    private func noteReconciles(_ subject: LaneSubject, _ held: [PendingReconcile]) async {
        guard !held.isEmpty else { return }
        stats.reconcilesParked += held.count
        let now = environment.clock.now()
        var window = reconcileLogWindows[subject] ?? ReconcileLogWindow(start: now)
        var lines: [String] = []
        if now.timeIntervalSince(window.start) >= Self.reconcileLogInterval {
            if window.suppressed > 0 {
                lines.append("\(window.suppressed) more operations held in the last window")
            }
            window = ReconcileLogWindow(start: now)
        }
        for item in held {
            if window.logged < Self.reconcileLogBurst {
                window.logged += 1
                // h3-sdk-fix-5-q1 (review sdk-2, S5): a held op's line names a peer's path (redacted, not escaped, by
                // `PendingReconcile.logLine`): the whole line escaped and bounded here.
                lines.append(HydrangeaPathBytes.printable(item.logLine, limit: 300))
            } else {
                window.suppressed += 1
            }
        }
        reconcileLogWindows[subject] = window
        for line in lines { await environment.log("lanes: \(Self.describe(subject)) \(line)") }
    }

    /// Each followed root lane that holds operations back, for a viewer ("N files pending
    /// reconcile on <host>"); lanes with none are left out.
    func rootLanePendingReconciles() -> [HydrangeaRootLanePendingReconcile] {
        followed.compactMap { subject, follow -> HydrangeaRootLanePendingReconcile? in
            guard case .projectRoot(let namespace, let writer) = subject else { return nil }
            let status = follow.replica.pendingReconcileStatus
            guard !status.isEmpty else { return nil }
            return HydrangeaRootLanePendingReconcile(
                projectUUID: namespace, writerDeviceID: writer, count: status.count,
                deletes: status.byOperation[.delete, default: 0]
                    + status.byOperation[.resetOmission, default: 0]
                    + status.byOperation[.renameSource, default: 0],
                overwrites: status.byOperation[.overwrite, default: 0]
                    + status.byOperation[.digestOnly, default: 0]
                    + status.byOperation[.renameTarget, default: 0])
        }.sorted { ($0.writerDeviceID, $0.projectUUID.uuidString) < ($1.writerDeviceID, $1.projectUUID.uuidString) }
    }

    // MARK: - Root lane marker (B5 root lanes)

    /// Remembers what a root lane's frame wrote into the checkout, stamped with the newest root
    /// pin seen now: everything up to that pin is covered by what the lane applies from here on.
    private func noteRootApplied(
        _ subject: LaneSubject, follow: Followed, receipt: LaneReceipt
    ) async {
        guard case .projectRoot(let namespace, let writer) = subject, follow.repo != nil,
            receipt.completedReset || !receipt.touched.isEmpty
        else { return }
        var marker = rootMarkers[subject] ?? RootMarker()
        if receipt.completedReset {
            marker.full = true
            marker.touched = [:]
        } else if !marker.full {
            // A reset still running is rewritten from the disk when it completes.
            if !follow.replica.isResetting { marker.touched.merge(receipt.touched) { _, new in new } }
        }
        marker.floor = await environment.latestRootPin(namespace, writer) ?? marker.floor
        rootMarkers[subject] = marker
    }

    /// Writes the pending marker updates of every root lane that has none in flight, without
    /// holding up the lane loop: the write waits for the project's writer lease.
    private func writeRootMarkers() {
        for (subject, marker) in rootMarkers where marker.dirty && markerWrites[subject] == nil {
            markerWrites[subject] = Task { [weak self] in
                await self?.writeRootMarker(subject)
                await self?.markerWriteFinished(subject)
            }
        }
    }

    private func markerWriteFinished(_ subject: LaneSubject) {
        markerWrites[subject] = nil
    }

    private func writeRootMarker(_ subject: LaneSubject) async {
        guard let marker = rootMarkers[subject], marker.dirty,
            case .projectRoot(_, let writer) = subject, let repo = followed[subject]?.repo
        else { return }
        // Taken before the await: what arrives while the write waits is the next update's.
        rootMarkers[subject] = nil
        markerWritesStarted += 1
        await environment.rootLaneApplied(
            writer, repo, marker.floor, marker.full ? nil : marker.touched)
    }

    /// Phase 1 is about to compare the root against this writer's marker: bring it up to date.
    func flushRootMarker(_ namespace: UUID, writer: String) async {
        let subject = LaneSubject.projectRoot(projectUUID: namespace, writerDeviceID: writer)
        if let running = markerWrites[subject] { await running.value }
        await writeRootMarker(subject)
    }

    /// Appends a frame's transcript to the mirror (a revert truncates first) and returns the
    /// mirror's held seq afterwards.
    private func applyTranscript(
        _ frame: LaneFrame, _ id: SessionID, _ mirror: HydrangeaLaneMirrorPort
    ) async -> UInt64? {
        if let revert = frame.revert {
            _ = await mirror.truncate(id, revert.throughSeq, revert.revertEpoch)
        }
        if let events = frame.events, !events.isEmpty {
            let before = await mirror.held(id)?.seq ?? 0
            if let after = await mirror.append(id, events), after > before {
                stats.transcriptEventsApplied += Int(after - before)
            }
        }
        return await mirror.held(id)?.seq
    }

    /// Paths a root-lane apply wrote into a tree this host also serves: never streamed back.
    private func noteEchoes(_ tree: URL, _ touched: [String: String?]) {
        let path = tree.path
        for (subject, stream) in served where stream.path == path {
            served[subject]?.publisher.noteApplied(touched)
        }
    }

    /// Makes a session lane a worktree of this host's checkout once its base is here, and moves
    /// its HEAD with the base afterwards. Git runs only when the base moved since the lane last
    /// stood at it (`laneHeads`), not on every pass; and after a try that failed (the base's
    /// commit not here yet, git refused), only for another base or once `worktreeRetries` lets it.
    private func attachWorktreeIfDue(_ subject: LaneSubject) async {
        guard case .session(let id) = subject, let follow = followed[subject], !follow.frozen,
            let repo = follow.repo, let base = follow.replica.state.base, !follow.replica.isResetting,
            follow.replica.cursor != nil
        else { return }
        let lane = follow.replica.treeRoot
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): a lane folder reached through a link gets no git and no attach: the
        // attach removed `<lane>/.git` and moved a gitfile in by path, then registered the folder, which a later
        // removal deleted through the link. Left alone and shown with the blocked applies; asked again next pass.
        let folder = follow.replica.folder
        if let refusal = folder.refusal {
            await noteFolderLeftAlone(folder, refusal, doing: "the worktree attach", project: follow.projectUUID)
            return
        }
        clearFolderLeftAlone(folder, doing: "the worktree attach")
        let attached = LaneWorktree.isAttached(folder)
        if attached, let head = laneHeads[subject], head.replica === follow.replica, head.base == base {
            // B9 W3: a mirror's worktree stays locked while it is followed (a lock taken off by
            // hand is put back); with the lock in place no git runs.
            if follow.role == .mirror, !LaneWorktree.isLocked(lane) {
                guard attachingWorktrees.insert(subject).inserted else { return }
                defer { attachingWorktrees.remove(subject) }
                await lockMirror(subject, lane, repo: repo)
            }
            return
        }
        if let retry = worktreeRetries[subject], retry.replica === follow.replica, retry.base == base,
            environment.clock.now() < retry.at
        {
            return
        }
        // The attach awaits git, and the actor runs other work meanwhile: the frame that completed
        // the reset and the next tick must not both attach the same lane.
        guard attachingWorktrees.insert(subject).inserted else { return }
        defer { attachingWorktrees.remove(subject) }
        worktreeGitPasses += 1
        // A failed try waits from when it began, however long its git took meanwhile.
        let started = environment.clock.now()
        if attached {
            var standing = await worktrees.head(lane) == base
            // B9 W3: a mirror's HEAD on a branch (checked out there by hand) is never moved: a
            // `reset --mixed` would move the branch. Asked again after the usual back-off.
            if !standing, follow.role == .mirror, Self.headIsOnBranch(lane) {
                await noteMirrorOnBranch(subject, lane)
                noteWorktreeTry(subject, follow.replica, base: base, succeeded: false, at: started)
                return
            }
            if !standing { standing = await worktrees.moveHead(lane, to: base) }
            if standing { laneHeads[subject] = LaneHead(replica: follow.replica, base: base) }
            noteWorktreeTry(subject, follow.replica, base: base, succeeded: standing, at: started)
            if follow.role == .mirror { await lockMirror(subject, lane, repo: repo) }
            return
        }
        // B9 W3: what an earlier lane left registered at a mirror's path (a locked entry whose
        // directory went, a move a crash cut short) is cleared before the mirror registers there.
        if follow.role == .mirror { await worktrees.dropStaleEntries(at: lane, repo: repo) }
        let made = await worktrees.attach(
            folder, repo: repo, base: base, name: Self.directoryName(id.rawValue))
        noteWorktreeTry(subject, follow.replica, base: base, succeeded: made, at: started)
        if made {
            laneHeads[subject] = LaneHead(replica: follow.replica, base: base)
            stats.worktreesAttached += 1
            await environment.log("lanes: \(Self.describe(subject)) is a worktree of \(repo)")
            // B9 W3: a mirror is a locked worktree from the moment it is one.
            if follow.role == .mirror { await lockMirror(subject, lane, repo: repo) }
        }
    }

    /// A lane's last failed worktree attach or HEAD move, for the replica and base it was for:
    /// until `at` no pass runs git for them again; a base that moves tries at once.
    private struct WorktreeRetry {
        weak var replica: LaneReplica?
        var base: String
        var at: Date
        var delay: TimeInterval
    }

    private var worktreeRetries: [LaneSubject: WorktreeRetry] = [:]
    /// The first wait after a failed try, doubled by each one after it for the same base, up to
    /// the second.
    static let worktreeRetryFirst: TimeInterval = 5
    static let worktreeRetryMax: TimeInterval = 60
    /// Passes of `attachWorktreeIfDue` that ran git. Read by tests.
    private(set) var worktreeGitPasses = 0

    /// A try's outcome: a failed one waits `delay` from `started`, when the try began, so the
    /// time its git took does not push the next one back.
    private func noteWorktreeTry(
        _ subject: LaneSubject, _ replica: LaneReplica, base: String, succeeded: Bool,
        at started: Date
    ) {
        guard !succeeded else {
            worktreeRetries[subject] = nil
            return
        }
        var delay = Self.worktreeRetryFirst
        if let last = worktreeRetries[subject], last.replica === replica, last.base == base {
            delay = min(last.delay * 2, Self.worktreeRetryMax)
        }
        worktreeRetries[subject] = WorktreeRetry(
            replica: replica, base: base, at: started.addingTimeInterval(delay), delay: delay)
    }

    /// The follower's lane for a subject. Read by tests and the drills.
    func replica(_ subject: LaneSubject) -> LaneReplica? { followed[subject]?.replica }

    /// Session lanes whose first reset completed at the generation they follow: what this host
    /// publishes as standby coverage (B5 §5.1).
    var laneCoverage: [HydrangeaStandbyCoverage] {
        var result: [HydrangeaStandbyCoverage] = []
        for (subject, follow) in followed {
            // A lease's checkout is no standby: it is never promoted and covers nothing. Nor is a
            // mirror (B9).
            guard case .session(let id) = subject, follow.role != .lease, follow.role != .mirror,
                let generation = follow.ownerGeneration,
                follow.replica.cursor != nil || follow.frozen
            else { continue }
            result.append(HydrangeaStandbyCoverage(
                sessionID: id, ownerDeviceID: follow.owner, ownerGeneration: generation))
        }
        // One lane per worktree: a session sharing its lane owner's lane is covered by it, at its
        // own generation.
        for (id, shared) in sharedLanes
        where followed[.session(sessionID: id)].map({ $0.role == .lease }) ?? true {
            guard let follow = sharedLaneFollow(shared), follow.ownerGeneration != nil,
                follow.replica.cursor != nil || follow.frozen
            else { continue }
            result.append(HydrangeaStandbyCoverage(
                sessionID: id, ownerDeviceID: follow.owner, ownerGeneration: shared.ownerGeneration))
        }
        // Canary 1039: sorted and unique, never capped here: `normalized` would keep the 256
        // lowest session IDs, and the registry's ranking (lane owners before sharers) would never
        // see a lane owner sorting past them (atlas, CAAF084B under 316 sharers).
        return HydrangeaStandbyRegistry.uncapped(result)
    }

    /// Whether this host follows `writer`'s root lane in `namespace` live: attached, and past its
    /// first reset. Phase 1 leaves that root's files to the lane.
    func rootLaneLive(_ namespace: UUID, writer: String) -> Bool {
        guard let follow = followed[.projectRoot(projectUUID: namespace, writerDeviceID: writer)]
        else { return false }
        return follow.attached && follow.replica.cursor != nil && !follow.replica.isResetting
    }

    /// Coverage as the standby registry reads it: ready lanes, and every lane held.
    var coverageState: HydrangeaLaneCoverageState {
        var held = Set<SessionID>()
        for (subject, follow) in followed where follow.role != .lease && follow.role != .mirror {
            if case .session(let id) = subject { held.insert(id) }
        }
        // Canary 1037: and which of them ride another session's lane, so the registry publishes
        // every lane owner first under the card's bound.
        var sharing = Set<SessionID>()
        for (id, shared) in sharedLanes where sharedLaneFollow(shared) != nil {
            held.insert(id)
            if followed[.session(sessionID: id)].map({ $0.role == .lease }) ?? true {
                sharing.insert(id)
            }
        }
        return HydrangeaLaneCoverageState(covered: laneCoverage, held: held, shared: sharing)
    }

    /// When a frame of each served standby's reset last left its lane, by peer (the owner's half of
    /// the election's grace, `HydrangeaStandbyElectionInputs.resetProgress`): the newest frame
    /// time seen while a reset was going out, kept after it finished so the standby still has its
    /// own apply and coverage publication to wait out. Sampled by every election pass.
    private var resetProgressSeen: [OutboxKey: Date] = [:]
    /// Canary 1036b: each served standby's outbox as the last sample found it (its generation and
    /// the payload bytes it had handed to the connection), so a sample can tell bulk left since.
    private var resetProgressSent: [OutboxKey: (generation: UInt64, bytes: Int)] = [:]
    /// Canary 1036b: when payload bytes of a standby's reset were last seen leaving its outbox.
    private var resetBytesSeenAt: [OutboxKey: Date] = [:]

    /// Whether a served standby's reset is in flight: listing parts still to go
    /// (`LanePublisher.Follower.isResetting`), or the listing out and not yet acked as applied
    /// (`resetOpSeq`), which is the chunk fill behind it. The listing alone is a part or two (the
    /// 1036 soak's 1,522,321-byte first frame), produced by the attach itself; the tens of MB after
    /// it go as missing chunks, with `isResetting` already false.
    private static func standbyResetInFlight(_ follower: LanePublisher.Follower) -> Bool {
        follower.isResetting || follower.resetOpSeq != nil
    }

    /// Owner: the newest reset-progress time per served session lane and standby peer, empty for
    /// a peer that never had a reset going out. Progress is a listing part produced
    /// (`lastFrameAt` while parts remain), or, for the whole reset (the chunk fill included),
    /// payload bytes that left the follower's outbox since the previous sample (a header-only
    /// keepalive carries none, so a follower that stopped taking chunks shows none). Sampled by
    /// every election pass; `HydrangeaStandbyElector.resetExtensionCap` bounds the grace it buys.
    func servedResetProgress() -> [SessionID: [String: Date]] {
        let now = environment.clock.now()
        var live = Set<OutboxKey>()
        var result: [SessionID: [String: Date]] = [:]
        for (subject, stream) in served {
            guard case .session(let id) = subject else { continue }
            for (peer, follower) in stream.publisher.followers where follower.role == .standby {
                let key = OutboxKey(subject: subject, peer: peer)
                live.insert(key)
                let inFlight = Self.standbyResetInFlight(follower)
                if follower.isResetting, !follower.hasUnstartedReset {
                    resetProgressSeen[key] = max(
                        resetProgressSeen[key] ?? .distantPast, follower.lastFrameAt)
                }
                if let outbox = outboxes[key] {
                    let previous = resetProgressSent[key]
                    let left = previous.map {
                        $0.generation == outbox.generation ? outbox.sentBytes > $0.bytes : outbox.sentBytes > 0
                    } ?? (outbox.sentBytes > 0)
                    if inFlight, left {
                        resetProgressSeen[key] = now
                        resetBytesSeenAt[key] = now
                    }
                    resetProgressSent[key] = (outbox.generation, outbox.sentBytes)
                }
                // Canary 1037: a reset in flight has no ack yet; one that finished (begun, no
                // longer in flight, nothing left in the outbox) is acked from the first sample
                // that finds it so, once per reset begun.
                if inFlight {
                    resetAckSeen[key] = nil
                } else if follower.resetsBegun > 0, (outboxes[key]?.pending ?? 0) == 0,
                    resetAckSeen[key]?.resets != follower.resetsBegun
                {
                    resetAckSeen[key] = (follower.resetsBegun, now)
                }
                if let seen = resetProgressSeen[key] { result[id, default: [:]][peer] = seen }
            }
        }
        for key in resetProgressSeen.keys where !live.contains(key) { resetProgressSeen[key] = nil }
        for key in resetProgressSent.keys where !live.contains(key) { resetProgressSent[key] = nil }
        for key in resetBytesSeenAt.keys where !live.contains(key) { resetBytesSeenAt[key] = nil }
        for key in resetAckSeen.keys where !live.contains(key) { resetAckSeen[key] = nil }
        return result
    }

    /// Canary 1037: per served standby, the resets begun for it when its last one was seen acked,
    /// and when (sampled by `servedResetProgress`).
    private var resetAckSeen: [OutboxKey: (resets: Int, at: Date)] = [:]

    /// Owner, Canary 1037: when each served standby's reset was last seen acked, per session lane
    /// and peer, as `servedResetProgress` last sampled it (read right after it by every election
    /// pass): the elector then waits `HydrangeaStandbyElector.coverageSettleSeconds` for the
    /// coverage the standby publishes once it applied the reset.
    func servedResetAcks() -> [SessionID: [String: Date]] {
        var result: [SessionID: [String: Date]] = [:]
        for (key, ack) in resetAckSeen {
            guard case .session(let id) = key.subject else { continue }
            result[id, default: [:]][key.peer] = ack.at
        }
        return result
    }

    /// Owner, Canary 1036b: what the served lane of `id` holds for standby `peer` now, for the
    /// election's set-aside line: whether its reset is in flight and in which half, the resets
    /// begun for it, the frames and payload bytes it was sent, when bytes last left during a
    /// reset, and what its outbox still holds. Nil when `peer` does not follow the lane here.
    func servedResetFacts(_ id: SessionID, peer: String) -> String? {
        let subject = LaneSubject.session(sessionID: id)
        guard let follower = served[subject]?.publisher.followers[peer] else { return nil }
        let key = OutboxKey(subject: subject, peer: peer)
        let now = environment.clock.now()
        let phase = follower.hasUnstartedReset ? "held before its first part"
            : follower.isResetting ? "listing parts left"
            : follower.resetOpSeq != nil ? "listing out, chunk fill until applied" : "none"
        var facts = "lane reset: \(phase), resets begun \(follower.resetsBegun), "
            + "frames \(follower.frameSeq), missing chunks queued \(follower.queuedMissingChunks)"
        if let outbox = outboxes[key] {
            // Canary 1039: bytes and frames from one counter (payload-bearing frames), then
            // every frame handed off, header-only and event frames included.
            facts += ", sent \(outbox.sentBytes) B in \(outbox.sentPayloadFrames) payload frames"
                + " (\(outbox.sent) frames in all), pending \(outbox.pending) frames"
                + " (\(max(0, outbox.queuedBytes - outbox.sentBytes)) B)" + (outbox.parked ? ", parked" : "")
        } else {
            facts += ", no outbox"
        }
        if let at = resetBytesSeenAt[key] {
            facts += ", reset bytes last left \(Int(now.timeIntervalSince(at))) s ago"
        } else {
            facts += ", no reset bytes seen leaving"
        }
        return facts
    }

    /// Sessions whose mirror the stream writes now.
    var streamedSessions: Set<SessionID> {
        var result = Set<SessionID>()
        for (subject, follow) in followed where follow.attached && follow.transcriptStreaming {
            if case .session(let id) = subject { result.insert(id) }
        }
        return result
    }

    private func publishStreamed() async {
        let current = streamedSessions
        guard current != lastStreamed || installedGeneration != lastStreamedGeneration else { return }
        lastStreamed = current
        lastStreamedGeneration = installedGeneration
        await environment.setStreamedSessions(current)
    }

    private func publishReadiness() async {
        noteCoverageDiagnostics(now: environment.clock.now())
        let current = laneCoverage
        guard current != lastReady else { return }
        lastReady = current
        await environment.readinessChanged()
    }

    /// Canary 1037: each session the ledger offered on the last pass, and its owner generation
    /// then (what the standby registry matches a lane's coverage against).
    private var standbyCandidateGenerations: [SessionID: UInt64] = [:]
    /// Canary 1037: the coverage line last logged per standby lane, and when a "not covering"
    /// line last went out for it.
    private var coverageNoted: [SessionID: String] = [:]
    private var coverageMissLoggedAt: [SessionID: Date] = [:]
    /// The least time between two "not covering" lines of one session.
    static let coverageMissLogInterval: TimeInterval = 60

    /// Canary 1037: whether this host's own standby lane of a session counts as coverage, as the
    /// standby registry will judge it (`laneCoverage`, then the ledger's owner and generation),
    /// and if not, why. Nil for a lane that is no standby (a lease, a mirror, a root).
    func coverageDiagnosis(_ id: SessionID) -> String? {
        let subject = LaneSubject.session(sessionID: id)
        guard let follow = followed[subject], follow.role == .standby else { return nil }
        if follow.replica.cursor == nil && !follow.frozen {
            return "not covering session \(id.rawValue): cursor nil"
                + (follow.replica.isResetting ? " (reset in flight)" : " (first reset not applied)")
        }
        guard let generation = follow.ownerGeneration else {
            return "not covering session \(id.rawValue): owner generation unknown"
        }
        guard standbyCandidateSessions?.contains(id) != false else {
            return "not covering session \(id.rawValue): the session left the ledger"
        }
        if let owner = standbyCandidateOwners[id], owner != follow.owner {
            return "not covering session \(id.rawValue): owner \(follow.owner) != \(owner)"
        }
        if let expected = standbyCandidateGenerations[id], expected != generation {
            return "not covering session \(id.rawValue): owner generation \(generation) != \(expected)"
        }
        if let since = unwantedHeldSince[subject] {
            return "not covering session \(id.rawValue): no longer named its standby here "
                + "(held \(Int(environment.clock.now().timeIntervalSince(since))) s)"
        }
        return "covering session \(id.rawValue) gen=\(generation)"
    }

    /// Canary 1037: logs `standby: covering session <id> gen=<n>` when a standby lane comes to
    /// count as coverage, and `standby: not covering session <id>: <why>` when it does not, each
    /// once per change, the second at most once per `coverageMissLogInterval` per session.
    private func noteCoverageDiagnostics(now: Date) {
        var live = Set<SessionID>()
        for (subject, follow) in followed where follow.role == .standby {
            guard case .session(let id) = subject, let diagnosis = coverageDiagnosis(id) else {
                continue
            }
            live.insert(id)
            // The held time moves every pass: the line changes with its reason, not its count.
            let reason = diagnosis.hasPrefix("not covering")
                ? diagnosis.components(separatedBy: " (held ").first ?? diagnosis : diagnosis
            guard coverageNoted[id] != reason else { continue }
            if reason.hasPrefix("not covering") {
                if let last = coverageMissLoggedAt[id],
                    now.timeIntervalSince(last) < Self.coverageMissLogInterval
                {
                    continue
                }
                coverageMissLoggedAt[id] = now
            }
            coverageNoted[id] = reason
            logLaneLine("standby: " + diagnosis)
        }
        coverageNoted = coverageNoted.filter { live.contains($0.key) }
        coverageMissLoggedAt = coverageMissLoggedAt.filter { live.contains($0.key) }
    }

    private func discard(_ subject: LaneSubject) async {
        if case .projectRoot(let namespace, let writer) = subject {
            // The lane's files stay in the root: its marker must say so before the lane is gone.
            await flushRootMarker(namespace, writer: writer)
        }
        // B9 W4: a mirror whose session its owner tombstoned (it left the ledger) is adopted as
        // this Mac's own local tree when it can be: it stops being followed and stays, tree and
        // state, where it is (`adoptTombstonedMirror`).
        if case .session(let id) = subject, await adoptTombstonedMirror(subject, id) { return }
        guard let follow = followed.removeValue(forKey: subject) else { return }
        if case .session(let id) = subject {
            if follow.role == .mirror {
                // B9 W3: its local edits set aside first, and never under a process working in
                // it: kept, tree and state (its record) stay, and the earlier-run sweep
                // (`collectMirrors`) asks again.
                let removal = await removeMirrorTree(
                    follow.replica.treeRoot, session: id, project: follow.projectUUID,
                    repo: follow.repo, baseline: follow.replica.state)
                if removal == .kept { return }
            } else {
                // h3-sdk-fix-4-p1 (S1-A): the folder by the replica's own walk; one reached through a link is left
                // alone and shown with the blocked applies (its state goes all the same: nothing follows it now).
                let folder = follow.replica.folder
                if let refusal = await worktrees.remove(folder, repo: follow.repo) {
                    await noteFolderLeftAlone(folder, refusal, doing: "the removal", project: follow.projectUUID)
                } else {
                    clearFolderLeftAlone(folder)
                }
            }
        }
        // A root lane's tree is the project's own checkout: only the lane's state goes.
        try? FileManager.default.removeItem(at: follow.replica.stateRoot)
    }

    /// Drops a promoted lane's bookkeeping; its tree is the session's worktree now.
    private func forget(_ subject: LaneSubject) {
        guard let follow = followed.removeValue(forKey: subject) else { return }
        try? FileManager.default.removeItem(at: follow.replica.stateRoot)
    }

    // MARK: - One lane per worktree

    /// The worktree a session lane carries for its group: the owner device, and the project and
    /// path its sessions share (`HydrangeaSessionLaneGroups.Key`).
    struct SessionLaneGroup: Sendable, Hashable {
        var ownerDeviceID: String
        var key: HydrangeaSessionLaneGroups.Key
    }

    /// A session whose worktree's lane is another member's: covered by that lane.
    private struct SharedLane {
        var laneOwner: SessionID
        var group: SessionLaneGroup
        /// The sharing session's own owner generation, which its coverage names.
        var ownerGeneration: UInt64
    }

    /// A lane the last pass would follow: its session and the ones it carries, its own first.
    private struct PlannedLane {
        var candidate: HydrangeaStandbyCandidate
        var group: SessionLaneGroup?
        var sessions: [HydrangeaStandbyCandidate]
        var active: Bool { sessions.contains { $0.status?.hasTurnInFlight == true } }
        var lastActivity: Date { sessions.compactMap(\.updatedAt).max() ?? .distantPast }
    }

    /// Follower: what the last pass made of the ledger. Sessions sharing a member's lane; each
    /// group's lane owner and members, lane owner first; and the sessions with no lane at all
    /// (finished, in an nvrsion trunk, or in a worktree its owner serves none for), by project.
    private var sharedLanes: [SessionID: SharedLane] = [:]
    private var laneGroupOwners: [SessionLaneGroup: SessionID] = [:]
    private var laneGroupMembers: [SessionLaneGroup: [SessionID]] = [:]
    private var lanelessSessions: [SessionID: UUID] = [:]
    /// Lane owners of groups whose lane this host does not stand by for (another host does, or
    /// none), by project: their lanes from an earlier run go (`collectEarlierLanes`).
    private var unfollowedLaneOwners: [SessionID: UUID] = [:]
    /// A lane owner the owner turned away: since when, and why.
    private struct LaneRefusal {
        var at: Date
        var reason: LaneEndReason
    }
    /// Lane owners the owner turned away (`sessionGone`, `notDesignated`), per group: while a
    /// refusal holds, the group's next member is asked for instead.
    private var laneRefusals: [SessionLaneGroup: [SessionID: LaneRefusal]] = [:]
    /// The members turned away since the group's lane last brought anything, and when a refusal
    /// last moved the group's lane.
    private var laneRefusalRound: [SessionLaneGroup: Set<SessionID>] = [:]
    private var lastRefusalMove: [SessionLaneGroup: Date] = [:]
    /// A group whose every member the owner turned away while this host followed it only for its
    /// own "Standby Mac": until when it is left alone, and the members it had then.
    private struct LanelessHold {
        var since: Date
        var until: Date
        var members: Set<SessionID>
    }
    /// Groups the owner serves no lane for (a project root's chats, which have no lane), left
    /// alone until their hold ends.
    private var lanelessGroups: [SessionLaneGroup: LanelessHold] = [:]
    /// What the share and per-owner lines last said, so each logs once per change.
    private var loggedShares: [SessionID: String] = [:]
    private var loggedPeerLanes: [String: String] = [:]
    /// Sessions whose lanes from an earlier run this run has looked for (`collectEarlierLanes`).
    private var sweptEarlierLanes: Set<SessionID> = []

    /// Canary 1039: a standby lane an earlier run left (staged or not, with a cursor) for a
    /// session whose owner does not name this host on the first passes after a relaunch: kept as
    /// it is, tree, state and record, until the owner names this host again (`open` resumes it by
    /// cursor) or `retainedEarlierLaneEnd` says it goes.
    private struct RetainedEarlierLane {
        var project: UUID
        /// The owner the ledger named for the session when it was retained.
        var owner: String
        /// A staged lane's state was there (`sessions/<id>/state`), and the tree its record names.
        var staged: Bool
        var stagedTree: String?
        /// The pass that retained it (the ledger had loaded), and the first pass that saw its
        /// owner connected: the window runs from there.
        var since: Date
        var ownerSeenAt: Date?
    }

    private var retainedEarlierLanes: [SessionID: RetainedEarlierLane] = [:]
    /// How long a retained lane waits once its owner was seen, and at most when it never was.
    static let retainedEarlierLaneWindow: TimeInterval = 600
    static let retainedEarlierLaneUnseenWindow: TimeInterval = 1800
    /// The lane each promoted session was promoted from: its own, or its lane owner's.
    private var promotionLanes: [SessionID: SessionID] = [:]
    /// Frames being received, per lane: a lane does not move while one is (`rekeyFollowed`).
    private var receiving: [LaneSubject: Int] = [:]

    /// The base an attached lane's HEAD last stood at, for the replica it was moved for: while
    /// both hold, `attachWorktreeIfDue` runs no git.
    private struct LaneHead {
        weak var replica: LaneReplica?
        var base: String
    }

    private var laneHeads: [LaneSubject: LaneHead] = [:]

    /// Owner: a lane whose session stopped carrying its worktree, kept by path for the group's
    /// next lane owner to carry on (`adoptWorktreeLane`), with the native file it streamed.
    private struct RetiredLane {
        var publisher: LanePublisher
        var from: SessionID
        var native: HydrangeaNativeTranscriptLocation?
        var at: Date
    }

    private var retiredLanes: [String: RetiredLane] = [:]

    /// How long the owner's refusal of a lane owner steers its group to the next member.
    static let laneRefusalHold: TimeInterval = 600
    /// How long a group whose owner serves it no lane is left before it is asked again; one
    /// refusal round (`endedRetry`) once its members changed, since the member the owner carries
    /// its lane under may only now be in the ledger.
    static let lanelessHold: TimeInterval = 600
    /// How long a retired lane waits for the next lane owner of its worktree, and how many wait
    /// at once (each holds its ring, up to `ringBytes`): past that the oldest goes.
    static let retiredLaneGrace: TimeInterval = 60
    static let maxRetiredLanes = 4
    private static let lanelessNote = "no session lane (project root or trunk checkout)"

    /// A stopped service keeps no lane waiting to be carried on, no refusal or hold, and logs
    /// and sweeps afresh.
    private func forgetWorktreeLanes() {
        retiredLanes.removeAll()
        loggedShares.removeAll()
        loggedPeerLanes.removeAll()
        sweptEarlierLanes.removeAll()
        retainedEarlierLanes.removeAll()
        sharedLanes.removeAll()
        laneGroupOwners.removeAll()
        laneGroupMembers.removeAll()
        lanelessSessions.removeAll()
        unfollowedLaneOwners.removeAll()
        laneRefusals.removeAll()
        laneRefusalRound.removeAll()
        lastRefusalMove.removeAll()
        lanelessGroups.removeAll()
        promotionLanes.removeAll()
        laneHeads.removeAll()
        worktreeRetries.removeAll()
    }

    /// Why a standby is turned away from `sessionID`'s own lane, or nil when the lane is its own.
    private static func sharedLaneRefusal(
        _ sessionID: SessionID, _ worktree: HydrangeaSessionWorktree
    ) -> String? {
        if worktree.laneless { return lanelessNote }
        guard let owner = worktree.laneOwnerSessionID, owner != sessionID else { return nil }
        return "shares \(owner.rawValue)'s lane for \(HydrangeaSessionLaneGroups.basename(worktree.path))"
    }

    private static func isSharedLaneNote(_ note: String) -> Bool {
        note.hasPrefix("shares ") || note == lanelessNote
    }

    /// Owner: before `sessionID`'s lane starts for its standby, a lane served here of the same
    /// worktree under a session that no longer carries it (gone, or sharing) is retired, and a
    /// retired lane of the worktree carries on under `sessionID`: the same ring, shadow and epoch,
    /// so a standby's cursor from the old lane resumes. The old session's native file is reset on
    /// the lane first, so no replay leaves it in the standby's copy.
    private func adoptWorktreeLane(
        _ sessionID: SessionID, path: String, ownerGeneration: UInt64?, key: HydrangeaLaneKey
    ) async {
        for (other, stream) in served where stream.path == path {
            guard case .session(let otherID) = other, otherID != sessionID else { continue }
            let worktree = await environment.delegate.sessionWorktree(otherID)
            guard served[other] != nil else { continue }
            if let worktree {
                guard worktree.path == path, Self.sharedLaneRefusal(otherID, worktree) != nil
                else { continue }
                _ = releaseSharedLane(other, laneless: worktree.laneless)
            } else {
                retireSessionLane(other, reason: .sessionGone)
            }
        }
        await resolveSource()
        let subject = LaneSubject.session(sessionID: sessionID)
        guard served[subject] == nil, let retired = retiredLanes[path],
            retired.publisher.sealer.keyGeneration == key.generation,
            let local = environment.localDeviceID()
        else { return }
        retiredLanes[path] = nil
        let old = retired.publisher
        let now = environment.clock.now()
        served[subject] = Served(
            publisher: LanePublisher(
                subject: subject, writerDeviceID: local, ownerGeneration: ownerGeneration,
                sealer: old.sealer, capturer: old.capturer, log: old.log),
            path: path, pending: nil, lastScan: now, lastValidated: now)
        served[subject]?.publisher.sharedChunks = followerChunks
        startWatch(subject, path: path)
        if let native = retired.native, retired.from != sessionID,
            let made = produce(subject, { publisher, admit, now in
                publisher.publish(
                    ops: [.nativeReset(
                        backendSessionID: native.backendSessionID, relativePath: native.relativePath)],
                    now: now, admit: admit)
            })
        {
            deliver(subject, made.frames, made.gate)
            settleAdmissions(subject, made.gate)
        }
        await environment.log(
            "lanes: session \(sessionID.rawValue) now carries \(retired.from.rawValue)'s lane for "
                + "\(HydrangeaSessionLaneGroups.basename(path)); cursor kept")
    }

    /// Owner: `subject`'s session no longer carries its worktree's lane (it went, or it shares
    /// another session's now), and another session lives in the worktree. Its followers are
    /// ended with `reason`, and its publisher (ring, shadow, epoch) waits under the path for
    /// `retiredLaneGrace`, for the group's next lane owner to carry it on; at most
    /// `maxRetiredLanes` wait, the oldest going first. While the session lives, a lane a lease
    /// follows (C5) keeps serving.
    @discardableResult
    private func retireSessionLane(_ subject: LaneSubject, reason: LaneEndReason) -> Bool {
        guard case .session(let sessionID) = subject, let stream = served[subject] else {
            return false
        }
        if reason != .sessionGone,
            stream.publisher.followers.values.contains(where: { $0.role == .lease })
        {
            return false
        }
        end(subject, reason: reason)
        retiredLanes[stream.path] = RetiredLane(
            publisher: stream.publisher, from: sessionID, native: stream.native.location,
            at: environment.clock.now())
        while retiredLanes.count > Self.maxRetiredLanes,
            let oldest = retiredLanes.min(by: { $0.value.at < $1.value.at })?.key
        {
            retiredLanes[oldest] = nil
        }
        return true
    }

    /// Whether a live session of this host other than `sessionID` runs in `path` (one lane per
    /// worktree): only then is a lane its session left kept for a next lane owner.
    private func liveSessionShares(_ path: String, besides sessionID: SessionID) async -> Bool {
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        return await environment.delegate.standbySessions().contains {
            $0.sessionID != sessionID && !$0.laneless
                && $0.worktreePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == wanted
        }
    }

    /// Owner: a served lane whose session shares another's worktree lane now, or has none. With
    /// no lease following it, its followers are ended (`notDesignated`), and a shared one is
    /// retired for the lane owner to carry on. While a lease follows it (C5) nothing changes and
    /// it returns false: the lane keeps serving every follower, a standby still attached
    /// included, until the lease ends. A standby asking anew is refused (`resolve`), and one
    /// attached moves to the lane owner's lane from its own side (`rekeySharedLanes`).
    private func releaseSharedLane(_ subject: LaneSubject, laneless: Bool) -> Bool {
        guard let stream = served[subject],
            !stream.publisher.followers.values.contains(where: { $0.role == .lease })
        else { return false }
        guard !laneless else {
            end(subject, reason: .notDesignated)
            return true
        }
        return retireSessionLane(subject, reason: .notDesignated)
    }

    /// One lane per worktree, follower side. The ledger's candidates are grouped by owner,
    /// project and worktree path (`HydrangeaSessionLaneGroups`): each group's lane is its lane
    /// owner's, followed when that session designates this host, and it covers every member. A
    /// finished session, one in an nvrsion trunk, and one in a worktree its owner serves no lane
    /// for get none; a summary naming no worktree keeps a lane of its own. A lane owner the owner
    /// turned away is passed over for the next member while the refusal holds: where the two
    /// views of a group differ, the owner's wins. Past `maxSessionLanesPerPeer` lanes from one
    /// owner, the oldest idle ones are left out. Returns the lanes to follow.
    private func planSessionLanes(
        _ candidates: [HydrangeaStandbyCandidate], local: String?, pin: String?
    ) async -> [(candidate: HydrangeaStandbyCandidate, group: SessionLaneGroup?)] {
        let now = environment.clock.now()
        // Canary 1041: a `notDesignated` refusal also ends once the owner's summary names this
        // host the member's standby (its election has run since): the owner's word wins.
        let namedHere = Set(candidates.filter { local != nil && $0.standbyDeviceID == local }.map(\.sessionID))
        laneRefusals = laneRefusals.compactMapValues { refused in
            let holding = refused.filter {
                now.timeIntervalSince($0.value.at) < Self.laneRefusalHold
                    && !($0.value.reason == .notDesignated && namedHere.contains($0.key))
            }
            return holding.isEmpty ? nil : holding
        }
        lanelessGroups = lanelessGroups.filter { now < $0.value.until }
        var lanes: [PlannedLane] = []
        var grouped: [SessionLaneGroup: [HydrangeaStandbyCandidate]] = [:]
        var laneless: [SessionID: UUID] = [:]
        for candidate in candidates where candidate.ownerDeviceID != local {
            guard let projectUUID = candidate.projectUUID else { continue }
            guard candidate.status?.isTerminal != true else {
                laneless[candidate.sessionID] = projectUUID
                continue
            }
            guard let path = candidate.worktreePath, !path.isEmpty else {
                if candidate.designates(local, pin: pin) {
                    lanes.append(PlannedLane(candidate: candidate, group: nil, sessions: [candidate]))
                }
                continue
            }
            guard !HydrangeaSessionLaneGroups.isTrunkPath(path) else {
                laneless[candidate.sessionID] = projectUUID
                continue
            }
            let group = SessionLaneGroup(
                ownerDeviceID: candidate.ownerDeviceID,
                key: HydrangeaSessionLaneGroups.Key(projectUUID: projectUUID, worktreePath: path))
            grouped[group, default: []].append(candidate)
        }
        var shared: [SessionID: SharedLane] = [:]
        var owners: [SessionLaneGroup: SessionID] = [:]
        var members: [SessionLaneGroup: [SessionID]] = [:]
        var unfollowed: [SessionID: UUID] = [:]
        for (group, list) in grouped {
            let ordered = list.sorted {
                HydrangeaSessionLaneGroups.precedes(Self.laneMember($0, group), Self.laneMember($1, group))
            }
            if var hold = lanelessGroups[group] {
                // Members came or went since the hold began: the member the owner carries the
                // lane under may only now be in the ledger, so the group is asked again after one
                // refusal round rather than the whole hold.
                if Set(ordered.map(\.sessionID)) != hold.members {
                    hold.until = min(hold.until, hold.since.addingTimeInterval(Self.endedRetry))
                    lanelessGroups[group] = hold
                }
                if now < hold.until {
                    for member in ordered { laneless[member.sessionID] = group.key.projectUUID }
                    continue
                }
                lanelessGroups[group] = nil
            }
            let refused = laneRefusals[group] ?? [:]
            var owner = ordered.first { refused[$0.sessionID] == nil } ?? ordered[0]
            // Canary 1041: never under a member the owner does not name here merely because the
            // one it names was turned away `notDesignated`: the group waits on the named one (its
            // lane asks again at the `endedRetry` pace) rather than following a sharer.
            if owner.standbyDeviceID != local,
                let named = ordered.first(where: {
                    namedHere.contains($0.sessionID) && refused[$0.sessionID]?.reason == .notDesignated
                })
            {
                owner = named
            }
            // A lane moved because the owner turned it away moves again only after `endedRetry`:
            // the two views of a worktree may take that long to agree, and each move is a round
            // trip. Until then it stays with the member it follows now.
            if let moved = lastRefusalMove[group], now.timeIntervalSince(moved) < Self.endedRetry,
                let current = ordered.first(where: {
                    let follow = followed[.session(sessionID: $0.sessionID)]
                    return follow?.laneGroup == group && follow?.role == .standby
                })
            {
                owner = current
            }
            owners[group] = owner.sessionID
            members[group] = ordered.map(\.sessionID)
            let others = ordered.filter { $0.sessionID != owner.sessionID }
            for member in others {
                shared[member.sessionID] = SharedLane(
                    laneOwner: owner.sessionID, group: group, ownerGeneration: member.ownerGeneration)
            }
            if owner.designates(local, pin: pin) {
                lanes.append(PlannedLane(candidate: owner, group: group, sessions: [owner] + others))
            } else {
                unfollowed[owner.sessionID] = group.key.projectUUID
            }
        }
        // The safety net: at most `maxSessionLanesPerPeer` lanes from one owner; those with a
        // turn in flight first, then the most recently active, so the oldest idle ones go.
        let cap = max(1, environment.maxSessionLanesPerPeer)
        var kept: [PlannedLane] = []
        var leftOut: [String: [PlannedLane]] = [:]
        for (peer, list) in Dictionary(grouping: lanes, by: { $0.candidate.ownerDeviceID }) {
            let ranked = list.sorted { a, b in
                if a.active != b.active { return a.active }
                if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
                return a.candidate.sessionID.rawValue < b.candidate.sessionID.rawValue
            }
            kept += ranked.prefix(cap)
            if ranked.count > cap { leftOut[peer] = Array(ranked.dropFirst(cap)) }
        }
        sharedLanes = shared
        boundLeftOutSessions = Set(leftOut.values.flatMap { $0.map(\.candidate.sessionID) })
        laneGroupOwners = owners
        laneGroupMembers = members
        lanelessSessions = laneless
        unfollowedLaneOwners = unfollowed
        laneRefusalRound = laneRefusalRound.filter { members[$0.key] != nil }
        lastRefusalMove = lastRefusalMove.filter { now.timeIntervalSince($0.value) < Self.endedRetry }
        await logSessionLanes(kept, leftOut: leftOut, cap: cap)
        return kept.map { ($0.candidate, $0.group) }
    }

    private static func laneMember(
        _ candidate: HydrangeaStandbyCandidate, _ group: SessionLaneGroup
    ) -> HydrangeaSessionLaneGroups.Member {
        HydrangeaSessionLaneGroups.Member(
            sessionID: candidate.sessionID, projectUUID: group.key.projectUUID,
            worktreePath: group.key.worktreePath,
            workerParentSessionID: candidate.workerParentSessionID, createdAt: candidate.createdAt)
    }

    /// The lane lines, each once per change: every session sharing a lane this host follows
    /// (`lanes: session <id> shares <owner>'s lane for <worktree>`), and per owner the lanes it
    /// follows and the sessions they carry, with what the bound left out, oldest first.
    private func logSessionLanes(
        _ lanes: [PlannedLane], leftOut: [String: [PlannedLane]], cap: Int
    ) async {
        var lines: [String] = []
        // One line per lane, keyed by the lane owner's session; the value is the full membership
        // (not the printed line, which names only three) so an unchanged set logs nothing.
        var shares: [SessionID: String] = [:]
        for lane in lanes.sorted(by: { $0.candidate.sessionID.rawValue < $1.candidate.sessionID.rawValue }) {
            guard let group = lane.group else { continue }
            let sharing = lane.sessions.dropFirst().map(\.sessionID.rawValue).sorted()
            guard !sharing.isEmpty else { continue }
            let owner = lane.candidate.sessionID
            let worktree = HydrangeaSessionLaneGroups.basename(group.key.worktreePath)
            let signature = worktree + "|" + sharing.joined(separator: ",")
            shares[owner] = signature
            guard loggedShares[owner] != signature else { continue }
            var named = Array(sharing.prefix(3))
            if sharing.count > named.count { named.append("+\(sharing.count - named.count) more") }
            lines.append(
                "lanes: \(sharing.count) sessions share \(owner.rawValue)'s lane for \(worktree) ("
                    + named.joined(separator: ", ") + ")")
        }
        loggedShares = shares
        var peers: [String: String] = [:]
        let byPeer = Dictionary(grouping: lanes, by: { $0.candidate.ownerDeviceID })
        for peer in Set(byPeer.keys).union(leftOut.keys).union(loggedPeerLanes.keys).sorted() {
            let followed = byPeer[peer] ?? []
            var line = "lanes: session lanes for \(peer): \(followed.count) lanes, "
                + "\(followed.reduce(0) { $0 + $1.sessions.count }) sessions"
            if let out = leftOut[peer] {
                let oldest = out.reversed().map(\.candidate.sessionID.rawValue)
                var named = Array(oldest.prefix(HydrangeaStandbyElector.noStandbyLineIDLimit))
                if oldest.count > named.count { named.append("+\(oldest.count - named.count) more") }
                line += "; over the bound of \(cap), \(out.count) idle lanes not followed ("
                    + named.joined(separator: ", ") + ")"
            }
            if followed.isEmpty, leftOut[peer] == nil {
                // Nothing from this owner any more: said once, then forgotten.
                if loggedPeerLanes[peer] != nil { lines.append(line) }
                continue
            }
            peers[peer] = line
            if loggedPeerLanes[peer] != line { lines.append(line) }
        }
        loggedPeerLanes = peers
        for line in lines { await logAfterQueued(line) }
    }

    /// The lane covering a sharing session: its lane owner's, followed here as a standby lane
    /// from the same owner.
    private func sharedLaneFollow(_ shared: SharedLane) -> Followed? {
        guard let follow = followed[.session(sessionID: shared.laneOwner)],
            follow.role == .standby, follow.owner == shared.group.ownerDeviceID
        else { return nil }
        return follow
    }

    private func isFollowedTree(_ tree: URL) -> Bool {
        let path = tree.standardizedFileURL.path
        return followed.values.contains { $0.replica.treeRoot.standardizedFileURL.path == path }
    }

    /// The session promoted from `lane`'s lane, if one is.
    private func promotedSession(onLane lane: SessionID) -> SessionID? {
        promotionLanes.first { $0.value == lane }?.key
    }

    /// The owner ended a group's lane this host follows. When its session went or carries no lane
    /// there (`sessionGone`, `notDesignated`), another member is asked for while the refusal
    /// holds, the lane moving to it with its cursor (`rekeySharedLanes`): the owner's view of the
    /// group breaks the tie. A session that went gives way to the next member; one the owner
    /// says shares another's lane lets the members before it that went be asked again (one may be
    /// back), but not those it also turned away as sharing, so a walk through the group asks each
    /// member once. A group whose every member was turned away in a row while this host followed
    /// it only for its own "Standby Mac" (a project root's chats) has no lane for `lanelessHold`,
    /// and its lane goes.
    private func noteLaneRefused(
        _ subject: LaneSubject, reason: LaneEndReason, by peer: String
    ) async {
        guard reason == .sessionGone || reason == .notDesignated, case .session(let id) = subject,
            let follow = followed[subject], follow.role == .standby, let group = follow.laneGroup,
            let members = laneGroupMembers[group]
        else { return }
        let now = environment.clock.now()
        // Canary 1041: a relaunched owner refuses `notDesignated` until its first election has
        // the peers' cards; such a refusal right after its connection came up says nothing about
        // the group. Not held: the lane asks again at the `endedRetry` pace (its `endedAt`). Only
        // for a lane the owner's summary names this host for (`elected`): one followed for this
        // host's own "Standby Mac" walks its group as before.
        if reason == .notDesignated, follow.elected,
            now.timeIntervalSince(ownerConnectedSince[peer] ?? now) < Self.endedRetry
        {
            if allowLaneLog("early-refusal|\(id.rawValue)|\(peer)", now: now) {
                logLaneLine(
                    "lanes: session \(id.rawValue) refused notDesignated by \(Self.peerLabel(peer)) "
                        + "\(Int(now.timeIntervalSince(ownerConnectedSince[peer] ?? now))) s after it "
                        + "connected: not held, asked again in \(Int(Self.endedRetry)) s")
            }
            return
        }
        var refused = laneRefusals[group] ?? [:]
        if reason == .notDesignated, let index = members.firstIndex(of: id) {
            for earlier in members[..<index] where refused[earlier]?.reason == .sessionGone {
                refused[earlier] = nil
            }
        }
        refused[id] = LaneRefusal(at: now, reason: reason)
        laneRefusals[group] = refused
        laneRefusalRound[group, default: []].insert(id)
        guard reason == .notDesignated, !follow.elected,
            members.allSatisfy({ laneRefusalRound[group]?.contains($0) == true })
        else { return }
        lanelessGroups[group] = LanelessHold(
            since: now, until: now.addingTimeInterval(Self.lanelessHold), members: Set(members))
        laneRefusals[group] = nil
        laneRefusalRound[group] = nil
        await environment.log(
            "lanes: session \(id.rawValue) has no session lane: \(peer) serves none for "
                + "\(HydrangeaSessionLaneGroups.basename(group.key.worktreePath)); asking again in "
                + "\(Int(Self.lanelessHold / 60)) min")
    }

    /// A standby lane not wanted any more because another member of its worktree's group carries
    /// the lane now (the lane owner went, or the owner turned it away) moves to that member,
    /// rather than being discarded and fetched afresh (`rekeyFollowed`); so does a mirror (B9), to
    /// the member its group is mirrored under now (`plannedMirrorMembers`). Returns the lanes whose
    /// move waits (a worktree attach or a frame of the lane in flight), which stay this pass and
    /// move on the next, and the members they move to, which are not opened meanwhile: a target
    /// opened afresh would turn the move into a reset of the whole tree.
    private func rekeySharedLanes(
        _ desired: [LaneSubject: Desired]
    ) async -> (moving: Set<LaneSubject>, targets: Set<LaneSubject>) {
        var claimed = Set<SessionID>()
        var moving = Set<LaneSubject>()
        var targets = Set<LaneSubject>()
        for (subject, follow) in followed {
            guard case .session(let id) = subject, desired[subject] == nil,
                follow.role == .standby || follow.role == .mirror, !follow.frozen, !follow.promoted,
                let group = follow.laneGroup
            else { continue }
            // A mirror (B9) moves to the member its group is mirrored under now, so it resumes
            // from its cursor on the ring the owner carries on under that member.
            let mirror = follow.role == .mirror
            guard let owner = mirror ? plannedMirrorMembers[group] : laneGroupOwners[group],
                owner != id, !claimed.contains(owner), followed[.session(sessionID: owner)] == nil,
                mirror || setDownStaged[owner] == nil,
                let wanted = desired[.session(sessionID: owner)], wanted.role == follow.role,
                wanted.laneGroup == group
            else { continue }
            claimed.insert(owner)
            if !mirror, follow.endedAt != nil { lastRefusalMove[group] = environment.clock.now() }
            if await rekeyFollowed(id, to: owner, wanted) == .later {
                moving.insert(subject)
                targets.insert(.session(sessionID: owner))
            }
        }
        return (moving, targets)
    }

    /// What `rekeyFollowed` did.
    private enum Rekey: Equatable {
        case moved
        /// Not now (a worktree attach or a frame of the lane in flight): the lane is as it was.
        case later
        /// It cannot move: the lane is as it was, for the caller to drop.
        case refused
    }

    /// Moves the lane this host follows under `from` to `to`, its worktree's lane owner now: its
    /// directories move with it (`lanes/` or a mirror's `mirrors/`, the host's lane path,
    /// `staged/`; a staged tree stays at the group's final path), `lane.json` names `to`, and what
    /// was `from`'s alone (its accepted checkpoint, undo journal and native files) goes. The next
    /// attach offers the same cursor, which the owner resumes once its lane carries on under `to`
    /// (`adoptWorktreeLane`); an owner that started over resets the lane over the same files.
    /// Once the move began, a failure drops the lane.
    private func rekeyFollowed(_ from: SessionID, to: SessionID, _ wanted: Desired) async -> Rekey {
        let source = LaneSubject.session(sessionID: from)
        let target = LaneSubject.session(sessionID: to)
        guard let before = followed[source], followed[target] == nil,
            before.owner == wanted.owner, before.projectUUID == wanted.projectUUID
        else { return .refused }
        // A frame being received applies to the lane's replica as it is: the move waits for it.
        guard !attachingWorktrees.contains(source), receiving[source] == nil else { return .later }
        let oldTree = before.replica.treeRoot
        let oldState = before.replica.stateRoot
        // Staged at the group's final path, which is every member's: only its state moves.
        var (tree, state) = (oldTree, stagedStateRoot(to))
        if before.role == .mirror {
            // B9 W3: at the group's final path, which every member shares, the tree stays.
            let placed = await mirrorPlacement(
                project: wanted.projectUUID, session: to, branch: wanted.branch ?? before.branch,
                keeping: oldTree)
            (tree, state) = (placed.tree, placed.state)
        } else if before.staging == nil {
            (tree, state) = await laneDirectories(
                project: wanted.projectUUID, session: to, repo: before.repo)
        }
        let fm = FileManager.default
        // Paths, not URLs: a URL made for a directory that exists ends in a slash (B9 W3: a
        // mirror's tree at its final path stays where it is).
        let treeMoves = tree.standardizedFileURL.path != oldTree.standardizedFileURL.path
        if treeMoves, fm.fileExists(atPath: tree.path) {
            // Something an earlier run left under `to`'s name: it describes nothing now.
            await removeLaneTree(tree, repo: before.repo, project: before.projectUUID)
        }
        guard let follow = followed[source], !follow.frozen, !follow.promoted,
            followed[target] == nil
        else { return .refused }
        guard !attachingWorktrees.contains(source), receiving[source] == nil else { return .later }
        // Nothing applies to the old lane from here on, and nothing awaits until it is `to`'s.
        followed[source] = nil
        laneHeads[source] = nil
        if before.role == .mirror || before.staging != nil {
            // B9 W4: `to`'s session directory may hold the other role's state (a set-down staged
            // lane, an earlier run's mirror): it moves to a kept slot rather than be replaced.
            _ = claimSessionState(to, for: before.role == .mirror ? .mirror : .standby)
        }
        do {
            try? fm.removeItem(at: state)
            if treeMoves {
                try await moveLaneTree(oldTree, to: tree, repo: follow.repo, project: follow.projectUUID)
            }
            try fm.createDirectory(at: state, withIntermediateDirectories: true)
            for item in try fm.contentsOfDirectory(at: oldState, includingPropertiesForKeys: nil) {
                try fm.moveItem(at: item, to: state.appendingPathComponent(item.lastPathComponent))
            }
            try? fm.removeItem(at: oldState)
        } catch {
            if follow.role == .mirror {
                // B9 W3: wherever the move left the mirror's tree, it goes as every mirror tree
                // does: local edits set aside, never under a process (`removeMirrorTree`).
                _ = await removeMirrorTree(
                    oldTree, session: from, project: follow.projectUUID, repo: follow.repo,
                    baseline: follow.replica.state, keepingRecord: true)
                if treeMoves {
                    _ = await removeMirrorTree(
                        tree, session: to, project: follow.projectUUID, repo: follow.repo,
                        baseline: follow.replica.state, keepingRecord: true)
                }
            } else {
                await removeLaneTree(oldTree, repo: follow.repo, project: follow.projectUUID)
                await removeLaneTree(tree, repo: follow.repo, project: follow.projectUUID)
            }
            try? fm.removeItem(at: oldState)
            try? fm.removeItem(at: state)
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: source, role: follow.role, stop: true), follow.owner)
            await environment.log(
                "lanes: session \(from.rawValue)'s lane could not move to session \(to.rawValue): "
                    + "\(error); dropped")
            return .moved
        }
        Self.rekeyLaneState(at: state, to: target)
        var moved = follow
        if follow.staging != nil {
            moved.workspaceGeneration = follow.workspaceGeneration + 1
            StagingRecord(
                treePath: tree.standardizedFileURL.path, workspaceGeneration: moved.workspaceGeneration
            ).write(state)
        }
        if follow.role == .mirror {
            MirrorRecord(
                sessionID: to.rawValue, projectUUID: follow.projectUUID,
                treePath: tree.standardizedFileURL.path, repo: follow.repo
            ).write(state)
        }
        moved.replica = LaneReplica(
            subject: target, treeRoot: tree,
            anchor: LaneReplica.anchor(for: tree, checkout: follow.repo, nodeRoot: environment.root),
            stateRoot: state, cache: chunkCache(),
            options: follow.role == .mirror
                ? mirrorOptions(to)
                : follow.staging == nil
                    ? LaneReplicaOptions(journal: true)
                    : LaneReplicaOptions(journal: true, parkRoot: stagedParkRoot(to)))
        moved.replica.setOwnerGeneration(wanted.ownerGeneration)
        // B9 W2: its references wait on the node's clock, as every lane's do.
        moved.replica.now = environment.clock.now
        moved.ownerGeneration = wanted.ownerGeneration
        moved.branch = wanted.branch ?? follow.branch
        moved.laneGroup = wanted.laneGroup
        moved.elected = wanted.elected
        moved.attached = false
        moved.endedAt = nil
        moved.transcriptStreaming = false
        moved.stallStrikes = 0
        moved.lastFrameAt = environment.clock.now()
        moved.lastResetAttach = nil
        moved.stagedNative = nil
        moved.parkedSinceCheckpoint = false
        followed[target] = moved
        if let parked = stagedParked.removeValue(forKey: from) { stagedParked[to] = parked }
        cannotFollowLogged[source] = nil
        forwardHeldSince[source] = nil
        _ = await environment.sendFollow(
            LaneFollowRequest(subject: source, role: follow.role, stop: true), follow.owner)
        await environment.log(
            (follow.role == .mirror
                ? "lanes: mirror of \(from.rawValue) moved to \(to.rawValue) for "
                : "lanes: session \(from.rawValue)'s lane moved to session \(to.rawValue) for ")
                + HydrangeaSessionLaneGroups.basename(wanted.laneGroup?.key.worktreePath ?? tree.path)
                + (moved.replica.cursor == nil ? "" : "; cursor kept"))
        return .moved
    }

    /// Rewrites a lane's saved state for another session of its worktree: `lane.json` names
    /// `subject` and holds no accepted checkpoint; the undo journal and the native files, which
    /// were the old session's, go. A marker says so, relaunches included: until a checkpoint
    /// accepted since covers it, the lane's native file is not the session's whole one (`promote`).
    private static func rekeyLaneState(at state: URL, to subject: LaneSubject) {
        let fm = FileManager.default
        let laneFile = state.appendingPathComponent("lane.json")
        if let data = try? Data(contentsOf: laneFile),
            var saved = try? JSONDecoder().decode(LaneReplicaState.self, from: data)
        {
            saved.subject = subject
            saved.checkpoint = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let rewritten = try? encoder.encode(saved) {
                try? rewritten.write(to: laneFile, options: .atomic)
            }
        }
        try? fm.removeItem(at: state.appendingPathComponent("undo"))
        try? fm.removeItem(at: state.appendingPathComponent("native"))
        _ = fm.createFile(atPath: state.appendingPathComponent(rekeyedMarker).path, contents: Data())
    }

    /// Beside `lane.json` in a lane moved from another session of its worktree.
    static let rekeyedMarker = "rekeyed"

    /// Upgrade: an earlier run kept a lane per session. The first pass that sees a session with
    /// no lane of its own now (sharing its group's, finished, in the trunk), or the lane owner of
    /// a group this host does not follow, removes what an earlier run left for it, state and,
    /// when it is still a lane no lane followed here holds (`isLaneTree`), tree. A staged one
    /// becomes its group's lane instead when that lane will be staged and has no state of its own
    /// yet, and its tree is still a lane: the tree is at the final path every member shares.
    ///
    /// Canary 1039: the lane owner of a group this host does not follow *now* may be one its owner
    /// names again a pass later (a relaunch: the owner set this host aside while it was down).
    /// Its lane, when it holds a cursor and no other role follows the session here, is retained
    /// (`RetainedEarlierLane`) instead, and goes only as `resolveRetainedEarlierLanes` says.
    private func collectEarlierLanes(_ desired: [LaneSubject: Desired]) async {
        await resolveRetainedEarlierLanes(desired)
        let fm = FileManager.default
        var projects: [HydrangeaConvergenceProject]?
        let sessions = Set(sharedLanes.keys).union(lanelessSessions.keys)
            .union(unfollowedLaneOwners.keys).sorted { $0.rawValue < $1.rawValue }
        for id in sessions
        where !sweptEarlierLanes.contains(id) && followed[.session(sessionID: id)] == nil
            && setDownStaged[id] == nil && promotions[id] == nil
        {
            sweptEarlierLanes.insert(id)
            guard let project = sharedLanes[id]?.group.key.projectUUID ?? lanelessSessions[id]
                ?? unfollowedLaneOwners[id]
            else { continue }
            let unstaged = environment.root.appendingPathComponent("lanes")
                .appendingPathComponent(Self.directoryName(id.rawValue))
            let staged = stagedStateRoot(id)
            // B9 W4: the session's directory is a staged lane's only while it is marked so; a
            // mirror's state there is the mirror sweep's (`collectMirrors`).
            let stagedThere = fm.fileExists(atPath: staged.path)
                && HydrangeaLaneSessionDirectories.role(atState: staged) == .standby
            guard fm.fileExists(atPath: unstaged.path) || stagedThere else { continue }
            if retainsEarlierLane(id, desired, unstaged: unstaged, staged: stagedThere ? staged : nil) {
                let record = stagedThere ? StagingRecord.read(staged) : nil
                retainedEarlierLanes[id] = RetainedEarlierLane(
                    project: project, owner: standbyCandidateOwners[id] ?? "",
                    staged: stagedThere,
                    stagedTree: record.map { URL(fileURLWithPath: $0.treePath).standardizedFileURL.path },
                    since: environment.clock.now(), ownerSeenAt: nil)
                await environment.log(
                    "lanes: retained session \(id.rawValue)'s \(stagedThere ? "staged lane" : "lane") "
                        + "from an earlier run, awaiting its owner")
                continue
            }
            if projects == nil { projects = await environment.delegate.convergenceProjects() }
            let repo = projects?.first { $0.namespaces.contains(project) }?.rootPath
            await removeEarlierLane(id, project: project, repo: repo, desired: desired, reason: nil)
        }
    }

    /// Canary 1039: whether `id`'s lane from an earlier run is retained rather than removed: the
    /// ledger offers the session (it has loaded) with a lane of its own whose owner names another
    /// host or none for now, no role follows it here this pass, and the lane can resume (its saved
    /// state, staged or not, holds a cursor). Retained, it counts against
    /// `maxSessionLanesPerPeer` only once it opens again (`planSessionLanes` plans only lanes the
    /// owner names), and it takes no disk beyond what it holds.
    private func retainsEarlierLane(
        _ id: SessionID, _ desired: [LaneSubject: Desired], unstaged: URL, staged: URL?
    ) -> Bool {
        guard unfollowedLaneOwners[id] != nil, sharedLanes[id] == nil, lanelessSessions[id] == nil,
            desired[.session(sessionID: id)] == nil, standbyCandidateSessions?.contains(id) == true,
            standbyCandidateOwners[id] != nil
        else { return false }
        if let staged, Self.savedLaneState(staged)?.cursor != nil { return true }
        return Self.savedLaneState(unstaged)?.cursor != nil
    }

    /// Canary 1039: each retained lane is resumed (`open`, which resolves it), or goes here, with
    /// the reason on its removal line (`retainedEarlierLaneEnd`), or waits on. Its owner's first
    /// pass connected starts its window.
    private func resolveRetainedEarlierLanes(_ desired: [LaneSubject: Desired]) async {
        guard !retainedEarlierLanes.isEmpty else { return }
        let now = environment.clock.now()
        let connected = await environment.connectedPeerIDs()
        for id in retainedEarlierLanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard var lane = retainedEarlierLanes[id] else { continue }
            // A lane followed for the session now (one moved to it, or opened over it) holds what
            // there is: nothing is retained for it any more.
            if followed[.session(sessionID: id)] != nil || promotions[id] != nil {
                retainedEarlierLanes[id] = nil
                continue
            }
            if lane.ownerSeenAt == nil, connected.contains(lane.owner) {
                lane.ownerSeenAt = now
                retainedEarlierLanes[id] = lane
            }
            // Canary 1041: its owner's candidates all vanished at once: kept through the hold.
            if heldForVanishedOwner(id) { continue }
            guard let reason = retainedEarlierLaneEnd(id, lane, desired, now: now) else { continue }
            retainedEarlierLanes[id] = nil
            let project = lane.project
            let repo = await environment.delegate.convergenceProjects()
                .first { $0.namespaces.contains(project) }?.rootPath
            // Read again past the await: a pass may have opened the lane meanwhile.
            guard followed[.session(sessionID: id)] == nil, setDownStaged[id] == nil,
                promotions[id] == nil
            else { continue }
            await removeEarlierLane(id, project: project, repo: repo, desired: desired, reason: reason)
        }
    }

    /// Canary 1039: why a retained lane goes now, or nil while it waits on: wanted here in
    /// another role, the session left the ledger (archived, removed or tombstoned), carries no
    /// lane of its own now, or moved to another owner, or its window ran out:
    /// `retainedEarlierLaneWindow` from the first pass that saw its owner connected, else
    /// `retainedEarlierLaneUnseenWindow` from the pass that retained it. Wanted as a standby
    /// again, it waits for `open`.
    private func retainedEarlierLaneEnd(
        _ id: SessionID, _ lane: RetainedEarlierLane, _ desired: [LaneSubject: Desired], now: Date
    ) -> String? {
        if let wanted = desired[.session(sessionID: id)] {
            return wanted.role == .standby ? nil : "followed here as a \(wanted.role.rawValue) now"
        }
        if let offered = standbyCandidateSessions, !offered.contains(id) {
            return "the session left the ledger (archived, removed or tombstoned)"
        }
        if let shared = sharedLanes[id] { return "it shares \(shared.laneOwner.rawValue)'s lane now" }
        if lanelessSessions[id] != nil { return "it has no session lane now (finished, or in the trunk)" }
        if let owner = standbyCandidateOwners[id], owner != lane.owner {
            return "the session moved to \(owner)"
        }
        let window = lane.ownerSeenAt == nil
            ? Self.retainedEarlierLaneUnseenWindow : Self.retainedEarlierLaneWindow
        guard now.timeIntervalSince(lane.ownerSeenAt ?? lane.since) >= window else { return nil }
        return lane.ownerSeenAt == nil
            ? "its owner \(lane.owner) was not seen within \(Int(window / 60)) min"
            : "its owner did not name this host its standby again within \(Int(window / 60)) min"
    }

    /// Canary 1039: whether `tree` is the staged tree a retained lane other than `id`'s holds:
    /// never removed or handed to another session's lane meanwhile.
    private func isRetainedTree(_ tree: URL, besides id: SessionID) -> Bool {
        let path = tree.standardizedFileURL.path
        return retainedEarlierLanes.contains { $0.key != id && $0.value.stagedTree == path }
    }

    /// What an earlier run left for `id` goes: its unstaged lane (`removeUnstagedLane`), unless
    /// `unstaged` is false, then its staged one, which becomes its group's lane instead when that
    /// lane will be staged and has no state of its own yet (`collectEarlierLanes`). `reason`, when
    /// given, ends each removal line (`: <reason>`).
    private func removeEarlierLane(
        _ id: SessionID, project: UUID, repo: String?, desired: [LaneSubject: Desired],
        reason: String?, unstaged: Bool = true
    ) async {
        let fm = FileManager.default
        let suffix = reason.map { ": " + $0 } ?? ""
        let staged = stagedStateRoot(id)
        let stagedHere = {
            fm.fileExists(atPath: staged.path)
                && HydrangeaLaneSessionDirectories.role(atState: staged) == .standby
        }
        if unstaged {
            if await removeUnstagedLane(id, project: project, repo: repo) {
                await environment.log(
                    "lanes: removed session \(id.rawValue)'s lane from an earlier run" + suffix)
            }
        }
        // A lane opened over the staged state meanwhile holds it: it is not an earlier run's.
        guard stagedHere(),
            !followed.values.contains(where: {
                $0.replica.stateRoot.standardizedFileURL.path == staged.standardizedFileURL.path
            })
        else { return }
        let tree = StagingRecord.read(staged).map { URL(fileURLWithPath: $0.treePath) }
        if let tree, let shared = sharedLanes[id],
            desired[.session(sessionID: shared.laneOwner)]?.elected == true,
            await isLaneTree(tree) == .lane,
            followed[.session(sessionID: shared.laneOwner)] == nil,
            setDownStaged[shared.laneOwner] == nil,
            !fm.fileExists(atPath: stagedStateRoot(shared.laneOwner).path), !isFollowedTree(tree),
            !isRetainedTree(tree, besides: id),
            (try? fm.createDirectory(
                at: stagedStateRoot(shared.laneOwner).deletingLastPathComponent(),
                withIntermediateDirectories: true)) != nil,
            (try? fm.moveItem(at: staged, to: stagedStateRoot(shared.laneOwner))) != nil
        {
            let state = stagedStateRoot(shared.laneOwner)
            Self.rekeyLaneState(at: state, to: .session(sessionID: shared.laneOwner))
            if let record = StagingRecord.read(state) {
                StagingRecord(
                    treePath: record.treePath, workspaceGeneration: record.workspaceGeneration + 1
                ).write(state)
            }
            await environment.log(
                "lanes: session \(id.rawValue)'s staged lane from an earlier run moved to session "
                    + "\(shared.laneOwner.rawValue) for \(HydrangeaSessionLaneGroups.basename(tree.path))")
            return
        }
        // Canary 1039: a tree a retained lane of another session holds (its group's final path)
        // stays; only this session's state goes.
        if let tree, !isFollowedTree(tree), !isRetainedTree(tree, besides: id),
            // Paths, not URLs: a URL made for a directory that exists ends in a slash.
            !promotions.values.contains(where: {
                $0.adopted.worktree.standardizedFileURL.path == tree.standardizedFileURL.path
            })
        {
            await removeStagedTree(id, SetDownLane(tree: tree, stateRoot: staged, repo: repo))
        } else {
            try? fm.removeItem(at: staged)
        }
        await environment.log(
            "lanes: removed session \(id.rawValue)'s staged lane from an earlier run" + suffix)
    }

    /// Removes the unstaged lane an earlier run left for `id`: its state, and its tree when that
    /// is a lane no lane followed here holds. False when there was none.
    private func removeUnstagedLane(_ id: SessionID, project: UUID, repo: String?) async -> Bool {
        let fm = FileManager.default
        let unstaged = environment.root.appendingPathComponent("lanes")
            .appendingPathComponent(Self.directoryName(id.rawValue))
        guard fm.fileExists(atPath: unstaged.path) else { return false }
        let placed = await environment.delegate.laneCheckoutPath(project: project, session: id)
        let tree = placed.map { URL(fileURLWithPath: $0) } ?? unstaged.appendingPathComponent("tree")
        // A mirror's tree (B9) shares the host's lane path: it is the mirror's to keep or remove.
        if !isFollowedTree(tree), !isMirrorTree(tree, of: id), await isLaneTree(tree) == .lane {
            await removeLaneTree(tree, repo: repo, project: project)
        }
        try? fm.removeItem(at: unstaged)
        return true
    }

    /// What `isLaneTree` found.
    enum LaneTreeVerdict: Sendable, Equatable {
        case lane
        case notLane
        /// git could not say (it failed or timed out, or the link is broken): nothing is adopted
        /// into or removed, and the caller asks again later (B9 W3).
        case unknown
    }

    /// Whether `tree`, which a lane's record names, is still a lane this host may adopt into or
    /// remove: a plain directory or a worktree at a detached HEAD (`LaneWorktree`), and no
    /// checkout of this host's own (a session's worktree, a project's root). A record can outlive
    /// its lane (an earlier run's, one an upgrade hands over), and its path be a chat's worktree
    /// since, on its branch: such a tree is never adopted into, reset or removed. A mirror's tree
    /// (`mirrorOf`) says what it is with no git (B9 W3, `isMarkedLane`).
    private func isLaneTree(_ tree: URL, mirrorOf session: SessionID? = nil) async -> LaneTreeVerdict {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tree.path) else { return .lane }
        let path = Self.canonicalTreePath(tree.path)
        let sessions = await environment.delegate.standbySessions()
        guard !sessions.contains(where: { $0.worktreePath.map(Self.canonicalTreePath) == path }) else {
            return .notLane
        }
        let projects = await environment.delegate.convergenceProjects()
        guard !projects.contains(where: { Self.canonicalTreePath($0.rootPath) == path }) else {
            return .notLane
        }
        if Self.isMarkedLane(tree, session: session) { return .lane }
        guard fm.fileExists(atPath: tree.appendingPathComponent(".git").path) else { return .lane }
        // Exit 1: HEAD is no symbolic ref (detached). On a branch it is 0; a broken link, 128.
        guard let result = try? await GitRunner().run(
            ["symbolic-ref", "-q", "HEAD"], in: tree.path, timeout: 30)
        else { return .unknown }
        switch result.status {
        case 1: return .lane
        case 0: return .notLane
        default: return .unknown
        }
    }

    /// B9 W3: whether `tree` is a lane by its own marks, read with no git: a mirror's lock
    /// (`mirrorLockReason`, any session's: a mirror moved to another member keeps its lock) or a
    /// lock a move left, or, for `session`'s mirror, the administrative entry its attach named
    /// after the lane (`lane-<id>`, git adding digits when the name was taken).
    static func isMarkedLane(_ tree: URL, session: SessionID?) -> Bool {
        if let reason = LaneWorktree.lockReason(tree),
            reason.hasPrefix(mirrorLockPrefix) || reason == LaneWorktree.movingLockReason
        {
            return true
        }
        guard let session, let admin = LaneWorktree.adminDirectory(of: tree) else { return false }
        let expected = "lane-" + directoryName(session.rawValue)
        let name = admin.lastPathComponent
        return name.hasPrefix(expected) && name.dropFirst(expected.count).allSatisfy(\.isNumber)
    }

    /// The lane owner a session shares its worktree's lane with, as the last pass planned it;
    /// nil for a lane owner, or a session with a lane of its own. Read by tests.
    func sharedLaneOwner(of session: SessionID) -> SessionID? { sharedLanes[session]?.laneOwner }

    /// Lanes retired and waiting for their worktree's next lane owner. Read by tests.
    var retiredLaneCount: Int { retiredLanes.count }

    // MARK: - Session worktree mirrors (B9 W1)

    // hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3, adapted to one lane per worktree: a
    // mirror is per worktree group, and follows the group's lane under its lane owner. Since W3 a
    // mirror lives at the group's final path when that is free, else under the host's lane path
    // (`.lanes/<id>`), as a locked worktree either way, is never deleted under a process working
    // in it, and is set down while every session of its group is settled; the app's sweepers ask
    // `stagedTreeOwner` before they touch a worktree.

    /// The first back-off after an owner refused a mirror as overloaded; each refusal in a row
    /// doubles it, up to `laneRefusalHold` (10 min).
    static let mirrorOverloadBackoff: TimeInterval = 60

    /// A worktree group the last pass mirrors: the member whose lane it follows, the group's
    /// members (any status, lane owner first), whether this host mirrors it already from a cursor
    /// (or an earlier run left its mirror here), and whether the mirror is held: kept, tree and
    /// cursor, but not followed now (`heldMirrors`).
    private struct PlannedMirror {
        var group: SessionLaneGroup
        var laneOwner: HydrangeaStandbyCandidate
        var members: [HydrangeaStandbyCandidate]
        var mirrored = false
        var held = false
        var active: Bool { members.contains { $0.status?.hasTurnInFlight == true } }
        var lastActivity: Date { members.compactMap(\.updatedAt).max() ?? .distantPast }
    }

    /// Follower: each owner's mirror bit as its last Welcome said, false while it is reached only
    /// over the relay, kept while it is away (an owner offline keeps its mirrors).
    private var mirrorServingPeers: [String: Bool] = [:]
    /// Members the owner turned away as a mirror's lane (`sessionGone`, `notDesignated`), per
    /// group, and when: while a refusal holds, the group's next member is asked instead.
    private var mirrorRefusals: [SessionLaneGroup: [SessionID: Date]] = [:]
    /// Overload back-offs: the refusals in a row per group, and until when a mirror waits (an
    /// overload's back-off, or a refusal's hold).
    private var mirrorOverloads: [SessionLaneGroup: Int] = [:]
    private var mirrorRetryAt: [LaneSubject: Date] = [:]
    /// What the mirror lines last said, so each logs once per change.
    private var loggedMirrors: [SessionLaneGroup: String] = [:]
    private var loggedMirrorPeers: [String: String] = [:]
    private var loggedMirrorEnds: [LaneSubject: String] = [:]
    /// The last pass's mirrors kept but not followed now: their owner serves none here over a
    /// direct path, the project's key is not here, or no member of the group is live.
    private var heldMirrors: Set<LaneSubject> = []
    /// The member each group is mirrored under, as the last pass planned it (`rekeySharedLanes`
    /// moves a mirror there).
    private var plannedMirrorMembers: [SessionLaneGroup: SessionID] = [:]
    /// The host's mirror switch as the last pass read it; nil before a pass could read it (no
    /// device ID yet), when no mirror on disk is collected (`collectMirrors`).
    private var mirrorSwitch: Bool?
    /// Mirror state directories no pass wants, by name, and since when.
    private var unwantedMirrors: [String: Date] = [:]
    /// B9 W3, settled mirroring: the groups whose every session settled, and the lane its kept
    /// mirror is under (set down, `setDownMirror`), as the last pass planned them.
    private var settledMirrors: [SessionLaneGroup: LaneSubject] = [:]
    /// Since when this run has seen each group settled, for one whose members carry no activity
    /// time (`setDownMirrorIdleLimit`).
    private var mirrorSettledSince: [SessionLaneGroup: Date] = [:]
    /// The set-down mirrors the last pass did not keep, by state directory name, and why: past
    /// the bound, idle too long, or new mirrors waiting for disk (`collectMirrors` says so).
    private var setDownDropped: [String: String] = [:]
    /// Whether the last pause check held a new mirror back for disk (`noteMirrorPause`): every
    /// set-down mirror goes first.
    private var mirrorDiskLow = false
    /// The mirrors the last pass held back for disk or strain, for the Mesh Viewer.
    private var waitingMirrors: [LaneSubject: WaitingMirror] = [:]
    /// Mirror trees whose removal was put off (a process works in one, its local edits could not
    /// be set aside, git could not say what it is), by path: nothing about one runs again before
    /// `at`, the wait doubling from `mirrorRemovalRetryFirst` to `mirrorRemovalRetryMax`, and
    /// each logged once.
    private var mirrorRemovalRetries: [String: MirrorRemovalRetry] = [:]
    private var loggedMirrorsInUse: Set<String> = []
    /// A mirror's lock git refused: not asked again before this.
    private var mirrorLockRetryAt: [LaneSubject: Date] = [:]
    /// Sessions whose mirror made way for an arriving transfer or a resuscitation, and when: their
    /// group is not mirrored again for `laneRefusalHold`.
    private var mirrorsYielded: [SessionID: Date] = [:]
    /// What the placement line last said per session (`mirrorReplica`).
    private var loggedMirrorPlacements: [SessionID: String] = [:]
    /// Mirror removals that got past their wait and asked what the tree is (git, the host): a
    /// tree put off asks nothing until its wait is over. Read by tests.
    private(set) var mirrorRemovalChecks = 0
    /// When the set-aside trees and mirror backups were last pruned (`pruneMirrorAsidesIfDue`).
    private var lastMirrorAsidePrune: Date?
    /// The first wait before a put-off mirror removal is asked again, doubled by each one after
    /// it, up to the second.
    static let mirrorRemovalRetryFirst: TimeInterval = 5
    static let mirrorRemovalRetryMax: TimeInterval = 300
    /// How long a lock git refused waits before it is asked for again.
    static let mirrorLockRetry: TimeInterval = 60
    /// A set-down mirror whose group was last active longer ago than this goes.
    static let setDownMirrorIdleLimit: TimeInterval = 7 * 24 * 3600
    /// Trees moved aside and mirror backups are kept this long, and in all no more than
    /// `mirrorAsideMaxBytes` (the newest one always stays); pruned at most every
    /// `mirrorAsidePruneInterval`, and under a root as soon as a tree is moved aside there.
    static let mirrorAsideMaxAge: TimeInterval = 14 * 24 * 3600
    static let mirrorAsideMaxBytes: Int64 = 1 << 30
    static let mirrorAsidePruneInterval: TimeInterval = 3600
    /// The directory beside a host's lanes (`<worktree base>/.lanes/`) that mirror trees are moved
    /// aside into.
    static let mirrorAsideDirectory = ".set-aside"
    /// How long a mirror an earlier run left waits, unwanted, before it goes while mirrors are on:
    /// a ledger still loading takes nothing away.
    static let mirrorCollectGrace: TimeInterval = 60
    /// The newest end reasons `stats.ends` keeps (a held mirror's ends recur).
    static let maxRecordedEnds = 256

    /// A stopped service logs and asks afresh.
    private func forgetMirrors() {
        mirrorServingPeers.removeAll()
        mirrorRefusals.removeAll()
        mirrorOverloads.removeAll()
        mirrorRetryAt.removeAll()
        loggedMirrors.removeAll()
        loggedMirrorPeers.removeAll()
        loggedMirrorEnds.removeAll()
        heldMirrors.removeAll()
        plannedMirrorMembers.removeAll()
        mirrorSwitch = nil
        unwantedMirrors.removeAll()
        mirrorPauseLogged = nil
        volumeProbes.removeAll()
        settledMirrors.removeAll()
        mirrorSettledSince.removeAll()
        setDownDropped.removeAll()
        mirrorDiskLow = false
        waitingMirrors.removeAll()
        mirrorRemovalRetries.removeAll()
        loggedMirrorsInUse.removeAll()
        mirrorLockRetryAt.removeAll()
        mirrorsYielded.removeAll()
        loggedMirrorPlacements.removeAll()
        loggedMirrorsOnBranch.removeAll()
        setDownMirrorStates.removeAll()
    }

    /// Owner: why `peer` may not follow `sessionID`'s worktree lane as a mirror, or nil when it
    /// may. Mirrors are on here; the session carries its worktree's lane (it shares no other
    /// session's, and runs in no project root or trunk checkout); the peer is neither this host
    /// nor the lane's standby, which follows as `.standby`; and its card shows a Mac that holds
    /// the project and its key. A lane serves at most `maxMirrorsPerGroup` mirrors and this host
    /// `maxMirrorsPerOwner` in all; past either the answer is `overloaded`. Control scope and the
    /// direct path are checked before (`resolve`, `serve`).
    private func mirrorRefusal(
        _ sessionID: SessionID, _ worktree: HydrangeaSessionWorktree, peer: String
    ) async -> LaneEndReason? {
        guard await environment.delegate.followsSessionMirrors(),
            Self.sharedLaneRefusal(sessionID, worktree) == nil,
            peer != environment.localDeviceID()
        else { return .notDesignated }
        let standby: String?
        if let named = worktree.standbyDeviceID {
            standby = named
        } else {
            standby = await environment.standbyDeviceID()
        }
        guard standby != peer,
            await environment.mirrorPeerEligible(sessionID, worktree.projectUUID, peer)
        else { return .notDesignated }
        let subject = LaneSubject.session(sessionID: sessionID)
        var onLane = 0
        var inAll = 0
        for (other, stream) in served {
            for follower in stream.publisher.followers.values
            where follower.role == .mirror && !(other == subject && follower.peer == peer) {
                inAll += 1
                if other == subject { onLane += 1 }
            }
        }
        guard onLane < max(1, environment.maxMirrorsPerGroup),
            inAll < max(1, environment.maxMirrorsPerOwner)
        else { return .overloaded }
        return nil
    }

    /// Owner: with mirrors switched off here, a served lane ends its mirror followers
    /// (`notDesignated`), at the lane's validation pace; its standby and lease holders stay.
    private func endMirrorsSwitchedOff(_ subject: LaneSubject) async {
        guard served[subject]?.publisher.followers.values.contains(where: { $0.role == .mirror })
                == true,
            !(await environment.delegate.followsSessionMirrors())
        else { return }
        for (peer, follower) in served[subject]?.publisher.followers ?? [:]
        where follower.role == .mirror {
            endFollower(subject, peer: peer, reason: .notDesignated)
        }
    }

    /// Ends one follower of a served lane, as `end` ends them all: what its outbox still held is
    /// dropped (its bytes released), the end frame goes next and the outbox closes once its drain
    /// has sent it; the follower leaves the publisher and its first-reset slot, and the lane
    /// serves the others on.
    private func endFollower(_ subject: LaneSubject, peer: String, reason: LaneEndReason) {
        guard let stream = served[subject] else { return }
        noteServedEnd(subject, peer: peer, cause: "end:\(reason.rawValue)")
        let key = OutboxKey(subject: subject, peer: peer)
        if var outbox = outboxes[key] {
            stats.outboxFramesCancelled += outbox.items.count
            for item in outbox.items { item.reservation?.release() }
            outbox.queued -= outbox.items.count
            outbox.queuedBytes -= outbox.items.reduce(0) { $0 + Self.outboxPayloadBytes($1.frame) }
            outbox.items.removeAll()
            outbox.budgetWait?.cancel()
            outbox.budgetWait = nil
            outbox.granted?.release()
            outbox.granted = nil
            outbox.parked = false
            outboxes[key] = outbox
            push(key, OutboxItem(
                frame: LaneFrame(
                    subject: subject, epoch: stream.publisher.cursor.epoch, frameSeq: 0,
                    ownerGeneration: stream.publisher.ownerGeneration, end: LaneEnd(reason: reason)),
                reservation: nil))
            outboxes[key]?.closing = true
        }
        served[subject]?.publisher.detach(peer: peer)
        if served[subject]?.publisher.isEmpty == true, served[subject]?.idleSince == nil {
            served[subject]?.idleSince = environment.clock.now()
        }
        dropFirstReset(subject, peer: peer)
        advanceFirstResets(peer)
    }

    /// B9 W3, settled one-shot follow: per group of finished sessions, the owner's latest
    /// `updatedAt` its mirror was last brought up to (a restart counts a kept mirror as current),
    /// and the groups followed once now, with when each began. A group with no entry in the first
    /// is asked for once; one whose `updatedAt` moved past it is asked for again. Followed once,
    /// it is set down (`setDownMirror`) as soon as its first reset finished and the lane went quiet.
    private var settledMirrorSeen: [SessionLaneGroup: Date] = [:]
    private var settledOneShots: [SessionLaneGroup: Date] = [:]
    /// How long the lane stays quiet before a one-shot follow counts as done, how long one may
    /// run before it is given up (until the group changes), and how many run at once.
    private static let settledFollowQuiet: TimeInterval = 1
    private static let settledFollowLimit: TimeInterval = 120
    private static let maxSettledOneShots = 2
    /// With no frame at all since a one-shot began (a cursor resume the owner had nothing to add
    /// to), how long it waits attached before it counts as done.
    private static let settledFollowNoFrameWait: TimeInterval = 5

    /// Whether a one-shot follow that began at `since` is done: attached, its first reset
    /// finished (a cursor, nothing mid-reset), and the lane quiet for a moment since its last
    /// frame, or, with no frame since it began, attached for a few seconds.
    private static func settledFollowDone(_ follow: Followed, since: Date, now: Date) -> Bool {
        guard follow.attached, follow.replica.cursor != nil, !follow.replica.isResetting else {
            return false
        }
        if follow.lastFrameAt >= since {
            return now.timeIntervalSince(follow.lastFrameAt) >= settledFollowQuiet
        }
        return now.timeIntervalSince(since) >= settledFollowNoFrameWait
    }

    /// Canary 1036: whether a lane's reset is in flight here: parts of it still to come, or
    /// attached with no cursor yet (asked for, its first part not landed). A lane like this is
    /// neither stopped as unwanted nor left out of a settled group's plan while it lasts.
    ///
    /// A mirror its owner ended since its last attach (`mirrorEndedSinceAttach`) has no reset
    /// coming, however `attached` reads: an `end` that lands while `attach` still awaits its
    /// `sendFollow` is overwritten by that attach's `attached = sent`.
    private func resetInFlight(_ subject: LaneSubject, _ follow: Followed) -> Bool {
        if follow.role == .mirror, mirrorEndedSinceAttach.contains(subject) { return false }
        if follow.role != .mirror, standbyEndedSinceAttach.contains(subject) { return false }
        return follow.replica.isResetting || (follow.attached && follow.replica.cursor == nil)
    }

    /// Canary 1036: the mirrors their owner ended (`noteMirrorEnded`) and that have neither been
    /// served a frame since nor sent a new follow request: `resetInFlight` is false for them.
    private var mirrorEndedSinceAttach: Set<LaneSubject> = []
    /// Canary 1036b: the same for every other role (a standby turned away `notDesignated` or
    /// `sessionGone` while its attach awaited `sendFollow`, which then reads `attached` again):
    /// no reset is coming, so the unwanted-standby hold does not keep it. Only `resetInFlight`
    /// reads it; the attach still sets `attached` for these roles as before.
    private var standbyEndedSinceAttach: Set<LaneSubject> = []

    /// Canary 1036: whether `owner` is delivering bulk to this host now: a bulk frame of any of
    /// its lanes arrived within `stallTimeout`, or a lane of it has a reset in flight.
    private func ownerBusyWithBulk(_ owner: String, now: Date) -> Bool {
        if ownerBulkAt[owner]?.values.contains(where: { now.timeIntervalSince($0) < Self.stallTimeout })
            == true
        {
            return true
        }
        return followed.contains { $0.value.owner == owner && resetInFlight($0.key, $0.value) }
    }

    /// Canary 1036: whether a new settled one-shot follow from `owner` may start now, past the
    /// cap and checks `addMirrorFollows` makes itself. None while the launch window is busy (the
    /// owner is sending every cold lane's first reset then), and one at a time per owner while it
    /// is delivering bulk to this host (its connection is the one the reset would queue on).
    /// Says why once a minute per owner: `lanes: deferred one-shot for <owner>: <why>`.
    private func settledOneShotAdmitted(_ owner: String, launchQuiet: inout Bool?, now: Date) -> Bool {
        let quiet = launchQuiet ?? environment.launchWindowQuiet()
        launchQuiet = quiet
        let why: String
        if !quiet {
            why = "launch window busy"
        } else if settledOneShots.keys.contains(where: { $0.ownerDeviceID == owner }),
            ownerBusyWithBulk(owner, now: now)
        {
            why = "owner delivering bulk, one at a time"
        } else {
            return true
        }
        let key = "one-shot|\(owner)"
        if backlogDeferralLogged[key].map({ now.timeIntervalSince($0) >= Self.backlogDeferralLogInterval })
            ?? true
        {
            backlogDeferralLogged[key] = now
            logLaneLine("lanes: deferred one-shot for \(Self.peerLabel(owner)): \(why)")
        }
        return false
    }

    /// Follower: one mirror per worktree group of every other Mac's live sessions in a project
    /// this host holds with its key, from owners whose last Welcome advertised
    /// `canServeLaneMirrors` and that are reached over a direct path, while mirrors are on here.
    /// A group is left out when this host stands by for it or follows any of its sessions
    /// otherwise (one role per Mac per group: standby, then lease, then mirror), and a session in
    /// an nvrsion trunk is in none (a project root's are turned away by their owner). The mirror
    /// follows the group's lane owner (`HydrangeaSessionLaneGroups`), or the next member while the
    /// owner's refusal of one holds (moving there in place, `rekeySharedLanes`), and keeps a member
    /// that serves it; with every live member turned away it stays where it is, held. A mirror
    /// with a cursor (or one an earlier run left here) whose group cannot be followed now stays
    /// too, held, while the group is in the ledger: it goes only when the group leaves the ledger
    /// or the switch here goes off. Past `maxMirrorLanes` in all, the groups mirrored already
    /// first, then those with a turn in flight, then the most recently active, the rest are left
    /// out.
    private func addMirrorFollows(
        to desired: inout [LaneSubject: Desired], candidates: [HydrangeaStandbyCandidate],
        local: String?, pin: String?, projects: [HydrangeaConvergenceProject]
    ) async {
        heldMirrors = []
        plannedMirrorMembers = [:]
        settledMirrors = [:]
        setDownDropped = [:]
        mirrorUnwantedReasons = [:]
        guard let local else {
            mirrorSwitch = nil
            return
        }
        guard await environment.delegate.followsSessionMirrors() else {
            mirrorSwitch = false
            await logMirrors([], eligible: [:], leftOut: [:])
            return
        }
        mirrorSwitch = true
        let now = environment.clock.now()
        mirrorRefusals = mirrorRefusals.compactMapValues { refused in
            let holding = refused.filter { now.timeIntervalSince($0.value) < Self.laneRefusalHold }
            return holding.isEmpty ? nil : holding
        }
        mirrorsYielded = mirrorsYielded.filter { now.timeIntervalSince($0.value) < Self.laneRefusalHold }
        for owner in Set(candidates.map(\.ownerDeviceID)).subtracting([local]).sorted() {
            guard let serves = await environment.peerServesMirrors(owner) else { continue }
            // Its mirrors were held while it served none (its switch was off, or only the relay
            // reached it): the holds its refusals set go, and they are asked again now.
            if serves, mirrorServingPeers[owner] == false { releaseMirrorHolds(owner) }
            mirrorServingPeers[owner] = serves
        }
        // A mirror this host keeps per group: followed (with whether it has a cursor), or left on
        // disk by an earlier run for one of its members (`MirrorRecord`), which counts as one.
        var mirroredGroups: [SessionLaneGroup: (subject: LaneSubject, cursor: Bool)] = [:]
        for (subject, follow) in followed where follow.role == .mirror {
            guard let group = follow.laneGroup else { continue }
            mirroredGroups[group] = (subject, follow.replica.cursor != nil)
        }
        let recorded = unfollowedMirrorRecords()
        var keys: [UUID: Bool] = [:]
        var grouped: [SessionLaneGroup: [HydrangeaStandbyCandidate]] = [:]
        for candidate in candidates where candidate.ownerDeviceID != local {
            guard let projectUUID = candidate.projectUUID,
                let path = candidate.worktreePath, !path.isEmpty,
                !HydrangeaSessionLaneGroups.isTrunkPath(path),
                projects.contains(where: { $0.namespaces.contains(projectUUID) })
            else { continue }
            let group = SessionLaneGroup(
                ownerDeviceID: candidate.ownerDeviceID,
                key: HydrangeaSessionLaneGroups.Key(projectUUID: projectUUID, worktreePath: path))
            grouped[group, default: []].append(candidate)
        }
        var planned: [PlannedMirror] = []
        var eligible: [String: Int] = [:]
        var setDownGroups: [String: Int] = [:]
        // B9 W3: the set-down mirrors this pass could keep, the lane each is under, and since when
        // its group is idle.
        var settling: [(group: SessionLaneGroup, subject: LaneSubject, idleSince: Date)] = []
        // Canary 1036: the launch window, read once a pass when a one-shot would start.
        var launchQuiet: Bool?
        for (group, list) in grouped {
            let ordered = list.sorted {
                HydrangeaSessionLaneGroups.precedes(Self.laneMember($0, group), Self.laneMember($1, group))
            }
            // The group's standby is named on its lane owner's summary, as the standby side
            // planned it (`planSessionLanes`); a member naming this host counts too, and so does a
            // lane of the group being promoted here. A standby or lease lane no longer wanted is
            // dropped this pass, and the group mirrored in its place (`followTick`).
            let laneOwner = laneGroupOwners[group].flatMap { id in ordered.first { $0.sessionID == id } }
                ?? ordered[0]
            guard !laneOwner.designates(local, pin: pin),
                !ordered.contains(where: { member in
                    let subject = LaneSubject.session(sessionID: member.sessionID)
                    return member.standbyDeviceID == local || desired[subject] != nil
                        || followed[subject].map { $0.role != .mirror && ($0.frozen || $0.promoted) }
                            == true
                }),
                // B9 W3: a mirror that made way for an arriving transfer or a resuscitation here is
                // not opened again while that lands.
                !ordered.contains(where: { mirrorsYielded[$0.sessionID] != nil })
            else { continue }
            let mirroredNow = mirroredGroups[group]
            let recordedMember = ordered.first {
                recorded[$0.sessionID] != nil && followed[.session(sessionID: $0.sessionID)] == nil
            }
            let mirrored = mirroredNow?.cursor == true || recordedMember != nil
            // The member the mirror is under now, when it is one of the group's in the ledger.
            let underNow = ordered.first {
                LaneSubject.session(sessionID: $0.sessionID) == mirroredNow?.subject
            } ?? recordedMember
            let live = ordered.filter { $0.status?.isTerminal != true }
            // B9 W3, settled mirroring: every session of the group finished (or was interrupted, or
            // errored). The mirror this host keeps for it is set down, tree and state, neither
            // followed nor held, until one of them is live again or the group leaves the ledger;
            // it counts against the bound behind every live one (below).
            if live.isEmpty {
                // One-shot follow: a group of finished sessions this host has not mirrored, or
                // whose latest `updatedAt` moved since, is followed once (the owner serves it from
                // `mirrorWorktree`) and set down once its first reset finished. At most
                // `maxSettledOneShots` at a time, none while disk is low, and none from an owner
                // that serves no mirrors or turned every member away.
                let latest = ordered.compactMap(\.updatedAt).max() ?? Date.distantPast
                let refusedSettled = mirrorRefusals[group] ?? [:]
                let settledMember = (underNow.flatMap { refusedSettled[$0.sessionID] == nil ? $0 : nil })
                    ?? ordered.first { refusedSettled[$0.sessionID] == nil }
                // Canary 1036: a mirror whose reset is in flight when its group settles (a live
                // chat between two turns reads as finished) finishes that reset as the group's
                // one-shot, whatever the one-shot cap: it is not a new start, and dropped here it
                // was stopped as `unwanted` with the bytes already sent thrown away (atlas, the
                // 11 MB `session:CAAF084B` reset, 17:07:48). Once done it is set down, tree kept.
                if settledOneShots[group] == nil, let kept = mirroredNow,
                    let following = followed[kept.subject], resetInFlight(kept.subject, following),
                    settledMirrorSeen[group].map({ latest > $0 }) ?? true
                {
                    settledOneShots[group] = now
                }
                if mirrored, settledMirrorSeen[group] == nil, settledOneShots[group] == nil {
                    settledMirrorSeen[group] = latest
                }
                if let began = settledOneShots[group] {
                    let following = mirroredNow.flatMap { followed[$0.subject] }
                    let done = following.map {
                        Self.settledFollowDone($0, since: began, now: now)
                    } ?? false
                    if done || settledMember == nil
                        || now.timeIntervalSince(began) > Self.settledFollowLimit
                    {
                        settledMirrorSeen[group] = latest
                        settledOneShots[group] = nil
                    }
                } else if !mirrorDiskLow, mirrorServingPeers[group.ownerDeviceID] == true,
                    settledMirrorSeen[group].map({ latest > $0 }) ?? true,
                    settledOneShots.count < Self.maxSettledOneShots, settledMember != nil,
                    settledOneShotAdmitted(group.ownerDeviceID, launchQuiet: &launchQuiet, now: now)
                {
                    let projectUUID = group.key.projectUUID
                    if keys[projectUUID] == nil {
                        keys[projectUUID] = await environment.laneKey(projectUUID, nil) != nil
                    }
                    if keys[projectUUID] == true { settledOneShots[group] = now }
                }
                if settledOneShots[group] != nil, let settledMember {
                    eligible[group.ownerDeviceID, default: 0] += 1
                    planned.append(PlannedMirror(
                        group: group, laneOwner: settledMember, members: ordered,
                        mirrored: mirrored, held: false))
                    continue
                }
                if mirrored, let kept = mirroredNow?.subject
                    ?? recordedMember.map({ LaneSubject.session(sessionID: $0.sessionID) })
                {
                    let since = mirrorSettledSince[group] ?? now
                    mirrorSettledSince[group] = since
                    settling.append((group, kept, ordered.compactMap(\.updatedAt).max() ?? since))
                } else {
                    mirrorUnwantedReasons[group] =
                        "every session of its worktree settled, with no cursor and no one-shot follow now"
                }
                // The owner turned its sessions away as they finished: once one is live again,
                // the group is asked for at once.
                mirrorRefusals[group] = nil
                mirrorOverloads[group] = nil
                continue
            }
            let projectUUID = group.key.projectUUID
            if keys[projectUUID] == nil {
                keys[projectUUID] = await environment.laneKey(projectUUID, nil) != nil
            }
            let followable = !live.isEmpty && mirrorServingPeers[group.ownerDeviceID] == true
                && keys[projectUUID] == true
            guard followable || mirrored else {
                mirrorUnwantedReasons[group] = "its owner serves no mirrors now, or the lane key is not here"
                continue
            }
            eligible[group.ownerDeviceID, default: 0] += 1
            let refused = mirrorRefusals[group] ?? [:]
            var member: HydrangeaStandbyCandidate?
            if followable {
                // The member it follows now keeps the mirror while the owner serves it, so a
                // refusal that lapses moves nothing back; with every live member turned away, the
                // mirror stays where it is, its tree and cursor held until a refusal lapses.
                let serving = live.first { candidate in
                    LaneSubject.session(sessionID: candidate.sessionID) == mirroredNow?.subject
                        && mirroredNow?.cursor == true && refused[candidate.sessionID] == nil
                }
                // B9 W3: a mirror kept on disk (set down, or an earlier run's) resumes under the
                // member it is kept under, from its cursor; the owner's refusal of that member, if
                // it is not the lane's now, moves it on in place (`rekeySharedLanes`).
                let resuming = mirroredNow == nil
                    ? recordedMember.flatMap { refused[$0.sessionID] == nil ? $0 : nil } : nil
                member = serving ?? resuming ?? live.first { refused[$0.sessionID] == nil }
                if member == nil, mirrored { member = underNow ?? ordered[0] }
            } else {
                // Kept, tree and cursor, until it can be followed again: its owner serves no
                // mirror (asked again once its Welcome says so), or the key is not here.
                member = underNow ?? ordered[0]
            }
            guard let member else { continue }
            planned.append(PlannedMirror(
                group: group, laneOwner: member, members: ordered, mirrored: mirrored,
                held: !followable))
        }
        // The groups mirrored already rank ahead of new ones, so the bound never trades a mirror's
        // tree for another's.
        let ranked = planned.sorted { a, b in
            if a.mirrored != b.mirrored { return a.mirrored }
            if a.active != b.active { return a.active }
            if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
            return a.laneOwner.sessionID.rawValue < b.laneOwner.sessionID.rawValue
        }
        let cap = max(0, environment.maxMirrorLanes)
        let kept = Array(ranked.prefix(cap))
        let leftOut = Dictionary(grouping: ranked.dropFirst(cap), by: \.group.ownerDeviceID)
        for mirror in ranked.dropFirst(cap) {
            mirrorUnwantedReasons[mirror.group] = "over the bound of \(environment.maxMirrorLanes) mirror lanes"
        }
        // B9 W3: set-down mirrors take what room the live ones leave under the bound, the most
        // recently active first. One whose group was idle past `setDownMirrorIdleLimit`, every one
        // while new mirrors wait for disk, and those past the bound are not kept: `collectMirrors`
        // removes them (their local edits set aside) and says why.
        var room = max(0, cap - kept.count)
        for settled in settling.sorted(by: {
            $0.idleSince != $1.idleSince
                ? $0.idleSince > $1.idleSince : Self.describe($0.subject) < Self.describe($1.subject)
        }) {
            guard case .session(let id) = settled.subject else { continue }
            let why: String?
            if mirrorDiskLow {
                why = "new mirrors wait for disk"
            } else if now.timeIntervalSince(settled.idleSince) > Self.setDownMirrorIdleLimit {
                why = "idle more than \(Int(Self.setDownMirrorIdleLimit / 86_400)) days"
            } else if room == 0 {
                why = "over the bound of \(environment.maxMirrorLanes) mirror lanes"
            } else {
                why = nil
            }
            if let why {
                setDownDropped[Self.directoryName(id.rawValue)] = why
                continue
            }
            room -= 1
            settledMirrors[settled.group] = settled.subject
            setDownGroups[settled.group.ownerDeviceID, default: 0] += 1
        }
        let settledGroups = Set(settling.map(\.group))
        mirrorSettledSince = mirrorSettledSince.filter { settledGroups.contains($0.key) }
        // A group that left the ledger (archived, removed) forgets its one-shot state.
        settledMirrorSeen = settledMirrorSeen.filter { grouped[$0.key] != nil }
        settledOneShots = settledOneShots.filter { grouped[$0.key] != nil }
        for mirror in kept {
            let projectUUID = mirror.group.key.projectUUID
            let subject = LaneSubject.session(sessionID: mirror.laneOwner.sessionID)
            desired[subject] = Desired(
                owner: mirror.group.ownerDeviceID, projectUUID: projectUUID,
                ownerGeneration: mirror.laneOwner.ownerGeneration,
                repo: projects.first { $0.namespaces.contains(projectUUID) }?.rootPath,
                branch: mirror.laneOwner.branch, role: .mirror, laneGroup: mirror.group)
            plannedMirrorMembers[mirror.group] = mirror.laneOwner.sessionID
            if mirror.held { heldMirrors.insert(subject) }
        }
        mirrorRetryAt = mirrorRetryAt.filter { desired[$0.key]?.role == .mirror }
        loggedMirrorEnds = loggedMirrorEnds.filter { desired[$0.key]?.role == .mirror }
        await logMirrors(kept, eligible: eligible, leftOut: leftOut, setDown: setDownGroups)
    }

    /// `owner` serves mirrors again: the holds and back-offs its refusals set for its groups go.
    private func releaseMirrorHolds(_ owner: String) {
        for (subject, follow) in followed where follow.role == .mirror && follow.owner == owner {
            mirrorRetryAt[subject] = nil
            loggedMirrorEnds[subject] = nil
        }
        mirrorRefusals = mirrorRefusals.filter { $0.key.ownerDeviceID != owner }
        mirrorOverloads = mirrorOverloads.filter { $0.key.ownerDeviceID != owner }
    }

    /// The mirror lines, each once per change: per group `lanes: mirroring <lane owner>'s lane
    /// for <worktree> from <owner>`, and per owner `lanes: mirrors for <owner>: <n> lanes (<m>
    /// groups)`, `m` counting each of its groups a mirror could follow or keeps here and `n` those
    /// it does, then `; <k> held` for those of them kept but not followed now, then the ones the
    /// bound left out, last ranked first, then `; <s> set down` for its groups whose every session
    /// settled (B9 W3), which none of the others counts.
    private func logMirrors(
        _ kept: [PlannedMirror], eligible: [String: Int], leftOut: [String: [PlannedMirror]],
        setDown: [String: Int] = [:]
    ) async {
        var lines: [String] = []
        var groups: [SessionLaneGroup: String] = [:]
        for mirror in kept.sorted(by: {
            $0.laneOwner.sessionID.rawValue < $1.laneOwner.sessionID.rawValue
        }) {
            let line = "lanes: mirroring \(mirror.laneOwner.sessionID.rawValue)'s lane for "
                + HydrangeaSessionLaneGroups.basename(mirror.group.key.worktreePath)
                + " from \(Self.peerLabel(mirror.group.ownerDeviceID))"
            groups[mirror.group] = line
            if loggedMirrors[mirror.group] != line { lines.append(line) }
        }
        loggedMirrors = groups
        var peers: [String: String] = [:]
        let byPeer = Dictionary(grouping: kept, by: \.group.ownerDeviceID)
        for peer in Set(byPeer.keys).union(eligible.keys).union(setDown.keys)
            .union(loggedMirrorPeers.keys).sorted()
        {
            let count = byPeer[peer]?.count ?? 0
            var line = "lanes: mirrors for \(Self.peerLabel(peer)): \(count) lanes "
                + "(\(eligible[peer] ?? 0) groups)"
            let held = byPeer[peer]?.filter(\.held).count ?? 0
            if held > 0 { line += "; \(held) held" }
            if let out = leftOut[peer] {
                let oldest = out.reversed().map(\.laneOwner.sessionID.rawValue)
                var named = Array(oldest.prefix(HydrangeaStandbyElector.noStandbyLineIDLimit))
                if oldest.count > named.count { named.append("+\(oldest.count - named.count) more") }
                line += "; over the bound of \(environment.maxMirrorLanes), \(out.count) "
                    + "groups not mirrored (" + named.joined(separator: ", ") + ")"
            }
            if let settled = setDown[peer] { line += "; \(settled) set down" }
            if count == 0, eligible[peer] == nil, setDown[peer] == nil {
                // Nothing from this owner any more: said once, then forgotten.
                if loggedMirrorPeers[peer] != nil { lines.append(line) }
                continue
            }
            peers[peer] = line
            if loggedMirrorPeers[peer] != line { lines.append(line) }
        }
        loggedMirrorPeers = peers
        for line in lines { await logAfterQueued(line) }
    }

    /// A mirror's replica (`mirrorPlacement`, `mirrorOptions`), its record written first
    /// (`MirrorRecord`), so a tree with no record is never a mirror's. A mirror kept at another
    /// tree before (under `.lanes/` while its final path was taken, or before the host placed its
    /// lanes elsewhere) moves to where it now belongs, state and cursor with it; one that cannot
    /// move goes, tree and state, and this one starts over there. Since W3 the tree a held record
    /// names is checked before it is trusted: gone (deleted by hand), its state describes nothing
    /// and goes, so the attach is a reset; there but no lane any more (`isLaneTree`: a chat's
    /// worktree since, or one git cannot vouch for), it is neither claimed nor reset into, and
    /// the mirror is placed afresh while that tree's removal is asked for (`removeMirrorTree`).
    private func mirrorReplica(_ session: SessionID, _ wanted: Desired) async -> LaneReplica {
        let fm = FileManager.default
        // B9 W4: the session's one directory; another role's state there makes way first.
        let state = claimSessionState(session, for: .mirror)
        var held = MirrorRecord.read(state)
        var claimable = true
        if let record = held, !isFollowedTree(URL(fileURLWithPath: record.treePath)) {
            let heldTree = URL(fileURLWithPath: record.treePath)
            if !fm.fileExists(atPath: heldTree.path) {
                // Whatever git still registers at the path (a locked entry) goes with the state.
                await removeLaneTree(heldTree, repo: record.repo, project: record.projectUUID)
                try? fm.removeItem(at: state)
                held = nil
                await environment.log(
                    "lanes: mirror of session \(session.rawValue): its tree at \(heldTree.path) is "
                        + "gone; it starts over")
            } else if await isLaneTree(heldTree, mirrorOf: session) != .lane {
                claimable = false
            }
        }
        let placed = await mirrorPlacement(
            project: wanted.projectUUID, session: session, branch: wanted.branch,
            keeping: claimable ? held.map { URL(fileURLWithPath: $0.treePath) } : nil)
        let tree = placed.tree
        let record = MirrorRecord(
            sessionID: session.rawValue, projectUUID: wanted.projectUUID,
            treePath: tree.standardizedFileURL.path, repo: wanted.repo)
        var stateKept = held != nil
        if let held, held.treePath != record.treePath {
            let old = URL(fileURLWithPath: held.treePath)
            var moved = false
            if claimable, !isFollowedTree(old), fm.fileExists(atPath: old.path),
                !fm.fileExists(atPath: tree.path), await isLaneTree(old, mirrorOf: session) == .lane
            {
                moved = (try? await moveLaneTree(old, to: tree, repo: wanted.repo, project: wanted.projectUUID)) != nil
            }
            if moved {
                await environment.log(
                    "lanes: mirror of session \(session.rawValue) moved from \(old.path) to \(tree.path)")
            } else {
                if !isFollowedTree(old) {
                    _ = await removeMirrorTree(
                        old, session: session, project: held.projectUUID, repo: held.repo,
                        baseline: Self.savedLaneState(state), keepingRecord: true)
                }
                try? fm.removeItem(at: state)
                stateKept = false
            }
        } else if held != nil, !claimable {
            // The tree there is not vouched for, and it is where the mirror goes (its lane path):
            // the state goes, so the attach is a reset that backs up what differs before it
            // rewrites it, rather than a cursor resumed over an unknown tree.
            try? fm.removeItem(at: state)
            stateKept = false
        }
        if !stateKept || held != record { record.write(state) }
        // Followed again: a removal put off for this tree is moot, and a later one logs afresh.
        forgetMirrorRemoval(tree.standardizedFileURL.path)
        let line = placed.final
            ? "lanes: mirroring session \(session.rawValue) from \(Self.peerLabel(wanted.owner)) at "
                + tree.path
            : placed.taken.map {
                "lanes: mirror of session \(session.rawValue): final path \($0.path) is taken "
                    + "(\($0.why)); mirroring it under \(HydrangeaLanePlacement.directory)/"
            }
        if let line, loggedMirrorPlacements[session] != line {
            loggedMirrorPlacements[session] = line
            await environment.log(line)
        }
        return LaneReplica(
            subject: .session(sessionID: session), treeRoot: tree,
            anchor: LaneReplica.anchor(for: tree, checkout: wanted.repo, nodeRoot: environment.root),
            stateRoot: state, cache: chunkCache(), options: mirrorOptions(session))
    }

    /// A mirror's tree and state when its final path is not used: the tree where the host places
    /// lanes (`.lanes/<id>` beside its worktrees), else under its state. The state is the
    /// session's one directory (B9 W4, `sessions/<id>/state`), which a staged standby of the
    /// session would share; it is marked `mirror` while a mirror holds it, and the readers of
    /// either role read only their own (`HydrangeaLaneSessionDirectories.states`). The disk and
    /// strain pause probes this tree's volume, its worktrees'.
    private func mirrorDirectories(
        project: UUID, session: SessionID
    ) async -> (tree: URL, state: URL) {
        let state = mirrorStateRoot(session)
        let placed = await environment.delegate.laneCheckoutPath(project: project, session: session)
        return (placed.map { URL(fileURLWithPath: $0) } ?? state.appendingPathComponent("tree"), state)
    }

    private func mirrorStateRoot(_ session: SessionID) -> URL {
        sessionDirectories.state(session)
    }

    /// B9 W3: where a mirror's tree goes. At the group's final path, the `<worktree base>/<slug>`
    /// the owner decision names and a resuscitation of its lane owner would restore it at (the
    /// host's `standbyStaging`, whose native placement a mirror never uses; nil, as with
    /// `nucleic.resuscitation.stageAtFinalPath` off, keeps mirrors under `.lanes/`), when that
    /// path is free (`mirrorFinalPathTaken`); else `mirrorDirectories`. `keeping` is the tree this
    /// mirror holds already, which never takes the path from itself. `taken` is the final path
    /// passed over and why, for the log.
    private func mirrorPlacement(
        project: UUID, session: SessionID, branch: String?, keeping: URL?
    ) async -> (tree: URL, state: URL, final: Bool, taken: (path: String, why: String)?) {
        let fallback = await mirrorDirectories(project: project, session: session)
        guard let staging = await environment.delegate.standbyStaging(
            project: project, session: session, branch: branch)
        else { return (fallback.tree, fallback.state, false, nil) }
        let tree = URL(fileURLWithPath: staging.worktreePath).standardizedFileURL
        if let why = await mirrorFinalPathTaken(tree, session: session, keeping: keeping) {
            return (fallback.tree, fallback.state, false, (tree.path, why))
        }
        // The tree it holds there already, spelled as it is (a URL made for a directory that
        // exists ends in a slash).
        if let keeping, keeping.standardizedFileURL.path == tree.path {
            return (keeping, fallback.state, true, nil)
        }
        return (tree, fallback.state, true, nil)
    }

    /// Why a mirror of `session` may not take `tree`, its final path, or nil when it may. The
    /// staged standby's rule (B6: a path holding a tree the lane did not create is taken): any
    /// other lane of this host's there (followed, a set-down staged lane, a staged or mirror
    /// record), a session of this host's running there, or anything on disk there that is not
    /// this mirror's own tree.
    private func mirrorFinalPathTaken(
        _ tree: URL, session: SessionID, keeping: URL?
    ) async -> String? {
        let path = tree.standardizedFileURL.path
        let ours = keeping?.standardizedFileURL.path == path
        for (subject, follow) in followed
        where follow.replica.treeRoot.standardizedFileURL.path == path {
            if ours, follow.role == .mirror { continue }
            return "\(Self.describe(subject))'s \(follow.role.rawValue) lane is there"
        }
        if let staged = setDownStaged.first(where: { $0.value.tree.standardizedFileURL.path == path }) {
            return "session \(staged.key.rawValue)'s staged tree is there"
        }
        let fm = FileManager.default
        for (_, state) in sessionDirectories.states(.standby) {
            if let record = StagingRecord.read(state),
                URL(fileURLWithPath: record.treePath).standardizedFileURL.path == path
            {
                return "a staged lane's record names it"
            }
        }
        for (other, record) in unfollowedMirrorRecords()
        where other != session && record.treePath == path && !ours {
            return "session \(other.rawValue)'s mirror is there"
        }
        let canonical = Self.canonicalTreePath(path)
        if await environment.delegate.standbySessions().contains(where: {
            $0.worktreePath.map(Self.canonicalTreePath) == canonical
        }) {
            return "a chat of this Mac runs there"
        }
        if fm.fileExists(atPath: path), !ours { return "a tree that is no mirror's is there" }
        return nil
    }

    /// A path as the sweepers and the guards compare it: standardized, symlinks resolved.
    static func canonicalTreePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// B9 W4: the one resolver of every mirror's and staged standby's state, backups and role
    /// marker (`sessions/<id>/`).
    private var sessionDirectories: HydrangeaLaneSessionDirectories {
        HydrangeaLaneSessionDirectories(root: environment.root)
    }

    /// B9 W4: `session`'s state directory, for a lane of `role` about to open or move into it.
    /// Another role's state there that no lane followed here holds (a set-down staged lane, an
    /// earlier run's mirror) moves whole to a kept slot (`sessions/<id>.kept-<ms>/state`), rather
    /// than be read as this lane's (its cursor against another tree) or replaced: a kept mirror is
    /// collected by `collectMirrors`, a set-down staged lane keeps going by its new state path.
    /// One that cannot move stays, and the lane opens over it as before the layout was shared.
    private func claimSessionState(
        _ session: SessionID, for role: HydrangeaLaneSessionRole
    ) -> URL {
        let directories = sessionDirectories
        let state = directories.state(session)
        guard let occupant = HydrangeaLaneSessionDirectories.role(atState: state), occupant != role
        else { return state }
        let path = state.standardizedFileURL.path
        guard !followed.values.contains(where: { $0.replica.stateRoot.standardizedFileURL.path == path })
        else { return state }
        let kept = directories.keptState(session, at: environment.clock.now())
        let fm = FileManager.default
        guard (try? fm.createDirectory(
                at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
            (try? fm.moveItem(at: state, to: kept)) != nil
        else {
            logLaneLine(
                "lanes: session \(session.rawValue)'s \(occupant.rawValue) state could not make way "
                    + "for its \(role.rawValue) lane; it stays at \(state.path)")
            return state
        }
        if occupant == .standby, var lane = setDownStaged[session],
            lane.stateRoot.standardizedFileURL.path == path
        {
            lane.stateRoot = kept
            setDownStaged[session] = lane
        }
        logLaneLine(
            "lanes: session \(session.rawValue)'s \(occupant.rawValue) state moved aside to "
                + "\(kept.path) for its \(role.rawValue) lane")
        return state
    }

    /// B9 W4: moves the layout before the per-session directories (`mirrors/<id>`, `staged/<id>`,
    /// `mirror-backup/<id>`) into `sessions/<id>/` once, at the follow loop's start, a line per
    /// session; what cannot move stays and is named with its error
    /// (`HydrangeaLaneSessionDirectories.migrate`).
    func migrateSessionDirectories() async {
        guard !sessionDirectoriesMigrated else { return }
        sessionDirectoriesMigrated = true
        for migration in sessionDirectories.migrate(now: environment.clock.now()) {
            await environment.log(migration.line)
        }
    }

    /// Whether `migrateSessionDirectories` ran in this process.
    private var sessionDirectoriesMigrated = false

    /// A mirror replica's options. Destructive, with backups: a local version unlike what the
    /// lane last wrote there is backed up and verified (under `sessions/<id>/backups`, B9 W4,
    /// beside the state and outliving it; pruned at 14 days or 1 GiB unless held, decision 8)
    /// before it is replaced or removed, a failed backup blocks the apply, and a copy the lane
    /// wrote itself is replaced with no pre-image (decision 12). No journal: a mirror is never
    /// promoted. Native ops are ignored; they arrive hollow.
    private func mirrorOptions(_ session: SessionID) -> LaneReplicaOptions {
        LaneReplicaOptions(
            backupRoot: sessionDirectories.backups(session),
            followerPolicy: .destructive, ignoresNativeOps: true)
    }

    /// What a mirror's state directory records beside `lane.json` (`mirror.json`): its session,
    /// project, tree and the checkout the tree is a worktree of, so a mirror no run follows any
    /// more is found and removed (`collectMirrors`), and one still wanted resumes from its cursor.
    private struct MirrorRecord: Codable, Equatable {
        var sessionID: String
        var projectUUID: UUID
        var treePath: String
        var repo: String?

        /// Nil unless the directory is a mirror's (B9 W4: its role marker, else this record
        /// alone): a session's one directory holding a standby is never read as a mirror.
        static func read(_ stateRoot: URL) -> MirrorRecord? {
            guard HydrangeaLaneSessionDirectories.role(atState: stateRoot) == .mirror,
                let data = try? Data(contentsOf: stateRoot.appendingPathComponent(
                    HydrangeaLaneSessionDirectories.mirrorRecordFile))
            else { return nil }
            return try? JSONDecoder().decode(MirrorRecord.self, from: data)
        }

        /// The record, then the role marker, so the directory reads as a mirror's from here on.
        func write(_ stateRoot: URL) {
            try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(self) else { return }
            try? data.write(
                to: stateRoot.appendingPathComponent(HydrangeaLaneSessionDirectories.mirrorRecordFile),
                options: .atomic)
            HydrangeaLaneSessionDirectories.writeRole(.mirror, atState: stateRoot)
        }
    }

    /// The records of mirrors on disk that no lane followed here holds (an earlier run's), by
    /// session.
    private func unfollowedMirrorRecords() -> [SessionID: MirrorRecord] {
        let held = Set(followed.values.map { $0.replica.stateRoot.standardizedFileURL.path })
        var records: [SessionID: MirrorRecord] = [:]
        for (_, state) in sessionDirectories.states(.mirror) {
            guard !held.contains(state.standardizedFileURL.path),
                let record = MirrorRecord.read(state)
            else { continue }
            records[SessionID(rawValue: record.sessionID)] = record
        }
        return records
    }

    /// Whether `tree` is the tree a mirror of `session` on disk names (`MirrorRecord`).
    private func isMirrorTree(_ tree: URL, of session: SessionID) -> Bool {
        MirrorRecord.read(mirrorStateRoot(session))?.treePath == tree.standardizedFileURL.path
    }

    /// Mirrors on disk no pass wants: a mirror's session directory (B9 W4: marked `mirror`, kept
    /// slots included; never a standby's) whose session is neither
    /// desired as a mirror nor followed as one goes, its tree first, through git, when it is still
    /// a lane (`isLaneTree`) that no lane followed here holds. While mirrors are on, one waits out
    /// `mirrorCollectGrace` unwanted first, so a ledger still loading after a relaunch takes
    /// nothing away; with the switch off it goes at once. A followed mirror that stops being
    /// wanted is discarded with its state (`followTick`); this finds what an earlier run left.
    private func collectMirrors(_ desired: [LaneSubject: Desired]) async {
        guard let switchedOn = mirrorSwitch else { return }
        let fm = FileManager.default
        let states = Dictionary(
            sessionDirectories.states(.mirror).map { ($0.name, $0.state) },
            uniquingKeysWith: { first, _ in first })
        let names = Array(states.keys)
        guard !names.isEmpty else {
            unwantedMirrors = [:]
            return
        }
        var wanted = Set<String>()
        for (subject, want) in desired where want.role == .mirror {
            if case .session(let id) = subject { wanted.insert(Self.directoryName(id.rawValue)) }
        }
        for follow in followed.values where follow.role == .mirror {
            wanted.insert(HydrangeaLaneSessionDirectories.name(ofState: follow.replica.stateRoot))
        }
        // B9 W3: a set-down mirror stays while its group is in the ledger (`settledMirrors`).
        for subject in settledMirrors.values {
            if case .session(let id) = subject { wanted.insert(Self.directoryName(id.rawValue)) }
        }
        // B9 W4: a session wanted again (it returned under an owner) is a mirror's once more: the
        // mark of its earlier adoption goes, so a later sweep treats it as any mirror's.
        for name in names where wanted.contains(name) {
            if let state = states[name] {
                try? fm.removeItem(at: state.appendingPathComponent(Self.tombstoneAdoptedFile))
            }
        }
        let now = environment.clock.now()
        var unwanted: [String: Date] = [:]
        for name in names.sorted() where !wanted.contains(name) {
            // B9 W4: a tree adopted after its owner tombstoned the session is this Mac's own now
            // (`adoptTombstonedMirror`): its state, record and tree stay, wanted or not.
            if let state = states[name], Self.tombstoneAdoptionMark(atState: state) != nil { continue }
            let since = unwantedMirrors[name] ?? now
            guard !switchedOn || now.timeIntervalSince(since) >= Self.mirrorCollectGrace else {
                unwanted[name] = since
                continue
            }
            guard let state = states[name] else { continue }
            let record = MirrorRecord.read(state)
            if let record {
                let tree = URL(fileURLWithPath: record.treePath)
                if isFollowedTree(tree) {
                    // A lane followed here holds the tree now (a mirror re-adopted it, or the lane
                    // opened in its place kept it): only the record of the old one goes.
                    try? fm.removeItem(at: state)
                    continue
                }
                // B9 W4: a mirror an earlier run left for a session its owner has since tombstoned
                // is adopted as a local tree, as a followed one is (`adoptTombstonedRecord`).
                if switchedOn, !HydrangeaLaneSessionDirectories.isKept(name),
                    await adoptTombstonedRecord(record, state: state)
                {
                    continue
                }
                // B9 W3: local edits set aside first, and never under a process working in it:
                // kept, and asked again once its wait is over.
                if await removeMirrorTree(
                    tree, session: SessionID(rawValue: record.sessionID),
                    project: record.projectUUID, repo: record.repo,
                    baseline: Self.savedLaneState(state)) == .kept
                {
                    unwanted[name] = since
                    continue
                }
            }
            try? fm.removeItem(at: state)
            let id = record?.sessionID ?? name
            let setDownHere = setDownMirrorStates.remove(name) != nil
            if let why = setDownDropped[name] {
                await environment.log("lanes: removed session \(id)'s set-down mirror: \(why)")
            } else if setDownHere {
                await environment.log(
                    "lanes: removed session \(id)'s set-down mirror: "
                        + (switchedOn ? "its sessions left the ledger" : "mirrors are off"))
            } else {
                await environment.log("lanes: removed session \(id)'s mirror from an earlier run")
            }
        }
        unwantedMirrors = unwanted
    }

    /// `subject` switches between a mirror and a standby's or a lease's lane (B9 W1). Since W4
    /// (owner decision 2026-11-08) the switch is in place whenever it can be
    /// (`switchRoleInPlace`): the same tree, the same lane state with the new role's records
    /// written over it, the cursor kept, and the owner told (`LaneRoleSwitch`), so the next attach
    /// resumes from the cursor and nothing is pulled again. Otherwise it drops and reopens as
    /// before (`reopenRole`). Either way one line says which:
    /// `lane switch: session=<id> <from>-><to> in place, cursor kept, drifted=<n>` or
    /// `lane switch: session=<id> <from>-><to> reopened: <reason>`. A Mac that ran the session
    /// itself before (`ranHere`) and now becomes its mirror holds its backups first
    /// (`holdFormerOwnerBackups`).
    private func switchRole(_ subject: LaneSubject, to wanted: Desired) async {
        guard let follow = followed.removeValue(forKey: subject) else { return }
        laneHeads[subject] = nil
        let label: String
        if case .session(let id) = subject {
            label = "session=\(id.rawValue)"
            if wanted.role == .mirror, ranHere(id) {
                await holdFormerOwnerBackups(id, formerOwner: environment.localDeviceID())
            }
        } else {
            label = Self.describe(subject)
        }
        let line = "lane switch: \(label) \(follow.role.rawValue)->\(wanted.role.rawValue) "
        switch await switchRoleInPlace(subject, follow, to: wanted) {
        case .inPlace(let drifted):
            roleSwitchesInPlace += 1
            await environment.log(line + "in place, cursor kept, drifted=\(drifted)")
        case .reopenedInPlace(let reason):
            // Records already rewritten; the cursor went with an unclean re-seed, so the next
            // attach is a reset over the same tree (what a reopen would do, without the move).
            roleSwitchesReopened += 1
            await environment.log(line + "reopened: \(reason)")
        case .reopen(let reason):
            roleSwitchesReopened += 1
            await environment.log(line + "reopened: \(reason)")
            await reopenRole(subject, follow, to: wanted)
        }
    }

    /// Switches handled in place, and those dropped and reopened (B9 W4). Read by tests.
    private(set) var roleSwitchesInPlace = 0
    private(set) var roleSwitchesReopened = 0

    /// What `switchRoleInPlace` did.
    private enum RoleSwitchOutcome {
        /// The lane follows in its new role over the same tree and state, its cursor kept;
        /// `drifted` paths were re-seeded (none, when the tree held exactly the lane's entries).
        case inPlace(drifted: Int)
        /// The records were rewritten and the lane follows over the same tree, but the re-seed
        /// was not clean, so its cursor went: the next attach is a reset.
        case reopenedInPlace(String)
        /// Nothing was changed: the caller drops and reopens (`reopenRole`), for this reason.
        case reopen(String)
    }

    /// B9 W4, the in-place switch. Every check comes first and changes nothing: the lane holds a
    /// cursor and nothing outstanding (no reset under way, block, pending reconcile or awaited
    /// chunk); the new role's lane would sit on this very tree (a mirror at its placement or its
    /// `.lanes/` path, a staged standby at its final path, an unstaged standby or a lease at its
    /// lane path); the tree holds exactly the lane's entries (`survey` plus the walk
    /// `mirrorTreeDrift` makes, so a local file the lane never knew of counts too); and the owner
    /// took the announcement (`LaneRoleSwitch`, only to a host advertising `canSwitchLaneRoles`).
    /// Then the new role's records are written first (`role.json` with `mirror.json` or
    /// `staging.json`; an unstaged lane's state moves to `lanes/<id>` by rename and carries
    /// neither), the replica is opened afresh over the same tree and state with the new role's
    /// options and re-seeded from its own entries keeping its cursor
    /// (`reseed(entries, paths: drifted, keepingCursor: true)`), and it is followed again with
    /// `attached` false: the next pass attaches from the kept cursor, which the owner resumes. A
    /// mirror's tree is locked, a standby's or a lease's unlocked; a mirror drops the native copy
    /// it never held anyway, and the owner restarts the native tail for a mirror that became a
    /// standby (`receiveRoleSwitch`).
    private func switchRoleInPlace(
        _ subject: LaneSubject, _ follow: Followed, to wanted: Desired
    ) async -> RoleSwitchOutcome {
        guard case .session(let id) = subject else { return .reopen("not a session lane") }
        guard wanted.owner == follow.owner else { return .reopen("the owner changed") }
        let fm = FileManager.default
        let replica = follow.replica
        guard let cursor = replica.cursor else { return .reopen("no cursor to keep") }
        guard !replica.isResetting, replica.state.blocked == nil,
            replica.state.pendingReconcile == nil, !replica.isAwaitingChunks
        else { return .reopen("the lane is mid-reset, blocked or holds pending work") }
        guard follow.staging == nil else { return .reopen("a staged lane is set down, not switched") }
        let tree = replica.treeRoot.standardizedFileURL
        guard fm.fileExists(atPath: tree.path) else { return .reopen("its tree is gone") }

        // Where the new role's lane would be: it must be this tree.
        var targetState = replica.stateRoot
        var staging: HydrangeaStandbyStaging?
        if wanted.role == .mirror {
            let placed = await mirrorPlacement(
                project: wanted.projectUUID, session: id, branch: wanted.branch, keeping: tree)
            let fallback = await mirrorDirectories(project: wanted.projectUUID, session: id)
            guard placed.tree.standardizedFileURL.path == tree.path
                || fallback.tree.standardizedFileURL.path == tree.path
            else { return .reopen("its mirror goes to \(placed.tree.path)") }
            targetState = sessionDirectories.state(id)
        } else {
            if wanted.role == .standby, wanted.elected,
                stagingYielded[id].map({ $0 != wanted.ownerGeneration }) ?? true,
                let staged = await environment.delegate.standbyStaging(
                    project: wanted.projectUUID, session: id, branch: wanted.branch)
            {
                guard URL(fileURLWithPath: staged.worktreePath).standardizedFileURL.path == tree.path
                else { return .reopen("its staged lane goes to \(staged.worktreePath)") }
                staging = staged
                targetState = sessionDirectories.state(id)
            } else {
                let (laneTree, laneState) = await laneDirectories(
                    project: wanted.projectUUID, session: id, repo: wanted.repo)
                guard laneTree.standardizedFileURL.path == tree.path else {
                    return .reopen("its \(wanted.role.rawValue) lane goes to \(laneTree.path)")
                }
                targetState = laneState
            }
        }

        // What on disk is not the lane's entries.
        let drifted = Self.switchDrift(replica)
        guard drifted.isEmpty else {
            return .reopen(
                "drifted=\(drifted.count) (" + drifted.prefix(3).joined(separator: ", ") + ")")
        }

        // In place only when the owner takes it: it keeps this follower's position across the
        // stop already sent and the attach to come, and restarts the native tail a mirror lacks.
        let announcement = LaneRoleSwitch(
            sessionID: id, previousRole: follow.role, role: wanted.role, cursor: cursor,
            deviceID: environment.localDeviceID() ?? "", ownerGeneration: follow.ownerGeneration)
        guard await environment.sendRoleSwitch(announcement, follow.owner) else {
            return .reopen("peer lacks canSwitchLaneRoles")
        }

        // The state moves only between the session's directory and an unstaged lane's, by rename.
        var stateRoot = replica.stateRoot.standardizedFileURL
        let target = targetState.standardizedFileURL
        if stateRoot.path != target.path {
            if wanted.role == .mirror { _ = claimSessionState(id, for: .mirror) }
            if fm.fileExists(atPath: target.path) {
                // A state left there (an earlier run's lane of the session) describes this tree
                // less well than the lane's own: kept aside when it is the session's directory
                // (the mirror sweep collects it), else it goes.
                if target.path == sessionDirectories.state(id).standardizedFileURL.path {
                    let kept = sessionDirectories.keptState(id, at: environment.clock.now())
                    try? fm.createDirectory(
                        at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.moveItem(at: target, to: kept)
                } else {
                    try? fm.removeItem(at: target)
                }
            }
            do {
                try fm.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: stateRoot, to: target)
            } catch {
                // Nothing moved: the lane reopens over its old state, which `reopenRole` drops.
                return .reopen("its state could not move to \(target.path): \(error.localizedDescription)")
            }
            stateRoot = target
        }

        // The new role's records first.
        switch wanted.role {
        case .mirror:
            MirrorRecord(
                sessionID: id.rawValue, projectUUID: wanted.projectUUID,
                treePath: tree.path, repo: wanted.repo
            ).write(stateRoot)
            try? fm.removeItem(
                at: stateRoot.appendingPathComponent(HydrangeaLaneSessionDirectories.stagingRecordFile))
            // A mirror holds no native file (its ops arrive hollow).
            try? fm.removeItem(at: stateRoot.appendingPathComponent("native", isDirectory: true))
        default:
            if staging != nil {
                let generation = (StagingRecord.read(stateRoot)?.workspaceGeneration ?? 0) + 1
                StagingRecord(treePath: tree.path, workspaceGeneration: generation).write(stateRoot)
                try? fm.removeItem(
                    at: stateRoot.appendingPathComponent(HydrangeaLaneSessionDirectories.mirrorRecordFile))
            } else {
                // An unstaged lane's state (`lanes/<id>`) carries no role and no record.
                for file in [
                    HydrangeaLaneSessionDirectories.roleFile,
                    HydrangeaLaneSessionDirectories.mirrorRecordFile,
                    HydrangeaLaneSessionDirectories.stagingRecordFile,
                ] {
                    try? fm.removeItem(at: stateRoot.appendingPathComponent(file))
                }
            }
        }

        // The same tree and state under the new role's options.
        let options: LaneReplicaOptions
        if wanted.role == .mirror {
            options = mirrorOptions(id)
        } else if staging != nil {
            options = LaneReplicaOptions(journal: true, parkRoot: stagedParkRoot(id))
        } else {
            options = LaneReplicaOptions(journal: true)
        }
        let next = LaneReplica(
            subject: subject, treeRoot: tree,
            anchor: LaneReplica.anchor(for: tree, checkout: wanted.repo, nodeRoot: environment.root),
            stateRoot: stateRoot, cache: chunkCache(), options: options)
        next.setOwnerGeneration(wanted.ownerGeneration)
        next.now = environment.clock.now
        let report = next.reseed(next.state.entries, paths: Set(drifted), keepingCursor: true)

        var switched = Followed(
            owner: wanted.owner, replica: next, sealer: follow.sealer,
            projectUUID: wanted.projectUUID, ownerGeneration: wanted.ownerGeneration,
            repo: wanted.repo, branch: wanted.branch, role: wanted.role,
            writeBackSession: wanted.writeBackSession)
        switched.laneGroup = wanted.laneGroup
        switched.elected = wanted.elected
        switched.localBase = follow.localBase
        if let staging {
            switched.staging = staging
            switched.workspaceGeneration = StagingRecord.read(stateRoot)?.workspaceGeneration ?? 1
            setDownStaged[id] = nil
        }
        followed[subject] = switched
        cannotFollowLogged[subject] = nil
        forgetMirrorRemoval(tree.path)
        if wanted.role == .mirror {
            stats.mirrorsFollowed += 1
            if let repo = wanted.repo { await lockMirror(subject, tree, repo: repo) }
        } else if follow.role == .mirror {
            // A standby's or a lease's lane is never locked.
            await worktrees.unlock(tree, repo: follow.repo)
        }
        guard report.cursorKept, next.cursor == cursor else {
            return .reopenedInPlace(
                "reseed not clean (parked=\(report.parked.count), missing=\(report.missing.count))")
        }
        return .inPlace(drifted: drifted.count)
    }

    /// The paths of `replica`'s tree that are not its entries as they stand (B9 W4): what
    /// `survey` finds parked or missing, and what the tree walk finds the lane never wrote
    /// (`mirrorTreeDrift`, a directory's trailing slash dropped), sorted.
    private static func switchDrift(_ replica: LaneReplica) -> [String] {
        let survey = replica.survey(replica.state.entries)
        var drifted = Set(survey.parked).union(survey.missing)
        for path in mirrorTreeDrift(replica.treeRoot, baseline: replica.state, limit: 64) {
            drifted.insert(path.hasSuffix("/") ? String(path.dropLast()) : path)
        }
        return drifted.sorted()
    }

    // MARK: - Role switches, owner side (B9 W4)

    /// The last in-place switch each follower announced, by lane and peer: its next attach resumes
    /// from the cursor it names, and until that attach the election counts it in its new role
    /// (`servedMirrorHolders`).
    private var pendingRoleSwitches: [OutboxKey: LaneRoleSwitch] = [:]
    /// Announcements taken. Read by tests.
    private(set) var roleSwitchesReceived = 0

    /// Owner: a follower switched its role on a lane served here, in place (`ClientMsg.laneRoleSwitch`).
    /// The lane is not reset: its ring and epoch stay, so the follower's attach in the new role
    /// resumes from the cursor it kept. A follower still attached has its role flipped in place
    /// (`LanePublisher.switchRole`), its outbox admitted under the new role's ceiling. A mirror
    /// that becomes a standby (or a lease holder) never held the native file, its ops having
    /// reached it hollow, so the session's native tail starts over from the file's first byte
    /// (`LaneNativeTail`): those ops land in the ring after its cursor and reach it on the resume.
    func receiveRoleSwitch(_ roleSwitch: LaneRoleSwitch, from peer: SyncLanePeer) async {
        guard !peer.isRelay, !stopped else { return }
        let subject = roleSwitch.subject
        let key = OutboxKey(subject: subject, peer: peer.deviceID)
        let role = roleSwitch.role.effective
        let previous = roleSwitch.previousRole.effective
        roleSwitchesReceived += 1
        let who = Self.peerLabel(peer.deviceID)
            + (roleSwitch.deviceID.isEmpty || roleSwitch.deviceID == peer.deviceID
                ? "" : " (announced as \(Self.peerLabel(roleSwitch.deviceID)))")
        let position = roleSwitch.cursor.map { "\($0.epoch)/\($0.opSeq)" } ?? "none"
        guard served[subject] != nil else {
            await logAfterQueued(
                "lanes: \(who) switched session \(roleSwitch.sessionID.rawValue) "
                    + "\(previous.rawValue)->\(role.rawValue); the lane is not served here, its next "
                    + "attach resets")
            return
        }
        pendingRoleSwitches[key] = roleSwitch
        if served[subject]?.publisher.switchRole(
            peer: peer.deviceID, to: role, now: environment.clock.now()) == true
        {
            outboxes[key]?.mirror = role == .mirror
        }
        var restarted = false
        if previous == .mirror, role != .mirror {
            served[subject]?.native = LaneNativeTail()
            restarted = true
        }
        await logAfterQueued(
            "lanes: \(who) switched session \(roleSwitch.sessionID.rawValue) "
                + "\(previous.rawValue)->\(role.rawValue) in place at cursor \(position)"
                + (restarted ? "; the native tail starts over for it" : ""))
    }

    /// Owner (B9 W4): per served session, the peers following it as a mirror, and those whose
    /// announced switch to `.mirror` has not re-attached yet (one switched away from it is left
    /// out), for the standby election's tie-break (`HydrangeaStandbyElectionInputs.mirroring`).
    func servedMirrorHolders() -> [SessionID: Set<String>] {
        var result: [SessionID: Set<String>] = [:]
        for (subject, stream) in served {
            guard case .session(let id) = subject else { continue }
            for (peer, follower) in stream.publisher.followers where follower.role == .mirror {
                result[id, default: []].insert(peer)
            }
        }
        for (key, roleSwitch) in pendingRoleSwitches {
            guard let stream = served[key.subject], case .session(let id) = key.subject else {
                pendingRoleSwitches[key] = nil
                continue
            }
            guard stream.publisher.followers[key.peer] == nil else { continue }
            if roleSwitch.role.effective == .mirror {
                result[id, default: []].insert(key.peer)
            } else {
                result[id]?.remove(key.peer)
            }
        }
        return result
    }

    // MARK: - Former-owner backup holds (B9 W4)

    /// Whether this node ran `session` itself in this process: it serves or served its lane (a
    /// lane retired from it waits), or promoted a lane of it here.
    private func ranHere(_ session: SessionID) -> Bool {
        served[.session(sessionID: session)] != nil || promotions[session] != nil
            || retiredLanes.values.contains { $0.from == session }
    }

    /// A Mac that ran `session` before it was superseded follows it as a mirror (owner decision
    /// 2026-11-08): the session's backups are held (`backups/hold.json`, reason
    /// `former-owner-returned`), every one present and to come, so the uncommitted work the
    /// mirror's first reset backs up is exempt from the 14-day / 1 GiB pruning
    /// (`pruneMirrorAsidesIfDue` skips what a hold covers) until the user acknowledges it. A hold
    /// already placed stays as it is.
    func holdFormerOwnerBackups(_ session: SessionID, formerOwner: String?) async {
        let directories = sessionDirectories
        guard directories.backupHold(session) == nil else { return }
        let hold = HydrangeaLaneBackupHold(
            reason: HydrangeaLaneSessionDirectories.formerOwnerReturned,
            since: environment.clock.now(), through: nil,
            formerOwnerDeviceID: formerOwner ?? environment.localDeviceID())
        guard directories.holdBackups(session, hold) else {
            await environment.log(
                "lanes: session \(session.rawValue)'s backups could not be held "
                    + "(former-owner-returned); they stay under the ordinary pruning")
            return
        }
        await environment.log(
            "lanes: session \(session.rawValue)'s backups are held (former-owner-returned): this "
                + "Mac ran it before; kept until acknowledged")
    }

    /// Every session's held former-owner backups (`HydrangeaLaneSessionDirectories.heldBackups`).
    func formerOwnerBackups() -> [HydrangeaFormerOwnerBackup] {
        sessionDirectories.heldBackups()
    }

    /// The user acknowledged `session`'s held backups: the hold goes (`releaseBackups`) and the
    /// ordinary pruning applies to them again; no file is touched. False when none was held.
    func acknowledgeFormerOwnerBackups(_ session: SessionID) async -> Bool {
        let directories = sessionDirectories
        guard directories.backupHold(session) != nil else { return false }
        directories.releaseBackups(session)
        await environment.log(
            "lanes: session \(session.rawValue)'s former-owner backups were acknowledged; the "
                + "ordinary pruning applies to them again")
        return true
    }

    /// The user discarded `session`'s held backups: they are deleted, then the hold.
    func discardFormerOwnerBackups(_ session: SessionID) async -> Bool {
        let directories = sessionDirectories
        guard directories.backupHold(session) != nil else { return false }
        let removed = directories.removeHeldBackups(session)
        await environment.log(
            "lanes: session \(session.rawValue)'s former-owner backups "
                + (removed ? "were discarded" : "could not all be removed; the hold stays"))
        return removed
    }

    /// The drop-and-reopen switch (B9 W1, W3): only the old role's state goes: the lane opened in
    /// its place keeps the tree when its own is the same path (an unstaged lane and a mirror share
    /// the host's lane path), seeding from it so its first reset rewrites only what differs; any
    /// other tree goes. One opened in place of a mirror drops whatever cursor it reopens (`open`).
    /// Since W3 a tree kept from a mirror is unlocked, every mirror tree that goes is removed under
    /// the no-cwd guard with its local edits set aside (`removeMirrorTree`), and a mirror at the
    /// final path its elected standby stages at makes way before the standby opens. A mirror's
    /// tree the new lane would follow unstaged (an unelected standby's, a lease's) moves to that
    /// lane's path (`.lanes/<id>`) and is unlocked before it opens, so its first reset rewrites
    /// only what differs; one holding local edits, which that reset would overwrite with no
    /// backup, is set aside instead.
    private func reopenRole(_ subject: LaneSubject, _ follow: Followed, to wanted: Desired) async {
        let fm = FileManager.default
        try? fm.removeItem(at: follow.replica.stateRoot)
        var tree = follow.replica.treeRoot.standardizedFileURL
        var cleared = false
        if follow.role == .mirror, case .session(let id) = subject {
            let baseline = follow.replica.state
            let staging = wanted.role == .standby && wanted.elected
                ? await environment.delegate.standbyStaging(
                    project: wanted.projectUUID, session: id, branch: wanted.branch)
                : nil
            if let staging,
                URL(fileURLWithPath: staging.worktreePath).standardizedFileURL.path == tree.path
            {
                // B9 W3: a mirror at the final path its elected standby stages at makes way first
                // (W4 adopts it in place): the one promotable copy stages there afresh, rather
                // than follow unstaged beside a tree it may not adopt.
                cleared = await removeMirrorTree(
                    tree, session: id, project: follow.projectUUID, repo: follow.repo,
                    baseline: baseline, clearing: true, keepingRecord: true) == .removed
            } else if staging == nil, fm.fileExists(atPath: tree.path), !isFollowedTree(tree) {
                let (laneTree, _) = await laneDirectories(
                    project: wanted.projectUUID, session: id, repo: wanted.repo)
                let target = laneTree.standardizedFileURL
                if !Self.mirrorTreeDrift(tree, baseline: baseline).isEmpty {
                    // The new lane would reset into it with no backup: set aside if it is that
                    // lane's path, else it goes after the open as any tree not kept does.
                    if target.path == tree.path {
                        cleared = await removeMirrorTree(
                            tree, session: id, project: follow.projectUUID, repo: follow.repo,
                            baseline: baseline, clearing: true, keepingRecord: true) == .removed
                    }
                } else if target.path != tree.path, !fm.fileExists(atPath: target.path),
                    (try? await moveLaneTree(tree, to: target, repo: follow.repo, project: follow.projectUUID)) != nil
                {
                    await environment.log(
                        "lanes: the mirror of session \(id.rawValue) at \(tree.path) moves to "
                            + "\(target.path) for its \(wanted.role.rawValue) lane")
                    tree = target
                }
                // A standby's or a lease's lane is never locked.
                if !cleared, tree.path == target.path { await worktrees.unlock(tree, repo: follow.repo) }
            }
        }
        let opened = await open(subject, wanted, dropsCursor: follow.role == .mirror)
        // Paths, not URLs: a URL made for a directory that exists ends in a slash.
        let kept = !cleared && opened
            && followed[subject]?.replica.treeRoot.standardizedFileURL.path == tree.path
        if kept, follow.role == .mirror {
            // A standby's or a lease's lane is never locked.
            await worktrees.unlock(tree, repo: follow.repo)
        } else if !kept, !cleared, !isFollowedTree(tree) {
            if follow.role == .mirror, case .session(let id) = subject {
                _ = await removeMirrorTree(
                    tree, session: id, project: follow.projectUUID, repo: follow.repo,
                    baseline: follow.replica.state, keepingRecord: true)
            } else {
                await removeLaneTree(tree, repo: follow.repo, project: follow.projectUUID)
            }
        }
        await environment.log(
            "lanes: \(Self.describe(subject)) switches from \(follow.role.rawValue) to "
                + wanted.role.rawValue + (kept ? "; its tree stays" : ""))
    }

    /// A mirror finished a reset: a staged lane this host set down for a session of its group
    /// (it stood by for it before) is redundant beside it, and goes now rather than live on at the
    /// final path, set aside whole if it kept a local version (`removeStagedTree`).
    private func noteMirrorReset(_ subject: LaneSubject) async {
        guard case .session(let id) = subject, let group = followed[subject]?.laneGroup else { return }
        let members = Set(laneGroupMembers[group] ?? []).union([id])
        for (session, lane) in setDownStaged where members.contains(session) {
            setDownStaged[session] = nil
            if isFollowedTree(lane.tree) {
                try? FileManager.default.removeItem(at: lane.stateRoot)
            } else {
                await removeStagedTree(session, lane)
            }
            await environment.log(
                "lanes: session \(session.rawValue)'s staged tree at \(lane.tree.path) went: its "
                    + "group is mirrored here")
        }
    }

    /// Whether `peer` follows `subject` as a mirror while its device's charge, or the process's, is
    /// at the mirror ceiling (B9 §3.3): a catch-up would only be refused again. `processCharge` is
    /// read once and passed on.
    private func mirrorOverCeiling(
        _ subject: LaneSubject, peer: String, processCharge: inout Int?
    ) -> Bool {
        guard let outbox = outboxes[OutboxKey(subject: subject, peer: peer)], outbox.mirror else {
            return false
        }
        let charged = outbox.account.charged
        if charged > 0, charged >= environment.mirrorPeerCeiling { return true }
        let process = processCharge ?? environment.outboundBudget.snapshot().processCharged
        processCharge = process
        return process > 0 && process >= environment.mirrorProcessCeiling
    }

    /// What a root lane's watch leaves out, relative to the root: the host's worktree base (the
    /// directory holding its lane directory, `<worktree base>/.lanes`), when it lies under the
    /// root, so the writes of a mirror or a staged standby at a session's final path (B9 W3), or
    /// of a lane under `.lanes/`, never wake the root's capture or overflow its watch into a
    /// rescan. The base is git-excluded, and every worktree in it is watched on its own. Nothing
    /// for any other lane.
    private func rootWatchExclusions(_ subject: LaneSubject, root: String) async -> [String] {
        guard case .projectRoot(let namespace, _) = subject,
            let placed = await environment.delegate.laneCheckoutPath(
                project: namespace, session: SessionID(rawValue: "lane"))
        else { return [] }
        let worktreeBase = URL(fileURLWithPath: placed).deletingLastPathComponent()
            .deletingLastPathComponent()
        let base = URL(fileURLWithPath: root)
        for (inner, outer) in [
            (worktreeBase.standardizedFileURL.path, base.standardizedFileURL.path),
            (worktreeBase.resolvingSymlinksInPath().path, base.resolvingSymlinksInPath().path),
        ] {
            let prefix = outer.hasSuffix("/") ? outer : outer + "/"
            if inner.hasPrefix(prefix), inner.count > prefix.count {
                return [String(inner.dropFirst(prefix.count))]
            }
        }
        return []
    }

    /// The owner ended a mirror: `lanes: mirror of <id> ended by <owner>: <reason>`, once per
    /// change. `sessionGone` and `notDesignated` hold the mirror, tree and cursor, `laneRefusalHold`
    /// (10 min), and pass the group's mirror to its next member while the refusal holds (the
    /// owner's view of the group wins, as for a standby's lane), moved there in place; with every
    /// member turned away it stays held where it is. `overloaded` holds it, tree kept, 60 s,
    /// doubling to 10 min while the owner keeps refusing it.
    private func noteMirrorEnded(
        _ subject: LaneSubject, reason: LaneEndReason, by peer: String
    ) async {
        guard case .session(let id) = subject else { return }
        mirrorEndedSinceAttach.insert(subject)
        let line = "lanes: mirror of \(id.rawValue) ended by \(Self.peerLabel(peer)): \(reason.rawValue)"
        if loggedMirrorEnds[subject] != line {
            loggedMirrorEnds[subject] = line
            await logAfterQueued(line)
        }
        guard let group = followed[subject]?.laneGroup else { return }
        let now = environment.clock.now()
        if reason == .sessionGone || reason == .notDesignated {
            mirrorRefusals[group, default: [:]][id] = now
            mirrorRetryAt[subject] = now.addingTimeInterval(Self.laneRefusalHold)
        } else if reason == .overloaded {
            let strikes = mirrorOverloads[group] ?? 0
            mirrorOverloads[group] = strikes + 1
            mirrorRetryAt[subject] = now.addingTimeInterval(min(
                Self.mirrorOverloadBackoff * Double(1 << min(strikes, 4)), Self.laneRefusalHold))
        }
    }

    /// The owner sent a mirror a frame: a later end logs again, and its back-off starts over.
    private func noteMirrorServed(_ subject: LaneSubject) {
        mirrorEndedSinceAttach.remove(subject)
        loggedMirrorEnds[subject] = nil
        mirrorRetryAt[subject] = nil
        if let group = followed[subject]?.laneGroup { mirrorOverloads[group] = nil }
    }

    // MARK: - Mirror placement, locks and settling (B9 W3)

    /// A mirror the last pass held back for disk or strain, and what the Mesh Viewer names it by.
    private struct WaitingMirror {
        var state: HydrangeaLaneMirrorReport.Entry.State
        var owner: String
        var worktreePath: String?
    }

    /// Mirror state directories set down this run (`setDownMirror`), by name: their removal says
    /// why.
    private var setDownMirrorStates: Set<String> = []

    /// `subject`'s mirror waited this pass for disk or strain (`mirrorStartPaused`): strain when
    /// the pass found one, which the pause asks about before the disk.
    private func noteMirrorWaiting(
        _ subject: LaneSubject, _ wanted: Desired, _ check: MirrorPauseCheck
    ) {
        waitingMirrors[subject] = WaitingMirror(
            state: check.strains?.isEmpty == false ? .waitingForStrain : .waitingForDisk,
            owner: wanted.owner, worktreePath: wanted.laneGroup?.key.worktreePath)
    }

    /// Settled mirroring: stops following a mirror whose every session settled (its stop went
    /// out), leaving its tree, lock and state (`mirrors/<id>`, cursor included) where they are, as
    /// a staged lane is set down. Once a session of its group is live again it is followed from
    /// that state over the same tree (by cursor, or by a reset that rewrites only what differs
    /// when the owner's lane started over), and it goes when the group leaves the ledger or
    /// mirrors go off (`collectMirrors`).
    private func setDownMirror(_ subject: LaneSubject, _ follow: Followed) async {
        followed[subject] = nil
        laneHeads[subject] = nil
        setDownMirrorStates.insert(HydrangeaLaneSessionDirectories.name(ofState: follow.replica.stateRoot))
        stats.mirrorsSetDown += 1
        // A settled one-shot follow ends here, brought up to date once; it is asked for again only
        // when the group's `updatedAt` moves (`addMirrorFollows`).
        if let group = follow.laneGroup { settledOneShots[group] = nil }
        let worktree = follow.laneGroup?.key.worktreePath ?? follow.replica.treeRoot.path
        await environment.log(
            "lanes: set down the mirror of \(Self.describe(subject)): every session of "
                + HydrangeaSessionLaneGroups.basename(worktree) + " settled; its tree stays at "
                + follow.replica.treeRoot.path)
    }

    /// What `removeMirrorTree` did.
    private enum MirrorTreeRemoval: Equatable {
        /// Nothing of the mirror is left at the path: removed, or moved aside whole.
        case removed
        /// The tree stays, its removal asked again once its wait is over: a process works in it,
        /// its local edits could not be set aside, git could not say what it is, or it could not
        /// be removed.
        case kept
        /// The path is no lane any more (a session's worktree, a project's root): left alone.
        case notOurs
    }

    /// A put-off mirror removal: not asked again before `at`; `delay` is the wait that set it.
    private struct MirrorRemovalRetry {
        var at: Date
        var delay: TimeInterval
    }

    /// Removes a mirror's tree, unlocked first and through git (`LaneWorktree.remove`), with its
    /// guards. A tree whose removal was put off asks nothing (no git, no host call) until its wait
    /// is over, unless the path is needed now (`clearing`: an arriving transfer, a resuscitation,
    /// the elected standby). A path that is no lane any more (`isLaneTree`: a session of this
    /// host's runs there, or it is a project's root) is left alone; one git cannot vouch for is
    /// put off. A tree a process works in (`treeInUse`: a shell someone opened there) is not
    /// deleted under it: when the path is needed now it is moved aside whole by a rename, which
    /// keeps the process's directory (`setMirrorTreeAside`), else it is put off. A tree holding
    /// what its lane did not put there (`mirrorTreeDrift` against `baseline`, the mirror's lane
    /// state) is moved aside whole the same way, so no local edit is deleted. A put-off removal
    /// waits `mirrorRemovalRetryFirst`, doubling to `mirrorRemovalRetryMax`, and logs once; its
    /// record is written afresh with `keepingRecord` (for a caller whose state goes), its lane
    /// state with it, so the earlier-run sweep (`collectMirrors`) finds and compares it. A tree
    /// already gone has the registration it left behind cleared, which `git worktree add` would
    /// otherwise refuse.
    private func removeMirrorTree(
        _ tree: URL, session: SessionID, project: UUID, repo: String?, baseline: LaneReplicaState?,
        clearing: Bool = false, keepingRecord: Bool = false
    ) async -> MirrorTreeRemoval {
        let fm = FileManager.default
        let key = tree.standardizedFileURL.path
        if !clearing, let retry = mirrorRemovalRetries[key], environment.clock.now() < retry.at {
            if keepingRecord {
                writeKeptMirrorRecord(key, session: session, project: project, repo: repo, baseline)
            }
            return .kept
        }
        let putOff: (String) async -> MirrorTreeRemoval = { why in
            await self.putOffMirrorRemoval(
                tree, session: session, project: project, repo: repo, baseline: baseline,
                keepingRecord: keepingRecord, why: why)
        }
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): a mirror's folder reached through a link is neither looked into
        // (git, the drift listing) nor moved aside nor removed: left alone, reported, and asked again later.
        let folder = laneFolder(tree, repo: repo)
        if let refusal = folder.refusal {
            await noteFolderLeftAlone(folder, refusal, doing: "the removal", project: project)
            return await putOff("is reached through a link (\(refusal))")
        }
        clearFolderLeftAlone(folder, doing: "the removal")
        guard fm.fileExists(atPath: tree.path) else {
            await removeLaneTree(tree, repo: repo, project: project)
            forgetMirrorRemoval(key)
            return .removed
        }
        mirrorRemovalChecks += 1
        switch await isLaneTree(tree, mirrorOf: session) {
        case .notLane:
            forgetMirrorRemoval(key)
            return .notOurs
        case .unknown:
            return await putOff("could not be told from a chat's worktree (git did not answer)")
        case .lane:
            break
        }
        let inUse = environment.treeInUse(tree)
        if inUse, !clearing { return await putOff("is in use (a process works in it)") }
        let drift = inUse ? [] : Self.mirrorTreeDrift(tree, baseline: baseline)
        if inUse || !drift.isEmpty {
            guard let aside = await setMirrorTreeAside(
                tree, session: session, project: project, repo: repo)
            else {
                return await putOff(
                    inUse ? "is in use (a process works in it)"
                        : "holds local edits that could not be moved aside")
            }
            forgetMirrorRemoval(key)
            let why = inUse
                ? "is in use (a process works in it)"
                : "holds local edits (" + drift.joined(separator: ", ") + ")"
            await environment.log(
                "lanes: the mirror of session \(session.rawValue) at \(tree.path) \(why); moved "
                    + "aside to \(aside.path)")
            return .removed
        }
        guard await removeLaneTree(tree, repo: repo, project: project) else {
            return await putOff("is reached through a link")
        }
        guard !fm.fileExists(atPath: tree.path) else { return await putOff("could not be removed") }
        forgetMirrorRemoval(key)
        return .removed
    }

    /// Puts a mirror tree's removal off (`removeMirrorTree`): its wait doubles from
    /// `mirrorRemovalRetryFirst` to `mirrorRemovalRetryMax`, `lanes: the mirror of session <id>
    /// at <path> <why>; it stays, and its removal is asked again` logs once per tree, and with
    /// `keepingRecord` its record and lane state are written afresh beside the others.
    private func putOffMirrorRemoval(
        _ tree: URL, session: SessionID, project: UUID, repo: String?, baseline: LaneReplicaState?,
        keepingRecord: Bool, why: String
    ) async -> MirrorTreeRemoval {
        let key = tree.standardizedFileURL.path
        let delay = mirrorRemovalRetries[key].map { min($0.delay * 2, Self.mirrorRemovalRetryMax) }
            ?? Self.mirrorRemovalRetryFirst
        mirrorRemovalRetries[key] = MirrorRemovalRetry(
            at: environment.clock.now().addingTimeInterval(delay), delay: delay)
        stats.mirrorRemovalsDeferred += 1
        if keepingRecord {
            writeKeptMirrorRecord(key, session: session, project: project, repo: repo, baseline)
        }
        if loggedMirrorsInUse.insert(key).inserted {
            await environment.log(
                "lanes: the mirror of session \(session.rawValue) at \(tree.path) \(why); it "
                    + "stays, and its removal is asked again")
        }
        return .kept
    }

    /// Writes the record (and lane state) of a mirror tree whose removal was put off, for a
    /// caller whose own state goes or is rewritten, in a kept slot (B9 W4:
    /// `sessions/<id>.kept-<ms>/state`), unless such a kept record names the tree already.
    private func writeKeptMirrorRecord(
        _ treePath: String, session: SessionID, project: UUID, repo: String?,
        _ baseline: LaneReplicaState?
    ) {
        guard !mirrorRecordsOnDisk().contains(where: {
            HydrangeaLaneSessionDirectories.isKept(
                HydrangeaLaneSessionDirectories.name(ofState: $0.state))
                && $0.record.treePath == treePath
        }) else { return }
        let state = sessionDirectories.keptState(session, at: environment.clock.now())
        MirrorRecord(
            sessionID: session.rawValue, projectUUID: project, treePath: treePath, repo: repo
        ).write(state)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let baseline, let data = try? encoder.encode(baseline) {
            try? data.write(to: state.appendingPathComponent("lane.json"), options: .atomic)
        }
    }

    private func forgetMirrorRemoval(_ key: String) {
        mirrorRemovalRetries[key] = nil
        loggedMirrorsInUse.remove(key)
    }

    /// The lane state a mirror's state directory holds (`lane.json`), or nil.
    static func savedLaneState(_ stateRoot: URL) -> LaneReplicaState? {
        guard let data = try? Data(contentsOf: stateRoot.appendingPathComponent("lane.json")) else {
            return nil
        }
        return try? JSONDecoder().decode(LaneReplicaState.self, from: data)
    }

    /// The paths in a mirror's tree its lane did not put there as they are now, the first `limit`
    /// of them (B9 W3): every file and symlink the tree holds (`.git` left out) is compared with
    /// the lane's entries the way a protected replica decides what to back up (`LaneReplica`'s
    /// `backUp`). One the lane never wrote, or only read off the disk (seeded), counts, as does
    /// one whose kind, symlink target or digest differs, one over the size it hashes, anything
    /// that is neither a file, a symlink nor a directory, and a directory it cannot read. With no
    /// state to compare, everything counts. Empty: removing the tree loses nothing of this Mac's.
    static func mirrorTreeDrift(
        _ tree: URL, baseline: LaneReplicaState?, limit: Int = 3
    ) -> [String] {
        let fm = FileManager.default
        let root = tree.standardizedFileURL.path
        guard let walker = fm.enumerator(atPath: root) else { return ["."] }
        let entries = baseline?.entries ?? [:]
        let seeded = Set(baseline?.seededPaths ?? [])
        let files = LiveLaneFileSystem()
        var drift: [String] = []
        while drift.count < limit, let relative = walker.nextObject() as? String {
            let components = relative.split(separator: "/")
            if components.contains(".git") {
                walker.skipDescendants()
                continue
            }
            let full = (root as NSString).appendingPathComponent(relative)
            let kind = walker.fileAttributes?[.type] as? FileAttributeType
            switch kind {
            case .typeDirectory?:
                if !fm.isReadableFile(atPath: full) || !fm.isExecutableFile(atPath: full) {
                    drift.append(relative + "/")
                }
            case .typeSymbolicLink?:
                let target = try? fm.destinationOfSymbolicLink(atPath: full)
                guard let known = entries[relative], !seeded.contains(relative),
                    known.kind == .symlink, let target, known.target == target
                else {
                    drift.append(relative)
                    continue
                }
            case .typeRegular?:
                let size = (walker.fileAttributes?[.size] as? NSNumber)?.uint64Value
                guard let known = entries[relative], !seeded.contains(relative),
                    known.kind == .file, let size, size == known.size,
                    size <= LaneCapturer.defaultMaxFileBytes,
                    (try? LaneBackup.digest(of: full, fileSystem: files)) == known.digest
                else {
                    drift.append(relative)
                    continue
                }
            default:
                drift.append(relative)
            }
        }
        return drift.sorted()
    }

    /// Where a mirror's tree is moved aside whole (`setMirrorTreeAside`): `<worktree base>/.lanes/
    /// .set-aside/`, beside the trees on their volume so the move is a rename; under this node's
    /// directory (`mirror-set-aside/`) when the host places no lanes, where such a tree lives.
    private func mirrorAsideRoot(project: UUID, session: SessionID) async -> URL {
        guard let placed = await environment.delegate.laneCheckoutPath(
            project: project, session: session)
        else { return environment.root.appendingPathComponent("mirror-set-aside", isDirectory: true) }
        return URL(fileURLWithPath: placed).deletingLastPathComponent()
            .appendingPathComponent(Self.mirrorAsideDirectory, isDirectory: true)
    }

    /// Moves a mirror's tree aside whole to `<aside root>/<id>-<ms>` (`mirrorAsideRoot`, else this
    /// node's `mirror-set-aside/`), by a rename only (a copy and a removal would delete the files
    /// under a process after all), and unlinks it from git (`LaneWorktree.unlink`: its
    /// administrative entry, lock and all, only when git keeps it there). Nil when no rename
    /// worked (another volume). What is moved aside is pruned (`pruneMirrorAsides`).
    private func setMirrorTreeAside(
        _ tree: URL, session: SessionID, project: UUID, repo: String?
    ) async -> URL? {
        let name = "\(Self.directoryName(session.rawValue))-"
            + "\(Int(environment.clock.now().timeIntervalSince1970 * 1000))"
        var roots = [await mirrorAsideRoot(project: project, session: session)]
        let fallback = environment.root.appendingPathComponent("mirror-set-aside", isDirectory: true)
        if !roots.contains(where: { $0.standardizedFileURL.path == fallback.standardizedFileURL.path }) {
            roots.append(fallback)
        }
        // H3 (review MF5): the tree's own entry of `repo`'s registry, taken before the rename (its `gitdir` names the tree
        // where it is now); after the rename that same entry, and only it, is pointed at the new place, so `unlink`
        // recognises it as the lane's own. No entry (an agent-written `.git` naming another worktree's), or a failed
        // write: the entry stays registered and locked, `unlink` leaves it, and the next `add` at the old path reports a
        // missing but locked worktree until the lane's removal by its path (`dropStaleEntries`) clears it.
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): the tree and each aside root are folders reached from their anchors
        // with no link followed (the replica's walk); the move is one `renameat` between their descriptors, never a
        // by-path `rename(2)`. A tree reached through a link is not moved (nil: the caller puts its removal off).
        let source = laneFolder(tree, repo: repo)
        guard source.refusal == nil else { return nil }
        let entry = HostGitSDKWorktreeAdmin.laneEntry(lane: tree.path, repository: repo)
        for root in roots {
            let rootFolder = laneFolder(root, repo: repo)
            guard rootFolder.refusal == nil, (try? rootFolder.create()) != nil else { continue }
            var asideName = name
            var suffix = 1
            while let candidate = rootFolder.child(asideName), (try? candidate.kind()) != nil {
                asideName = "\(name)-\(suffix)"
                suffix += 1
            }
            guard let asideFolder = rootFolder.child(asideName), (try? source.move(to: asideFolder)) != nil else {
                continue
            }
            let aside = asideFolder.root
            var repointed = false
            if let entry {
                repointed = HostGitSDKWorktreeAdmin.writeGitdir(
                    commonDirectory: entry.commonDirectory, named: entry.name,
                    pointingAt: aside.appendingPathComponent(".git").standardizedFileURL.path)
            }
            if !repointed, LaneWorktree.isAttached(asideFolder) {
                await environment.log(
                    "lanes: the mirror of session \(session.rawValue) moved aside keeps its git registration "
                        + "(no entry of its own to repoint)")
            }
            await worktrees.unlink(asideFolder, repo: repo)
            stats.mirrorTreesSetAside += 1
            pruneMirrorAsides(root, keeping: asideName, repo: repo)
            return aside
        }
        return nil
    }

    /// Prunes the trees moved aside and the mirror backups (B9 W3, `pruneMirrorAsides`) at most
    /// every `mirrorAsidePruneInterval`: this node's `mirror-set-aside/` and mirror backups
    /// (`sessions/*/backups`), and `.lanes/.set-aside/` beside each project's lanes.
    private func pruneMirrorAsidesIfDue() async {
        let now = environment.clock.now()
        if let last = lastMirrorAsidePrune, last <= now,
            now.timeIntervalSince(last) < Self.mirrorAsidePruneInterval
        {
            return
        }
        lastMirrorAsidePrune = now
        var roots = [environment.root.appendingPathComponent("mirror-set-aside", isDirectory: true)]
        for project in await environment.delegate.convergenceProjects() {
            for namespace in project.namespaces {
                guard let placed = await environment.delegate.laneCheckoutPath(
                    project: namespace, session: SessionID(rawValue: "lane"))
                else { continue }
                let root = URL(fileURLWithPath: placed).deletingLastPathComponent()
                    .appendingPathComponent(Self.mirrorAsideDirectory, isDirectory: true)
                if !roots.contains(where: { $0.standardizedFileURL.path == root.standardizedFileURL.path }) {
                    roots.append(root)
                }
            }
        }
        for root in roots { pruneMirrorAsides(root) }
        // Each mirror's backups (`mirrorOptions`, B9 W4: `sessions/<id>/backups`, and what the
        // migration left under `mirror-backup/`) are pruned as one pool. Those a hold covers
        // (`backups/hold.json`: a returning former owner's uncommitted work, until the user
        // acknowledges it) are left out of it: never pruned, never counted against its bytes.
        let directories = sessionDirectories
        prune(directories.backupCalls().filter { !$0.held }.map(\.call))
        directories.removeEmptyDirectories()
    }

    /// Prunes the trees moved aside under `root`: each older than `mirrorAsideMaxAge` goes, then
    /// the oldest while they hold more than `mirrorAsideMaxBytes` in all; the newest (`keeping`,
    /// when named) always stays.
    ///
    /// h3-sdk-fix-4-p1 (lane review 2, S1-A): `root` sits beside the lanes (`.lanes/.set-aside`): it is listed and its
    /// items removed through the descriptors of the replica's walk (`LaneFolder`); a root reached through a link is
    /// left alone (an item of a folder a link points at was never this node's). A name that is not UTF-8 is not one
    /// this node made, and is left.
    private func pruneMirrorAsides(_ root: URL, keeping newest: String? = nil, repo: String? = nil) {
        let folder = laneFolder(root, repo: repo)
        guard folder.refusal == nil, let names = try? folder.entryNames() else { return }
        var byURL: [String: [UInt8]] = [:]
        var items: [URL] = []
        for bytes in names {
            guard let name = HydrangeaPathBytes.string(bytes) else { continue }
            let item = root.appendingPathComponent(name, isDirectory: true)
            byURL[item.path] = bytes
            items.append(item)
        }
        prune(items, keeping: newest) { item in
            guard let bytes = byURL[item.path] else { return }
            try? folder.removeEntry(bytes: bytes)
        }
    }

    /// `pruneMirrorAsides` over `items`, each dated by the milliseconds in its name (`<id>-<ms>`
    /// for a tree moved aside, `<ms>-<op>-<uuid>` for a backup: the last part that is a run of
    /// at least 12 digits), else by its modification date.
    private func prune(
        _ items: [URL], keeping newest: String? = nil,
        removing remove: (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }
    ) {
        guard !items.isEmpty else { return }
        let now = environment.clock.now()
        func stamp(_ item: URL) -> Date {
            let parts = item.lastPathComponent.split(separator: "-")
            for part in parts.reversed() where part.count >= 12 && part.allSatisfy(\.isASCII) {
                if let ms = Int64(part) { return Date(timeIntervalSince1970: Double(ms) / 1000) }
            }
            let attributes = try? FileManager.default.attributesOfItem(atPath: item.path)
            return (attributes?[.modificationDate] as? Date) ?? now
        }
        let dated = items.map { ($0, stamp($0)) }.sorted { $0.1 > $1.1 }
        var total: Int64 = 0
        for (index, (item, at)) in dated.enumerated() {
            let isNewest = newest.map { item.lastPathComponent == $0 } ?? (index == 0)
            if !isNewest, now.timeIntervalSince(at) > Self.mirrorAsideMaxAge {
                remove(item)
                continue
            }
            total += Self.directoryBytes(item)
            if !isNewest, total > Self.mirrorAsideMaxBytes { remove(item) }
        }
    }

    /// The bytes of the files under `url` (or of the file itself), symlinks not followed.
    static func directoryBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else {
            return ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        guard let walker = fm.enumerator(atPath: url.path) else { return 0 }
        while walker.nextObject() != nil {
            guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            total += (walker.fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    /// Locks a followed mirror's worktree (`git worktree lock`), its reason naming the session
    /// and its owner (`mirrorLockReason`), so `git worktree list` says what it is and a prune
    /// leaves it alone. A lock git refused is asked for again no sooner than `mirrorLockRetry`.
    /// A lane let go while git ran gives its lock back unless a mirror still keeps that tree, so
    /// nothing locked is left behind at the path.
    private func lockMirror(_ subject: LaneSubject, _ lane: URL, repo: String) async {
        guard case .session(let id) = subject, let follow = followed[subject],
            follow.role == .mirror, !LaneWorktree.isLocked(lane)
        else { return }
        let now = environment.clock.now()
        if let retry = mirrorLockRetryAt[subject], now < retry { return }
        let replica = follow.replica
        let locked = await worktrees.lock(
            lane, repo: repo, reason: Self.mirrorLockReason(id, owner: follow.owner))
        mirrorLockRetryAt[subject] = locked ? nil : now.addingTimeInterval(Self.mirrorLockRetry)
        if let current = followed[subject], current.replica === replica { return }
        if !FileManager.default.fileExists(atPath: lane.path) {
            await removeLaneTree(lane, repo: repo, project: follow.projectUUID)
        } else if !mirrorKeepsTree(lane) {
            await worktrees.unlock(lane, repo: repo)
        }
    }

    /// B9 W3: every mirror tree this host keeps stays locked. A followed mirror (held, waiting
    /// or with its owner away included, which no attach pass reaches) or a set-down one whose
    /// lock was taken off by hand is locked again, no sooner than `mirrorLockRetry` after git
    /// refused. While the locks are in place this reads two small files per mirror, no git.
    private func relockMirrors() async {
        for (subject, follow) in followed where follow.role == .mirror {
            let lane = follow.replica.treeRoot
            guard let repo = follow.repo, LaneWorktree.isAttached(lane), !LaneWorktree.isLocked(lane),
                attachingWorktrees.insert(subject).inserted
            else { continue }
            await lockMirror(subject, lane, repo: repo)
            attachingWorktrees.remove(subject)
        }
        let now = environment.clock.now()
        for (group, subject) in settledMirrors where followed[subject] == nil {
            guard case .session(let id) = subject, let record = MirrorRecord.read(mirrorStateRoot(id)),
                let repo = record.repo
            else { continue }
            let tree = URL(fileURLWithPath: record.treePath)
            guard LaneWorktree.isAttached(tree), !LaneWorktree.isLocked(tree) else { continue }
            if let retry = mirrorLockRetryAt[subject], now < retry { continue }
            let locked = await worktrees.lock(
                tree, repo: repo, reason: Self.mirrorLockReason(id, owner: group.ownerDeviceID))
            mirrorLockRetryAt[subject] = locked ? nil : now.addingTimeInterval(Self.mirrorLockRetry)
        }
    }

    /// What every mirror's `git worktree lock` reason starts with (`mirrorLockReason`).
    static let mirrorLockPrefix = "nucleic mirror "

    /// What a mirror's `git worktree lock` says, as `git worktree list` shows it.
    static func mirrorLockReason(_ session: SessionID, owner: String) -> String {
        mirrorLockPrefix + "\(session.rawValue) of \(peerLabel(owner))'s session: read-only; local "
            + "edits are backed up, then overwritten"
    }

    /// The session a mirror's lock on `tree` names (`mirrorLockReason`), or nil.
    static func mirrorSession(lockedAt tree: URL) -> SessionID? {
        guard let reason = LaneWorktree.lockReason(tree), reason.hasPrefix(mirrorLockPrefix),
            let id = reason.dropFirst(mirrorLockPrefix.count).split(separator: " ").first
        else { return nil }
        return SessionID(rawValue: String(id))
    }

    /// Whether an attached lane's HEAD may be on a branch: its administrative `HEAD` names a ref
    /// (`ref: refs/heads/…`) rather than a commit, or cannot be read. A file read; no git runs.
    static func headIsOnBranch(_ lane: URL) -> Bool {
        guard let admin = LaneWorktree.adminDirectory(of: lane),
            let text = try? String(contentsOf: admin.appendingPathComponent("HEAD"), encoding: .utf8)
        else { return true }
        return text.hasPrefix("ref:")
    }

    /// Trees whose mirror found its HEAD on a branch, each logged once.
    private var loggedMirrorsOnBranch: Set<String> = []

    /// `lanes: the mirror of session <id> at <path> is on a branch; its HEAD is left where it is`,
    /// once per tree.
    private func noteMirrorOnBranch(_ subject: LaneSubject, _ lane: URL) async {
        guard loggedMirrorsOnBranch.insert(lane.standardizedFileURL.path).inserted else { return }
        await environment.log(
            "lanes: the mirror of \(Self.describe(subject)) at \(lane.path) is on a branch "
                + "(checked out there by hand?); its HEAD is left where it is")
    }

    /// Whether a mirror keeps `tree`: one followed here, set down, or left by an earlier run.
    private func mirrorKeepsTree(_ tree: URL) -> Bool {
        let path = tree.standardizedFileURL.path
        return followed.values.contains {
            $0.role == .mirror && $0.replica.treeRoot.standardizedFileURL.path == path
        } || mirrorRecordsOnDisk().contains { $0.record.treePath == path }
    }

    /// The mirror records on disk no lane followed here holds (set down, an earlier run's, a kept
    /// tree's), with their state directories.
    private func mirrorRecordsOnDisk() -> [(state: URL, record: MirrorRecord)] {
        let held = Set(followed.values.map { $0.replica.stateRoot.standardizedFileURL.path })
        var found: [(state: URL, record: MirrorRecord)] = []
        for (_, state) in sessionDirectories.states(.mirror) {
            guard !held.contains(state.standardizedFileURL.path),
                let record = MirrorRecord.read(state)
            else { continue }
            found.append((state, record))
        }
        return found
    }

    /// An arriving transfer or a resuscitation needs `path`, where a mirror lives (followed, set
    /// down, or an earlier run's): the mirror stops following and its tree goes, unlocked, or is
    /// moved aside whole while a process works in it or it holds local edits
    /// (`removeMirrorTree`), its state with it. Its group is not mirrored again for
    /// `laneRefusalHold`: the arrival's own worktree takes the path. True, counted and logged
    /// (`made way`), only when the tree left the path; false when no mirror is there, or its tree
    /// stays (its removal put off, or the tree there is no lane's).
    private func yieldMirror(at path: String) async -> Bool {
        for (subject, follow) in followed
        where follow.role == .mirror && follow.replica.treeRoot.standardizedFileURL.path == path {
            guard case .session(let session) = subject else { continue }
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: .mirror, stop: true), follow.owner)
            followed[subject] = nil
            laneHeads[subject] = nil
            mirrorsYielded[session] = environment.clock.now()
            let removal = await removeMirrorTree(
                follow.replica.treeRoot, session: session, project: follow.projectUUID,
                repo: follow.repo, baseline: follow.replica.state, clearing: true)
            // Put off, the state stays as the tree's record, for the earlier-run sweep.
            guard removal != .kept else { return false }
            try? FileManager.default.removeItem(at: follow.replica.stateRoot)
            guard removal == .removed else { return false }
            stats.stagedLanesYielded += 1
            await environment.log("lanes: the mirror of \(Self.describe(subject)) made way at \(path)")
            return true
        }
        for (state, record) in mirrorRecordsOnDisk() where record.treePath == path {
            let session = SessionID(rawValue: record.sessionID)
            mirrorsYielded[session] = environment.clock.now()
            let removal = await removeMirrorTree(
                URL(fileURLWithPath: record.treePath), session: session,
                project: record.projectUUID, repo: record.repo,
                baseline: Self.savedLaneState(state), clearing: true)
            guard removal != .kept else { return false }
            try? FileManager.default.removeItem(at: state)
            guard removal == .removed else { return false }
            stats.stagedLanesYielded += 1
            await environment.log("lanes: session \(record.sessionID)'s mirror made way at \(path)")
            return true
        }
        return false
    }

    /// The session whose lane this host keeps at `path`: a staged standby's tree (followed, set
    /// down, or named by an earlier run's record) or a mirror's (followed, set down, or left by an
    /// earlier run), or nil for any other path. What the app's sweepers ask before they reclaim,
    /// clean or discard a worktree: none of these is a session's own worktree, and the node
    /// removes them itself. A promoted lane is its session's worktree, and answers nil; so does a
    /// record that outlived its lane (`isLaneTree`: the path is a session's worktree since). A
    /// tree git cannot vouch for answers its record's session (the sweepers leave it alone), and
    /// so does a tree a mirror's lock names that no record does (`mirrorSession(lockedAt:)`).
    func stagedTreeOwner(_ path: String) async -> SessionID? {
        let target = Self.canonicalTreePath(path)
        func at(_ url: URL) -> Bool { Self.canonicalTreePath(url.path) == target }
        for (subject, follow) in followed where !follow.promoted {
            guard case .session(let id) = subject, follow.staging != nil || follow.role == .mirror,
                at(follow.replica.treeRoot)
            else { continue }
            return id
        }
        if let lane = setDownStaged.first(where: { at($0.value.tree) }) { return lane.key }
        let mirrors = mirrorRecordsOnDisk().map {
            (SessionID(rawValue: $0.record.sessionID), URL(fileURLWithPath: $0.record.treePath), true)
        }
        var staged: [(SessionID, URL, Bool)] = []
        let held = Set(followed.values.map { $0.replica.stateRoot.standardizedFileURL.path })
        for (_, state) in sessionDirectories.states(.standby) {
            guard !held.contains(state.standardizedFileURL.path),
                let record = StagingRecord.read(state)
            else { continue }
            staged.append((
                HydrangeaLaneSessionDirectories.session(atState: state),
                URL(fileURLWithPath: record.treePath), false))
        }
        for (id, tree, mirror) in mirrors + staged where at(tree) {
            guard await isLaneTree(tree, mirrorOf: mirror ? id : nil) != .notLane else { continue }
            return id
        }
        return Self.mirrorSession(lockedAt: URL(fileURLWithPath: path))
    }

    /// The session a staged lane's state directory belongs to: its lane state's subject, else its
    /// name (`directoryName`, which keeps a plain ID as it is).
    static func stagedSession(_ state: URL) -> SessionID {
        if case .session(let id)? = savedLaneState(state)?.subject { return id }
        return SessionID(rawValue: state.lastPathComponent)
    }

    /// Whether the follow loop runs (`start`, until `stop`).
    var isStarted: Bool { loopTask != nil }

    /// `stagedTreeOwner` from the disk alone, for a node whose lanes do not run (B9 W3): the
    /// mirror and staged records under `root` (`<durabilityStoreRoot>/convergence`) naming `path`,
    /// else a mirror's lock on the tree there (`mirrorSession(lockedAt:)`). No git runs and no
    /// host call is made, so a record that outlived its lane still answers: a sweeper leaves the
    /// path alone until the lanes run and say otherwise.
    static func recordedTreeOwner(_ path: String, root: URL) -> SessionID? {
        let target = canonicalTreePath(path)
        // B9 W4: the per-session directories, and the layout before them that the migration (at
        // the lanes' start) has not moved yet.
        let directories = HydrangeaLaneSessionDirectories(root: root)
        for (_, state) in directories.states(.mirror, includingLegacy: true) {
            guard let record = MirrorRecord.read(state),
                canonicalTreePath(record.treePath) == target
            else { continue }
            return SessionID(rawValue: record.sessionID)
        }
        for (_, state) in directories.states(.standby, includingLegacy: true) {
            guard let record = StagingRecord.read(state),
                canonicalTreePath(record.treePath) == target
            else { continue }
            return HydrangeaLaneSessionDirectories.session(atState: state)
        }
        return mirrorSession(lockedAt: URL(fileURLWithPath: path))
    }

    /// The mirrors this host follows (following, held, set down, waiting) and serves, with its
    /// lane counts, for the Mesh Viewer. Read-only: no git runs.
    func mirrorReport() -> HydrangeaLaneMirrorReport {
        typealias Entry = HydrangeaLaneMirrorReport.Entry
        let now = environment.clock.now()
        var counts = HydrangeaLaneCounts()
        var following: [Entry] = []
        for (subject, follow) in followed {
            switch subject {
            case .projectRoot: counts.root += 1
            case .lease: counts.writeBack += 1
            case .session(let id):
                switch follow.role {
                case .mirror:
                    let tree = follow.replica.treeRoot
                    let held = heldMirrors.contains(subject)
                        || mirrorRetryAt[subject].map { now < $0 } == true
                    let state: Entry.State = held ? .held : waitingMirrors[subject]?.state ?? .following
                    counts.mirrors += 1
                    if isAtFinalPath(tree) { counts.mirrorsAtFinalPath += 1 }
                    if state == .held { counts.mirrorsHeld += 1 }
                    if waitingMirrors[subject] != nil { counts.mirrorsWaiting += 1 }
                    following.append(Entry(
                        sessionID: id,
                        worktree: HydrangeaSessionLaneGroups.basename(
                            follow.laneGroup?.key.worktreePath ?? tree.path),
                        peerDeviceID: follow.owner, state: state, atFinalPath: isAtFinalPath(tree),
                        // B9 W4 T5: today's path helper (the replica's tree root); T1's unified
                        // resolver replaces this call.
                        locked: LaneWorktree.isLocked(tree), treePath: tree.path))
                case .lease:
                    counts.lease += 1
                default:
                    counts.standby += 1
                    if follow.staging != nil { counts.staged += 1 }
                }
            }
        }
        counts.setDownStaged = setDownStaged.count
        for (subject, waiting) in waitingMirrors where followed[subject] == nil {
            guard case .session(let id) = subject else { continue }
            counts.mirrorsWaiting += 1
            following.append(Entry(
                sessionID: id,
                worktree: HydrangeaSessionLaneGroups.basename(waiting.worktreePath ?? id.rawValue),
                peerDeviceID: waiting.owner, state: waiting.state, atFinalPath: false, locked: false))
        }
        let records = mirrorRecordsOnDisk()
        for (group, subject) in settledMirrors where followed[subject] == nil {
            guard case .session(let id) = subject else { continue }
            let tree = records.first { $0.record.sessionID == id.rawValue }
                .map { URL(fileURLWithPath: $0.record.treePath) }
            counts.mirrorsSetDown += 1
            following.append(Entry(
                sessionID: id, worktree: HydrangeaSessionLaneGroups.basename(group.key.worktreePath),
                peerDeviceID: group.ownerDeviceID, state: .setDown,
                atFinalPath: tree.map(isAtFinalPath) ?? false,
                locked: tree.map(LaneWorktree.isLocked) ?? false, treePath: tree?.path))
        }
        var serving: [Entry] = []
        counts.served = served.count
        for (subject, stream) in served {
            guard case .session(let id) = subject else { continue }
            for follower in stream.publisher.followers.values where follower.role == .mirror {
                let parked = outboxes[OutboxKey(subject: subject, peer: follower.peer)]?.parked == true
                counts.mirrorFollowers += 1
                if parked { counts.mirrorFollowersParked += 1 }
                serving.append(Entry(
                    sessionID: id, worktree: HydrangeaSessionLaneGroups.basename(stream.path),
                    peerDeviceID: follower.peer, state: parked ? .parked : .serving,
                    atFinalPath: false, locked: false))
            }
        }
        func ordered(_ entries: [Entry]) -> [Entry] {
            entries.sorted { ($0.peerDeviceID, $0.sessionID.rawValue) < ($1.peerDeviceID, $1.sessionID.rawValue) }
        }
        return HydrangeaLaneMirrorReport(
            switchOn: mirrorSwitch, followed: ordered(following), served: ordered(serving),
            counts: counts)
    }

    /// The lanes this host follows and serves, by role, mirrors included (`mirrorReport`).
    func laneCounts() -> HydrangeaLaneCounts { mirrorReport().counts }

    /// Whether a mirror's tree is at its final path: neither under the host's lane directory
    /// (`.lanes/`) nor under this node's own directory.
    private func isAtFinalPath(_ tree: URL) -> Bool {
        let path = tree.standardizedFileURL.path
        let root = environment.root.standardizedFileURL.path
        return tree.standardizedFileURL.deletingLastPathComponent().lastPathComponent
            != HydrangeaLanePlacement.directory
            && path != root && !path.hasPrefix(root + "/")
    }

    /// Whether a process has its working directory in `tree` or below it, read with no lsof and
    /// nothing spawned: `/proc/<pid>/cwd` on Linux, `proc_pidinfo` on a Mac, over every user's
    /// processes this one may read. This process is not counted, nor a git it runs (a lane's
    /// attach or HEAD move works in the lane). Another user's process it may not read is not
    /// seen: a tree holding anything its lane did not put there is moved aside, never deleted
    /// (`mirrorTreeDrift`). When the table cannot be read, one of this user's own live processes
    /// cannot be, or it lists more than `maxProcessScan`, the answer is unknown, and so yes: the
    /// tree is kept.
    static func processWorkingDirectoryInside(_ tree: URL) -> Bool {
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let root = realpath(tree.path, &resolved).map { String(cString: $0) }
            ?? tree.standardizedFileURL.path
        guard root != "/" else { return false }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard let directories = processWorkingDirectories() else { return true }
        return directories.contains { $0 == root || $0.hasPrefix(prefix) }
    }

    /// The most processes the probe reads before it gives up (an unknown answer): far past any
    /// host's usual table, so the probe stays bounded.
    static let maxProcessScan = 32_768

    #if os(Linux)
    /// Every readable process's working directory but this one's and its own git children's; nil
    /// when the answer is unknown (`processWorkingDirectoryInside`).
    private static func processWorkingDirectories() -> [String]? {
        let me = getpid()
        let user = geteuid()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else {
            return nil
        }
        var found: [String] = []
        var scanned = 0
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        for entry in entries {
            guard let pid = Int32(entry), pid != me else { continue }
            scanned += 1
            guard scanned <= maxProcessScan else { return nil }
            let length = readlink("/proc/\(entry)/cwd", &buffer, buffer.count - 1)
            guard length > 0 else {
                // Gone meanwhile or a zombie (`ENOENT`), or another user's it may not read: not
                // seen. One of this user's that cannot be read leaves the answer unknown.
                let failure = errno
                if failure == ENOENT || failure == ESRCH { continue }
                var owner = stat()
                if stat("/proc/\(entry)", &owner) == 0, owner.st_uid == user { return nil }
                continue
            }
            buffer[length] = 0
            let cwd = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            // `stat`: the name in parentheses (it may hold spaces), then the state, then the ppid.
            if let stat = try? String(contentsOfFile: "/proc/\(entry)/stat", encoding: .utf8),
                let open = stat.firstIndex(of: "("), let close = stat.lastIndex(of: ")"), open < close
            {
                let name = stat[stat.index(after: open)..<close]
                let fields = stat[stat.index(after: close)...]
                    .split(separator: " ", omittingEmptySubsequences: true)
                if name == "git", fields.count >= 2, Int32(fields[1]) == me { continue }
            }
            found.append(cwd)
        }
        return found
    }
    #elseif canImport(Darwin)
    /// Every readable process's working directory but this one's and its own git children's; nil
    /// when the answer is unknown (`processWorkingDirectoryInside`).
    private static func processWorkingDirectories() -> [String]? {
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytes > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 16)
        let filled = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return nil }
        let listed = Int(filled) / MemoryLayout<pid_t>.stride
        guard listed <= maxProcessScan else { return nil }
        let me = getpid()
        let user = geteuid()
        var found: [String] = []
        for pid in pids.prefix(listed) where pid > 0 && pid != me {
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            let described = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize
            var paths = proc_vnodepathinfo()
            let pathsSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, pathsSize) == pathsSize else {
                // Gone meanwhile, a zombie (status 5, `SZOMB`), or another user's it may not
                // read: not seen. One of this user's live ones that cannot be read leaves the
                // answer unknown.
                if described, info.pbi_uid == user, info.pbi_status != 5 { return nil }
                continue
            }
            var directory = paths.pvi_cdir.vip_path
            let cwd = withUnsafeBytes(of: &directory) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard !cwd.isEmpty else { continue }
            if described, info.pbi_ppid == UInt32(bitPattern: me) {
                var command = info.pbi_comm
                let name = withUnsafeBytes(of: &command) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                if name == "git" { continue }
            }
            found.append(cwd)
        }
        return found
    }
    #else
    private static func processWorkingDirectories() -> [String]? { [] }
    #endif

    // MARK: - Mirror disk and strain pause (B9 W2)

    /// No new mirror under max(10 GiB, 5 %) free on the volume holding the worktree base (B9
    /// §3.6), well above the standby election's strain rule (`HostDiskProbe`, max(2 GiB, 1 %)):
    /// mirrors give way long before the host is strained.
    static let mirrorDiskFloor: Int64 = 10 * 1024 * 1024 * 1024
    static let mirrorDiskFloorPercent: Int64 = 5
    /// What one mirror's start is taken to write until its volume is probed again: a session's
    /// tree (about 90 MiB in §3.6's measure) and a git fill's batch file (32 MiB). The shared
    /// chunk cache (≤ 1 GiB) is the floor's to cover.
    static let mirrorStartEstimate: Int64 = 128 * 1024 * 1024
    /// How long a volume's probe stands: reading a Mac's volume for important use is not free,
    /// and a mirror waiting for space asks every pass.
    static let volumeProbeLifetime: TimeInterval = 30

    /// One directory's probe: the capacity read and when, and the mirrors started against it
    /// since, each taken off its free space at `mirrorStartEstimate`.
    private struct VolumeProbe {
        var free: Int64?
        var total: Int64?
        var at: Date
        var started = 0
    }

    /// The probes of the last `volumeProbeLifetime`, by the directory probed.
    private var volumeProbes: [String: VolumeProbe] = [:]

    /// What one follow pass found of the pause: this host's strains (read once), and the first
    /// reason a new mirror waited: the state it names (`key`, no figures) and its log line.
    private struct MirrorPauseCheck {
        var strains: [HydrangeaHostStrain]?
        var reason: (key: String, line: String)?
        var checked = false
    }

    /// The state last logged (`lanes: new mirrors wait: …`); nil once new mirrors may start.
    private var mirrorPauseLogged: String?

    /// Whether a new mirror with its tree at `tree` waits (B9 §3.6): this host shows a strain the
    /// standby election counts (Low Power Mode, serious or critical heat, a critically low data
    /// disk), or the volume holding the tree has under `mirrorDiskFloor` free once the mirrors
    /// started since it was probed are taken off. One that may start is taken off in turn. A
    /// mirror already followed carries on, its tree kept.
    private func mirrorStartPaused(_ tree: URL, _ check: inout MirrorPauseCheck) async -> Bool {
        check.checked = true
        if check.strains == nil {
            check.strains = await environment.hostStrains().filter {
                HydrangeaHostStrain.known.contains($0)
            }
        }
        var reason: (key: String, line: String)?
        if let strains = check.strains, !strains.isEmpty {
            let named = Set(strains).map(\.rawValue).sorted().joined(separator: ", ")
            reason = ("strain (\(named))", "strain (\(named))")
        } else {
            let volume = tree.deletingLastPathComponent().standardizedFileURL.path
            let now = environment.clock.now()
            var probe: VolumeProbe
            if let known = volumeProbes[volume], known.at <= now,
                now.timeIntervalSince(known.at) < Self.volumeProbeLifetime
            {
                probe = known
            } else {
                let capacity = environment.volumeCapacity(volume)
                probe = VolumeProbe(free: capacity.free, total: capacity.total, at: now)
            }
            let free = probe.free.map { $0 - Int64(probe.started) * Self.mirrorStartEstimate }
            if let line = Self.volumeStrain((free, probe.total), path: volume) {
                reason = ("disk (\(volume))", line)
            } else {
                probe.started += 1
            }
            volumeProbes[volume] = probe
        }
        guard let reason else { return false }
        if check.reason == nil { check.reason = reason }
        stats.mirrorStartsPaused += 1
        return true
    }

    /// Logs the pause once per change of state: `lanes: new mirrors wait: <reason>` (with the
    /// figures then), then `lanes: new mirrors may start again`. A pass that started no mirror
    /// changes nothing. Probes past their lifetime go.
    private func noteMirrorPause(_ check: MirrorPauseCheck) async {
        let now = environment.clock.now()
        volumeProbes = volumeProbes.filter {
            $0.value.at <= now && now.timeIntervalSince($0.value.at) < Self.volumeProbeLifetime
        }
        // B9 W3: while new mirrors wait for disk, the set-down ones go first (`addMirrorFollows`).
        if check.checked { mirrorDiskLow = check.reason?.key.hasPrefix("disk") == true }
        guard check.checked, check.reason?.key != mirrorPauseLogged else { return }
        mirrorPauseLogged = check.reason?.key
        await logAfterQueued(
            check.reason.map { "lanes: new mirrors wait: \($0.line)" }
                ?? "lanes: new mirrors may start again")
    }

    /// Why the volume holding `path` takes no new mirror with `capacity` free (`mirrorDiskFloor`),
    /// or nil. Capacity it cannot read is no strain: missing information must not stop mirrors.
    static func volumeStrain(_ capacity: (free: Int64?, total: Int64?), path: String) -> String? {
        guard let free = capacity.free else { return nil }
        var floor = mirrorDiskFloor
        if let total = capacity.total, total > 0 {
            floor = max(floor, total / 100 * mirrorDiskFloorPercent)
        }
        guard free < floor else { return nil }
        return "disk (\(path): \(gibibytes(free)) free, under \(gibibytes(floor)))"
    }

    private static func gibibytes(_ bytes: Int64) -> String {
        String(format: "%.2f GiB", Double(bytes) / Double(1 << 30))
    }

    /// The free and total bytes of the volume holding `path`, or its nearest existing ancestor (a
    /// mirror's tree may not exist yet), read as `HostDiskProbe.capacity` reads them: on a Mac,
    /// what is available for important use, purgeable space included.
    static func volumeCapacity(_ path: String) -> (free: Int64?, total: Int64?) {
        var probe = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        #if canImport(Darwin)
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ]) else { return (nil, nil) }
        return (
            values.volumeAvailableCapacityForImportantUsage,
            values.volumeTotalCapacity.map(Int64.init))
        #else
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: probe.path)
        else { return (nil, nil) }
        return (
            (attributes[.systemFreeSize] as? NSNumber)?.int64Value,
            (attributes[.systemSize] as? NSNumber)?.int64Value)
        #endif
    }

    /// The order a follow pass attaches in: session and lease lanes (0), then root and
    /// write-back lanes (1), then mirrors (2), which so ask an owner for its first-reset slots
    /// after the others.
    private static func attachRank(_ subject: LaneSubject, _ wanted: Desired) -> Int {
        if wanted.role == .mirror { return 2 }
        return isSession(subject) ? 0 : 1
    }

    /// The role this host follows `subject` in, if it does. Read by tests.
    func followedRole(_ subject: LaneSubject) -> LaneFollowRole? { followed[subject]?.role }

    // MARK: - Staging at the final path (B6 slice 2)

    /// What a staged lane's state directory records beside `lane.json`: the tree it is the state
    /// of, and that tree's workspace generation.
    private struct StagingRecord: Codable, Equatable {
        var treePath: String
        var workspaceGeneration: UInt64

        /// Nil unless the directory is a staged standby's (B9 W4: its role marker, else this
        /// record alone): a session's one directory holding a mirror is never read as staged.
        static func read(_ stateRoot: URL) -> StagingRecord? {
            guard HydrangeaLaneSessionDirectories.role(atState: stateRoot) == .standby,
                let data = try? Data(contentsOf: stateRoot.appendingPathComponent(
                    HydrangeaLaneSessionDirectories.stagingRecordFile))
            else { return nil }
            return try? JSONDecoder().decode(StagingRecord.self, from: data)
        }

        /// The record, then the role marker, so the directory reads as a standby's from here on.
        func write(_ stateRoot: URL) {
            try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(self) else { return }
            try? data.write(
                to: stateRoot.appendingPathComponent(HydrangeaLaneSessionDirectories.stagingRecordFile),
                options: .atomic)
            HydrangeaLaneSessionDirectories.writeRole(.standby, atState: stateRoot)
        }
    }

    /// A staged lane's state: the session's one directory (B9 W4, `sessions/<id>/state`, marked
    /// `standby` while a staged lane holds it, which a mirror of the session would share), apart
    /// from unstaged lanes' (`lanes/`), so the two never read each other's cursor against the
    /// wrong tree.
    private func stagedStateRoot(_ session: SessionID) -> URL {
        sessionDirectories.state(session)
    }

    /// Where a staged lane sets the lane's version of a path aside when it keeps the local one.
    /// Outside the lane's state: a set-aside copy outlives the lane.
    private func stagedParkRoot(_ session: SessionID) -> URL {
        environment.root.appendingPathComponent("standby-parked", isDirectory: true)
            .appendingPathComponent(Self.directoryName(session.rawValue), isDirectory: true)
    }

    /// An elected standby's lane at the session's final path (the host's `standbyStaging`), so a
    /// warm backend can attach before promotion and promotion moves nothing. The replica adopts
    /// (`parkRoot`) against its common-ancestor baseline: what it last applied there, never a
    /// reading of the tree. A local version that is neither is kept and the lane's set aside.
    /// Nil, and the lane follows unstaged, when this host was not elected (the "Standby Mac"
    /// fallback never stages), the host stages nothing, the session's staged lane made way for a
    /// transfer at this generation, or something that is not this lane holds the path.
    private func stagedReplica(
        _ session: SessionID, _ wanted: Desired
    ) async -> (replica: LaneReplica, staging: HydrangeaStandbyStaging, generation: UInt64)? {
        guard wanted.role == .standby, wanted.elected else { return nil }
        if let yielded = stagingYielded[session] {
            guard yielded != wanted.ownerGeneration else { return nil }
            stagingYielded[session] = nil
        }
        guard let staging = await environment.delegate.standbyStaging(
            project: wanted.projectUUID, session: session, branch: wanted.branch)
        else { return nil }
        let fm = FileManager.default
        let tree = URL(fileURLWithPath: staging.worktreePath).standardizedFileURL
        // B9 W4: the session's one directory; a mirror's state there makes way first (to a kept
        // slot, which the mirror sweep collects, or which the final-path check below removes
        // with its tree when that tree is here).
        let stateRoot = claimSessionState(session, for: .standby)
        // A set-down staged lane whose state made way for a mirror of the session (moved to a
        // kept slot by `claimSessionState`) comes back to the session's directory, so it reopens
        // over its own tree at the final path rather than finding that path taken.
        if let down = setDownStaged[session],
            down.stateRoot.standardizedFileURL.path != stateRoot.standardizedFileURL.path,
            fm.fileExists(atPath: down.stateRoot.path),
            !fm.fileExists(atPath: stateRoot.appendingPathComponent("lane.json").path)
        {
            try? fm.removeItem(at: stateRoot)
            try? fm.createDirectory(
                at: stateRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.moveItem(at: down.stateRoot, to: stateRoot)) != nil {
                let slot = down.stateRoot.deletingLastPathComponent()
                if HydrangeaLaneSessionDirectories.isKept(slot.lastPathComponent),
                    (try? fm.contentsOfDirectory(atPath: slot.path))?.isEmpty == true
                {
                    try? fm.removeItem(at: slot)
                }
                setDownStaged[session]?.stateRoot = stateRoot
            }
        }
        var record = StagingRecord.read(stateRoot)
        var generation = record?.workspaceGeneration ?? 0
        if let held = record, held.treePath != tree.path {
            // Staged elsewhere before (the host moved its worktrees): that lane goes, set aside
            // if it kept a local version, and this one starts over.
            await removeStagedTree(session, SetDownLane(
                tree: URL(fileURLWithPath: held.treePath), stateRoot: stateRoot, repo: wanted.repo))
            record = nil
        }
        var treeThere = fm.fileExists(atPath: tree.path)
        if treeThere, record != nil {
            switch await isLaneTree(tree) {
            case .notLane:
                // The record outlived its lane: the path is a chat's worktree now (a resuscitation
                // rebuilt it, or an earlier run promoted the lane there). Only the record goes.
                try? fm.removeItem(at: stateRoot)
                record = nil
            case .unknown:
                // B9 W3: git could not say what is there: nothing is adopted into, and the record
                // stays for the next time the lane opens.
                await environment.log(
                    "lanes: session \(session.rawValue)'s final path \(tree.path) could not be "
                        + "checked (git did not answer); following it unstaged")
                return nil
            case .lane:
                break
            }
        }
        if treeThere, record == nil, !isFollowedTree(tree),
            let mirror = mirrorRecordsOnDisk().first(where: { $0.record.treePath == tree.path })
        {
            // B9 W3: a mirror's tree there (set down, or an earlier run's) makes way for the
            // elected standby, the one promotable copy, which stages there afresh.
            if await removeMirrorTree(
                tree, session: SessionID(rawValue: mirror.record.sessionID),
                project: mirror.record.projectUUID, repo: mirror.record.repo,
                baseline: Self.savedLaneState(mirror.state), clearing: true)
                == .removed
            {
                try? fm.removeItem(at: mirror.state)
                await environment.log(
                    "lanes: the mirror at session \(session.rawValue)'s final path made way for "
                        + "its staged lane")
            }
            treeThere = fm.fileExists(atPath: tree.path)
        }
        if treeThere, record == nil {
            // Not this lane's: a chat of this host's, an arrival, a leftover. Never adopted into.
            await environment.log(
                "lanes: session \(session.rawValue)'s final path \(tree.path) is taken; "
                    + "following it unstaged")
            return nil
        }
        if !treeThere, record != nil {
            // The staged tree is gone (removed by hand, or by a failed activation's cleanup): its
            // state describes nothing now, and a baseline without its tree would park every path.
            try? fm.removeItem(at: stateRoot)
            record = nil
        }
        if record == nil { generation += 1 }
        let next = StagingRecord(treePath: tree.path, workspaceGeneration: generation)
        // Written before the tree exists, so a tree at the path with no record is never this lane's.
        if next != record { next.write(stateRoot) }
        setDownStaged[session] = nil
        // An unstaged lane an earlier run kept for the session (an upgrade staged its group's lane
        // here, `collectEarlierLanes`) describes nothing now: staged, it never reaches
        // `laneDirectories`, which would collect it.
        if await removeUnstagedLane(session, project: wanted.projectUUID, repo: wanted.repo) {
            await environment.log(
                "lanes: removed session \(session.rawValue)'s lane from an earlier run")
        }
        let replica = LaneReplica(
            subject: .session(sessionID: session), treeRoot: tree,
            anchor: LaneReplica.anchor(for: tree, checkout: wanted.repo, nodeRoot: environment.root),
            stateRoot: stateRoot, cache: chunkCache(),
            options: LaneReplicaOptions(journal: true, parkRoot: stagedParkRoot(session)))
        await environment.log(
            "lanes: session \(session.rawValue)'s lane is staged at its final path \(tree.path)")
        return (replica, staging, generation)
    }

    /// A staged lane's frame went through: what it parked, a reset that rewrote the tree (a new
    /// workspace generation), and its native file's new bytes at their placement.
    private func noteStagedReceipt(_ subject: LaneSubject, _ receipt: LaneReceipt) async {
        guard case .session(let session) = subject, let follow = followed[subject],
            follow.staging != nil
        else { return }
        if !receipt.parked.isEmpty {
            stagedParked[session, default: []] += receipt.parked
            followed[subject]?.parkedSinceCheckpoint = true
            stats.standbyParked += receipt.parked.count
            await environment.log(
                "lanes: \(Self.describe(subject)) kept the local version of "
                    + receipt.parked.map(\.path).joined(separator: ", ")
                    + " at its final path; the lane's is set aside")
        } else if receipt.accepted != nil {
            followed[subject]?.parkedSinceCheckpoint = false
        }
        if receipt.completedReset { bumpWorkspaceGeneration(subject) }
        stageNative(subject)
    }

    private func bumpWorkspaceGeneration(_ subject: LaneSubject) {
        guard case .session(let session) = subject, let follow = followed[subject],
            follow.staging != nil
        else { return }
        let next = follow.workspaceGeneration + 1
        followed[subject]?.workspaceGeneration = next
        StagingRecord(
            treePath: follow.replica.treeRoot.standardizedFileURL.path, workspaceGeneration: next
        ).write(stagedStateRoot(session))
    }

    /// Keeps a staged lane's native resume file (the Claude JSONL, the Codex rollout) where the
    /// backend resumes it from the final path, as the host's `nativePlacement` names it: the
    /// lane's whole copy, appended to when it only grew so a process holding it keeps the same
    /// file, else replaced whole. Cheap when nothing changed (size and modification time).
    private func stageNative(_ subject: LaneSubject) {
        guard case .session = subject, let follow = followed[subject], let staging = follow.staging,
            !follow.frozen, !follow.promoted
        else { return }
        let replica = follow.replica
        guard let relative = Self.stagedNativePath(replica),
            let source = replica.nativeFile(relative),
            let placement = staging.nativePlacement(relative)
        else {
            followed[subject]?.stagedNative = nil
            return
        }
        let fm = FileManager.default
        let modified = (try? fm.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date
        if let current = follow.stagedNative, current.relativePath == relative,
            current.placement == placement, current.sourceModified == modified,
            Self.fileSize(source) == current.size, Self.fileSize(placement.url) == current.size
        {
            return
        }
        // The placement is in the agent's home: read and appended to without following a link
        // or blocking on a FIFO. A refused (or oversized) placement reads as absent, so the copy
        // below replaces the entry whole; a refused source stages nothing, as before.
        let limit = LaneNativeTail.nativeByteLimit
        guard let bytes = try? TranscriptFileOpen.readContents(of: source, limit: limit) else { return }
        let existing = try? TranscriptFileOpen.readContents(of: placement.url, limit: limit)
        if existing != bytes {
            try? fm.createDirectory(
                at: placement.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let existing, !existing.isEmpty, existing.count < bytes.count,
                bytes.starts(with: existing),
                let handle = try? TranscriptFileOpen.openExisting(placement.url, .write)
            {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: bytes.subdata(in: existing.count..<bytes.count))
                try? handle.close()
            } else {
                // Staged beside the placement (exclusive, no-follow) and renamed over its name: a
                // link or FIFO planted there is replaced, never written through.
                do {
                    try DurableFileReplace.replace(at: placement.url) { try $0.write(contentsOf: bytes) }
                } catch is DurableFileReplace.PublishedWithError {
                    // The bytes are the file; only the directory entry's durability is unproven.
                } catch {
                    return
                }
            }
            guard Self.fileSize(placement.url) == UInt64(bytes.count) else { return }
            stats.stagedNativeWrites += 1
        }
        followed[subject]?.stagedNative = StagedNative(
            relativePath: relative, placement: placement, size: UInt64(bytes.count),
            sourceModified: modified, revision: HydrangeaLaneKey.digest(bytes))
    }

    /// The staged native file, when the lane is settled (not mid reset, no partial path) and the
    /// copy at its placement is the lane's whole copy.
    private func stagedNativeIfWhole(_ follow: Followed) -> StagedNative? {
        guard follow.staging != nil, let native = follow.stagedNative,
            !follow.replica.isResetting, follow.replica.state.partialPaths.isEmpty,
            let source = follow.replica.nativeFile(native.relativePath),
            Self.fileSize(source) == native.size, Self.fileSize(native.placement.url) == native.size
        else { return nil }
        return native
    }

    /// The lane copy a staged lane keeps at its placement: the one its accepted checkpoint names,
    /// else the only one, else the one written last (the backend session changed).
    static func stagedNativePath(_ replica: LaneReplica) -> String? {
        let held = replica.nativeRelativePaths
        if let named = replica.state.checkpoint?.nativeBoundary?.relativePath, held.contains(named) {
            return named
        }
        guard held.count > 1 else { return held.first }
        func modified(_ path: String) -> Date {
            guard let url = replica.nativeFile(path) else { return .distantPast }
            return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
                as? Date) ?? .distantPast
        }
        return held.max { (modified($0), $0) < (modified($1), $1) }
    }

    static func fileSize(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        else { return nil }
        if let number = attributes[.size] as? NSNumber { return number.uint64Value }
        return attributes[.size] as? UInt64
    }

    /// Stops following a staged lane and leaves its tree and state where they are.
    private func setDown(_ subject: LaneSubject) {
        guard case .session(let session) = subject,
            let follow = followed.removeValue(forKey: subject)
        else { return }
        setDownStaged[session] = SetDownLane(
            tree: follow.replica.treeRoot, stateRoot: follow.replica.stateRoot, repo: follow.repo)
    }

    /// Set-down staged lanes of sessions the ledger no longer offers at all go, and so do those of
    /// sessions with no lane of their own now (one lane per worktree). When a lane followed here
    /// is staged at the same final path (its group's), only the session's state goes.
    private func collectSetDownStaged() async {
        guard let offered = standbyCandidateSessions else { return }
        for (session, lane) in setDownStaged where followed[.session(sessionID: session)] == nil {
            // Canary 1041: its owner's candidates all vanished at once: kept through the hold.
            if heldForVanishedOwner(session) { continue }
            let laneless = sharedLanes[session] != nil || lanelessSessions[session] != nil
            guard !offered.contains(session) || laneless else { continue }
            setDownStaged[session] = nil
            if isFollowedTree(lane.tree) {
                try? FileManager.default.removeItem(at: lane.stateRoot)
            } else {
                await removeStagedTree(session, lane)
            }
        }
    }

    /// Removes a staged lane no longer wanted, state and tree. A tree in which the lane kept a
    /// local version is moved aside whole under `<convergence>/standby-set-aside/` instead, and
    /// unlinked from git, so nothing local is lost. A tree that is no lane any more (its record
    /// outlived it, and the path is a chat's worktree now) stays: only the state goes.
    private func removeStagedTree(_ session: SessionID, _ lane: SetDownLane) async {
        let fm = FileManager.default
        switch await isLaneTree(lane.tree) {
        case .notLane:
            try? fm.removeItem(at: lane.stateRoot)
            return
        case .unknown:
            // B9 W3: git could not say what is there: tree and state stay, its record still
            // naming the tree for the sweepers (`stagedTreeOwner`).
            return
        case .lane:
            break
        }
        if stagedParked[session]?.isEmpty == false, fm.fileExists(atPath: lane.tree.path) {
            let aside = environment.root.appendingPathComponent("standby-set-aside", isDirectory: true)
                .appendingPathComponent(
                    "\(Self.directoryName(session.rawValue))-"
                        + "\(Int(environment.clock.now().timeIntervalSince1970 * 1000))")
            // h3-sdk-fix-4-p1 (S1-A): both folders by the replica's walk (the aside under this node's own directory).
            if (try? await moveLaneTree(lane.tree, to: aside, repo: lane.repo)) != nil {
                // A plain directory now: its `gitdir:` administrative entry goes with the link.
                let asideFolder = laneFolder(aside, repo: lane.repo)
                // Review MF5: the admin directory only when it is the moved tree's own entry of the lane's recorded
                // repository (`commondir` names it, `gitdir` names `<aside>/.git`; the common directory's parent
                // resolved, review S11); an entry of another repository or worktree that the `.git` names stays.
                let adminEntry = HostGitSDKWorktreeAdmin.laneEntry(lane: aside.path, repository: lane.repo)
                    .map { (common: $0.commonDirectory, name: $0.name) }
                if let adminEntry {
                    try? HostGitSDKWorktreeAdmin.removeAdminDirectory(
                        commonDirectory: adminEntry.common, named: adminEntry.name, profileRoot: nil)
                }
                // Through the folder's descriptors, as itself (never `removeItem` by path).
                try? asideFolder.removeEntry(".git")
                if lane.repo != nil, let adminEntry {
                    _ = try? HostGitSDKWorktreeAdmin.prune(
                        commonDirectory: adminEntry.common, path: lane.tree.path, profileRoot: nil)
                }
                await environment.log(
                    "lanes: session \(session.rawValue)'s staged tree kept a local version; "
                        + "moved aside to \(aside.path)")
            } else {
                await removeLaneTree(lane.tree, repo: lane.repo)
            }
        } else {
            await removeLaneTree(lane.tree, repo: lane.repo)
        }
        try? fm.removeItem(at: lane.stateRoot)
    }

    /// An arriving transfer of a session needs its final path (B6 slice 2, through
    /// `HydrangeaStagedLaneYieldingRepository`): a staged lane there stops following and makes
    /// way, removed or (holding a local version it parked) moved aside, and the session is not
    /// staged again at this owner generation. A mirror there makes way too (B9 W3, `yieldMirror`),
    /// as it does for a resuscitation clearing the path. False when no staged lane or mirror
    /// holds `url`.
    func yieldStagedLane(at url: URL) async -> Bool {
        let path = url.standardizedFileURL.path
        // Records an earlier run left naming the path go too: what is placed there next is no
        // lane of theirs to adopt into or remove (a resuscitation clearing a leftover, say).
        defer { forgetStagedRecords(at: path) }
        for (subject, follow) in followed
        where follow.staging != nil && follow.replica.treeRoot.standardizedFileURL.path == path {
            guard case .session(let session) = subject, !follow.frozen, !follow.promoted else {
                return false
            }
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: follow.role, stop: true), follow.owner)
            stagingYielded[session] = follow.ownerGeneration
            setDown(subject)
            if let lane = setDownStaged.removeValue(forKey: session) {
                await removeStagedTree(session, lane)
            }
            stats.stagedLanesYielded += 1
            await environment.log("lanes: \(Self.describe(subject)) made way for an arriving transfer")
            return true
        }
        for (session, lane) in setDownStaged where lane.tree.standardizedFileURL.path == path {
            setDownStaged[session] = nil
            await removeStagedTree(session, lane)
            stats.stagedLanesYielded += 1
            return true
        }
        // B9 W3: a mirror there makes way too, unlocked first, never deleted under a process.
        return await yieldMirror(at: path)
    }

    // MARK: - Tombstone adoption (B9 W4)

    /// What a session directory's state carries beside its record once its tree was adopted after
    /// the session's owner tombstoned it (`tombstone-adopted.json`): the tree is this Mac's own,
    /// owner-less, so `collectMirrors` leaves the state, record and tree alone.
    struct TombstoneAdoptionMark: Codable, Equatable {
        var sessionID: String
        var treePath: String
        /// The paths the replica holds as the tree's local versions (`reseed(origin: .disk)`).
        var entries: Int
        /// Seconds since 1970, on the node's clock.
        var adoptedAt: Double
    }

    static let tombstoneAdoptedFile = "tombstone-adopted.json"

    /// The mark a state directory carries, or nil: it is no adopted tombstone's.
    static func tombstoneAdoptionMark(atState state: URL) -> TombstoneAdoptionMark? {
        guard let data = try? Data(
            contentsOf: state.appendingPathComponent(tombstoneAdoptedFile))
        else { return nil }
        return try? JSONDecoder().decode(TombstoneAdoptionMark.self, from: data)
    }

    /// Whether `session`'s mirror here is a tombstoned same-session tree to adopt (B9 plan §3,
    /// "Collisions": the W4 exception): mirrors are on, the ledger has loaded and no longer offers
    /// the session (`standbyCandidates` lists the live and the settled, never a tombstone), no
    /// transfer or resuscitation made its lane give way here meanwhile (`mirrorsYielded`,
    /// `stagingYielded`: an arriving session is staged afresh, never adopted), and the host holds
    /// a local row of the session that is tombstoned, moved away from here or superseded after a
    /// failover (`localRowIsTombstoned`). A session that only left the ledger (archived, deleted)
    /// is no such tree: its mirror is set down and removed as before.
    private func isTombstoned(_ session: SessionID) async -> Bool {
        guard ledgerDropped(session),
            await environment.delegate.localRowIsTombstoned(session: session)
        else { return false }
        // Read again past the host's answer: a pass may have moved on meanwhile.
        return ledgerDropped(session)
    }

    /// The node's own half of `isTombstoned`: mirrors on, the ledger loaded and no longer
    /// offering `session`, and no yield of its lane here.
    private func ledgerDropped(_ session: SessionID) -> Bool {
        guard mirrorSwitch == true, let offered = standbyCandidateSessions,
            !offered.contains(session), mirrorsYielded[session] == nil,
            !stagingYielded.keys.contains(session)
        else { return false }
        return true
    }

    /// B9 W4, tombstone adoption: `session`'s followed mirror stops being wanted because its
    /// owner tombstoned the session (`isTombstoned`). Its tree is the one the user may be looking
    /// at, so it is adopted instead of removed (`adoptTombstonedTree`), and then the follow just
    /// ends: no frame lands in the tree again, the owner's stop was sent, and the tree, its
    /// lock, the state and the record stay where they are. True when it was adopted, with the
    /// follow gone; false for every other case, with the follow as it was, for the caller's
    /// removal (`discard`: the tree moved aside whole when it holds anything the lane did not
    /// write).
    private func adoptTombstonedMirror(_ subject: LaneSubject, _ session: SessionID) async -> Bool {
        guard let follow = followed[subject], follow.role == .mirror, !follow.frozen,
            !follow.promoted, ledgerDropped(session), await isTombstoned(session),
            let still = followed[subject], still.replica === follow.replica, !still.frozen,
            !still.promoted
        else { return false }
        // No frame lands in the tree while it is read.
        followed[subject]?.frozen = true
        let adopted = await adoptTombstonedTree(
            session, replica: follow.replica, project: follow.projectUUID)
        guard followed[subject]?.replica === follow.replica else { return adopted }
        guard adopted else {
            followed[subject]?.frozen = false
            return false
        }
        followed[subject] = nil
        laneHeads[subject] = nil
        return true
    }

    /// The same for a mirror no lane follows here (an earlier run's, found by `collectMirrors`):
    /// the replica is opened over its state with the mirror options, as `adoptExistingLaneState`
    /// opens it. True when adopted: the state, record and tree stay.
    private func adoptTombstonedRecord(_ record: MirrorRecord, state: URL) async -> Bool {
        let session = SessionID(rawValue: record.sessionID)
        let subject = LaneSubject.session(sessionID: session)
        guard followed[subject] == nil, ledgerDropped(session), await isTombstoned(session),
            followed[subject] == nil,
            state.standardizedFileURL.path == sessionDirectories.state(session).standardizedFileURL.path,
            FileManager.default.fileExists(atPath: state.appendingPathComponent("lane.json").path)
        else { return false }
        let recordedTree = URL(fileURLWithPath: record.treePath)
        let replica = LaneReplica(
            subject: subject, treeRoot: recordedTree,
            anchor: LaneReplica.anchor(for: recordedTree, checkout: record.repo, nodeRoot: environment.root),
            stateRoot: state, cache: chunkCache(), options: mirrorOptions(session))
        return await adoptTombstonedTree(session, replica: replica, project: record.projectUUID)
    }

    /// Makes `replica`'s mirror tree this Mac's own, owner-less local copy of `session`.
    ///
    /// 1. The tree is read as the disk holds it (`LaneCapturer.list` and `seed`, the listing the
    ///    lane takes a baseline from), and `replica.reseed(entries, origin: .disk,
    ///    keepingCursor: true)` makes it the replica's own: every path is a local version
    ///    (`seededPaths`), so if the session returns under another owner, the first reset backs up
    ///    whatever it changes before it writes (`mirrorOptions`: destructive, with backups). A
    ///    path the capture could not take as it is (a file replaced by a directory, one too
    ///    large or unreadable to compare) is parked, so the replica does not describe its tree.
    /// 2. The state is handed to `adoptExistingLaneState(role: .mirror, origin: .disk)`, which
    ///    adopts it when it is clean (the cursor kept, nothing touched) and keeps it aside in a
    ///    kept slot otherwise.
    /// 3. `tombstone-adopted.json` is written beside the record (`TombstoneAdoptionMark`), so the
    ///    sweep leaves the state and the tree it names; the session's `role.json` stays `mirror`,
    ///    its record and backups (`sessions/<name>/backups`, held or not: nothing here prunes or
    ///    holds them) where they are.
    /// 4. The host is told (`mirrorAdoptedTree`), so a tombstone row of the session stops naming
    ///    the path.
    ///
    /// Logs `lane tombstone: session=<id> adopted <n> entries from disk, parked=<p>`, or
    /// `lane tombstone: session=<id> disk state not clean (parked=<p> stale=<s>), kept aside,
    /// removing the mirror as before` (`could not be kept aside, ` when the copy failed). False,
    /// with the lane's tree untouched, in every case that does not adopt: no cursor (its first
    /// reset never finished, or is under way: the tree is not the owner's), no tree, no key, a
    /// listing git could not give (`lane tombstone: session=<id> tree could not be listed (<why>),
    /// removing the mirror as before`), or a state that is not clean.
    private func adoptTombstonedTree(
        _ session: SessionID, replica: LaneReplica, project: UUID
    ) async -> Bool {
        let tree = replica.treeRoot
        let state = replica.stateRoot
        guard HydrangeaLaneSessionDirectories.role(atState: state) == .mirror,
            state.standardizedFileURL.path == sessionDirectories.state(session).standardizedFileURL.path,
            replica.cursor != nil, !replica.isResetting,
            // h3-sdk-fix-4-p1 (S1-A): never listed through a link (the caller then removes, which is refused too).
            replica.folder.refusal == nil,
            FileManager.default.fileExists(atPath: tree.path),
            let key = await environment.laneKey(project, nil)
        else { return false }
        // h3-sdk-fix-5-q1 (review sdk-2, B-2): read through the folder's walk; a folder that changed while it was listed
        // is not adopted (the caller then removes as before, through the walk too).
        guard let seeded = await seedFolder(replica.folder, key: key, doing: "the tombstone adoption") else {
            return false
        }
        let capturer = seeded.capturer
        if case .refused(let why) = seeded.outcome {
            await environment.log(
                "lane tombstone: session=\(session.rawValue) tree could not be listed "
                    + "(\(HydrangeaPathBytes.printable(why, limit: 240))), removing the mirror as before")
            return false
        }
        let report = replica.reseed(capturer.entries, origin: .disk, keepingCursor: true)
        let parked = report.parked.count + report.missing.count
        func notClean(parked: Int, stale: Int, kept: URL?) async -> Bool {
            await environment.log(
                "lane tombstone: session=\(session.rawValue) disk state not clean "
                    + "(parked=\(parked) stale=\(stale)), "
                    + (kept == nil ? "could not be kept aside, " : "kept aside, ")
                    + "removing the mirror as before")
            return false
        }
        guard report.isClean else {
            return await notClean(
                parked: parked, stale: report.stale.count,
                kept: keepStateAside(session, state: state, occupant: .mirror))
        }
        switch await adoptExistingLaneState(for: session, role: .mirror, origin: .disk) {
        case .adopted:
            break
        case .keptAside(let parkedNow, let stale):
            // `adoptExistingLaneState` kept it, and logged it as a transfer's; this is the
            // tombstone's own line.
            return await notClean(parked: parkedNow, stale: stale, kept: state)
        case .none:
            return false
        }
        let mark = TombstoneAdoptionMark(
            sessionID: session.rawValue, treePath: tree.standardizedFileURL.path,
            entries: report.adopted.count,
            adoptedAt: environment.clock.now().timeIntervalSince1970)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(mark),
            (try? data.write(
                to: state.appendingPathComponent(Self.tombstoneAdoptedFile), options: .atomic)) != nil
        else { return false }
        forgetMirrorRemoval(tree.standardizedFileURL.path)
        await environment.delegate.mirrorAdoptedTree(
            session: session, path: tree.standardizedFileURL.path)
        await environment.log(
            "lane tombstone: session=\(session.rawValue) adopted \(report.adopted.count) entries "
                + "from disk, parked=\(parked)")
        return true
    }

    // MARK: - Transfer adoption (B9 W4)

    /// What `adoptExistingLaneState` did with the state a session's directory held.
    enum LaneStateAdoption {
        /// The state describes its tree exactly (`LaneReplica.survey(...).isClean`) and is the
        /// `role`'s: the replica over it (the live follow's, when one holds the state), its
        /// entries re-derived by `reseed(keepingCursor: true)`, so its cursor is the one it had.
        case adopted(LaneReplica)
        /// The state did not describe its tree (`parked`: local versions the lane did not write,
        /// or missing files; `stale`: files the listing no longer names), or was another role's:
        /// it was copied to a kept slot (`sessions/<id>.kept-<ms>/state`), its tree record
        /// dropped so no sweep ever takes the tree it names, and the original is left as it was
        /// for the caller's own removal (a live follow's, a yield's).
        case keptAside(parked: Int, stale: Int)
        /// No state, no record naming a tree, no cursor to keep, no lane state to read, a lane
        /// mid-reset or a promoted one: nothing was looked at, nothing changed.
        case none
    }

    /// Looks up the state `session`'s directory holds (`HydrangeaLaneSessionDirectories`) and
    /// decides whether it can be built on instead of started over, the one rule an arriving
    /// transfer (`adoptForTransfer`, `origin: .lane`) and the adoption of a tombstoned tree (B9 W4
    /// T4, `origin: .disk`) share.
    ///
    /// **Contract.** The state is read through the replica that holds it: the live follow's
    /// replica when a lane followed here keeps that state directory, else one opened over the
    /// state with its own role's options (a mirror's `backupRoot`, a staged lane's `parkRoot`) at
    /// the tree its record names; nothing in the tree or the state changes until the verdict.
    /// - `.adopted`: the state is `role`'s, it has a cursor, and `survey(entries, origin:)` is
    ///   clean (nothing parked, nothing missing). The directory is claimed for `role`
    ///   (`claimSessionState`, a no-op for the role it already holds), the replica re-seeded from
    ///   its own entries keeping its cursor, `lane transfer: session=<id> adopted existing <role>
    ///   state, cursor kept` logged. No file is touched; no follow is stopped or opened (that is
    ///   the caller's: the live follow, if any, stays as it is).
    /// - `.keptAside`: the state is not clean, or it holds another role than `role` (a role cannot
    ///   be flipped here: the other role's record cannot be written from this one's), so it is
    ///   copied to a kept slot and `lane transfer: session=<id> existing <role> state not clean
    ///   (parked=<n> stale=<n>), kept aside, recloning` is logged. The original stays: the
    ///   caller removes it (a yield does, with its tree) so a live follow never loses its state
    ///   under it.
    /// - `.none`: nothing to adopt; the caller carries on as before.
    /// Never deletes, never throws; every failure is a verdict that does not adopt.
    func adoptExistingLaneState(
        for session: SessionID, role: HydrangeaLaneSessionRole, origin: LaneReseedOrigin = .lane
    ) async -> LaneStateAdoption {
        let state = sessionDirectories.state(session)
        guard let occupant = HydrangeaLaneSessionDirectories.role(atState: state),
            let treePath = Self.recordedTreePath(atState: state, role: occupant)
        else { return .none }
        let subject = LaneSubject.session(sessionID: session)
        let replica: LaneReplica
        if let follow = followed[subject],
            follow.replica.stateRoot.standardizedFileURL.path == state.standardizedFileURL.path
        {
            guard !follow.promoted else { return .none }
            replica = follow.replica
        } else {
            guard FileManager.default.fileExists(
                atPath: state.appendingPathComponent("lane.json").path)
            else { return .none }
            // H3 (h3-lane-fix-1): a mirror's record names its checkout; a staged lane's does not, and is reached
            // from its base (`LaneReplica.anchor`).
            let recordedTree = URL(fileURLWithPath: treePath)
            replica = LaneReplica(
                subject: subject, treeRoot: recordedTree,
                anchor: LaneReplica.anchor(
                    for: recordedTree, checkout: MirrorRecord.read(state)?.repo, nodeRoot: environment.root),
                stateRoot: state, cache: chunkCache(),
                options: occupant == .mirror
                    ? mirrorOptions(session)
                    : LaneReplicaOptions(journal: true, parkRoot: stagedParkRoot(session)))
        }
        guard replica.cursor != nil, !replica.isResetting else { return .none }
        let entries = replica.state.entries
        let report = replica.survey(entries, origin: origin)
        if occupant != role {
            _ = keepStateAside(session, state: state, occupant: occupant)
            await environment.log(
                "lane transfer: session=\(session.rawValue) existing \(occupant.rawValue) state is "
                    + "not a \(role.rawValue) state, kept aside, recloning")
            return .keptAside(parked: report.parked.count + report.missing.count,
                stale: report.stale.count)
        }
        guard report.isClean else {
            let kept = keepStateAside(session, state: state, occupant: occupant)
            let parked = report.parked.count + report.missing.count
            await environment.log(
                "lane transfer: session=\(session.rawValue) existing \(occupant.rawValue) state "
                    + "not clean (parked=\(parked) stale=\(report.stale.count)), "
                    + (kept == nil ? "could not be kept aside, " : "kept aside, ") + "recloning")
            return .keptAside(parked: parked, stale: report.stale.count)
        }
        _ = claimSessionState(session, for: role)
        _ = replica.reseed(entries, origin: origin, keepingCursor: true)
        await environment.log(
            "lane transfer: session=\(session.rawValue) adopted existing \(role.rawValue) state, "
                + "cursor kept")
        return .adopted(replica)
    }

    /// The tree a state directory's record names, by the role that holds it.
    private static func recordedTreePath(
        atState state: URL, role: HydrangeaLaneSessionRole
    ) -> String? {
        switch role {
        case .mirror: return MirrorRecord.read(state)?.treePath
        case .standby: return StagingRecord.read(state)?.treePath
        }
    }

    /// Copies `state` to a fresh kept slot (`HydrangeaLaneSessionDirectories.keptState`) and drops
    /// the copy's tree record, so no sweep, yield or removal ever acts on the tree it named (a
    /// new worktree may stand there by then); only `lane.json`, the undo log and the rest of the
    /// state stay, for the mirror sweep to collect (a standby's copy is marked a mirror's for
    /// that, as it holds no record). The original stays where it is. Nil when it could not be
    /// copied.
    private func keepStateAside(
        _ session: SessionID, state: URL, occupant: HydrangeaLaneSessionRole
    ) -> URL? {
        let fm = FileManager.default
        let kept = sessionDirectories.keptState(session, at: environment.clock.now())
        guard (try? fm.createDirectory(
                at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
            (try? fm.copyItem(at: state, to: kept)) != nil
        else { return nil }
        for file in [HydrangeaLaneSessionDirectories.mirrorRecordFile,
            HydrangeaLaneSessionDirectories.stagingRecordFile]
        {
            try? fm.removeItem(at: kept.appendingPathComponent(file))
        }
        if occupant != .mirror { HydrangeaLaneSessionDirectories.writeRole(.mirror, atState: kept) }
        return kept
    }

    /// An arriving transfer of `arrival.session` whose destination holds this host's lane of the
    /// session (a mirror's or a staged standby's tree, B9 W4): the tree is adopted as the
    /// transferred worktree in place, with no checkout, when the lane is clean. True when it is
    /// adopted, so the host's own staging is skipped (`HydrangeaStagedLaneYieldingRepository`);
    /// false for every other case, with the lane exactly as it was (a live follow unfrozen, HEAD
    /// and lock restored), so the arrival yields the lane and stages afresh as before.
    ///
    /// The git commands, in order (`<repo>` = `arrival.projectRoot`, `<tree>` = the destination):
    /// 1. `<repo>`: `git bundle verify <bundle>`, then
    ///    `git fetch <bundle> refs/heads/<branch>:refs/heads/<branch>` (the host's own fetch,
    ///    which is idempotent if it runs after a fallback), then
    ///    `git rev-parse --verify -q refs/heads/<branch>^{commit}` for the tip. A bundle that does
    ///    not verify or fetch falls back before the lane is touched.
    /// 2. `adoptExistingLaneState(role: <the lane's>, origin: .lane)` decides: only `.adopted`
    ///    goes on; the live follow, if any, is frozen meanwhile.
    /// 3. The tree is unlocked (the administrative `locked` file; no git).
    /// 4. `LaneWorktree.attach`: an attached tree is moved to the tip with
    ///    `<tree>: git reset -q --mixed --no-refresh <tip>`; a plain directory first becomes a
    ///    worktree (`<repo>: git worktree add --no-checkout --detach <scratch> <tip>`, its `.git`
    ///    link moved into the tree, the administrative `gitdir` pointed there) and then the same
    ///    reset. HEAD and the index move; no file is written.
    /// 5. `<tree>: git symbolic-ref HEAD refs/heads/<branch>`: the branch is checked out.
    /// 6. `<tree>: git status --porcelain` must print nothing, or the lane held work the owner's
    ///    commit does not carry: back out (`git update-ref --no-deref HEAD <old HEAD>`, the reset
    ///    to the old HEAD, the lock) and yield.
    /// On success the follow stops (the owner of the session is this host now), the lane's state
    /// goes with its role, and the session's mirror is not placed again for `laneRefusalHold` at
    /// this owner generation (`mirrorsYielded`, `stagingYielded`), as after a yield.
    func adoptForTransfer(_ arrival: HydrangeaLaneTransferArrival) async -> Bool {
        let session = arrival.session
        let subject = LaneSubject.session(sessionID: session)
        let destination = arrival.destination.standardizedFileURL
        let state = sessionDirectories.state(session)
        guard let occupant = HydrangeaLaneSessionDirectories.role(atState: state),
            let recorded = Self.recordedTreePath(atState: state, role: occupant),
            Self.canonicalTreePath(recorded) == Self.canonicalTreePath(destination.path)
        else { return false }
        let live = followed[subject].flatMap {
            $0.replica.stateRoot.standardizedFileURL.path == state.standardizedFileURL.path ? $0 : nil
        }
        if let live, live.frozen || live.promoted { return false }

        func fail(_ step: String, _ error: String) async -> Bool {
            await environment.log(
                "lane transfer: session=\(session.rawValue) adoption failed (\(step): \(error)), "
                    + "yielding")
            return false
        }

        // 1. The commit the transfer carries, in this checkout, before the lane is touched.
        let repo = arrival.projectRoot.path
        let branch = arrival.branch
        let verify = await transferGit(["bundle", "verify", arrival.bundle.path], in: repo)
        guard verify.ok else { return await fail("bundle verify", verify.error) }
        let fetch = await transferGit(
            ["fetch", arrival.bundle.path, "refs/heads/\(branch):refs/heads/\(branch)"], in: repo)
        guard fetch.ok else { return await fail("fetch", fetch.error) }
        let resolved = await transferGit(
            ["rev-parse", "--verify", "-q", "refs/heads/\(branch)^{commit}"], in: repo)
        let tip = resolved.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard resolved.ok, !tip.isEmpty else { return await fail("rev-parse", resolved.error) }

        // 2. Is the lane exactly what it says? Frozen meanwhile: no frame lands in the tree.
        if live != nil { followed[subject]?.frozen = true }
        let adoption = await adoptExistingLaneState(for: session, role: occupant, origin: .lane)
        guard case .adopted = adoption else {
            if live != nil { followed[subject]?.frozen = false }
            return false
        }

        // 3.-6. The tree becomes the transferred worktree.
        let tree = destination
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): only a folder reached from its anchor with no link followed becomes a
        // worktree (the attach removes and places `.git` in it); one reached through a link is left alone.
        let folder = laneFolder(tree, repo: repo)
        if let refusal = folder.refusal {
            if live != nil { followed[subject]?.frozen = false }
            // h3-sdk-fix-5-q1 (review sdk-2, B-4): the project at hand (the live follow's, else the mirror's record),
            // not the all-zero identifier; nil only for a staged standby with no live follow (no record names it).
            let project = live?.projectUUID ?? MirrorRecord.read(state)?.projectUUID
            await noteFolderLeftAlone(folder, refusal, doing: "the transfer's attach", project: project)
            return await fail("attach", refusal)
        }
        clearFolderLeftAlone(folder, doing: "the transfer's attach")
        let headBefore = await worktrees.head(tree)
        let lockBefore = LaneWorktree.lockReason(tree)
        func backOut() async {
            if let headBefore {
                _ = await transferGit(["update-ref", "--no-deref", "HEAD", headBefore], in: tree.path)
                await worktrees.moveHead(tree, to: headBefore)
            } else {
                await worktrees.unlink(folder, repo: repo)
            }
            if let lockBefore { await worktrees.lock(tree, repo: repo, reason: lockBefore) }
            if live != nil { followed[subject]?.frozen = false }
        }
        _ = await worktrees.unlock(tree, repo: repo)
        guard await worktrees.attach(
            folder, repo: repo, base: tip, name: Self.directoryName(session.rawValue))
        else {
            await backOut()
            return await fail("attach", "git could not point the tree at \(tip)")
        }
        let symbolic = await transferGit(["symbolic-ref", "HEAD", "refs/heads/\(branch)"], in: tree.path)
        guard symbolic.ok else {
            await backOut()
            return await fail("symbolic-ref", symbolic.error)
        }
        // h3-sdk-fix-10 (R9-5, H3-D237): one line per changed path, so a long honest answer is read in full (256 MiB).
        let status = await transferGit(["status", "--porcelain"], in: tree.path, outputLimit: 256 << 20)
        let changes = status.output.split(separator: "\n").count
        guard status.ok, changes == 0 else {
            await backOut()
            return await fail("status", status.ok ? "\(changes) paths differ from the branch" : status.error)
        }

        // The lane's role ends: this host owns the session in this tree now.
        if let live = followed[subject] {
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: live.role, stop: true), live.owner)
            followed[subject] = nil
            laneHeads[subject] = nil
            if live.staging != nil { stagingYielded[session] = live.ownerGeneration }
        }
        if occupant == .mirror { mirrorsYielded[session] = environment.clock.now() }
        if let down = setDownStaged[session], down.tree.standardizedFileURL.path == destination.path {
            setDownStaged[session] = nil
        }
        try? FileManager.default.removeItem(at: state)
        forgetStagedRecords(at: destination.path)
        forgetMirrorRemoval(destination.path)
        await environment.log(
            "lane transfer: session=\(session.rawValue) adopted the \(occupant.rawValue) tree in "
                + "place at \(destination.path) on \(branch)")
        return true
    }

    /// One git command of a transfer adoption: whether it succeeded, its stdout, and the first of
    /// its stderr on one line.
    private func transferGit(
        _ arguments: [String], in directory: String, outputLimit: Int? = nil
    ) async -> (ok: Bool, output: String, error: String) {
        // h3-sdk-fix-10 (R9-5, H3-D237): a call whose honest output can be long passes its own limit; every other
        // call keeps the runner's default.
        let ran: GitCommandResult?
        if let outputLimit {
            ran = try? await worktrees.git.run(arguments, in: directory, timeout: 120, outputLimit: outputLimit)
        } else {
            ran = try? await worktrees.git.run(arguments, in: directory, timeout: 120)
        }
        guard let result = ran else { return (false, "", "git did not run") }
        let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return (result.ok, result.stdout,
            message.isEmpty ? "exit \(result.status)" : String(message.prefix(200)))
    }

    /// Removes the staged records on disk naming `path` that no lane followed here holds: an
    /// earlier run's, or a set-down lane's, whose tree is being cleared for something else.
    private func forgetStagedRecords(at path: String) {
        let fm = FileManager.default
        let held = Set(followed.values.map { $0.replica.stateRoot.standardizedFileURL.path })
        for (_, state) in sessionDirectories.states(.standby) {
            guard !held.contains(state.standardizedFileURL.path),
                let record = StagingRecord.read(state),
                URL(fileURLWithPath: record.treePath).standardizedFileURL.path == path
            else { continue }
            try? fm.removeItem(at: state)
        }
    }

    /// Where `session`'s lane is staged at its final path, while it is followed staged. A session
    /// sharing its lane owner's lane (one lane per worktree) answers that lane's tree: the group's
    /// worktree, at the final path every member resuscitates at.
    func stagedTree(_ session: SessionID) -> URL? {
        if let follow = followed[.session(sessionID: session)], follow.role != .lease {
            return follow.staging != nil ? follow.replica.treeRoot : nil
        }
        guard let shared = sharedLanes[session], let follow = sharedLaneFollow(shared),
            follow.staging != nil
        else { return nil }
        return follow.replica.treeRoot
    }

    /// The staged lane's native file as last written to its placement. Read by tests.
    func stagedNativeFile(_ session: SessionID) -> StagedNative? {
        followed[.session(sessionID: session)]?.stagedNative
    }

    /// Whether `session` has a set-down staged lane. Read by tests.
    func isSetDown(_ session: SessionID) -> Bool { setDownStaged[session] != nil }

    // MARK: - Promotion (B5 §3.6)

    enum PromotionRefusal: Error, Sendable, Equatable, CustomStringConvertible {
        case noLane
        case wrongGeneration(UInt64?)
        case noCheckout
        case adoption(HydrangeaLaneAdoption.Failure)

        var description: String {
            switch self {
            case .noLane: return "no lane"
            case .wrongGeneration(let held): return "lane follows generation \(held.map(String.init) ?? "none")"
            case .noCheckout: return "no checkout of the project here"
            case .adoption(let failure): return "\(failure)"
            }
        }
    }

    /// Freezes the session's lane and adopts it as the session's worktree at `destination` (B5
    /// §3.6 steps 2–6). The caller activates the session and then calls `finishPromotion`.
    ///
    /// A session sharing its lane owner's lane (one lane per worktree) is promoted from that
    /// lane, at its tip and with no native file from it: the lane's checkpoint and native file are
    /// the lane owner's, so the caller restores the session's own from shards. So is the native
    /// file of a lane moved to the session from another of its worktree (`rekeyFollowed`) until
    /// a checkpoint accepted since the move covers it: until then the lane holds only what
    /// streamed after the move, and an adoption at the tip would place it unverified.
    func promote(
        _ sessionID: SessionID, ownerGeneration: UInt64?, repoPath: String?, destination: URL,
        branch: String?, rollBackToCheckpoint: Bool, nativePlacement: URL?
    ) async -> Result<HydrangeaLanePromotion, PromotionRefusal> {
        var subject = LaneSubject.session(sessionID: sessionID)
        var held = followed[subject]?.ownerGeneration
        var laneOwner: SessionID?
        if followed[subject].map({ $0.role == .lease }) ?? true, let shared = sharedLanes[sessionID],
            sharedLaneFollow(shared) != nil
        {
            subject = .session(sessionID: shared.laneOwner)
            held = shared.ownerGeneration
            laneOwner = shared.laneOwner
        }
        // A frozen lane is being adopted already (another session of its worktree, say). A
        // mirror (B9) is never promoted: the standby is the one promotable copy.
        guard let follow = followed[subject], !follow.promoted, !follow.frozen,
            follow.role != .lease, follow.role != .mirror
        else {
            return .failure(.noLane)
        }
        if let ownerGeneration, held != ownerGeneration {
            return .failure(.wrongGeneration(held))
        }
        guard let repo = repoPath ?? follow.repo else { return .failure(.noCheckout) }
        var rollBackToCheckpoint = rollBackToCheckpoint && laneOwner == nil
        if rollBackToCheckpoint, follow.parkedSinceCheckpoint {
            // The undo journal never saw a parked path: a rollback across it is not exact.
            rollBackToCheckpoint = false
            await environment.log(
                "lanes: \(Self.describe(subject)) parked a local version since its checkpoint; "
                    + "promoting at its tip")
        }
        // H3 (h3-lane-fix-1, review S2-2): promotion proceeds (this copy may be the only one left), but a lane holding
        // operations its tree gate refused (`not applied: …`, each already in its pending-reconcile list, the node's
        // `lanes:` log and a `LANEAPPLY … not applied:` warning) differs from the owner's tree at those paths: said so.
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): a lane whose folder is reached through a link is never adopted (the
        // adoption attaches, moves and detaches the folder by path); left alone and reported.
        let promotedFolder = follow.replica.folder
        if let refusal = promotedFolder.refusal {
            await noteFolderLeftAlone(promotedFolder, refusal, doing: "the promotion", project: follow.projectUUID)
            return .failure(.adoption(.git("the lane's folder is not reachable without passing a link: \(refusal)")))
        }
        clearFolderLeftAlone(promotedFolder, doing: "the promotion")
        let refusedHolds = follow.replica.pendingReconciles.filter { $0.reason.hasPrefix("not applied:") }
        if !refusedHolds.isEmpty {
            // h3-sdk-fix-4-p1 (review 2, S3-F): the paths are an agent's or a peer's text: redacted as every hold line
            // is, escaped and bounded; the count is the status's, which includes holds past the detailed records.
            let shown = refusedHolds.prefix(3)
                .map { HydrangeaPathBytes.printable(PendingReconcile.redacted($0.path)) }
                .joined(separator: ", ")
            let status = follow.replica.pendingReconcileStatus
            let more = refusedHolds.count > 3 || status.overflow > 0 ? ", …" : ""
            let overflow = status.overflow > 0
                ? " (and \(status.overflow) held operation(s) past the detailed records, of any kind)" : ""
            await environment.log(
                "lanes: \(Self.describe(subject)) is promoted holding \(refusedHolds.count) operation(s) its tree "
                    + "gate refused\(overflow); the promoted tree differs from the owner's at: \(shown)\(more)")
        }
        // Freeze: no frame applies and nothing re-attaches from here on.
        followed[subject]?.frozen = true
        followed[subject]?.attached = false
        followed[subject]?.transcriptStreaming = false
        _ = await environment.sendFollow(
            LaneFollowRequest(subject: subject, role: .standby, stop: true), follow.owner)
        let rekeyed = FileManager.default.fileExists(
            atPath: follow.replica.stateRoot.appendingPathComponent(Self.rekeyedMarker).path)
        let nativeFromLane = laneOwner == nil
            && (!rekeyed || follow.replica.state.checkpoint?.nativeBoundary != nil)
        let location = nativeFromLane ? await environment.delegate.nativeTranscript(sessionID) : nil
        let request = HydrangeaLaneAdoption.Request(
            replica: follow.replica, repoPath: repo, destination: destination,
            branch: branch ?? follow.branch ?? "nucleic/\(sessionID.rawValue)",
            ownerDeviceID: follow.owner, rollBackToCheckpoint: rollBackToCheckpoint,
            nativePlacement: nativeFromLane ? nativePlacement : nil,
            nativeRelativePath: !nativeFromLane ? nil : location?.relativePath
                ?? follow.replica.state.checkpoint?.nativeBoundary?.relativePath
                ?? Self.single(follow.replica.nativeRelativePaths),
            worktreeName: Self.directoryName(sessionID.rawValue))
        do {
            let adopted = try await HydrangeaLaneAdoption().adopt(request)
            let promotion = HydrangeaLanePromotion(sessionID: sessionID, adopted: adopted)
            promotions[sessionID] = promotion
            if case .session(let lane) = subject { promotionLanes[sessionID] = lane }
            followed[subject]?.promoted = true
            stats.promotions += 1
            await environment.log(
                "lanes: promoted \(Self.describe(.session(sessionID: sessionID)))"
                    + (laneOwner.map { " from \($0.rawValue)'s lane" } ?? "") + " to \(destination.path)"
                    + (adopted.rolledBack ? " at step \(adopted.cut?.stepIndex.map(String.init) ?? "?")" : " at its tip")
                    + (adopted.inPlace ? ", in place" : ""))
            return .success(promotion)
        } catch let failure as HydrangeaLaneAdoption.Failure {
            followed[subject]?.frozen = false
            stats.promotionFailures.append("\(failure)")
            await environment.log("lanes: \(Self.describe(subject)) not promoted: \(failure)")
            return .failure(.adoption(failure))
        } catch {
            followed[subject]?.frozen = false
            return .failure(.adoption(.git("\(error)")))
        }
    }

    /// The session's activation committed (`committed`), or failed and the adoption is put back.
    func finishPromotion(_ sessionID: SessionID, committed: Bool) async {
        guard let promotion = promotions.removeValue(forKey: sessionID) else { return }
        // The lane it was promoted from: its own, or its lane owner's (one lane per worktree).
        let subject = LaneSubject.session(
            sessionID: promotionLanes.removeValue(forKey: sessionID) ?? sessionID)
        guard let follow = followed[subject] else { return }
        // The adoption moved its HEAD: the next attach pass looks again.
        laneHeads[subject] = nil
        let adoption = HydrangeaLaneAdoption()
        if committed {
            adoption.commit(promotion.adopted, replica: follow.replica)
            forget(subject)
        } else {
            await adoption.abort(
                promotion.adopted, replica: follow.replica,
                repoPath: follow.repo ?? promotion.adopted.worktree.path)
            followed[subject]?.promoted = false
            followed[subject]?.frozen = false
            if follow.staging != nil {
                // Back at the final path, its HEAD and branch put back: a new staged instance.
                bumpWorkspaceGeneration(subject)
            }
        }
    }

    private func chunkCache() -> LaneChunkCache {
        if let cache { return cache }
        let made = LaneChunkCache(directory: environment.root.appendingPathComponent("chunks"))
        cache = made
        return made
    }

    /// A session lane's tree and state. The tree goes where the host places it (beside its
    /// worktrees, on their filesystem, so adoption is a rename), else under the state directory.
    /// A lane left in the default directory by a run before the host placed lanes is dropped
    /// (worktree, state and all), so a reset rebuilds it where it now belongs instead of its
    /// state being trusted against an empty tree.
    private func laneDirectories(
        project: UUID, session: SessionID, repo: String?
    ) async -> (URL, URL) {
        let state = environment.root.appendingPathComponent("lanes")
            .appendingPathComponent(Self.directoryName(session.rawValue))
        let defaultTree = state.appendingPathComponent("tree")
        guard let path = await environment.delegate.laneCheckoutPath(
            project: project, session: session)
        else { return (defaultTree, state) }
        let placed = URL(fileURLWithPath: path)
        if placed.standardizedFileURL != defaultTree.standardizedFileURL,
            FileManager.default.fileExists(atPath: defaultTree.path)
        {
            await removeLaneTree(defaultTree, repo: repo, project: project)
            try? FileManager.default.removeItem(at: state)
            stats.relocatedLanes += 1
            await environment.log(
                "lanes: session \(session.rawValue)'s lane moved to \(placed.path); rebuilding it")
        }
        return (placed, state)
    }

    // MARK: - h3-sdk-fix-4-p1: lane folders reached without passing a link (lane review 2, S1-A)

    /// A lane folder as this node's replica of a lane there reaches it: from the checkout, this node's directory or the
    /// lanes' base (`LaneReplica.anchor`), no link followed below the anchor; the SAME walk as the replica's gate.
    private func laneFolder(_ tree: URL, repo: String?) -> LaneFolder {
        LaneFolder(root: tree, checkout: repo, nodeRoot: environment.root)
    }

    /// The project a left-alone folder is shown under when the caller has none at hand.
    private static let unknownProject = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// h3-sdk-fix-5-q1 (review sdk-2, B-4): a left-alone record's key: the folder's path as BYTES (two folders whose
    /// names differ only in normal form are two records) and the operation that left it alone.
    private struct FolderLeftAloneKey: Hashable {
        let folder: HydrangeaPathBytes.PathKey
        let doing: String
    }

    /// Records a lane folder `doing` left alone (it is not reached from its anchor without passing a link, or, for a
    /// removal, it could not be removed), shown with the blocked applies (`laneApplyBlocks`), and logs it once per
    /// folder and operation.
    private func noteFolderLeftAlone(_ folder: LaneFolder, _ refusal: String, doing: String, project: UUID?) async {
        let path = folder.root.path
        let key = FolderLeftAloneKey(folder: HydrangeaPathBytes.PathKey(path), doing: doing)
        let earlier = laneFoldersLeftAlone[key]
        // h3-sdk-fix-5-q1 (review sdk-2, S5): the reason may carry a path (an error's text); escaped and bounded here,
        // whatever the caller passed (a reason escaped already only has its backslashes doubled).
        let reason = HydrangeaPathBytes.printable(refusal, limit: 300)
        laneFoldersLeftAlone[key] = HydrangeaLaneApplyBlock(
            lane: "folder " + HydrangeaPathBytes.printable(path), projectUUID: project ?? Self.unknownProject,
            writerDeviceID: nil, path: path, opSeq: 0, reason: "\(doing) left alone: \(reason)", errno: nil,
            since: earlier?.since ?? environment.clock.now(), duringReset: false)
        if earlier == nil {
            await environment.log(
                "lanes: \(doing) of the lane folder \(HydrangeaPathBytes.printable(path)) left alone: \(reason)")
        }
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-2): a seed of `folder`'s tree as it stands (the open's baseline, a lease's
    /// re-pointed baseline, a tombstoned mirror's adoption), reached ONLY through the folder's own walk:
    /// - every `lstat`, `readlink` and read goes through descriptors reached from the anchor with no link followed
    ///   (h3-sdk-fix-6-r1: from the held root, below), so no content outside the lane's own folder can enter the
    ///   baseline, whatever is swapped in after the check;
    /// - the listing is git's, which needs the folder's PATH (`LaneCapturer.list`, run in HydrangeaCore's `GitRunner`):
    ///   the folder's identity through the walk is taken before it and after the seed, and the seed is discarded (nil)
    ///   when the two differ or the folder is no longer reached (so names git listed in another folder cannot stand in
    ///   the baseline either; a name that is not in the lane's own folder reads as absent anyway).
    /// `list` is the listing (a test seam; git's by default). Nil: discarded, nothing seeded.
    ///
    /// h3-sdk-fix-6-r1 (review sdk-3, F-6 and its cost): the folder's root is opened ONCE, by the walk, and HELD for the
    /// whole seed (`LaneFolder.heldTree()`): every read resolves from that descriptor, each directory opened once in its
    /// parent's (`LaneHeldTree`), so a seed costs about one `openat` per directory and, per file, an `fstatat` per
    /// folder level plus one `openat` and one `fstat` (it took a fresh walk from the anchor per call: ~30 opens per
    /// file). The before-and-after comparison is against the HELD root's identity: after git's listing (git needs the
    /// path) and again after the reads, the path must still name the held folder, else the seed is discarded. A swap of
    /// the path no longer matters for what is read (always the held folder); a swap put back while git listed can only
    /// change which NAMES are looked up in the held folder (a name that is not there reads as absent): a smaller
    /// baseline, never content of another folder. The capturer comes back with its file system closed: only its
    /// `entries` and the outcome are for use (every caller takes only those); a read through it fails `EBADF`.
    static func seedThroughFolder(
        _ folder: LaneFolder, key: HydrangeaLaneKey,
        list: @Sendable (String) async -> LaneListing = { await LaneCapturer.list(root: $0) }
    ) async -> (capturer: LaneCapturer, outcome: LaneSeedOutcome)? {
        let root = folder.root.path
        guard let held = folder.heldTree() else { return nil }
        defer { held.close() }
        let listing = await list(root)
        guard folder.identity() == held.identity else { return nil }
        var capturer = LaneCapturer(root: root, key: key, fileSystem: held)
        let outcome = capturer.seed(listing)
        guard folder.identity() == held.identity else { return nil }
        return (capturer, outcome)
    }

    /// `seedThroughFolder`, with one line when the seed is discarded (the folder changed while it was listed).
    private func seedFolder(
        _ folder: LaneFolder, key: HydrangeaLaneKey, doing: String
    ) async -> (capturer: LaneCapturer, outcome: LaneSeedOutcome)? {
        if let seeded = await Self.seedThroughFolder(folder, key: key) { return seeded }
        await environment.log(
            "lanes: \(doing) of the lane folder \(HydrangeaPathBytes.printable(folder.root.path)): its tree was not "
                + "taken as a baseline (the folder is not reached, or changed while it was listed)")
        return nil
    }

    /// Every left-alone record of the folder, once it is removed (a removal went through).
    private func clearFolderLeftAlone(_ folder: LaneFolder) {
        let bytes = HydrangeaPathBytes.PathKey(folder.root.path)
        laneFoldersLeftAlone = laneFoldersLeftAlone.filter { $0.key.folder != bytes }
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-4): the folder's record for `doing`, once that operation on it goes through
    /// (its folder check passes and it proceeds): the record said "left alone", which is no longer so. Cheap when
    /// there is none (one dictionary lookup), so every passing check calls it.
    private func clearFolderLeftAlone(_ folder: LaneFolder, doing: String) {
        guard !laneFoldersLeftAlone.isEmpty else { return }
        let bytes = HydrangeaPathBytes.PathKey(folder.root.path)
        laneFoldersLeftAlone[FolderLeftAloneKey(folder: bytes, doing: doing)] = nil
        // h3-sdk-fix-6-r1 (review sdk-3, S5-3): a passing folder check proves the folder is reached without a link NOW,
        // so the folder's records that said only that (`reachabilityChecks`) are false too, whichever operation made
        // them: a one-shot operation's record ("the transfer's attach", "the promotion") used to stay listed until the
        // same operation passed on the same folder again, or until restart. A removal's and a move's records may hold
        // another failure (or name the move's other folder) and stay until their own operation passes.
        guard Self.reachabilityChecks.contains(doing) else { return }
        laneFoldersLeftAlone = laneFoldersLeftAlone.filter {
            !($0.key.folder == bytes && Self.reachabilityChecks.contains($0.key.doing))
        }
    }

    /// The operations whose left-alone record only ever says "not reached without passing a link" (`folder.refusal`).
    private static let reachabilityChecks: Set<String> = [
        "opening", "the listing", "the worktree attach", "the transfer's attach", "the promotion",
    ]

    /// Removes a lane's tree (`LaneWorktree.remove` on the folder this node reaches without passing a link): false,
    /// with the folder left alone and reported, when it is reached through a link.
    @discardableResult
    private func removeLaneTree(_ tree: URL, repo: String?, project: UUID? = nil) async -> Bool {
        let folder = laneFolder(tree, repo: repo)
        if let refusal = await worktrees.remove(folder, repo: repo) {
            await noteFolderLeftAlone(folder, refusal, doing: "the removal", project: project)
            return false
        }
        clearFolderLeftAlone(folder)
        return true
    }

    /// Moves a lane's tree (`LaneWorktree.move` between two folders reached without passing a link); a refusal is
    /// reported and thrown, nothing moved.
    private func moveLaneTree(_ tree: URL, to destination: URL, repo: String?, project: UUID? = nil) async throws {
        let source = laneFolder(tree, repo: repo)
        let target = laneFolder(destination, repo: repo)
        do {
            try worktrees.move(source, to: target)
        } catch let refused as LaneFolderRefusal {
            await noteFolderLeftAlone(source, refused.description, doing: "the move", project: project)
            throw refused
        }
        // h3-sdk-fix-5-q1 (review sdk-2, B-4): the move went through: its record of the source goes.
        clearFolderLeftAlone(source, doing: "the move")
    }

    /// The one element, or nil when there are none or several (no guessing between them).
    private static func single(_ paths: [String]) -> String? {
        paths.count == 1 ? paths[0] : nil
    }

    /// A session ID as one path component: kept when it is plain, hex-encoded when it is not.
    static func directoryName(_ raw: String) -> String {
        HydrangeaLanePlacement.directoryName(raw)
    }

    static func describe(_ subject: LaneSubject) -> String {
        switch subject {
        case .session(let id): return "session \(id.rawValue)"
        case .projectRoot(let uuid, let writer): return "root \(uuid.uuidString)@\(writer)"
        case .lease(let id): return "lease \(id.uuidString)"
        }
    }
}

/// B9 W3: the session worktree mirrors a host follows and serves, for the Mesh Viewer
/// (`HydrangeaNode.laneMirrorReport`), with its lane counts.
public struct HydrangeaLaneMirrorReport: Sendable, Equatable {
    /// One mirror: the session its lane is followed (or served) under, its worktree's directory
    /// name, the other Mac (the owner it follows, or the follower it serves), and where it stands.
    public struct Entry: Sendable, Equatable, Identifiable {
        public enum State: String, Sendable, Equatable, CaseIterable {
            /// Followed from its owner.
            case following
            /// Kept, tree and cursor, but not followed now: its owner serves no mirror here, or
            /// turned it away for a while, or the project's key is not here.
            case held
            /// Every session of its worktree settled: tree kept, nothing followed.
            case setDown
            /// Not started: this Mac's volume holding it is low, or this Mac is strained.
            case waitingForDisk
            case waitingForStrain
            /// Owner side: served to the follower, or parked under the mirror ceiling.
            case serving
            case parked
        }

        public var sessionID: SessionID
        public var worktree: String
        public var peerDeviceID: String
        public var state: State
        /// Follower side: the tree is at the session's final path (else under `.lanes/`), and a
        /// locked worktree.
        public var atFinalPath: Bool
        public var locked: Bool
        /// Follower side: the mirror's tree on this Mac, for Reveal in Finder ("Mirrored here");
        /// nil for a mirror not started yet and on the serving side.
        public var treePath: String?

        public var id: String { "\(peerDeviceID)|\(sessionID.rawValue)" }

        public init(
            sessionID: SessionID, worktree: String, peerDeviceID: String, state: State,
            atFinalPath: Bool = false, locked: Bool = false, treePath: String? = nil
        ) {
            self.sessionID = sessionID
            self.worktree = worktree
            self.peerDeviceID = peerDeviceID
            self.state = state
            self.atFinalPath = atFinalPath
            self.locked = locked
            self.treePath = treePath
        }
    }

    /// The host's mirror switch as its follow loop last read it; nil before it could.
    public var switchOn: Bool?
    /// The mirrors this host keeps of other Macs' sessions, and those it serves them.
    public var followed: [Entry]
    public var served: [Entry]
    public var counts: HydrangeaLaneCounts

    public init(
        switchOn: Bool? = nil, followed: [Entry] = [], served: [Entry] = [],
        counts: HydrangeaLaneCounts = HydrangeaLaneCounts()
    ) {
        self.switchOn = switchOn
        self.followed = followed
        self.served = served
        self.counts = counts
    }
}

/// The lanes a host follows and serves, by role (B9 W3).
public struct HydrangeaLaneCounts: Sendable, Equatable {
    /// Session lanes followed as a standby's, and of them those staged at the final path; staged
    /// lanes set down.
    public var standby = 0
    public var staged = 0
    public var setDownStaged = 0
    /// Session lanes a lease grantor follows, root lanes, and leases' write-back lanes.
    public var lease = 0
    public var root = 0
    public var writeBack = 0
    /// Mirror lanes followed, of them those at their final path and those held; mirrors set down
    /// and mirrors waiting for disk or strain (followed or not yet).
    public var mirrors = 0
    public var mirrorsAtFinalPath = 0
    public var mirrorsHeld = 0
    public var mirrorsSetDown = 0
    public var mirrorsWaiting = 0
    /// Lanes served, and the mirror followers they serve, of them those parked.
    public var served = 0
    public var mirrorFollowers = 0
    public var mirrorFollowersParked = 0

    public init() {}
}
