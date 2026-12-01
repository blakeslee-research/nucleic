import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// A host delegate for lane tests: the worktrees this host owns, the peer sessions it could
/// rebuild, its checkouts, lease holders, native files, and an optional watcher.
final class LaneTestDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var worktrees: [SessionID: HydrangeaSessionWorktree] = [:]
    private var candidates: [HydrangeaStandbyCandidate] = []
    private var leaseHolders: [SessionID: Set<String>] = [:]
    private var projects: [HydrangeaConvergenceProject] = []
    private var natives: [SessionID: HydrangeaNativeTranscriptLocation] = [:]
    private var rootLanes = false
    private var lanePath: String?
    private let source: (any HydrangeaTreeChangeSource)?

    init(source: (any HydrangeaTreeChangeSource)? = nil) { self.source = source }

    func setWorktree(_ worktree: HydrangeaSessionWorktree?, for id: SessionID) {
        lock.withLock { worktrees[id] = worktree }
    }
    func setCandidates(_ list: [HydrangeaStandbyCandidate]) { lock.withLock { candidates = list } }
    func setLeaseHolders(_ holders: Set<String>, for id: SessionID) {
        lock.withLock { leaseHolders[id] = holders }
    }
    func setProjects(_ list: [HydrangeaConvergenceProject]) { lock.withLock { projects = list } }
    func setNative(_ location: HydrangeaNativeTranscriptLocation?, for id: SessionID) {
        lock.withLock { natives[id] = location }
    }
    func setFollowsRootLanes(_ value: Bool) { lock.withLock { rootLanes = value } }
    /// Where a followed session's lane goes (the host's `laneCheckoutPath`); nil: the default.
    func setLanePath(_ path: String?) { lock.withLock { lanePath = path } }
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String? {
        lock.withLock { lanePath }
    }
    private var staging: HydrangeaStandbyStaging?
    private var stagingAsks = 0
    /// Where an elected standby stages a session (the host's `standbyStaging`, B6 slice 2); nil:
    /// nothing is staged.
    func setStaging(_ value: HydrangeaStandbyStaging?) { lock.withLock { staging = value } }
    var stagingAskCount: Int { lock.withLock { stagingAsks } }
    func standbyStaging(
        project: UUID, session: SessionID, branch: String?
    ) async -> HydrangeaStandbyStaging? {
        lock.withLock {
            stagingAsks += 1
            return staging
        }
    }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { lock.withLock { projects } }
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { source }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { lock.withLock { candidates } }
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        lock.withLock { worktrees[id] }
    }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> {
        lock.withLock { leaseHolders[id] ?? [] }
    }
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        lock.withLock { natives[id] }
    }
    func followsRootLanes() async -> Bool { lock.withLock { rootLanes } }
}

/// The owner's transcript, as its host bridge would serve it to `fetchTranscript`.
actor LaneTestTranscript {
    private(set) var events: [AgentEvent] = []
    private(set) var revertEpoch: UInt64 = 0

    func append(_ count: Int) {
        let start = events.last?.seq ?? 0
        for offset in 1...max(1, count) {
            let seq = start + UInt64(offset)
            events.append(AgentEvent(
                sessionID: LaneTestMesh.session, seq: seq,
                at: Date(timeIntervalSince1970: 1_800_000_000), backend: .codex, nativeType: nil,
                kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "event \(seq)", isPartial: false))))
        }
    }

    /// A durable step as the controller emits it: `stepCompleted(step)` after the call's result
    /// is on disk, naming how far into the native file that is.
    func appendStep(_ step: Int, byteOffset: UInt64?, source: StepDurabilityMarker.Source = .claudeJSONL) {
        let seq = (events.last?.seq ?? 0) + 1
        events.append(AgentEvent(
            sessionID: LaneTestMesh.session, seq: seq,
            at: Date(timeIntervalSince1970: 1_800_000_000), backend: .claudeCode, nativeType: nil,
            kind: .stepCompleted(StepCompleted(
                stepIndex: step, toolCallID: "call-\(step)", toolName: "Write",
                durability: StepDurabilityMarker(source: source, byteOffset: byteOffset)))))
    }

    func revert(through seq: UInt64) {
        events.removeAll { $0.seq > seq }
        revertEpoch += 1
    }

    var lastSeq: UInt64 { events.last?.seq ?? 0 }

    func after(_ seq: UInt64) -> (revertEpoch: UInt64?, events: [AgentEvent]) {
        (revertEpoch, events.filter { $0.seq > seq })
    }
}

/// The standby's transcript mirror, in memory, with `TranscriptMirrorStore`'s append rule (only
/// the contiguous run after the held seq) and truncate.
actor LaneTestMirror {
    private(set) var events: [AgentEvent]?
    private(set) var epoch: UInt64?
    private(set) var appends = 0

    /// What the 90 s coordinator does first: a full copy.
    func writeFull(_ events: [AgentEvent], epoch: UInt64?) {
        self.events = events
        self.epoch = epoch
    }

    var held: (seq: UInt64, epoch: UInt64?)? {
        events.map { ($0.last?.seq ?? 0, epoch) }
    }

    func append(_ batch: [AgentEvent]) -> UInt64? {
        guard var current = events else { return nil }
        appends += 1
        for event in batch.sorted(by: { $0.seq < $1.seq })
        where event.seq == (current.last?.seq ?? 0) + 1 {
            current.append(event)
        }
        events = current
        return current.last?.seq ?? 0
    }

    func truncate(_ through: UInt64, _ epoch: UInt64) -> UInt64? {
        guard let current = events else { return nil }
        events = current.filter { $0.seq <= through }
        self.epoch = epoch
        return events?.last?.seq ?? 0
    }

    nonisolated var port: HydrangeaLaneMirrorPort {
        HydrangeaLaneMirrorPort(
            held: { _ in await self.held },
            append: { _, events in await self.append(events) },
            truncate: { _, through, epoch in await self.truncate(through, epoch) })
    }
}

/// What the lane service told the mirror policy to skip, in order.
actor LaneTestStreamed {
    private(set) var history: [Set<SessionID>] = []
    func record(_ set: Set<SessionID>) { history.append(set) }
    var current: Set<SessionID> { history.last ?? [] }
}

/// The wire between two lane services: frames, follows and acks cross it unless it is
/// partitioned, in which case the owner's sink reports the connection gone and nothing crosses.
actor LaneTestLink {
    var partitioned = false
    weak var owner: HydrangeaNodeLanes?
    weak var standby: HydrangeaNodeLanes?
    private(set) var framesDelivered = 0
    private(set) var follows: [LaneFollowRequest] = []

    func connect(owner: HydrangeaNodeLanes, standby: HydrangeaNodeLanes) {
        self.owner = owner
        self.standby = standby
    }

    func setPartitioned(_ value: Bool) { partitioned = value }

    /// What a test does to the wire: each frame the owner sends is replaced by the frames this
    /// returns (none drops it, several re-cut it, an edited copy forges it). Nil: frames pass.
    private var frameFilter: (@Sendable (LaneFrame) -> [LaneFrame])?
    /// Every frame the standby was handed, after the filter, in order.
    private(set) var delivered: [LaneFrame] = []

    func setFrameFilter(_ filter: (@Sendable (LaneFrame) -> [LaneFrame])?) { frameFilter = filter }

    func deliver(_ frame: LaneFrame) async -> Bool {
        guard !partitioned, let standby else { return false }
        for frame in frameFilter?(frame) ?? [frame] {
            framesDelivered += 1
            delivered.append(frame)
            await standby.receive(frame, from: LaneTestMesh.ownerID)
        }
        return true
    }

    func follow(_ request: LaneFollowRequest) async -> Bool {
        guard !partitioned, let owner else { return false }
        follows.append(request)
        await owner.serve(
            request, from: SyncLanePeer(deviceID: LaneTestMesh.standbyID, grantedScope: .control),
            sink: { [weak self] frame in await self?.deliver(frame) ?? false })
        return true
    }

    func ack(_ ack: LaneAck) async -> Bool {
        guard !partitioned, let owner else { return false }
        await owner.receiveAck(
            ack, from: SyncLanePeer(deviceID: LaneTestMesh.standbyID, grantedScope: .control))
        return true
    }
}

/// Two in-memory nodes' lane services on one virtual clock: the owner of one session whose
/// worktree is a real git repository, and its designated standby. With `committed`, the owner's
/// files are committed and the standby holds a clone, so its lane becomes a git worktree.
struct LaneTestMesh {
    static let ownerID = "owner-mac"
    static let standbyID = "standby-mac"
    static let session = SessionID(rawValue: "lane-chat")
    static let subject = LaneSubject.session(sessionID: session)
    static let projectUUID = UUID(uuidString: "6B1A2C3D-0000-4000-8000-00000000B5B5")!
    static let key = HydrangeaLaneKey(projectKey: try! .init(bytes: Data(repeating: 5, count: 32)))

    let clock: HydrangeaDrillVirtualClock
    let link: LaneTestLink
    let ownerDelegate: LaneTestDelegate
    let standbyDelegate: LaneTestDelegate
    let owner: HydrangeaNodeLanes
    let standby: HydrangeaNodeLanes
    let worktree: String
    let container: String
    let installs: InstallCounter
    let transcript: LaneTestTranscript
    let mirror: LaneTestMirror
    let streamed: LaneTestStreamed
    /// The standby's own checkout of the project, when `committed`.
    let standbyRepo: String?

    final class InstallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var generationValue: UInt64 = 1
        private var installsValue = 0
        var generation: UInt64 {
            get { lock.withLock { generationValue } }
            set { lock.withLock { generationValue = newValue } }
        }
        var installs: Int { lock.withLock { installsValue } }
        func install(ifNot installed: UInt64?) -> UInt64? {
            lock.withLock {
                if installed != generationValue { installsValue += 1 }
                return generationValue
            }
        }
    }

    static func make(
        ringOps: Int = 4_096, source: HydrangeaPushedTreeChangeSource? = nil,
        files: [String: Data] = ["README.md": Data("# lane\n".utf8)],
        committed: Bool = false, branch: String = "nucleic/lane-chat",
        keys: [UInt64: HydrangeaLaneKey] = [1: key],
        standbyKeys: [UInt64: HydrangeaLaneKey]? = nil,
        transcriptTap: HydrangeaLaneTranscriptTap? = nil,
        pin: String? = standbyID, elected: String? = nil,
        ownerImplicitLocks: (@Sendable (UUID) async -> ImplicitPathLocks?)? = nil,
        standbyRootApplied: (@Sendable (
            String, String, ProjectConvergenceFollower.LaneFloor?, [String: String?]?
        ) async -> Void)? = nil,
        latestRootPin: ProjectConvergenceFollower.LaneFloor? = nil,
        clock givenClock: HydrangeaDrillVirtualClock? = nil,
        ownerTraceTail: (@Sendable (SessionID) async -> HydrangeaTraceTail?)? = nil,
        standbyTraceTail: (@Sendable (HydrangeaTraceTail, UUID) async -> Void)? = nil,
        // Nil: the node's default (`LaneFollowerPolicy.default(for:)`, root lanes non-destructive).
        standbyFollowerPolicy: LaneFollowerPolicy? = nil
    ) async throws -> LaneTestMesh {
        // `pin` is both hosts' "Standby Mac" (B5); `elected` is the standby the owner's election
        // stamped on the session (B6), which its worktree and the standby's ledger then name.
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lanes-\(UUID().uuidString)")
        let worktree = (container as NSString).appendingPathComponent("worktree")
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let git = GitRunner()
        try await git.checked(["init", "-q", "-b", branch], in: worktree)
        for (path, data) in files {
            let url = URL(fileURLWithPath: worktree).appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        var standbyRepo: String?
        if committed {
            try await git.checked(["add", "-A"], in: worktree)
            try await git.checked(
                ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "base"],
                in: worktree)
            let clone = (container as NSString).appendingPathComponent("standby-repo")
            // A local clone needs `file` (H3 seam T4, H3-D112): allowed for this one call only.
            #if DEBUG
            try await HostGitHardening.$testLocalTransport.withValue(true) {
                _ = try await git.checked(["clone", "-q", worktree, clone], in: container)
            }
            #else
            try await git.checked(["clone", "-q", worktree, clone], in: container)
            #endif
            // The standby's checkout sits on its own branch, as a materialized copy would.
            try await git.checked(["checkout", "-q", "-b", "standby-main"], in: clone)
            standbyRepo = clone
        }
        let clock = givenClock
            ?? HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let link = LaneTestLink()
        let ownerDelegate = LaneTestDelegate(source: source)
        ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: session, path: worktree, branch: branch, projectUUID: projectUUID,
                ownerGeneration: 1, standbyDeviceID: elected),
            for: session)
        let standbyDelegate = LaneTestDelegate()
        standbyDelegate.setCandidates([HydrangeaStandbyCandidate(
            sessionID: session, ownerDeviceID: ownerID, ownerGeneration: 1, complete: true,
            projectUUID: projectUUID, branch: branch, standbyDeviceID: elected)])
        if let standbyRepo {
            standbyDelegate.setProjects([HydrangeaConvergenceProject(
                projectID: "p", name: "Project", projectUUID: projectUUID, rootPath: standbyRepo)])
        }
        let installs = InstallCounter()
        let transcript = LaneTestTranscript()
        let mirror = LaneTestMirror()
        let streamed = LaneTestStreamed()

        func environment(
            local: String, delegate: LaneTestDelegate, root: String
        ) -> HydrangeaNodeLanesEnvironment {
            let held = local == ownerID ? keys : (standbyKeys ?? keys)
            var environment = HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { local },
                standbyDeviceID: { pin },
                laneKey: { _, generation in
                    generation.map { held[$0] } ?? held[held.keys.max() ?? 1]
                },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent(root)),
                connectedPeerIDs: {
                    await link.partitioned ? [] : [local == ownerID ? standbyID : ownerID]
                },
                sendFollow: { request, _ in await link.follow(request) },
                sendAck: { ack, _ in await link.ack(ack) },
                installFrameHandler: { installs.install(ifNot: $0) },
                log: { _ in },
                ringOps: ringOps)
            if local == ownerID {
                environment.transcriptEvents = { _, seq in await transcript.after(seq) }
                environment.transcriptTap = transcriptTap
                if let ownerImplicitLocks { environment.implicitLocks = ownerImplicitLocks }
                if let ownerTraceTail { environment.traceTail = ownerTraceTail }
            } else {
                if let standbyTraceTail { environment.followedTraceTail = standbyTraceTail }
                if let standbyRootApplied { environment.rootLaneApplied = standbyRootApplied }
                if let latestRootPin { environment.latestRootPin = { _, _ in latestRootPin } }
                if let standbyFollowerPolicy { environment.followerPolicy = { _ in standbyFollowerPolicy } }
                environment.mirror = mirror.port
                environment.setStreamedSessions = { await streamed.record($0) }
            }
            return environment
        }
        let owner = HydrangeaNodeLanes(environment: environment(
            local: ownerID, delegate: ownerDelegate, root: "owner-convergence"))
        let standby = HydrangeaNodeLanes(environment: environment(
            local: standbyID, delegate: standbyDelegate, root: "standby-convergence"))
        await link.connect(owner: owner, standby: standby)
        return LaneTestMesh(
            clock: clock, link: link, ownerDelegate: ownerDelegate,
            standbyDelegate: standbyDelegate, owner: owner, standby: standby,
            worktree: worktree, container: container, installs: installs,
            transcript: transcript, mirror: mirror, streamed: streamed, standbyRepo: standbyRepo)
    }

    func write(_ path: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: worktree).appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(
            at: URL(fileURLWithPath: worktree).appendingPathComponent(path))
    }

    /// Advances virtual time, ticks both services, and lets in-flight frames land.
    func advance(_ seconds: Double) async {
        clock.advance(by: .milliseconds(Int64(seconds * 1000)))
        await owner.tick()
        await standby.tick()
        await settle()
    }

    /// Waits until frames stop moving: the standby's position and the owner's frame count are
    /// unchanged across several samples.
    func settle() async {
        var stable = 0
        var last: (UInt64?, Int, Int) = (nil, -1, -1)
        var spins = 0
        while stable < 4, spins < 400 {
            spins += 1
            try? await Task.sleep(for: .milliseconds(5))
            let sample = (
                await standby.replica(Self.subject)?.cursor?.opSeq,
                await link.framesDelivered,
                await owner.servedStats(Self.subject)?.framesSent ?? 0)
            if sample == last { stable += 1 } else { stable = 0 }
            last = sample
        }
    }

    /// h3-sdk-int-4: `settle()`, then `condition` polled every 5 ms for at most 2 s; returns either way, so the caller's
    /// own assertion reports a condition that never held. For a fence the standby applies after the frames stop moving
    /// (its first fence on a staged lane builds that worktree's profile: tens of ms after `settle()`'s 20-ms quiet window).
    func settle(until condition: () async -> Bool) async {
        await settle()
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The standby's lane holds exactly the owner's files now.
    func standbyMatchesOwner() async -> Bool {
        guard let replica = await standby.replica(Self.subject),
            let ownerTree = await owner.servedTreeID(Self.subject),
            replica.treeID == ownerTree
        else { return false }
        for (path, entry) in replica.state.entries where entry.kind == .file {
            let ownerBytes = FileManager.default.contents(
                atPath: (worktree as NSString).appendingPathComponent(path))
            let laneBytes = FileManager.default.contents(
                atPath: replica.treeRoot.appendingPathComponent(path).path)
            if ownerBytes != laneBytes { return false }
        }
        return true
    }

    /// Every regular file under `root` except `.git`, relative, with its bytes.
    static func files(under root: String) -> [String: Data] {
        var result: [String: Data] = [:]
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: root) else { return result }
        while let next = enumerator.nextObject() as? String {
            if next == ".git" || next.hasPrefix(".git/") {
                enumerator.skipDescendants()
                continue
            }
            let full = (root as NSString).appendingPathComponent(next)
            var directory: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &directory), !directory.boolValue,
                let data = fm.contents(atPath: full)
            else { continue }
            result[next] = data
        }
        return result
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: container)
    }
}
