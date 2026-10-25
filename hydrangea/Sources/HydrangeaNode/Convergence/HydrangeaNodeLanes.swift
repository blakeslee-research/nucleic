import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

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
/// 90 s coordinator then skips. Three missed keepalives (15 s) re-attach from the cursor; an
/// unassigned session, or one whose owner or generation moved, loses its lane.
/// An elected standby's lane is staged at the session's final path instead (B6 slice 2, the
/// host's `standbyStaging`): it adopts into what is there, parking a local version against what it
/// last applied, keeps the native file where the backend resumes it, and is set down, not removed,
/// when this host stops standing by.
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
    static let stallTimeout: TimeInterval = 15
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
    }

    private let environment: HydrangeaNodeLanesEnvironment
    private let worktrees = LaneWorktree()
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
    }

    private struct OutboxKey: Hashable {
        var subject: LaneSubject
        var peer: String
    }

    private struct Outbox {
        var token: UUID
        var continuation: AsyncStream<LaneFrame>.Continuation
        /// Frames queued and handed to the sink, for `waitForOutbox` (C5 P8).
        var queued = 0
        var sent = 0
        // Diagnostics only (`outboxDiagnostics`): nothing paces or sheds on these. Bytes are the
        // frames' sealed payload (`sealedOps` + `traceTail`); a frame of events counts as a frame
        // with no bytes, since sizing it would mean encoding it.
        var queuedBytes = 0
        var sentBytes = 0
        var peakPendingBytes = 0
        var peakPendingFrames = 0
    }

    /// Callers waiting for an outbox (by token) to hand off its frames up to a count.
    private var outboxWaiters: [UUID: [(count: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]

    private var served: [LaneSubject: Served] = [:]
    private var outboxes: [OutboxKey: Outbox] = [:]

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
        leaseParked = HydrangeaLeaseParkedEdits(
            root: environment.root.appendingPathComponent("lease-parked", isDirectory: true))
    }

    func start() {
        guard loopTask == nil else { return }
        stopped = false
        loopTask = Task { [weak self, clock = environment.clock, interval = environment.tickInterval] in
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
        for (_, stream) in served {
            stream.watch?.cancel()
            stream.flush?.cancel()
        }
        served.removeAll()
        for outbox in outboxes.values { outbox.continuation.finish() }
        outboxes.removeAll()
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
        if lastStreamed?.isEmpty == false { await environment.setStreamedSessions([]) }
        lastStreamed = nil
    }

    /// One pass: the frame handler, keepalives and scans for served lanes, and the follows. The
    /// timer calls it; a virtual-time test may call it directly.
    func tick() async {
        installedGeneration = await environment.installFrameHandler(installedGeneration)
        await resolveSource()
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
    }

    /// A `laneFollow` from `peer` (B5 §4.1). Returns once the follower is attached and its first
    /// frames are queued; they leave through `sink` in order.
    func serve(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        guard !peer.isRelay, !stopped else { return }
        let subject = request.subject
        if request.stop {
            detach(subject, peer: peer.deviceID)
            return
        }
        let path: String
        let ownerGeneration: UInt64?
        let key: HydrangeaLaneKey
        switch await resolve(request, peer: peer) {
        case .refused(let reason):
            _ = await sink(LaneFrame(subject: subject, epoch: 0, frameSeq: 0, end: LaneEnd(reason: reason)))
            return
        case .serve(let resolvedPath, let generation, let resolvedKey):
            path = resolvedPath
            ownerGeneration = generation
            key = resolvedKey
        }
        if let existing = served[subject],
            existing.path != path || existing.publisher.ownerGeneration != ownerGeneration
                || existing.publisher.sealer.keyGeneration != key.generation
        {
            // The worktree moved, the generation changed or the key rotated: a new epoch.
            tearDown(subject)
        }
        if served[subject] != nil {
            // Back within the grace: take in whatever changed since, so a replay reaches the tip.
            served[subject]?.idleSince = nil
            await flushNow(subject, scope: nil)
        }
        if served[subject] == nil {
            await startServing(subject, path: path, ownerGeneration: ownerGeneration, key: key)
        }
        guard served[subject] != nil else { return }
        openOutbox(subject, peer: peer.deviceID, sink: sink)
        let frames = served[subject]?.publisher.attach(
            peer: peer.deviceID, request: request, now: environment.clock.now()) ?? []
        enqueue(subject, peer: peer.deviceID, frames)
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
        let listing = await LaneCapturer.list(root: path)
        if served[subject] == nil, !stopped {
            guard let local = environment.localDeviceID() else { return }
            var publisher = LanePublisher(
                subject: subject, writerDeviceID: local, ownerGeneration: ownerGeneration,
                sealer: LaneSealer(key: key), capturer: LaneCapturer(root: path, key: key),
                log: LaneOpLog(epoch: nextEpoch(), maxOps: environment.ringOps))
            publisher.seed(listing)
            served[subject] = Served(
                publisher: publisher, path: path, lastScan: environment.clock.now(),
                lastValidated: environment.clock.now())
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
            guard let worktree = await environment.delegate.sessionWorktree(sessionID) else {
                return .refused(.sessionGone)
            }
            if let expected = request.ownerGeneration, let current = worktree.ownerGeneration,
                expected != current
            {
                return .refused(.ownerChanged)
            }
            let role = request.role.effective
            var authorized = false
            if role == .standby {
                let designated: String?
                if let named = worktree.standbyDeviceID {
                    designated = named
                } else {
                    designated = await environment.standbyDeviceID()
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
        var capturer = LaneCapturer(root: seen.replica.treeRoot.path, key: key)
        capturer.seed(await LaneCapturer.list(root: seen.replica.treeRoot.path))
        guard let follow = followed[subject], follow.role == .lease, !follow.frozen,
            !follow.promoted, follow.owner != owner || follow.ownerGeneration != generation
        else { return }
        follow.replica.adoptBaseline(capturer.entries.mapValues { $0 as LaneEntry? }, replacing: true)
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
        guard let follow = followed[.session(sessionID: session)], !follow.frozen, !follow.promoted,
            follow.replica.cursor != nil, !follow.replica.isResetting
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
        let frames = served[ack.subject]?.publisher.receive(
            ack, from: peer.deviceID, now: environment.clock.now()) ?? []
        enqueue(ack.subject, peer: peer.deviceID, frames)
        noteResets(ack.subject)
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
        let frames = served[subject]?.publisher.fence(
            stepIndex: stepIndex, transcriptSeq: transcriptSeq ?? sentSeq, checkpoint: checkpoint,
            nativeCut: nativeCut, now: environment.clock.now()) ?? [:]
        deliver(subject, frames)
    }

    // Back-pressure pacing (the 2026-10-22 backlog-shed loop). A follower's connection holds its
    // lane frames while that connection's backlog is above its high-water mark (the sink waits),
    // so a deep outbox means a slow link. A pump produces native bytes and transcript events
    // only for followers whose outbox holds at most `outboxWindow` unsent frames (the shard
    // fetch's 4-frame window), and at most about a window's worth per pump; what it leaves goes
    // out on the next pump, from the native tail's offset and the follower's transcript cursor.
    // The next pump comes as soon as a paced follower's outbox drains (`resumePacedPump`), so a
    // fast link is not held to the 1 s tick. File ops, fences and keepalives are never held back.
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
        let location = await environment.delegate.nativeTranscript(sessionID)
        if location != nil, var native = served[subject]?.native {
            // The native ops go to every follower alike, so the slowest outbox paces them.
            let peers = served[subject]?.publisher.followers.keys.map { $0 } ?? []
            if peers.contains(where: { outboxDepth(subject, peer: $0) > Self.outboxWindow }) {
                paced = true
            } else {
                let ops = native.poll(location, maxBytes: Self.nativeBytesPerPump)
                served[subject]?.native = native
                if Self.appendedBytes(ops) >= Self.nativeBytesPerPump { paced = true }
                let frames = served[subject]?.publisher.publish(
                    ops: ops, now: environment.clock.now()) ?? [:]
                deliver(subject, frames)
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
            if outboxDepth(subject, peer: peer) > Self.outboxWindow {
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
            let frames = served[subject]?.publisher.transcriptFrames(
                for: peer, events: events, revert: revert, now: environment.clock.now()) ?? []
            enqueue(subject, peer: peer, frames)
            if let seq = served[subject]?.publisher.transcriptCursors[peer]?.afterSeq {
                highest = max(highest ?? 0, seq)
            }
            for event in events {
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
        guard served[subject]?.publisher.wantsTraceTail == true,
            let tail = await environment.traceTail(sessionID), tail.sessionID == sessionID
        else { return }
        let frames = served[subject]?.publisher.traceTailFrames(
            tail, now: environment.clock.now()) ?? [:]
        deliver(subject, frames)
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
        guard let location, let length = step.durability.byteOffset,
            let handle = try? FileHandle(forReadingFrom: location.url)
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
    /// followers' outboxes (`pumpSession`), not as one burst of the whole file.
    private func noteResets(_ subject: LaneSubject) {
        guard let stream = served[subject], stream.publisher.stats.resets != stream.resetsSeen
        else { return }
        served[subject]?.resetsSeen = stream.publisher.stats.resets
        served[subject]?.native = LaneNativeTail()
    }

    private func serveTick() async {
        let now = environment.clock.now()
        for subject in Array(served.keys) {
            // Before any capture: a session that went away (archived, moving, its worktree gone)
            // must end its stream, not stream the removal of every file.
            if case .session(let sessionID) = subject, let stream = served[subject],
                now.timeIntervalSince(stream.lastValidated) >= Self.scanInterval
            {
                served[subject]?.lastValidated = now
                let worktree = await environment.delegate.sessionWorktree(sessionID)
                var reason: LaneEndReason?
                if worktree == nil || worktree?.path != served[subject]?.path {
                    reason = .sessionGone
                } else if worktree?.ownerGeneration != served[subject]?.publisher.ownerGeneration {
                    reason = .ownerChanged
                }
                if let reason {
                    end(subject, reason: reason)
                    continue
                }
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
                tearDown(subject)
                continue
            }
            if case .session(let sessionID) = subject { await pumpSession(sessionID) }
            await tickImplicitLocks(subject)
            let frames = served[subject]?.publisher.keepalives(now: environment.clock.now()) ?? [:]
            deliver(subject, frames)
        }
    }

    private func startWatch(_ subject: LaneSubject, path: String) {
        guard let source else { return }
        // A lane lists its tree through git, which never reads a nested working tree's files: a
        // shared source leaves another watch's tree under this one out of this stream.
        let stream = source.changes(
            under: path, options: HydrangeaTreeWatchOptions(excludesNestedWatches: true))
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
            let paths = batch.map(\.path).filter {
                !$0.isEmpty && !HydrangeaTreeChange.isGitInternal($0)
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
            served[subject]?.flush = Task<Void, Never> { [weak self] in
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
        // One listing per served lane would otherwise run at once; the gate bounds them.
        let listing = await LaneCaptureGate.shared.run {
            await LaneCapturer.list(root: path, scope: scope)
        }
        guard served[subject] != nil else { return }
        // Phase 4: a root lane streams a device-user edit only while this device holds the
        // path's implicit lock. An edit it cannot take stays out of the lane (parked).
        var withheld: Set<String> = []
        if case .projectRoot(let namespace, _) = subject,
            let locks = await implicitLocks(for: namespace),
            let changed = served[subject]?.publisher.changedPaths(listing), !changed.isEmpty
        {
            withheld = await locks.authorize(changed).parked
            guard served[subject] != nil else { return }
        }
        // A leased workspace's write-back lane keeps a guest version a forward frame replaced
        // (C5 §8.17) in its shadow until the owner's first reset has carried it.
        if case .lease = subject {
            withheld.formUnion(leasePreserved[subject] ?? [])
            withheld.formUnion(leaseProvisional[subject] ?? [])
        }
        let frames = served[subject]?.publisher.publish(
            listing, withholding: withheld, now: environment.clock.now()) ?? [:]
        deliver(subject, frames)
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
    func discardParkedEdit(_ namespace: UUID, path: String) async -> DiscardOutcome {
        guard let locks = implicitLockSets[namespace], await locks.isParked(path),
            let subject = rootSubject(namespace), let stream = served[subject]
        else { return .notParked }
        let root = stream.path
        let capturer = stream.publisher.capturer
        let log = stream.publisher.log
        let full = (root as NSString).appendingPathComponent(path)
        let fm = FileManager.default
        guard let entry = capturer.entries[path] else {
            // Not in the lane: a file only this edit made. Gone with the edit.
            try? fm.removeItem(atPath: full)
            return await locks.discard(path) ? .discarded : .notParked
        }
        switch entry.kind {
        case .symlink:
            guard let target = entry.target else { return .laneVersionUnavailable }
            try? fm.removeItem(atPath: full)
            try? fm.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            guard (try? fm.createSymbolicLink(atPath: full, withDestinationPath: target)) != nil
            else { return .laneVersionUnavailable }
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
            let temp = full + ".hydrangea-reseat"
            do {
                try fm.createDirectory(
                    atPath: (full as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true)
                try bytes.write(to: URL(fileURLWithPath: temp))
                try fm.setAttributes(
                    [.posixPermissions: entry.executable ? 0o755 : 0o644], ofItemAtPath: temp)
                // rename(2) replaces the edited file in one step, and leaves it alone on failure.
                guard rename(temp, full) == 0 else {
                    try? fm.removeItem(atPath: temp)
                    return .laneVersionUnavailable
                }
            } catch {
                try? fm.removeItem(atPath: temp)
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
        guard let result = try? await GitRunner().runRedirected(
            ["cat-file", "blob", "HEAD:\(path)"], in: root, stdoutFile: scratch, timeout: 30),
            result.ok, let data = FileManager.default.contents(atPath: scratch.path),
            HydrangeaLaneKey.digest(data) == entry.digest
        else { return nil }
        return data
    }

    private func deliver(_ subject: LaneSubject, _ frames: [String: [LaneFrame]]) {
        for (peer, list) in frames { enqueue(subject, peer: peer, list) }
    }

    private func enqueue(_ subject: LaneSubject, peer: String, _ frames: [LaneFrame]) {
        let key = OutboxKey(subject: subject, peer: peer)
        guard let outbox = outboxes[key] else { return }
        outboxes[key]?.queued += frames.count
        noteOutboxEnqueued(key, frames)
        for frame in frames { outbox.continuation.yield(frame) }
    }

    /// The payload bytes a frame holds in memory while it waits in an outbox.
    private static func outboxPayloadBytes(_ frame: LaneFrame) -> Int {
        (frame.sealedOps?.count ?? 0) + (frame.traceTail?.count ?? 0)
    }

    private func noteOutboxEnqueued(_ key: OutboxKey, _ frames: [LaneFrame]) {
        guard var outbox = outboxes[key] else { return }
        outbox.queuedBytes += frames.reduce(0) { $0 + Self.outboxPayloadBytes($1) }
        outbox.peakPendingBytes = max(outbox.peakPendingBytes, outbox.queuedBytes - outbox.sentBytes)
        outbox.peakPendingFrames = max(outbox.peakPendingFrames, outbox.queued - outbox.sent)
        outboxes[key] = outbox
    }

    /// Every open outbox's depth and high-water marks, for the process footprint line.
    func outboxDiagnostics() -> [HydrangeaLaneOutboxSnapshot] {
        outboxes.map { key, outbox in
            HydrangeaLaneOutboxSnapshot(
                lane: Self.outboxLaneLabel(key.subject), peer: String(key.peer.prefix(16)),
                pendingFrames: outbox.queued - outbox.sent,
                pendingBytes: outbox.queuedBytes - outbox.sentBytes,
                queuedBytes: outbox.queuedBytes, sentBytes: outbox.sentBytes,
                peakPendingFrames: outbox.peakPendingFrames,
                peakPendingBytes: outbox.peakPendingBytes)
        }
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
        outboxes[OutboxKey(subject: subject, peer: peer)].map { $0.queued - $0.sent } ?? 0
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

    private func openOutbox(
        _ subject: LaneSubject, peer: String, sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) {
        let key = OutboxKey(subject: subject, peer: peer)
        outboxes[key]?.continuation.finish()
        let token = UUID()
        let (stream, continuation) = AsyncStream<LaneFrame>.makeStream()
        outboxes[key] = Outbox(token: token, continuation: continuation)
        Task { [weak self] in
            for await frame in stream {
                if await sink(frame) {
                    await self?.outboxSent(key, token: token, bytes: Self.outboxPayloadBytes(frame))
                    continue
                }
                await self?.sinkClosed(key, token: token)
                break
            }
            await self?.outboxEnded(token)
        }
    }

    private func outboxSent(_ key: OutboxKey, token: UUID, bytes: Int) {
        guard outboxes[key]?.token == token, let sent = outboxes[key].map({ $0.sent + 1 }) else {
            return
        }
        outboxes[key]?.sent = sent
        outboxes[key]?.sentBytes += bytes
        resumePacedPump(key)
        guard var waiters = outboxWaiters[token] else { return }
        for waiter in waiters where waiter.count <= sent { waiter.continuation.resume() }
        waiters.removeAll { $0.count <= sent }
        outboxWaiters[token] = waiters.isEmpty ? nil : waiters
    }

    /// The outbox is gone (finished, replaced or its sink closed): nobody waits on it any more.
    private func outboxEnded(_ token: UUID) {
        for waiter in outboxWaiters.removeValue(forKey: token) ?? [] { waiter.continuation.resume() }
    }

    /// Waits until every frame queued so far for `subject` has been handed to its sinks.
    private func waitForOutboxes(_ subject: LaneSubject) async {
        for key in outboxes.keys where key.subject == subject {
            // Read afresh after every wait: an outbox replaced or closed meanwhile has no waiter.
            guard let outbox = outboxes[key], outbox.sent < outbox.queued else { continue }
            await withCheckedContinuation { continuation in
                outboxWaiters[outbox.token, default: []].append((outbox.queued, continuation))
            }
        }
    }

    private func sinkClosed(_ key: OutboxKey, token: UUID) {
        guard outboxes[key]?.token == token else { return }
        detach(key.subject, peer: key.peer)
    }

    private func detach(_ subject: LaneSubject, peer: String) {
        outboxes.removeValue(forKey: OutboxKey(subject: subject, peer: peer))?.continuation.finish()
        served[subject]?.publisher.detach(peer: peer)
        // A lane with no follower is not watched: its owner pays nothing beyond phase 2.
        if served[subject]?.publisher.isEmpty == true, served[subject]?.idleSince == nil {
            served[subject]?.idleSince = environment.clock.now()
        }
        refreshTapWatch()
    }

    /// Tells every follower the stream is over, then drops it.
    private func end(_ subject: LaneSubject, reason: LaneEndReason) {
        guard let stream = served[subject] else { return }
        for peer in stream.publisher.followers.keys {
            enqueue(subject, peer: peer, [LaneFrame(
                subject: subject, epoch: stream.publisher.cursor.epoch, frameSeq: 0,
                ownerGeneration: stream.publisher.ownerGeneration, end: LaneEnd(reason: reason))])
        }
        tearDown(subject)
    }

    private func tearDown(_ subject: LaneSubject) {
        guard let stream = served.removeValue(forKey: subject) else { return }
        stream.watch?.cancel()
        stream.flush?.cancel()
        if case .projectRoot(let namespace, _) = subject {
            // Nobody streams this root any more: its implicit holds go back now.
            Task { [weak self] in await self?.releaseImplicitLocks(namespace) }
        }
        for key in outboxes.keys where key.subject == subject {
            outboxes.removeValue(forKey: key)?.continuation.finish()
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
    }

    private func desiredFollows() async -> [LaneSubject: Desired] {
        let local = environment.localDeviceID()
        let pin = await environment.standbyDeviceID()
        var desired: [LaneSubject: Desired] = [:]
        let projects = await environment.delegate.convergenceProjects()
        if local != nil {
            // B6: the owner's summary names the session's elected standby; a summary naming none
            // falls back to this host's "Standby Mac" (B5).
            let candidates = await environment.delegate.standbyCandidates()
            standbyCandidateSessions = Set(candidates.map(\.sessionID))
            for candidate in candidates where candidate.designates(local, pin: pin) {
                guard let projectUUID = candidate.projectUUID else { continue }
                let repo = projects.first { $0.namespaces.contains(projectUUID) }?.rootPath
                desired[.session(sessionID: candidate.sessionID)] = Desired(
                    owner: candidate.ownerDeviceID, projectUUID: projectUUID,
                    ownerGeneration: candidate.ownerGeneration, repo: repo,
                    branch: candidate.branch, role: .standby,
                    elected: candidate.standbyDeviceID != nil && candidate.standbyDeviceID == local)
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
        return desired
    }

    private func followTick() async {
        let now = environment.clock.now()
        let desired = await desiredFollows()
        for (subject, follow) in followed {
            if follow.promoted, case .session(let id) = subject,
                let adopted = promotions[id]?.adopted,
                !FileManager.default.fileExists(atPath: adopted.worktree.path)
            {
                // The activation failed and its cleanup removed the adopted worktree: start over
                // from a fresh lane (a reset) at the next pass.
                promotions[id] = nil
                forget(subject)
                continue
            }
            if follow.frozen && !follow.promoted { continue }
            let wanted = desired[subject]
            // A staged lane whose owner no longer names this host is set down (B6 slice 2).
            let demoted = follow.staging != nil && wanted?.elected != true
            guard wanted?.owner != follow.owner
                || wanted?.ownerGeneration != follow.ownerGeneration || demoted
            else { continue }
            if follow.promoted {
                // Adopted and activated here: the lane is the session's worktree now.
                if case .session(let id) = subject { promotions[id] = nil }
                forget(subject)
                continue
            }
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: follow.role, stop: true), follow.owner)
            if follow.staging != nil {
                setDown(subject)
                await environment.log(
                    "lanes: stopped following \(Self.describe(subject)); its staged tree stays at "
                        + follow.replica.treeRoot.path)
                continue
            }
            await discard(subject)
            await environment.log("lanes: stopped following \(Self.describe(subject))")
        }
        await collectSetDownStaged()
        let connected = desired.isEmpty ? [] : await environment.connectedPeerIDs()
        for subject in desired.keys.sorted(by: { Self.describe($0) < Self.describe($1) }) {
            let wanted = desired[subject]!
            if followed[subject] == nil {
                guard await open(subject, wanted) else { continue }
            }
            guard var follow = followed[subject], !follow.frozen, !follow.promoted else { continue }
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
            } else if now.timeIntervalSince(follow.lastFrameAt) > Self.stallTimeout {
                stats.stallReattaches += 1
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
    }

    private func open(_ subject: LaneSubject, _ wanted: Desired) async -> Bool {
        guard let key = await environment.laneKey(wanted.projectUUID, nil),
            followed[subject] == nil
        else { return false }
        let replica: LaneReplica
        var staged: (staging: HydrangeaStandbyStaging, generation: UInt64)?
        switch subject {
        case .session(let sessionID):
            if let placed = await stagedReplica(sessionID, wanted) {
                // B6 slice 2: at the session's final path, adopting into what is there.
                replica = placed.replica
                staged = (placed.staging, placed.generation)
                break
            }
            let (treeRoot, stateRoot) = await laneDirectories(
                project: wanted.projectUUID, session: sessionID, repo: wanted.repo)
            replica = LaneReplica(
                subject: subject, treeRoot: treeRoot, stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(journal: true))
        case .projectRoot(let uuid, let writer):
            guard let tree = wanted.tree else { return false }
            let stateRoot = environment.root.appendingPathComponent("roots")
                .appendingPathComponent(Self.directoryName("\(uuid.uuidString)-\(writer)"))
            replica = LaneReplica(
                subject: subject, treeRoot: tree, stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(
                    backupRoot: stateRoot.appendingPathComponent("backup"),
                    followerPolicy: environment.followerPolicy(subject)))
        case .lease(let leaseID):
            // A lease's write-back, into the session's own worktree (C5): a tree the owner edits,
            // so the replica adopts what it receives against the owner's published state (P8): a
            // guest write to a path the owner also changed is parked, never written over the
            // owner's version. Parked versions sit beside the lane's state, not in it: the state
            // goes with the lease, they stay.
            guard let tree = wanted.tree else { return false }
            let stateRoot = environment.root.appendingPathComponent("leases")
                .appendingPathComponent(leaseID.uuidString)
            replica = LaneReplica(
                subject: subject, treeRoot: tree, stateRoot: stateRoot, cache: chunkCache(),
                options: LaneReplicaOptions(parkRoot: leaseParked.parkRoot(leaseID)))
        }
        // A write-back lane's baseline is the owner's published state, taken before its attach.
        if replica.needsSeed, replica.options.parkRoot == nil {
            // Files already there (a root checkout, or a lane from an earlier run): the first
            // reset rewrites only what differs.
            var capturer = LaneCapturer(root: replica.treeRoot.path, key: key)
            capturer.seed(await LaneCapturer.list(root: replica.treeRoot.path))
            replica.seed(capturer.entries)
        }
        replica.setOwnerGeneration(wanted.ownerGeneration)
        guard followed[subject] == nil else { return false }
        followed[subject] = Followed(
            owner: wanted.owner, replica: replica, sealer: LaneSealer(key: key),
            projectUUID: wanted.projectUUID, ownerGeneration: wanted.ownerGeneration,
            repo: wanted.repo, branch: wanted.branch, role: wanted.role,
            writeBackSession: wanted.writeBackSession)
        if let staged {
            followed[subject]?.staging = staged.staging
            followed[subject]?.workspaceGeneration = staged.generation
        }
        if case .lease = subject, replica.cursor != nil {
            // Resumed from an earlier run: the owner's whole published state joins the baseline
            // as the grantor acks it.
            followed[subject]?.published = [:]
        }
        return true
    }

    private func attach(_ subject: LaneSubject) async {
        guard let follow = followed[subject], !follow.frozen else { return }
        var transcript: LaneTranscriptCursor?
        if case .session(let id) = subject, follow.role == .standby,
            let held = await environment.mirror?.held(id)
        {
            transcript = LaneTranscriptCursor(afterSeq: held.seq, revertEpoch: held.epoch)
        }
        let request = LaneFollowRequest(
            subject: subject, role: follow.role, ownerGeneration: follow.ownerGeneration,
            cursor: follow.replica.cursor, transcript: transcript,
            wantsCheckpoints: follow.role == .standby)
        let sent = await environment.sendFollow(request, follow.owner)
        guard followed[subject] != nil else { return }
        followed[subject]?.attached = sent
        followed[subject]?.endedAt = nil
        followed[subject]?.transcriptStreaming = sent && transcript != nil
        if sent {
            followed[subject]?.lastFrameAt = environment.clock.now()
            stats.attaches += 1
        }
    }

    /// A frame from `peer`. Ignored unless it is the owner this host follows the subject from.
    func receive(_ frame: LaneFrame, from peer: String) async {
        guard let follow = followed[frame.subject], follow.owner == peer, !follow.frozen else {
            return
        }
        if let generation = frame.ownerGeneration, let expected = follow.ownerGeneration,
            generation != expected
        {
            return
        }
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
        let receipt = follow.replica.receive(frame, sealer: sealer) { accepted in
            guard streaming, let wanted = accepted.transcriptSeq else { return true }
            return heldNow >= wanted
        }
        if case .session = frame.subject, !leaseProvisional.isEmpty {
            settleGuestWritePreservation(follow.replica.treeRoot, touched: receipt.touched)
        }
        if let reason = receipt.ended {
            followed[frame.subject]?.attached = false
            followed[frame.subject]?.endedAt = environment.clock.now()
            followed[frame.subject]?.transcriptStreaming = false
            stats.ends.append(reason)
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) ended by \(peer): \(reason.rawValue)")
            return
        }
        if receipt.accepted != nil { stats.checkpointsAccepted += 1 }
        if !receipt.backedUp.isEmpty {
            stats.localBackups += receipt.backedUp.count
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) backed up local "
                    + receipt.backedUp.joined(separator: ", "))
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
            if receipt.resetRequired { follow.replica.dropCursor() }
            if receipt.resetRequired, case .lease = frame.subject {
                // A write-back reset is adopted against a fresh baseline: the next pass takes it
                // once the grantor has caught up, then attaches.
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
                lines.append(item.logLine)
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
    /// its HEAD with the base afterwards.
    private func attachWorktreeIfDue(_ subject: LaneSubject) async {
        guard case .session(let id) = subject, let follow = followed[subject], !follow.frozen,
            let repo = follow.repo, let base = follow.replica.state.base, !follow.replica.isResetting,
            follow.replica.cursor != nil
        else { return }
        let lane = follow.replica.treeRoot
        if LaneWorktree.isAttached(lane) {
            if await worktrees.head(lane) != base { _ = await worktrees.moveHead(lane, to: base) }
            return
        }
        if await worktrees.attach(lane, repo: repo, base: base, name: Self.directoryName(id.rawValue)) {
            stats.worktreesAttached += 1
            await environment.log("lanes: \(Self.describe(subject)) is a worktree of \(repo)")
        }
    }

    /// The follower's lane for a subject. Read by tests and the drills.
    func replica(_ subject: LaneSubject) -> LaneReplica? { followed[subject]?.replica }

    /// Session lanes whose first reset completed at the generation they follow: what this host
    /// publishes as standby coverage (B5 §5.1).
    var laneCoverage: [HydrangeaStandbyCoverage] {
        var result: [HydrangeaStandbyCoverage] = []
        for (subject, follow) in followed {
            // A lease's checkout is no standby: it is never promoted and covers nothing.
            guard case .session(let id) = subject, follow.role != .lease,
                let generation = follow.ownerGeneration,
                follow.replica.cursor != nil || follow.frozen
            else { continue }
            result.append(HydrangeaStandbyCoverage(
                sessionID: id, ownerDeviceID: follow.owner, ownerGeneration: generation))
        }
        return HydrangeaStandbyCoverage.normalized(result)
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
        for (subject, follow) in followed where follow.role != .lease {
            if case .session(let id) = subject { held.insert(id) }
        }
        return HydrangeaLaneCoverageState(covered: laneCoverage, held: held)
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
        let current = laneCoverage
        guard current != lastReady else { return }
        lastReady = current
        await environment.readinessChanged()
    }

    private func discard(_ subject: LaneSubject) async {
        if case .projectRoot(let namespace, let writer) = subject {
            // The lane's files stay in the root: its marker must say so before the lane is gone.
            await flushRootMarker(namespace, writer: writer)
        }
        guard let follow = followed.removeValue(forKey: subject) else { return }
        if case .session = subject {
            await worktrees.remove(follow.replica.treeRoot, repo: follow.repo)
        }
        // A root lane's tree is the project's own checkout: only the lane's state goes.
        try? FileManager.default.removeItem(at: follow.replica.stateRoot)
    }

    /// Drops a promoted lane's bookkeeping; its tree is the session's worktree now.
    private func forget(_ subject: LaneSubject) {
        guard let follow = followed.removeValue(forKey: subject) else { return }
        try? FileManager.default.removeItem(at: follow.replica.stateRoot)
    }

    // MARK: - Staging at the final path (B6 slice 2)

    /// What a staged lane's state directory records beside `lane.json`: the tree it is the state
    /// of, and that tree's workspace generation.
    private struct StagingRecord: Codable, Equatable {
        var treePath: String
        var workspaceGeneration: UInt64

        static func read(_ stateRoot: URL) -> StagingRecord? {
            guard let data = try? Data(contentsOf: stateRoot.appendingPathComponent("staging.json"))
            else { return nil }
            return try? JSONDecoder().decode(StagingRecord.self, from: data)
        }

        func write(_ stateRoot: URL) {
            try? FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(self) else { return }
            try? data.write(to: stateRoot.appendingPathComponent("staging.json"), options: .atomic)
        }
    }

    /// A staged lane's state: apart from unstaged lanes' (`lanes/`), so the two never read each
    /// other's cursor against the wrong tree.
    private func stagedStateRoot(_ session: SessionID) -> URL {
        environment.root.appendingPathComponent("staged", isDirectory: true)
            .appendingPathComponent(Self.directoryName(session.rawValue), isDirectory: true)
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
        let stateRoot = stagedStateRoot(session)
        var record = StagingRecord.read(stateRoot)
        var generation = record?.workspaceGeneration ?? 0
        if let held = record, held.treePath != tree.path {
            // Staged elsewhere before (the host moved its worktrees): that lane goes, set aside
            // if it kept a local version, and this one starts over.
            await removeStagedTree(session, SetDownLane(
                tree: URL(fileURLWithPath: held.treePath), stateRoot: stateRoot, repo: wanted.repo))
            record = nil
        }
        let treeThere = fm.fileExists(atPath: tree.path)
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
        let replica = LaneReplica(
            subject: .session(sessionID: session), treeRoot: tree, stateRoot: stateRoot,
            cache: chunkCache(),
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
        guard let bytes = fm.contents(atPath: source.path) else { return }
        let existing = fm.contents(atPath: placement.url.path)
        if existing != bytes {
            try? fm.createDirectory(
                at: placement.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let existing, !existing.isEmpty, existing.count < bytes.count,
                bytes.starts(with: existing),
                let handle = try? FileHandle(forWritingTo: placement.url)
            {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: bytes.subdata(in: existing.count..<bytes.count))
                try? handle.close()
            } else {
                guard (try? bytes.write(to: placement.url, options: .atomic)) != nil else { return }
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

    /// Set-down staged lanes of sessions the ledger no longer offers at all go.
    private func collectSetDownStaged() async {
        guard let offered = standbyCandidateSessions else { return }
        for (session, lane) in setDownStaged
        where !offered.contains(session) && followed[.session(sessionID: session)] == nil {
            setDownStaged[session] = nil
            await removeStagedTree(session, lane)
        }
    }

    /// Removes a staged lane no longer wanted, state and tree. A tree in which the lane kept a
    /// local version is moved aside whole under `<convergence>/standby-set-aside/` instead, and
    /// unlinked from git, so nothing local is lost.
    private func removeStagedTree(_ session: SessionID, _ lane: SetDownLane) async {
        let fm = FileManager.default
        if stagedParked[session]?.isEmpty == false, fm.fileExists(atPath: lane.tree.path) {
            let aside = environment.root.appendingPathComponent("standby-set-aside", isDirectory: true)
                .appendingPathComponent(
                    "\(Self.directoryName(session.rawValue))-"
                        + "\(Int(environment.clock.now().timeIntervalSince1970 * 1000))")
            if (try? worktrees.move(lane.tree, to: aside)) != nil {
                // A plain directory now: its `gitdir:` administrative entry goes with the link.
                let link = aside.appendingPathComponent(".git")
                if let text = try? String(contentsOf: link, encoding: .utf8),
                    let line = text.split(separator: "\n").first, line.hasPrefix("gitdir:")
                {
                    let admin = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    if !admin.isEmpty { try? fm.removeItem(atPath: admin) }
                }
                try? fm.removeItem(at: link)
                if let repo = lane.repo {
                    _ = try? await GitRunner().run(["worktree", "prune"], in: repo, timeout: 60)
                }
                await environment.log(
                    "lanes: session \(session.rawValue)'s staged tree kept a local version; "
                        + "moved aside to \(aside.path)")
            } else {
                await worktrees.remove(lane.tree, repo: lane.repo)
            }
        } else {
            await worktrees.remove(lane.tree, repo: lane.repo)
        }
        try? fm.removeItem(at: lane.stateRoot)
    }

    /// An arriving transfer of a session needs its final path (B6 slice 2, through
    /// `HydrangeaStagedLaneYieldingRepository`): a staged lane there stops following and makes
    /// way, removed or (holding a local version it parked) moved aside, and the session is not
    /// staged again at this owner generation. False when no staged lane holds `url`.
    func yieldStagedLane(at url: URL) async -> Bool {
        let path = url.standardizedFileURL.path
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
        return false
    }

    /// Where `session`'s lane is staged at its final path, while it is followed staged.
    func stagedTree(_ session: SessionID) -> URL? {
        guard let follow = followed[.session(sessionID: session)], follow.staging != nil else {
            return nil
        }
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
    func promote(
        _ sessionID: SessionID, ownerGeneration: UInt64?, repoPath: String?, destination: URL,
        branch: String?, rollBackToCheckpoint: Bool, nativePlacement: URL?
    ) async -> Result<HydrangeaLanePromotion, PromotionRefusal> {
        let subject = LaneSubject.session(sessionID: sessionID)
        guard let follow = followed[subject], !follow.promoted, follow.role != .lease else {
            return .failure(.noLane)
        }
        if let ownerGeneration, follow.ownerGeneration != ownerGeneration {
            return .failure(.wrongGeneration(follow.ownerGeneration))
        }
        guard let repo = repoPath ?? follow.repo else { return .failure(.noCheckout) }
        var rollBackToCheckpoint = rollBackToCheckpoint
        if rollBackToCheckpoint, follow.parkedSinceCheckpoint {
            // The undo journal never saw a parked path: a rollback across it is not exact.
            rollBackToCheckpoint = false
            await environment.log(
                "lanes: \(Self.describe(subject)) parked a local version since its checkpoint; "
                    + "promoting at its tip")
        }
        // Freeze: no frame applies and nothing re-attaches from here on.
        followed[subject]?.frozen = true
        followed[subject]?.attached = false
        followed[subject]?.transcriptStreaming = false
        _ = await environment.sendFollow(
            LaneFollowRequest(subject: subject, role: .standby, stop: true), follow.owner)
        let location = await environment.delegate.nativeTranscript(sessionID)
        let request = HydrangeaLaneAdoption.Request(
            replica: follow.replica, repoPath: repo, destination: destination,
            branch: branch ?? follow.branch ?? "nucleic/\(sessionID.rawValue)",
            ownerDeviceID: follow.owner, rollBackToCheckpoint: rollBackToCheckpoint,
            nativePlacement: nativePlacement,
            nativeRelativePath: location?.relativePath
                ?? follow.replica.state.checkpoint?.nativeBoundary?.relativePath
                ?? Self.single(follow.replica.nativeRelativePaths),
            worktreeName: Self.directoryName(sessionID.rawValue))
        do {
            let adopted = try await HydrangeaLaneAdoption().adopt(request)
            let promotion = HydrangeaLanePromotion(sessionID: sessionID, adopted: adopted)
            promotions[sessionID] = promotion
            followed[subject]?.promoted = true
            stats.promotions += 1
            await environment.log(
                "lanes: promoted \(Self.describe(subject)) to \(destination.path)"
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
        let subject = LaneSubject.session(sessionID: sessionID)
        guard let follow = followed[subject] else { return }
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
            await worktrees.remove(defaultTree, repo: repo)
            try? FileManager.default.removeItem(at: state)
            stats.relocatedLanes += 1
            await environment.log(
                "lanes: session \(session.rawValue)'s lane moved to \(placed.path); rebuilding it")
        }
        return (placed, state)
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
