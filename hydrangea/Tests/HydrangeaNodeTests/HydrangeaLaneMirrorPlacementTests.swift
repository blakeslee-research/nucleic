import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

private let projectUUID = UUID(uuidString: "B9B90000-0000-4000-8000-0000000000B9")!

/// `git worktree prune` as plain git in `repository` (not through the SDK runner, which refuses it): the test process's
/// environment minus the location keys, at most 60 seconds; the exit status, -1 when it could not run or timed out.
private func plainGitWorktreePrune(in repository: String) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "worktree", "prune"]
    process.currentDirectoryURL = URL(fileURLWithPath: repository)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"] { environment[key] = nil }
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return -1 }
    let deadline = Date().addingTimeInterval(60)
    while process.isRunning, Date() < deadline { usleep(20_000) }
    guard !process.isRunning else {
        process.terminate()
        return -1
    }
    return process.terminationStatus
}

private func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }
private func lane(_ raw: String) -> LaneSubject { .session(sessionID: sid(raw)) }

/// The trees a test says a process works in (`HydrangeaNodeLanesEnvironment.treeInUse`): a tree
/// counts when it is one of them or inside one.
final class MirrorTreesInUse: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    func set(_ path: String, _ value: Bool) {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.withLock {
            if value { paths.insert(path) } else { paths.remove(path) }
        }
    }

    func contains(_ tree: URL) -> Bool {
        let path = tree.standardizedFileURL.path
        return lock.withLock { paths.contains { path == $0 || path.hasPrefix($0 + "/") } }
    }
}

/// A value a test changes while the services read it (the "Standby Mac" setting, a volume's
/// free space).
final class MirrorPlacementKnob<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// B9 W3, mirror placement (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.2): a mirror
/// lives at its group's final path when that is free, else under `.lanes/`, as a locked worktree
/// either way (a lock taken off by hand is put back); every removal unlocks first, moves a tree
/// holding local edits aside rather than delete it, never deletes a tree a process works in
/// (and moves it aside when the path is needed), asks nothing while its wait lasts, and leaves
/// nothing that blocks `git worktree add`; a mirror whose sessions all settled is set down, kept
/// within the mirror bound behind the live ones until its group leaves the ledger, idles seven
/// days, or new mirrors wait for disk; the app's sweepers ask `stagedTreeOwner`, which answers
/// from the disk before the lanes run. Three lane services over the fake mesh of
/// `HydrangeaLaneMirrorTests`, the third Mac staging, and so placing mirrors, under its worktree
/// base `mirror-base`, where its `.lanes/` is too.
@Suite(.serialized, .localGitTransport) struct HydrangeaLaneMirrorPlacementTests {
    typealias Mesh = HydrangeaLaneMirrorTests.Mesh
    typealias Member = HydrangeaLaneMirrorTests.Member
    static let ownerID = HydrangeaLaneMirrorTests.ownerID
    static let ownerLabel = HydrangeaLaneMirrorTests.ownerLabel
    static let mirrorID = HydrangeaLaneMirrorTests.mirrorID

    /// The mesh, its third Mac placing final paths under `mirror-base`, the processes `inUse`;
    /// `tune` adjusts a Mac's environment, by its ID, before its service is built.
    static func make(
        worktrees: [String] = ["alpha"], committed: Bool = true,
        inUse: MirrorTreesInUse = MirrorTreesInUse(),
        tune: ((String, inout HydrangeaNodeLanesEnvironment) -> Void)? = nil
    ) async throws -> Mesh {
        let mesh = try await Mesh.make(worktrees: worktrees, committed: committed) { id, environment in
            if id == HydrangeaLaneMirrorTests.mirrorID {
                environment.treeInUse = { inUse.contains($0) }
            }
            tune?(id, &environment)
        }
        mesh.mirrorHost.setStagingBase(mesh.path("mirror-base"))
        return mesh
    }

    static func advance(_ mesh: Mesh, times: Int) async {
        for _ in 0..<times { await mesh.advance(1) }
    }

    static func finished(_ member: Member) -> Member {
        var member = member
        member.status = .finished
        return member
    }

    /// The trees moved aside beside the third Mac's lanes (`<worktree base>/.lanes/.set-aside/`),
    /// oldest first.
    static func asides(_ mesh: Mesh) -> [URL] {
        let root = URL(fileURLWithPath: mesh.path("mirror-base/.lanes/.set-aside"))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().map { root.appendingPathComponent($0) }
    }

    static func contents(_ url: URL) -> Data? { FileManager.default.contents(atPath: url.path) }

    /// Waits (on real time, bounded) until `tree` is a locked worktree: the lock follows the attach,
    /// which runs git after the frame that completed the reset.
    static func untilLocked(_ tree: URL) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(30)
        while !LaneWorktree.isLocked(tree) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    static func worktreeList(_ repo: String) async throws -> String {
        try await GitRunner().checked(["worktree", "list", "--porcelain"], in: repo)
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// The third Mac's mirror of alpha-lead at its final path, attached and locked.
    static func mirroredAtFinalPath(_ mesh: Mesh, _ members: [Member]) async throws -> URL {
        mesh.publish(members)
        await advance(mesh, times: 3)
        let tree = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(tree.path == mesh.path("mirror-base/alpha-lead"))
        #expect(await HydrangeaLaneMirrorTests.untilAttached(tree))
        #expect(await untilLocked(tree))
        return tree
    }

    // MARK: - Placement

    @Test func aMirrorTakesItsGroupsFinalPathWhenFreeAsALockedWorktree() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let finalPath = mesh.path("mirror-base/alpha-lead")
        let tree = try await Self.mirroredAtFinalPath(mesh, [
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
        ])
        // The owner's files at the real path, nothing under `.lanes/`, and the workers share it.
        #expect(LaneTestMesh.files(under: finalPath) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect(!Self.exists(mesh.path("mirror-base/.lanes/alpha-lead")))
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == nil)
        // Detached, registered, and locked with a reason naming the session and its owner.
        let head = try await GitRunner().run(["symbolic-ref", "-q", "HEAD"], in: finalPath, timeout: 30)
        #expect(head.status == 1)
        let reason = try #require(LaneWorktree.lockReason(tree))
        #expect(reason.hasPrefix("nucleic mirror alpha-lead of \(Self.ownerLabel)'s session"))
        #expect(try await Self.worktreeList(mesh.mirrorRepo).contains("locked nucleic mirror alpha-lead"))
        #expect(mesh.mirrorLog.starting("lanes: mirroring session alpha-lead from ") == [
            "lanes: mirroring session alpha-lead from \(Self.ownerLabel) at \(finalPath)",
        ])
        // An owner edit arrives at the final path, and the lock stays.
        try mesh.write("alpha", "notes.md", Data("# notes\n".utf8))
        await Self.advance(mesh, times: 2)
        #expect(FileManager.default.contents(atPath: finalPath + "/notes.md") == Data("# notes\n".utf8))
        #expect(LaneWorktree.isLocked(tree))

        // The Mesh Viewer's report, on both sides.
        let report = await mesh.mirror.mirrorReport()
        #expect(report.switchOn == true)
        #expect(report.followed == [HydrangeaLaneMirrorReport.Entry(
            sessionID: sid("alpha-lead"), worktree: "alpha", peerDeviceID: Self.ownerID,
            state: .following, atFinalPath: true, locked: true, treePath: tree.path)])
        #expect(report.served.isEmpty)
        #expect(report.counts.mirrors == 1 && report.counts.mirrorsAtFinalPath == 1)
        #expect(await mesh.mirror.laneCounts() == report.counts)
        let owner = await mesh.owner.mirrorReport()
        #expect(owner.followed.isEmpty)
        #expect(owner.served.map(\.peerDeviceID) == [Self.mirrorID])
        #expect(owner.served.first?.state == .serving && owner.served.first?.worktree == "alpha")
        #expect(owner.counts.mirrorFollowers == 1 && owner.counts.served == 1)
    }

    @Test func aTakenFinalPathKeepsTheMirrorUnderLanesAndLeavesThePathAlone() async throws {
        let mesh = try await Self.make(worktrees: ["alpha", "beta"])
        defer { mesh.cleanup() }
        // Alpha's final path holds a tree that is no mirror's; beta's is a chat of this Mac's.
        let taken = mesh.path("mirror-base/alpha-lead")
        try FileManager.default.createDirectory(atPath: taken, withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: taken).appendingPathComponent("mine.txt"))
        mesh.mirrorHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("local-chat"), path: mesh.path("mirror-base/beta-lead"),
            projectUUID: projectUUID), for: sid("local-chat"))
        mesh.publish([
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("beta-lead", mesh.path("beta"), created: 1),
        ])
        await Self.advance(mesh, times: 3)
        let alpha = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(alpha.treeRoot.path == mesh.path("mirror-base/.lanes/alpha-lead"))
        #expect(await mesh.mirror.replica(lane("beta-lead"))?.treeRoot.path
            == mesh.path("mirror-base/.lanes/beta-lead"))
        #expect(LaneTestMesh.files(under: alpha.treeRoot.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        // The taken path is untouched; beta's stays free for the chat.
        #expect(LaneTestMesh.files(under: taken) == ["mine.txt": Data("mine\n".utf8)])
        #expect(!Self.exists(mesh.path("mirror-base/beta-lead")))
        #expect(mesh.mirrorLog.starting("lanes: mirror of session ") == [
            "lanes: mirror of session alpha-lead: final path \(taken) is taken (a tree that is no "
                + "mirror's is there); mirroring it under .lanes/",
            "lanes: mirror of session beta-lead: final path \(mesh.path("mirror-base/beta-lead")) is "
                + "taken (a chat of this Mac runs there); mirroring it under .lanes/",
        ])
        // Under `.lanes/` it is locked all the same.
        #expect(await HydrangeaLaneMirrorTests.untilAttached(alpha.treeRoot))
        #expect(await Self.untilLocked(alpha.treeRoot))
        let entry = await mesh.mirror.mirrorReport().followed.first { $0.sessionID == sid("alpha-lead") }
        #expect(entry?.atFinalPath == false && entry?.locked == true)
    }

    @Test func aRealBranchWorktreeAtTheFinalPathKeepsTheMirrorUnderLanesAndIsNeverTouched()
        async throws
    {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        // A worktree of this Mac's checkout on a branch of its own, with a file of its own, at
        // the path alpha's mirror would take.
        let taken = mesh.path("mirror-base/alpha-lead")
        let git = GitRunner()
        try FileManager.default.createDirectory(
            atPath: mesh.path("mirror-base"), withIntermediateDirectories: true)
        _ = try await git.checked(
            ["worktree", "add", "-q", "-b", "nucleic/mine", taken, "HEAD"], in: mesh.mirrorRepo)
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: taken).appendingPathComponent("mine.txt"))
        let tip = try await git.checked(["rev-parse", "nucleic/mine"], in: mesh.mirrorRepo)
        func untouched() async throws {
            #expect(try await git.checked(["symbolic-ref", "HEAD"], in: taken) == "refs/heads/nucleic/mine")
            #expect(try await git.checked(["rev-parse", "nucleic/mine"], in: mesh.mirrorRepo) == tip)
            #expect(Self.contents(URL(fileURLWithPath: taken).appendingPathComponent("mine.txt"))
                == Data("mine\n".utf8))
            #expect(!LaneWorktree.isLocked(URL(fileURLWithPath: taken)))
        }

        mesh.publish([Member("alpha-lead", mesh.path("alpha"), created: 0)])
        await Self.advance(mesh, times: 3)
        let mirror = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(mirror.path == mesh.path("mirror-base/.lanes/alpha-lead"))
        #expect(await HydrangeaLaneMirrorTests.untilAttached(mirror))
        #expect(await Self.untilLocked(mirror))
        #expect(LaneTestMesh.files(under: mirror.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect(mesh.mirrorLog.starting("lanes: mirror of session alpha-lead: final path ") == [
            "lanes: mirror of session alpha-lead: final path \(taken) is taken (a tree that is no "
                + "mirror's is there); mirroring it under .lanes/",
        ])
        try await untouched()
        // It is no tree of the node's for the sweepers, and the mirror's end leaves it alone.
        #expect(await mesh.mirror.stagedTreeOwner(taken) == nil)
        #expect(HydrangeaNodeLanes.recordedTreeOwner(taken, root: mesh.mirrorRoot) == nil)
        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        #expect(!Self.exists(mirror.path))
        try await untouched()
        #expect(try await Self.worktreeList(mesh.mirrorRepo).contains("branch refs/heads/nucleic/mine"))
    }

    // MARK: - Locks and removal

    @Test func theSwitchOffRemovesTheLockedTreeAndOnPlacesItAgain() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [member])

        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(!Self.exists(tree.path))
        #expect(!Self.exists(
            HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-lead").path))
        #expect(await mesh.link.followsFrom(Self.mirrorID).last?.stop == true)
        // Nothing locked or registered is left: the path takes a worktree again.
        let list = try await Self.worktreeList(mesh.mirrorRepo)
        #expect(!list.contains("nucleic mirror") && !list.contains("alpha-lead"))
        let git = GitRunner()
        let added = try await git.run(["worktree", "add", "-q", "--detach", tree.path, "HEAD"],
                                      in: mesh.mirrorRepo, timeout: 60)
        #expect(added.ok, "\(added.stderr)")
        _ = try await git.checked(["worktree", "remove", "--force", tree.path], in: mesh.mirrorRepo)
        let off = await mesh.mirror.mirrorReport()
        #expect(off.switchOn == false && off.followed.isEmpty)

        // On again: placed afresh at the final path, and locked again.
        mesh.mirrorHost.setMirrors(true)
        await Self.advance(mesh, times: 3)
        let again = try #require(await mesh.mirror.replica(lane("alpha-lead")))
        #expect(again.treeRoot.path == tree.path)
        #expect(await HydrangeaLaneMirrorTests.untilAttached(again.treeRoot))
        #expect(await Self.untilLocked(again.treeRoot))
        #expect(LaneTestMesh.files(under: tree.path) == LaneTestMesh.files(under: mesh.path("alpha")))
    }

    @Test func aTransferArrivingAtTheFinalPathMakesTheMirrorYieldUnlocked() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        #expect(await mesh.mirror.yieldStagedLane(at: tree))
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(!Self.exists(tree.path))
        #expect(await mesh.mirror.stats.stagedLanesYielded == 1)
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead made way at ") == [
            "lanes: the mirror of session alpha-lead made way at \(tree.path)",
        ])
        // The arrival's `git worktree add` at the path succeeds: no locked entry is left.
        let added = try await GitRunner().run(
            ["worktree", "add", "-q", "-b", "nucleic/alpha-arrived", tree.path, "HEAD"],
            in: mesh.mirrorRepo, timeout: 60)
        #expect(added.ok, "\(added.stderr)")
        // While it lands the group is not mirrored again, and the arrival's tree is no node's.
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == nil)
    }

    @Test func aTreeAProcessWorksInIsKeptThenRemovedAndMovedAsideWhenThePathIsNeeded() async throws {
        let inUse = MirrorTreesInUse()
        let mesh = try await Self.make(inUse: inUse)
        defer { mesh.cleanup() }
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [member])
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-lead")

        // A shell sits in the mirror as the switch goes off: the tree stays, record and all.
        inUse.set(tree.path, true)
        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(Self.exists(tree.appendingPathComponent("README.md").path))
        #expect(Self.exists(state.appendingPathComponent("mirror.json").path))
        #expect(await mesh.mirror.stats.mirrorRemovalsDeferred >= 1)
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ") == [
            "lanes: the mirror of session alpha-lead at \(tree.path) is in use (a process works in "
                + "it); it stays, and its removal is asked again",
        ])
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == sid("alpha-lead"))
        // Asked again once its wait is over, and kept while the shell stays.
        await mesh.advance(30)
        #expect(Self.exists(tree.path))
        // The shell leaves: the next ask removes it, lock and registration with it.
        inUse.set(tree.path, false)
        await mesh.advance(31)
        await mesh.advance(1)
        #expect(!Self.exists(tree.path))
        #expect(!Self.exists(state.path))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("nucleic mirror")))
        // Nothing of its own was in it: nothing was moved aside.
        #expect(Self.asides(mesh).isEmpty)

        // On again, and a transfer needs the path while a shell sits there: the tree is moved
        // aside whole, by a rename beside the lanes, and unlinked from git.
        mesh.mirrorHost.setMirrors(true)
        await Self.advance(mesh, times: 3)
        let again = try #require(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot)
        #expect(await HydrangeaLaneMirrorTests.untilAttached(again))
        #expect(await Self.untilLocked(again))
        inUse.set(again.path, true)
        #expect(await mesh.mirror.yieldStagedLane(at: again))
        #expect(!Self.exists(again.path))
        #expect(await mesh.mirror.stats.mirrorTreesSetAside == 1)
        let asideTree = try #require(Self.asides(mesh).first)
        #expect(Self.asides(mesh).count == 1)
        #expect(asideTree.lastPathComponent.hasPrefix("alpha-lead-"))
        #expect(Self.exists(asideTree.appendingPathComponent("README.md").path))
        #expect(!Self.exists(asideTree.appendingPathComponent(".git").path))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ").last
            == "lanes: the mirror of session alpha-lead at \(again.path) is in use (a process "
                + "works in it); moved aside to \(asideTree.path)")
    }

    @Test func aRemovalPutOffAsksNothingUntilItsWaitIsOverDoublingFromFiveSeconds() async throws {
        let inUse = MirrorTreesInUse()
        let mesh = try await Self.make(inUse: inUse)
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        #expect(await mesh.mirror.mirrorRemovalChecks == 0)

        // The switch goes off while a shell sits in the tree: one ask (git and the host), then
        // nothing at all while its wait lasts, the earlier-run sweep's retries included.
        inUse.set(tree.path, true)
        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        #expect(await mesh.mirror.mirrorRemovalChecks == 1)
        for _ in 0..<4 { await mesh.advance(1) }
        #expect(await mesh.mirror.mirrorRemovalChecks == 1)
        // Five seconds on it asks again, and the wait doubles: ten seconds, then twenty.
        await mesh.advance(1)
        #expect(await mesh.mirror.mirrorRemovalChecks == 2)
        for _ in 0..<9 { await mesh.advance(1) }
        #expect(await mesh.mirror.mirrorRemovalChecks == 2)
        await mesh.advance(1)
        #expect(await mesh.mirror.mirrorRemovalChecks == 3)
        for _ in 0..<19 { await mesh.advance(1) }
        #expect(await mesh.mirror.mirrorRemovalChecks == 3)
        #expect(Self.exists(tree.appendingPathComponent("README.md").path))
        #expect(await mesh.mirror.stats.mirrorRemovalsDeferred == 3)
        // Logged once however often it is put off.
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ").count == 1)

        // The shell leaves: the next ask, when its wait is over, removes it.
        inUse.set(tree.path, false)
        await mesh.advance(1)
        #expect(await mesh.mirror.mirrorRemovalChecks == 4)
        #expect(!Self.exists(tree.path))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))
    }

    @Test func anElectedStandbyTakesTheFinalPathFromItsMirror() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [member])
        // The owner elects the third Mac: its mirror makes way, and the standby stages at the
        // final path, unlocked, rather than unstaged beside it.
        mesh.publish([member], elected: Self.mirrorID)
        await Self.advance(mesh, times: 3)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.mirror.stagedTree(sid("alpha-lead"))?.path == tree.path)
        #expect(LaneTestMesh.files(under: tree.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect(await HydrangeaLaneMirrorTests.untilAttached(tree))
        #expect(!LaneWorktree.isLocked(tree))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("nucleic mirror")))
        #expect(!Self.exists(mesh.path("mirror-base/.lanes/alpha-lead")))
        #expect(mesh.mirrorLog.starting("lanes: session alpha-lead switches from mirror to standby")
            .count == 1)
        // The staged standby's tree answers the sweepers' query too.
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == sid("alpha-lead"))
    }

    @Test func aTurnedAwayLaneOwnerPassesTheMirrorOnWithItsTreeLockAndLink() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(mesh, [
            Member("alpha-lead", mesh.path("alpha"), created: 0),
            Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1),
        ])
        // The owner serves the lead no more (no controller after a relaunch) while the worker runs
        // on: the mirror moves to the worker, its cursor kept. This host places each session at
        // its own final path, so the tree moves too, locked across the move and still linked.
        mesh.ownerHost.setWorktree(nil, for: sid("alpha-lead"))
        mesh.ownerHost.setWorktree(HydrangeaSessionWorktree(
            sessionID: sid("alpha-w1"), path: mesh.path("alpha"), branch: "nucleic/alpha",
            projectUUID: projectUUID, ownerGeneration: 1), for: sid("alpha-w1"))
        var spins = 0
        while await mesh.mirror.followedRole(lane("alpha-w1")) != .mirror, spins < 10 {
            spins += 1
            await mesh.advance(1)
        }
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-w1")) == .mirror)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        let moved = try #require(await mesh.mirror.replica(lane("alpha-w1"))?.treeRoot)
        #expect(moved.standardizedFileURL.path == mesh.path("mirror-base/alpha-w1"))
        #expect(!Self.exists(tree.path))
        #expect(LaneWorktree.isLocked(moved))
        #expect(mesh.mirrorLog.starting("lanes: mirror of alpha-lead moved to alpha-w1 for alpha")
            .count == 1)
        let list = try await Self.worktreeList(mesh.mirrorRepo)
        #expect(list.contains("alpha-w1") && !list.contains("mirror-base/alpha-lead"))
        let head = try await GitRunner().run(["rev-parse", "HEAD"], in: moved.path, timeout: 30)
        #expect(head.ok)
        // Its record names the moved tree, and an owner edit reaches it there.
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf:
            HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-w1")
                .appendingPathComponent(HydrangeaLaneSessionDirectories.mirrorRecordFile)))
            as? [String: Any]
        #expect(record?["treePath"] as? String == moved.standardizedFileURL.path)
        try mesh.write("alpha", "after.txt", Data("after\n".utf8))
        await Self.advance(mesh, times: 2)
        #expect(FileManager.default.contents(atPath: moved.path + "/after.txt") == Data("after\n".utf8))
        #expect(await mesh.mirror.stagedTreeOwner(moved.path) == sid("alpha-w1"))
    }

    @Test func aLockTakenOffByHandIsPutBackFollowedHeldOrSetDown() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let lead = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [lead])
        let git = GitRunner()
        func unlockByHand() async throws {
            _ = try await git.checked(["worktree", "unlock", tree.path], in: mesh.mirrorRepo)
            #expect(!LaneWorktree.isLocked(tree))
        }

        // Followed: the next pass locks it again, with the mirror's reason.
        try await unlockByHand()
        await mesh.advance(1)
        #expect(await Self.untilLocked(tree))
        #expect(LaneWorktree.lockReason(tree)?.hasPrefix("nucleic mirror alpha-lead of ") == true)

        // Held (its owner's Welcome serves no mirror now): no attach pass reaches it, and the
        // lock is put back all the same.
        mesh.knobs.advertise(Self.ownerID, false)
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.held])
        try await unlockByHand()
        await mesh.advance(1)
        #expect(await Self.untilLocked(tree))

        // Set down (every session settled): the same.
        mesh.knobs.advertise(Self.ownerID, true)
        await Self.advance(mesh, times: 2)
        mesh.publish([Self.finished(lead)])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])
        try await unlockByHand()
        await mesh.advance(1)
        #expect(LaneWorktree.isLocked(tree))
        #expect(LaneWorktree.lockReason(tree)?.hasPrefix("nucleic mirror alpha-lead of ") == true)
    }

    @Test func localEditsInAMirrorAreMovedAsideWhenItsSwitchGoesOffNeverDeleted() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // Someone edits the read-only copy: one file changed, one added.
        try Data("# edited here\n".utf8).write(to: tree.appendingPathComponent("README.md"))
        try FileManager.default.createDirectory(
            at: tree.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: tree.appendingPathComponent("notes/local.txt"))
        mesh.mirrorHost.setMirrors(false)
        await mesh.advance(1)
        // The path is free and git keeps nothing for it; the tree is whole beside the lanes.
        #expect(!Self.exists(tree.path))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))
        let aside = try #require(Self.asides(mesh).first)
        #expect(aside.lastPathComponent.hasPrefix("alpha-lead-"))
        #expect(Self.contents(aside.appendingPathComponent("README.md")) == Data("# edited here\n".utf8))
        #expect(Self.contents(aside.appendingPathComponent("notes/local.txt")) == Data("mine\n".utf8))
        #expect(Self.contents(aside.appendingPathComponent("data.bin")) != nil)
        #expect(!Self.exists(aside.appendingPathComponent(".git").path))
        #expect(await mesh.mirror.stats.mirrorTreesSetAside == 1)
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ") == [
            "lanes: the mirror of session alpha-lead at \(tree.path) holds local edits "
                + "(README.md, notes/local.txt); moved aside to \(aside.path)",
        ])
    }

    @Test func anElectedStandbyClearingAMirrorWithLocalEditsMovesThemAside() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [member])
        try Data("# edited here\n".utf8).write(to: tree.appendingPathComponent("README.md"))
        // The owner elects the third Mac: the mirror makes way with its edit moved aside, and the
        // standby stages afresh at the final path with the owner's files.
        mesh.publish([member], elected: Self.mirrorID)
        await Self.advance(mesh, times: 3)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.mirror.stagedTree(sid("alpha-lead"))?.path == tree.path)
        #expect(LaneTestMesh.files(under: tree.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        let aside = try #require(Self.asides(mesh).first)
        #expect(Self.contents(aside.appendingPathComponent("README.md")) == Data("# edited here\n".utf8))
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ") == [
            "lanes: the mirror of session alpha-lead at \(tree.path) holds local edits "
                + "(README.md); moved aside to \(aside.path)",
        ])
    }

    @Test func aMirrorBecomingAnUnelectedStandbyKeepsItsTreeUnderLanesUnlocked() async throws {
        let pin = MirrorPlacementKnob<String?>(nil)
        let mesh = try await Self.make { id, environment in
            // The "Standby Mac" setting, on the owner (who serves) and the third Mac (who follows).
            if id == HydrangeaLaneMirrorTests.ownerID || id == HydrangeaLaneMirrorTests.mirrorID {
                environment.standbyDeviceID = { pin.value }
            }
        }
        defer { mesh.cleanup() }
        let member = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let tree = try await Self.mirroredAtFinalPath(mesh, [member])
        // The summary names no standby, and the setting names the third Mac: its mirror becomes
        // an unelected standby's lane, which lives under `.lanes/` and stages nothing. The tree
        // moves there, unlocked, so the lane's first reset rewrites only what differs.
        pin.value = Self.mirrorID
        mesh.publish([member], elected: nil)
        await Self.advance(mesh, times: 3)
        let lanePath = mesh.path("mirror-base/.lanes/alpha-lead")
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .standby)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot.standardizedFileURL.path
            == lanePath)
        #expect(!Self.exists(tree.path))
        #expect(LaneTestMesh.files(under: lanePath) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect(!LaneWorktree.isLocked(URL(fileURLWithPath: lanePath)))
        #expect(Self.asides(mesh).isEmpty)
        #expect(mesh.mirrorLog.starting("lanes: the mirror of session alpha-lead at ") == [
            "lanes: the mirror of session alpha-lead at \(tree.path) moves to \(lanePath) for its "
                + "standby lane",
        ])
        #expect(mesh.mirrorLog.starting("lanes: session alpha-lead switches from mirror to standby")
            == ["lanes: session alpha-lead switches from mirror to standby; its tree stays"])
    }

    // MARK: - Settled mirroring and the sweepers' query

    @Test func aSettledGroupsMirrorIsSetDownResumedAndCollectedOnceTheGroupLeaves() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let lead = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let worker = Member("alpha-w1", mesh.path("alpha"), parent: "alpha-lead", created: 1)
        let tree = try await Self.mirroredAtFinalPath(mesh, [lead, worker])
        let state = HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-lead")
        func finished(_ member: Member) -> Member {
            var member = member
            member.status = .finished
            return member
        }

        // Every session of the worktree finishes: the mirror is set down, tree, lock and state
        // kept, and its stop goes out.
        mesh.publish([finished(lead), finished(worker)])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(Self.exists(tree.appendingPathComponent("README.md").path))
        #expect(LaneWorktree.isLocked(tree))
        #expect(Self.exists(state.appendingPathComponent("lane.json").path))
        #expect(await mesh.link.followsFrom(Self.mirrorID)
            .last { $0.subject == lane("alpha-lead") }?.stop == true)
        #expect(await mesh.mirror.stats.mirrorsSetDown == 1)
        #expect(mesh.mirrorLog.starting("lanes: set down the mirror of session alpha-lead") == [
            "lanes: set down the mirror of session alpha-lead: every session of alpha settled; "
                + "its tree stays at \(tree.path)",
        ])
        #expect(mesh.mirrorLog.starting("lanes: mirrors for ").last
            == "lanes: mirrors for \(Self.ownerLabel): 0 lanes (0 groups); 1 set down")
        let report = await mesh.mirror.mirrorReport()
        #expect(report.followed == [HydrangeaLaneMirrorReport.Entry(
            sessionID: sid("alpha-lead"), worktree: "alpha", peerDeviceID: Self.ownerID,
            state: .setDown, atFinalPath: true, locked: true, treePath: tree.path)])
        #expect(report.counts.mirrorsSetDown == 1 && report.counts.mirrors == 0)
        // Set down, it is still the node's tree for the sweepers.
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == sid("alpha-lead"))

        // A session of it is live again: the mirror is followed again at once, over its tree.
        mesh.publish([lead, finished(worker)])
        await Self.advance(mesh, times: 3)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == .mirror)
        #expect(await mesh.mirror.replica(lane("alpha-lead"))?.treeRoot.path == tree.path)
        try mesh.write("alpha", "again.txt", Data("again\n".utf8))
        await Self.advance(mesh, times: 2)
        #expect(FileManager.default.contents(atPath: tree.path + "/again.txt") == Data("again\n".utf8))
        #expect(mesh.mirrorLog.starting("lanes: mirroring session alpha-lead from ").count == 1)

        // Settled again, the mirror stays past the collect grace while the group is in the ledger.
        mesh.publish([finished(lead), finished(worker)])
        await Self.advance(mesh, times: 2)
        await mesh.advance(61)
        await mesh.advance(1)
        #expect(await mesh.mirror.followedRole(lane("alpha-lead")) == nil)
        #expect(Self.exists(tree.appendingPathComponent("README.md").path))
        // The group leaves the ledger (archived): the set-down mirror goes after the grace,
        // unlocked, through git.
        mesh.publish([], gone: [lead.id, worker.id])
        await mesh.advance(1)
        #expect(Self.exists(tree.path))
        await mesh.advance(61)
        await mesh.advance(1)
        #expect(!Self.exists(tree.path))
        #expect(!Self.exists(state.path))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's set-down mirror") == [
            "lanes: removed session alpha-lead's set-down mirror: its sessions left the ledger",
        ])
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == nil)
    }

    @Test func setDownMirrorsCountAgainstTheBoundBehindLiveOnesAndGoAfterSevenIdleDays() async throws {
        let mesh = try await Self.make(worktrees: ["alpha", "beta"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.mirrorID { environment.maxMirrorLanes = 1 }
        }
        defer { mesh.cleanup() }
        let alpha = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let beta = Member("beta-lead", mesh.path("beta"), created: 1)
        let alphaTree = try await Self.mirroredAtFinalPath(mesh, [alpha])
        // Alpha settles: set down, within the bound of one lane.
        mesh.publish([Self.finished(alpha)])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])
        try Data("note\n".utf8).write(to: alphaTree.appendingPathComponent("note.txt"))

        // Beta goes live: the live group takes the bound, alpha's set-down mirror is not kept,
        // and once the grace is over it goes, its note moved aside with it.
        mesh.publish([Self.finished(alpha), beta])
        await Self.advance(mesh, times: 3)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == .mirror)
        #expect(Self.exists(alphaTree.path))
        await mesh.advance(61)
        await mesh.advance(1)
        #expect(!Self.exists(alphaTree.path))
        #expect(!Self.exists(
            HydrangeaLaneSessionDirectories(root: mesh.mirrorRoot).state(named: "alpha-lead").path))
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's set-down mirror") == [
            "lanes: removed session alpha-lead's set-down mirror: over the bound of 1 mirror lanes",
        ])
        let aside = try #require(Self.asides(mesh).first)
        #expect(Self.contents(aside.appendingPathComponent("note.txt")) == Data("note\n".utf8))
        #expect(!(try await Self.worktreeList(mesh.mirrorRepo).contains("alpha-lead")))

        // Beta settles too, set down within the bound; seven days after its group was last
        // active it goes as well.
        let betaTree = try #require(await mesh.mirror.replica(lane("beta-lead"))?.treeRoot)
        mesh.publish([Self.finished(alpha), Self.finished(beta)])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])
        await mesh.advance(6 * 86_400)
        await mesh.advance(61)
        #expect(Self.exists(betaTree.path))
        await mesh.advance(86_400)
        await mesh.advance(61)
        await mesh.advance(1)
        #expect(!Self.exists(betaTree.path))
        #expect(mesh.mirrorLog.starting("lanes: removed session beta-lead's set-down mirror") == [
            "lanes: removed session beta-lead's set-down mirror: idle more than 7 days",
        ])
        #expect(await mesh.mirror.mirrorReport().followed.isEmpty)
    }

    @Test func setDownMirrorsGoFirstWhileNewMirrorsWaitForDisk() async throws {
        let low = MirrorPlacementKnob(false)
        let mesh = try await Self.make(worktrees: ["alpha", "beta"]) { id, environment in
            if id == HydrangeaLaneMirrorTests.mirrorID {
                environment.volumeCapacity = { _ in
                    low.value ? (free: 1 << 30, total: 100 << 30) : (free: 500 << 30, total: 1000 << 30)
                }
            }
        }
        defer { mesh.cleanup() }
        let alpha = Member("alpha-lead", mesh.path("alpha"), created: 0)
        let beta = Member("beta-lead", mesh.path("beta"), created: 1)
        let alphaTree = try await Self.mirroredAtFinalPath(mesh, [alpha])
        mesh.publish([Self.finished(alpha)])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.mirrorReport().followed.map(\.state) == [.setDown])

        // The volume runs low (and the probe alpha's start took runs out) as beta goes live:
        // beta's mirror waits for disk, and alpha's set-down one goes first, once the grace is
        // over.
        low.value = true
        await mesh.advance(31)
        mesh.publish([Self.finished(alpha), beta])
        await Self.advance(mesh, times: 2)
        #expect(await mesh.mirror.followedRole(lane("beta-lead")) == nil)
        #expect(await mesh.mirror.mirrorReport().followed
            .first { $0.sessionID == sid("beta-lead") }?.state == .waitingForDisk)
        await mesh.advance(61)
        await mesh.advance(1)
        #expect(!Self.exists(alphaTree.path))
        #expect(mesh.mirrorLog.starting("lanes: removed session alpha-lead's set-down mirror") == [
            "lanes: removed session alpha-lead's set-down mirror: new mirrors wait for disk",
        ])
    }

    @Test func theSweepersQueryAnswersForMirrorAndStagedTreesOnly() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        mesh.standbyHost.setStagingBase(mesh.path("standby-base"))
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // The mirror's tree, however the path is spelled.
        #expect(await mesh.mirror.stagedTreeOwner(tree.path) == sid("alpha-lead"))
        #expect(await mesh.mirror.stagedTreeOwner(tree.path + "/") == sid("alpha-lead"))
        #expect(await mesh.mirror.stagedTreeOwner(mesh.path("mirror-base/x/../alpha-lead"))
            == sid("alpha-lead"))
        // The elected standby's staged tree, on the standby.
        let staged = try #require(await mesh.standby.stagedTree(sid("alpha-lead")))
        #expect(staged.path == mesh.path("standby-base/alpha-lead"))
        #expect(await mesh.standby.stagedTreeOwner(staged.path) == sid("alpha-lead"))
        // Anything else: nil. The owner's own worktree, the base, a `.lanes/` path no lane holds.
        #expect(await mesh.owner.stagedTreeOwner(mesh.path("alpha")) == nil)
        #expect(await mesh.mirror.stagedTreeOwner(mesh.path("alpha")) == nil)
        #expect(await mesh.mirror.stagedTreeOwner(mesh.path("mirror-base")) == nil)
        #expect(await mesh.mirror.stagedTreeOwner(mesh.path("mirror-base/.lanes/alpha-lead")) == nil)
        #expect(await mesh.mirror.stagedTreeOwner(mesh.path("standby-base/alpha-lead")) == nil)
    }

    @Test func theSweepersQueryAnswersFromTheDiskBeforeTheLanesRun() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // The lanes stop, as at a relaunch before they start again: what the node answers then
        // comes from the disk alone, the mirror's record however the path is spelled.
        await mesh.mirror.stop()
        #expect(await mesh.mirror.isStarted == false)
        let root = mesh.mirrorRoot
        #expect(HydrangeaNodeLanes.recordedTreeOwner(tree.path, root: root) == sid("alpha-lead"))
        #expect(HydrangeaNodeLanes.recordedTreeOwner(tree.path + "/", root: root) == sid("alpha-lead"))
        #expect(HydrangeaNodeLanes.recordedTreeOwner(
            mesh.path("mirror-base/x/../alpha-lead"), root: root) == sid("alpha-lead"))
        #expect(HydrangeaNodeLanes.recordedTreeOwner(mesh.path("alpha"), root: root) == nil)
        // A service made but never started answers the same.
        let fresh = HydrangeaNodeLanes(environment: mesh.services.environment)
        #expect(await fresh.isStarted == false)
        #expect(await fresh.stagedTreeOwner(tree.path) == sid("alpha-lead"))
        // With its record gone, the mirror's lock on the tree still names it.
        try FileManager.default.removeItem(
            at: HydrangeaLaneSessionDirectories(root: root).state(named: "alpha-lead"))
        #expect(LaneWorktree.isLocked(tree))
        #expect(HydrangeaNodeLanes.recordedTreeOwner(tree.path, root: root) == sid("alpha-lead"))
        #expect(HydrangeaNode.mirrorLockOwner(tree.path) == sid("alpha-lead"))
        // A staged lane's record answers for its tree, under the session its state names.
        let staged = mesh.path("mirror-base/beta-lead")
        try FileManager.default.createDirectory(atPath: staged, withIntermediateDirectories: true)
        let state = HydrangeaLaneSessionDirectories(root: root).state(named: "beta-lead")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["treePath": staged, "workspaceGeneration": 1])
            .write(to: state.appendingPathComponent(HydrangeaLaneSessionDirectories.stagingRecordFile))
        #expect(HydrangeaNodeLanes.recordedTreeOwner(staged, root: root) == sid("beta-lead"))
        // Anything else: nil.
        #expect(HydrangeaNodeLanes.recordedTreeOwner(mesh.path("mirror-base"), root: root) == nil)
        #expect(HydrangeaNode.mirrorLockOwner(staged) == nil)
    }

    @Test func aHeldRecordsTreeDeletedByHandStartsOverWithAResetAtItsPath() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        let resets = await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.mirror] ?? 0
        // While the third Mac is down its mirror's tree is deleted by hand: git keeps the locked
        // entry, missing but locked, and the record and cursor stay.
        await mesh.mirror.stop()
        try FileManager.default.removeItem(at: tree)
        // Plain git, as a user's own prune: the SDK runner refuses `worktree prune` (H3).
        #expect(plainGitWorktreePrune(in: mesh.mirrorRepo) == 0)
        #expect(try await Self.worktreeList(mesh.mirrorRepo).contains("locked nucleic mirror alpha-lead"))
        // Relaunched: the state describing nothing goes, so its attach is a reset, and the
        // locked entry is cleared before the tree registers again at the same path.
        let relaunched = await mesh.relaunchMirror()
        await Self.advance(mesh, times: 3)
        let again = try #require(await relaunched.replica(lane("alpha-lead"))?.treeRoot)
        #expect(again.path == tree.path)
        #expect(LaneTestMesh.files(under: again.path) == LaneTestMesh.files(under: mesh.path("alpha")))
        #expect((await mesh.owner.servedStats(lane("alpha-lead"))?.resetsByRole[.mirror] ?? 0) > resets)
        #expect(mesh.mirrorLog.starting("lanes: mirror of session alpha-lead: its tree at ") == [
            "lanes: mirror of session alpha-lead: its tree at \(tree.path) is gone; it starts over",
        ])
        #expect(await HydrangeaLaneMirrorTests.untilAttached(again))
        #expect(await Self.untilLocked(again))
        // One entry names the path, the new one.
        let list = try await Self.worktreeList(mesh.mirrorRepo)
        #expect(list.components(separatedBy: "/mirror-base/alpha-lead\n").count == 2)
    }

    @Test func aForeignBranchWorktreeAtAHeldRecordsPathIsNeverAdoptedOrMoved() async throws {
        let mesh = try await Self.make()
        defer { mesh.cleanup() }
        let tree = try await Self.mirroredAtFinalPath(
            mesh, [Member("alpha-lead", mesh.path("alpha"), created: 0)])
        // While the third Mac is down the mirror's tree is replaced by a worktree on a branch of
        // its own: the mirror's record still names the path.
        await mesh.mirror.stop()
        let git = GitRunner()
        _ = try await git.checked(["worktree", "unlock", tree.path], in: mesh.mirrorRepo)
        _ = try await git.checked(["worktree", "remove", "--force", tree.path], in: mesh.mirrorRepo)
        _ = try await git.checked(
            ["worktree", "add", "-q", "-b", "nucleic/foreign", tree.path, "HEAD"], in: mesh.mirrorRepo)
        try Data("theirs\n".utf8).write(to: tree.appendingPathComponent("theirs.txt"))
        let tip = try await git.checked(["rev-parse", "nucleic/foreign"], in: mesh.mirrorRepo)
        // Relaunched: the tree is not the mirror's (on a branch, no mirror's lock or lane entry):
        // never reset into, its HEAD never moved; the mirror starts over under `.lanes/`.
        let relaunched = await mesh.relaunchMirror()
        await Self.advance(mesh, times: 3)
        let mirror = try #require(await relaunched.replica(lane("alpha-lead"))?.treeRoot)
        #expect(mirror.path == mesh.path("mirror-base/.lanes/alpha-lead"))
        #expect(await HydrangeaLaneMirrorTests.untilAttached(mirror))
        #expect(try await git.checked(["symbolic-ref", "HEAD"], in: tree.path) == "refs/heads/nucleic/foreign")
        #expect(try await git.checked(["rev-parse", "nucleic/foreign"], in: mesh.mirrorRepo) == tip)
        #expect(Self.contents(tree.appendingPathComponent("theirs.txt")) == Data("theirs\n".utf8))
        #expect(!LaneWorktree.isLocked(tree))
        #expect(await relaunched.stagedTreeOwner(tree.path) == nil)
        #expect(Self.asides(mesh).isEmpty)
    }

    // MARK: - The no-cwd probe

    @Test func theProcessTableProbeSeesAWorkingDirectoryInsideATree() async throws {
        let container = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("mirror-cwd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: container) }
        let tree = container.appendingPathComponent("tree")
        let sub = tree.appendingPathComponent("sub")
        let sibling = container.appendingPathComponent("tree-other")
        for directory in [sub, sibling] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        #expect(!HydrangeaNodeLanes.processWorkingDirectoryInside(tree))
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["30"]
        shell.currentDirectoryURL = sub
        try shell.run()
        defer { if shell.isRunning { shell.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !HydrangeaNodeLanes.processWorkingDirectoryInside(tree), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        // A process working in a directory inside the tree counts; a sibling with a longer name
        // that starts the same, and the tree's own parent's other children, do not.
        #expect(HydrangeaNodeLanes.processWorkingDirectoryInside(tree))
        #expect(HydrangeaNodeLanes.processWorkingDirectoryInside(sub))
        #expect(!HydrangeaNodeLanes.processWorkingDirectoryInside(sibling))
        shell.terminate()
        shell.waitUntilExit()
        #expect(!HydrangeaNodeLanes.processWorkingDirectoryInside(tree))
    }
}
