import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

private let projectUUID = UUID(uuidString: "B9B90000-0000-4000-8000-0000000000B9")!
private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// One Mac's host in the mirror tests: the sessions it owns (their worktrees and native files),
/// its resuscitation ledger, the checkouts it holds, where it places lanes and stages an elected
/// standby's, its file watcher, and its mirror switch.
final class MirrorLaneHost: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var worktrees: [SessionID: HydrangeaSessionWorktree] = [:]
    private var natives: [SessionID: HydrangeaNativeTranscriptLocation] = [:]
    private var candidates: [HydrangeaStandbyCandidate] = []
    private var projects: [HydrangeaConvergenceProject] = []
    private var laneBase: String?
    private var stagingBase: String?
    private var source: (any HydrangeaTreeChangeSource)?
    private var mirrors: Bool

    init(mirrors: Bool) { self.mirrors = mirrors }

    /// An elected standby's lane is staged at `<base>/<session>`, its native file under
    /// `<base>/native/<relative path>`.
    func setStagingBase(_ base: String?) { lock.withLock { stagingBase = base } }
    func setTreeChangeSource(_ value: (any HydrangeaTreeChangeSource)?) { lock.withLock { source = value } }
    func standbyStaging(
        project: UUID, session: SessionID, branch: String?
    ) async -> HydrangeaStandbyStaging? {
        lock.withLock { stagingBase }.map { base in
            HydrangeaStandbyStaging(
                worktreePath: (base as NSString).appendingPathComponent(session.rawValue),
                nativePlacement: { relative in
                    HydrangeaStagedNativePlacement(
                        url: URL(fileURLWithPath: base).appendingPathComponent("native")
                            .appendingPathComponent(relative),
                        backendSessionID: "b-1")
                })
        }
    }
    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { lock.withLock { source } }

    func setWorktree(_ worktree: HydrangeaSessionWorktree?, for id: SessionID) {
        lock.withLock { worktrees[id] = worktree }
    }
    func setNative(_ location: HydrangeaNativeTranscriptLocation?, for id: SessionID) {
        lock.withLock { natives[id] = location }
    }
    func setCandidates(_ list: [HydrangeaStandbyCandidate]) { lock.withLock { candidates = list } }
    var candidatesNow: [HydrangeaStandbyCandidate] { lock.withLock { candidates } }
    func setProjects(_ list: [HydrangeaConvergenceProject]) { lock.withLock { projects = list } }
    /// Lanes go to `<base>/.lanes/<session>`, as the app's `laneCheckoutPath` places them.
    func setLaneBase(_ base: String?) { lock.withLock { laneBase = base } }
    func setMirrors(_ value: Bool) { lock.withLock { mirrors = value } }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { lock.withLock { projects } }
    func standbyCandidates() async -> [HydrangeaStandbyCandidate] { lock.withLock { candidates } }
    func standbySessions() async -> [HydrangeaStandbySession] {
        lock.withLock {
            worktrees.values.map {
                HydrangeaStandbySession(
                    sessionID: $0.sessionID, projectID: "proj", projectUUID: $0.projectUUID,
                    worktreePath: $0.path, laneless: $0.laneless)
            }
        }
    }
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        lock.withLock { worktrees[id] }
    }
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String? {
        lock.withLock {
            laneBase.map { ($0 as NSString).appendingPathComponent(".lanes/\(session.rawValue)") }
        }
    }
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        lock.withLock { natives[id] }
    }
    func followsSessionMirrors() async -> Bool { lock.withLock { mirrors } }
}

/// What each Mac knows of the others, for a test to change: the owners whose Welcome a follower
/// holds and whether it advertised `canServeLaneMirrors` (absent: none held), the peers the
/// owner's presence cards show holding the project and its key, and the Macs without the key.
final class MirrorLaneKnobs: @unchecked Sendable {
    private let lock = NSLock()
    private var advertised: [String: Bool] = [:]
    private var eligible: Set<String> = []
    private var keyless: Set<String> = []

    func advertise(_ owner: String, _ value: Bool?) { lock.withLock { advertised[owner] = value } }
    func serves(_ owner: String) -> Bool? { lock.withLock { advertised[owner] } }
    func setEligible(_ peers: Set<String>) { lock.withLock { eligible = peers } }
    func isEligible(_ peer: String) -> Bool { lock.withLock { eligible.contains(peer) } }
    func setKeyless(_ id: String, _ value: Bool) {
        lock.withLock {
            if value { keyless.insert(id) } else { keyless.remove(id) }
        }
    }
    func hasKey(_ id: String) -> Bool { lock.withLock { !keyless.contains(id) } }
}

/// Captured log lines of one Mac.
final class MirrorLaneLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ line: String) { lock.withLock { stored.append(line) } }
    var all: [String] { lock.withLock { stored } }
    func starting(_ prefix: String) -> [String] { all.filter { $0.hasPrefix(prefix) } }
}

/// The wire between three lane services: follows and acks reach the owner named, each served
/// follower's frames reach it, and a Mac cut off sends and receives nothing.
actor MirrorLaneLink {
    private struct Weak { weak var lanes: HydrangeaNodeLanes? }
    private var nodes: [String: Weak] = [:]
    private var cut: Set<String> = []
    private(set) var follows: [(from: String, request: LaneFollowRequest)] = []
    private(set) var delivered: [(to: String, frame: LaneFrame)] = []
    private(set) var framesDelivered = 0

    func add(_ id: String, _ lanes: HydrangeaNodeLanes) { nodes[id] = Weak(lanes: lanes) }
    func setCut(_ id: String, _ value: Bool) {
        if value { cut.insert(id) } else { cut.remove(id) }
    }
    func isCut(_ id: String) -> Bool { cut.contains(id) }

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
        guard !cut.contains(follower), !cut.contains(owner), let lanes = nodes[follower]?.lanes else {
            return false
        }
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

/// The third Mac's service, which a test relaunches: a fresh one on the same environment.
final class MirrorLaneServices: @unchecked Sendable {
    private let lock = NSLock()
    private var current: HydrangeaNodeLanes
    let environment: HydrangeaNodeLanesEnvironment

    init(_ lanes: HydrangeaNodeLanes, environment: HydrangeaNodeLanesEnvironment) {
        current = lanes
        self.environment = environment
    }

    var mirror: HydrangeaNodeLanes {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Session worktree mirrors, B9 W1 (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md), on one
/// lane per worktree: a Mac holding a project and its key follows one read-only mirror per
/// worktree group of another Mac's live sessions, under the group's lane owner, from owners that
/// advertise `canServeLaneMirrors`, while its switch is on. A mirror takes tree ops only (native
/// ops hollow), is admitted under its own ceiling and the caps, queues behind standby, lease and
/// root lanes for first resets, and is never promoted or counted as coverage. A refusal holds it,
/// tree and cursor, or moves it to another member in place; it goes only when its group leaves
/// the ledger or the switch goes off, and a relaunch resumes it or collects it. These drive three
/// lane services (the owner, its elected standby and a third Mac) over a fake mesh on a virtual
/// clock, and the owner directly with sinks standing for followers.
@Suite(.serialized, .localGitTransport) struct HydrangeaLaneMirrorTests {
    static let ownerID = "owner-mac-0123456789abcdef"
    /// How the mirror lines name the owner: the first 16 characters of its ID.
    static let ownerLabel = "owner-mac-012345"
    static let standbyID = "standby-mac"
    static let mirrorID = "mirror-mac"

    /// One of the owner's sessions, as its host and the other Macs' ledgers describe it.
    struct Member {
        var id: SessionID
        var worktree: String
        var parent: SessionID?
        var created: TimeInterval
        var status: SessionStatus = .awaitingInput
        var updated: TimeInterval = 0
        var laneless = false

        init(
            _ id: String, _ worktree: String, parent: String? = nil, created: TimeInterval,
            status: SessionStatus = .awaitingInput, updated: TimeInterval = 0, laneless: Bool = false
        ) {
            self.id = sid(id)
            self.worktree = worktree
            self.parent = parent.map(sid)
            self.created = created
            self.status = status
            self.updated = updated
            self.laneless = laneless
        }

        var branch: String { "nucleic/" + (worktree as NSString).lastPathComponent }

        var laneMember: HydrangeaSessionLaneGroups.Member {
            HydrangeaSessionLaneGroups.Member(
                sessionID: id, projectUUID: projectUUID, worktreePath: worktree,
                workerParentSessionID: parent, createdAt: epoch.addingTimeInterval(created))
        }

        func candidate(standby: String?) -> HydrangeaStandbyCandidate {
            HydrangeaStandbyCandidate(
                sessionID: id, ownerDeviceID: HydrangeaLaneMirrorTests.ownerID, ownerGeneration: 1,
                complete: true, projectUUID: projectUUID, branch: branch, standbyDeviceID: standby,
                worktreePath: worktree, workerParentSessionID: parent,
                createdAt: epoch.addingTimeInterval(created), status: status,
                updatedAt: epoch.addingTimeInterval(updated))
        }
    }

    struct Mesh {
        let clock: HydrangeaDrillVirtualClock
        let link: MirrorLaneLink
        let knobs: MirrorLaneKnobs
        let ownerHost: MirrorLaneHost
        let standbyHost: MirrorLaneHost
        let mirrorHost: MirrorLaneHost
        let owner: HydrangeaNodeLanes
        let standby: HydrangeaNodeLanes
        let services: MirrorLaneServices
        var mirror: HydrangeaNodeLanes { services.mirror }
        let container: String
        let ownerLog: MirrorLaneLines
        let standbyLog: MirrorLaneLines
        let mirrorLog: MirrorLaneLines
        /// The standby's and the third Mac's checkouts of the project: clones of the first
        /// worktree when `committed`, so their lanes become worktrees of them.
        let standbyRepo: String
        let mirrorRepo: String

        func path(_ name: String) -> String { (container as NSString).appendingPathComponent(name) }

        /// Three Macs with the switch `mirrors`. Every Mac holds the project and its key, the
        /// owner advertises the bit, and its cards show the third Mac eligible. `tune` adjusts a
        /// Mac's environment, by its ID, before its service is built.
        static func make(
            worktrees: [String], committed: Bool = false, mirrors: Bool = true,
            transcript: LaneTestTranscript? = nil, transcriptMirror: HydrangeaLaneMirrorPort? = nil,
            tune: ((String, inout HydrangeaNodeLanesEnvironment) -> Void)? = nil
        ) async throws -> Mesh {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("lane-mirrors-\(UUID().uuidString)")
            let git = GitRunner()
            let standbyRepo = (container as NSString).appendingPathComponent("standby-repo")
            let mirrorRepo = (container as NSString).appendingPathComponent("mirror-repo")
            for (index, name) in worktrees.enumerated() {
                let worktree = (container as NSString).appendingPathComponent(name)
                try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
                try await git.checked(["init", "-q", "-b", "nucleic/\(name)"], in: worktree)
                try Data("# \(name)\n".utf8).write(
                    to: URL(fileURLWithPath: worktree).appendingPathComponent("README.md"))
                try Data(repeating: UInt8(truncatingIfNeeded: 7 + name.count), count: 24 * 1024)
                    .write(to: URL(fileURLWithPath: worktree).appendingPathComponent("data.bin"))
                guard committed, index == 0 else { continue }
                try await git.checked(["add", "-A"], in: worktree)
                try await git.checked(
                    ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "base"],
                    in: worktree)
                for clone in [standbyRepo, mirrorRepo] {
                    try await git.checked(["clone", "-q", worktree, clone], in: container)
                    try await git.checked(["checkout", "-q", "-b", "local-main"], in: clone)
                }
            }
            for repo in [standbyRepo, mirrorRepo] where !FileManager.default.fileExists(atPath: repo) {
                try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
            }
            let clock = HydrangeaDrillVirtualClock(start: epoch)
            let link = MirrorLaneLink()
            let knobs = MirrorLaneKnobs()
            knobs.advertise(ownerID, true)
            knobs.setEligible([mirrorID])
            let ownerHost = MirrorLaneHost(mirrors: mirrors)
            let standbyHost = MirrorLaneHost(mirrors: mirrors)
            let mirrorHost = MirrorLaneHost(mirrors: mirrors)
            standbyHost.setProjects([HydrangeaConvergenceProject(
                projectID: "proj", name: "Project", projectUUID: projectUUID, rootPath: standbyRepo)])
            mirrorHost.setProjects([HydrangeaConvergenceProject(
                projectID: "proj", name: "Project", projectUUID: projectUUID, rootPath: mirrorRepo)])
            standbyHost.setLaneBase((container as NSString).appendingPathComponent("standby-base"))
            mirrorHost.setLaneBase((container as NSString).appendingPathComponent("mirror-base"))
            let logs = (MirrorLaneLines(), MirrorLaneLines(), MirrorLaneLines())

            func environment(
                _ id: String, _ host: MirrorLaneHost, _ log: MirrorLaneLines
            ) -> HydrangeaNodeLanesEnvironment {
                let others = [ownerID, standbyID, mirrorID].filter { $0 != id }
                var environment = HydrangeaNodeLanesEnvironment(
                    clock: clock.nodeClock, delegate: host,
                    localDeviceID: { id }, standbyDeviceID: { nil },
                    laneKey: { _, _ in knobs.hasKey(id) ? LaneTestMesh.key : nil },
                    root: URL(fileURLWithPath: container).appendingPathComponent("\(id)-convergence"),
                    connectedPeerIDs: {
                        guard !(await link.isCut(id)) else { return [] }
                        var connected = Set<String>()
                        for peer in others where !(await link.isCut(peer)) { connected.insert(peer) }
                        return connected
                    },
                    sendFollow: { request, owner in await link.follow(request, from: id, to: owner) },
                    sendAck: { ack, owner in await link.ack(ack, from: id, to: owner) },
                    installFrameHandler: { $0 ?? 1 },
                    log: { log.add($0) })
                environment.peerServesMirrors = { knobs.serves($0) }
                environment.mirrorPeerEligible = { _, _, peer in knobs.isEligible(peer) }
                environment.launchWindowQuiet = { true }
                if id == ownerID, let transcript {
                    environment.transcriptEvents = { _, seq in await transcript.after(seq) }
                    environment.traceTail = { session in
                        HydrangeaTraceTail(
                            sessionID: session, generation: 1, events: [], liveThroughMs: 10_000,
                            afterSeq: 0)
                    }
                }
                // Both followers hold a transcript mirror: only the standby is streamed into it.
                if id != ownerID { environment.mirror = transcriptMirror }
                tune?(id, &environment)
                return environment
            }
            let owner = HydrangeaNodeLanes(environment: environment(ownerID, ownerHost, logs.0))
            let standby = HydrangeaNodeLanes(environment: environment(standbyID, standbyHost, logs.1))
            let mirrorEnvironment = environment(mirrorID, mirrorHost, logs.2)
            let mirror = HydrangeaNodeLanes(environment: mirrorEnvironment)
            await link.add(ownerID, owner)
            await link.add(standbyID, standby)
            await link.add(mirrorID, mirror)
            return Mesh(
                clock: clock, link: link, knobs: knobs, ownerHost: ownerHost,
                standbyHost: standbyHost, mirrorHost: mirrorHost, owner: owner, standby: standby,
                services: MirrorLaneServices(mirror, environment: mirrorEnvironment),
                container: container, ownerLog: logs.0, standbyLog: logs.1,
                mirrorLog: logs.2, standbyRepo: standbyRepo, mirrorRepo: mirrorRepo)
        }

        /// The third Mac's service stops and a fresh one starts on the same disk, as after a
        /// relaunch; the mesh reaches the new one from here on.
        @discardableResult
        func relaunchMirror() async -> HydrangeaNodeLanes {
            await services.mirror.stop()
            let fresh = HydrangeaNodeLanes(environment: services.environment)
            services.mirror = fresh
            await link.add(HydrangeaLaneMirrorTests.mirrorID, fresh)
            return fresh
        }

        /// The third Mac's convergence directory.
        var mirrorRoot: URL {
            URL(fileURLWithPath: container)
                .appendingPathComponent("\(HydrangeaLaneMirrorTests.mirrorID)-convergence")
        }

        /// The owner hosts `members` (and none of `gone`), each worktree's lane owner as its host
        /// computes it, the lane owners naming `elected` as standby; both other Macs' ledgers
        /// offer them.
        func publish(_ members: [Member], gone: [SessionID] = [], elected: String? = standbyID) {
            let owners = HydrangeaSessionLaneGroups.laneOwners(
                members.filter { !$0.laneless && !$0.status.isTerminal }.map(\.laneMember))
            for id in gone { ownerHost.setWorktree(nil, for: id) }
            for member in members {
                guard !member.status.isTerminal else {
                    ownerHost.setWorktree(nil, for: member.id)
                    continue
                }
                let laneOwner = owners[member.id]
                ownerHost.setWorktree(HydrangeaSessionWorktree(
                    sessionID: member.id, path: member.worktree, branch: member.branch,
                    projectUUID: projectUUID, ownerGeneration: 1,
                    standbyDeviceID: laneOwner == member.id ? elected : nil,
                    laneOwnerSessionID: laneOwner.flatMap { $0 == member.id ? nil : $0 },
                    laneless: member.laneless), for: member.id)
            }
            let ledger = members.map { $0.candidate(standby: owners[$0.id] == $0.id ? elected : nil) }
            standbyHost.setCandidates(ledger)
            mirrorHost.setCandidates(ledger)
        }

        /// Advances virtual time, ticks the three services (in `order`), and lets frames land.
        func advance(_ seconds: Double, order: [String]? = nil) async {
            clock.advance(by: .milliseconds(Int64(seconds * 1000)))
            for id in order ?? [ownerID, standbyID, mirrorID] {
                switch id {
                case ownerID: await owner.tick()
                case standbyID: await standby.tick()
                default: await mirror.tick()
                }
            }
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

        func write(_ worktree: String, _ path: String, _ data: Data) throws {
            let url = URL(fileURLWithPath: self.path(worktree)).appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    /// The ops a frame carries, opened under the test key.
    static func ops(_ frame: LaneFrame) throws -> [LaneOpRecord] {
        guard let sealed = frame.sealedOps else { return [] }
        return try LaneSealer(key: LaneTestMesh.key).open(sealed, keyGeneration: frame.keyGeneration).ops
    }

    /// The bytes of every native append the frames carry, in order.
    static func nativeAppends(_ frames: [LaneFrame]) throws -> [Data] {
        var found: [Data] = []
        for frame in frames {
            for record in try ops(frame) {
                if case .nativeAppend(_, _, _, let bytes) = record.op { found.append(bytes) }
            }
        }
        return found
    }

    static func peer(_ id: String) -> SyncLanePeer { SyncLanePeer(deviceID: id, grantedScope: .control) }

    static func mirrorRequest(_ session: String) -> LaneFollowRequest {
        LaneFollowRequest(subject: lane(session), role: .mirror, ownerGeneration: 1)
    }

    static func standbyRequest(_ session: String) -> LaneFollowRequest {
        LaneFollowRequest(subject: lane(session), role: .standby, ownerGeneration: 1)
    }

    static func contents(_ url: URL?) -> Data? {
        url.flatMap { FileManager.default.contents(atPath: $0.path) }
    }

    // MARK: - Off

    // MARK: - Following

    @Test func aThirdMacFollowsOneMirrorPerWorktreeGroupWithTreeOpsOnly() async throws {
        let transcript = LaneTestTranscript()
        await transcript.append(3)
        let transcriptMirror = LaneTestMirror()
        await transcriptMirror.writeFull([], epoch: 0)
        let mesh = try await Mesh.make(
            worktrees: ["alpha", "beta"], transcript: transcript,
            transcriptMirror: transcriptMirror.port)
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        var whole = Data(repeating: 0x61, count: 40 * 1024) + Data("\n".utf8)
        try whole.write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
            Member("alpha-w2", mesh.path("alpha"), parent: "alpha-lead", created: 2),
            Member("beta-lead", mesh.path("beta"), created: 3),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)

        // One mirror per worktree group, under its lane owner; the workers share it.
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == nil)
        #expect(await mesh.mirror.followedRole(lane("alpha-w2")) == nil)
        let asked = await mesh.link.followsFrom(Self.mirrorID)
        #expect(Set(asked.map(\.subject)) == [lane("alpha-lead"), lane("beta-lead")])
        #expect(asked.allSatisfy { $0.role == .mirror && $0.transcript == nil && !$0.wantsCheckpoints })
        #expect(await mesh.owner.stats.mirrorsServed == 2)
        #expect(await mesh.mirror.stats.mirrorsFollowed == 2)

        // Its trees are the owner's files at the host's lane path; it holds no native file.
        let alpha = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(alpha.options.ignoresNativeOps && !alpha.options.journal)
        #expect(alpha.options.backupRoot != nil && alpha.options.followerPolicy == .destructive)
        #expect(alpha.options.parkRoot == nil)
        #expect(alpha.treeRoot.path == mesh.path("mirror-base/.lanes/alpha-lead"))
        #expect(LaneTestMesh.files(under: alpha.treeRoot.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        let beta = try #require(await mesh.mirror.replica(lane("beta-lead")))
        #expect(LaneTestMesh.files(under: beta.treeRoot.path) == LaneTestMesh.files(under: mesh.path("beta")))
        #expect(alpha.nativeRelativePaths.isEmpty)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)

        // The owner's native file grows and a file changes: the mirror takes the native ops
        // hollow, at their opSeqs, while the standby takes their bytes.
        let before = await mesh.link.framesTo(Self.mirrorID).count
        let standbyBefore = await mesh.link.framesTo(Self.standbyID).count
        let more = Data(repeating: 0x62, count: 20 * 1024) + Data("\n".utf8)
        whole.append(more)
        try whole.write(to: native)
        try mesh.write("alpha", "notes.md", Data("# notes\n".utf8))
        await mesh.advance(1)
        await mesh.advance(1)
        let hollow = try Self.nativeAppends(Array(await mesh.link.framesTo(Self.mirrorID).dropFirst(before)))
        #expect(!hollow.isEmpty)
        #expect(hollow.allSatisfy { $0.isEmpty })
        let full = try Self.nativeAppends(
            Array(await mesh.link.framesTo(Self.standbyID).dropFirst(standbyBefore)))
        #expect(full.reduce(0) { $0 + $1.count } == more.count)
        // Nothing a standby takes ever reached the mirror: no transcript, trace tail or checkpoint.
        for frame in await mesh.link.framesTo(Self.mirrorID) {
            #expect(frame.events == nil && frame.revert == nil && frame.traceTail == nil)
            #expect(frame.checkpoint == nil && frame.nativeCut == nil)
        }
        #expect(await mesh.link.framesTo(Self.standbyID).contains { $0.events?.isEmpty == false })
        #expect(await mesh.link.framesTo(Self.standbyID).contains { $0.traceTail != nil })
        // OpSeq parity: the mirror applied every op of the lane, the standby the same ones.
        let ownerCursor = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        #expect(alpha.cursor == ownerCursor)
        #expect(standbyLane.cursor == ownerCursor)
        #expect(alpha.nativeRelativePaths.isEmpty)
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)
        #expect(Self.contents(alpha.treeRoot.appendingPathComponent("notes.md")) == Data("# notes\n".utf8))

        // The diagnostics, each once per change.
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(mesh.mirrorLog.starting("lanes: mirroring ") == [
            "lanes: mirroring alpha-lead's lane for alpha from \(Self.ownerLabel)",
            "lanes: mirroring beta-lead's lane for beta from \(Self.ownerLabel)",
        ])
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ") == [
            "lanes: mirrors for \(Self.ownerLabel): 2 lanes (2 groups)",
        ])
        #expect(mesh.mirrorLog.starting("lanes: mirror of ").isEmpty)
    }

    @Test func anOwnerWithoutTheBitIsNeverAsked() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // An older owner: its Welcome carries no bit. Then one whose Welcome is not held.
        mesh.knobs.advertise(Self.ownerID, false)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        mesh.knobs.advertise(Self.ownerID, nil)
        await mesh.advance(1)
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        // Its next Welcome advertises it: the mirror starts.
        mesh.knobs.advertise(Self.ownerID, true)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.link.followsFrom(Self.mirrorID).allSatisfy { $0.role == .mirror })
        // Away, with no Welcome of it held now, it keeps its mirror and its tree.
        mesh.knobs.advertise(Self.ownerID, nil)
        await mesh.link.setCut(Self.ownerID, true)
        await mesh.advance(20)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor != nil)
    }

    // MARK: - Serving rule

    // MARK: - Caps and the ceiling

    // MARK: - Coverage and promotion

    // MARK: - Pacing and the native tail (the edits in shared code)

    // MARK: - The switch

    // MARK: - Role switches and the native file

    /// Staging for the standby, a native file on the owner, and the standby allowed to mirror.
    static func stagedNative(_ mesh: Mesh) throws -> (native: URL, relative: String, staging: String) {
        let staging = mesh.path("standby-staged")
        mesh.standbyHost.setStagingBase(staging)
        mesh.knobs.setEligible([Self.mirrorID, Self.standbyID])
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        return (native, relative, staging)
    }

    // MARK: - Mirrors on disk

    /// Waits (on real time, bounded) until `tree` is a linked worktree: the attach runs git after
    /// the frame that completed the reset.
    static func untilAttached(_ tree: URL) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while !LaneWorktree.isAttached(tree) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    // MARK: - The owner's watch and its other followers

}
