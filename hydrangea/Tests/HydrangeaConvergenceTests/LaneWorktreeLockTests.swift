import Foundation
import Testing
import HydrangeaCore

@testable import HydrangeaConvergence

/// B9 W3 (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.2) on a real git repo: a lane
/// locked with `git worktree lock` and its reason, unlocked before every removal, so a removed
/// lane never leaves a locked administrative entry that makes `git worktree add` refuse its path;
/// and a move locked across its rename, so a `git worktree prune` in the window between the rename
/// and the `gitdir` rewrite cannot unlink it.
@Suite("Lane worktree locks", .serialized)
struct LaneWorktreeLockTests {
    /// A lane attached as a worktree of `repo` at its HEAD, with a file of its own.
    static func attachedLane(_ repo: GitTestRepo, _ name: String) async throws -> URL {
        let lane = URL(fileURLWithPath: repo.container).appendingPathComponent("lanes/\(name)")
        try FileManager.default.createDirectory(at: lane, withIntermediateDirectories: true)
        try repo.write("README.md", "# \(name)\n", in: lane.path)
        let base = try await repo.revParse("HEAD")
        #expect(await LaneWorktree().attach(lane, repo: repo.root, base: base, name: name))
        #expect(LaneWorktree.isAttached(lane))
        return lane
    }

    static func worktreeList(_ repo: GitTestRepo) async throws -> String {
        try await repo.git.checked(["worktree", "list", "--porcelain"], in: repo.root)
    }

    /// `git <args>` run to its end on this thread (no await), for the window inside `move`.
    @discardableResult
    static func gitNow(_ args: [String], in directory: String) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test func aMoveIsLockedAcrossItsRenameSoAPruneInTheWindowKeepsTheLink() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        let base = try await repo.revParse("HEAD")

        // Without the lock, a prune between the rename and the `gitdir` rewrite drops the
        // administrative entry: the moved lane is no worktree any more.
        let bare = try await Self.attachedLane(repo, "bare")
        let bareAdmin = try #require(LaneWorktree.adminDirectory(of: bare))
        let bareMoved = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/bare")
        try FileManager.default.createDirectory(
            at: bareMoved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: bare, to: bareMoved)
        #expect(Self.gitNow(["worktree", "prune"], in: repo.root) == 0)
        #expect(!FileManager.default.fileExists(atPath: bareAdmin.path))

        // `move` holds a lock across the window: the same prune there leaves the lane linked.
        let lane = try await Self.attachedLane(repo, "moving")
        let admin = try #require(LaneWorktree.adminDirectory(of: lane))
        let moved = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/moving")
        var lockedInWindow = false
        try worktree.move(lane, to: moved, beforeRepoint: {
            lockedInWindow = FileManager.default.fileExists(
                atPath: admin.appendingPathComponent("locked").path)
            Self.gitNow(["worktree", "prune"], in: repo.root)
        })
        #expect(lockedInWindow)
        #expect(FileManager.default.fileExists(atPath: admin.path))
        #expect(LaneWorktree.isAttached(moved))
        #expect(try await repo.revParse("HEAD", in: moved.path) == base)
        #expect(try await Self.worktreeList(repo).contains(moved.standardizedFileURL.path))
        // The lock was the move's own: it goes with the move.
        #expect(!LaneWorktree.isLocked(moved))

        // A lane locked already keeps its lock and reason through a move.
        let mirror = try await Self.attachedLane(repo, "mirror")
        #expect(await worktree.lock(mirror, repo: repo.root, reason: "nucleic mirror s-4"))
        let mirrorMoved = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/mirror")
        try worktree.move(mirror, to: mirrorMoved, beforeRepoint: {
            Self.gitNow(["worktree", "prune"], in: repo.root)
        })
        #expect(LaneWorktree.lockReason(mirrorMoved) == "nucleic mirror s-4")
        #expect(try await repo.revParse("HEAD", in: mirrorMoved.path) == base)
        await worktree.remove(mirrorMoved, repo: repo.root)
        #expect(!(try await Self.worktreeList(repo).contains("mirror")))
    }

    @Test func aMoveACrashCutShortIsFinishedAndUnlockedWhenTheLaneOpens() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let base = try await repo.revParse("HEAD")
        let lane = try await Self.attachedLane(repo, "moving-crash")
        let admin = try #require(LaneWorktree.adminDirectory(of: lane))
        // The move took its lock and renamed the lane, then the process died: the entry is locked
        // as moving and still names the old place.
        try Data("\(LaneWorktree.movingLockReason)\n".utf8)
            .write(to: admin.appendingPathComponent("locked"))
        let moved = URL(fileURLWithPath: repo.container).appendingPathComponent("moved/moving-crash")
        try FileManager.default.createDirectory(
            at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: lane, to: moved)
        #expect(LaneWorktree.lockReason(moved) == LaneWorktree.movingLockReason)

        // Opened there: the move is finished (`gitdir` names the lane), then the lock goes, and
        // a prune keeps the lane linked.
        #expect(LaneWorktree.clearMovingLock(moved))
        #expect(!LaneWorktree.isLocked(moved))
        let gitdir = try String(contentsOf: admin.appendingPathComponent("gitdir"), encoding: .utf8)
        #expect(LaneWorktree.canonicalPath(gitdir.trimmingCharacters(in: .whitespacesAndNewlines))
            == LaneWorktree.canonicalPath(moved.appendingPathComponent(".git").path))
        #expect(Self.gitNow(["worktree", "prune"], in: repo.root) == 0)   // plain git: the SDK runner refuses it (H3)
        #expect(FileManager.default.fileExists(atPath: admin.path))
        #expect(try await repo.revParse("HEAD", in: moved.path) == base)
        // Nothing to clear: a mirror's own lock stays as it is.
        #expect(!LaneWorktree.clearMovingLock(moved))
        #expect(await LaneWorktree().lock(moved, repo: repo.root, reason: "nucleic mirror s-6"))
        #expect(!LaneWorktree.clearMovingLock(moved))
        #expect(LaneWorktree.lockReason(moved) == "nucleic mirror s-6")
        await LaneWorktree().remove(moved, repo: repo.root)
    }

}
