import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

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

    // MARK: - Settled mirroring and the sweepers' query

    // MARK: - The no-cwd probe

}
