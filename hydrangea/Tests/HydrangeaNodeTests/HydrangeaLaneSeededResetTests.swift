import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

private let seedProject = UUID(uuidString: "B9B90000-0000-4000-8000-0000000000B2")!
private let seedEpoch = Date(timeIntervalSince1970: 1_800_000_000)

/// What a test changes about one Mac of the seeded-reset mesh while it runs: the volume its lanes
/// live on, the strains it shows, and whether its follows reach the owner without the W2 fields (an
/// owner that ignores them, or a follower that never sends them).
final class SeedMacKnobs: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int64? = 500 << 30
    private var total: Int64? = 1_000 << 30
    private var strains: [HydrangeaHostStrain] = []
    private var stripping = false
    private var reads = 0

    func setVolume(free: Int64?, total: Int64?) {
        lock.withLock {
            self.free = free
            self.total = total
        }
    }
    /// The volume as a probe reads it (counted).
    var volume: (free: Int64?, total: Int64?) {
        lock.withLock {
            reads += 1
            return (free, total)
        }
    }
    var volumeReads: Int { lock.withLock { reads } }
    func setStrains(_ value: [HydrangeaHostStrain]) { lock.withLock { strains = value } }
    var strainsNow: [HydrangeaHostStrain] { lock.withLock { strains } }
    func setStripping(_ value: Bool) { lock.withLock { stripping = value } }
    var strips: Bool { lock.withLock { stripping } }
}

/// The wire between the owner and the mirror Mac, as `MirrorLaneLink` runs it, except that a test
/// may hold what goes to a follower and release it a round at a time: frames produced while a round
/// is delivered wait for the next, so two lanes' asks cross before either lane's chunks land.
actor SeedLink {
    private struct Weak { weak var lanes: HydrangeaNodeLanes? }
    private var nodes: [String: Weak] = [:]
    private var cut: Set<String> = []
    private var holding = false
    private var held: [(owner: String, follower: String, frame: LaneFrame)] = []
    private(set) var follows: [(from: String, request: LaneFollowRequest)] = []
    private(set) var delivered: [(to: String, frame: LaneFrame)] = []
    private(set) var framesDelivered = 0

    func add(_ id: String, _ lanes: HydrangeaNodeLanes) { nodes[id] = Weak(lanes: lanes) }
    func setCut(_ id: String, _ value: Bool) {
        if value { cut.insert(id) } else { cut.remove(id) }
    }
    func isCut(_ id: String) -> Bool { cut.contains(id) }
    func hold() { holding = true }

    /// Delivers what is held now, those `first` names ahead of the rest; what that produces is
    /// held for the next round. Returns how many it delivered.
    func releaseRound(first: @Sendable (LaneFrame) -> Bool = { _ in false }) async -> Int {
        let round = held.filter { first($0.frame) } + held.filter { !first($0.frame) }
        held = []
        for item in round { _ = await handOver(item.frame, from: item.owner, to: item.follower) }
        return round.count
    }

    func stopHolding() async {
        holding = false
        while !held.isEmpty { _ = await releaseRound() }
    }

    func follow(_ request: LaneFollowRequest, from follower: String, to owner: String) async -> Bool {
        guard !cut.contains(follower), !cut.contains(owner), let lanes = nodes[owner]?.lanes else {
            return false
        }
        follows.append((follower, request))
        await lanes.serve(
            request, from: SyncLanePeer(deviceID: follower, grantedScope: .control),
            sink: { [weak self] frame in
                await self?.deliver(frame, from: owner, to: follower) ?? false
            })
        return true
    }

    func deliver(_ frame: LaneFrame, from owner: String, to follower: String) async -> Bool {
        guard !cut.contains(follower), !cut.contains(owner), nodes[follower]?.lanes != nil else {
            return false
        }
        if holding {
            held.append((owner, follower, frame))
            return true
        }
        return await handOver(frame, from: owner, to: follower)
    }

    private func handOver(_ frame: LaneFrame, from owner: String, to follower: String) async -> Bool {
        guard let lanes = nodes[follower]?.lanes else { return false }
        framesDelivered += 1
        delivered.append((follower, frame))
        await lanes.receive(frame, from: owner)
        return true
    }

    func ack(_ ack: LaneAck, from follower: String, to owner: String) async -> Bool {
        guard !cut.contains(follower), !cut.contains(owner), let lanes = nodes[owner]?.lanes else {
            return false
        }
        await lanes.receiveAck(ack, from: SyncLanePeer(deviceID: follower, grantedScope: .control))
        return true
    }

    func followsFrom(_ id: String) -> [LaneFollowRequest] {
        follows.filter { $0.from == id }.map(\.request)
    }
    func framesTo(_ id: String) -> [LaneFrame] { delivered.filter { $0.to == id }.map(\.frame) }
}

/// The two services a test relaunches, and the environments they run on.
final class SeedServices: @unchecked Sendable {
    private let lock = NSLock()
    private var ownerLanes: HydrangeaNodeLanes
    private var mirrorLanes: HydrangeaNodeLanes
    let ownerEnvironment: HydrangeaNodeLanesEnvironment
    let mirrorEnvironment: HydrangeaNodeLanesEnvironment

    init(
        owner: HydrangeaNodeLanes, mirror: HydrangeaNodeLanes,
        ownerEnvironment: HydrangeaNodeLanesEnvironment,
        mirrorEnvironment: HydrangeaNodeLanesEnvironment
    ) {
        ownerLanes = owner
        mirrorLanes = mirror
        self.ownerEnvironment = ownerEnvironment
        self.mirrorEnvironment = mirrorEnvironment
    }

    var owner: HydrangeaNodeLanes {
        get { lock.withLock { ownerLanes } }
        set { lock.withLock { ownerLanes = newValue } }
    }
    var mirror: HydrangeaNodeLanes {
        get { lock.withLock { mirrorLanes } }
        set { lock.withLock { mirrorLanes = newValue } }
    }
}

/// B9 W2, the seeded first reset (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.6) and the
/// mirror disk and strain pause, on two lane services (an owner and a Mac that mirrors its session)
/// over the fake mesh of `HydrangeaLaneMirrorTests`, on a virtual clock. A follower declares the tree
/// and base it holds when it attaches: an owner whose tree it is sends a reset with no listing (and
/// takes no first-reset slot for it); one on its base marks the listing, and the follower fills the
/// files its own git holds before asking for the rest. Anything else is the full reset it always
/// was. Chunk references between a device's lanes put a standby before mirrors and never reach a
/// lease's lanes. Last, the bytes a 30-lane cold start puts on the wire, before and after.
@Suite(.serialized, .localGitTransport) struct HydrangeaLaneSeededResetTests {
    static let ownerID = "owner-mac-0123456789abcdef"
    static let mirrorID = "mirror-mac"
    static let session = SessionID(rawValue: "seed-chat")
    static let subject = LaneSubject.session(sessionID: session)
    static let branch = "nucleic/seed-wt"

    struct Mesh {
        let clock: HydrangeaDrillVirtualClock
        let link: SeedLink
        let knobs: MirrorLaneKnobs
        let ownerHost: MirrorLaneHost
        let mirrorHost: MirrorLaneHost
        let ownerMac: SeedMacKnobs
        let mirrorMac: SeedMacKnobs
        let services: SeedServices
        let container: String
        /// The owner's session worktree, and the mirror Mac's checkout of the project (a clone of
        /// the worktree's commit when `committed`).
        let worktree: String
        let mirrorRepo: String
        let ownerLog: MirrorLaneLines
        let mirrorLog: MirrorLaneLines

        var owner: HydrangeaNodeLanes { services.owner }
        var mirror: HydrangeaNodeLanes { services.mirror }

        /// The owner's session holds `files` (committed first when `committed`, and the mirror
        /// Mac's checkout is a clone of that commit), then `edits` on top, uncommitted.
        /// `configure` changes a Mac's environment (by its device ID) before its service starts.
        static func make(
            files: [String: Data], committed: Bool = false, edits: [String: Data] = [:],
            configure: (_ id: String, _ environment: inout HydrangeaNodeLanesEnvironment) -> Void
                = { _, _ in }
        ) async throws -> Mesh {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("lane-seeded-\(UUID().uuidString)")
            let git = GitRunner()
            let worktree = (container as NSString).appendingPathComponent("seed-wt")
            let mirrorRepo = (container as NSString).appendingPathComponent("mirror-repo")
            try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
            try await git.checked(["init", "-q", "-b", branch], in: worktree)
            try Self.write(files, in: worktree)
            if committed {
                try await git.checked(["add", "-A"], in: worktree)
                try await git.checked(
                    ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "base"],
                    in: worktree)
                try await git.checked(["clone", "-q", worktree, mirrorRepo], in: container)
                try await git.checked(["checkout", "-q", "-b", "local-main"], in: mirrorRepo)
            } else {
                try FileManager.default.createDirectory(
                    atPath: mirrorRepo, withIntermediateDirectories: true)
            }
            try Self.write(edits, in: worktree)

            let clock = HydrangeaDrillVirtualClock(start: seedEpoch)
            let link = SeedLink()
            let knobs = MirrorLaneKnobs()
            knobs.advertise(ownerID, true)
            knobs.setEligible([mirrorID])
            let ownerHost = MirrorLaneHost(mirrors: true)
            ownerHost.setWorktree(
                HydrangeaSessionWorktree(
                    sessionID: session, path: worktree, branch: branch, projectUUID: seedProject,
                    ownerGeneration: 1),
                for: session)
            let mirrorHost = MirrorLaneHost(mirrors: true)
            mirrorHost.setProjects([HydrangeaConvergenceProject(
                projectID: "proj", name: "Project", projectUUID: seedProject, rootPath: mirrorRepo)])
            mirrorHost.setLaneBase((container as NSString).appendingPathComponent("mirror-base"))
            mirrorHost.setCandidates([HydrangeaStandbyCandidate(
                sessionID: session, ownerDeviceID: ownerID, ownerGeneration: 1, complete: true,
                projectUUID: seedProject, branch: branch, worktreePath: worktree,
                createdAt: seedEpoch, status: .awaitingInput, updatedAt: seedEpoch)])
            let (ownerLog, mirrorLog) = (MirrorLaneLines(), MirrorLaneLines())
            let (ownerMac, mirrorMac) = (SeedMacKnobs(), SeedMacKnobs())

            func environment(
                _ id: String, _ host: MirrorLaneHost, _ log: MirrorLaneLines, _ mac: SeedMacKnobs
            ) -> HydrangeaNodeLanesEnvironment {
                let other = id == ownerID ? mirrorID : ownerID
                var environment = HydrangeaNodeLanesEnvironment(
                    clock: clock.nodeClock, delegate: host,
                    localDeviceID: { id }, standbyDeviceID: { nil },
                    laneKey: { _, _ in LaneTestMesh.key },
                    root: URL(fileURLWithPath: container).appendingPathComponent("\(id)-convergence"),
                    connectedPeerIDs: {
                        guard !(await link.isCut(id)), !(await link.isCut(other)) else { return [] }
                        return [other]
                    },
                    sendFollow: { request, owner in
                        await link.follow(
                            mac.strips ? HydrangeaLaneSeededResetTests.stripped(request) : request,
                            from: id, to: owner)
                    },
                    sendAck: { ack, owner in await link.ack(ack, from: id, to: owner) },
                    installFrameHandler: { $0 ?? 1 },
                    log: { log.add($0) })
                environment.peerServesMirrors = { knobs.serves($0) }
                environment.mirrorPeerEligible = { _, _, peer in knobs.isEligible(peer) }
                environment.volumeCapacity = { _ in mac.volume }
                environment.hostStrains = { mac.strainsNow }
                return environment
            }
            var ownerEnvironment = environment(ownerID, ownerHost, ownerLog, ownerMac)
            var mirrorEnvironment = environment(mirrorID, mirrorHost, mirrorLog, mirrorMac)
            configure(ownerID, &ownerEnvironment)
            configure(mirrorID, &mirrorEnvironment)
            let owner = HydrangeaNodeLanes(environment: ownerEnvironment)
            let mirror = HydrangeaNodeLanes(environment: mirrorEnvironment)
            await link.add(ownerID, owner)
            await link.add(mirrorID, mirror)
            return Mesh(
                clock: clock, link: link, knobs: knobs, ownerHost: ownerHost,
                mirrorHost: mirrorHost, ownerMac: ownerMac, mirrorMac: mirrorMac,
                services: SeedServices(
                    owner: owner, mirror: mirror, ownerEnvironment: ownerEnvironment,
                    mirrorEnvironment: mirrorEnvironment),
                container: container, worktree: worktree, mirrorRepo: mirrorRepo,
                ownerLog: ownerLog, mirrorLog: mirrorLog)
        }

        static func write(_ files: [String: Data], in root: String) throws {
            for (path, data) in files {
                let url = URL(fileURLWithPath: root).appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
            }
        }

        /// The owner's service stops and a fresh one starts on the same disk: a new epoch.
        func relaunchOwner() async {
            await services.owner.stop()
            let fresh = HydrangeaNodeLanes(environment: services.ownerEnvironment)
            services.owner = fresh
            await link.add(HydrangeaLaneSeededResetTests.ownerID, fresh)
        }

        func advance(_ seconds: Double = 1) async {
            clock.advance(by: .milliseconds(Int64(seconds * 1000)))
            await owner.tick()
            await mirror.tick()
            await settle()
        }

        func settle() async {
            var stable = 0
            var last = -1
            var spins = 0
            while stable < 6, spins < 600 {
                spins += 1
                try? await Task.sleep(for: .milliseconds(5))
                let sample = await link.framesDelivered
                if sample == last { stable += 1 } else { stable = 0 }
                last = sample
            }
        }

        /// The mirror holds the owner's tree, files and all, at a cursor of the owner's epoch.
        func converged() async -> Bool {
            guard let replica = await mirror.replica(HydrangeaLaneSeededResetTests.subject),
                let cursor = replica.cursor,
                let served = await owner.servedCursor(HydrangeaLaneSeededResetTests.subject),
                cursor.epoch == served.epoch,
                replica.treeID == (await owner.servedTreeID(HydrangeaLaneSeededResetTests.subject))
            else { return false }
            for path in Self.files(worktree) {
                let mine = FileManager.default.contents(
                    atPath: replica.treeRoot.appendingPathComponent(path).path)
                if mine != FileManager.default.contents(atPath: worktree + "/" + path) {
                    return false
                }
            }
            return true
        }

        /// Ticks until the mirror converged; false if it never did.
        func untilConverged(_ rounds: Int = 120) async -> Bool {
            for _ in 0..<rounds {
                if await converged() { return true }
                await advance()
            }
            return await converged()
        }

        static func files(_ root: String) -> [String] {
            let enumerator = FileManager.default.enumerator(atPath: root)
            var paths: [String] = []
            while let path = enumerator?.nextObject() as? String {
                guard !path.hasPrefix(".git"), !path.contains("/.git") else { continue }
                var directory: ObjCBool = false
                if FileManager.default.fileExists(atPath: root + "/" + path, isDirectory: &directory),
                    !directory.boolValue
                {
                    paths.append(path)
                }
            }
            return paths.sorted()
        }

        /// The frames the mirror Mac was handed from index `from` on.
        func framesToMirror(from: Int = 0) async -> [LaneFrame] {
            Array(await link.framesTo(HydrangeaLaneSeededResetTests.mirrorID).dropFirst(from))
        }

        /// Another session of the project on the owner, in a worktree of its own holding `files`,
        /// which the mirror Mac may mirror.
        func addSession(_ name: String, files: [String: Data]) async throws -> LaneSubject {
            let id = SessionID(rawValue: name)
            let tree = (container as NSString).appendingPathComponent(name)
            try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: true)
            try await GitRunner().checked(["init", "-q", "-b", "nucleic/\(name)"], in: tree)
            try Mesh.write(files, in: tree)
            ownerHost.setWorktree(
                HydrangeaSessionWorktree(
                    sessionID: id, path: tree, branch: "nucleic/\(name)", projectUUID: seedProject,
                    ownerGeneration: 1),
                for: id)
            mirrorHost.setCandidates(mirrorHost.candidatesNow + [HydrangeaStandbyCandidate(
                sessionID: id, ownerDeviceID: HydrangeaLaneSeededResetTests.ownerID,
                ownerGeneration: 1, complete: true, projectUUID: seedProject,
                branch: "nucleic/\(name)", worktreePath: tree, createdAt: seedEpoch,
                status: .awaitingInput, updatedAt: seedEpoch)])
            return .session(sessionID: id)
        }

        /// Whether the mirror Mac holds `lane`'s tree, at a cursor.
        func holds(_ lane: LaneSubject) async -> Bool {
            guard let replica = await mirror.replica(lane), replica.cursor != nil else {
                return false
            }
            return replica.treeID == (await owner.servedTreeID(lane))
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    /// A follow request as an older build sends it, or an older owner reads it: no W2 fields.
    static func stripped(_ request: LaneFollowRequest) -> LaneFollowRequest {
        LaneFollowRequest(
            subject: request.subject, role: request.role, ownerGeneration: request.ownerGeneration,
            cursor: request.cursor, transcript: request.transcript,
            wantsCheckpoints: request.wantsCheckpoints, stop: request.stop)
    }

    static func batch(_ frame: LaneFrame) -> LaneBatch? {
        frame.sealedOps.flatMap {
            try? LaneSealer(key: LaneTestMesh.key).open($0, keyGeneration: frame.keyGeneration)
        }
    }

    /// The chunk bytes `frames` carried.
    static func chunkBytes(_ frames: [LaneFrame]) -> Int {
        frames.compactMap(batch).reduce(0) { $0 + $1.chunks.values.reduce(0) { $0 + $1.count } }
    }

    static func resets(_ frames: [LaneFrame]) -> [LaneReset] { frames.compactMap(\.reset) }

    static let base: [String: Data] = [
        "README.md": Data("# seeded\n".utf8),
        "data.bin": HydrangeaLaneResetStormTests.blob(31, bytes: 256 * 1024),
        "src/a.txt": Data("alpha\n".utf8),
    ]

    // MARK: - Listing-only

    @Test func aListingOnlyResetMisdirectedToAnOlderFollowerIsRefusedAndDeletesNothing() async throws {
        // An older follower reads the reset without its seed marker: a listing with no entries,
        // whose tree ID is not the empty tree's. It refuses it as it refuses any listing that does
        // not verify; no file of its tree goes.
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lane-seeded-older-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: container) }
        let root = (container as NSString).appendingPathComponent("owner")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try Mesh.write(Self.base, in: root)
        let sealer = LaneSealer(key: LaneTestMesh.key)
        var publisher = LanePublisher(
            subject: Self.subject, writerDeviceID: Self.ownerID, ownerGeneration: 1, sealer: sealer,
            capturer: LaneCapturer(root: root, key: LaneTestMesh.key), log: LaneOpLog(epoch: 9))
        publisher.seed(await LaneCapturer.list(root: root))
        let frames = publisher.attach(
            peer: Self.mirrorID,
            request: LaneFollowRequest(
                subject: Self.subject, role: .mirror, ownerGeneration: 1,
                localTreeID: publisher.treeID),
            now: seedEpoch)
        let marked = try #require(frames.first)
        #expect(marked.reset?.seed == .tree)
        let reset = try #require(marked.reset)
        let older = LaneFrame(
            subject: marked.subject, epoch: marked.epoch, frameSeq: marked.frameSeq,
            ownerGeneration: marked.ownerGeneration, sealedOps: marked.sealedOps,
            keyGeneration: marked.keyGeneration,
            reset: LaneReset(
                manifestID: reset.manifestID, writerDeviceID: reset.writerDeviceID,
                opSeq: reset.opSeq, base: reset.base))
        let base = URL(fileURLWithPath: container).appendingPathComponent("older")
        let replica = LaneReplica(
            subject: Self.subject, treeRoot: base.appendingPathComponent("tree"),
            stateRoot: base.appendingPathComponent("state"),
            cache: LaneChunkCache(directory: base.appendingPathComponent("chunks")))
        try Mesh.write(Self.base, in: replica.treeRoot.path)
        let receipt = replica.receive(older, sealer: sealer)
        #expect(receipt.reattach)
        #expect(receipt.resetRequired)
        #expect(replica.resetsRejected == 1)
        for (path, data) in Self.base {
            #expect(FileManager.default.contents(
                atPath: replica.treeRoot.appendingPathComponent(path).path) == data)
        }
    }

    // MARK: - Filled from the follower's git

    // MARK: - Cross-lane dedupe through the node

    // MARK: - One owner lane and its follower, by hand

    /// The follow request a node's standby or mirror lane sends for `replica`: its cursor, the
    /// tree and base it holds, and that it takes references.
    static func declaring(
        _ replica: LaneReplica, subject: LaneSubject, role: LaneFollowRole
    ) -> LaneFollowRequest {
        LaneFollowRequest(
            subject: subject, role: role, ownerGeneration: 1, cursor: replica.cursor,
            wantsCheckpoints: role == .standby, localTreeID: replica.localTreeID,
            localBase: replica.localBase, chunkRefs: true)
    }

    /// Delivers `start` to `replica` and every answer back to `publisher`, as the node does,
    /// until nothing moves: acks go to the owner, and a re-attach (from scratch after
    /// `resetRequired`) declares what the replica holds. Returns every frame delivered.
    @discardableResult
    static func exchange(
        _ publisher: inout LanePublisher, _ replica: LaneReplica, _ start: [LaneFrame],
        role: LaneFollowRole = .mirror, peer: String = mirrorID
    ) -> [LaneFrame] {
        let sealer = LaneSealer(key: LaneTestMesh.key)
        var frames = start
        var delivered: [LaneFrame] = []
        var guardrail = 0
        while !frames.isEmpty, guardrail < 400 {
            guardrail += 1
            let frame = frames.removeFirst()
            delivered.append(frame)
            let receipt = replica.receive(frame, sealer: sealer)
            if let ack = receipt.ack { frames += publisher.receive(ack, from: peer, now: seedEpoch) }
            if receipt.reattach {
                if receipt.resetRequired { replica.dropCursor() }
                let request = declaring(replica, subject: publisher.subject, role: role)
                frames += publisher.attach(peer: peer, request: request, now: seedEpoch)
            }
        }
        return delivered
    }

    /// `replica` attaches to `publisher` as a node's lane does, and the two exchange until nothing
    /// moves (`exchange`).
    @discardableResult
    static func follow(
        _ publisher: inout LanePublisher, _ replica: LaneReplica, role: LaneFollowRole = .mirror
    ) -> [LaneFrame] {
        let request = declaring(replica, subject: publisher.subject, role: role)
        let start = publisher.attach(peer: mirrorID, request: request, now: seedEpoch)
        return exchange(&publisher, replica, start, role: role)
    }

    /// An owner's publisher over `root`, seeded from it (`retaining` as `LanePublisher.seed`).
    static func publisher(
        _ root: String, epoch: UInt64, retaining: [String: LaneEntry?] = [:]
    ) async -> LanePublisher {
        var publisher = LanePublisher(
            subject: subject, writerDeviceID: ownerID, ownerGeneration: 1,
            sealer: LaneSealer(key: LaneTestMesh.key),
            capturer: LaneCapturer(root: root, key: LaneTestMesh.key), log: LaneOpLog(epoch: epoch))
        publisher.seed(await LaneCapturer.list(root: root), retaining: retaining)
        return publisher
    }

    // MARK: - A path held by digest only

    // MARK: - Standby before mirrors

    /// Lanes of one owner over checkouts of the same files, their publishers sharing one ledger,
    /// and the follower device's replicas of them over one chunk cache, each lane followed in its
    /// role.
    struct Pair {
        static let peer = "device-mac"
        var publishers: [LanePublisher]
        let replicas: [LaneReplica]
        let roles: [LaneFollowRole]
        let ledger: LaneFollowerChunks
        let container: String
        let sealer = LaneSealer(key: LaneTestMesh.key)

        static func make(roles: [LaneFollowRole], files: [String: Data]) async throws -> Pair {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("lane-seeded-pair-\(UUID().uuidString)")
            let ledger = LaneFollowerChunks()
            let cache = LaneChunkCache(
                directory: URL(fileURLWithPath: container).appendingPathComponent("chunks"))
            var publishers: [LanePublisher] = []
            var replicas: [LaneReplica] = []
            for (index, role) in roles.enumerated() {
                let root = (container as NSString).appendingPathComponent("owner-\(index)")
                try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                try Mesh.write(files, in: root)
                let subject = LaneSubject.session(sessionID: SessionID(rawValue: "pair-\(index)"))
                var publisher = LanePublisher(
                    subject: subject, writerDeviceID: HydrangeaLaneSeededResetTests.ownerID,
                    ownerGeneration: 1, sealer: LaneSealer(key: LaneTestMesh.key),
                    capturer: LaneCapturer(root: root, key: LaneTestMesh.key),
                    log: LaneOpLog(epoch: 40 + UInt64(index)))
                publisher.seed(await LaneCapturer.list(root: root))
                publisher.sharedChunks = ledger
                publishers.append(publisher)
                let lane = URL(fileURLWithPath: container).appendingPathComponent("lane-\(index)")
                replicas.append(LaneReplica(
                    subject: subject, treeRoot: lane.appendingPathComponent("tree"),
                    stateRoot: lane.appendingPathComponent("state"), cache: cache,
                    options: role == .mirror
                        ? LaneReplicaOptions(ignoresNativeOps: true)
                        : LaneReplicaOptions(journal: true)))
            }
            return Pair(
                publishers: publishers, replicas: replicas, roles: roles, ledger: ledger,
                container: container)
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }

        /// Lane `index` attaches cold, saying it takes references.
        mutating func attach(_ index: Int) -> [LaneFrame] {
            let request = HydrangeaLaneSeededResetTests.declaring(
                replicas[index], subject: publishers[index].subject, role: roles[index])
            return publishers[index].attach(peer: Self.peer, request: request, now: seedEpoch)
        }

        /// Delivers what is in flight, lane by lane, as the node does: a replica takes its frames,
        /// and the replicas waiting on chunks a frame landed drain again; every ack goes back to
        /// its publisher, whose answer is in flight the next round. Returns once nothing is.
        mutating func run(_ start: [[LaneFrame]]) {
            var inFlight = start
            for _ in 0..<200 {
                guard inFlight.contains(where: { !$0.isEmpty }) else { return }
                var acks: [[LaneAck]] = Array(repeating: [], count: replicas.count)
                for index in replicas.indices {
                    for frame in inFlight[index] {
                        let receipt = replicas[index].receive(frame, sealer: sealer)
                        if let ack = receipt.ack { acks[index].append(ack) }
                        for other in replicas.indices where other != index {
                            if let ack = replicas[other].resume(landed: receipt.landedChunks)?.ack {
                                acks[other].append(ack)
                            }
                        }
                    }
                    inFlight[index] = []
                }
                for index in replicas.indices {
                    for ack in acks[index] {
                        inFlight[index] += publishers[index].receive(
                            ack, from: Self.peer, now: seedEpoch)
                    }
                }
            }
        }

        func converged(_ index: Int) -> Bool {
            replicas[index].cursor != nil && replicas[index].treeID == publishers[index].treeID
        }
    }

    // MARK: - A standby's native file across a listing-only reset

    // MARK: - A lease's lanes take no references

    // MARK: - A git fill given up

    // MARK: - Mixed versions

    // MARK: - Disk and strain pause

    // MARK: - The corpus (hydrangea/fixtures/lane-seeded-reset/v1)

    /// The W2 shapes, byte for byte: protocol-abi pins each kind at its memberwise defaults, so the
    /// non-default ones live in their own corpus. Regenerate after an intentional change, from the
    /// `hydrangea/` package root:
    ///
    ///     HYDRANGEA_UPDATE_LANE_SEEDED_RESET_FIXTURES=1 swift test --filter HydrangeaLaneSeededResetTests
    static let corpus = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaNodeTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/lane-seeded-reset/v1", isDirectory: true)

    static let corpusSubject = LaneSubject.session(sessionID: SessionID(rawValue: "session-1"))
    static let corpusTree = "lane-tree:" + String(repeating: "3e", count: 32)
    static let corpusBase = String(repeating: "b9", count: 20)

    static var clientVectors: [(name: String, message: ClientMsg)] {
        [
            ("laneFollow-declared", .laneFollow(LaneFollowRequest(
                subject: corpusSubject, role: .mirror, ownerGeneration: 2,
                cursor: LaneCursor(epoch: 1, opSeq: 7), localTreeID: corpusTree,
                localBase: corpusBase, chunkRefs: true))),
            ("laneFollow-chunk-refs", .laneFollow(LaneFollowRequest(
                subject: corpusSubject, role: .mirror, ownerGeneration: 2, chunkRefs: true))),
        ]
    }

    static var hostVectors: [(name: String, message: HostMsg)] {
        [LaneResetSeed.tree, .base].map { seed in
            ("laneFrame-reset-\(seed.rawValue)", .laneFrame(LaneFrame(
                subject: corpusSubject, epoch: 1, frameSeq: 3, ownerGeneration: 2,
                sealedOps: Data([1, 2, 3]),
                reset: LaneReset(
                    manifestID: corpusTree, writerDeviceID: "owner-mac", opSeq: 7,
                    base: corpusBase, seed: seed))))
        }
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func bytes(hex: String) -> Data {
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex, let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
            if let byte = UInt8(hex[index..<next], radix: 16) { data.append(byte) }
            index = next
        }
        return data
    }

    @Test func theSeededResetCorpusMatchesTheCodecs() throws {
        let update =
            ProcessInfo.processInfo.environment["HYDRANGEA_UPDATE_LANE_SEEDED_RESET_FIXTURES"] == "1"
        func check<T: Codable & Equatable>(_ name: String, _ value: T) throws {
            let json = try ProtocolJSON.encode(value)
            let cborHex = Self.hex(try CBOREncoder().encode(value))
            let jsonURL = Self.corpus.appendingPathComponent("\(name).json")
            let cborURL = Self.corpus.appendingPathComponent("\(name).cbor.hex")
            if update {
                try json.write(to: jsonURL, options: .atomic)
                try Data(cborHex.utf8).write(to: cborURL, options: .atomic)
            }
            #expect(try Data(contentsOf: jsonURL) == json, "\(name).json drifted")
            #expect(try String(contentsOf: cborURL, encoding: .utf8) == cborHex, "\(name).cbor.hex drifted")
            #expect(try ProtocolJSON.decode(T.self, from: Data(contentsOf: jsonURL)) == value)
            #expect(try CBORDecoder().decode(
                T.self, from: Self.bytes(hex: String(contentsOf: cborURL, encoding: .utf8))) == value)
        }
        for vector in Self.clientVectors { try check(vector.name, vector.message) }
        for vector in Self.hostVectors { try check(vector.name, vector.message) }
        // The vectors and the README, and nothing else.
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path).sorted()
        let pinned = (Self.clientVectors.map(\.name) + Self.hostVectors.map(\.name))
            .flatMap { ["\($0).cbor.hex", "\($0).json"] } + ["README.md"]
        #expect(names == pinned.sorted())
    }

    // MARK: - The wire, before and after (30 lanes)

    /// One follower device as the node runs its session lanes: one replica per lane over one
    /// shared chunk cache, each followed as standby (journal, native file kept) or mirror (native
    /// ops taken hollow). Those are the lanes a node declares what it holds on and takes chunk
    /// references for (`HydrangeaNodeLanes.declaresLocalTree`, `takesChunkRefs`): a W2 device does
    /// both, and drains a lane waiting on chunks when another lane's frame lands them. Frames wait
    /// in hand until applied; each is counted as it goes on the wire (`HostMsg.laneFrame`, CBOR),
    /// keepalives apart.
    actor Device {
        let owner: HydrangeaNodeLanes
        let w2: Bool
        private let peer: SyncLanePeer
        private let sealer = LaneSealer(key: LaneTestMesh.key)
        private(set) var replicas: [LaneSubject: LaneReplica] = [:]
        private(set) var roles: [LaneSubject: LaneFollowRole] = [:]
        private var held: [(LaneSubject, LaneFrame)] = []
        private(set) var wireBytes = 0
        private(set) var sealedBytes = 0
        private(set) var chunkBytes = 0
        private(set) var nativeBytes = 0
        private(set) var frames = 0
        private(set) var keepalives = 0
        private(set) var refs = 0
        private(set) var askedChunks = 0
        private(set) var listingOnly = 0

        init(
            owner: HydrangeaNodeLanes, root: URL, lanes: [(LaneSubject, LaneFollowRole)], w2: Bool,
            clock: HydrangeaDrillVirtualClock
        ) {
            self.owner = owner
            self.w2 = w2
            peer = SyncLanePeer(deviceID: HydrangeaLaneSeededResetTests.deviceID, grantedScope: .control)
            let cache = LaneChunkCache(directory: root.appendingPathComponent("chunks"))
            for (index, (subject, role)) in lanes.enumerated() {
                let lane = root.appendingPathComponent("lane-\(index)")
                let replica = LaneReplica(
                    subject: subject, treeRoot: lane.appendingPathComponent("tree"),
                    stateRoot: lane.appendingPathComponent("state"), cache: cache,
                    options: role == .mirror
                        ? LaneReplicaOptions(ignoresNativeOps: true) : LaneReplicaOptions(journal: true))
                replica.now = { clock.now() }
                replicas[subject] = replica
                roles[subject] = role
            }
        }

        /// The same device on a relaunched owner (its lanes, trees and cursors as they were).
        init(_ other: Device, owner: HydrangeaNodeLanes) async {
            self.owner = owner
            w2 = other.w2
            peer = SyncLanePeer(deviceID: HydrangeaLaneSeededResetTests.deviceID, grantedScope: .control)
            replicas = await other.replicas
            roles = await other.roles
        }

        func attach(_ subject: LaneSubject) async {
            let replica = replicas[subject]!
            let role = roles[subject]!
            await owner.serve(
                LaneFollowRequest(
                    subject: subject, role: role, ownerGeneration: 1, cursor: replica.cursor,
                    wantsCheckpoints: role == .standby,
                    localTreeID: w2 ? replica.localTreeID : nil, chunkRefs: w2),
                from: peer, sink: { [weak self] frame in await self?.accept(subject, frame) ?? false })
        }

        private func accept(_ subject: LaneSubject, _ frame: LaneFrame) -> Bool {
            held.append((subject, frame))
            if frame.sealedOps == nil, frame.reset == nil, frame.events == nil, frame.end == nil,
                frame.traceTail == nil, frame.checkpointLaneOpSeq == nil, frame.revert == nil
            {
                keepalives += 1
                return true
            }
            frames += 1
            wireBytes += (try? HydrangeaLaneSeededResetTests.wireEncoder
                .encode(HostMsg.laneFrame(frame)).count) ?? 0
            sealedBytes += frame.sealedOps?.count ?? 0
            if frame.reset?.seed == .tree { listingOnly += 1 }
            if let batch = HydrangeaLaneSeededResetTests.batch(frame) {
                chunkBytes += batch.chunks.values.reduce(0) { $0 + $1.count }
                refs += batch.chunkRefs.count + batch.ackedRefs.count
                for record in batch.ops {
                    if case .nativeAppend(_, _, _, let bytes) = record.op { nativeBytes += bytes.count }
                }
            }
            return true
        }

        func applyHeld() async {
            let frames = held
            held = []
            for (subject, frame) in frames where frame.end == nil {
                guard let replica = replicas[subject] else { continue }
                let receipt = replica.receive(frame, sealer: sealer)
                await settle(subject, receipt)
                guard w2, !receipt.landedChunks.isEmpty else { continue }
                for (other, waiting) in replicas where other != subject {
                    if let resumed = waiting.resume(landed: receipt.landedChunks) {
                        await settle(other, resumed)
                    }
                }
            }
        }

        private func settle(_ subject: LaneSubject, _ receipt: LaneReceipt) async {
            if let ack = receipt.ack {
                askedChunks += ack.missingChunks.count
                await owner.receiveAck(ack, from: peer)
            }
            if receipt.reattach {
                if receipt.resetRequired { replicas[subject]?.dropCursor() }
                await attach(subject)
            }
        }

        /// Holds `tree` at a cursor of the owner's epoch `epoch` (after a relaunch, a tree held from
        /// before is not enough).
        func converged(_ subject: LaneSubject, tree: String?, epoch: UInt64?) -> Bool {
            guard let replica = replicas[subject], let cursor = replica.cursor else { return false }
            return tree != nil && replica.treeID == tree && cursor.epoch == epoch
        }
    }

    static let deviceID = "device-mac"
    static let wireProject = UUID(uuidString: "B9B90000-0000-4000-8000-0000000000B3")!
    /// How a host seals frames to a peer that reads byte strings (`ConnectionHandler`).
    static let wireEncoder = CBOREncoder(options: .dataAsByteString)
    /// The measured sessions' worktrees: 50 files of 8-64 KiB each, the first 35 the same in
    /// every session (the checkout they share) and the other 15 its own (its edits).
    static let wireFiles = 50
    static let wireSharedFiles = 35

    static func wireFileBytes(_ file: Int) -> Int { (8 + (file * 37 + 11) % 57) * 1024 }

    /// `count` sessions of one project, each a worktree of `wireFiles` files and a native file of
    /// its own (about 90 KiB of JSON lines).
    static func wireCheckouts(
        _ count: Int, in container: String
    ) async throws -> [(session: SessionID, path: String, native: URL)] {
        var made: [(session: SessionID, path: String, native: URL)] = []
        for lane in 0..<count {
            let session = SessionID(rawValue: "wire-\(lane)")
            let root = (container as NSString).appendingPathComponent("wt-\(lane)")
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try await GitRunner().checked(["init", "-q", "-b", "nucleic/wire-\(lane)"], in: root)
            var files: [String: Data] = [:]
            for file in 0..<wireFiles {
                let seed = file < wireSharedFiles ? 1_000 + file : 100_000 + lane * 100 + file
                files[String(format: "src/f%02d.bin", file)] =
                    HydrangeaLaneResetStormTests.blob(seed, bytes: wireFileBytes(file))
            }
            try Mesh.write(files, in: root)
            let native = URL(fileURLWithPath: container)
                .appendingPathComponent("native/wire-\(lane).jsonl")
            try FileManager.default.createDirectory(
                at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
            var lines = ""
            for line in 0..<1_500 {
                lines += "{\"session\":\(lane),\"line\":\(line),\"text\":\"step \(line) of \(lane)\"}\n"
            }
            try Data(lines.utf8).write(to: native)
            made.append((session, root, native))
        }
        return made
    }

    /// An owner serving those sessions to `deviceID`, the first `standbys` with the device for
    /// their standby and the rest mirrored, `cap` first resets at once per peer.
    static func sessionOwner(
        _ worktrees: [(session: SessionID, path: String, native: URL)], standbys: Int, cap: Int,
        clock: HydrangeaDrillVirtualClock, state: URL
    ) -> (HydrangeaNodeLanesEnvironment, [(LaneSubject, LaneFollowRole)]) {
        let host = MirrorLaneHost(mirrors: true)
        var lanes: [(LaneSubject, LaneFollowRole)] = []
        for (index, worktree) in worktrees.enumerated() {
            let standby = index < standbys
            host.setWorktree(
                HydrangeaSessionWorktree(
                    sessionID: worktree.session, path: worktree.path,
                    branch: "nucleic/\(worktree.session.rawValue)", projectUUID: wireProject,
                    ownerGeneration: 1, standbyDeviceID: standby ? deviceID : nil),
                for: worktree.session)
            host.setNative(
                HydrangeaNativeTranscriptLocation(
                    url: worktree.native, backendSessionID: "b-\(index)",
                    relativePath: "proj/b-\(index).jsonl"),
                for: worktree.session)
            lanes.append((.session(sessionID: worktree.session), standby ? .standby : .mirror))
        }
        var environment = HydrangeaNodeLanesEnvironment(
            clock: clock.nodeClock, delegate: host,
            localDeviceID: { HydrangeaLaneSeededResetTests.ownerID }, standbyDeviceID: { nil },
            laneKey: { _, _ in LaneTestMesh.key }, root: state, connectedPeerIDs: { [] },
            sendFollow: { _, _ in false }, sendAck: { _, _ in false },
            installFrameHandler: { $0 ?? 1 }, log: { _ in })
        environment.maxConcurrentFirstResets = cap
        environment.mirrorPeerEligible = { _, _, _ in true }
        return (environment, lanes)
    }

    /// Attaches every lane, then applies, ticks and settles until each holds its owner's tree,
    /// and on until three rounds bring no frame but keepalives (the native files streamed).
    static func coldStart(
        _ device: Device, _ owner: HydrangeaNodeLanes, _ subjects: [LaneSubject],
        clock: HydrangeaDrillVirtualClock
    ) async -> Bool {
        for subject in subjects {
            await device.attach(subject)
            await HydrangeaLaneResetStormTests.settle()
        }
        var converged = false
        var quiet = 0
        for _ in 0..<600 {
            let before = await device.frames
            await device.applyHeld()
            await HydrangeaLaneResetStormTests.settle()
            if !converged {
                var all = true
                for subject in subjects {
                    let tree = await owner.servedTreeID(subject)
                    let epoch = await owner.servedCursor(subject)?.epoch
                    if !(await device.converged(subject, tree: tree, epoch: epoch)) { all = false }
                }
                converged = all
            }
            quiet = await device.frames == before ? quiet + 1 : 0
            if converged, quiet >= 3 { return true }
            clock.advance(by: .seconds(1))
            await owner.tick()
        }
        return converged
    }

    struct WireBytes: CustomStringConvertible {
        var wire: Int
        var sealed: Int
        var chunks: Int
        var native: Int
        var frames: Int
        var refs: Int
        var asked: Int
        var listingOnly: Int

        var description: String {
            "\(Self.kib(wire)) KiB on the wire in \(frames) frames (chunks \(Self.kib(chunks)) KiB, "
                + "native \(Self.kib(native)) KiB, sealed \(Self.kib(sealed)) KiB; chunk refs "
                + "\(refs), chunks asked for \(asked), listing-only resets \(listingOnly))"
        }

        static func kib(_ bytes: Int) -> Int { (bytes + 512) / 1024 }
    }

    static func wire(_ device: Device) async -> WireBytes {
        WireBytes(
            wire: await device.wireBytes, sealed: await device.sealedBytes,
            chunks: await device.chunkBytes, native: await device.nativeBytes,
            frames: await device.frames, refs: await device.refs, asked: await device.askedChunks,
            listingOnly: await device.listingOnly)
    }

    /// A cold start of every session onto one device, then the reconnect after an owner relaunch,
    /// for a W1 (`w2` false) or a W2 device.
    static func measure(
        cap: Int, w2: Bool, worktrees: [(session: SessionID, path: String, native: URL)],
        standbys: Int, container: String
    ) async throws -> (cold: WireBytes, reconnect: WireBytes) {
        let clock = HydrangeaDrillVirtualClock(start: seedEpoch)
        let tag = "\(w2 ? "w2" : "w1")-cap\(cap)"
        let state = URL(fileURLWithPath: container).appendingPathComponent("owner-\(tag)")
        let (environment, lanes) = sessionOwner(
            worktrees, standbys: standbys, cap: cap, clock: clock, state: state)
        let subjects = lanes.map(\.0)
        let owner = HydrangeaNodeLanes(environment: environment)
        let device = Device(
            owner: owner, root: URL(fileURLWithPath: container).appendingPathComponent("device-\(tag)"),
            lanes: lanes, w2: w2, clock: clock)
        #expect(await coldStart(device, owner, subjects, clock: clock), "\(tag) cold start")
        let cold = await wire(device)
        // The owner relaunches: every cursor is stale, every tree the device holds is current.
        await owner.stop()
        clock.advance(by: .seconds(5))
        let relaunched = HydrangeaNodeLanes(environment: environment)
        let again = await Device(device, owner: relaunched)
        #expect(await coldStart(again, relaunched, subjects, clock: clock), "\(tag) reconnect")
        let reconnect = await wire(again)
        await relaunched.stop()
        return (cold, reconnect)
    }

    @Test func thirtyLaneColdStartBytesOnTheWireBeforeAndAfter() async throws {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lane-seeded-wire-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: container) }
        let (count, standbys) = (30, 10)
        let worktrees = try await Self.wireCheckouts(count, in: container)
        let shared = (0..<Self.wireSharedFiles).reduce(0) { $0 + Self.wireFileBytes($1) }
        let own = (Self.wireSharedFiles..<Self.wireFiles).reduce(0) { $0 + Self.wireFileBytes($1) }
        let nativeBytes = worktrees.prefix(standbys).reduce(0) {
            $0 + ((try? Data(contentsOf: $1.native).count) ?? 0)
        }
        var lines: [String] = []
        for cap in [3, 30] {
            let before = try await Self.measure(
                cap: cap, w2: false, worktrees: worktrees, standbys: standbys, container: container)
            let after = try await Self.measure(
                cap: cap, w2: true, worktrees: worktrees, standbys: standbys, container: container)
            lines.append("cap \(cap), cold start: W1 \(before.cold)")
            lines.append("cap \(cap), cold start: W2 \(after.cold)")
            lines.append("cap \(cap), reconnect after an owner relaunch: W1 \(before.reconnect)")
            lines.append("cap \(cap), reconnect after an owner relaunch: W2 \(after.reconnect)")
            // Cold: the device's one cache needs the shared files once and each lane's own once,
            // and with W2 that is what moves. W1 carries more: the lanes in their first reset
            // together each ask for the shared files before any lands and carry their own copy,
            // a few paced (cap 3), every one at once (cap 30, 1027's shape).
            #expect(after.cold.chunks == shared + count * own)
            #expect(before.cold.chunks > after.cold.chunks)
            #expect(after.cold.wire < before.cold.wire)
            if cap >= count { #expect(before.cold.chunks >= count * (shared + own)) }
            // The standbys' native files go out whole, both ways.
            #expect(before.cold.native >= nativeBytes)
            #expect(after.cold.native >= nativeBytes)
            // Reconnect: a full listing per lane before; one empty part per lane after, and no
            // chunk (the native files go out again to the standbys either way: a new epoch).
            #expect(before.reconnect.listingOnly == 0)
            #expect(after.reconnect.listingOnly == count)
            #expect(after.reconnect.chunks == 0)
            #expect(after.reconnect.wire < before.reconnect.wire)
        }
        print("B9 W2 wire, \(count) session lanes of one project (\(standbys) standby, "
            + "\(count - standbys) mirror) onto one device, owner to follower, lane frames as "
            + "sealed to a peer reading byte strings (CBOR), keepalives apart. Each worktree: "
            + "\(Self.wireFiles) files of 8-64 KiB, "
            + "\(Self.wireSharedFiles) the same in every session (\(shared / 1024) KiB) and "
            + "\(Self.wireFiles - Self.wireSharedFiles) its own (\(own / 1024) KiB); each standby "
            + "a ~\(nativeBytes / standbys / 1024) KiB native file:")
        for line in lines { print("  " + line) }
        print("  An upper bound for these shapes: incompressible bytes, every lane cold at once; a "
            + "reconnect resends the standbys' native files, which no listing-only reset avoids.")
    }
}
