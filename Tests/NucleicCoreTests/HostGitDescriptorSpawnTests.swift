// Round 6e (worker E-fd): git's working directory by held descriptor for the three calls that CREATE at a path (`init`,
// `clone`, `worktree add`) and for the removal of a worktree's folder. In each race test, a folder the app checked is
// replaced by a link to a victim folder after the check and before git runs (the DEBUG hooks
// `GitRunner.HostGitTestHooks.afterSetupCheck`, at the end of the runner's last check before the spawn, and
// `WorktreeFolders.TestHooks.afterFolderCheck`, once the worktree code holds its folders). Nothing may appear in, and
// nothing may disappear from, the victim; the operation either completes in the original folder or is refused. The honest
// cases run each of the four normally, with paths that hold spaces and non-ASCII names, and with a worktree base outside
// the project. Real git through a stand-in that answers `git version` (as the round 6d fixture does). POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6e: git started in a held folder")
struct HostGitDescriptorSpawnTests {
    // MARK: init

    /// The `init` folder's parent is swapped for a link to a victim at the runner's LAST check (the second of `run`'s two),
    /// right before git starts. git starts in the held folder by descriptor with `GIT_DIR=.git`, so the repository is made
    /// in the ORIGINAL folder (now renamed), and the victim stays empty. The after-call walk sees that the path no longer
    /// leads there and refuses the result (`setupDestinationReplaced`), as round 6d does. Before this round git was given
    /// `GIT_DIR=<absolute>/.git` and the repository landed in the victim (the round 6d test
    /// `initFolderSwappedDuringTheCallIsReported` asserted exactly that).
    @Test func initFolderSwappedBeforeGitStartsLandsInTheHeldFolder() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let parent = f.agent + "/p é"
        let folder = parent + "/fresh one"
        let victim = f.scratch + "/victim é"
        for path in [folder, victim + "/fresh one"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let counter = f.scratch + "/count-init"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "init", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: victim)
        }
        do {
            try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                _ = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
            Issue.record("expected the result to be refused: the path no longer leads to the folder git used")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.initialise, _, _) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(FileManager.default.fileExists(atPath: parent + ".moved/fresh one/.git/HEAD"), "git ran elsewhere")
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/fresh one").isEmpty)
    }

    /// An honest `init` in a folder whose path holds a space and non-ASCII names makes the repository there.
    @Test func initRunsInAHeldFolderWithSpacesAndNonASCII() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let folder = f.agent + "/naïve dir/ü ß"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        #expect(result.ok, "\(result.stderr)")
        #expect(FileManager.default.fileExists(atPath: folder + "/.git/HEAD"))
        #expect(try PlumbingGit.plain(["rev-parse", "--is-inside-work-tree"], in: folder) == "true")
    }

    // MARK: clone

    /// The clone destination's parent is swapped for a link to a victim at the runner's last check. The destination was
    /// made by the app inside the HELD parent and git clones into it as `.`, so the clone is in the original parent
    /// (renamed), the victim stays empty, and the result is refused because the path leads elsewhere now.
    ///
    /// Round 6f (class T, review RA S1-1/S3-1, H3-D124; restated by W1): git clones into the app's staging folder outside
    /// every root, and the finished clone is moved into the HELD parent; the walk then finds the path leading elsewhere and
    /// removes the moved clone again through the held parent before M31. So the original parent no longer keeps the clone
    /// (round 6e left it at `.moved/copy é`); the victim stays empty and the staging folder is empty again.
    ///
    /// Round 6g (review RA, RA-T1): renamed from `cloneParentSwappedBeforeGitStartsLandsInTheHeldFolder`, and the refusal
    /// is pinned to the AFTER-call form (`beforeSpawn: false`): a refusal before the spawn would also leave no clone, so
    /// accepting any form did not show that git ran and its result was removed. (With the destination's placeholder of
    /// round 6g, the move replaces the placeholder in the held parent, then the walk refuses as before.)
    @Test func cloneParentSwappedBeforeGitStartsIsRefusedAfterTheCall() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones ü"
        let victim = f.scratch + "/victim clones"
        for path in [parent, victim] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let counter = f.scratch + "/count-clone"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "clone", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: victim)
        }
        do {
            try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                    _ = try await f.scope { try await f.runner.run(["clone", "-q", source, "copy é"], in: parent) }
                }
            }
            Issue.record("expected the result to be refused")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("expected M31 after the call, got \(refusal)")
                return
            }
        }
        #expect(!FileManager.default.fileExists(atPath: parent + ".moved/copy é"), "the clone was left behind")
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim).isEmpty)
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
    }

    /// The app's own destination folder is renamed away and a link to a victim put at its name, at the runner's last
    /// check. git clones into the held folder (renamed); the victim stays empty; the after-call check finds that the
    /// destination's name is no longer that folder (`worktree-identity`) and quarantines the would-be repository.
    ///
    /// Round 6f (class T, review RA S1-1, H3-D124; restated by W1): the destination no longer exists while git runs (git
    /// clones into the app's staging folder), so the hook's `mv` finds nothing and its link is planted at the name. The
    /// move into place never replaces an entry: it meets the link, moves nothing, removes the staged clone, and throws M31
    /// (after the call), quarantining the would-be repository. The agent's link is left as it is, the victim stays
    /// empty, nothing appears beside it (round 6e: the clone stayed at `copy.moved`), and the staging folder is empty.
    ///
    /// Round 6g (class T, review RA, RA6f-1; H3-D124 revised): the destination's name is reserved by the app's empty
    /// placeholder before git runs, so the hook's `mv` now moves THAT folder to `copy.moved` and its link takes the name.
    /// The plain rename onto a link fails (`ENOTDIR`): M31 after the call, nothing moved, the staged clone removed. What
    /// the agent renamed is the app's own placeholder: it stays at `copy.moved` (it is no longer at the name the app
    /// holds, so the app does not remove it), EMPTY: no part of the clone is beside the link.
    @Test func cloneDestinationSwappedForALinkLeavesTheVictimEmpty() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        let victim = f.scratch + "/victim dest"
        for path in [parent, victim] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let destination = parent + "/copy"
        let counter = f.scratch + "/count-dest"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "clone", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: destination, toPath: parent + "/copy.moved")
            try? FileManager.default.createSymbolicLink(atPath: destination, withDestinationPath: victim)
        }
        do {
            _ = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                    try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
                }
            }
            Issue.record("expected M31: a link holds the destination's name")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim).isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination) == victim)
        // Round 6g (class T): `copy.moved` is the placeholder the hook renamed (so it exists: the name was reserved while
        // git ran); it holds nothing of the clone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent + "/copy.moved").isEmpty,
                "a clone was left beside the link")
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
    }

    /// An honest clone into a name with a space and non-ASCII; and a failed clone leaves no destination behind (the
    /// app's own empty folder is removed again, as git removes a destination it made).
    @Test func cloneRunsIntoTheAppsOwnFolderAndAFailedOneLeavesNothing() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clone parent é"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let result = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await f.scope { try await f.runner.run(["clone", "-q", source, "a copy ü"], in: parent) }
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(FileManager.default.fileExists(atPath: parent + "/a copy ü/README.md"))
        #expect(try PlumbingGit.plain(["config", "remote.origin.url"], in: parent + "/a copy ü") == source)

        let failed = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await f.scope { try await f.runner.run(["clone", "-q", f.scratch + "/no such repo", "gone"], in: parent) }
        }
        #expect(!failed.ok)
        #expect(!FileManager.default.fileExists(atPath: parent + "/gone"))
    }

    // MARK: worktree add

    /// `<project>/.nucleic` is swapped for a link to a victim once the worktree code holds the base and the new folder,
    /// before git runs. The held call refuses (the path no longer names the held folder), the half-made worktree is
    /// undone through descriptors, and nothing reaches the victim. Before this round `git worktree add <absolute path>`
    /// made the folder and checked the branch out in the victim (review C-5).
    ///
    /// Integration round 5a (supervisor batch 2, P-2 (1)): the test that pins the CHECK: refused before any spawn (no
    /// `worktree add` reaches git). The victim also holds an empty folder of the held folder's name, so that a start by
    /// path would have somewhere to land; it stays empty.
    @Test func worktreeBaseSwappedAfterTheFolderCheckChangesNothingOutside() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let victim = f.scratch + "/victim wt"
        try FileManager.default.createDirectory(atPath: victim + "/worktrees/chat-one", withIntermediateDirectories: true)
        let nucleic = f.repo + "/.nucleic"
        let swap: @Sendable (String) -> Void = { _ in
            guard !FileManager.default.fileExists(atPath: nucleic + ".moved") else { return }
            try? FileManager.default.moveItem(atPath: nucleic, toPath: nucleic + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: nucleic, withDestinationPath: victim)
        }
        let manager = GitWorktreeManager(git: f.runner)
        await #expect(throws: (any Error).self) {
            try await WorktreeFolders.TestHooks.$afterFolderCheck.withValue(swap) {
                _ = try await f.scope {
                    try await manager.create(for: .generate(), in: f.project(), base: "main", slug: "chat one")
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/worktrees") == ["chat-one"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/worktrees/chat-one").isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: nucleic + ".moved/worktrees")) ?? []).isEmpty)
        #expect(!(try PlumbingGit.plain(["worktree", "list", "--porcelain"], in: f.repo)).contains("chat-one"))
        // Refused before any spawn: git was never started for `worktree add`.
        let calls = (try? String(contentsOfFile: f.bin + "/calls.log", encoding: .utf8)) ?? ""
        #expect(!calls.contains("worktree add"), "\(calls)")
    }

    /// The same swap at the runner's last check before `worktree add` itself (git about to start in the held new folder).
    /// git registers the worktree and writes its `.git` in the held folder only. The checkout that follows is refused,
    /// because the path leads elsewhere now. The half-made worktree is undone through descriptors, and the victim stays
    /// empty.
    ///
    /// Integration round 5a (supervisor batch 2, P-2 (2)): the victim also holds an empty folder of the held folder's
    /// name. Started BY PATH, git would run in it (measured: with the victim holding no such folder the start by path
    /// only failed to `chdir`, and this test passed without the descriptor); it must stay empty, and nothing else may
    /// appear in the victim.
    @Test func worktreeBaseSwappedRightBeforeGitStartsChangesNothingOutside() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let victim = f.scratch + "/victim wt2"
        try FileManager.default.createDirectory(atPath: victim + "/worktrees/chat-two", withIntermediateDirectories: true)
        let nucleic = f.repo + "/.nucleic"
        let counter = f.scratch + "/count-wt"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "worktree", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: nucleic, toPath: nucleic + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: nucleic, withDestinationPath: victim)
        }
        let manager = GitWorktreeManager(git: f.runner)
        await #expect(throws: (any Error).self) {
            try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                _ = try await f.scope {
                    try await manager.create(for: .generate(), in: f.project(), base: "main", slug: "chat two")
                }
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/worktrees") == ["chat-two"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/worktrees/chat-two").isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: nucleic + ".moved/worktrees")) ?? []).isEmpty)
        #expect(!(try PlumbingGit.plain(["worktree", "list", "--porcelain"], in: f.repo)).contains("chat-two"))
    }

    /// Honest: a worktree is created below a project whose path holds a space and non-ASCII names (checked out, clean,
    /// on its new branch), then discarded (folder and registration gone).
    @Test func worktreeCreateAndDiscardInAProjectWithSpacesAndNonASCII() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let manager = GitWorktreeManager(git: f.runner)
        let project = f.project()
        let wt = try await f.scope {
            try await manager.create(for: .generate(), in: project, base: "main", slug: "honest one")
        }
        #expect(FileManager.default.fileExists(atPath: wt.path + "/README.md"))
        #expect(try PlumbingGit.plain(["status", "--porcelain"], in: wt.path).isEmpty)
        #expect(try PlumbingGit.plain(["rev-parse", "--abbrev-ref", "HEAD"], in: wt.path) == wt.branch)
        try await f.scope { try await manager.discard(wt, in: project, force: true) }
        #expect(!FileManager.default.fileExists(atPath: wt.path))
        #expect(!(try PlumbingGit.plain(["worktree", "list", "--porcelain"], in: f.repo)).contains(wt.path))
    }

    /// Honest: a worktree base configured OUTSIDE the project (its own root: the user's path) works the same way.
    @Test func worktreeBaseOutsideTheProjectWorks() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let outside = f.scratch + "/outside base é"
        let manager = GitWorktreeManager(git: f.runner)
        let project = f.project(worktreeBase: outside)
        let wt = try await f.scope {
            try await manager.create(for: .generate(), in: project, base: "main", slug: "outside")
        }
        #expect(wt.path.hasPrefix(outside + "/"))
        #expect(FileManager.default.fileExists(atPath: wt.path + "/README.md"))
        #expect(try PlumbingGit.plain(["status", "--porcelain"], in: wt.path).isEmpty)
        try await f.scope { try await manager.discard(wt, in: project, force: true) }
        #expect(!FileManager.default.fileExists(atPath: wt.path))
    }

    // MARK: worktree removal

    /// `<project>/.nucleic` is swapped for a link to a victim holding a folder of the same name (with a copy of the real
    /// `.git` pointer and a file of the user's) once the removal holds the worktree's folder. Measured: `git worktree
    /// remove --force` deleted the victim's folder here. The removal goes through the held descriptors.
    /// - The registration is found by the identity of the folder its back-link names. After the swap that path leads
    ///   into the victim, so no registration matches, and the removal answers git's "is not a working tree" and removes
    ///   nothing.
    /// - Had it matched, only the REAL folder would go.
    /// Either way the victim keeps every file.
    @Test func worktreeRemovalWithTheBaseSwappedLeavesTheVictimAlone() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let manager = GitWorktreeManager(git: f.runner)
        let wt = try await f.scope {
            try await manager.create(for: .generate(), in: f.project(), base: "main", slug: "to remove")
        }
        let name = (wt.path as NSString).lastPathComponent
        let victim = f.scratch + "/victim rm"
        try FileManager.default.createDirectory(atPath: victim + "/worktrees/" + name, withIntermediateDirectories: true)
        try "keep\n".write(toFile: victim + "/worktrees/" + name + "/keep.txt", atomically: true, encoding: .utf8)
        try FileManager.default.copyItem(atPath: wt.path + "/.git", toPath: victim + "/worktrees/" + name + "/.git")
        let nucleic = f.repo + "/.nucleic"
        let swap: @Sendable (String) -> Void = { _ in
            guard !FileManager.default.fileExists(atPath: nucleic + ".moved") else { return }
            try? FileManager.default.moveItem(atPath: nucleic, toPath: nucleic + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: nucleic, withDestinationPath: victim)
        }
        let result = try await WorktreeFolders.TestHooks.$afterFolderCheck.withValue(swap) {
            try await f.scope { try await WorktreeFolders.removeWorktree(git: f.runner, root: f.repo, path: wt.path) }
        }
        #expect(FileManager.default.fileExists(atPath: victim + "/worktrees/" + name + "/keep.txt"))
        #expect(FileManager.default.fileExists(atPath: victim + "/worktrees/" + name + "/.git"))
        if result.ok {
            #expect(!FileManager.default.fileExists(atPath: nucleic + ".moved/worktrees/" + name))
        } else {
            #expect(FileManager.default.fileExists(atPath: nucleic + ".moved/worktrees/" + name + "/README.md"))
        }
    }

    /// Honest: `WorktreeFolders.removeWorktree` removes a worktree's folder and its registration through descriptors,
    /// refuses a locked one as git does, and drops only the registration of one whose folder is gone.
    @Test func worktreeRemovalByDescriptorsIsGitsRemoval() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let manager = GitWorktreeManager(git: f.runner)
        let project = f.project()
        let first = try await f.scope {
            try await manager.create(for: .generate(), in: project, base: "main", slug: "first é")
        }
        let second = try await f.scope {
            try await manager.create(for: .generate(), in: project, base: "main", slug: "second")
        }
        let third = try await f.scope {
            try await manager.create(for: .generate(), in: project, base: "main", slug: "third")
        }
        // Locked: refused, nothing removed.
        // Integration round 5a (finding A, class T; supervisor: an honest limit, pinned here): git records a worktree made
        // by descriptor in the spelling `getcwd` returns, the folder's STORED spelling. A name Foundation created is
        // stored decomposed on macOS; while `core.precomposeunicode` is on (git's default for a repository it inits on
        // macOS) git precomposes a path argument, typed or as recorded, so the user's own `git worktree lock <path>`
        // answers "is not a working tree" for such a worktree. Commands run inside it, and `worktree lock .` there, work.
        let storedSpellingDiffers = Array(PlumbingGit.canonical(second.path).utf8) != Array(second.path.utf8)
        do {
            try PlumbingGit.plain(["worktree", "lock", second.path], in: f.repo)
            #expect(!storedSpellingDiffers, "the worktree was found by a path spelled otherwise than it is stored")
        } catch {
            #expect(storedSpellingDiffers && "\(error)".contains("is not a working tree"), "\(error)")
            try PlumbingGit.plain(["worktree", "lock", "."], in: second.path)
        }
        let locked = try await f.scope {
            try await WorktreeFolders.removeWorktree(git: f.runner, root: f.repo, path: second.path)
        }
        #expect(!locked.ok && locked.stderr.contains("locked"))
        #expect(FileManager.default.fileExists(atPath: second.path + "/README.md"))
        // Plain: folder and registration gone.
        let removed = try await f.scope {
            try await WorktreeFolders.removeWorktree(git: f.runner, root: f.repo, path: first.path)
        }
        #expect(removed.ok, "\(removed.stderr)")
        #expect(!FileManager.default.fileExists(atPath: first.path))
        // Folder already gone: only its own registration is dropped.
        try FileManager.default.removeItem(atPath: third.path)
        let pruned = try await f.scope {
            try await WorktreeFolders.removeWorktree(git: f.runner, root: f.repo, path: third.path)
        }
        #expect(pruned.ok, "\(pruned.stderr)")
        let listing = try PlumbingGit.plain(["worktree", "list", "--porcelain"], in: f.repo)
        #expect(!listing.contains(first.path) && !listing.contains(third.path) && listing.contains(second.path))
    }

    /// The removal of a worktree folder that is itself a link refuses (M29) and removes nothing behind it.
    @Test func worktreeFolderThatIsALinkIsNotRemoved() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let base = f.repo + "/.nucleic/worktrees"
        let victim = f.scratch + "/victim link"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        try "keep\n".write(toFile: victim + "/keep.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: base + "/linked", withDestinationPath: victim)
        await #expect(throws: HostGitRefusal.linkedFolder(.worktree)) {
            _ = try await f.scope {
                try await WorktreeFolders.removeWorktree(git: f.runner, root: f.repo, path: base + "/linked")
            }
        }
        #expect(FileManager.default.fileExists(atPath: victim + "/keep.txt"))
    }

    // MARK: the entry for a held folder

    /// `run(_:inHeld:…)` refuses a pair whose path no longer names the held folder (renamed, another folder at the path),
    /// and a `.heldFolder` call whose location's work tree is another folder; nothing is spawned in either case.
    @Test func heldEntryRefusesAPairThatDoesNotMatch() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        try f.makeProject()
        let sub = f.repo + "/sub dir"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let held = try HostGitHeldDirectory.open(walking: sub)
        // Integration round 5a (class F): inside an agent root the resolver takes no ancestor's `.git` (fix round 3, rule
        // (e)), so a call held at `sub dir` has no location: a read answers git's own "not a git repository" (128) and
        // nothing is spawned; the work-tree rule is never reached there.
        let spawnChecks = f.scratch + "/spawn-checks"
        let inRoot = try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue({ _ in _ = nextCall(spawnChecks) }) {
            try await f.scope { try await f.runner.run(["status", "--porcelain"], inHeld: held, workTree: .heldFolder) }
        }
        #expect(inRoot.status == 128)
        #expect(!FileManager.default.fileExists(atPath: spawnChecks), "a spawn was prepared for a call with no location")
        // The `.heldFolder` rule itself: with the repository outside every root git's discovery takes the ancestor, so the
        // location's work tree is the repository while the held folder is `sub dir`: refused.
        let outside = HostGitTrustSnapshot(
            recordedCommonDirectories: [f.repo + "/.git"], agentWritableRoots: [], exemptCommonDirectories: [])
        await #expect(throws: HostGitRefusal.self) {
            _ = try await NucleicPaths.$testDataRoot.withValue(f.dataRoot) {
                try await HostGitTrust.$override.withValue(outside) {
                    try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                        try await f.runner.run(["status", "--porcelain"], inHeld: held, workTree: .heldFolder)
                    }
                }
            }
        }
        try FileManager.default.moveItem(atPath: sub, toPath: sub + ".moved")
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        do {
            _ = try await f.scope { try await f.runner.run(["status"], inHeld: held, workTree: .heldFolder) }
            Issue.record("expected pointerMismatch")
        } catch let refusal as HostGitRefusal {
            guard case .location(.pointerMismatch, _) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
    }
}

// MARK: - Fixture

/// The number of the call (1, 2, …) for this counter file; a file, so a `@Sendable` hook needs no shared state.
private func nextCall(_ counter: String) -> Int {
    let url = URL(fileURLWithPath: counter)
    let calls = ((try? Data(contentsOf: url))?.count ?? 0) + 1
    try? Data(repeating: 0x2E, count: calls).write(to: url)
    return calls
}

/// A throwaway agent root with (optionally) one project repository, a data root, and a stand-in `git` that answers
/// `git version` and runs the real git for everything else. Used from one test task only.
private final class EFDFixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let realGit: String
    let repo: String

    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = PlumbingGit.canonical(base)
        agent = scratch + "/agent root é"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        repo = agent + "/proj ü x"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = EFDFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            printf '%s\\n' "$*" >> '\(bin)/calls.log'
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// The project repository at `repo` (one commit on `main`), by plain git.
    func makeProject() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: repo)
        try PlumbingGit.plain(["config", "user.name", "Held Test"], in: repo)
        try PlumbingGit.plain(["config", "user.email", "held@test.invalid"], in: repo)
        try PlumbingGit.plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# held\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try PlumbingGit.plain(["add", "README.md"], in: repo)
        try PlumbingGit.plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// A repository outside the agent root to clone from (plain git).
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try PlumbingGit.plain(["add", "README.md"], in: source)
        try PlumbingGit.plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    func project(worktreeBase: String? = nil) -> Project {
        Project(name: "held", rootPath: repo, defaultBranch: "main", worktreeBase: worktreeBase)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [repo + "/.git"], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return PlumbingGit.canonical(candidate) }
        }
        return nil
    }
}
#endif
