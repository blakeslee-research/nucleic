import Foundation
import HydrangeaCore
import HydrangeaConvergence
import HydrangeaProtocol

/// What `HydrangeaNodeConvergence` runs on. The node builds it from its own ports (durability,
/// the project fence, the capture claim, presence); tests build it from fakes on a virtual clock.
struct HydrangeaNodeConvergenceEnvironment: Sendable {
    var clock: HydrangeaNodeClock
    var delegate: any HydrangeaConvergenceHostDelegate
    var fence: HydrangeaProjectMutationFence
    var followablePins:
        @Sendable (UUID) async -> Result<[HydrangeaMaterializationPin], any Error>?
    var applyFollowedPinObjects:
        @Sendable (HydrangeaMaterializationPin, String) async
            -> Result<HydrangeaPinnedCheckoutObjects, any Error>?
    /// The trees capture watches: every project root and every live session worktree this host
    /// captures, exactly what the cadence pass captures. Empty while durability is not producing.
    var captureTargets: @Sendable () async -> [HydrangeaCaptureTarget]
    /// Runs one capture under the claim or lease the cadence pass would hold; whether it ran.
    var capture: @Sendable (HydrangeaCaptureTarget) async -> Bool
    var localDeviceID: @Sendable () -> String?
    var standbyDeviceID: @Sendable () async -> String?
    var connectedPeerIDs: @Sendable () async -> Set<String>
    var coverageChanged: @Sendable () async -> Void
    var log: @Sendable (String) async -> Void
    /// This host's session lanes, for coverage (a finished lane reset, B5 §5.1).
    var laneCoverage: @Sendable () async -> HydrangeaLaneCoverageState = { .init() }
    /// Whether a root lane from `writer` in `namespace` is attached and past its first reset.
    var rootLaneLive: @Sendable (UUID, String) async -> Bool = { _, _ in false }
    /// Moves a root lane's pending applied-marker update to git now (the lane detached, or phase
    /// 1 is about to look at the root again): the namespace and writer of the lane.
    var rootLaneFlush: @Sendable (UUID, String) async -> Void = { _, _ in }
    /// The owner's standby election (B6): what one pass reads, or nil when it cannot run (no
    /// identity yet). Nil by default: no election runs.
    var electionInputs: @Sendable () async -> HydrangeaStandbyElectionInputs? = { nil }
    /// The owner's served lanes, per session and standby peer: when a frame of that peer's reset
    /// last left the lane (empty when none is going out). Read by every election pass, so a
    /// standby whose reset is still on its way is not set aside for being slow.
    var servedResetProgress: @Sendable () async -> [SessionID: [String: Date]] = { [:] }
    /// Canary 1037: the owner's served lanes, per session and standby peer: when that peer's
    /// reset was last seen acked (`HydrangeaNodeLanes.servedResetAcks`), read right after
    /// `servedResetProgress`, so the elector waits for the coverage that follows an ack.
    var servedResetAcks: @Sendable () async -> [SessionID: [String: Date]] = { [:] }
    /// Canary 1036b: what the owner's served lane of a session holds for a standby peer now
    /// (`HydrangeaNodeLanes.servedResetFacts`), appended to a set-aside line of a peer whose
    /// reset was seen going out. Nil by default.
    var servedResetFacts: @Sendable (SessionID, String) async -> String? = { _, _ in nil }
    /// B9 W4: the owner's served lanes, per session: the peers following it as a mirror, for the
    /// election's tie-break (`HydrangeaStandbyElectionInputs.mirroring`). Empty by default.
    var servedMirrorHolders: @Sendable () async -> [SessionID: Set<String>] = { [:] }
    /// Where the election's answers go, for the host to read synchronously.
    var assignments: HydrangeaStandbyAssignments?
}

/// One tree capture watches, and what a settled batch under it captures.
struct HydrangeaCaptureTarget: Sendable, Equatable {
    enum Stream: Sendable, Hashable {
        case project(UUID)
        case session(String)
    }

    var stream: Stream
    var path: String
    var project: HydrangeaService.ProjectInput
    var session: HydrangeaService.SessionInput?
}

/// Live project convergence in the node (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §2–3,
/// wave 1). Three loops share one actor:
///
/// - **Follow** (phase 1, moved from the app). Every 2 s, for each checkout the host holds and each
///   namespace it reads, every other writer's validated pin is indexed and handed to
///   `ProjectConvergenceFollower` under the project's integration writer lease, so a merge or a
///   capture never sees a half-moved checkout. A pin already applied is skipped until the writer's
///   lanes move. A project-level head another writer pushes (`noteHeadAdvanced`) follows its
///   project at once, so the 2 s poll is only the floor.
/// - **Capture** (phase 2). Each project root and live session worktree is watched through the
///   host's `HydrangeaTreeChangeSource`, or scanned with `git status` every 2 s without one.
///   Gitignored paths are dropped; a batch settles after 150 ms quiet or 1 s at most, then runs the
///   cadence's own capture at once, at most one in flight and one per 2 s per stream. The 20 s
///   cadence stays as the floor.
/// - **Standby** (B5 §5.1). For every peer session whose owner names this host its standby (or,
///   with no name, whose standby this host's "Standby Mac" says it is), the registry turns the
///   lane that finished its first reset into `standbyCoverage` and asks for a presence republish
///   when the set changes.
/// - **Election** (B6). As an owner, each pass elects every live session's standby
///   (`HydrangeaStandbyElector`) and tells the host which sessions' standbys moved, so it
///   republishes their summaries.
///
/// A root a live root lane already follows (B5 §3.2) is not replayed from pins: phase 1 still
/// follows its refs, and replays the root again once the lane is gone.
///
/// Every timer reads the injected node clock.
actor HydrangeaNodeConvergence {
    static let followInterval: Duration = .seconds(2)
    static let integrationPollInterval: Duration = .seconds(2)

    private let environment: HydrangeaNodeConvergenceEnvironment
    private let git = GitRunner()
    private var loopTask: Task<Void, Never>?
    /// Set by `stop`, so a capture finishing afterwards arms no timer.
    private var stopped = false

    // Follow.
    private var applied: [String: String] = [:]
    private var lastNote: [String: String] = [:]
    /// The newest root pin seen per `namespace|writer` (B5 root lanes' marker floor).
    private var latestRoot: [String: ProjectConvergenceFollower.LaneFloor] = [:]
    /// Project-level heads other writers pushed here (B5 §3.1's follower trigger), by namespace.
    private let headSignals = HydrangeaSignalBox<UUID>()
    private var headTask: Task<Void, Never>?
    /// Projects a follow pass is running for now, and those a head reached meanwhile.
    private var following: Set<String> = []
    private var followAgain: Set<String> = []
    /// Follow passes a pushed head started, outside the 2 s loop. Read by tests.
    private(set) var headTriggeredFollows = 0
    /// Pins whose objects this node applied but whose follow left refs pending (a dirty root's
    /// branch no root replay carried, or a deferred root), per `project|namespace|writer`. Only
    /// a statement that the objects went in once: the refs are retried from it without a new
    /// apply, and `applied` is still set only by a complete follow.
    private var objectsApplied: [String: ObjectsMemo] = [:]
    /// Follows that threw (the apply or the follower), per key: the next attempt waits.
    private var followBackoff: [String: FollowBackoff] = [:]
    /// Follows finished per key, so a pass that queued behind the writer lease sees that another
    /// pass finished the same pin meanwhile.
    private var followsFinished: [String: Int] = [:]
    /// Passes skipped per key since the last skip line, and when that line was logged.
    private var skippedFollows: [String: SkippedFollows] = [:]
    /// Projects a pushed head reached since their last follow pass: a pending pin's refs retry.
    private var headAdvanced: Set<String> = []
    /// Test seam: stands in for `ProjectConvergenceFollower.follow`. Nil runs the follower.
    private var followerOverride: FollowerRun?
    /// How long a pin with refs pending waits before its refs are tried again, absent a lane
    /// change or a pushed head.
    static let refsRetryInterval: TimeInterval = 30
    /// A failed follow's back-off: doubles from the floor up to the ceiling.
    static let followBackoffFloor: TimeInterval = 2
    static let followBackoffCeiling: TimeInterval = 60
    /// At most one `apply skipped` line per key per this interval.
    static let skipLogInterval: TimeInterval = 60

    // Capture.
    private var targets: [String: HydrangeaCaptureTarget] = [:]
    private var debounces: [HydrangeaCaptureTarget.Stream: HydrangeaCaptureDebounce] = [:]
    private var watches: [String: Task<Void, Never>] = [:]
    private var source: (any HydrangeaTreeChangeSource)?
    private var sourceResolved = false
    private var scanFingerprints: [String: String] = [:]
    private var wakeTask: Task<Void, Never>?
    private var captures: [HydrangeaCaptureTarget.Stream: Task<Void, Never>] = [:]
    /// Every capture this actor started, in order. Read by tests.
    private(set) var captureLog: [HydrangeaCaptureTarget.Stream] = []

    // Standby.
    private var registry = HydrangeaStandbyRegistry()
    private var elector = HydrangeaStandbyElector()
    /// Peers the election set aside so far. Read by tests.
    var standbySetAsideCount: Int { elector.setAsideCount }
    /// When each peer was last seen on a live path, for the evidence's 60 s freshness.
    private var peerSeenAt: [String: Date] = [:]

    init(environment: HydrangeaNodeConvergenceEnvironment) {
        self.environment = environment
    }

    var standbyCoverage: [HydrangeaStandbyCoverage] { registry.coverage }

    func start() {
        guard loopTask == nil else { return }
        stopped = false
        loopTask = Task { [weak self, clock = environment.clock] in
            while !Task.isCancelled {
                await self?.tick()
                do { try await clock.sleep(Self.followInterval) } catch { return }
            }
        }
        let heads = headSignals.signals(bufferingPolicy: .bufferingNewest(64))
        headTask = Task { [weak self] in
            for await namespace in heads {
                await self?.followHeadAdvance(namespace)
            }
        }
    }

    func stop() {
        stopped = true
        loopTask?.cancel()
        loopTask = nil
        headTask?.cancel()
        headTask = nil
        headSignals.finish()
        wakeTask?.cancel()
        wakeTask = nil
        for watch in watches.values { watch.cancel() }
        watches.removeAll()
        targets.removeAll()
        scanFingerprints.removeAll()
        debounces.removeAll()
        source = nil
        sourceResolved = false
        // Stopped: no election vouches for the misses, and a restart logs them afresh.
        environment.assignments?.setMisses([:])
        loggedNoStandby = []
    }

    /// One pass of every loop. The 2 s timer calls it; a virtual-time test may call it directly.
    func tick() async {
        await followPass()
        await refreshCaptureTargets()
        await refreshStandby()
    }

    // MARK: - Follow (phase 1)

    func followPass() async {
        for project in await environment.delegate.convergenceProjects() {
            guard !Task.isCancelled else { return }
            await followOnce(project)
        }
    }

    /// A peer pushed a head (`hydrangeaHeadAdvanced`) and its chain sync has run. A project-level
    /// history or root head of a namespace a checkout here reads follows that project at once,
    /// on this service's own task; the 2 s loop stays the floor. Never awaits, so the client's
    /// head path is not held up.
    nonisolated func noteHeadAdvanced(_ head: HydrangeaHead, from deviceID: String) {
        guard head.key.sessionID == nil,
            head.key.stream == .history || head.key.stream == .worktreeSnapshot
        else { return }
        headSignals.yield(head.key.projectUUID)
    }

    func followHeadAdvance(_ namespace: UUID) async {
        guard !stopped else { return }
        for project in await environment.delegate.convergenceProjects()
        where project.namespaces.contains(namespace) {
            headTriggeredFollows += 1
            headAdvanced.insert(project.projectID)
            await followOnce(project)
        }
    }

    /// One follow pass for `project`, unless one is running: then that pass runs once more when
    /// it ends, so a head that arrived mid-pass is never left for the next tick.
    private func followOnce(_ project: HydrangeaConvergenceProject) async {
        guard following.insert(project.projectID).inserted else {
            followAgain.insert(project.projectID)
            return
        }
        defer { following.remove(project.projectID) }
        repeat {
            followAgain.remove(project.projectID)
            _ = await converge(project, retryPendingRefs: false)
        } while followAgain.contains(project.projectID) && !stopped
    }

    /// Follow every other writer's lanes for one checkout, returning the pins that were current
    /// (applied or not). Takes and releases the project's integration writer per pin, so it must
    /// not run while that writer is held.
    ///
    /// A pin is applied (its objects indexed, then followed) once per identity. When the follow
    /// leaves refs pending, later passes retry only the refs, from the objects already applied,
    /// and only when the root lane came or went, `refsRetryInterval` passed, a pushed head
    /// reached the project, or `retryPendingRefs` (a direct call: an integration waiting, a
    /// "converge now"). A follow that threw waits out `followBackoff` before its next attempt.
    @discardableResult
    func converge(
        _ project: HydrangeaConvergenceProject, retryPendingRefs: Bool = true
    ) async -> [HydrangeaMaterializationPin] {
        let headArrived = headAdvanced.remove(project.projectID) != nil
        let retryRefs = retryPendingRefs || headArrived
        var current: [HydrangeaMaterializationPin] = []
        for namespace in project.namespaces {
            guard case .success(let pins)? = await environment.followablePins(namespace)
            else { continue }
            current.append(contentsOf: pins)
            for pin in pins {
                let key = "\(project.projectID)|\(namespace.uuidString)|\(pin.sourceDeviceID)"
                latestRoot["\(namespace.uuidString)|\(pin.sourceDeviceID)"] =
                    ProjectConvergenceFollower.LaneFloor(
                        generation: pin.rootCheckout.ownerGeneration,
                        seq: pin.rootCheckout.snapshotSeq)
                let identity = pin.history.manifestID + "/" + pin.rootCheckout.manifestID
                guard applied[key] != identity else { continue }
                let laneLive = await environment.rootLaneLive(namespace, pin.sourceDeviceID)
                guard let plan = followPlan(
                    key: key, identity: identity, repositoryPath: project.rootPath,
                    laneLive: laneLive, retryRefs: retryRefs)
                else { continue }
                if case .skip(let reason, let retryAt) = plan {
                    await noteSkipped(project, pin, key: key, reason: reason, retryAt: retryAt)
                    continue
                }
                // A lane that just went away may hold applied files its marker does not name
                // yet: write it before phase 1 compares the root against it.
                if !laneLive { await environment.rootLaneFlush(namespace, pin.sourceDeviceID) }
                _ = await follow(
                    pin, project: project, key: key, identity: identity, laneLive: laneLive,
                    followRoot: pin.sourceDeviceID == project.rootSourceDeviceID && !laneLive,
                    plan: plan)
            }
        }
        return current
    }

    /// What a pass does for the pin `identity` of `key` now; nil when it is already applied.
    /// Drops a memo or back-off left by another identity or repository path first, so a changed
    /// pin always takes the full path once.
    private func followPlan(
        key: String, identity: String, repositoryPath: String, laneLive: Bool, retryRefs: Bool
    ) -> FollowPlan? {
        if applied[key] == identity { return nil }
        if let memo = objectsApplied[key],
            memo.identity != identity || memo.repositoryPath != repositoryPath
        {
            objectsApplied[key] = nil
        }
        if let backoff = followBackoff[key],
            backoff.identity != identity || backoff.repositoryPath != repositoryPath
        {
            followBackoff[key] = nil
        }
        let now = environment.clock.now()
        if let backoff = followBackoff[key], now < backoff.retryAt {
            return .skip(reason: "backoff", retryAt: backoff.retryAt)
        }
        if let memo = objectsApplied[key] {
            guard retryRefs || memo.laneLive != laneLive || now >= memo.retryAt else {
                return .skip(reason: "refsPending", retryAt: memo.retryAt)
            }
            return .refsOnly(memo.objects)
        }
        return .apply
    }

    /// The newest root pin seen from `writer` in `namespace`, as the floor a root lane stamps on
    /// its marker: pins up to it are older than what the lane then applied.
    func latestRootPin(_ namespace: UUID, writer: String)
        -> ProjectConvergenceFollower.LaneFloor?
    {
        latestRoot["\(namespace.uuidString)|\(writer)"]
    }

    /// A root lane wrote files into the checkout at `repoPath`: move phase 1's applied marker
    /// for `writer` along (`ProjectConvergenceFollower.recordLaneApplied`), under the project's
    /// integration writer lease, so a replay never sees a half-written marker. `touched` nil
    /// means the whole root equals the writer's (the lane's first reset).
    func recordRootLaneApplied(
        writer: String, repoPath: String, floor: ProjectConvergenceFollower.LaneFloor?,
        touched: [String: String?]?
    ) async {
        guard let project = await environment.delegate.convergenceProjects()
            .first(where: { $0.rootPath == repoPath })
        else { return }
        guard let lease = try? await environment.fence.acquireWriter(
            projectUUID: project.projectUUID, reason: "converge-marker")
        else { return }
        do {
            try await ProjectConvergenceFollower(git: git, now: environment.clock.now)
                .recordLaneApplied(writer: writer, repoPath: repoPath, floor: floor, touched: touched)
        } catch {
            await environment.log(
                "convergence: project=\(project.name) writer=\(writer) root lane marker not written: \(error)")
        }
        await environment.fence.releaseWriter(lease)
    }

    /// Run with the mesh ref lease held, before an integration into `branch`: bring this copy of
    /// the target up to every other writer's, so the merge starts from the mesh's tip. Throws when
    /// the target stays strictly behind a writer past `timeout` (node-clock seconds).
    func convergeBeforeIntegration(
        _ project: HydrangeaConvergenceProject, branch: String, timeout: TimeInterval
    ) async throws {
        let ref = "refs/heads/\(branch)"
        let deadline = environment.clock.now().addingTimeInterval(timeout)
        let follower = ProjectConvergenceFollower(git: git, now: environment.clock.now)
        var behind: [String] = []
        repeat {
            let pins = await converge(project)
            behind = await follower.writersAhead(of: ref, pins: pins, repoPath: project.rootPath)
            if behind.isEmpty { return }
            try await environment.clock.sleep(Self.integrationPollInterval)
        } while environment.clock.now() < deadline
        throw HydrangeaConvergenceBehind(branch: branch, writers: behind)
    }

    /// One follow of `pin` under the project's integration writer lease, as `plan` says (the
    /// full apply, or the refs from objects already applied), with its bookkeeping recorded
    /// before the lease goes. A pass that queued behind another pass of the same pin plans again
    /// once it holds the lease, so it never repeats what that pass just finished.
    private func follow(
        _ pin: HydrangeaMaterializationPin, project: HydrangeaConvergenceProject, key: String,
        identity: String, laneLive: Bool, followRoot: Bool, plan: FollowPlan
    ) async -> FollowOutcome {
        let finished = followsFinished[key, default: 0]
        let lease: HydrangeaProjectWriterLease
        do {
            lease = try await environment.fence.acquireWriter(
                projectUUID: project.projectUUID, reason: "converge-follow")
        } catch {
            return .unavailable
        }
        var plan = plan
        if applied[key] == identity {
            await environment.fence.releaseWriter(lease)
            return .superseded
        }
        if followsFinished[key, default: 0] != finished {
            guard let next = followPlan(
                key: key, identity: identity, repositoryPath: project.rootPath,
                laneLive: laneLive, retryRefs: false)
            else {
                await environment.fence.releaseWriter(lease)
                return .superseded
            }
            if case .skip = next {
                await environment.fence.releaseWriter(lease)
                return .superseded
            }
            plan = next
        }
        var memo: HydrangeaPinnedCheckoutObjects?
        if case .refsOnly(let objects) = plan {
            memo = objects
            // A refs-only retry leaves no note when its text repeats: count it for the skip line.
            skippedFollows[key, default: SkippedFollows()].retries += 1
        }
        let (outcome, objects) = await followHoldingLease(
            pin, project: project, followRoot: followRoot, laneLive: laneLive, memo: memo)
        recordFollow(
            outcome, key: key, identity: identity, repositoryPath: project.rootPath,
            laneLive: laneLive, objects: objects)
        await environment.fence.releaseWriter(lease)
        return outcome
    }

    /// Applies the pin's objects (unless `memo` holds them from an earlier apply of the same
    /// pin) and follows it. Returns the outcome and the objects the follow used.
    private func followHoldingLease(
        _ pin: HydrangeaMaterializationPin, project: HydrangeaConvergenceProject, followRoot: Bool,
        laneLive: Bool, memo: HydrangeaPinnedCheckoutObjects?
    ) async -> (FollowOutcome, HydrangeaPinnedCheckoutObjects?) {
        let started = environment.clock.now()
        let objects: HydrangeaPinnedCheckoutObjects
        if let memo {
            objects = memo
        } else {
            switch await environment.applyFollowedPinObjects(pin, project.rootPath) {
            case .success(let value)?:
                objects = value
            case .failure(let error)?:
                await note(project, pin, "objects not applied: \(error)")
                await logApply(project, pin, laneLive: laneLive, outcome: .failed, since: started)
                return (.failed, nil)
            case nil:
                return (.unavailable, nil)
            }
        }
        let outcome: FollowOutcome
        do {
            let report: (refs: [String: ProjectConvergenceFollower.RefOutcome],
                root: ProjectConvergenceFollower.RootOutcome)
            if let followerOverride {
                report = try await followerOverride(pin, objects, project.rootPath, followRoot)
            } else {
                let full = try await ProjectConvergenceFollower(git: git, now: environment.clock.now)
                    .follow(pin, objects: objects, repoPath: project.rootPath, followRoot: followRoot)
                report = (full.refs, full.root)
            }
            var complete = true
            var notes: [String] = []
            for (ref, refOutcome) in report.refs.sorted(by: { $0.key < $1.key }) {
                switch refOutcome {
                case .unchanged, .localAhead:
                    break
                case .created, .fastForwarded, .checkedOutElsewhere, .diverged:
                    notes.append("\(ref) \(refOutcome)")
                case .deferredDirtyRoot:
                    // The root replay may already have carried it; only a non-replayed root
                    // leaves the branch behind.
                    if case .replayed = report.root {} else { complete = false }
                    notes.append("\(ref) \(refOutcome) laneLive=\(laneLive)")
                }
            }
            switch report.root {
            case .notFollowed, .alreadyConverged:
                break
            case .replayed:
                notes.append("root \(report.root)")
            case .supersededByLane:
                // The root lane already put later edits there: nothing is left to replay.
                notes.append("root \(report.root)")
            case .deferred:
                complete = false
                notes.append("root \(report.root)")
            }
            if !notes.isEmpty { await note(project, pin, notes.joined(separator: "; ")) }
            outcome = complete ? .complete : .refsPending
        } catch {
            await note(project, pin, "follow failed: \(error)")
            outcome = .failed
        }
        if memo == nil {
            await logApply(project, pin, laneLive: laneLive, outcome: outcome, since: started)
        }
        return (outcome, objects)
    }

    /// The bookkeeping one finished follow leaves: `complete` marks the pin applied,
    /// `refsPending` keeps its objects for a refs-only retry after `refsRetryInterval`, and
    /// `failed` drops them and backs off (doubling from `followBackoffFloor` up to
    /// `followBackoffCeiling`), so the next attempt is a full apply and not every pass.
    private func recordFollow(
        _ outcome: FollowOutcome, key: String, identity: String, repositoryPath: String,
        laneLive: Bool, objects: HydrangeaPinnedCheckoutObjects?
    ) {
        let now = environment.clock.now()
        switch outcome {
        case .complete:
            applied[key] = identity
            objectsApplied[key] = nil
            followBackoff[key] = nil
            skippedFollows[key] = nil
        case .refsPending:
            followBackoff[key] = nil
            if let objects {
                objectsApplied[key] = ObjectsMemo(
                    identity: identity, objects: objects, laneLive: laneLive,
                    repositoryPath: repositoryPath,
                    retryAt: now.addingTimeInterval(Self.refsRetryInterval))
            }
        case .failed:
            // Whatever the memo said, the objects are not to be trusted now: a full apply next.
            objectsApplied[key] = nil
            var failures = 1
            if let previous = followBackoff[key], previous.identity == identity,
                previous.repositoryPath == repositoryPath
            {
                failures = previous.failures + 1
            }
            let delay = min(
                Self.followBackoffCeiling,
                Self.followBackoffFloor * Double(1 << min(failures - 1, 16)))
            followBackoff[key] = FollowBackoff(
                identity: identity, repositoryPath: repositoryPath, failures: failures,
                retryAt: now.addingTimeInterval(delay))
        case .unavailable, .superseded:
            return
        }
        followsFinished[key, default: 0] += 1
    }

    /// One line per actual apply of a pin's objects (a refs-only retry logs none).
    private func logApply(
        _ project: HydrangeaConvergenceProject, _ pin: HydrangeaMaterializationPin,
        laneLive: Bool, outcome: FollowOutcome, since started: Date
    ) async {
        let ms = max(0, Int((environment.clock.now().timeIntervalSince(started) * 1000).rounded()))
        await environment.log(
            "convergence: apply project=\(project.name) writer=\(pin.sourceDeviceID.prefix(8))"
                + " history=\(pin.history.manifestID.prefix(8))"
                + " root=\(pin.rootCheckout.manifestID.prefix(8)) laneLive=\(laneLive)"
                + " outcome=\(outcome.rawValue) ms=\(ms)")
    }

    /// A pass that left a pin alone: counted, and logged at most once per key per
    /// `skipLogInterval` with the passes skipped since the last line.
    private func noteSkipped(
        _ project: HydrangeaConvergenceProject, _ pin: HydrangeaMaterializationPin, key: String,
        reason: String, retryAt: Date
    ) async {
        let now = environment.clock.now()
        var skipped = skippedFollows[key] ?? SkippedFollows()
        skipped.count += 1
        if let last = skipped.loggedAt, now.timeIntervalSince(last) < Self.skipLogInterval {
            skippedFollows[key] = skipped
            return
        }
        skippedFollows[key] = SkippedFollows(count: 0, loggedAt: now)
        let retries = skipped.retries
        let next = max(0, Int(retryAt.timeIntervalSince(now).rounded(.up)))
        await environment.log(
            "convergence: apply skipped project=\(project.name)"
                + " writer=\(pin.sourceDeviceID.prefix(8)) reason=\(reason)"
                + " skipped=\(skipped.count) nextRetryIn=\(next)s retries=\(retries)")
    }

    /// Test seam: runs `run` in place of `ProjectConvergenceFollower.follow` (nil: the follower).
    func overrideFollower(_ run: FollowerRun?) {
        followerOverride = run
    }

    typealias FollowerRun = @Sendable (
        HydrangeaMaterializationPin, HydrangeaPinnedCheckoutObjects, String, Bool
    ) async throws -> (
        refs: [String: ProjectConvergenceFollower.RefOutcome],
        root: ProjectConvergenceFollower.RootOutcome
    )

    /// What one follow came to.
    enum FollowOutcome: String, Sendable {
        /// Every ref and the root where they should be: the pin is applied.
        case complete
        /// The objects went in but refs wait (a dirty root, a deferred root).
        case refsPending
        /// The apply or the follow threw.
        case failed
        /// Nothing ran: no lease, or the environment cannot apply now.
        case unavailable
        /// Another pass finished this pin while this one waited for the lease.
        case superseded
    }

    private enum FollowPlan {
        case apply
        case refsOnly(HydrangeaPinnedCheckoutObjects)
        case skip(reason: String, retryAt: Date)
    }

    private struct ObjectsMemo {
        var identity: String
        var objects: HydrangeaPinnedCheckoutObjects
        var laneLive: Bool
        var repositoryPath: String
        var retryAt: Date
    }

    private struct FollowBackoff {
        var identity: String
        var repositoryPath: String
        var failures: Int
        var retryAt: Date
    }

    private struct SkippedFollows {
        var count = 0
        var loggedAt: Date?
        /// Refs-only retries run since the last skip line (or since the pin became pending).
        var retries = 0
    }

    /// Logged on change only: a pin with refs pending is retried (see `converge`), and an
    /// unconditional line would repeat with every retry.
    private func note(
        _ project: HydrangeaConvergenceProject, _ pin: HydrangeaMaterializationPin, _ message: String
    ) async {
        let key = "\(project.projectID)|\(pin.sourceDeviceID)"
        guard lastNote[key] != message else { return }
        lastNote[key] = message
        await environment.log(
            "convergence: project=\(project.name) writer=\(pin.sourceDeviceID) \(message)")
    }

    // MARK: - Capture (phase 2)

    /// Brings the watched set in line with what capture covers now. With a watcher, each new tree
    /// gets a watch and each gone one loses it; without, each tree is scanned.
    func refreshCaptureTargets() async {
        if !sourceResolved {
            source = await environment.delegate.treeChangeSource()
            sourceResolved = true
        }
        var next: [String: HydrangeaCaptureTarget] = [:]
        for target in await environment.captureTargets() where !target.path.isEmpty {
            next[target.path] = target
        }
        for path in targets.keys where next[path] == nil {
            watches.removeValue(forKey: path)?.cancel()
            scanFingerprints[path] = nil
        }
        targets = next
        let live = Set(next.values.map(\.stream))
        debounces = debounces.filter { live.contains($0.key) || captures[$0.key] != nil }
        guard !stopped else { return }
        if let source {
            // Sorted, so a root subscribes before the worktrees inside it and a shared source
            // never opens a worktree's stream only to fold it into the root's.
            for path in next.keys.sorted() where watches[path] == nil {
                // A nested capture target (a session worktree under the root) is its own
                // repository, which the root's capture never reads: a shared source leaves its
                // paths out of the root's stream instead of handing them to check-ignore.
                let stream = source.changes(
                    under: path, options: HydrangeaTreeWatchOptions(excludesNestedWatches: true))
                watches[path] = Task { [weak self] in
                    for await batch in stream {
                        await self?.ingest(batch, under: path)
                    }
                }
            }
        } else {
            for path in next.keys.sorted() {
                await scan(path)
            }
        }
    }

    /// Paths waiting for `git check-ignore`, at most one check in flight per root.
    private var ignoreBatches = HydrangeaCheckIgnoreBatches()

    /// A watcher batch under `root`: gitignored paths dropped, the rest one pending change. Paths
    /// arriving while a check of `root` runs join the next check, so a storm costs one
    /// `git check-ignore` per check's duration, not one per batch.
    func ingest(_ changes: [HydrangeaTreeChange], under root: String) async {
        guard let target = targets[root] else { return }
        if changes.contains(where: { $0.kind == .rescan }) {
            record(target.stream)
            return
        }
        let paths = Array(Set(changes.map(\.path).filter {
            !$0.isEmpty && !HydrangeaTreeChange.isGitInternal($0)
        })).sorted()
        guard !paths.isEmpty, var batch = ignoreBatches.begin(paths, in: root) else { return }
        while true {
            let ignored = await ignoredPaths(batch, in: root)
            if batch.contains(where: { !ignored.contains($0) }), let current = targets[root] {
                record(current.stream)
            }
            guard let following = ignoreBatches.next(in: root) else { return }
            batch = following
        }
    }

    /// The scan that stands in for a watcher: `git status` (untracked included, ignored excluded)
    /// plus each listed path's size and mtime, so a second edit to an already-dirty file still
    /// counts. The first scan of a tree only sets its baseline.
    private func scan(_ root: String) async {
        guard let target = targets[root],
            let status = try? await git.run(
                ["status", "--porcelain", "-uall", "-z"], in: root, timeout: 30, outputLimit: 128 << 20),
            status.ok
        else { return }
        var fingerprint = status.stdout
        var skipNext = false
        for entry in status.stdout.split(separator: "\0") {
            if skipNext { skipNext = false; continue }
            guard entry.count > 3 else { continue }
            let code = entry.prefix(2)
            if code.contains("R") || code.contains("C") { skipNext = true }
            let path = (root as NSString).appendingPathComponent(String(entry.dropFirst(3)))
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path) {
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
                let modified = (attributes[.modificationDate] as? Date)?
                    .timeIntervalSince1970 ?? 0
                fingerprint += "|\(size):\(modified)"
            }
        }
        let previous = scanFingerprints[root]
        scanFingerprints[root] = fingerprint
        if let previous, previous != fingerprint { record(target.stream) }
    }

    /// One `git check-ignore --stdin -z` over every path (NUL-separated both ways, so no path is
    /// quoted or split).
    private func ignoredPaths(_ paths: [String], in root: String) async -> Set<String> {
        let input = HydrangeaCheckIgnoreBatches.stdin(for: paths)
        // 0: some ignored, 1: none. Anything else is no answer, so nothing is dropped.
        guard let result = try? await git.runStreamingInput(
            HydrangeaCheckIgnoreBatches.arguments, in: root, timeout: 30,
            produce: { try await $0.write(input) }),
            result.status == 0
        else { return [] }
        return HydrangeaCheckIgnoreBatches.ignored(fromOutput: result.stdout)
    }

    /// Something changed in `stream`'s tree now.
    func record(_ stream: HydrangeaCaptureTarget.Stream) {
        debounces[stream, default: HydrangeaCaptureDebounce()].record(at: environment.clock.now())
        scheduleWake()
    }

    /// A session reached a turn end, Done or archive: capture it without waiting out the quiet.
    func noteSessionSettled(_ sessionID: String) async {
        await settle(.session(sessionID))
    }

    /// An integration landed in a project here: capture the root without waiting out the quiet.
    func noteIntegrationLanded(projectUUID: UUID) async {
        await settle(.project(projectUUID))
    }

    private func settle(_ stream: HydrangeaCaptureTarget.Stream) async {
        if targets.values.contains(where: { $0.stream == stream }) == false {
            await refreshCaptureTargets()
        }
        var debounce = debounces[stream] ?? HydrangeaCaptureDebounce()
        // Settled now: the batch is due as soon as the rate limit allows.
        debounce.record(at: environment.clock.now() - HydrangeaCaptureDebounce.maxLatency)
        debounces[stream] = debounce
        runDueCaptures()
    }

    /// Starts every stream whose batch is due, then sleeps until the next one is.
    func runDueCaptures() {
        let now = environment.clock.now()
        for stream in Array(debounces.keys) {
            guard var debounce = debounces[stream],
                let target = targets.values.first(where: { $0.stream == stream }),
                debounce.begin(at: now)
            else { continue }
            debounces[stream] = debounce
            captureLog.append(stream)
            captures[stream] = Task { [weak self, environment] in
                _ = await environment.capture(target)
                await self?.captureFinished(stream)
            }
        }
        scheduleWake()
    }

    private func captureFinished(_ stream: HydrangeaCaptureTarget.Stream) {
        captures[stream] = nil
        // The entry stays even with nothing pending: it carries the 2 s window's start.
        debounces[stream]?.finish()
        scheduleWake()
    }

    /// Streams with a change waiting to be captured. Read by tests.
    var pendingStreams: Set<HydrangeaCaptureTarget.Stream> {
        Set(debounces.filter(\.value.hasPending).keys)
    }

    /// Waits for every capture this actor started. Read by tests.
    func drainCaptures() async {
        while let next = captures.values.first { await next.value }
    }

    private func scheduleWake() {
        wakeTask?.cancel()
        wakeTask = nil
        guard !stopped, let due = debounces.values.compactMap(\.dueAt).min() else { return }
        let delay = max(0, due.timeIntervalSince(environment.clock.now()))
        wakeTask = Task { [weak self, clock = environment.clock] in
            do { try await clock.sleep(.milliseconds(Int64((delay * 1000).rounded(.up)))) }
            catch { return }
            await self?.runDueCaptures()
        }
    }

    // MARK: - Standby (B5 §5.1)

    func lastSeen(_ deviceID: String) -> Date? { peerSeenAt[deviceID] }

    func refreshStandby() async {
        let now = environment.clock.now()
        for deviceID in await environment.connectedPeerIDs() { peerSeenAt[deviceID] = now }
        await elect(now: now)
        let local = environment.localDeviceID()
        let pin = await environment.standbyDeviceID()
        let offered = await environment.delegate.standbyCandidates()
        var candidates = offered.filter { $0.designates(local, pin: pin) }
        let isStandby = !candidates.isEmpty
        let lanes = isStandby ? await environment.laneCoverage() : HydrangeaLaneCoverageState()
        if isStandby {
            // One lane per worktree: a session sharing its lane owner's lane names no standby on
            // the wire (`elect`); it is this host's while the lane covering it is followed here,
            // which its lane owner's designation decided.
            let named = Set(candidates.map(\.sessionID))
            candidates += offered.filter {
                !named.contains($0.sessionID) && $0.standbyDeviceID == nil
                    && lanes.held.contains($0.sessionID)
            }
        }
        let changed = registry.update(
            isStandby: isStandby, localDeviceID: local, candidates: candidates, lanes: lanes)
        // Canary 1037: what the card's bound left out, once per change.
        let capLine = registry.capLine
        if capLine != loggedCapLine {
            loggedCapLine = capLine
            if let capLine { await environment.log(capLine) }
        }
        guard changed else { return }
        await environment.coverageChanged()
    }

    /// Canary 1037: the coverage-cap line last logged (nil: nothing was left out).
    private var loggedCapLine: String?

    /// When each election notice (`HydrangeaStandbyElector.Notice.key`) was last logged.
    private var noticeLoggedAt: [String: Date] = [:]
    static let noticeInterval: TimeInterval = 60
    private static let maxNoticeKeys = 256
    /// Times a standby's grace was restarted for a reset still going out. Read by tests and the
    /// footprint capture.
    var standbyGraceExtensions: Int { elector.graceExtensions }
    /// Canary 1037: set-asides of a standby that worked overridden because no other peer
    /// qualified, and each session named on such a standby with since when, for tests and the
    /// soak (how long a session ran on a standby that never covered).
    var standbyKeepsWithoutAlternative: Int { elector.keepsWithoutAlternative }
    var standbyKeptWithoutCoverage: [SessionID: (deviceID: String, since: Date)] {
        elector.keptWithoutCoverage
    }

    /// The no-standby lines last logged, one per group of sessions with the same misses (B9 W0):
    /// a line logs once per change, and a group that gains a standby (or goes away) forgets it,
    /// so a later loss logs.
    private var loggedNoStandby: Set<String> = []

    /// A session sharing its worktree's lane: its lane owner, and that one's standby.
    private struct SharedStandby: Equatable {
        var laneOwner: SessionID
        var standby: String?
    }

    /// The owner's view of each sharing session's standby (one lane per worktree): its lane
    /// owner's, kept here and never published, since its summary names none.
    private var sharedStandbys: [SessionID: SharedStandby] = [:]

    /// The standby a session sharing its worktree's lane stands by on through that lane, as the
    /// last election left it; nil for a session that does not share one. Read by tests.
    func sharedStandby(for id: SessionID) -> String? { sharedStandbys[id]?.standby }

    /// The owner's half (B6): elect every live session's standby and hand the host the sessions
    /// whose answer moved.
    private func elect(now: Date) async {
        guard let box = environment.assignments else { return }
        guard var inputs = await environment.electionInputs() else {
            // No election ran: the last misses are stale, and so is what was logged.
            box.setMisses([:])
            loggedNoStandby = []
            return
        }
        inputs.resetProgress = await environment.servedResetProgress()
        inputs.resetAcked = await environment.servedResetAcks()
        inputs.mirroring = await environment.servedMirrorHolders()
        box.setPin(inputs.pin)
        let sessions = inputs.policy.enabled ? await environment.delegate.standbySessions() : []
        // One lane per worktree: the election runs for each worktree's lane owner, and a session
        // with no lane (a project root, the nvrsion trunk) names none. A session sharing a lane
        // stands by on its lane owner's standby (and misses) here, but names none on the wire: a
        // follower plans its lane from the lane owner's summary, and one from before one lane per
        // worktree would otherwise follow each sharer's own lane, which this host refuses.
        let laneOwners = Self.laneOwners(sessions)
        let next = elector.run(
            sessions: sessions.filter { laneOwners[$0.sessionID] == $0.sessionID },
            inputs: inputs, now: now)
        // Grace extensions and set-asides, each line once per `noticeInterval` per session and
        // peer: an extension repeats every grace at most, a set-aside once per assignment.
        for notice in elector.notices {
            if let last = noticeLoggedAt[notice.key], now.timeIntervalSince(last) < Self.noticeInterval {
                continue
            }
            noticeLoggedAt[notice.key] = now
            // Canary 1036b: a set-aside with a reset seen going out says what the lane held.
            if let id = notice.resetSession, let peer = notice.resetPeer,
                let facts = await environment.servedResetFacts(id, peer)
            {
                await environment.log(notice.line + "; " + facts)
            } else {
                await environment.log(notice.line)
            }
        }
        if noticeLoggedAt.count > Self.maxNoticeKeys {
            noticeLoggedAt = noticeLoggedAt.filter { now.timeIntervalSince($0.value) < Self.noticeInterval }
        }
        var misses = elector.noStandbyMisses
        var shared: [SessionID: SharedStandby] = [:]
        for session in sessions {
            guard let owner = laneOwners[session.sessionID], owner != session.sessionID else {
                continue
            }
            shared[session.sessionID] = SharedStandby(laneOwner: owner, standby: next[owner])
            misses[session.sessionID] = misses[owner]
        }
        let changed = box.replace(next, elected: Set(sessions.map(\.sessionID)))
        let previousShared = sharedStandbys
        sharedStandbys = shared
        box.setMisses(misses)
        let lines = HydrangeaStandbyElector.noStandbyLines(misses)
        let previous = loggedNoStandby
        loggedNoStandby = Set(lines)
        for line in lines where !previous.contains(line) { await environment.log(line) }
        let moved = Set(shared.keys).union(previousShared.keys).filter {
            shared[$0]?.standby != previousShared[$0]?.standby
        }
        for id in Set(changed).union(moved).sorted(by: { $0.rawValue < $1.rawValue }) {
            let named = shared[id].map(\.standby) ?? box.standby(for: id)
            await environment.log(
                "standby: session \(id.rawValue) now stands by on \(named ?? "no host")")
        }
        guard !changed.isEmpty else { return }
        await environment.delegate.standbyAssignmentsChanged(changed)
    }

    /// Each session's worktree lane owner (`HydrangeaSessionLaneGroups`); a session naming no
    /// worktree is its own, and one with no lane is left out.
    static func laneOwners(_ sessions: [HydrangeaStandbySession]) -> [SessionID: SessionID] {
        var owners: [SessionID: SessionID] = [:]
        var members: [HydrangeaSessionLaneGroups.Member] = []
        for session in sessions where !session.laneless {
            guard let path = session.worktreePath, !path.isEmpty else {
                owners[session.sessionID] = session.sessionID
                continue
            }
            members.append(HydrangeaSessionLaneGroups.Member(
                sessionID: session.sessionID, projectUUID: session.projectUUID, worktreePath: path,
                workerParentSessionID: session.workerParentSessionID, createdAt: session.createdAt))
        }
        owners.merge(HydrangeaSessionLaneGroups.laneOwners(members)) { own, _ in own }
        return owners
    }
}

/// An integration's target stayed strictly behind another writer's tip past the wait.
public struct HydrangeaConvergenceBehind: Error, Sendable, Equatable, CustomStringConvertible {
    public let branch: String
    public let writers: [String]

    public var description: String {
        "\(branch) here is behind \(writers.joined(separator: ", "))"
            + " and did not catch up; merge again once it has synced"
    }
}
