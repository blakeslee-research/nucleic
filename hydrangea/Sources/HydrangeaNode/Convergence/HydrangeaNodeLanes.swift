import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

/// What `HydrangeaNodeLanes` runs on. The node builds it from its own ports (key custody, the
/// client runtime, configuration); tests build it from fakes on a virtual clock.
struct HydrangeaNodeLanesEnvironment: Sendable {
    var clock: HydrangeaNodeClock
    var delegate: any HydrangeaConvergenceHostDelegate
    var localDeviceID: @Sendable () -> String?
    /// The "Standby Mac" setting: the standby a session has when its summary names none.
    var standbyDeviceID: @Sendable () async -> String?
    /// The lane key for a project: its current key generation, or nil when this host lacks it.
    var laneKey: @Sendable (UUID) async -> HydrangeaLaneKey?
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
    /// The op ring's length; the drills shrink it to force a reset.
    var ringOps: Int = LaneOpLog.defaultMaxOps
    var tickInterval: Duration = .seconds(1)
}

/// Live lanes in the node (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.2, §3.5, §4.1;
/// wave 2): the owner's lane server and the standby's lane follower on one actor.
///
/// **Serving.** A `laneFollow` for a session subject is served only to the session's designated
/// standby (its summary's `standbyDeviceID`, else this host's "Standby Mac") asking as `.standby`,
/// or to a C5 lease holder asking as `.lease`, over a direct path with control scope; anyone
/// else gets `end: notDesignated`. A root subject is served to any paired direct peer, for a
/// root this host writes. A served lane is watched only while it has a follower:
/// - every watcher batch settles after 150 ms quiet (1 s at most) and goes out as one capture;
///   without a watcher the tree is scanned every 2 s;
/// - `noteStepCheckpoint` and `noteSessionSettled` flush the tree, then send a step fence;
/// - a follower nothing reached for 5 s gets a keepalive.
///
/// **Following.** While this host is the configured standby, it follows the lane of every peer
/// session its ledger offers (`standbyCandidates`), from its cursor when it has one. Three missed
/// keepalives (15 s) re-attach from the cursor; an unassigned session, or one whose owner or
/// generation moved, loses its lane.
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

    struct Stats: Sendable, Equatable {
        var attaches = 0
        var stallReattaches = 0
        var checkpointsAccepted = 0
        var ends: [LaneEndReason] = []
    }

    private let environment: HydrangeaNodeLanesEnvironment
    private var loopTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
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
    }

    private struct OutboxKey: Hashable {
        var subject: LaneSubject
        var peer: String
    }

    private struct Outbox {
        var token: UUID
        var continuation: AsyncStream<LaneFrame>.Continuation
    }

    private var served: [LaneSubject: Served] = [:]
    private var outboxes: [OutboxKey: Outbox] = [:]

    // Following.
    private struct Followed {
        var owner: String
        var replica: LaneReplica
        var sealer: LaneSealer
        var ownerGeneration: UInt64?
        var attached = false
        var lastFrameAt: Date = .distantPast
        var endedAt: Date?
    }

    private var followed: [LaneSubject: Followed] = [:]
    private var cache: LaneChunkCache?

    init(environment: HydrangeaNodeLanesEnvironment) {
        self.environment = environment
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
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        wakeTask?.cancel()
        wakeTask = nil
        for (_, stream) in served {
            stream.watch?.cancel()
            stream.flush?.cancel()
        }
        served.removeAll()
        for outbox in outboxes.values { outbox.continuation.finish() }
        outboxes.removeAll()
        // Followed lanes stay on disk with their cursors; the next start resumes them.
        followed.removeAll()
        installedGeneration = nil
        source = nil
        sourceResolved = false
    }

    /// One pass: the frame handler, keepalives and scans for served lanes, and the standby's
    /// follows. The timer calls it; a virtual-time test may call it directly.
    func tick() async {
        installedGeneration = await environment.installFrameHandler(installedGeneration)
        await resolveSource()
        await serveTick()
        await followTick()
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
        {
            // The worktree moved or the generation changed: a new epoch for everyone.
            tearDown(subject)
        }
        if served[subject] != nil {
            // Back within the grace: take in whatever changed since, so a replay reaches the tip.
            served[subject]?.idleSince = nil
            await flushNow(subject, scope: nil)
        }
        if served[subject] == nil {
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
        guard served[subject] != nil else { return }
        openOutbox(subject, peer: peer.deviceID, sink: sink)
        let frames = served[subject]?.publisher.attach(
            peer: peer.deviceID, request: request, now: environment.clock.now()) ?? []
        enqueue(subject, peer: peer.deviceID, frames)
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
                authorized = await environment.delegate.laneLeaseHolders(sessionID)
                    .contains(peer.deviceID)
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
        }
        guard let key = await environment.laneKey(projectUUID) else { return .refused(.stopped) }
        return .serve(path: path, ownerGeneration: ownerGeneration, key: key)
    }

    /// A follower's ack: its cursor and any chunks its cache lacks.
    func receiveAck(_ ack: LaneAck, from peer: SyncLanePeer) {
        guard !peer.isRelay else { return }
        let frames = served[ack.subject]?.publisher.receive(
            ack, from: peer.deviceID, now: environment.clock.now()) ?? []
        enqueue(ack.subject, peer: peer.deviceID, frames)
    }

    /// A durable step on a session this host owns (B5 §3.5): every pending change goes out
    /// first, then one fence frame per follower. With no checkpoint and no cut, the fence is the
    /// turn boundary.
    func noteStepCheckpoint(
        _ sessionID: SessionID, stepIndex: Int?, transcriptSeq: UInt64?,
        checkpoint: AgentStepCheckpoint?, nativeCut: NativeCut?
    ) async {
        let subject = LaneSubject.session(sessionID: sessionID)
        guard served[subject] != nil else { return }
        // The watcher's paths are hashed; the whole-tree scan then catches anything it missed.
        await flushNow(subject, scope: takePending(subject))
        await flushNow(subject, scope: nil)
        let frames = served[subject]?.publisher.fence(
            stepIndex: stepIndex, transcriptSeq: transcriptSeq, checkpoint: checkpoint,
            nativeCut: nativeCut, now: environment.clock.now()) ?? [:]
        deliver(subject, frames)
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
            let frames = served[subject]?.publisher.keepalives(now: environment.clock.now()) ?? [:]
            deliver(subject, frames)
        }
    }

    private func startWatch(_ subject: LaneSubject, path: String) {
        guard let source else { return }
        let stream = source.changes(under: path)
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
        let listing = await LaneCapturer.list(root: path, scope: scope)
        guard served[subject] != nil else { return }
        let frames = served[subject]?.publisher.publish(listing, now: environment.clock.now()) ?? [:]
        deliver(subject, frames)
        served[subject]?.flush = nil
        scheduleWake()
    }

    private func deliver(_ subject: LaneSubject, _ frames: [String: [LaneFrame]]) {
        for (peer, list) in frames { enqueue(subject, peer: peer, list) }
    }

    private func enqueue(_ subject: LaneSubject, peer: String, _ frames: [LaneFrame]) {
        guard let outbox = outboxes[OutboxKey(subject: subject, peer: peer)] else { return }
        for frame in frames { outbox.continuation.yield(frame) }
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
                if await sink(frame) { continue }
                await self?.sinkClosed(key, token: token)
                return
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
        for key in outboxes.keys where key.subject == subject {
            outboxes.removeValue(forKey: key)?.continuation.finish()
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
    func servedTreeID(_ subject: LaneSubject) -> String? { served[subject]?.publisher.treeID }
    var servedSubjects: Set<LaneSubject> { Set(served.keys) }

    // MARK: - Following

    private func followTick() async {
        let now = environment.clock.now()
        let local = environment.localDeviceID()
        let standby = await environment.standbyDeviceID()
        var desired: [LaneSubject: HydrangeaStandbyCandidate] = [:]
        if let local, standby == local {
            for candidate in await environment.delegate.standbyCandidates()
            where candidate.ownerDeviceID != local && candidate.projectUUID != nil {
                desired[.session(sessionID: candidate.sessionID)] = candidate
            }
        }
        for (subject, follow) in followed {
            let wanted = desired[subject]
            guard wanted?.ownerDeviceID != follow.owner
                || wanted?.ownerGeneration != follow.ownerGeneration
            else { continue }
            _ = await environment.sendFollow(
                LaneFollowRequest(subject: subject, role: .standby, stop: true), follow.owner)
            discard(subject)
            await environment.log("lanes: stopped following \(Self.describe(subject))")
        }
        let connected = desired.isEmpty ? [] : await environment.connectedPeerIDs()
        for subject in desired.keys.sorted(by: { Self.describe($0) < Self.describe($1) }) {
            let candidate = desired[subject]!
            if followed[subject] == nil {
                guard let projectUUID = candidate.projectUUID,
                    let key = await environment.laneKey(projectUUID),
                    followed[subject] == nil
                else { continue }
                let (treeRoot, stateRoot) = await laneDirectories(
                    project: projectUUID, session: candidate.sessionID)
                let replica = LaneReplica(
                    subject: subject, treeRoot: treeRoot, stateRoot: stateRoot, cache: chunkCache())
                replica.setOwnerGeneration(candidate.ownerGeneration)
                followed[subject] = Followed(
                    owner: candidate.ownerDeviceID, replica: replica,
                    sealer: LaneSealer(key: key), ownerGeneration: candidate.ownerGeneration)
            }
            guard let follow = followed[subject] else { continue }
            if let endedAt = follow.endedAt, now.timeIntervalSince(endedAt) < Self.endedRetry {
                continue
            }
            guard connected.contains(follow.owner) else {
                // The connection the stream rode is gone, and its frames with it: attach again,
                // from the cursor, once the owner is back.
                followed[subject]?.attached = false
                continue
            }
            if !follow.attached {
                await attach(subject)
            } else if now.timeIntervalSince(follow.lastFrameAt) > Self.stallTimeout {
                stats.stallReattaches += 1
                await attach(subject)
            }
        }
    }

    private func attach(_ subject: LaneSubject) async {
        guard let follow = followed[subject] else { return }
        let request = LaneFollowRequest(
            subject: subject, role: .standby, ownerGeneration: follow.ownerGeneration,
            cursor: follow.replica.cursor, wantsCheckpoints: true)
        let sent = await environment.sendFollow(request, follow.owner)
        guard followed[subject] != nil else { return }
        followed[subject]?.attached = sent
        followed[subject]?.endedAt = nil
        if sent {
            followed[subject]?.lastFrameAt = environment.clock.now()
            stats.attaches += 1
        }
    }

    /// A frame from `peer`. Ignored unless it is the owner this host follows the subject from.
    func receive(_ frame: LaneFrame, from peer: String) async {
        guard let follow = followed[frame.subject], follow.owner == peer else { return }
        if let generation = frame.ownerGeneration, let expected = follow.ownerGeneration,
            generation != expected
        {
            return
        }
        followed[frame.subject]?.lastFrameAt = environment.clock.now()
        let receipt = follow.replica.receive(frame, sealer: follow.sealer)
        if let reason = receipt.ended {
            followed[frame.subject]?.attached = false
            followed[frame.subject]?.endedAt = environment.clock.now()
            stats.ends.append(reason)
            await environment.log(
                "lanes: \(Self.describe(frame.subject)) ended by \(peer): \(reason.rawValue)")
            return
        }
        if receipt.accepted != nil { stats.checkpointsAccepted += 1 }
        if let ack = receipt.ack { _ = await environment.sendAck(ack, peer) }
        if receipt.reattach {
            if receipt.resetRequired { follow.replica.dropCursor() }
            await attach(frame.subject)
        }
    }

    /// The follower's lane for a subject. Read by tests and the drills.
    func replica(_ subject: LaneSubject) -> LaneReplica? { followed[subject]?.replica }

    private func discard(_ subject: LaneSubject) {
        guard let follow = followed.removeValue(forKey: subject) else { return }
        try? FileManager.default.removeItem(at: follow.replica.treeRoot)
        try? FileManager.default.removeItem(at: follow.replica.stateRoot)
    }

    private func chunkCache() -> LaneChunkCache {
        if let cache { return cache }
        let made = LaneChunkCache(directory: environment.root.appendingPathComponent("chunks"))
        cache = made
        return made
    }

    private func laneDirectories(project: UUID, session: SessionID) async -> (URL, URL) {
        let state = environment.root.appendingPathComponent("lanes")
            .appendingPathComponent(Self.directoryName(session.rawValue))
        if let path = await environment.delegate.laneCheckoutPath(project: project, session: session) {
            return (URL(fileURLWithPath: path), state)
        }
        return (state.appendingPathComponent("tree"), state)
    }

    /// A session ID as one path component: kept when it is plain, hex-encoded when it is not.
    static func directoryName(_ raw: String) -> String {
        let plain = !raw.isEmpty && raw != "." && raw != ".."
            && raw.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
            && raw.allSatisfy(\.isASCII)
        return plain ? raw : "x" + Data(raw.utf8).map { String(format: "%02x", $0) }.joined()
    }

    static func describe(_ subject: LaneSubject) -> String {
        switch subject {
        case .session(let id): return "session \(id.rawValue)"
        case .projectRoot(let uuid, let writer): return "root \(uuid.uuidString)@\(writer)"
        }
    }
}
