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

    // MARK: - The lane owner ending

    // MARK: - Separate worktrees

    // MARK: - Collection

    // MARK: - The bound

    // MARK: - Diagnostics

    // MARK: - The owner's election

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

    // MARK: - The owner's refusals

    // MARK: - Retired lanes

    // MARK: - Upgrade collection and recorded trees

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

    // MARK: - The bound

}

private extension Result where Failure == HydrangeaNodeLanes.PromotionRefusal {
    /// The refusal, or nil for a promotion.
    var failure: HydrangeaNodeLanes.PromotionRefusal? {
        if case .failure(let refusal) = self { return refusal }
        return nil
    }
}
