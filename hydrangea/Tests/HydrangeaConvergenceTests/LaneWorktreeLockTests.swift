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

    @Test func aLaneIsLockedWithItsReasonAndUnlocked() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        let lane = try await Self.attachedLane(repo, "mirror-one")
        #expect(!LaneWorktree.isLocked(lane))
        #expect(LaneWorktree.lockReason(lane) == nil)

        let reason = "nucleic mirror s-1 of atlas's session: read-only"
        #expect(await worktree.lock(lane, repo: repo.root, reason: reason))
        #expect(LaneWorktree.isLocked(lane))
        #expect(LaneWorktree.lockReason(lane) == reason)
        #expect(try await Self.worktreeList(repo).contains("locked \(reason)"))
        // Locked already: a second lock keeps the first reason.
        #expect(await worktree.lock(lane, repo: repo.root, reason: "another"))
        #expect(LaneWorktree.lockReason(lane) == reason)

        #expect(await worktree.unlock(lane, repo: repo.root))
        #expect(!LaneWorktree.isLocked(lane))
        #expect(!(try await Self.worktreeList(repo).contains("locked")))
        // Nothing to unlock: still true, and nothing changes.
        #expect(await worktree.unlock(lane, repo: repo.root))

        // A plain directory cannot be locked.
        let plain = URL(fileURLWithPath: repo.container).appendingPathComponent("lanes/plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(!(await worktree.lock(plain, repo: repo.root, reason: reason)))
        #expect(!LaneWorktree.isLocked(plain))
    }

    @Test func aLockedLaneIsRemovedAndItsPathTakesAWorktreeAgain() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        let lane = try await Self.attachedLane(repo, "mirror-two")
        #expect(await worktree.lock(lane, repo: repo.root, reason: "nucleic mirror s-2"))
        // One `--force` refuses a locked worktree, which is all the remove ran before.
        let once = try await repo.run(["worktree", "remove", "--force", lane.path])
        #expect(!once.ok)
        #expect(FileManager.default.fileExists(atPath: lane.path))

        await worktree.remove(lane, repo: repo.root)
        #expect(!FileManager.default.fileExists(atPath: lane.path))
        #expect(!(try await Self.worktreeList(repo).contains(lane.lastPathComponent)))
        // The path takes a worktree again.
        let added = try await repo.run(["worktree", "add", "-q", "--detach", lane.path, "HEAD"])
        #expect(added.ok, "\(added.stderr)")
    }

    @Test func aLockedAdministrativeEntryLeftByTheOldRemoveNoLongerBlocksWorktreeAdd() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        let lane = try await Self.attachedLane(repo, "mirror-three")
        #expect(await worktree.lock(lane, repo: repo.root, reason: "nucleic mirror s-3"))
        // What the remove did before it knew of locks: one `--force` (refused), the directory
        // deleted, a prune (which skips a locked entry).
        _ = try await repo.run(["worktree", "remove", "--force", lane.path])
        try FileManager.default.removeItem(at: lane)
        // The old remove's repository-wide `git worktree prune`, which the SDK runner now refuses by design (H3): run
        // as plain git, as that remove ran it, so the locked entry it skips is the one the old code left behind.
        #expect(Self.gitNow(["worktree", "prune"], in: repo.root) == 0)
        #expect(try await Self.worktreeList(repo).contains("locked nucleic mirror s-3"))
        let refused = try await repo.run(["worktree", "add", "-q", "--detach", lane.path, "HEAD"])
        #expect(!refused.ok)
        #expect(refused.stderr.contains("missing but locked"))

        // The lock-aware remove clears it through git by the path alone, then prunes.
        await worktree.remove(lane, repo: repo.root)
        #expect(!(try await Self.worktreeList(repo).contains("mirror-three")))
        let added = try await repo.run(["worktree", "add", "-q", "--detach", lane.path, "HEAD"])
        #expect(added.ok, "\(added.stderr)")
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

    /// A second administrative entry of `repo` whose `gitdir` names `<lane>/.git`, locked: what a
    /// lane removed while locked, or a move a crash cut short, leaves behind.
    static func staleEntry(_ repo: GitTestRepo, naming lane: URL, name: String) throws -> URL {
        let admin = URL(fileURLWithPath: repo.root).appendingPathComponent(".git/worktrees/\(name)")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        for (file, text) in [
            ("gitdir", lane.appendingPathComponent(".git").path), ("commondir", "../.."),
            ("HEAD", "ref: refs/heads/main"), ("locked", "nucleic mirror stale"),
        ] {
            try Data((text + "\n").utf8).write(to: admin.appendingPathComponent(file))
        }
        return admin
    }

    @Test func aStaleLockedEntryAtThePathIsDroppedBeforeAnAttachAndByARemove() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        let base = try await repo.revParse("HEAD")

        // A mirror's lane locked, then its directory deleted by hand: git keeps the entry, missing
        // but locked, and a prune leaves it.
        let gone = try await Self.attachedLane(repo, "mirror-five")
        #expect(await worktree.lock(gone, repo: repo.root, reason: "nucleic mirror s-5"))
        let goneAdmin = try #require(LaneWorktree.adminDirectory(of: gone))
        try FileManager.default.removeItem(at: gone)
        #expect(Self.gitNow(["worktree", "prune"], in: repo.root) == 0)   // plain git: the SDK runner refuses it (H3)
        #expect(FileManager.default.fileExists(atPath: goneAdmin.path))
        #expect(LaneWorktree.entries(naming: gone, repo: repo.root).map(\.lastPathComponent)
            == [goneAdmin.lastPathComponent])

        // A new lane at the same path clears it first, then attaches: one entry names the path.
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        try repo.write("README.md", "# again\n", in: gone.path)
        await worktree.dropStaleEntries(at: gone, repo: repo.root)
        #expect(!FileManager.default.fileExists(atPath: goneAdmin.path))
        #expect(await worktree.attach(gone, repo: repo.root, base: base, name: "mirror-five"))
        let entries = LaneWorktree.entries(naming: gone, repo: repo.root)
        #expect(entries.count == 1)
        #expect(entries.first.map { LaneWorktree.canonicalPath($0.path) }
            == LaneWorktree.adminDirectory(of: gone).map { LaneWorktree.canonicalPath($0.path) })
        #expect(!LaneWorktree.isLocked(gone))

        // Another locked entry naming an attached lane's path goes with the lane's removal, and
        // the path takes a worktree again.
        let stale = try Self.staleEntry(repo, naming: gone, name: "stale-five")
        #expect(LaneWorktree.entries(naming: gone, repo: repo.root).count == 2)
        await worktree.remove(gone, repo: repo.root)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(LaneWorktree.entries(naming: gone, repo: repo.root).isEmpty)
        #expect(!(try await Self.worktreeList(repo).contains("mirror-five")))
        let added = try await repo.run(["worktree", "add", "-q", "--detach", gone.path, "HEAD"])
        #expect(added.ok, "\(added.stderr)")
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

    @Test func anUnlinkDeletesOnlyAnEntryGitKeeps() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let worktree = LaneWorktree()
        // A lane whose link names an entry git keeps: the entry goes, lock and all, then the
        // link; the files stay, and git lists the lane no more.
        let lane = try await Self.attachedLane(repo, "set-aside")
        #expect(await worktree.lock(lane, repo: repo.root, reason: "nucleic mirror s-7"))
        let admin = try #require(LaneWorktree.adminDirectory(of: lane))
        #expect(LaneWorktree.isRegistryEntry(admin, repo: repo.root))
        await worktree.unlink(lane, repo: repo.root)
        #expect(!FileManager.default.fileExists(atPath: admin.path))
        #expect(!FileManager.default.fileExists(atPath: lane.appendingPathComponent(".git").path))
        #expect(FileManager.default.fileExists(atPath: lane.appendingPathComponent("README.md").path))
        #expect(!(try await Self.worktreeList(repo).contains("set-aside")))

        // A link naming any other directory: that directory is never deleted as an entry.
        let precious = URL(fileURLWithPath: repo.container).appendingPathComponent("precious")
        try FileManager.default.createDirectory(at: precious, withIntermediateDirectories: true)
        try Data("keep\n".utf8).write(to: precious.appendingPathComponent("keep.txt"))
        let forged = URL(fileURLWithPath: repo.container).appendingPathComponent("lanes/forged")
        try FileManager.default.createDirectory(at: forged, withIntermediateDirectories: true)
        try Data("gitdir: \(precious.path)\n".utf8).write(to: forged.appendingPathComponent(".git"))
        #expect(!LaneWorktree.isRegistryEntry(precious, repo: repo.root))
        await worktree.unlink(forged, repo: repo.root)
        #expect(FileManager.default.fileExists(atPath: precious.appendingPathComponent("keep.txt").path))
        #expect(!FileManager.default.fileExists(atPath: forged.appendingPathComponent(".git").path))
    }
}
