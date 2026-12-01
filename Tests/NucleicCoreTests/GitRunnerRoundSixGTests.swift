// Round 6g (writer W1): the runner's answers to review RA of round 6f, and its parts of decisions a1 and RB6f-3/-8.
// - RA6f-1 (H3-D124 revised): a staged clone reserves its destination's name with an empty placeholder before git runs;
//   the finished clone replaces it by one plain rename (only an EMPTY folder is replaced).
// - RA6f-2 (H3-D147): `HostGitDescriptorFiles.removeTree(named:in:expected:)` checks the OPENED top folder, removes by
//   descriptor only, and never enters or removes anything on another device.
// - RA6f-3: only "something is at the name" errors of the move are M31; any other is a plain failure.
// - RA6f-4: the staging sweep at launch (`GitRunner.sweepStagingAtLaunch`).
// - RA6f-5: a kill at a caller's own shorter bound stays `GitError.timedOut`.
// - RA6f-7 d: the in-place (other-volume) init with a plant throws M31.
// - RB6f-3: `read-tree -mu` is a work-tree write for the partial-clone gate.
// - Decision a1: every probe runs `git --no-pager`.
// Every test has its own data root (bound with `NucleicPaths.$testDataRoot`), agent root and staging folder below a
// throwaway scratch folder; nothing touches the real home or the real data root. A recording stand-in git answers
// `git version`, logs its working directory and arguments, runs an optional action, then the real git. POSIX only.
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

@Suite("Round 6g: the hardened runner", .serialized)
struct GitRunnerRoundSixGTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: RA6f-1, the destination's name reserved before git runs

    /// Two set-ups pick the same destination name. A's clone is held (its stand-in clones in the staging folder, then
    /// waits for a release file); B starts once A's git has cloned. A's placeholder holds `copy` meanwhile, so B is
    /// refused before its git runs (`pointerMismatch`, no record, no quarantine), and A's clone ends at `copy`, intact
    /// and not quarantined. Without the placeholder (round 6f) `copy` does not exist while A runs: B stages and lands at
    /// `copy` first, and A's move then fails on B's clone: M31 and the quarantine of `copy/.git`, which the caller's
    /// removal of a set-up leftover turned into the loss of B's (or A's) clone.
    /// Round 6h (review X, X-T1): A's stand-in no longer sleeps a fixed 3 s; it waits (bounded at 20 s) for a release
    /// file the test creates only AFTER B's call returned, so B always runs while A's git is still running, however
    /// slowly B is refused under load. (With the 3 s sleep, a slow B let A land first and B was refused by the rule's
    /// `lstat` of A's clone, so the test passed with the placeholder reverted.)
    /// Revert (proof): GitRunner.swift `prepareHardened`, the placeholder `makeChild` removed (destination nil again).
    @Test(.timeLimit(.minutes(2))) func twoClonesIntoOneNameKeepTheFirst() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        let lock = f.scratch + "/first-clone"
        let started = f.scratch + "/first-cloned"
        let release = f.scratch + "/release"
        try f.setAction(
            "clone",
            "if mkdir '\(lock)' 2>/dev/null; then '\(f.realGit)' \"$@\" >/dev/null 2>&1; s=$?; touch '\(started)'; "
                + "i=0; while [ ! -f '\(release)' ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i+1)); done; exit $s; fi")
        // Whatever path the test takes, A's stand-in is let go (it would end at its own 20 s bound otherwise).
        defer { FileManager.default.createFile(atPath: release, contents: nil) }

        let first = Task {
            try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
        }
        var cloned = false
        for _ in 0..<200 where !cloned {
            cloned = FileManager.default.fileExists(atPath: started)
            if !cloned { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        guard cloned else {
            FileManager.default.createFile(atPath: release, contents: nil)
            let outcome = await first.result
            Issue.record("the first clone's git never ran: \(outcome)")
            return
        }
        // While A's git runs, its placeholder (empty) holds the name.
        #expect((try? FileManager.default.contentsOfDirectory(atPath: destination)) == [], "no placeholder at the name")

        do {
            let second = try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            Issue.record("the second clone was not refused (status \(second.status))")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
        } catch {
            Issue.record("the second clone failed otherwise: \(error)")
        }
        // B's call has returned while A's git still waits: only now is A let go.
        #expect(!FileManager.default.fileExists(atPath: destination + "/.git"), "A landed before B was refused")
        FileManager.default.createFile(atPath: release, contents: nil)

        switch await first.result {
        case .success(let result):
            #expect(result.ok, "\(result.stderr)")
        case .failure(let error):
            Issue.record("the first clone failed: \(error)")
        }
        #expect(f.calls(verb: "clone").count == 1, "the second clone's git ran")
        #expect(FileManager.default.fileExists(atPath: destination + "/README.md"))
        #expect(try f.plain(["config", "remote.origin.url"], in: destination) == source)
        #expect(!HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
        #expect(f.stagingEntries().isEmpty)
    }

    /// An empty folder of the agent's own swapped in for the placeholder right before the move is replaced by the clone:
    /// nothing of anyone's is lost (the plain rename replaces only an EMPTY folder), and the clone is at the destination.
    /// Pin of H3-D124 revised (the reason a plain rename was chosen over remove-then-exclusive-rename).
    @Test func anEmptyFolderSwappedForThePlaceholderIsReplaced() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        let swap: @Sendable (String) -> Void = { finalPath in
            guard finalPath == destination else { return }
            _ = rmdir(destination)
            _ = mkdir(destination, 0o755)
        }
        let result = try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(swap) {
            try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(FileManager.default.fileExists(atPath: destination + "/README.md"))
        #expect(f.stagingEntries().isEmpty)
    }

    /// The move the staged clone uses: one plain `renameat` that takes a missing name or replaces an EMPTY folder, and
    /// fails, moving nothing, onto a folder that holds anything (`ENOTEMPTY` or `EEXIST`), a file or a link (`ENOTDIR`).
    /// Pin of `HostGitDescriptorFiles.renameReplacingEmptyDirectory` (6b-M6 confirms the same with the Mac's kernel).
    @Test func theMoveReplacesOnlyAnEmptyFolder() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/moves"
        let other = f.scratch + "/other-empty"
        for folder in [base + "/empty", base + "/full", other] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "kept\n".write(toFile: base + "/full/kept.txt", atomically: true, encoding: .utf8)
        try "a file\n".write(toFile: base + "/file", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: other)
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }

        func freshSource() throws {
            try FileManager.default.createDirectory(atPath: base + "/src", withIntermediateDirectories: true)
            try "moved\n".write(toFile: base + "/src/moved.txt", atomically: true, encoding: .utf8)
        }
        func code(_ target: String) -> Int32? {
            do {
                try HostGitDescriptorFiles.renameReplacingEmptyDirectory(
                    named: "src", in: directory, to: target, in: directory)
                return nil
            } catch let failure as SessionFileOpen.Failure {
                return failure.code
            } catch {
                return EIO
            }
        }

        try freshSource()
        #expect(code("empty") == nil)
        #expect(FileManager.default.fileExists(atPath: base + "/empty/moved.txt"))

        try freshSource()
        let full = code("full")
        #expect(full == ENOTEMPTY || full == EEXIST, "onto a filled folder: \(String(describing: full))")
        #expect(try FileManager.default.contentsOfDirectory(atPath: base + "/full") == ["kept.txt"])

        #expect(code("file") == ENOTDIR)
        #expect(try String(contentsOfFile: base + "/file", encoding: .utf8) == "a file\n")

        #expect(code("link") == ENOTDIR)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: base + "/link") == other)
        #expect(try FileManager.default.contentsOfDirectory(atPath: other).isEmpty)

        #expect(FileManager.default.fileExists(atPath: base + "/src/moved.txt"), "a failed move moved something")
        #expect(code("missing") == nil)
        #expect(FileManager.default.fileExists(atPath: base + "/missing/moved.txt"))

        // Round 6h (review X, X6g-4; H3-D164; Mac fact MF-5): an EMPTY target of mode 0500, as the staged clone's
        // placeholder now is. Either the kernel replaces it at once, or it refuses with `EACCES`/`EPERM` and replaces it
        // once the target is 0700 (the retry `finishStagedClone` makes). Pin: both answers end with the folder moved.
        try FileManager.default.createDirectory(atPath: base + "/locked", withIntermediateDirectories: false)
        #expect(chmod(base + "/locked", 0o500) == 0)
        try freshSource()
        let locked = code("locked")
        if let locked {
            #expect(locked == EACCES || locked == EPERM, "onto an empty 0500 folder: \(locked)")
            #expect(chmod(base + "/locked", 0o700) == 0)
            #expect(code("locked") == nil, "the retry at 0700 did not replace the folder")
        }
        #expect(FileManager.default.fileExists(atPath: base + "/locked/moved.txt"))
    }

    // MARK: RA6f-2, removal by descriptor

    /// Right after the opened top folder passed its identity check (DEBUG `testAfterTopCheck`), the folder is renamed
    /// away and a victim folder holding a file is put at its name. The removal goes on through the descriptor it holds:
    /// the original's content is removed (it is empty at its new name), the victim and its file stay, and the call throws
    /// (the last `unlinkat` meets a folder that is not empty). Before round 6g the top was re-read BY NAME after the check,
    /// so the victim's file and the victim were removed.
    /// Revert (proof): HostGitDescriptorFiles.swift `removeTree(named:in:expected:)`, the open-then-compare and
    /// `removeContents` replaced by `fstatat` + `DescriptorCalls.removeTree(name, …)` (round 6f's body).
    @Test func aRemovalNeverFollowsASwapAfterItsCheck() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let tree = base + "/tree"
        try FileManager.default.createDirectory(atPath: tree + "/sub", withIntermediateDirectories: true)
        try "old\n".write(toFile: tree + "/sub/file", atomically: true, encoding: .utf8)
        try "old\n".write(toFile: tree + "/top.txt", atomically: true, encoding: .utf8)
        let expected = try #require(G6Fixture.identity(tree))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let swap: @Sendable (String) -> Void = { name in
            guard name == "tree" else { return }
            try? FileManager.default.moveItem(atPath: tree, toPath: base + "/tree.away")
            try? FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: false)
            try? "the victim's\n".write(toFile: tree + "/victim.txt", atomically: true, encoding: .utf8)
        }
        var threw = false
        do {
            _ = try HostGitDescriptorFiles.$testAfterTopCheck.withValue(swap) {
                try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected)
            }
        } catch {
            threw = true
        }
        #expect(threw, "the removal reported success with a victim at the name")
        #expect(try String(contentsOfFile: tree + "/victim.txt", encoding: .utf8) == "the victim's\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree) == ["victim.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: base + "/tree.away").isEmpty)
    }

    /// The top is checked on its opened descriptor: another folder at the name (`ESTALE`), a link to a folder
    /// (`ENOTDIR`, the link and its target untouched) and a missing name (false) remove nothing. Pin.
    @Test func aRemovalChecksTheOpenedTopFolder() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let target = f.scratch + "/link-target"
        for folder in [base + "/one", base + "/two", target] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "two\n".write(toFile: base + "/two/file", atomically: true, encoding: .utf8)
        try "target\n".write(toFile: target + "/file", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: target)
        let one = try #require(G6Fixture.identity(base + "/one"))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        func code(_ name: String) -> Int32? {
            do {
                _ = try HostGitDescriptorFiles.removeTree(named: name, in: directory, expected: one)
                return nil
            } catch let failure as SessionFileOpen.Failure {
                return failure.code
            } catch {
                return EIO
            }
        }
        #expect(code("two") == ESTALE)
        #expect(FileManager.default.fileExists(atPath: base + "/two/file"))
        #expect(code("link") == ENOTDIR)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: base + "/link") == target)
        #expect(FileManager.default.fileExists(atPath: target + "/file"))
        #expect(try HostGitDescriptorFiles.removeTree(named: "missing", in: directory, expected: one) == false)
        #expect(try HostGitDescriptorFiles.removeTree(named: "one", in: directory, expected: one))
        #expect(!FileManager.default.fileExists(atPath: base + "/one"))
    }

    /// One folder below the top stands in for a mount point (DEBUG `testDeviceOverride`; a real mount needs privileges,
    /// so the real `st_dev` comparison is Mac item 6b-M7). It and its file stay, everything else goes, the folders above
    /// it stay, and the call throws `EXDEV`; the same for `removeTree(named:in:)`. Before round 6g the walk entered
    /// every folder and removed what a volume mounted inside the tree held (round 6f's S5-5 note).
    /// Revert (proof): HostGitDescriptorFiles.swift `DescriptorCalls.removeTree`, the line
    /// `if let device, isOnAnotherDevice(name, info: info, top: device) { return true }` removed.
    @Test func aRemovalStopsAtADeviceBoundary() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        for tree in ["tree", "plain"] {
            for folder in ["a/deeper", "mount/inner", "z"] {
                try FileManager.default.createDirectory(
                    atPath: base + "/\(tree)/\(folder)", withIntermediateDirectories: true)
            }
            try "a\n".write(toFile: base + "/\(tree)/a/deeper/file", atomically: true, encoding: .utf8)
            try "the volume's\n".write(toFile: base + "/\(tree)/mount/inner/file", atomically: true, encoding: .utf8)
            try "z\n".write(toFile: base + "/\(tree)/z/file", atomically: true, encoding: .utf8)
        }
        let expected = try #require(G6Fixture.identity(base + "/tree"))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let mountPoint: @Sendable (String) -> Bool = { $0 == "mount" }
        func code(_ body: () throws -> Void) -> Int32? {
            do {
                try HostGitDescriptorFiles.$testDeviceOverride.withValue(mountPoint) { try body() }
                return nil
            } catch let failure as SessionFileOpen.Failure {
                return failure.code
            } catch {
                return EIO
            }
        }

        let checked = code { _ = try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected) }
        #expect(checked == EXDEV)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base + "/tree") == ["mount"])
        #expect(try String(contentsOfFile: base + "/tree/mount/inner/file", encoding: .utf8) == "the volume's\n")

        let plain = code { try HostGitDescriptorFiles.removeTree(named: "plain", in: directory) }
        #expect(plain == EXDEV)
        #expect(try FileManager.default.contentsOfDirectory(atPath: base + "/plain") == ["mount"])
        #expect(try String(contentsOfFile: base + "/plain/mount/inner/file", encoding: .utf8) == "the volume's\n")
    }

    // MARK: RA6f-3, the move's errno classes

    /// Right before the move (DEBUG `beforeSetupMove`) the held parent is made read-only (0555), so the rename fails with
    /// `EACCES`, which says nothing about the name: the call is a plain failure (`GitError.commandFailed`, status 128,
    /// W0's `setupMoveFailedStderr`, LOG2 `code=staging`), with no record, no quarantine and no M31; the staged clone is
    /// removed. (Integration 6b: the hook removes the empty placeholder before it locks the parent; see there.) As the superuser
    /// the mode stops nothing (known issue).
    /// Revert (proof): GitRunner.swift `movePlainFailure`, `return nil` first (every move error M31 again).
    @Test func aMoveFailingForAnotherReasonIsAPlainFailure() async throws {
        if geteuid() == 0 {
            await withKnownIssue("root writes into a mode 0555 folder") { try await moveFailsForAnotherReason() }
        } else {
            try await moveFailsForAnotherReason()
        }
    }

    private func moveFailsForAnotherReason() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        // Integration 6b (class T): on Darwin (APFS, measured) a folder renamed onto an existing EMPTY folder succeeds even
        // in a parent of mode 0555; only a NEW name is refused there (`EACCES`). So the empty placeholder is removed
        // first, then the parent made read-only: the move to the now-new name fails with `EACCES`, which says nothing
        // about the name being taken.
        let lockParent: @Sendable (String) -> Void = { finalPath in
            guard finalPath == destination else { return }
            _ = rmdir(destination)
            _ = chmod(parent, 0o555)
        }
        let capture = HostGitLogCapture()
        var thrown: Error?
        do {
            let result = try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(lockParent) {
                try await f.scope(capture: capture) { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
            Issue.record("expected a plain failure, the call returned status \(result.status)")
        } catch {
            thrown = error
        }
        _ = chmod(parent, 0o755)
        if case .commandFailed(let command, let status, let stderr)? = thrown as? GitError {
            #expect(command == "git clone")
            #expect(status == 128)
            #expect(stderr == HostGitRefusal.setupMoveFailedStderr(verb: .clone, code: EACCES)
                || stderr == HostGitRefusal.setupMoveFailedStderr(verb: .clone, code: EPERM), "\(stderr)")
        } else {
            Issue.record("expected GitError.commandFailed, got \(String(describing: thrown))")
        }
        #expect(capture.lines.contains { $0.line.contains("reason=staging") })
        #expect(!capture.notices.contains { $0.kind == .setupReplaced })
        #expect(!HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
        #expect(!FileManager.default.fileExists(atPath: destination + "/.git"))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: destination)) ?? []).isEmpty)
        #expect(f.stagingEntries().isEmpty)
    }

    // MARK: RA6f-4, the staging sweep at launch

    /// A call folder of a process that no longer runs (`<pid>-x`, a pid no process has) is removed by the launch sweep,
    /// with what it holds; this process's own folder stays; the staging folder is private afterwards. Only the test's
    /// own data root is swept.
    /// Revert (proof): GitRunner.swift `sweepStagingAtLaunch(trust:)`, the body emptied.
    @Test func theLaunchSweepRemovesADeadProcessFolder() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let dead = f.stagingPath + "/2147483000-x"
        let own = f.stagingPath + "/\(getpid())-own"
        for folder in [dead + "/inner", own] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "left by a crash\n".write(toFile: dead + "/inner/file", atomically: true, encoding: .utf8)
        NucleicPaths.$testDataRoot.withValue(f.dataRoot) {
            GitRunner.sweepStagingAtLaunch(trust: f.trust())
        }
        #expect(f.stagingEntries() == ["\(getpid())-own"])
        var info = stat()
        #expect(stat(f.stagingPath, &info) == 0 && (info.st_mode & 0o077) == 0, "the staging folder is not private")
    }

    /// Integration 6b (supervisor, item (a)): the launch sweep never creates anything. Over a data root with no
    /// `host-git` child (a machine that never staged a set-up) it leaves the root without one; the root is passed
    /// explicitly, as launch recovery passes the root it captured before detaching the sweep.
    /// Revert (proof): `sweepStagingAtLaunch` opening with `creating: true` (the set-ups' path) again.
    @Test func aSweepNeverCreatesTheStagingFolder() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        GitRunner.sweepStagingAtLaunch(trust: f.trust(), dataRoot: f.dataRoot)
        var info = stat()
        #expect(lstat(f.dataRoot.path + "/host-git", &info) != 0, "the sweep made a host-git folder")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: f.dataRoot.path)) ?? ["?"]).isEmpty)
    }

    /// The folder of ANOTHER process that still runs (a `sleep 30` this test started, standing in for another copy of
    /// the app sharing the data root) is kept by the sweep; a dead process's folder beside it goes. Pin.
    @Test func aLiveOtherProcessFolderIsKept() throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            sleeper.terminate()
            sleeper.waitUntilExit()
        }
        let live = "\(sleeper.processIdentifier)-other-copy"
        for name in [live, "2147483000-dead"] {
            try FileManager.default.createDirectory(atPath: f.stagingPath + "/" + name, withIntermediateDirectories: true)
        }
        try "in use\n".write(toFile: f.stagingPath + "/" + live + "/file", atomically: true, encoding: .utf8)
        NucleicPaths.$testDataRoot.withValue(f.dataRoot) {
            GitRunner.sweepStagingAtLaunch(trust: f.trust())
        }
        #expect(f.stagingEntries() == [live])
        #expect(FileManager.default.fileExists(atPath: f.stagingPath + "/" + live + "/file"))
    }

    /// A data root inside an agent-writable root: a staged set-up is refused before git runs (`dataRootExposed`), and the
    /// launch sweep does not touch a staging folder there (its stale folder stays). Pin of `HostGitSetupStaging.root`.
    @Test func aStagedSetUpRefusesADataRootInsideARoot() async throws {
        let f = try G6Fixture(dataRootInsideAgent: true)
        defer { f.cleanup() }
        let folder = f.agent + "/fresh"
        let stale = f.stagingPath + "/2147483000-stale"
        for path in [folder, stale] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        do {
            let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            Issue.record("expected dataRootExposed, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            guard case .profileUnavailable(.dataRootExposed, _) = refusal else {
                Issue.record("expected dataRootExposed, got \(refusal)")
                return
            }
        }
        #expect(f.calls(verb: "init").isEmpty, "git ran")
        #expect(!FileManager.default.fileExists(atPath: folder + "/.git"))
        NucleicPaths.$testDataRoot.withValue(f.dataRoot) {
            GitRunner.sweepStagingAtLaunch(trust: f.trust())
        }
        #expect(FileManager.default.fileExists(atPath: stale))
    }

    /// A staging folder that group and others may enter and write (0757 here) is narrowed to 0700 before a staged set-up
    /// uses it; the set-up then works. Pin.
    @Test func aStagingRootOpenToOthersIsNarrowed() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.stagingPath, withIntermediateDirectories: true)
        #expect(chmod(f.stagingPath, 0o757) == 0)
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        #expect(result.ok, "\(result.stderr)")
        var info = stat()
        #expect(stat(f.stagingPath, &info) == 0 && (info.st_mode & 0o777) == 0o700, "the staging folder was not narrowed")
        #expect(FileManager.default.fileExists(atPath: folder + "/.git/HEAD"))
    }

    // MARK: RA6f-5, whose bound killed the read

    /// An inert read inside the root whose stand-in never answers, with the CALLER's bound (1 s) shorter than the read
    /// cap (3 s here): the kill is the caller's, so the call throws `GitError.timedOut`, not `readTimedOut` (M38 would
    /// blame the repository for the caller's own bound). Round 6f mapped every kill to the refusal.
    /// Revert (proof): GitRunner.swift `HostGitUnprofiledRead.capped(_:)`, the body `true`.
    @Test func aCallersShorterBoundStaysATimeout() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("rev-parse", "sleep 20")
        let capture = HostGitLogCapture()
        let started = Date()
        do {
            let result = try await GitRunner.HostGitTestHooks.$unprofiledReadTimeout.withValue(3) {
                try await f.scope(trust: f.trust(recorded: [f.common]), capture: capture) {
                    try await f.runner.run(["rev-parse", "--is-inside-work-tree"], in: f.repo, timeout: 1)
                }
            }
            Issue.record("expected the caller's time-out, the call returned status \(result.status)")
        } catch let error as GitError {
            guard case .timedOut = error else {
                Issue.record("expected GitError.timedOut, got \(error)")
                return
            }
        } catch {
            Issue.record("expected GitError.timedOut, got \(error)")
        }
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(!capture.notices.contains { $0.detail == "read-timed-out" })
    }

    // MARK: RA6f-7 d, the in-place init

    /// The staging folder counts as on another device (DEBUG `sameDeviceOverride`), so the `init` runs in place, in the
    /// held folder; right before git starts (the LAST check, `afterSetupCheck`) a `.git` holding a `commondir` is planted
    /// there. The after-call check records it (LOG3 `what=commondir`, the quarantine), and the call now throws M31 after
    /// the call, as the staged init does; round 6f recorded and returned git's result.
    /// Revert (proof): GitRunner.swift `finishNoLocationAfterCall`, `.initialise` arm, the added
    /// `throw Self.recordSetupReplaced(target, afterCall: true)` removed.
    @Test func anInPlaceInitWithAPlantThrows() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        let folder = f.agent + "/fresh"
        let elsewhere = f.scratch + "/elsewhere"
        for path in [folder, elsewhere] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let checks = G6Counter()
        let plant: @Sendable (String) -> Void = { verb in
            // `run` checks twice before it spawns; the plant goes in at the second (the last).
            guard verb == "init", checks.next() == 2 else { return }
            try? FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: false)
            try? (elsewhere + "\n").write(toFile: folder + "/.git/commondir", atomically: false, encoding: .utf8)
        }
        let capture = HostGitLogCapture()
        do {
            let result = try await GitRunner.HostGitTestHooks.$sameDeviceOverride.withValue(false) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(plant) {
                    try await f.scope(capture: capture) { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
                }
            }
            Issue.record("expected M31 after the call, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.initialise, _, false) = refusal else {
                Issue.record("expected M31 after the call, got \(refusal)")
                return
            }
        }
        #expect(capture.lines.contains { $0.line == "hostgit.setup.inplace verb=init reason=other-volume" })
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=init what=commondir") })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")))
    }

    // MARK: RB6f-3, the partial-clone gate's `read-tree` rule

    /// In a partial clone whose fetch cannot match plain git's (a local promisor URL), `read-tree -mu HEAD` writes the
    /// work tree from objects, so it is refused up front (M13) as `read-tree -u -m` is; git never runs. Round 6f's rule
    /// (`contains("-u")`) let the cluster through.
    /// Revert (proof): GitRunner.swift `HostGitArgs.writesWorkTreeFromObjects`, `read-tree` arm back to
    /// `before.contains("-u")`.
    @Test func aClusteredReadTreeUpdateIsAPartialCloneWrite() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        for (key, value) in [
            ("core.repositoryformatversion", "1"), ("extensions.partialclone", "origin"),
            ("remote.origin.promisor", "true"), ("remote.origin.url", f.scratch + "/nowhere.git"),
        ] {
            try f.plain(["config", key, value], in: f.repo)
        }
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        for args in [["read-tree", "-mu", "HEAD"], ["read-tree", "-um", "HEAD"], ["read-tree", "-u", "-m", "HEAD"]] {
            do {
                let result = try await f.scope(trust: f.trust(recorded: [f.common])) { try await f.runner.run(args, in: f.repo) }
                Issue.record("\(args): expected M13, the call returned status \(result.status)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .partialCloneWrite(repositoryHash: hash), "\(args)")
            }
        }
        #expect(f.calls(verb: "read-tree").isEmpty, "read-tree ran")
    }

    // MARK: Decision a1, the probe's `--no-pager`

    /// The runner's probe (`inertProbe`) starts git with `--no-pager` before the verb, for every form, so git never asks
    /// for the pager setting (which it reads with the repository's includes). The request the hardening sees keeps the
    /// verb first. Revert (proof): GitRunner.swift `makeProbe`, `["--no-pager"]` removed from the command.
    @Test func aProbeNeverReadsThePagerSetting() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let forms: [[String]] = [
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--list"],
            ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"],
            ["config", "--no-includes", "--show-scope", "--show-origin", "-z", "--get-regexp", "^user\\."],
        ]
        try await f.scope(trust: f.trust(recorded: [f.common])) {
            let probe = await f.runner.inertProbe(trust: f.trust(recorded: [f.common]))
            for form in forms {
                _ = try await probe(form, f.repo)
            }
        }
        let logged = f.calls(verb: "config")
        #expect(logged.count == forms.count, "\(logged)")
        for call in logged {
            if let pager = call.firstIndex(of: "--no-pager"), let verb = call.firstIndex(of: "config") {
                #expect(pager < verb, "\(call)")
            } else {
                Issue.record("a probe ran without `--no-pager` before its verb: \(call)")
            }
        }
    }

    /// The repository's config includes a named pipe (inside the root). The global listing the probe now runs in the
    /// work tree answers at once with `--no-pager` (DEBUG probe bound 5 s; it would wait on the pipe until then without
    /// it, git reading the pager setting with the repository's includes). Real git; 6b-M1 confirms the same by hand.
    @Test func aGlobalListingInARepositoryWithAFifoIncludeAnswersAtOnce() async throws {
        let f = try G6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let fifo = f.scratch + "/include-pipe"
        try f.plain(["config", "include.path", fifo], in: f.repo)
        #expect(mkfifo(fifo, 0o600) == 0)
        let started = Date()
        do {
            try await GitRunner.HostGitTestHooks.$probeTimeout.withValue(5) {
                try await f.scope(trust: f.trust(recorded: [f.common])) {
                    let probe = await f.runner.inertProbe(trust: f.trust(recorded: [f.common]))
                    _ = try await probe(
                        ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"], f.repo)
                }
            }
        } catch {
            Issue.record("the global listing failed: \(error)")
        }
        #expect(Date().timeIntervalSince(started) < 4, "the listing waited on the pipe")
    }
}

// MARK: - Fixture

/// Counts calls from any task.
private final class G6Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

/// A throwaway agent root, a data root (whose staging folder the tests look at; inside the agent root for the one test
/// that asks), and a stand-in `git` that answers `git version`, logs `<pwd -P>` and its arguments for every other call,
/// runs an optional action, then the real git. Immutable, so a test can hand it to a task.
private final class G6Fixture: Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }
    /// The staging folder in the file system's spelling (the scratch folder is already resolved).
    var stagingPath: String { dataRoot.path + "/host-git/staging" }

    init(dataRootInsideAgent: Bool = false) throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6g-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = G6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: (dataRootInsideAgent ? agent : scratch) + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = G6Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust(recorded: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The logged calls whose verb (the first argument after the global options) is `verb`, with all their arguments.
    func calls(verb: String) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { args in
            var index = 0
            while index < args.count {
                guard args[index].utf8.first == 0x2D else { return args[index] == verb }
                index += withValue.contains(args[index]) ? 2 : 1
            }
            return false
        }
    }

    /// The names in the staging folder (none when it does not exist).
    func stagingEntries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []).sorted()
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    /// `repo` inside the agent root, with one commit on `main` (plain git).
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try plain(["config", "user.name", "Runner Test"], in: repo)
        try plain(["config", "user.email", "runner@test.invalid"], in: repo)
        try plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: repo)
        try plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Device and inode of `path` (`lstat`); nil when it cannot be taken.
    static func identity(_ path: String) -> SessionFileOpen.Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}
#endif
