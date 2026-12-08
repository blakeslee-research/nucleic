import Foundation
import Testing
import enum HydrangeaCore.HydrangeaGitWorktreeStateProbe

@testable import NucleicCore

@Suite("WorktreeManager — real git on temp repos", .localGitTransport)
struct WorktreeManagerTests {
    let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    // MARK: create

    @Test func createMakesWorktreeAndBranchOffBase() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let baseSHA = try await repo.revParse("HEAD")

        let wt = try await manager.create(
            for: .generate(), in: repo.project(), base: "main", slug: "Add Feature X")

        #expect(wt.branch == "nucleic/add-feature-x")
        #expect(wt.baseSHA == baseSHA)
        #expect(FileManager.default.fileExists(atPath: wt.path))
        // The branch exists and points at base.
        let branchSHA = try await repo.revParse("refs/heads/nucleic/add-feature-x")
        #expect(branchSHA == baseSHA)
        // The user's main checkout is untouched.
        let mainStatus = try await repo.run(["status", "--porcelain"]).stdout
        #expect(mainStatus.isEmpty)
    }

    // MARK: status & diff

    // MARK: finalize

    @Test func finalizeAutoCommitsDirtyTree() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "fin")

        try repo.write("b.txt", "hi\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "snapshot"))

        let status = try await manager.status(of: wt)
        #expect(!status.isDirty)
        #expect(status.ahead == 1)
    }

    // MARK: finalizeForShip (ShipExclusion)

    @Test func finalizeForShipKeepsUnshippableFilesOutButOnDisk() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "ship")

        try repo.write("feature.swift", "let x = 1\n", in: wt.path)
        try repo.write(".env", "SECRET=1\n", in: wt.path)
        try repo.write("run.log", "noise\n", in: wt.path)
        try repo.write("spm/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n", in: wt.path)
        try repo.write("spm/out/thing", "bin\n", in: wt.path)

        let keptOut = try await manager.finalizeForShip(wt, against: "main", message: "ship")
        #expect(Set(keptOut) == [".env", "run.log"])  // spm/ never reaches the index at all
        let committed = try await repo.git.checked(
            ["ls-tree", "-r", "--name-only", "HEAD"], in: wt.path)
        #expect(Set(committed.split(separator: "\n").map(String.init)) == ["README.md", "feature.swift"])
        // Nothing lost: the kept-out files are still in the checkout.
        #expect(repo.read(".env", in: wt.path) == "SECRET=1\n")
        // And they no longer count as work to ship, so autoship doesn't re-fire on them.
        #expect(try await manager.shippableFiles(of: wt, into: "main") == ["feature.swift"])
    }

    // MARK: integrate

    @Test func integrateMergeLandsIntoMain() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "merge-me")

        try repo.write("feature.txt", "shipped\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "add feature"))

        let result = try await manager.integrate(wt, in: project, into: "main", strategy: .merge, message: "land")
        guard case .clean(let into, let commit) = result else {
            Issue.record("expected clean merge, got \(result)")
            return
        }
        #expect(into == GitRef("main"))
        // main now contains the file in its working tree (synced), and HEAD == commit.
        #expect(try await repo.revParse("HEAD") == commit)
        #expect(repo.read("feature.txt") == "shipped\n")
        // --no-ff creates a merge commit (2 parents).
        let parents = try await repo.git.checked(["rev-list", "--parents", "-n", "1", "HEAD"], in: repo.root)
        #expect(parents.split(separator: " ").count == 3)
        let mainStatus = try await repo.run(["status", "--porcelain"]).stdout
        #expect(mainStatus.isEmpty)
    }

    @Test func integrateReportsConflictAndLeavesMainClean() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "conflict")

        // Both sides edit the same line of README.
        try repo.write("README.md", "# test repo\nFROM BRANCH\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "branch edit"))
        try repo.write("README.md", "# test repo\nFROM MAIN\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "main edit"])
        let mainBefore = try await repo.revParse("HEAD")

        let result = try await manager.integrate(wt, in: project, into: "main", strategy: .merge)
        guard case .conflicted(let paths) = result else {
            Issue.record("expected conflict, got \(result)")
            return
        }
        #expect(paths.map(\.path) == ["README.md"])
        // Merge aborted: main HEAD unmoved and the working tree is clean again.
        #expect(try await repo.revParse("HEAD") == mainBefore)
        let mainStatus = try await repo.run(["status", "--porcelain"]).stdout
        #expect(mainStatus.isEmpty)
    }

    // MARK: unmergedFiles (conflict footprint / "borrowed" files)

    // A dirty target checkout (the common autoship failure: a stray untracked file, or
    // uncommitted work, in the shared `dev`/main checkout) must no longer abort the merge.
    // The integration sets the dirt aside, lands the branch, then restores it untouched.
    @Test func integrateAutoStashesDirtyTargetAndRestoresIt() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "dirtymain")
        try repo.write("x.txt", "x\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "x"))

        // Dirty the user's main checkout two ways: a stray untracked file and an
        // uncommitted edit to a tracked file.
        try repo.write("scratch.txt", "uncommitted\n")
        try repo.write("README.md", "# test repo\nlocal wip\n")

        // The merge succeeds despite the dirty target.
        guard case .clean(_, let commit) = try await manager.integrate(
            wt, in: project, into: "main", strategy: .merge)
        else {
            Issue.record("expected clean merge over a dirty target")
            return
        }
        #expect(try await repo.revParse("HEAD") == commit)
        // The branch's work landed…
        #expect(repo.read("x.txt") == "x\n")
        // …and the user's set-aside dirt is restored exactly as it was.
        #expect(repo.read("scratch.txt") == "uncommitted\n")
        #expect(repo.read("README.md") == "# test repo\nlocal wip\n")
        // Nothing left languishing in the stash — it was popped back.
        #expect(try await repo.run(["stash", "list"]).stdout.isEmpty)
    }

    // When the set-aside dirt collides with what was merged (a stray untracked file sharing
    // a merged file's name), the merge still lands cleanly and the user's bytes are retained
    // safely in the stash rather than left as conflict markers in the target tree.
    @Test func integrateRetainsDirtInStashWhenItCollidesWithMerge() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "collide")

        // The branch adds a new file…
        try repo.write("collide.txt", "from branch\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "branch adds collide"))

        // …whose name a stray untracked file in the target already occupies.
        try repo.write("collide.txt", "stray local copy\n")

        guard case .clean = try await manager.integrate(
            wt, in: project, into: "main", strategy: .squash)
        else {
            Issue.record("expected clean merge despite the colliding stray")
            return
        }
        // The merged version wins in the working tree; the target is clean (no markers).
        #expect(repo.read("collide.txt") == "from branch\n")
        let status = try await repo.run(["status", "--porcelain"]).stdout
        #expect(status.isEmpty)
        // The user's stray bytes are preserved in the stash for manual recovery.
        #expect(!(try await repo.run(["stash", "list"]).stdout.isEmpty))
    }

    // MARK: discard

    @Test func discardRemovesWorktreeAndBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "trash")
        try repo.write("junk.txt", "junk\n", in: wt.path)

        try await manager.discard(wt, in: project, force: true)

        #expect(!FileManager.default.fileExists(atPath: wt.path))
        let branch = try await repo.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(wt.branch)"])
        #expect(!branch.ok)  // branch gone
    }

    // MARK: inactive cleanup / reclaim / restore

    @Test func reclaimRemovesCheckoutButKeepsBranchAndCommitsWIP() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "reclaim")
        // Uncommitted work the cleanup must preserve, not lose.
        try repo.write("wip.txt", "in progress\n", in: wt.path)
        let tipBefore = try await repo.revParse("refs/heads/\(wt.branch)")

        try await manager.reclaim(wt, in: project)

        // The checkout is gone (disk reclaimed) but the branch survives…
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        let branch = try await repo.run(["rev-parse", "--verify", "--quiet", "refs/heads/\(wt.branch)"])
        #expect(branch.ok)
        // …with the WIP committed onto it (a new tip beyond what create left).
        let tipAfter = try await repo.revParse("refs/heads/\(wt.branch)")
        #expect(tipAfter != tipBefore)
    }

    @Test func restoreReCreatesCheckoutWithPreservedWork() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let wt = try await manager.create(for: .generate(), in: project, base: "main", slug: "round-trip")
        try repo.write("wip.txt", "in progress\n", in: wt.path)

        try await manager.reclaim(wt, in: project)
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        // Restore re-checks-out the same branch at the same path; the WIP returns intact.
        try await manager.restore(wt, in: project)

        #expect(FileManager.default.fileExists(atPath: wt.path))
        #expect(repo.read("wip.txt", in: wt.path) == "in progress\n")
        let onBranch = try await repo.run(
            ["symbolic-ref", "--quiet", "--short", "HEAD"], in: wt.path)
        #expect(onBranch.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == wt.branch)
    }

    // MARK: reconcile

    // MARK: operationInProgress
}

@Suite("WorktreeManager — pure parsing & slugs", .localGitTransport)
struct WorktreeParsingTests {
    // MARK: update-on-grant — re-ground detection (LOCKING §4.5)

}

/// HYDRANGEA_MATERIALIZATION §6: a materialized start bases its worktree on the exact commit the
/// origin pinned, not on wherever the branch of the same name happens to point.
///
/// The divergence case is the reason the parameter exists at all: §5.6 deliberately *preserves* a
/// destination's divergent local branch rather than moving it, so at start time `refs/heads/main`
/// names the user's work and the pin names the origin's. Resolving the name would silently run
/// the dispatched chat against unrelated code.
@Suite("WorktreeManager — pinned base SHA", .localGitTransport)
struct WorktreeManagerPinnedBaseTests {
    private func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

}

@Suite("WorktreeManager — standby lanes", .localGitTransport)
struct WorktreeManagerLaneTests {
}

// MARK: - H3: where `cleanBuildArtifacts` may run git

/// `git clean -ffdX` with the artifact pathspecs runs only in a folder that is a work tree of its own: a `.git` entry in
/// the folder (guard (i)), and the work tree the resolver finds for the call is the folder itself (guard (ii)).
@Suite("WorktreeManager — build-artifact clean runs only at a work tree of its own", .localGitTransport)
struct WorktreeManagerCleanGuardTests {
    /// A folder with no `.git` under a repository whose `.gitignore` names the artifact directories: nothing in it is
    /// deleted through that repository. Temporary folder: `GitTestRepo`'s `nucleic-tests-<uuid>` under the system
    /// temporary directory.
    /// Revert (proof): the guards out (the function as it was) deletes `bin/`, `build/`, `dist/` and the nested repository.
    @Test func aFolderWithoutAGitEntryIsLeftAloneWhateverRepositoryLiesAbove() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write(".gitignore", "bin/\nbuild/\ndist/\nnode_modules/\n*.o\n")
        let folder = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees/plain")
        let files = ["bin/run", "build/Makefile", "dist/app.js", "build/nested/.git/HEAD", "node_modules/m/index.js", "x.o"]
        for file in files { try repo.write(file, "keep\n", in: folder) }

        try await GitWorktreeManager().cleanBuildArtifacts(
            in: Worktree(sessionID: .generate(), path: folder, branch: "b", baseSHA: "0", createdAt: Date()))

        let gone = files.filter { !FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent($0)) }
        #expect(gone.isEmpty, "deleted: \(gone)")
    }

}
