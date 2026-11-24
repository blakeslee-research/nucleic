import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

private let ownerMac = LaneTestMesh.ownerID
private let standbyMac = LaneTestMesh.standbyID
private let projectUUID = UUID(uuidString: "5A4E0000-0000-4000-8000-00000000B9B9")!
private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// The owner's host in these tests: a `LaneTestDelegate`, plus the live sessions its worktrees
/// name (`standbySessions`), which the owner reads before it keeps a lane its session left.
final class SharedLaneOwnerHost: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    let lanes = LaneTestDelegate()
    private let lock = NSLock()
    private var live: [SessionID: HydrangeaSessionWorktree] = [:]

    func setWorktree(_ worktree: HydrangeaSessionWorktree?, for id: SessionID) {
        lock.withLock { live[id] = worktree }
        lanes.setWorktree(worktree, for: id)
    }
    func setLeaseHolders(_ holders: Set<String>, for id: SessionID) {
        lanes.setLeaseHolders(holders, for: id)
    }
    func setNative(_ location: HydrangeaNativeTranscriptLocation?, for id: SessionID) {
        lanes.setNative(location, for: id)
    }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] {
        await lanes.convergenceProjects()
    }
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
        await lanes.sessionWorktree(id)
    }
    func laneLeaseHolders(_ id: SessionID) async -> Set<String> { await lanes.laneLeaseHolders(id) }
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
        await lanes.nativeTranscript(id)
    }
    func standbySessions() async -> [HydrangeaStandbySession] {
        lock.withLock {
            live.values.map {
                HydrangeaStandbySession(
                    sessionID: $0.sessionID, projectID: "proj", projectUUID: $0.projectUUID,
                    worktreePath: $0.path, laneless: $0.laneless)
            }
        }
    }
}

/// A transcript mirror whose next read, once armed, waits for the gate to open: a frame being
/// received stops there, in the lane service's first await, while everything else passes.
actor SharedLaneMirrorGate {
    private var armed = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []
    private(set) var held = 0

    func arm() { armed = true }

    func open() {
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func pass() async {
        guard armed else { return }
        armed = false
        held += 1
        for watcher in watchers { watcher.resume() }
        watchers = []
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Returns once a frame waits at the gate.
    func untilHeld() async {
        if held > 0 { return }
        await withCheckedContinuation { watchers.append($0) }
    }

    nonisolated var port: HydrangeaLaneMirrorPort {
        HydrangeaLaneMirrorPort(
            held: { _ in await self.pass(); return nil },
            append: { _, _ in nil }, truncate: { _, _, _ in nil })
    }
}

/// One standby lane per worktree (canary 1028: an Orchestra supervisor and its workers each had a
/// lane, every one a full copy of the same tree, on both Macs). The sessions of one owner and
/// project in one worktree share the lane of the session no worker spawned (then the oldest, then
/// the lowest ID), and are covered by it. These drive two lane services over the fake mesh
/// (`LaneTestLink`) on a virtual clock, then the owner's election and the resuscitator's join.
@Suite(.serialized, .localGitTransport) struct HydrangeaSharedWorktreeLaneTests {
    /// Captured log lines.
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
        func starting(_ prefix: String) -> [String] { all.filter { $0.hasPrefix(prefix) } }
    }

    /// One of the owner's sessions, as its host and the standby's ledger describe it.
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

        var laneMember: HydrangeaSessionLaneGroups.Member {
            HydrangeaSessionLaneGroups.Member(
                sessionID: id, projectUUID: projectUUID, worktreePath: worktree,
                workerParentSessionID: parent, createdAt: epoch.addingTimeInterval(created))
        }

        /// The standby's ledger entry; `grouped` false is a summary from before the worktree was
        /// published.
        func candidate(elected: String?, grouped: Bool = true) -> HydrangeaStandbyCandidate {
            HydrangeaStandbyCandidate(
                sessionID: id, ownerDeviceID: ownerMac, ownerGeneration: 1, complete: true,
                projectUUID: projectUUID, branch: "nucleic/group", standbyDeviceID: elected,
                worktreePath: grouped ? worktree : nil, workerParentSessionID: parent,
                createdAt: epoch.addingTimeInterval(created), status: status,
                updatedAt: epoch.addingTimeInterval(updated))
        }
    }

    /// The owner's lane service and its standby's, joined by `LaneTestLink`.
    struct Mesh {
        let clock: HydrangeaDrillVirtualClock
        let link: LaneTestLink
        let ownerDelegate: SharedLaneOwnerHost
        let standbyDelegate: LaneTestDelegate
        let owner: HydrangeaNodeLanes
        let standby: HydrangeaNodeLanes
        let container: String
        let ownerLog: Lines
        let standbyLog: Lines
        let bound: Int?
        /// The standby's own checkout of the project, when the worktrees are committed: its
        /// lanes become git worktrees of it, and a promotion adopts one.
        var standbyRepo: String?
        /// The standby's transcript mirror; nil: none, as a host with no mirror yet.
        var standbyMirror: HydrangeaLaneMirrorPort?

        var standbyRoot: URL {
            URL(fileURLWithPath: container).appendingPathComponent("standby-convergence")
        }

        func path(_ name: String) -> String { (container as NSString).appendingPathComponent(name) }

        static func make(
            worktrees: [String], staging: Bool = false, bound: Int? = nil, committed: Bool = false,
            standbyMirror: HydrangeaLaneMirrorPort? = nil
        ) async throws -> Mesh {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("shared-lanes-\(UUID().uuidString)")
            var standbyRepo: String?
            for name in worktrees {
                let worktree = (container as NSString).appendingPathComponent(name)
                try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
                try await GitRunner().checked(["init", "-q", "-b", "nucleic/\(name)"], in: worktree)
                try Data("# \(name)\n".utf8).write(
                    to: URL(fileURLWithPath: worktree).appendingPathComponent("README.md"))
                try Data(repeating: UInt8(truncatingIfNeeded: name.count), count: 24 * 1024).write(
                    to: URL(fileURLWithPath: worktree).appendingPathComponent("data.bin"))
                guard committed, standbyRepo == nil else { continue }
                try await GitRunner().checked(["add", "-A"], in: worktree)
                try await GitRunner().checked(
                    ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "base"],
                    in: worktree)
                let clone = (container as NSString).appendingPathComponent("standby-repo")
                try await GitRunner().checked(["clone", "-q", worktree, clone], in: container)
                try await GitRunner().checked(["checkout", "-q", "-b", "standby-main"], in: clone)
                standbyRepo = clone
            }
            let ownerDelegate = SharedLaneOwnerHost()
            let standbyDelegate = LaneTestDelegate()
            if staging {
                standbyDelegate.setStaging(HydrangeaStandbyStaging(
                    worktreePath: (container as NSString).appendingPathComponent("final")))
            }
            if let standbyRepo {
                standbyDelegate.setProjects([HydrangeaConvergenceProject(
                    projectID: "proj", name: "Project", projectUUID: projectUUID,
                    rootPath: standbyRepo)])
            }
            let mesh = Mesh(
                clock: HydrangeaDrillVirtualClock(start: epoch), link: LaneTestLink(),
                ownerDelegate: ownerDelegate, standbyDelegate: standbyDelegate,
                owner: HydrangeaNodeLanes(environment: Self.placeholder()),
                standby: HydrangeaNodeLanes(environment: Self.placeholder()),
                container: container, ownerLog: Lines(), standbyLog: Lines(), bound: bound,
                standbyRepo: standbyRepo, standbyMirror: standbyMirror)
            return await mesh.wired()
        }

        private static func placeholder() -> HydrangeaNodeLanesEnvironment {
            HydrangeaNodeLanesEnvironment(
                clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock,
                delegate: LaneTestDelegate(), localDeviceID: { nil }, standbyDeviceID: { nil },
                laneKey: { _, _ in nil }, root: URL(fileURLWithPath: "/nonexistent"),
                connectedPeerIDs: { [] }, sendFollow: { _, _ in false },
                sendAck: { _, _ in false }, installFrameHandler: { $0 }, log: { _ in })
        }

        func environment(
            local: String, delegate: any HydrangeaConvergenceHostDelegate, root: String, log: Lines
        ) -> HydrangeaNodeLanesEnvironment {
            let link = link
            var environment = HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { local }, standbyDeviceID: { standbyMac },
                laneKey: { _, _ in LaneTestMesh.key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent(root)),
                connectedPeerIDs: {
                    await link.partitioned ? [] : [local == ownerMac ? standbyMac : ownerMac]
                },
                sendFollow: { request, _ in await link.follow(request) },
                sendAck: { ack, _ in await link.ack(ack) },
                installFrameHandler: { $0 ?? 1 },
                log: { log.add($0) })
            if let bound { environment.maxSessionLanesPerPeer = bound }
            if local == standbyMac { environment.mirror = standbyMirror }
            return environment
        }

        /// The two services, built over this mesh's clock, link and delegates.
        func wired() async -> Mesh {
            let mesh = Mesh(
                clock: clock, link: link, ownerDelegate: ownerDelegate,
                standbyDelegate: standbyDelegate,
                owner: HydrangeaNodeLanes(environment: environment(
                    local: ownerMac, delegate: ownerDelegate, root: "owner-convergence",
                    log: ownerLog)),
                standby: HydrangeaNodeLanes(environment: environment(
                    local: standbyMac, delegate: standbyDelegate, root: "standby-convergence",
                    log: standbyLog)),
                container: container, ownerLog: ownerLog, standbyLog: standbyLog, bound: bound,
                standbyRepo: standbyRepo, standbyMirror: standbyMirror)
            await link.connect(owner: mesh.owner, standby: mesh.standby)
            return mesh
        }

        /// The standby relaunched: a new service over the same state, logging afresh.
        func relaunchingStandby() async -> Mesh {
            let log = Lines()
            let mesh = Mesh(
                clock: clock, link: link, ownerDelegate: ownerDelegate,
                standbyDelegate: standbyDelegate, owner: owner,
                standby: HydrangeaNodeLanes(environment: environment(
                    local: standbyMac, delegate: standbyDelegate, root: "standby-convergence",
                    log: log)),
                container: container, ownerLog: ownerLog, standbyLog: log, bound: bound,
                standbyRepo: standbyRepo, standbyMirror: standbyMirror)
            await link.connect(owner: mesh.owner, standby: mesh.standby)
            return mesh
        }

        /// The owner hosts `members` (and none of `gone`), each worktree's lane owner computed as
        /// its host computes it; the standby's ledger offers them. `grouped` false: summaries and a
        /// host from before one lane per worktree.
        func publish(
            _ members: [Member], gone: [SessionID] = [], elected: String? = nil, grouped: Bool = true
        ) {
            let owners = HydrangeaSessionLaneGroups.laneOwners(
                members.filter { !$0.laneless }.map(\.laneMember))
            for id in gone { ownerDelegate.setWorktree(nil, for: id) }
            for member in members {
                ownerDelegate.setWorktree(HydrangeaSessionWorktree(
                    sessionID: member.id, path: member.worktree, branch: "nucleic/group",
                    projectUUID: projectUUID, ownerGeneration: 1, standbyDeviceID: elected,
                    laneOwnerSessionID: grouped
                        ? owners[member.id].flatMap { $0 == member.id ? nil : $0 } : nil,
                    laneless: grouped && member.laneless), for: member.id)
            }
            standbyDelegate.setCandidates(members.map { $0.candidate(elected: elected, grouped: grouped) })
        }

        /// Advances virtual time, ticks both services, and lets frames land.
        func advance(_ seconds: Double) async {
            clock.advance(by: .milliseconds(Int64(seconds * 1000)))
            await owner.tick()
            await standby.tick()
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

        /// The standby's unstaged lane state directories, by session.
        func laneDirectories() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(
                atPath: standbyRoot.appendingPathComponent("lanes").path)) ?? []).sorted()
        }

        func resetFrames() async -> Int { await link.delivered.filter { $0.reset != nil }.count }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    // MARK: - One lane, one outbox, one listing

    @Test func tenSessionsInOneWorktreeShareOneLaneOneOutboxAndOneListing() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let workers = (1...9).map {
            Member("worker-\($0)", worktree, parent: "supervisor", created: Double($0))
        }
        mesh.publish([supervisor] + workers)
        await mesh.advance(1)
        await mesh.advance(1)

        #expect(await mesh.owner.servedSubjects == [lane("supervisor")])
        #expect(await mesh.owner.outboxDiagnostics().count == 1)
        #expect(await mesh.owner.servedStats(lane("supervisor"))?.resets == 1)
        #expect(Set(await mesh.link.follows.map(\.subject)) == [lane("supervisor")])
        #expect(Set(await mesh.link.delivered.map(\.subject)) == [lane("supervisor")])
        let replica = try #require(await mesh.standby.replica(lane("supervisor")))
        #expect(replica.cursor != nil)
        #expect(FileManager.default.contents(
            atPath: replica.treeRoot.appendingPathComponent("README.md").path) == Data("# group\n".utf8))
        for worker in workers {
            #expect(await mesh.standby.replica(.session(sessionID: worker.id)) == nil)
            #expect(await mesh.standby.sharedLaneOwner(of: worker.id) == supervisor.id)
        }
        #expect(mesh.laneDirectories() == ["supervisor"])
        // The one lane covers every session of the worktree, each at its own generation.
        let coverage = await mesh.standby.laneCoverage
        #expect(Set(coverage.map(\.sessionID)) == Set(([supervisor] + workers).map(\.id)))
        #expect(coverage.allSatisfy { $0.ownerDeviceID == ownerMac && $0.ownerGeneration == 1 })
        #expect(await mesh.standby.coverageState.held == Set(([supervisor] + workers).map(\.id)))
    }

    @Test func theLaneOwnerIsTheUnspawnedSessionThenTheOldestThenTheLowestID() async throws {
        func owners(_ members: [HydrangeaSessionLaneGroups.Member]) -> [SessionID: SessionID] {
            HydrangeaSessionLaneGroups.laneOwners(members)
        }
        func member(
            _ id: String, _ path: String = "/owner/wt", parent: String? = nil, created: Double?,
            project: UUID = projectUUID
        ) -> HydrangeaSessionLaneGroups.Member {
            HydrangeaSessionLaneGroups.Member(
                sessionID: sid(id), projectUUID: project, worktreePath: path,
                workerParentSessionID: parent.map(sid),
                createdAt: created.map { epoch.addingTimeInterval($0) })
        }
        // A session nobody spawned owns the lane, though a worker is older.
        #expect(owners([member("old-worker", parent: "x", created: 0), member("lead", created: 9)])
            == [sid("old-worker"): sid("lead"), sid("lead"): sid("lead")])
        // Among workers: the oldest; an unknown creation last; created within the same
        // millisecond: the lowest ID.
        #expect(owners([
            member("w-b", parent: "x", created: 5), member("w-a", parent: "x", created: 7),
            member("w-c", parent: "x", created: nil),
        ])[sid("w-c")] == sid("w-b"))
        #expect(owners([
            member("w-2", parent: "x", created: 1.0004), member("w-1", parent: "x", created: 1.0001),
        ])[sid("w-2")] == sid("w-1"))
        #expect(owners([member("z", created: nil), member("y", created: nil)])[sid("z")] == sid("y"))
        // Another path, or the same path in another project: a lane of its own.
        let split = owners([
            member("a", created: 0), member("b", "/owner/wt-2", created: 1),
            member("c", created: 2, project: UUID()),
        ])
        #expect(split == [sid("a"): sid("a"), sid("b"): sid("b"), sid("c"): sid("c")])
        // Paths are compared as published: no canonicalization.
        #expect(owners([member("a", created: 0), member("b", "/owner/wt/", created: 1)])[sid("b")]
            == sid("b"))

        // The standby picks the same one, whatever order its ledger lists them in.
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        mesh.publish([
            Member("w-late", worktree, parent: "lead", created: 30),
            Member("lead", worktree, created: 20),
            Member("w-early", worktree, parent: "lead", created: 10),
        ])
        await mesh.advance(1)
        #expect(await mesh.standby.sharedLaneOwner(of: sid("w-late")) == sid("lead"))
        #expect(await mesh.standby.sharedLaneOwner(of: sid("w-early")) == sid("lead"))
        #expect(await mesh.standby.sharedLaneOwner(of: sid("lead")) == nil)
        #expect(await mesh.standby.replica(lane("lead")) != nil)
    }

    @Test func aSharersStagedTreeIsItsWorktreesLaneTree() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"], staging: true)
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let members = [
            Member("supervisor", worktree, created: 0),
            Member("worker-1", worktree, parent: "supervisor", created: 1),
            Member("worker-2", worktree, parent: "supervisor", created: 2),
        ]
        mesh.publish(members, elected: standbyMac)
        await mesh.advance(1)
        await mesh.advance(1)
        let final = URL(fileURLWithPath: mesh.path("final")).standardizedFileURL.path
        for member in members {
            #expect(await mesh.standby.stagedTree(member.id)?.standardizedFileURL.path == final)
        }
        #expect(FileManager.default.contents(atPath: final + "/README.md") == Data("# group\n".utf8))
        // Only the lane owner's lane is material a warm backend may attach to: its native file and
        // checkpoint are the lane owner's.
        #expect(await mesh.standby.preparedCheckout(sid("supervisor")) != nil)
        #expect(await mesh.standby.preparedCheckout(sid("worker-1")) == nil)
        #expect(mesh.laneDirectories().isEmpty)
    }

    // MARK: - The lane owner ending

    @Test func theLaneOwnerEndingHandsTheLaneToTheNextSessionWithNoReset() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let first = Member("worker-1", worktree, parent: "supervisor", created: 1)
        let second = Member("worker-2", worktree, parent: "supervisor", created: 2)
        mesh.publish([supervisor, first, second])
        await mesh.advance(1)
        await mesh.advance(1)
        let cursor = try #require(await mesh.standby.replica(lane("supervisor"))?.cursor)
        let resets = await mesh.resetFrames()
        #expect(resets >= 1)

        // The supervisor ends: its host serves it no more, and the ledger drops it.
        mesh.publish([first, second], gone: [supervisor.id])
        await mesh.advance(2.5)
        await mesh.advance(1)

        #expect(await mesh.standby.replica(lane("supervisor")) == nil)
        let replica = try #require(await mesh.standby.replica(lane("worker-1")))
        #expect(replica.cursor?.epoch == cursor.epoch)
        #expect(await mesh.owner.servedSubjects == [lane("worker-1")])
        let stats = try #require(await mesh.owner.servedStats(lane("worker-1")))
        #expect(stats.resets == 0)
        #expect(stats.cursorResumes == 1)
        #expect(await mesh.resetFrames() == resets)
        #expect(await mesh.owner.retiredLaneCount == 0)
        #expect(mesh.laneDirectories() == ["worker-1"])
        #expect(await mesh.standby.sharedLaneOwner(of: second.id) == first.id)
        #expect(mesh.ownerLog.all.contains(
            "lanes: session worker-1 now carries supervisor's lane for group; cursor kept"))
        #expect(mesh.standbyLog.all.contains(
            "lanes: session supervisor's lane moved to session worker-1 for group; cursor kept"))
        #expect(Set(await mesh.standby.laneCoverage.map(\.sessionID)) == [first.id, second.id])

        // What the worktree changes next reaches the moved lane as ops, still with no reset.
        try Data("after\n".utf8).write(
            to: URL(fileURLWithPath: worktree).appendingPathComponent("after.txt"))
        await mesh.advance(2.5)
        await mesh.advance(1)
        #expect(FileManager.default.contents(
            atPath: replica.treeRoot.appendingPathComponent("after.txt").path) == Data("after\n".utf8))
        #expect(await mesh.resetFrames() == resets)
    }

    @Test func theOwnersRefusalOfTheStandbysPickMovesTheLaneToTheNextSession() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let lead = Member("lead", worktree, created: 0)
        let first = Member("worker-1", worktree, parent: "lead", created: 1)
        let second = Member("worker-2", worktree, parent: "lead", created: 2)
        // The owner cannot serve the lead (no controller there), but the standby's ledger still
        // offers it: the two picks differ, and the owner's refusal decides.
        mesh.publish([lead, first, second])
        mesh.ownerDelegate.setWorktree(nil, for: lead.id)
        for member in [first, second] {
            mesh.ownerDelegate.setWorktree(HydrangeaSessionWorktree(
                sessionID: member.id, path: worktree, branch: "nucleic/group",
                projectUUID: projectUUID, ownerGeneration: 1,
                laneOwnerSessionID: member.id == first.id ? nil : first.id), for: member.id)
        }
        await mesh.advance(1)
        #expect(await mesh.standby.stats.ends.contains(.sessionGone))
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(lane("lead")) == nil)
        #expect(await mesh.standby.replica(lane("worker-1"))?.cursor != nil)
        #expect(await mesh.owner.servedSubjects == [lane("worker-1")])
        #expect(await mesh.standby.sharedLaneOwner(of: lead.id) == first.id)
        #expect(await mesh.standby.sharedLaneOwner(of: second.id) == first.id)
        #expect(mesh.laneDirectories() == ["worker-1"])
        #expect(Set(await mesh.standby.laneCoverage.map(\.sessionID))
            == [lead.id, first.id, second.id])
    }

    // MARK: - Separate worktrees

    @Test func sessionsInDifferentWorktreesKeepSeparateLanes() async throws {
        let mesh = try await Mesh.make(worktrees: ["alpha", "beta", "gamma"])
        defer { mesh.cleanup() }
        mesh.publish([
            Member("a-lead", mesh.path("alpha"), created: 0),
            Member("a-worker", mesh.path("alpha"), parent: "a-lead", created: 1),
            Member("b-lead", mesh.path("beta"), created: 2),
            Member("b-worker", mesh.path("beta"), parent: "b-lead", created: 3),
            Member("g-solo", mesh.path("gamma"), created: 4),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedSubjects == [lane("a-lead"), lane("b-lead"), lane("g-solo")])
        #expect(await mesh.owner.outboxDiagnostics().count == 3)
        #expect(mesh.laneDirectories() == ["a-lead", "b-lead", "g-solo"])
        #expect(await mesh.standby.sharedLaneOwner(of: sid("a-worker")) == sid("a-lead"))
        #expect(await mesh.standby.sharedLaneOwner(of: sid("b-worker")) == sid("b-lead"))
        #expect(await mesh.standby.sharedLaneOwner(of: sid("g-solo")) == nil)
        for (session, name) in [("a-lead", "alpha"), ("b-lead", "beta"), ("g-solo", "gamma")] {
            let replica = try #require(await mesh.standby.replica(lane(session)))
            #expect(FileManager.default.contents(
                atPath: replica.treeRoot.appendingPathComponent("README.md").path)
                == Data("# \(name)\n".utf8))
        }
        #expect(mesh.standbyLog.starting("lanes: session lanes for ")
            == ["lanes: session lanes for \(ownerMac): 3 lanes, 5 sessions"])
    }

    // MARK: - Collection

    @Test func aLaneFollowedForASessionThatNowSharesGoes() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let members = [
            Member("supervisor", worktree, created: 0),
            Member("worker-1", worktree, parent: "supervisor", created: 1),
        ]
        // Summaries that name no worktree: a lane per session, as before.
        mesh.publish(members, grouped: false)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(mesh.laneDirectories() == ["supervisor", "worker-1"])
        let cursor = try #require(await mesh.standby.replica(lane("supervisor"))?.cursor)

        // The summaries name the worktree now: the worker shares the supervisor's lane, and its
        // own goes on both sides.
        mesh.publish(members)
        await mesh.advance(2.5)
        await mesh.advance(1)
        #expect(mesh.laneDirectories() == ["supervisor"])
        #expect(await mesh.standby.replica(lane("worker-1")) == nil)
        #expect(await mesh.standby.replica(lane("supervisor"))?.cursor == cursor)
        #expect(await mesh.owner.servedSubjects == [lane("supervisor")])
    }

    @Test func anEarlierRunsLaneForASessionThatNowSharesIsCollectedOnUpgrade() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let members = [
            Member("supervisor", worktree, created: 0),
            Member("worker-1", worktree, parent: "supervisor", created: 1),
        ]
        // An earlier run: a lane per session, left on disk when it stopped.
        mesh.publish(members, grouped: false)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(mesh.laneDirectories() == ["supervisor", "worker-1"])
        let cursor = try #require(await mesh.standby.replica(lane("supervisor"))?.cursor)
        await mesh.standby.stop()

        // The upgraded run.
        let upgraded = await mesh.relaunchingStandby()
        upgraded.publish(members)
        await upgraded.advance(1)
        await upgraded.advance(1)
        #expect(upgraded.laneDirectories() == ["supervisor"])
        #expect(await upgraded.standby.replica(lane("worker-1")) == nil)
        #expect(upgraded.standbyLog.all.contains(
            "lanes: removed session worker-1's lane from an earlier run"))
        // The lane owner's lane carries on from its cursor.
        #expect(await upgraded.standby.replica(lane("supervisor"))?.cursor?.epoch == cursor.epoch)
        // And the owner stops serving the worker a lane of its own.
        await upgraded.advance(2.5)
        #expect(await upgraded.owner.servedSubjects == [lane("supervisor")])
        #expect(upgraded.ownerLog.all.contains { $0.hasPrefix("lanes: serving session worker-1 from ") })
    }

    // MARK: - The bound

    /// A standby service whose owner is never reached: it opens the lanes it would follow.
    private func standbyOnly(
        _ candidates: [HydrangeaStandbyCandidate], bound: Int? = nil
    ) -> (lanes: HydrangeaNodeLanes, delegate: LaneTestDelegate, log: Lines, container: String) {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("shared-lanes-standby-\(UUID().uuidString)")
        let delegate = LaneTestDelegate()
        delegate.setCandidates(candidates)
        let log = Lines()
        var environment = HydrangeaNodeLanesEnvironment(
            clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock, delegate: delegate,
            localDeviceID: { standbyMac }, standbyDeviceID: { standbyMac },
            laneKey: { _, _ in LaneTestMesh.key }, root: URL(fileURLWithPath: container),
            connectedPeerIDs: { [ownerMac] }, sendFollow: { _, _ in true },
            sendAck: { _, _ in true }, installFrameHandler: { $0 ?? 1 }, log: { log.add($0) })
        if let bound { environment.maxSessionLanesPerPeer = bound }
        return (HydrangeaNodeLanes(environment: environment), delegate, log, container)
    }

    private func solo(
        _ id: String, _ path: String, created: Double = 0, updated: Double = 0,
        status: SessionStatus = .awaitingInput, parent: String? = nil
    ) -> HydrangeaStandbyCandidate {
        Member(id, path, parent: parent, created: created, status: status, updated: updated)
            .candidate(elected: nil)
    }

    @Test func theSessionLaneBoundLeavesOutTheOldestIdleLanesFirst() async throws {
        // 66 worktrees, one session each: the oldest is mid-turn, the rest idle.
        let ids = (0..<66).map { String(format: "s-%02d", $0) }
        let candidates = ids.enumerated().map { index, id in
            solo(id, "/owner/wt-\(id)", updated: Double(index),
                status: index == 0 ? .running : .awaitingInput)
        }
        let standby = standbyOnly(candidates)
        defer { try? FileManager.default.removeItem(atPath: standby.container) }
        #expect(HydrangeaNodeLanesEnvironment(
            clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock, delegate: LaneTestDelegate(),
            localDeviceID: { nil }, standbyDeviceID: { nil }, laneKey: { _, _ in nil },
            root: URL(fileURLWithPath: "/tmp"), connectedPeerIDs: { [] },
            sendFollow: { _, _ in false }, sendAck: { _, _ in false },
            installFrameHandler: { $0 }, log: { _ in }).maxSessionLanesPerPeer == 64)
        await standby.lanes.tick()
        var followed: [String] = []
        for id in ids {
            if await standby.lanes.replica(lane(id)) != nil { followed.append(id) }
        }
        #expect(followed.count == 64)
        // The mid-turn lane stays though it is the oldest; the two oldest idle ones are left out.
        #expect(followed.contains("s-00"))
        #expect(!followed.contains("s-01"))
        #expect(!followed.contains("s-02"))
        #expect(standby.log.starting("lanes: session lanes for ") == [
            "lanes: session lanes for \(ownerMac): 64 lanes, 64 sessions; over the bound of 64, "
                + "2 idle lanes not followed (s-01, s-02)",
        ])

        // One finishes: room for the next oldest, and the line says so once.
        standby.delegate.setCandidates(candidates.filter { $0.sessionID != sid("s-65") })
        await standby.lanes.tick()
        await standby.lanes.tick()
        #expect(await standby.lanes.replica(lane("s-02")) != nil)
        #expect(await standby.lanes.replica(lane("s-01")) == nil)
        #expect(standby.log.starting("lanes: session lanes for ").last
            == "lanes: session lanes for \(ownerMac): 64 lanes, 64 sessions; over the bound of 64, "
                + "1 idle lanes not followed (s-01)")
        #expect(standby.log.starting("lanes: session lanes for ").count == 2)
    }

    @Test func aFinishedSessionAndTheTrunkGetNoLane() async throws {
        let standby = standbyOnly([
            solo("trunk-chat", "/owner/repo/.nucleic/trunk"),
            solo("trunk-chat-2", "/owner/repo/.nucleic/trunk/", created: 1),
            solo("finished", "/owner/wt-finished", status: .finished),
            solo("live", "/owner/wt-live"),
        ])
        defer { try? FileManager.default.removeItem(atPath: standby.container) }
        await standby.lanes.tick()
        #expect(await standby.lanes.replica(lane("live")) != nil)
        for id in ["trunk-chat", "trunk-chat-2", "finished"] {
            #expect(await standby.lanes.replica(lane(id)) == nil)
        }
        #expect(HydrangeaSessionLaneGroups.isTrunkPath("/owner/repo/.nucleic/trunk"))
        #expect(!HydrangeaSessionLaneGroups.isTrunkPath("/owner/repo/.nucleic/trunk-2"))
        #expect(!HydrangeaSessionLaneGroups.isTrunkPath("/owner/repo/.nucleic/worktrees/trunk"))
    }

    // MARK: - Diagnostics

    @Test func theLaneLinesLogOncePerChange() async throws {
        let group = [
            solo("lead", "/owner/wt", created: 0),
            solo("w-1", "/owner/wt", created: 1, parent: "lead"),
            solo("w-2", "/owner/wt", created: 2, parent: "lead"),
        ]
        let alone = solo("alone", "/owner/other", created: 3)
        let standby = standbyOnly(group + [alone])
        defer { try? FileManager.default.removeItem(atPath: standby.container) }
        func shares() -> [String] {
            standby.log.starting("lanes: ").filter { $0.contains(" sessions share ") }
        }
        func peers() -> [String] { standby.log.starting("lanes: session lanes for ") }
        for _ in 0..<3 { await standby.lanes.tick() }
        #expect(shares() == ["lanes: 2 sessions share lead's lane for wt (w-1, w-2)"])
        #expect(peers() == ["lanes: session lanes for \(ownerMac): 2 lanes, 4 sessions"])

        // A third worker joins: its line, and the count's, once.
        let third = solo("w-3", "/owner/wt", created: 4, parent: "lead")
        standby.delegate.setCandidates(group + [third, alone])
        for _ in 0..<2 { await standby.lanes.tick() }
        #expect(shares().count == 2)
        #expect(shares().last == "lanes: 3 sessions share lead's lane for wt (w-1, w-2, w-3)")
        #expect(peers().last == "lanes: session lanes for \(ownerMac): 2 lanes, 5 sessions")
        #expect(peers().count == 2)

        // The lone session goes, and then every one: each change once.
        standby.delegate.setCandidates(group + [third])
        for _ in 0..<2 { await standby.lanes.tick() }
        #expect(peers().last == "lanes: session lanes for \(ownerMac): 1 lanes, 4 sessions")
        standby.delegate.setCandidates([])
        for _ in 0..<2 { await standby.lanes.tick() }
        #expect(peers().last == "lanes: session lanes for \(ownerMac): 0 lanes, 0 sessions")
        #expect(peers().count == 4)
        #expect(shares().count == 2)
    }

    @Test func anOwnerTurnsAwayAStandbyAskingForASharerOrALanelessSessionAndSaysWhyOnce() async throws {
        let mesh = try await Mesh.make(worktrees: ["group", "repo"])
        defer { mesh.cleanup() }
        mesh.publish([
            Member("lead", mesh.path("group"), created: 0),
            Member("worker", mesh.path("group"), parent: "lead", created: 1),
            Member("root-chat", mesh.path("repo"), created: 2, laneless: true),
        ])
        final class Ends: @unchecked Sendable {
            private let lock = NSLock()
            private var reasons: [LaneEndReason] = []
            func add(_ frame: LaneFrame) { lock.withLock { if let end = frame.end { reasons.append(end.reason) } } }
            var all: [LaneEndReason] { lock.withLock { reasons } }
        }
        let ends = Ends()
        for subject in [lane("worker"), lane("worker"), lane("root-chat"), lane("worker"), lane("root-chat")] {
            // A standby from before one lane per worktree asks for every session.
            await mesh.owner.serve(
                LaneFollowRequest(subject: subject, role: .standby),
                from: SyncLanePeer(deviceID: standbyMac, grantedScope: .control),
                sink: { frame in ends.add(frame); return true })
        }
        #expect(ends.all == Array(repeating: LaneEndReason.notDesignated, count: 5))
        #expect(await mesh.owner.servedSubjects.isEmpty)
        #expect(mesh.ownerLog.starting("lanes: session worker not served: ")
            == ["lanes: session worker not served: shares lead's lane for group"])
        #expect(mesh.ownerLog.starting("lanes: session root-chat not served: ")
            == ["lanes: session root-chat not served: no session lane (project root or trunk checkout)"])
    }

    @Test func aWorktreeTheOwnerServesNoLaneIsLeftAloneForAWhile() async throws {
        let mesh = try await Mesh.make(worktrees: ["repo"])
        defer { mesh.cleanup() }
        // A project root's chat: the owner names no standby for it, and serves it no lane. This
        // host follows it only for its own "Standby Mac".
        mesh.publish([Member("root-chat", mesh.path("repo"), created: 0, laneless: true)])
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(lane("root-chat")) == nil)
        #expect(mesh.laneDirectories().isEmpty)
        #expect(mesh.standbyLog.all.contains(
            "lanes: session root-chat has no session lane: \(ownerMac) serves none for repo; "
                + "asking again in 10 min"))
        let asked = await mesh.link.follows.filter { !$0.stop }.count
        for _ in 0..<5 { await mesh.advance(30) }
        #expect(await mesh.link.follows.filter { !$0.stop }.count == asked)
        // Past the hold it is asked once more.
        await mesh.advance(600)
        #expect(await mesh.link.follows.filter { !$0.stop }.count == asked + 1)
    }

    // MARK: - The owner's election

    private final class Peers: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [HydrangeaStandbyElection.Peer]
        init(_ value: [HydrangeaStandbyElection.Peer]) { self.value = value }
        func set(_ next: [HydrangeaStandbyElection.Peer]) { lock.withLock { value = next } }
        var peers: [HydrangeaStandbyElection.Peer] { lock.withLock { value } }
    }

    private final class SessionsDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
        let sessions: [HydrangeaStandbySession]
        init(_ sessions: [HydrangeaStandbySession]) { self.sessions = sessions }
        func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
        func standbySessions() async -> [HydrangeaStandbySession] { sessions }
    }

    private static func peer(_ id: String) -> HydrangeaStandbyElection.Peer {
        .init(deviceID: id, presence: RunnerPresence(
            hostName: "host", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 8, backends: [.codex],
            projects: [ProjectDescriptor(
                projectID: ProjectID(rawValue: "proj"), name: "Project", rootCommitSHA: "root",
                normalizedRemote: nil, defaultBranch: "main")],
            canCreateProjects: true, updatedAt: epoch,
            decryptableProjectKeyGenerations: [
                HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)],
            powerSource: .ac), directPath: true)
    }

    @Test func theElectionRunsOncePerWorktreeAndASessionWithNoLaneNamesNone() async {
        func session(
            _ id: String, _ path: String?, parent: String? = nil, created: Double,
            laneless: Bool = false
        ) -> HydrangeaStandbySession {
            HydrangeaStandbySession(
                sessionID: sid(id), projectID: "proj", projectUUID: projectUUID,
                worktreePath: path, workerParentSessionID: parent.map(sid),
                createdAt: epoch.addingTimeInterval(created), laneless: laneless)
        }
        let box = HydrangeaStandbyAssignments(pin: "pinned-mac")
        let peers = Peers([Self.peer("b-mac")])
        let log = Lines()
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock,
            delegate: SessionsDelegate([
                session("lead", "/owner/wt", created: 0),
                session("worker-1", "/owner/wt", parent: "lead", created: 1),
                session("worker-2", "/owner/wt", parent: "lead", created: 2),
                session("root-chat", "/owner/repo", created: 3, laneless: true),
                session("alone", "/owner/other", created: 4),
                session("unpublished", nil, created: 5),
            ]),
            fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil }, applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { [] }, capture: { _ in true }, localDeviceID: { "owner" },
            standbyDeviceID: { nil }, connectedPeerIDs: { [] }, coverageChanged: {},
            log: { log.add($0) })
        environment.assignments = box
        environment.electionInputs = {
            // A "Standby Mac" that is no peer now: what a session the election did not run for
            // would name.
            HydrangeaStandbyElectionInputs(
                policy: HydrangeaStandbyElectionPolicy(), localDeviceID: "owner",
                ownerPresence: Self.peer("owner").presence, pin: "pinned-mac", peers: peers.peers)
        }
        let convergence = HydrangeaNodeConvergence(environment: environment)
        await convergence.refreshStandby()
        for id in ["lead", "alone", "unpublished"] {
            #expect(box.standby(for: sid(id)) == "b-mac")
        }
        // No lane, no standby: not the pin either.
        #expect(box.standby(for: sid("root-chat")) == nil)
        // A worker stands by on the lead's standby, because the lead's election ran for the
        // worktree, but names none on the wire (the box is what summaries publish): a follower
        // plans the worktree's lane from the lead's summary, and one from before one lane per
        // worktree would otherwise follow each worker's lane, which the owner refuses.
        for id in ["worker-1", "worker-2"] {
            #expect(box.standby(for: sid(id)) == nil)
            #expect(await convergence.sharedStandby(for: sid(id)) == "b-mac")
        }
        #expect(await convergence.sharedStandby(for: sid("lead")) == nil)
        #expect(log.all.contains("standby: session worker-1 now stands by on b-mac"))

        // No peer qualifies: a worker's misses are its lane owner's.
        peers.set([])
        await convergence.refreshStandby()
        #expect(box.standby(for: sid("worker-1")) == nil)
        #expect(await convergence.sharedStandby(for: sid("worker-1")) == nil)
        #expect(log.all.contains("standby: session worker-1 now stands by on no host"))
        #expect(box.standbyMisses(for: sid("worker-1")) == box.standbyMisses(for: sid("lead")))
        #expect(box.standbyMisses(for: sid("worker-1")) != nil)
        #expect(box.standbyMisses(for: sid("root-chat")) == nil)
    }

    @Test func aFollowerCoversTheSharersOfALaneItFollowsThoughTheirSummariesNameNoStandby() async {
        // The lead's summary names this host; its workers' name none (`elect`): this host
        // stands by for them through the lead's lane, and says so in its coverage.
        let lead = Member("lead", "/owner/wt", created: 0)
        let worker = Member("worker", "/owner/wt", parent: "lead", created: 1)
        let other = Member("other", "/owner/wt-2", created: 2)
        let delegate = LaneTestDelegate()
        delegate.setCandidates([
            lead.candidate(elected: standbyMac), worker.candidate(elected: nil),
            other.candidate(elected: nil),
        ])
        let held = HydrangeaLaneCoverageState(
            covered: [lead.id, worker.id].map {
                HydrangeaStandbyCoverage(sessionID: $0, ownerDeviceID: ownerMac, ownerGeneration: 1)
            },
            held: [lead.id, worker.id])
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: HydrangeaDrillVirtualClock(start: epoch).nodeClock, delegate: delegate,
            fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil }, applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { [] }, capture: { _ in true }, localDeviceID: { standbyMac },
            standbyDeviceID: { "pinned-elsewhere" }, connectedPeerIDs: { [] }, coverageChanged: {},
            log: { _ in })
        environment.laneCoverage = { held }
        let convergence = HydrangeaNodeConvergence(environment: environment)
        await convergence.refreshStandby()
        #expect(Set(await convergence.standbyCoverage.map(\.sessionID)) == [lead.id, worker.id])
    }

    // MARK: - Resuscitating a worktree's sessions

    /// What the resuscitator asked for: the shard restores and lane adoptions by session, and a
    /// gate one session's shard restore waits at.
    private actor Calls {
        private(set) var shardRestores: [String] = []
        private(set) var laneRestores: [String] = []
        private var laneConsumed = false
        private var gated: String?
        private var entered = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var watchers: [CheckedContinuation<Void, Never>] = []

        init(gated: String? = nil) { self.gated = gated }

        func shards(_ id: SessionID) async {
            shardRestores.append(id.rawValue)
            guard id.rawValue == gated else { return }
            entered = true
            for watcher in watchers { watcher.resume() }
            watchers = []
            await withCheckedContinuation { waiting.append($0) }
        }

        func untilGated() async {
            if entered { return }
            await withCheckedContinuation { watchers.append($0) }
        }

        func openGate() {
            gated = nil
            for continuation in waiting { continuation.resume() }
            waiting = []
        }

        func lane(_ id: SessionID, staged: String?) -> Bool {
            guard id.rawValue == staged, !laneConsumed else { return false }
            laneRestores.append(id.rawValue)
            return true
        }

        func consumeLane() { laneConsumed = true }
        var isLaneConsumed: Bool { laneConsumed }
    }

    private struct JoinRig {
        let ports: DrillResuscitationPorts
        let resuscitator: HydrangeaSessionResuscitator
        let calls: Calls
        let root: URL
        /// The worktree every session of the group resuscitates at: `<worktree base>/group`.
        let worktree: URL
        let environment: HydrangeaResuscitationEnvironment

        /// Another resuscitator over the same ports, as the manual Resuscitate builds one per
        /// call beside the failover monitor's.
        func another() -> HydrangeaSessionResuscitator {
            HydrangeaSessionResuscitator(
                localDeviceID: "standby", persistence: ports, ownership: ports.ownership,
                delegate: ports, environment: environment)
        }
    }

    /// The resuscitator of this host, standing by for a group's sessions (`nucleic/group`). With
    /// `staged`, the group's lane is staged at the worktree path, for that session first (a sharer
    /// promoted from its lane owner's lane). A session joins the worktree another one activated
    /// here runs in on its branch, and one on another branch occupies the path, as the app answers
    /// `worktreeUse`; a worker (a session with a parent) shares its supervisor's worktree.
    private func joinRig(staged: String? = nil, gated: String? = nil) async throws -> JoinRig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("join-\(UUID().uuidString)")
        let worktree = root.appendingPathComponent("worktrees/group", isDirectory: true)
        if staged != nil {
            try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
            try Data("staged\n".utf8).write(to: worktree.appendingPathComponent("staged.txt"))
        }
        let calls = Calls(gated: gated)
        let ports = DrillResuscitationPorts(
            root: root, deviceID: "standby", ownership: DrillOwnershipStore(localDeviceID: "standby"))
        await ports.update([], presence: ["dead-owner": .hostAbsent])
        let clock = HydrangeaDrillVirtualClock(start: epoch).nodeClock
        var environment = HydrangeaResuscitationEnvironment(
            confirmOwnerGone: { await ports.probe($0) },
            mirroredTranscript: { try? await ports.mirror($0) },
            projectUUID: { _ in projectUUID },
            restoreWorktree: { _, _, id, worktree in
                await calls.shards(id)
                try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
                try Data("restored for \(id.rawValue)\n".utf8).write(
                    to: worktree.appendingPathComponent("restored.txt"))
                return .restored(HydrangeaRestore.RestoredSession(
                    branch: "nucleic/group", branchTipSHA: "tip", baseSHA: "base",
                    worktreePath: worktree.path, indexUnavailable: false))
            },
            restoreFromRemote: { _, _, _ in nil },
            restoreNativeTranscript: { _, _, _ in nil }, now: clock.now)
        environment.stagedLane = { id in
            guard id.rawValue == staged, !(await calls.isLaneConsumed) else { return nil }
            return worktree
        }
        environment.restoreFromLane = { request in
            guard await calls.lane(request.sessionID, staged: staged) else { return nil }
            return HydrangeaLaneRestore(
                restored: HydrangeaRestore.RestoredSession(
                    branch: request.branch ?? "nucleic/group", branchTipSHA: "lane-base",
                    baseSHA: nil, worktreePath: request.worktree.path, indexUnavailable: true),
                inPlace: true)
        }
        environment.finishLanePromotion = { _, committed in
            if committed { await calls.consumeLane() }
        }
        environment.worktreeUse = { candidate, url in
            var holder = HydrangeaResuscitationWorktreeUse.Holder.nobody
            for activation in await ports.activations
            where activation.manifest.record.sessionID != candidate.sessionID
                && activation.manifest.worktree.path.standardizedFileURL.path
                    == url.standardizedFileURL.path
            {
                let joined = activation.manifest.worktree
                // The other chat's base, else where the worktree stands (the app's `rev-parse`).
                holder = joined.branch == candidate.summary.branch
                    ? .joinable(TransferStagedWorktree(
                        path: url, branch: joined.branch,
                        baseSHA: joined.baseSHA.isEmpty ? "head" : joined.baseSHA))
                    : .occupied(activation.manifest.record.sessionID)
            }
            // The dead owner's ledger: the supervisor comes first in the group's worktree, so its
            // workers share it; a worker on a branch of its own (a blocking worker) has its own.
            return HydrangeaResuscitationWorktreeUse(
                holder: holder,
                sharer: candidate.summary.workerParentSessionID != nil
                    && candidate.summary.branch == "nucleic/group")
        }
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "standby", persistence: ports, ownership: ports.ownership,
            delegate: ports, environment: environment)
        return JoinRig(
            ports: ports, resuscitator: resuscitator, calls: calls, root: root, worktree: worktree,
            environment: environment)
    }

    /// The dead owner's session `id`; a worker of the supervisor unless `parent` says otherwise.
    private func candidate(
        _ id: String, branch: String = "nucleic/group", parent: String?? = nil
    ) -> HydrangeaResuscitationCandidate {
        let spawner = parent ?? (id.hasPrefix("worker") ? "supervisor" : nil)
        return HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: sid(id), projectID: "p", projectName: "Project", backend: .codex,
            status: .running, title: id, branch: branch, lastSeq: 1, diffStat: nil,
            updatedAt: epoch, workerParentSessionID: spawner.map(sid),
            ownership: .baseline(ownerDeviceID: "dead-owner")),
            observedAt: epoch)!
    }

    private func resuscitate(
        _ rig: JoinRig, _ id: String, using resuscitator: HydrangeaSessionResuscitator? = nil
    ) async throws -> TransferDestinationActivation {
        try await (resuscitator ?? rig.resuscitator).resuscitateAutomatically(
            candidate(id), activation: rig.ports, validate: {})
    }

    @Test func aSecondSessionJoinsTheWorktreeTheFirstRebuiltFromShards() async throws {
        let rig = try await joinRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let first = try await resuscitate(rig, "supervisor")
        #expect(first.manifest.worktree.path.standardizedFileURL == rig.worktree.standardizedFileURL)
        // The supervisor works on here.
        try Data("supervisor's\n".utf8).write(to: rig.worktree.appendingPathComponent("work.txt"))

        let second = try await resuscitate(rig, "worker-1")
        #expect(second.manifest.worktree.path.standardizedFileURL == rig.worktree.standardizedFileURL)
        // The supervisor owns the worktree, as on its owner; the worker records no base, so
        // deleting or archiving it never removes the worktree or its branch.
        #expect(first.manifest.worktree.baseSHA == "base")
        #expect(second.manifest.worktree.baseSHA.isEmpty)
        #expect(await rig.calls.shardRestores == ["supervisor"])
        #expect(await rig.resuscitator.codeSource(of: sid("worker-1")) == nil)
        #expect(FileManager.default.contents(atPath: rig.worktree.appendingPathComponent("work.txt").path)
            == Data("supervisor's\n".utf8))
        #expect(await rig.ports.activations.count == 2)
    }

    @Test func aLaneOwnerJoinsTheWorktreeASharerTookFromTheirLane() async throws {
        let rig = try await joinRig(staged: "worker-1")
        defer { try? FileManager.default.removeItem(at: rig.root) }
        // The worker first: promoted in place from the group's lane, staged at the path.
        let first = try await resuscitate(rig, "worker-1")
        #expect(await rig.resuscitator.codeSource(of: sid("worker-1")) == .lane)
        #expect(await rig.calls.laneRestores == ["worker-1"])
        #expect(first.manifest.worktree.path.standardizedFileURL == rig.worktree.standardizedFileURL)
        // Promoted from its lane owner's lane, the worker owns nothing.
        #expect(first.manifest.worktree.baseSHA.isEmpty)

        // The lane is spent; the supervisor joins the worktree the worker runs in, and owns it:
        // it comes first in the worktree, so it keeps a base (where the worktree stands).
        let second = try await resuscitate(rig, "supervisor")
        #expect(second.manifest.worktree.path.standardizedFileURL == rig.worktree.standardizedFileURL)
        #expect(second.manifest.worktree.baseSHA == "head")
        #expect(await rig.calls.shardRestores.isEmpty)
        #expect(FileManager.default.contents(atPath: rig.worktree.appendingPathComponent("staged.txt").path)
            == Data("staged\n".utf8))
    }

    @Test func theSessionsOfOneWorktreeAreResuscitatedOneAtATime() async throws {
        let rig = try await joinRig(gated: "supervisor")
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let running = Task { try await resuscitate(rig, "supervisor") }
        await rig.calls.untilGated()
        // The supervisor's restore is under way at the shared path: the worker waits its turn,
        // on another resuscitator too (the manual one beside the monitor's), rather than failing
        // and waiting out the monitor's debounce.
        let waiting = Task { try await resuscitate(rig, "worker-1", using: rig.another()) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await rig.ports.activations.isEmpty)
        #expect(await rig.calls.shardRestores == ["supervisor"])
        await rig.calls.openGate()
        _ = try await running.value
        // Its turn: it joins what the supervisor rebuilt.
        let second = try await waiting.value
        #expect(second.manifest.worktree.path.standardizedFileURL == rig.worktree.standardizedFileURL)
        #expect(await rig.calls.shardRestores == ["supervisor"])
        #expect(await rig.ports.activations.map(\.manifest.record.sessionID.rawValue)
            == ["supervisor", "worker-1"])
    }

    @Test func aJoinThatFailsToActivateLeavesTheWorktreeItJoined() async throws {
        let rig = try await joinRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await resuscitate(rig, "supervisor")
        try Data("supervisor's\n".utf8).write(to: rig.worktree.appendingPathComponent("work.txt"))
        await rig.ports.ownership.seed(
            sid("worker-1"), SessionOwnership(ownerDeviceID: "someone-else", generation: 2))
        await #expect(throws: HydrangeaResuscitationError.ownershipChanged) {
            _ = try await resuscitate(rig, "worker-1")
        }
        #expect(FileManager.default.contents(atPath: rig.worktree.appendingPathComponent("work.txt").path)
            == Data("supervisor's\n".utf8))
        #expect(!FileManager.default.fileExists(
            atPath: rig.root.appendingPathComponent("transcripts/worker-1").path))
    }

    @Test func aSharerRebuiltFirstOwnsNothingAndABlockingWorkerKeepsItsBase() async throws {
        let rig = try await joinRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        // A worker resuscitated before its supervisor rebuilds the worktree, but records no base:
        // deleting or archiving it must not remove the supervisor's worktree and branch.
        let worker = try await resuscitate(rig, "worker-1")
        #expect(await rig.calls.shardRestores == ["worker-1"])
        #expect(worker.manifest.worktree.baseSHA.isEmpty)
        // The supervisor joins it and owns it, as on its owner.
        let supervisor = try await resuscitate(rig, "supervisor")
        #expect(supervisor.manifest.worktree.baseSHA == "head")
        #expect(await rig.calls.shardRestores == ["worker-1"])

        // A blocking worker cut a worktree of its own, on its own branch: nothing comes before
        // it there, so it keeps its base, and lands its edits in its parent as before.
        let blocking = try await rig.resuscitator.resuscitateAutomatically(
            candidate("blocker", branch: "nucleic/blocker", parent: "supervisor"),
            activation: rig.ports, validate: {})
        #expect(blocking.manifest.worktree.baseSHA == "base")
        #expect(blocking.manifest.worktree.path.lastPathComponent == "blocker")
    }

    @Test func aSecondRunOfOneSessionIsRefusedAndAnotherWorktreeIsNotHeldUp() async throws {
        let rig = try await joinRig(gated: "supervisor")
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let running = Task { try await resuscitate(rig, "supervisor") }
        await rig.calls.untilGated()
        // The same session again, from another resuscitator: refused at once.
        await #expect(throws: HydrangeaResuscitationError.alreadyRunning) {
            _ = try await resuscitate(rig, "supervisor", using: rig.another())
        }
        // A session of another worktree does not wait for this one.
        let other = try await rig.resuscitator.resuscitateAutomatically(
            candidate("blocker", branch: "nucleic/blocker", parent: "supervisor"),
            activation: rig.ports, validate: {})
        #expect(other.manifest.worktree.path.lastPathComponent == "blocker")
        await rig.calls.openGate()
        _ = try await running.value
        #expect(await rig.ports.activations.count == 2)
    }

    @Test func aSessionOnAnotherBranchAtTheWorktreePathStopsTheResuscitation() async throws {
        let rig = try await joinRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await resuscitate(rig, "supervisor")
        try Data("supervisor's\n".utf8).write(to: rig.worktree.appendingPathComponent("work.txt"))
        // A session whose branch maps to the same path (its own ID is the slug) on another
        // branch: the path is the supervisor's, and nothing of it is cleared.
        await #expect(throws: HydrangeaResuscitationError.worktreeInUse(sid("supervisor"))) {
            _ = try await rig.resuscitator.resuscitateAutomatically(
                candidate("group", branch: "feature/group", parent: .some(nil)),
                activation: rig.ports, validate: {})
        }
        #expect(FileManager.default.contents(atPath: rig.worktree.appendingPathComponent("work.txt").path)
            == Data("supervisor's\n".utf8))
        #expect(await rig.ports.activations.count == 1)
        #expect(!FileManager.default.fileExists(
            atPath: rig.root.appendingPathComponent("transcripts/group").path))
    }

    // MARK: - A lane's move and the frames being applied

    @Test func aMoveWaitsForAFrameBeingAppliedAndItsTargetIsNotOpenedMeanwhile() async throws {
        let gate = SharedLaneMirrorGate()
        let mesh = try await Mesh.make(worktrees: ["group"], standbyMirror: gate.port)
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let first = Member("worker-1", worktree, parent: "supervisor", created: 1)
        let second = Member("worker-2", worktree, parent: "supervisor", created: 2)
        mesh.publish([supervisor, first, second])
        await mesh.advance(1)
        await mesh.advance(1)
        let cursor = try #require(await mesh.standby.replica(lane("supervisor"))?.cursor)

        // A change on the owner: its frame stops in the standby's receive, at the mirror.
        await mesh.link.setFrameFilter { $0.sealedOps != nil ? [$0] : [] }
        await gate.arm()
        try Data("during\n".utf8).write(
            to: URL(fileURLWithPath: worktree).appendingPathComponent("during.txt"))
        mesh.clock.advance(by: .milliseconds(2500))
        await mesh.owner.tick()
        await gate.untilHeld()
        await mesh.link.setFrameFilter(nil)

        // Meanwhile the supervisor ends: the lane is to move to worker-1, but not under the
        // frame, and worker-1 is not opened afresh, which would make the move a reset.
        mesh.publish([first, second], gone: [supervisor.id])
        await mesh.standby.tick()
        #expect(await mesh.standby.replica(lane("supervisor")) != nil)
        #expect(await mesh.standby.replica(lane("worker-1")) == nil)
        #expect(mesh.laneDirectories() == ["supervisor"])

        await gate.open()
        await mesh.settle()
        await mesh.advance(2.5)
        await mesh.advance(1)
        let moved = try #require(await mesh.standby.replica(lane("worker-1")))
        #expect(moved.cursor?.epoch == cursor.epoch)
        #expect(await mesh.standby.replica(lane("supervisor")) == nil)
        #expect(mesh.laneDirectories() == ["worker-1"])
        #expect(FileManager.default.contents(
            atPath: moved.treeRoot.appendingPathComponent("during.txt").path) == Data("during\n".utf8))
    }

    @Test func aFrameHeldWhileItsLaneGoesIsDroppedAndRecreatesNothing() async throws {
        let gate = SharedLaneMirrorGate()
        let mesh = try await Mesh.make(worktrees: ["group"], standbyMirror: gate.port)
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        mesh.publish([
            Member("supervisor", worktree, created: 0),
            Member("worker-1", worktree, parent: "supervisor", created: 1),
        ])
        await mesh.advance(1)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(lane("supervisor")))
        await mesh.link.setFrameFilter { $0.sealedOps != nil ? [$0] : [] }
        await gate.arm()
        try Data("late\n".utf8).write(to: URL(fileURLWithPath: worktree).appendingPathComponent("late.txt"))
        mesh.clock.advance(by: .milliseconds(2500))
        await mesh.owner.tick()
        await gate.untilHeld()
        await mesh.link.setFrameFilter(nil)

        // The group leaves the ledger: its lane goes, tree and state, while the frame waits.
        mesh.standbyDelegate.setCandidates([])
        await mesh.standby.tick()
        #expect(await mesh.standby.replica(lane("supervisor")) == nil)
        #expect(!FileManager.default.fileExists(atPath: replica.stateRoot.path))
        await gate.open()
        await mesh.settle()
        // The frame was dropped: neither the lane's state nor its tree came back.
        #expect(!FileManager.default.fileExists(atPath: replica.stateRoot.path))
        #expect(!FileManager.default.fileExists(
            atPath: replica.treeRoot.appendingPathComponent("late.txt").path))
        #expect(mesh.laneDirectories().isEmpty)
    }

    // MARK: - The owner's refusals

    @Test func aGroupTheOwnerServesNoLaneForIsWalkedOncePerMemberEvenAtEight() async throws {
        let mesh = try await Mesh.make(worktrees: ["repo"])
        defer { mesh.cleanup() }
        // Eight chats in a project root, which the owner serves no lane for; this host follows
        // them only for its own "Standby Mac".
        let members = (0..<8).map {
            Member("chat-\($0)", mesh.path("repo"), created: Double($0), laneless: true)
        }
        mesh.publish(members)
        var steps = 0
        while !mesh.standbyLog.all.contains(where: { $0.contains("has no session lane") }), steps < 40 {
            await mesh.advance(30)
            steps += 1
        }
        // Each member was asked once, a refusal round apart: N rounds, not 2^(N-1).
        let asked = await mesh.link.follows.filter { !$0.stop }
        #expect(asked.count == members.count)
        #expect(Set(asked.map(\.subject)) == Set(members.map { LaneSubject.session(sessionID: $0.id) }))
        #expect(steps <= members.count + 2)
        #expect(mesh.standbyLog.all.contains(
            "lanes: session chat-7 has no session lane: \(ownerMac) serves none for repo; "
                + "asking again in 10 min"))
        // Its lane goes at the next pass, and nobody is asked again during the hold.
        for _ in 0..<5 { await mesh.advance(30) }
        #expect(await mesh.standby.replica(lane("chat-7")) == nil)
        #expect(await mesh.link.follows.filter { !$0.stop }.count == members.count)
    }

    @Test func aHeldGroupIsAskedAgainOneRoundAfterItsMembersChange() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        // The owner carries the worktree's lane under a session the standby's ledger does not
        // list yet, and turns the two it does list away as sharing that one's lane.
        let lead = Member("lead", worktree, created: 0)
        let workers = [
            Member("worker-1", worktree, parent: "lead", created: 1),
            Member("worker-2", worktree, parent: "lead", created: 2),
        ]
        mesh.publish([lead] + workers)
        mesh.standbyDelegate.setCandidates(workers.map { $0.candidate(elected: nil) })
        for _ in 0..<4 { await mesh.advance(30) }
        #expect(mesh.standbyLog.all.contains { $0.hasPrefix("lanes: session worker-2 has no session lane") })
        let asked = await mesh.link.follows.filter { !$0.stop }.count

        // The lead reaches the ledger: the group is asked again after one refusal round, not
        // after the whole 10 min hold.
        mesh.standbyDelegate.setCandidates(([lead] + workers).map { $0.candidate(elected: nil) })
        await mesh.advance(31)
        await mesh.advance(1)
        #expect(await mesh.link.follows.filter { !$0.stop }.count > asked)
        #expect(await mesh.standby.replica(lane("lead"))?.cursor != nil)
    }

    // MARK: - Retired lanes

    @Test func aLaneWhoseWorktreeHasNoSessionLeftIsNotKeptForANextOne() async throws {
        let mesh = try await Mesh.make(worktrees: ["solo"])
        defer { mesh.cleanup() }
        let solo = Member("solo", mesh.path("solo"), created: 0)
        mesh.publish([solo])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedSubjects == [lane("solo")])
        mesh.publish([], gone: [solo.id])
        await mesh.advance(2.5)
        #expect(await mesh.owner.servedSubjects.isEmpty)
        #expect(await mesh.owner.retiredLaneCount == 0)
    }

    @Test func atMostFourRetiredLanesWaitForTheirNextLaneOwner() async throws {
        let names = ["a", "b", "c", "d", "e"]
        let mesh = try await Mesh.make(worktrees: names)
        defer { mesh.cleanup() }
        let leads = names.enumerated().map {
            Member("\($0.element)-lead", mesh.path($0.element), created: Double($0.offset))
        }
        let workers = names.enumerated().map {
            Member("\($0.element)-worker", mesh.path($0.element), parent: "\($0.element)-lead",
                created: 10 + Double($0.offset))
        }
        mesh.publish(leads + workers)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.owner.servedSubjects.count == names.count)
        // Every lead ends at once; the owner looks before any standby takes a lane over.
        mesh.publish(workers, gone: leads.map(\.id))
        mesh.clock.advance(by: .milliseconds(2500))
        await mesh.owner.tick()
        #expect(await mesh.owner.servedSubjects.isEmpty)
        #expect(await mesh.owner.retiredLaneCount == HydrangeaNodeLanes.maxRetiredLanes)
    }

    @Test func aLeaseOfASharersOwnLaneKeepsItBesideTheGroupsLane() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"])
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let worker = Member("worker-1", worktree, parent: "supervisor", created: 1)
        mesh.publish([supervisor, worker])
        mesh.ownerDelegate.setLeaseHolders(["lease-mac"], for: worker.id)
        await mesh.advance(1)
        final class Ends: @unchecked Sendable {
            private let lock = NSLock()
            private var reasons: [LaneEndReason] = []
            func add(_ frame: LaneFrame) { lock.withLock { if let end = frame.end { reasons.append(end.reason) } } }
            var all: [LaneEndReason] { lock.withLock { reasons } }
        }
        let ends = Ends()
        let leasePeer = SyncLanePeer(deviceID: "lease-mac", grantedScope: .control)
        // A lease's grantor follows the worker's own lane (C5), whatever the standby follows.
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("worker-1"), role: .lease), from: leasePeer,
            sink: { frame in ends.add(frame); return true })
        for _ in 0..<3 { await mesh.advance(2.5) }
        #expect(await mesh.owner.servedSubjects == [lane("supervisor"), lane("worker-1")])
        #expect(ends.all.isEmpty)
        #expect(Set(await mesh.link.follows.map(\.subject)) == [lane("supervisor")])
        #expect(await mesh.standby.replica(lane("supervisor"))?.cursor != nil)

        // The lease ends: the worker's own lane goes; the group's is untouched.
        await mesh.owner.serve(
            LaneFollowRequest(subject: lane("worker-1"), role: .lease, stop: true), from: leasePeer,
            sink: { _ in true })
        await mesh.advance(2.5)
        #expect(await mesh.owner.servedSubjects == [lane("supervisor")])
        #expect(await mesh.standby.replica(lane("supervisor"))?.cursor != nil)
    }

    // MARK: - Upgrade collection and recorded trees

    @Test func anUpgradeHandsASharersStagedLaneToItsLaneOwner() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"], staging: true)
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let worker = Member("worker-1", worktree, parent: "supervisor", created: 1)
        // An earlier run: the worker's own lane, staged at the group's final path.
        mesh.publish([worker], elected: standbyMac, grouped: false)
        await mesh.advance(1)
        await mesh.advance(1)
        let final = URL(fileURLWithPath: mesh.path("final")).standardizedFileURL.path
        #expect(await mesh.standby.stagedTree(worker.id)?.standardizedFileURL.path == final)
        await mesh.standby.stop()

        let upgraded = await mesh.relaunchingStandby()
        upgraded.publish([supervisor, worker], elected: standbyMac)
        await upgraded.advance(1)
        await upgraded.advance(2.5)
        #expect(upgraded.standbyLog.all.contains(
            "lanes: session worker-1's staged lane from an earlier run moved to session supervisor "
                + "for final"))
        #expect(await upgraded.standby.stagedTree(supervisor.id)?.standardizedFileURL.path == final)
        #expect(await upgraded.standby.stagedTree(worker.id)?.standardizedFileURL.path == final)
        #expect(await upgraded.standby.replica(lane("supervisor"))?.cursor != nil)
        #expect(FileManager.default.contents(atPath: final + "/README.md") == Data("# group\n".utf8))
        // Nothing of the worker's own is left, staged or not.
        #expect(!FileManager.default.fileExists(atPath: HydrangeaLaneSessionDirectories(
            root: upgraded.standbyRoot).state(named: "worker-1").path))
        #expect(upgraded.laneDirectories().isEmpty)
    }

    @Test func aStagedRecordWhoseTreeIsAChatsWorktreeNowIsNeverAdoptedOrRemoved() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"], staging: true)
        defer { mesh.cleanup() }
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let worker = Member("worker-1", worktree, parent: "supervisor", created: 1)
        mesh.publish([worker], elected: standbyMac, grouped: false)
        await mesh.advance(1)
        await mesh.advance(1)
        await mesh.standby.stop()
        // Since then the final path became a chat's worktree here, on its branch.
        let final = mesh.path("final")
        try await GitRunner().checked(["init", "-q", "-b", "nucleic/group"], in: final)
        try Data("the chat's\n".utf8).write(to: URL(fileURLWithPath: final).appendingPathComponent("chat.txt"))

        let upgraded = await mesh.relaunchingStandby()
        upgraded.publish([supervisor, worker], elected: standbyMac)
        for _ in 0..<3 { await upgraded.advance(2.5) }
        // Neither handed over, adopted into, reset nor removed: only the record went.
        #expect(FileManager.default.contents(atPath: final + "/chat.txt") == Data("the chat's\n".utf8))
        #expect(try await GitRunner().checked(["symbolic-ref", "HEAD"], in: final)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/nucleic/group")
        #expect(!FileManager.default.fileExists(atPath: HydrangeaLaneSessionDirectories(
            root: upgraded.standbyRoot).state(named: "worker-1").path))
        #expect(!upgraded.standbyLog.all.contains { $0.contains("moved to session supervisor") })
        #expect(upgraded.standbyLog.all.contains {
            $0.hasPrefix("lanes: session supervisor's final path ") && $0.hasSuffix("is taken; following it unstaged")
        })
        #expect(await upgraded.standby.stagedTree(supervisor.id) == nil)
        let unstaged = try #require(await upgraded.standby.replica(lane("supervisor")))
        #expect(unstaged.treeRoot.standardizedFileURL.path != URL(fileURLWithPath: final).standardizedFileURL.path)
    }

    // MARK: - Promotion through the group's lane

    @Test func aSharerIsPromotedFromItsLaneOwnersLaneAndAnAbortPutsTheLaneBack() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"], committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let worker = Member("worker-1", worktree, parent: "supervisor", created: 1)
        mesh.publish([supervisor, worker])
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(lane("supervisor"))?.cursor != nil)
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        let promoted = await mesh.standby.promote(
            worker.id, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/group", rollBackToCheckpoint: true, nativePlacement: nil)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        // At its tip, with no native file: the lane's checkpoint and native file are the
        // supervisor's.
        #expect(!promotion.adopted.rolledBack)
        #expect(promotion.adopted.nativeTranscript == nil)
        #expect(mesh.standbyLog.all.contains {
            $0.hasPrefix("lanes: promoted session worker-1 from supervisor's lane to ")
        })
        // The lane is being adopted: another session of the worktree is not promoted from it.
        let meanwhile = await mesh.standby.promote(
            supervisor.id, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: nil, rollBackToCheckpoint: false, nativePlacement: nil)
        #expect(meanwhile.failure == .noLane)

        // The activation failed: the lane is put back and followed again.
        await mesh.standby.finishPromotion(worker.id, committed: false)
        await mesh.advance(1)
        #expect(await mesh.standby.replica(lane("supervisor"))?.cursor != nil)

        // Promoted again and committed: the worktree is the worker's, and no lane remains.
        let again = await mesh.standby.promote(
            worker.id, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/group", rollBackToCheckpoint: false, nativePlacement: nil)
        #expect(again.failure == nil)
        await mesh.standby.finishPromotion(worker.id, committed: true)
        #expect(await mesh.standby.replica(lane("supervisor")) == nil)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("README.md").path))
    }

    @Test func aLaneMovedToASessionPlacesNoNativeFileUntilACheckpointSinceCoversIt() async throws {
        let mesh = try await Mesh.make(worktrees: ["group"], committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        let worktree = mesh.path("group")
        let supervisor = Member("supervisor", worktree, created: 0)
        let worker = Member("worker-1", worktree, parent: "supervisor", created: 1)
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("worker.jsonl")
        let bytes = Data("{\"worker\":1}\n".utf8)
        try bytes.write(to: native)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "w-backend", relativePath: "worker-1.jsonl"),
            for: worker.id)
        mesh.publish([supervisor, worker])
        await mesh.advance(1)
        await mesh.advance(1)
        // The supervisor ends: the lane moves to the worker, which streams its native file.
        mesh.publish([worker], gone: [supervisor.id])
        await mesh.advance(2.5)
        await mesh.advance(1)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(lane("worker-1")))
        #expect(replica.nativeFile("worker-1.jsonl").flatMap {
            FileManager.default.contents(atPath: $0.path)
        } == bytes)
        let placement = URL(fileURLWithPath: mesh.container).appendingPathComponent("placed/worker-1.jsonl")
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")

        // No checkpoint since the move: the copy may be partial, so none is placed (the
        // resuscitator restores the native file from shards instead).
        let early = await mesh.standby.promote(
            worker.id, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/group", rollBackToCheckpoint: false, nativePlacement: placement)
        guard case .success(let first) = early else {
            Issue.record("not promoted: \(early)")
            return
        }
        #expect(first.adopted.nativeTranscript == nil)
        await mesh.standby.finishPromotion(worker.id, committed: false)
        await mesh.advance(1)

        // A checkpoint accepted since the move covers the file: now it is placed.
        await mesh.owner.noteStepCheckpoint(
            worker.id, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "w-backend", relativePath: "worker-1.jsonl",
                byteLength: UInt64(bytes.count), sha256: HydrangeaLaneKey.digest(bytes), stepIndex: 1))
        await mesh.settle()
        #expect(await mesh.standby.replica(lane("worker-1"))?.state.checkpoint?.stepIndex == 1)
        let late = await mesh.standby.promote(
            worker.id, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/group", rollBackToCheckpoint: false, nativePlacement: placement)
        guard case .success(let second) = late else {
            Issue.record("not promoted again: \(late)")
            return
        }
        #expect(second.adopted.nativeTranscript?.standardizedFileURL == placement.standardizedFileURL)
        #expect(FileManager.default.contents(atPath: placement.path) == bytes)
        await mesh.standby.finishPromotion(worker.id, committed: false)
    }

    // MARK: - The bound

    @Test func theBoundSetsDownAFollowedLaneWhenBusierOnesArrive() async throws {
        let old = solo("old", "/owner/wt-old", updated: 0)
        let middle = solo("mid", "/owner/wt-mid", updated: 1)
        let busy = solo("new", "/owner/wt-new", updated: 2, status: .running)
        let standby = standbyOnly([old, middle], bound: 2)
        defer { try? FileManager.default.removeItem(atPath: standby.container) }
        await standby.lanes.tick()
        #expect(await standby.lanes.replica(lane("old")) != nil)
        #expect(await standby.lanes.replica(lane("mid")) != nil)
        // A busier one arrives: the oldest idle lane is left out, though it is followed already.
        standby.delegate.setCandidates([old, middle, busy])
        await standby.lanes.tick()
        #expect(await standby.lanes.replica(lane("old")) == nil)
        #expect(await standby.lanes.replica(lane("new")) != nil)
        #expect(standby.log.all.contains("lanes: stopped following session old"))
        #expect(standby.log.starting("lanes: session lanes for ").last
            == "lanes: session lanes for \(ownerMac): 2 lanes, 2 sessions; over the bound of 2, "
                + "1 idle lanes not followed (old)")
        // Room again: it is followed once more.
        standby.delegate.setCandidates([old, busy])
        await standby.lanes.tick()
        #expect(await standby.lanes.replica(lane("old")) != nil)
    }

    /// Canary 1037: atlas logged 604 `session X shares Y's lane` lines in 3.5 minutes, 288 per
    /// standby flip, because the memory of what was logged went when the lane flipped.
    @Test func manySessionsSharingALaneLogOneLineAndAnUnchangedSetLogsNothing() async throws {
        let workers = (1...6).map { solo("w-\($0)", "/owner/wt", created: Double($0), parent: "lead") }
        let group = [solo("lead", "/owner/wt", created: 0)] + workers
        let standby = standbyOnly(group)
        defer { try? FileManager.default.removeItem(atPath: standby.container) }
        func shares() -> [String] {
            standby.log.starting("lanes: ").filter { $0.contains(" sessions share ") }
        }
        for _ in 0..<3 { await standby.lanes.tick() }
        #expect(shares() == ["lanes: 6 sessions share lead's lane for wt (w-1, w-2, w-3, +3 more)"])
        for _ in 0..<3 { await standby.lanes.tick() }
        #expect(shares().count == 1)
    }
}

private extension Result where Failure == HydrangeaNodeLanes.PromotionRefusal {
    /// The refusal, or nil for a promotion.
    var failure: HydrangeaNodeLanes.PromotionRefusal? {
        if case .failure(let refusal) = self { return refusal }
        return nil
    }
}
