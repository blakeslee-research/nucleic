import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// A host delegate for lane tests: the worktrees this host owns, the peer sessions it could
/// rebuild, lease holders, and an optional watcher.
final class LaneTestDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var worktrees: [SessionID: HydrangeaSessionWorktree] = [:]
    private var candidates: [HydrangeaStandbyCandidate] = []
    private var leaseHolders: [SessionID: Set<String>] = [:]
    private let source: (any HydrangeaTreeChangeSource)?

    init(source: (any HydrangeaTreeChangeSource)? = nil) { self.source = source }

    func setWorktree(_ worktree: HydrangeaSessionWorktree?, for id: SessionID) {
        lock.withLock { worktrees[id] = worktree }
    }
    func setCandidates(_ list: [HydrangeaStandbyCandidate]) { lock.withLock { candidates = list } }
    func setLeaseHolders(_ holders: Set<String>, for id: SessionID) {
        lock.withLock { leaseHolders[id] = holders }
    }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { source }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { lock.withLock { candidates } }
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        lock.withLock { worktrees[id] }
    }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> {
        lock.withLock { leaseHolders[id] ?? [] }
    }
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

    func deliver(_ frame: LaneFrame) async -> Bool {
        guard !partitioned, let standby else { return false }
        framesDelivered += 1
        await standby.receive(frame, from: LaneTestMesh.ownerID)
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
/// worktree is a real git repository, and its designated standby.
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
        files: [String: Data] = ["README.md": Data("# lane\n".utf8)]
    ) async throws -> LaneTestMesh {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lanes-\(UUID().uuidString)")
        let worktree = (container as NSString).appendingPathComponent("worktree")
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let git = GitRunner()
        try await git.checked(["init", "-q", "-b", "main"], in: worktree)
        for (path, data) in files {
            let url = URL(fileURLWithPath: worktree).appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let link = LaneTestLink()
        let ownerDelegate = LaneTestDelegate(source: source)
        ownerDelegate.setWorktree(
            HydrangeaSessionWorktree(
                sessionID: session, path: worktree, branch: "lane-chat", projectUUID: projectUUID,
                ownerGeneration: 1),
            for: session)
        let standbyDelegate = LaneTestDelegate()
        standbyDelegate.setCandidates([HydrangeaStandbyCandidate(
            sessionID: session, ownerDeviceID: ownerID, ownerGeneration: 1, complete: true,
            projectUUID: projectUUID)])
        let installs = InstallCounter()

        func environment(
            local: String, delegate: LaneTestDelegate, root: String
        ) -> HydrangeaNodeLanesEnvironment {
            HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { local },
                standbyDeviceID: { standbyID },
                laneKey: { _ in key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent(root)),
                connectedPeerIDs: {
                    await link.partitioned ? [] : [local == ownerID ? standbyID : ownerID]
                },
                sendFollow: { request, _ in await link.follow(request) },
                sendAck: { ack, _ in await link.ack(ack) },
                installFrameHandler: { installs.install(ifNot: $0) },
                log: { _ in },
                ringOps: ringOps)
        }
        let owner = HydrangeaNodeLanes(environment: environment(
            local: ownerID, delegate: ownerDelegate, root: "owner-convergence"))
        let standby = HydrangeaNodeLanes(environment: environment(
            local: standbyID, delegate: standbyDelegate, root: "standby-convergence"))
        await link.connect(owner: owner, standby: standby)
        return LaneTestMesh(
            clock: clock, link: link, ownerDelegate: ownerDelegate,
            standbyDelegate: standbyDelegate, owner: owner, standby: standby,
            worktree: worktree, container: container, installs: installs)
    }

    func write(_ path: String, _ data: Data) throws {
        let url = URL(fileURLWithPath: worktree).appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }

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

    func cleanup() {
        try? FileManager.default.removeItem(atPath: container)
    }
}
