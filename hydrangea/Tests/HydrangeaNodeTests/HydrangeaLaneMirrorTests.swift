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

/// A sink a test serves a follower into directly: it keeps every frame, and while held each
/// frame stays in the sink (its bytes still charged) until released.
actor MirrorFrameSink {
    private(set) var frames: [LaneFrame] = []
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func hold() { held = true }
    func release() {
        held = false
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func take(_ frame: LaneFrame) async -> Bool {
        frames.append(frame)
        if held { await withCheckedContinuation { waiting.append($0) } }
        return true
    }

    var ends: [LaneEndReason] { frames.compactMap { $0.end?.reason } }
    var count: Int { frames.count }

    nonisolated var sink: @Sendable (LaneFrame) async -> Bool { { await self.take($0) } }

    /// Waits (a bounded while) until the outbox's drain has handed this sink `count` frames.
    func untilFrames(_ count: Int) async {
        var spins = 0
        while frames.count < count, spins < 400 {
            spins += 1
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Waits (a bounded while) until an end frame reached this sink.
    func untilEnded() async {
        var spins = 0
        while ends.isEmpty, spins < 400 {
            spins += 1
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// A file watcher that records what each watch asked of it and reports nothing.
final class MirrorRecordingSource: HydrangeaTreeChangeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String: HydrangeaTreeWatchOptions] = [:]

    func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        AsyncStream { _ in }
    }

    func changes(
        under root: String, options: HydrangeaTreeWatchOptions
    ) -> AsyncStream<[HydrangeaTreeChange]> {
        lock.withLock { asked[root] = options }
        return changes(under: root)
    }

    func options(under root: String) -> HydrangeaTreeWatchOptions? { lock.withLock { asked[root] } }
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

    @Test func withMirrorsOffNothingIsAdvertisedFollowedOrServed() async throws {
        // The node's Welcome overlay: the bit only with lanes and the host's switch.
        let base = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
        let lanesOnly = base.replacingNodeCapabilities(
            directPathEnabled: false, transferEnabled: false, lanesServed: true)
        #expect(lanesOnly.canFollowLanes && !lanesOnly.canServeLaneMirrors)
        #expect(!String(decoding: try ProtocolJSON.encode(lanesOnly), as: UTF8.self)
            .contains("canServeLaneMirrors"))
        #expect(!base.replacingTransferEnabled(false, laneMirrorsServed: true).canServeLaneMirrors)
        let served = base.replacingTransferEnabled(false, lanesServed: true, laneMirrorsServed: true)
        #expect(served.canServeLaneMirrors && served.canFollowLanes)

        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"], mirrors: false)
        defer { mesh.cleanup() }
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        // The standby follows as before; the third Mac asks for nothing and opens nothing.
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.standby.followedRole(lane("beta-lead")) == .standby)
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.stats.mirrorsFollowed == 0)
        #expect(mesh.mirrorLog.starting("lanes: mirror").isEmpty)
        // An owner with its switch off turns a mirror away; its standby is served on.
        let sink = MirrorFrameSink()
        await mesh.owner.serve(
            Self.mirrorRequest("alpha-lead"), from: Self.peer(Self.mirrorID), sink: sink.sink)
        #expect(await sink.ends == [.notDesignated])
        #expect(await mesh.owner.stats.mirrorsServed == 0)
        #expect(await mesh.owner.servedStats(lane("alpha-lead"))?.resets == 1)
    }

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

    @Test func aPromotionOnTheStandbyStillPlacesTheWholeNativeFileAndTheMirrorRefusesOne()
        async throws
    {
        let mesh = try await Mesh.make(worktrees: ["alpha"], committed: true)
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        var whole = Data("{\"type\":\"user\"}\n".utf8)
        try whole.write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        whole.append(Data("{\"type\":\"assistant\"}\n".utf8))
        try whole.write(to: native)
        try mesh.write("alpha", "step.txt", Data("one\n".utf8))
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let ownerCursor = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        let mirrorLane = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(mirrorLane.cursor == ownerCursor)
        // A registered, detached worktree of the third Mac's checkout, with no native copy.
        #expect(LaneWorktree.isAttached(mirrorLane.treeRoot))
        let head = try await GitRunner().run(
            ["symbolic-ref", "-q", "HEAD"], in: mirrorLane.treeRoot.path, timeout: 30)
        #expect(head.status == 1)
        #expect(mirrorLane.nativeRelativePaths.isEmpty)

        // The mirror is never promoted.
        let refused = await mesh.mirror.promote(
            sid("alpha-lead"), ownerGeneration: 1, repoPath: mesh.mirrorRepo,
            destination: URL(fileURLWithPath: mesh.path("mirror-adopted")), branch: "nucleic/alpha",
            rollBackToCheckpoint: false, nativePlacement: nil)
        guard case .failure(.noLane) = refused else {
            Issue.record("a mirror was promoted: \(refused)")
            return
        }
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)

        // The standby, the one promotable copy, places the owner's whole native file.
        let placement = URL(fileURLWithPath: mesh.path("standby-claude/b-1.jsonl"))
        let promoted = await mesh.standby.promote(
            sid("alpha-lead"), ownerGeneration: 1, repoPath: mesh.standbyRepo,
            destination: URL(fileURLWithPath: mesh.path("adopted")), branch: "nucleic/alpha",
            rollBackToCheckpoint: false, nativePlacement: placement)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        #expect(promotion.adopted.nativeTranscript == placement)
        #expect(Self.contents(placement) == whole)
        #expect(Self.contents(promotion.adopted.worktree.appendingPathComponent("step.txt"))
            == Data("one\n".utf8))
        await mesh.standby.finishPromotion(sid("alpha-lead"), committed: true)
    }

    @Test func theStandbyAndTheOwnerNeverFollowAMirrorAndAnElectionSwitchesTheRole() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"])
        defer { mesh.cleanup() }
        // The standby holds the project and its key too: only being the standby keeps it from
        // mirroring a group.
        mesh.knobs.setEligible([Self.mirrorID, Self.standbyID])
        let members = [
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ]
        mesh.publish(members)
        // The owner's own ledger lists its sessions too: it never follows them.
        mesh.ownerHost.setCandidates(members.map { $0.candidate(standby: Self.standbyID) })
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.standby.followedRole(lane("beta-lead")) == .standby)
        #expect(await mesh.link.followsFrom(Self.standbyID).allSatisfy { $0.role == .standby })
        #expect(await mesh.link.followsFrom(Self.ownerID).isEmpty)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        // The standby asking as a mirror is turned away: it follows as `.standby`.
        let sink = MirrorFrameSink()
        await mesh.owner.serve(
            Self.mirrorRequest("alpha-lead"), from: Self.peer(Self.standbyID), sink: sink.sink)
        #expect(await sink.ends == [.notDesignated])

        // The owner elects the third Mac for beta: its mirror is dropped and the lane opens
        // again as a standby's, while the old standby's lane opens again as a mirror; alpha's
        // stay as they were.
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("beta-lead"), path: mesh.path("beta"), branch: "nucleic/beta",
            projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: Self.mirrorID),
            for: sid("beta-lead"))
        let elected = [
            members[0].candidate(standby: Self.standbyID), members[1].candidate(standby: Self.mirrorID),
        ]
        mesh.standbyHost.setCandidates(elected)
        mesh.mirrorHost.setCandidates(elected)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .standby)
        let beta = try #require(await mesh.mirror.replica(lane("beta-lead")))
        #expect(!beta.options.ignoresNativeOps && beta.options.journal)
        #expect(beta.cursor != nil)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.standby.followedRole(lane("beta-lead")) == .mirror)
        #expect(await mesh.standby.replica(lane("beta-lead"))?.options.ignoresNativeOps == true)
        #expect(await mesh.standby.replica(lane("beta-lead"))?.cursor != nil)
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        // Elected back, each switches again.
        mesh.publish(members)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.options.ignoresNativeOps == true)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.cursor != nil)
        #expect(await mesh.standby.followedRole(lane("beta-lead")) == .standby)
        #expect(await mesh.standby.replica(lane("beta-lead"))?.cursor != nil)
        #expect(mesh.standbyLog.starting("lanes: mirror of ").isEmpty)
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

    @Test func aMirrorIsTurnedAwayWhenThePeerIsNotEligibleOrTheSessionCarriesNoLane() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "root"])
        defer { mesh.cleanup() }
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
            Member("root-chat", mesh.path("root"), created: 2, laneless: true),
        ])
        func ask(_ session: String, from peer: SyncLanePeer) async -> [LaneEndReason] {
            let sink = MirrorFrameSink()
            await mesh.owner.serve(Self.mirrorRequest(session), from: peer, sink: sink.sink)
            return await sink.ends
        }
        // The owner's cards say the asking Mac lacks the project's key (or the project, or is no
        // Mac): turned away. Below control scope: turned away.
        #expect(await ask("alpha-lead", from: Self.peer("keyless-mac")) == [.notDesignated])
        #expect(await ask(
            "alpha-lead", from: SyncLanePeer(deviceID: Self.mirrorID, grantedScope: .approve))
            == [.notDesignated])
        // Over the relay, never served at all: no lane rides it.
        let relay = MirrorFrameSink()
        await mesh.owner.serve(
            Self.mirrorRequest("alpha-lead"),
            from: SyncLanePeer(deviceID: Self.mirrorID, grantedScope: .control, isRelay: true),
            sink: relay.sink)
        #expect(await relay.frames.isEmpty)
        // A session sharing another's lane, and one in a project root, carry none to mirror.
        #expect(await ask("alpha-w1", from: Self.peer(Self.mirrorID)) == [.notDesignated])
        #expect(await ask("root-chat", from: Self.peer(Self.mirrorID)) == [.notDesignated])
        #expect(await mesh.owner.stats.mirrorsServed == 0)
        // The lane owner is served to an eligible Mac: a reset, no end.
        let served = MirrorFrameSink()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer(Self.mirrorID), sink: served.sink)
        await served.untilFrames(1)
        #expect(await served.ends.isEmpty)
        #expect(await served.frames.contains { $0.reset != nil })
        #expect(await mesh.owner.stats.mirrorsServed == 1)
        // A re-attach is the same follower, not another.
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer(Self.mirrorID), sink: served.sink)
        #expect(await mesh.owner.stats.mirrorsServed == 1)

        // Follower side: without the key, or the project, the third Mac asks for nothing.
        mesh.knobs.setKeyless(Self.mirrorID, true)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        mesh.knobs.setKeyless(Self.mirrorID, false)
        mesh.mirrorHost.setProjects([])
        await mesh.advance(1)
        #expect(await mesh.link.followsFrom(Self.mirrorID).isEmpty)
        // With both, it mirrors the group's lane. The project-root chat looks like a worktree of
        // its own from here: its owner turns it away once, and it is not asked again.
        mesh.mirrorHost.setProjects([HydrangeaConvergenceProject(
            projectID: "proj", name: "Project", projectUUID: projectUUID, rootPath: mesh.mirrorRepo)])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor != nil)
        #expect(await mesh.mirror.followedRole(lane("root-chat")) == nil)
        #expect(mesh.mirrorLog.starting("lanes: mirror of root-chat ended by") == [
            "lanes: mirror of root-chat ended by \(Self.ownerLabel): notDesignated",
        ])
        #expect(await mesh.link.followsFrom(Self.mirrorID)
            .filter { $0.subject == lane("root-chat") && !$0.stop }.count == 1)
    }

    @Test func aTrunkSessionIsNeverMirroredAndATurnedAwayLaneOwnerPassesTheMirrorOn() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
        ])
        // The ledger still names a lane owner the owner no longer serves (no controller after a
        // relaunch): the owner's view wins, and the mirror goes to the next member.
        mesh.ownerHost.setWorktree(nil, for: sid("alpha-lead"))
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("alpha-w1"), path: mesh.path("alpha"), branch: "nucleic/alpha",
            projectUUID: projectUUID, ownerGeneration: 1), for: sid("alpha-w1"))
        let trunk = mesh.path("proj/.nucleic/trunk")
        mesh.mirrorHost.setCandidates(
            mesh.mirrorHost.candidatesNow + [Member("trunk-chat", trunk, created: 3).candidate(standby: nil)])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead ended by") == [
            "lanes: mirror of alpha-lead ended by \(Self.ownerLabel): sessionGone",
        ])
        // The refusal moved the mirror to the next member in place, tree and state, rather than
        // dropping it: nothing is left under the lead's name.
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead moved to ") == [
            "lanes: mirror of alpha-lead moved to alpha-w1 for alpha",
        ])
        #expect(!FileManager.default.fileExists(atPath: mesh.path("mirror-base/.lanes/alpha-lead")))
        #expect(!FileManager.default.fileExists(
            atPath: HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-lead").path))
        #expect(await mesh.mirror.replica(lane("alpha-w1"))?.treeRoot.path
            == mesh.path("mirror-base/.lanes/alpha-w1"))
        #expect(await mesh.mirror.replica(lane("alpha-w1"))?.cursor != nil)
        #expect(mesh.mirrorLog.starting("lanes: mirroring alpha-w1's lane for alpha from").count == 1)
        #expect(!(await mesh.link.followsFrom(Self.mirrorID).contains { $0.subject == lane("trunk-chat") }))
        // Once the owner serves it, the mirror keeps that member past the refusal's hold.
        await mesh.advance(601)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == .mirror)
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead ended by").count == 1)
    }

    // MARK: - Caps and the ceiling

    @Test func pastTheBoundTheOldestIdleGroupsAreNotMirrored() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta", "gamma"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.mirrorID { environment.maxMirrorLanes = 2 }
        }
        defer { mesh.cleanup() }
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0, updated: 30),
            Member("beta-lead", mesh.path("beta"), created: 1, updated: 10),
            Member("gamma-lead", mesh.path("gamma"), created: 2, status: .running, updated: 5),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        // A turn in flight first, then the most recently active: beta, the oldest idle, waits.
        #expect(await mesh.mirror.followedRole(lane("gamma-lead")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == nil)
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ") == [
            "lanes: mirrors for \(Self.ownerLabel): 2 lanes (3 groups); over the bound of 2, "
                + "1 groups not mirrored (beta-lead)",
        ])
    }

    @Test func aGroupMirroredAlreadyKeepsItsPlaceUnderTheBound() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta", "gamma"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.mirrorID { environment.maxMirrorLanes = 2 }
        }
        defer { mesh.cleanup() }
        let alpha = Member("alpha-lead", mesh.path("alpha"), created: 0, updated: 30)
        let beta = Member("beta-lead", mesh.path("beta"), created: 1, updated: 10)
        mesh.publish([alpha, beta])
        await mesh.advance(1)
        await mesh.advance(1)
        let betaTree = try #require(await mesh.mirror.replica(lane("beta-lead"))?.treeRoot)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.cursor != nil)
        // A third group starts a turn: it ranks behind the two mirrored already, whose trees stay.
        let gamma = Member("gamma-lead", mesh.path("gamma"), created: 2, status: .running, updated: 40)
        mesh.publish([alpha, beta, gamma])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.cursor != nil)
        #expect(FileManager.default.fileExists(atPath: betaTree.appendingPathComponent("README.md").path))
        #expect(await mesh.mirror.followedRole(lane("gamma-lead")) == nil)
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ").last
            == "lanes: mirrors for \(Self.ownerLabel): 2 lanes (3 groups); over the bound of 2, "
                + "1 groups not mirrored (gamma-lead)")
        // One of them leaves the ledger: its mirror goes, and the waiting group takes its place.
        mesh.publish([alpha, gamma], gone: [beta.id])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == nil)
        #expect(!FileManager.default.fileExists(atPath: betaTree.path))
        #expect(await mesh.mirror.followedRole(lane("gamma-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("gamma-lead"))?.cursor != nil)
    }

    @Test func theOwnersCapsAnswerOverloadedAndTheMirrorBacksOff() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID {
                environment.maxMirrorsPerGroup = 2
                environment.maxMirrorsPerOwner = 2
            }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible([Self.mirrorID, "mac-a", "mac-b"])
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ])
        // Another Mac mirrors alpha first.
        let other = MirrorFrameSink()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("mac-a"), sink: other.sink)
        #expect(await other.ends.isEmpty)
        await mesh.advance(1)
        await mesh.advance(1)
        // The third Mac's alpha mirror makes two in all: its beta mirror is past the owner's total.
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor != nil)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.cursor == nil)
        #expect(mesh.mirrorLog.starting("lanes: mirror of beta-lead ended by") == [
            "lanes: mirror of beta-lead ended by \(Self.ownerLabel): overloaded",
        ])
        // Alpha has two mirrors, its own cap.
        let third = MirrorFrameSink()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("mac-b"), sink: third.sink)
        #expect(await third.ends == [.overloaded])
        // Held 60 s, its tree kept: no ask before then.
        let asks = { await mesh.link.followsFrom(Self.mirrorID).filter { $0.subject == lane("beta-lead") }.count }
        let first = await asks()
        await mesh.advance(30)
        await mesh.advance(25)
        #expect(await asks() == first)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        // The other Mac lets go: the next ask, after the back-off, is served.
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("alpha-lead"), role: .mirror, stop: true),
            from: Self.peer("mac-a"), sink: other.sink)
        await mesh.advance(6)
        await mesh.advance(1)
        #expect(await asks() == first + 1)
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.cursor != nil)
        #expect(mesh.mirrorLog.starting("lanes: mirror of beta-lead ended by").count == 1)
    }

    @Test func anOverloadedMirrorsBackOffDoublesWhileTheOwnerKeepsRefusing() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID { environment.maxMirrorsPerOwner = 1 }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible([Self.mirrorID, "mac-a"])
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // Another Mac holds the owner's only mirror the whole time.
        let other = MirrorFrameSink()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("mac-a"), sink: other.sink)
        #expect(await other.ends.isEmpty)
        let asks = {
            await mesh.link.followsFrom(Self.mirrorID).filter { $0.subject == lane("alpha-lead") && !$0.stop }
                .count
        }
        await mesh.advance(1)
        #expect(await asks() == 1)
        // Held 60 s after the first refusal...
        await mesh.advance(1)
        await mesh.advance(30)
        await mesh.advance(25)
        #expect(await asks() == 1)
        await mesh.advance(6)
        #expect(await asks() == 2)
        // ...then 120 s after the second.
        await mesh.advance(60)
        await mesh.advance(55)
        #expect(await asks() == 2)
        await mesh.advance(10)
        #expect(await asks() == 3)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        // Once per change: the same refusal logs once.
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead ended by") == [
            "lanes: mirror of alpha-lead ended by \(Self.ownerLabel): overloaded",
        ])
    }

    @Test func aLaneServesNoMoreMirrorsThanItsGroupCap() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID { environment.maxMirrorsPerGroup = 1 }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible(["mac-a", "mac-b"])
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ])
        func ask(_ session: String, _ peer: String) async -> [LaneEndReason] {
            let sink = MirrorFrameSink()
            await mesh.owner.serve(Self.mirrorRequest(session), from: Self.peer(peer), sink: sink.sink)
            return await sink.ends
        }
        #expect(await ask("alpha-lead", "mac-a") == [])
        #expect(await ask("alpha-lead", "mac-b") == [.overloaded])
        // A re-attach of the mirror it serves is no second one; another lane has room.
        #expect(await ask("alpha-lead", "mac-a") == [])
        #expect(await ask("beta-lead", "mac-b") == [])
        #expect(await mesh.owner.stats.mirrorsServed == 2)
    }

    @Test func theCeilingHoldsAMirrorBackWithNoBudgetWaitWhileTheStandbyFlows() async throws {
        let budget = OutboundByteBudget(processLimit: 512 * 1024 * 1024, peerLimit: 256 * 1024 * 1024)
        let ceiling = 256 * 1024
        let mesh = try await Mesh.make(worktrees: ["alpha"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID {
                environment.outboundBudget = budget
                environment.mirrorPeerCeiling = ceiling
            }
        }
        defer { mesh.cleanup() }
        mesh.mirrorHost.setMirrors(false)
        mesh.knobs.setEligible(["peer-mirror"])
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)], elected: "peer-standby")
        // Both follow with sinks that hold: each frame stays charged until released.
        let standby = MirrorFrameSink()
        let mirror = MirrorFrameSink()
        await standby.hold()
        await mirror.hold()
        await mesh.owner.serve(
            Self.standbyRequest("alpha-lead"), from: Self.peer("peer-standby"), sink: standby.sink)
        await mesh.owner.serve(
            Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mirror"), sink: mirror.sink)
        for index in 0..<5 {
            try mesh.write("alpha", "big-\(index).bin", Data(repeating: UInt8(index + 1), count: 96 * 1024))
            await mesh.owner.noteStepCheckpoint(
                sid("alpha-lead"), stepIndex: index, transcriptSeq: nil, checkpoint: nil, nativeCut: nil)
        }
        #expect(await mesh.owner.stats.mirrorCeilingRefusals > 0)
        // The mirror waits on no budget: nothing is queued on any account.
        #expect(budget.snapshot().waiters == 0)
        let boxes = await mesh.owner.outboxDiagnostics()
        let mirrorBox = try #require(boxes.first { $0.peer == "peer-mirror" })
        let standboxBox = try #require(boxes.first { $0.peer == "peer-standby" })
        #expect(mirrorBox.parked)
        #expect(standboxBox.pendingFrames == HydrangeaNodeLanes.outboxWindow)
        #expect(mirrorBox.pendingFrames < standboxBox.pendingFrames)
        #expect((budget.snapshot().peer("peer-mirror")?.charged ?? 0) <= ceiling)
        // Released, the backstop catches the mirror up: it gets every op the standby got.
        await standby.release()
        await mirror.release()
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let lastOp = { (frames: [LaneFrame]) in frames.compactMap(\.opSeqRange?.upperBound).max() ?? 0 }
        let tip = try #require(await mesh.owner.servedCursor(lane("alpha-lead"))).opSeq
        #expect(lastOp(await mirror.frames) == tip)
        #expect(lastOp(await standby.frames) == tip)
    }

    @Test func theProcessCeilingHoldsAMirrorBackAndTheBackstopLeavesItAloneMeanwhile() async throws {
        let budget = OutboundByteBudget(processLimit: 512 * 1024 * 1024, peerLimit: 256 * 1024 * 1024)
        let ceiling = 128 * 1024
        let mesh = try await Mesh.make(worktrees: ["alpha"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID {
                environment.outboundBudget = budget
                environment.mirrorProcessCeiling = ceiling
            }
        }
        defer { mesh.cleanup() }
        mesh.mirrorHost.setMirrors(false)
        mesh.knobs.setEligible(["peer-mirror"])
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)], elected: "peer-standby")
        // Only the standby's sink holds: its frames keep the process charged; the mirror's own
        // device holds nothing.
        let standby = MirrorFrameSink()
        let mirror = MirrorFrameSink()
        await standby.hold()
        await mesh.owner.serve(
            Self.standbyRequest("alpha-lead"), from: Self.peer("peer-standby"), sink: standby.sink)
        await mesh.owner.serve(
            Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mirror"), sink: mirror.sink)
        for index in 0..<5 {
            try mesh.write("alpha", "big-\(index).bin", Data(repeating: UInt8(index + 1), count: 96 * 1024))
            await mesh.owner.noteStepCheckpoint(
                sid("alpha-lead"), stepIndex: index, transcriptSeq: nil, checkpoint: nil, nativeCut: nil)
        }
        #expect(budget.snapshot().processCharged > ceiling)
        #expect((budget.snapshot().peer("peer-mirror")?.charged ?? 0) < ceiling)
        let refused = await mesh.owner.stats.mirrorCeilingRefusals
        #expect(refused > 0)
        #expect(budget.snapshot().waiters == 0)
        let mirrorBox = try #require(await mesh.owner.outboxDiagnostics().first { $0.peer == "peer-mirror" })
        #expect(mirrorBox.parked)
        // Over the ceiling, the 1 s backstop does not ask again for the mirror on every tick.
        for _ in 0..<3 {
            mesh.clock.advance(by: .seconds(1))
            await mesh.owner.tick()
        }
        #expect(await mesh.owner.stats.mirrorCeilingRefusals == refused)
        // The standby's frames go: the backstop catches the mirror up to the tip.
        await standby.release()
        for _ in 0..<4 { await mesh.advance(1) }
        let lastOp = { (frames: [LaneFrame]) in frames.compactMap(\.opSeqRange?.upperBound).max() ?? 0 }
        let tip = try #require(await mesh.owner.servedCursor(lane("alpha-lead"))).opSeq
        #expect(lastOp(await mirror.frames) == tip)
        #expect(lastOp(await standby.frames) == tip)
    }

    // MARK: - Coverage and promotion

    @Test func aMirrorIsNoCoverageAndNoPreparedCheckout() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor != nil)
        #expect(await mesh.mirror.laneCoverage.isEmpty)
        #expect(await mesh.mirror.coverageState.held.isEmpty)
        #expect(await mesh.mirror.preparedCheckout(sid("alpha-lead")) == nil)
        #expect(await mesh.mirror.leaseCheckoutTree(sid("alpha-lead")) == nil)
        #expect(await mesh.mirror.stagedTree(sid("alpha-lead")) == nil)
        #expect(await mesh.mirror.stagedTree(sid("alpha-w1")) == nil)
        for session in ["alpha-lead", "alpha-w1"] {
            let result = await mesh.mirror.promote(
                sid(session), ownerGeneration: 1, repoPath: mesh.mirrorRepo,
                destination: URL(fileURLWithPath: mesh.path("adopted-\(session)")),
                branch: "nucleic/alpha", rollBackToCheckpoint: false, nativePlacement: nil)
            guard case .failure(.noLane) = result else {
                Issue.record("\(session) promoted from a mirror: \(result)")
                return
            }
        }
        // The standby's lane covers both, as before.
        #expect(Set(await mesh.standby.laneCoverage.map(\.sessionID)) == [sid("alpha-lead"), sid("alpha-w1")])
    }

    // MARK: - Pacing and the native tail (the edits in shared code)

    @Test func firstResetsQueueMirrorsBehindSessionAndRootLanes() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta", "gamma", "root"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID { environment.maxConcurrentFirstResets = 1 }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible(["peer-mac"])
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
            Member("gamma-lead", mesh.path("gamma"), created: 2),
        ], elected: "elsewhere")
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("gamma-lead"), path: mesh.path("gamma"), branch: "nucleic/gamma",
            projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: "peer-mac"),
            for: sid("gamma-lead"))
        let rootProject = UUID()
        mesh.ownerHost.setProjects([HydrangeaConvergenceProject(
            projectID: "root", name: "Root", projectUUID: rootProject, rootPath: mesh.path("root"))])
        let root = LaneSubject.projectRoot(projectUUID: rootProject, writerDeviceID: Self.ownerID)
        // One peer, one slot: a mirror takes it. A second mirror, a root lane and a standby lane
        // wait, the standby's ahead of the root's and both ahead of the mirror's.
        let sinks = (MirrorFrameSink(), MirrorFrameSink(), MirrorFrameSink(), MirrorFrameSink())
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mac"), sink: sinks.0.sink)
        await mesh.owner.serve(Self.mirrorRequest("beta-lead"), from: Self.peer("peer-mac"), sink: sinks.1.sink)
        await mesh.owner.serve(LaneFollowRequest(subject: root), from: Self.peer("peer-mac"), sink: sinks.2.sink)
        await mesh.owner.serve(Self.standbyRequest("gamma-lead"), from: Self.peer("peer-mac"), sink: sinks.3.sink)
        #expect(await sinks.1.ends.isEmpty)
        #expect(await sinks.3.ends.isEmpty)
        let state = await mesh.owner.firstResetState(peer: "peer-mac")
        #expect(state.active == [lane("alpha-lead")])
        #expect(state.waiting == [lane("gamma-lead"), root, lane("beta-lead")])
        // The slot frees: the standby's lane goes first, the mirror still last.
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("alpha-lead"), role: .mirror, stop: true),
            from: Self.peer("peer-mac"), sink: sinks.0.sink)
        let next = await mesh.owner.firstResetState(peer: "peer-mac")
        #expect(next.active == [lane("gamma-lead")])
        #expect(next.waiting == [root, lane("beta-lead")])
    }

    @Test func mirrorsHoldAllButOneFirstResetSlotAndASwitchOffFreesTheirs() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta", "gamma", "root"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID { environment.maxConcurrentFirstResets = 2 }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible(["peer-mac"])
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
            Member("gamma-lead", mesh.path("gamma"), created: 2),
        ], elected: "elsewhere")
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("gamma-lead"), path: mesh.path("gamma"), branch: "nucleic/gamma",
            projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: "peer-mac"),
            for: sid("gamma-lead"))
        let rootProject = UUID()
        mesh.ownerHost.setProjects([HydrangeaConvergenceProject(
            projectID: "root", name: "Root", projectUUID: rootProject, rootPath: mesh.path("root"))])
        let root = LaneSubject.projectRoot(projectUUID: rootProject, writerDeviceID: Self.ownerID)
        // Two slots, the peer's sinks never ack (no reset finishes). Its first mirror takes one;
        // its second waits though a slot is free, which its standby lane then takes at once.
        let sinks = (MirrorFrameSink(), MirrorFrameSink(), MirrorFrameSink(), MirrorFrameSink())
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mac"), sink: sinks.0.sink)
        await mesh.owner.serve(Self.mirrorRequest("beta-lead"), from: Self.peer("peer-mac"), sink: sinks.1.sink)
        var state = await mesh.owner.firstResetState(peer: "peer-mac")
        #expect(state.active == [lane("alpha-lead")])
        #expect(state.waiting == [lane("beta-lead")])
        await mesh.owner.serve(Self.standbyRequest("gamma-lead"), from: Self.peer("peer-mac"), sink: sinks.2.sink)
        await mesh.owner.serve(LaneFollowRequest(subject: root), from: Self.peer("peer-mac"), sink: sinks.3.sink)
        state = await mesh.owner.firstResetState(peer: "peer-mac")
        #expect(state.active == [lane("alpha-lead"), lane("gamma-lead")])
        #expect(state.waiting == [root, lane("beta-lead")])
        // The owner switches mirrors off: its mirrors end, mid-reset or waiting, and the slot the
        // first held goes to the root lane next in line.
        mesh.ownerHost.setMirrors(false)
        mesh.clock.advance(by: .seconds(3))
        await mesh.owner.tick()
        state = await mesh.owner.firstResetState(peer: "peer-mac")
        #expect(state.active == [lane("gamma-lead"), root])
        #expect(state.waiting.isEmpty)
        await sinks.0.untilEnded()
        await sinks.1.untilEnded()
        #expect(await sinks.0.ends == [.notDesignated])
        #expect(await sinks.1.ends == [.notDesignated])
        #expect(await sinks.2.ends.isEmpty)
        #expect(await sinks.3.ends.isEmpty)
    }

    @Test func aMirrorGivenAWaitingFirstResetSlotLeavesTheNativeTailAlone() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.ownerID { environment.maxConcurrentFirstResets = 1 }
        }
        defer { mesh.cleanup() }
        mesh.knobs.setEligible(["peer-mac"])
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        try Data(repeating: 0x66, count: 6 * 1024).write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "b-1", relativePath: "projects/alpha/b-1.jsonl"),
            for: sid("alpha-lead"))
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ], elected: "peer-standby")
        // A standby follows alpha and has its native file.
        let standby = MirrorFrameSink()
        await mesh.owner.serve(
            Self.standbyRequest("alpha-lead"), from: Self.peer("peer-standby"), sink: standby.sink)
        await standby.untilFrames(2)
        #expect(try Self.nativeAppends(await standby.frames).reduce(0) { $0 + $1.count } == 6 * 1024)
        let before = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        // Another Mac's one slot goes to its beta mirror; its alpha mirror waits, then is given
        // the slot when beta's lets go: the native tail stays where the standby has it.
        let sinks = (MirrorFrameSink(), MirrorFrameSink())
        await mesh.owner.serve(Self.mirrorRequest("beta-lead"), from: Self.peer("peer-mac"), sink: sinks.0.sink)
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mac"), sink: sinks.1.sink)
        #expect(await mesh.owner.firstResetState(peer: "peer-mac").waiting == [lane("alpha-lead")])
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("beta-lead"), role: .mirror, stop: true),
            from: Self.peer("peer-mac"), sink: sinks.0.sink)
        #expect(await mesh.owner.firstResetState(peer: "peer-mac").active == [lane("alpha-lead")])
        await sinks.1.untilFrames(1)
        await mesh.owner.tick()
        await mesh.owner.tick()
        #expect(await sinks.1.frames.contains { $0.reset != nil })
        #expect(await mesh.owner.servedCursor(lane("alpha-lead")) == before)
        #expect(try Self.nativeAppends(await standby.frames).reduce(0) { $0 + $1.count } == 6 * 1024)
    }

    @Test func aFollowerAsksForItsStandbyLanesBeforeItsMirrors() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"])
        defer { mesh.cleanup() }
        // The third Mac mirrors alpha and stands by for beta; an owner hands out first-reset
        // slots in the order the attaches come, so the standby's lane asks first.
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ], elected: "elsewhere")
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("beta-lead"), path: mesh.path("beta"), branch: "nucleic/beta",
            projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: Self.mirrorID),
            for: sid("beta-lead"))
        mesh.mirrorHost.setCandidates([
            Member("alpha-lead", mesh.path("alpha"), created: 0).candidate(standby: "elsewhere"),
            Member("beta-lead", mesh.path("beta"), created: 1).candidate(standby: Self.mirrorID),
        ])
        await mesh.advance(1, order: [Self.ownerID, Self.mirrorID])
        let asked = await mesh.link.followsFrom(Self.mirrorID)
        #expect(asked.map(\.subject) == [lane("beta-lead"), lane("alpha-lead")])
        #expect(asked.map(\.role) == [.standby, .mirror])
    }

    @Test func aMirrorNeverReadsOrRestartsTheNativeTail() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        try Data(repeating: 0x63, count: 8 * 1024).write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        // Elected elsewhere: only the third Mac follows, as a mirror. The native file is never
        // read for it, so the lane's ring takes no native op.
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)], elected: "elsewhere")
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        let mirrorOnly = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        try Data(repeating: 0x63, count: 12 * 1024).write(to: native)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedCursor(lane("alpha-lead")) == mirrorOnly)
        #expect(await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.mirror] == 1)
        #expect(await mesh.owner.servedStats(lane("alpha-lead"))?.nativeTailResets == 0)

        // The standby attaches: its reset starts the native tail, and the file goes out whole.
        let standby = MirrorFrameSink()
        await mesh.owner.serve(
            Self.standbyRequest("alpha-lead"), from: Self.peer("elsewhere"), sink: standby.sink)
        await standby.untilFrames(2)
        await mesh.advance(1)
        let withStandby = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        #expect(withStandby.opSeq > mirrorOnly.opSeq)
        #expect(try Self.nativeAppends(await standby.frames).reduce(0) { $0 + $1.count } == 12 * 1024)
        // A mirror's reset (a cold attach) restarts nothing: the ring takes no native op, and the
        // standby is sent nothing again.
        let cold = MirrorFrameSink()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer(Self.mirrorID), sink: cold.sink)
        await cold.untilFrames(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.mirror] == 2)
        #expect(await mesh.owner.servedStats(lane("alpha-lead"))?.nativeTailResets == 1)
        #expect(await mesh.owner.servedCursor(lane("alpha-lead")) == withStandby)
        #expect(try Self.nativeAppends(await standby.frames).reduce(0) { $0 + $1.count } == 12 * 1024)
        #expect(await cold.frames.contains { $0.reset != nil })
    }

    @Test func aParkedMirrorNeverDefersTheStandbysNativeFile() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.knobs.setEligible([Self.mirrorID, "peer-mac"])
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        var whole = Data(repeating: 0x64, count: 4 * 1024)
        try whole.write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        // A mirror's sink holds: its window fills, and it parks.
        let mirror = MirrorFrameSink()
        await mirror.hold()
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mac"), sink: mirror.sink)
        for index in 0..<6 {
            try mesh.write("alpha", "file-\(index).txt", Data("\(index)\n".utf8))
            await mesh.owner.noteStepCheckpoint(
                sid("alpha-lead"), stepIndex: index, transcriptSeq: nil, checkpoint: nil, nativeCut: nil)
        }
        let box = try #require(await mesh.owner.outboxDiagnostics().first { $0.peer == "peer-mac" })
        #expect(box.parked && box.pendingFrames >= HydrangeaNodeLanes.outboxWindow)
        // The native file grows: the standby gets its bytes; the parked mirror holds nothing up.
        // Sampled once the standby took the six checkpoints' frames: its own window (not the
        // mirror's) may defer a poll while they are still on the way.
        await mesh.settle()
        let deferred = await mesh.owner.stats.nativePollsDeferred
        whole.append(Data(repeating: 0x65, count: 4 * 1024))
        try whole.write(to: native)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.stats.nativePollsDeferred == deferred)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)
        await mirror.release()
    }

    @Test func aMirrorReachingTheNextLaneOwnerFirstLeavesTheStandbyItsCursor() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let lead = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let worker = Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1)
        mesh.publish([lead, worker])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        // A local file in the mirror, on a path the lane never wrote.
        let leadTree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        try Data("mine\n".utf8).write(to: leadTree.appendingPathComponent("local-note.txt"))
        // The lead goes: the worker carries the worktree's lane now. The mirror reaches the owner
        // first; the lane carries on under the worker, and both the mirror, moved there in place,
        // and the standby resume from their cursors.
        let mirrorFirst = [Self.ownerID, Self.mirrorID, Self.standbyID]
        mesh.publish([worker], gone: [lead.id])
        await mesh.advance(3, order: mirrorFirst)
        await mesh.advance(1, order: mirrorFirst)
        await mesh.advance(1, order: mirrorFirst)
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == .mirror)
        #expect(await mesh.standby.followedRole(lane("alpha-w1")) == .standby)
        let stats = try #require(await mesh.owner.servedStats(lane("alpha-w1")))
        #expect(stats.resetsByRole[.standby, default: 0] == 0)
        #expect(stats.resetsByRole[.mirror, default: 0] == 0)
        #expect(stats.cursorResumes >= 2)
        #expect(mesh.ownerLog.starting("lanes: session alpha-w1 now carries alpha-lead's lane").count == 1)
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead moved to ") == [
            "lanes: mirror of alpha-lead moved to alpha-w1 for alpha; cursor kept",
        ])
        let tip = await mesh.owner.servedCursor(lane("alpha-w1"))
        #expect(await mesh.standby.replica(lane("alpha-w1"))?.cursor == tip)
        let moved = try #require(await mesh.mirror.replica(lane("alpha-w1")))
        #expect(moved.cursor == tip)
        #expect(!FileManager.default.fileExists(atPath: leadTree.path))
        #expect(Self.contents(moved.treeRoot.appendingPathComponent("local-note.txt")) == Data("mine\n".utf8))
        #expect(Self.contents(moved.treeRoot.appendingPathComponent("README.md")) == Data("# alpha\n".utf8))
    }

    // MARK: - The switch

    @Test func anOwnerSwitchedOffEndsItsMirrorsAndServesItsStandbyOn() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor != nil)
        mesh.ownerHost.setMirrors(false)
        await mesh.advance(3)
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead ended by") == [
            "lanes: mirror of alpha-lead ended by \(Self.ownerLabel): notDesignated",
        ])
        #expect(await mesh.owner.outboxDiagnostics().map(\.peer) == [Self.standbyID])
        try mesh.write("alpha", "after.txt", Data("after\n".utf8))
        await mesh.advance(2)
        await mesh.advance(1)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(Self.contents(standbyLane.treeRoot.appendingPathComponent("after.txt")) == Data("after\n".utf8))
        let asks = {
            await mesh.link.followsFrom(Self.mirrorID).filter { $0.subject == lane("alpha-lead") && !$0.stop }
                .count
        }
        #expect(await asks() == 1)
        // The mirror stays, tree and cursor, held: the refusal deletes nothing.
        let mirrorLane = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(mirrorLane.cursor != nil)
        #expect(FileManager.default.fileExists(atPath: mirrorLane.treeRoot.appendingPathComponent("README.md").path))
        // Its next Welcome carries no bit: past the refusal's hold it is not asked again, and is
        // kept held.
        mesh.knobs.advertise(Self.ownerID, false)
        await mesh.advance(601)
        await mesh.advance(1)
        #expect(await asks() == 1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ").last
            == "lanes: mirrors for \(Self.ownerLabel): 1 lanes (1 groups); 1 held")
        // Switched on again, its Welcome says so: the mirror is asked again at once and catches up.
        mesh.ownerHost.setMirrors(true)
        mesh.knobs.advertise(Self.ownerID, true)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await asks() == 2)
        #expect(Self.contents(mirrorLane.treeRoot.appendingPathComponent("after.txt")) == Data("after\n".utf8))
        let tip = await mesh.owner.servedCursor(lane("alpha-lead"))
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.cursor == tip)
    }

    @Test func aMacSwitchedOffDropsItsMirrorsAndTheirTrees() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        let tree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(FileManager.default.fileExists(atPath: tree.appendingPathComponent("README.md").path))
        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        #expect(await mesh.link.followsFrom(Self.mirrorID).last?.stop == true)
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ").last
            == "lanes: mirrors for \(Self.ownerLabel): 0 lanes (0 groups)")
        await mesh.advance(1)
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ").count == 2)
    }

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

    @Test func aDemotedStandbysStagedTreeGoesOnceItsMirrorIsLiveAndAReElectionPlacesTheWholeNativeFile()
        async throws
    {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let (native, relative, staging) = try Self.stagedNative(mesh)
        var whole = Data(repeating: 0x61, count: 40 * 1024) + Data("\n".utf8)
        try whole.write(to: native)
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        mesh.publish([member])
        await mesh.advance(1)
        await mesh.advance(1)
        let finalPath = (staging as NSString).appendingPathComponent("alpha-lead")
        #expect(await mesh.standby.stagedTree(sid("alpha-lead"))?.path == finalPath)
        #expect(Self.contents(await mesh.standby.replica(lane("alpha-lead"))?.nativeFile(relative)) == whole)

        // The owner elects the third Mac: the standby's staged lane is set down and it mirrors the
        // group instead, taking the native file's growth hollow; once its mirror is live, the
        // set-down tree at the final path goes.
        mesh.publish([member], elected: Self.mirrorID)
        let before = await mesh.link.framesTo(Self.standbyID).count
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .standby)
        whole.append(Data(repeating: 0x62, count: 30 * 1024) + Data("\n".utf8))
        try whole.write(to: native)
        try mesh.write("alpha", "step.txt", Data("one\n".utf8))
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(lane("alpha-lead"))?.cursor != nil)
        #expect(await mesh.standby.isSetDown(sid("alpha-lead")) == false)
        #expect(!FileManager.default.fileExists(atPath: finalPath))
        #expect(mesh.standbyLog.starting("lanes: session alpha-lead's staged tree at ").count == 1)
        let hollow = try Self.nativeAppends(Array(await mesh.link.framesTo(Self.standbyID).dropFirst(before)))
        #expect(!hollow.isEmpty && hollow.allSatisfy(\.isEmpty))
        #expect(Self.contents(await mesh.mirror.replica(lane("alpha-lead"))?.nativeFile(relative)) == whole)

        // Elected back: the lane is staged afresh at the final path, and its reset brings the
        // owner's whole native file, byte for byte, into the lane and to its placement.
        mesh.publish([member])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        #expect(standbyLane.treeRoot.path == finalPath)
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)
        #expect(Self.contents(
            URL(fileURLWithPath: staging).appendingPathComponent("native").appendingPathComponent(relative))
            == whole)
        #expect(Self.contents(standbyLane.treeRoot.appendingPathComponent("step.txt")) == Data("one\n".utf8))
        let tip = await mesh.owner.servedCursor(lane("alpha-lead"))
        #expect(standbyLane.cursor == tip)
        #expect(!FileManager.default.fileExists(atPath: mesh.path("standby-base/.lanes/alpha-lead")))
        #expect(mesh.standbyLog.starting("lanes: session alpha-lead switches from mirror to standby").count == 1)
    }

    @Test func aStandbyReopenedInPlaceOfAMirrorResetsAndNeverAppliesAHollowAppend() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let (native, relative, staging) = try Self.stagedNative(mesh)
        var whole = Data(repeating: 0x61, count: 40 * 1024) + Data("\n".utf8)
        try whole.write(to: native)
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        mesh.publish([member])
        await mesh.advance(1)
        await mesh.advance(1)
        let finalPath = (staging as NSString).appendingPathComponent("alpha-lead")
        #expect(await mesh.standby.replica(lane("alpha-lead"))?.cursor != nil)

        // Cut off as the owner elects the third Mac: the staged lane is set down with its cursor,
        // and the mirror opened in its place never completes a reset.
        await mesh.link.setCut(Self.standbyID, true)
        mesh.publish([member], elected: Self.mirrorID)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.standby.replica(lane("alpha-lead"))?.cursor == nil)
        #expect(await mesh.standby.isSetDown(sid("alpha-lead")))
        whole.append(Data(repeating: 0x62, count: 30 * 1024) + Data("\n".utf8))
        try whole.write(to: native)
        await mesh.advance(1)
        await mesh.advance(1)

        // Elected back and reachable again: the set-down lane reopens in place of the mirror
        // without its cursor, so it resets, and the owner's native tail starts over for it.
        let resets = await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.standby] ?? 0
        mesh.publish([member])
        await mesh.link.setCut(Self.standbyID, false)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(await mesh.standby.followedRole(lane("alpha-lead")) == .standby)
        #expect(standbyLane.treeRoot.path == finalPath)
        let reset = await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.standby] ?? 0
        #expect(reset > resets)
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)

        // A hollow append from a stream meant for a mirror reaches it after all: drift, never
        // applied. The lane resets again and still holds the whole file, with no gap of zeros.
        let tip = try #require(await mesh.owner.servedCursor(lane("alpha-lead")))
        let sealer = LaneSealer(key: LaneTestMesh.key)
        let stale = LaneFrame(
            subject: lane("alpha-lead"), epoch: tip.epoch, frameSeq: 1_000_000, ownerGeneration: 1,
            sealedOps: try sealer.seal(LaneBatch(ops: [LaneOpRecord(
                opSeq: tip.opSeq + 1,
                op: .nativeAppend(
                    backendSessionID: "b-1", relativePath: relative, offset: UInt64(whole.count),
                    bytes: Data()))])),
            keyGeneration: sealer.wireKeyGeneration)
        await mesh.standby.receive(stale, from: Self.ownerID)
        whole.append(Data("{\"type\":\"user\"}\n".utf8))
        try whole.write(to: native)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect((await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.standby] ?? 0) > reset)
        let held = try #require(Self.contents(standbyLane.nativeFile(relative)))
        #expect(held == whole)
        #expect(!held.contains(0))
        let end = await mesh.owner.servedCursor(lane("alpha-lead"))
        #expect(standbyLane.cursor == end)
    }

    @Test func aStandbyBackAfterAMirrorOnlySpellResumesByCursorAndTakesTheNativeGrowth() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("owner-native.jsonl")
        let relative = "projects/alpha/b-1.jsonl"
        var whole = Data(repeating: 0x63, count: 8 * 1024) + Data("\n".utf8)
        try whole.write(to: native)
        mesh.ownerHost.setNative(
            HydrangeaNativeTranscriptLocation(url: native, backendSessionID: "b-1", relativePath: relative),
            for: sid("alpha-lead"))
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        let standbyLane = try #require(await mesh.standby.replica(lane("alpha-lead")))
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        let start = try #require(await mesh.owner.servedStats(lane("alpha-lead")))

        // The standby is cut off long enough for the owner to drop it: only the mirror follows,
        // and the native file is not read meanwhile, however it grows.
        await mesh.link.setCut(Self.standbyID, true)
        await mesh.advance(6)
        await mesh.advance(1)
        #expect(await mesh.owner.outboxDiagnostics().map(\.peer) == [Self.mirrorID])
        let mirrorOnly = await mesh.owner.servedCursor(lane("alpha-lead"))
        whole.append(Data(repeating: 0x64, count: 6 * 1024) + Data("\n".utf8))
        try whole.write(to: native)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedCursor(lane("alpha-lead")) == mirrorOnly)

        // Back: it resumes from its cursor, and the growth reaches it from where its copy ends.
        await mesh.link.setCut(Self.standbyID, false)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let stats = try #require(await mesh.owner.servedStats(lane("alpha-lead")))
        #expect(stats.resetsByRole[.standby, default: 0] == start.resetsByRole[.standby, default: 0])
        #expect(stats.cursorResumes > start.cursorResumes)
        #expect(Self.contents(standbyLane.nativeFile(relative)) == whole)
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

    @Test func aRelaunchResumesAMirrorStillWantedAndCollectsOneThatIsNot() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta"], committed: true)
        defer { mesh.cleanup() }
        let alpha = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let beta = Member("beta-lead", mesh.path("beta"), created: 1)
        mesh.publish([alpha, beta])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let alphaTree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        let betaTree = try #require(await mesh.mirror.replica(lane("beta-lead"))?.treeRoot)
        #expect(await Self.untilAttached(alphaTree))
        try Data("mine\n".utf8).write(to: betaTree.appendingPathComponent("local-note.txt"))
        let resumes = await mesh.owner.servedStats(lane("beta-lead"))?.cursorResumes ?? 0

        // The third Mac relaunches; alpha's session left the ledger while it was down.
        let relaunched = await mesh.relaunchMirror()
        mesh.publish([beta], gone: [alpha.id])
        await mesh.advance(1)
        await mesh.advance(1)
        // Beta's mirror, still wanted, resumes from its cursor, its local file kept.
        #expect(await relaunched.followedRole(lane("beta-lead")) == .mirror)
        let stats = try #require(await mesh.owner.servedStats(lane("beta-lead")))
        #expect(stats.cursorResumes > resumes)
        #expect(stats.resetsByRole[.mirror, default: 0] == 1)
        #expect(Self.contents(betaTree.appendingPathComponent("local-note.txt")) == Data("mine\n".utf8))
        // Alpha's, no longer wanted, waits out the grace, then goes: its worktree through git,
        // then its state.
        #expect(await relaunched.followedRole(lane("alpha-lead")) == nil)
        #expect(FileManager.default.fileExists(atPath: alphaTree.path))
        await mesh.advance(61)
        #expect(!FileManager.default.fileExists(atPath: alphaTree.path))
        let sessions = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot)
        #expect(!FileManager.default.fileExists(atPath: sessions.state(named: "alpha-lead").path))
        #expect(FileManager.default.fileExists(atPath: sessions.state(named: "beta-lead")
            .appendingPathComponent(HydrangeaLaneSessionDirectories.mirrorRecordFile).path))
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's mirror from an earlier run")
            .count == 1)
        let worktrees = try await GitRunner().run(
            ["worktree", "list", "--porcelain"], in: mesh.mirrorRepo, timeout: 30)
        #expect(!worktrees.stdout.contains("alpha-lead"))
    }

    @Test func theEarlierRunSweepLeavesAMirrorsTreeAlone() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"], committed: true)
        defer { mesh.cleanup() }
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let tree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(await Self.untilAttached(tree))
        // An earlier run's standby lane of the same session, under the same lane path: the sweep
        // that collects it (the session's group is another Mac's to stand by for) removes its
        // state and leaves the mirror's tree, a detached worktree, alone.
        let leftover = mesh.mirrorRoot.appendingPathComponent("lanes/alpha-lead")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: leftover.appendingPathComponent("lane.json"))
        let resumes = await mesh.owner.servedStats(lane("alpha-lead"))?.cursorResumes ?? 0
        let relaunched = await mesh.relaunchMirror()
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's lane from an earlier run")
            .count == 1)
        #expect(LaneWorktree.isAttached(tree))
        #expect(Self.contents(tree.appendingPathComponent("README.md")) == Data("# alpha\n".utf8))
        #expect(await relaunched.followedRole(lane("alpha-lead")) == .mirror)
        #expect((await mesh.owner.servedStats(lane("alpha-lead"))?.cursorResumes ?? 0) > resumes)
    }

    @Test func aBaseNotHereYetBacksOffItsGitFromFiveSecondsDoubling() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"], committed: true)
        defer { mesh.cleanup() }
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        let tree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(await Self.untilAttached(tree))
        // The owner commits: the lane's base moves to a commit the third Mac's checkout lacks.
        let git = GitRunner()
        let owner = mesh.path("alpha")
        try mesh.write("alpha", "next.txt", Data("next\n".utf8))
        _ = try await git.checked(["add", "-A"], in: owner)
        _ = try await git.checked(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "next"], in: owner)
        let head = try await git.run(["rev-parse", "HEAD"], in: owner, timeout: 30).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var spins = 0
        while await mesh.mirror.replica(lane("alpha-lead"))?.state.base != head, spins < 10 {
            spins += 1
            await mesh.advance(1)
        }
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.state.base == head)
        // Its HEAD cannot move there yet: git runs again only after 5 s, then after 10 s more.
        let tried = await mesh.mirror.worktreeGitPasses
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.worktreeGitPasses == tried)
        await mesh.advance(2)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 1)
        await mesh.advance(5)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 1)
        await mesh.advance(5)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 2)
        // The commit arrives: the next try, 20 s on, moves HEAD, and git goes quiet again.
        _ = try await git.checked(["fetch", "-q", owner, "nucleic/alpha"], in: mesh.mirrorRepo)
        await mesh.advance(10)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 2)
        await mesh.advance(10)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 3)
        let moved = try await git.run(["rev-parse", "HEAD"], in: tree.path, timeout: 30).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(moved == head)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.worktreeGitPasses == tried + 3)
    }

    // MARK: - The owner's watch and its other followers

    @Test func aServedRootLanesWatchLeavesTheLaneDirectoryOut() async throws {
        let mesh = try await Mesh.make(worktrees: ["root", "alpha"])
        defer { mesh.cleanup() }
        let source = MirrorRecordingSource()
        mesh.ownerHost.setTreeChangeSource(source)
        let rootPath = mesh.path("root")
        let rootProject = UUID()
        mesh.ownerHost.setProjects([HydrangeaConvergenceProject(
            projectID: "root", name: "Root", projectUUID: rootProject, rootPath: rootPath)])
        // The host's worktrees, and so its lanes, live under the root.
        mesh.ownerHost.setLaneBase((rootPath as NSString).appendingPathComponent(".nucleic/worktrees"))
        let root = LaneSubject.projectRoot(projectUUID: rootProject, writerDeviceID: Self.ownerID)
        let sink = MirrorFrameSink()
        await mesh.owner.serve(LaneFollowRequest(subject: root), from: Self.peer("peer-mac"), sink: sink.sink)
        #expect(source.options(under: rootPath)?.excludedPrefixes == [".nucleic/worktrees"])
        #expect(source.options(under: rootPath)?.excludesNestedWatches == true)
        // A session lane's watch leaves nothing out.
        mesh.knobs.setEligible(["peer-mac"])
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)], elected: "elsewhere")
        await mesh.owner.serve(Self.mirrorRequest("alpha-lead"), from: Self.peer("peer-mac"), sink: sink.sink)
        #expect(source.options(under: mesh.path("alpha"))?.excludedPrefixes == [])
    }

    @Test func anAttachThatFindsTheLaneMovedEndsTheFollowersAlreadyOnIt() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha"])
        defer { mesh.cleanup() }
        mesh.knobs.setEligible(["peer-mirror"])
        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)], elected: "peer-standby")
        let standby = MirrorFrameSink()
        await mesh.owner.serve(
            Self.standbyRequest("alpha-lead"), from: Self.peer("peer-standby"), sink: standby.sink)
        await standby.untilFrames(1)
        #expect(await standby.ends.isEmpty)
        // The owner stamps the session anew, and a mirror asks before the lane's own look sees
        // it: the lane starts over for the mirror, and the standby is told, not left to stall.
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("alpha-lead"), path: mesh.path("alpha"), branch: "nucleic/alpha",
            projectUUID: projectUUID, ownerGeneration: 2, standbyDeviceID: "peer-standby"),
            for: sid("alpha-lead"))
        let mirror = MirrorFrameSink()
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("alpha-lead"), role: .mirror, ownerGeneration: 2),
            from: Self.peer("peer-mirror"), sink: mirror.sink)
        await standby.untilEnded()
        await mirror.untilFrames(1)
        #expect(await standby.ends == [.ownerChanged])
        #expect(await mirror.ends.isEmpty)
        #expect(await mirror.frames.contains { $0.reset != nil && $0.ownerGeneration == 2 })
    }
}
