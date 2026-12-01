// Part K0 of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.14 and 5.3 K0): staging through a
// checked copy of the index. Real git in a throwaway repository under a fresh temporary directory. The first suite calls
// `HostGitStaging.withCheckedIndex` directly, with real git run through `Process` in its body and probe, a temporary
// data root and an injected trust snapshot: it reaches parts A, B and C (written) and R6 (the descriptor files and
// `HostGitProfile.repositoryKey`). The second suite goes through `GitWorktreeManager`, so it also reaches the app's
// runner, which part D rewires later. The file uses links and renames, so it is POSIX only.
#if !os(Windows)
import Foundation
import HydrangeaCore
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

// MARK: - Suite 1: the procedure (needs R6)

@Suite("Host git staging through a checked index copy (part K0; needs R6)")
struct HostGitStagingTests {
    @Test func writesCopyBackAndLogsStaged() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        try stagingWrite("new.txt", "new\n", in: fixture.repo)
        let capture = HostGitLogCapture()
        let repo = fixture.repo
        let copyPath = try await HostGitNotices.$testCapture.withValue(capture) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (indexPath, beforeCommit) -> String in
                let env = ["GIT_INDEX_FILE": indexPath]
                try stagingGit(["add", "-A"], in: repo, env: env)
                try beforeCommit()
                try stagingGit(["commit", "-q", "-m", "staged"], in: repo, env: env)
                return indexPath
            }
        }
        // The real index now holds what the commit recorded; nothing is left staged, locked or copied.
        #expect(try stagingGit(["ls-files"], in: repo).contains("new.txt"))
        #expect(try stagingGit(["status", "--porcelain"], in: repo).isEmpty)
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(!exists(copyPath))
        #expect(copyPath.hasPrefix(fixture.copyDirectory + "/"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.copyDirectory).isEmpty)
        // `entries=` counts the index as checked before the add (README.md only).
        let staged = capture.lines.filter { $0.line.hasPrefix("hostgit.index.staged repo=\(fixture.hash) entries=1 ") }
        #expect(staged.count == 1)
        #expect(staged.first?.level == "info")
    }

    /// The written-back index keeps the permission bits git gave the real one (`core.sharedRepository=group`: 0664), not
    /// the lock file's creation mode (0666 under the umask, 0644 here). Protects the `fchmod` of the lock's descriptor in
    /// `HostGitDescriptorFiles.commitLock` (integration round 4a, N4; round 6b's first write-back finding).
    @Test func writtenBackIndexKeepsTheModeOfTheIndexItReplaces() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let index = repo + "/.git/index"
        func mode() -> Int? {
            ((try? FileManager.default.attributesOfItem(atPath: index))?[.posixPermissions] as? NSNumber)?.intValue
        }
        for bits in [0o664, 0o600] {
            try FileManager.default.setAttributes([.posixPermissions: bits], ofItemAtPath: index)
            try stagingWrite("mode-\(bits).txt", "\(bits)\n", in: repo)
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (indexPath, _) -> Void in
                try stagingGit(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": indexPath])
            }
            #expect(try stagingGit(["ls-files"], in: repo).contains("mode-\(bits).txt"))
            #expect(mode() == bits, "index mode after the write-back: \(String(describing: mode().map { String($0, radix: 8) }))")
        }
    }

    @Test func indexLockHeldDuringStaging() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        try stagingWrite("new.txt", "new\n", in: fixture.repo)
        let repo = fixture.repo
        let seen = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (indexPath, _) -> LockObservation in
                // The agent's honest git cannot write the real index while the app stages.
                let honest = try stagingRun(["add", "-A"], in: repo)
                return LockObservation(
                    lockHeld: exists(repo + "/.git/index.lock"),
                    copyExists: exists(indexPath),
                    honestAddStatus: honest.status,
                    honestAddMentionsLock: honest.errors.contains("index.lock"))
            }
        }
        #expect(seen.lockHeld)
        #expect(seen.copyExists)
        #expect(seen.honestAddStatus != 0)
        #expect(seen.honestAddMentionsLock)
        #expect(!exists(repo + "/.git/index.lock"))
    }

    @Test func existingIndexLockFailsLikeGit() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let lock = repo + "/.git/index.lock"
        try Data("someone else's".utf8).write(to: URL(fileURLWithPath: lock))
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitIndexRefusal.locked) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (_, _) -> Void in
                    Issue.record("the body ran without the lock")
                }
            }
        }
        // Someone else's lock is left alone, as git leaves it.
        #expect(try String(contentsOfFile: lock, encoding: .utf8) == "someone else's")
        #expect(capture.lines.contains {
            $0.level == "notice" && $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=locked"
        })
        #expect(capture.notices.isEmpty)
    }

    @Test func failedCommitLeavesIndexUntouched() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let before = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        try stagingWrite("new.txt", "new\n", in: repo)
        await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await #expect(throws: StagingTestFailure.self) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (indexPath, _) -> Void in
                    try stagingGit(["add", "-A"], in: repo, env: ["GIT_INDEX_FILE": indexPath])
                    throw StagingTestFailure()
                }
            }
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")) == before)
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.copyDirectory).isEmpty)
    }

    @Test func workTreeSwapBetweenAddAndCommitSkipsCommit() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let moved = fixture.scratch + "/moved"
        let elsewhere = fixture.scratch + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        let head = try stagingGit(["rev-parse", "HEAD"], in: repo)
        try stagingWrite("new.txt", "new\n", in: repo)
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitRefusal.quarantined(repositoryHash: fixture.hash)) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (indexPath, beforeCommit) -> Void in
                    let env = ["GIT_INDEX_FILE": indexPath]
                    try stagingGit(["add", "-A"], in: repo, env: env)
                    // The injected step between the two: the work tree renamed, and a link put in its place.
                    try FileManager.default.moveItem(atPath: repo, toPath: moved)
                    try FileManager.default.createSymbolicLink(atPath: repo, withDestinationPath: elsewhere)
                    try beforeCommit()
                    Issue.record("beforeCommit let the commit run")
                    try stagingGit(["commit", "-q", "-m", "after the swap"], in: moved, env: env)
                }
            }
        }
        #expect(try stagingGit(["rev-parse", "HEAD"], in: moved) == head)
        #expect(!exists(moved + "/.git/index.lock"))
        #expect(HostGitQuarantine.contains(repositoryHash: fixture.key))
        #expect(capture.lines.contains {
            $0.level == "error"
                && $0.line == "hostgit.location.changed repo=\(fixture.hash) verb=commit what=worktree-identity"
        })
        #expect(capture.lines.contains {
            $0.level == "fault" && $0.line == "hostgit.quarantine repo=\(fixture.hash) cause=location"
        })
        #expect(capture.notices.contains { $0.kind == .identityChanged && $0.commonDirectory == fixture.commonDirectory })
        // Never the 16-digit key in a line.
        #expect(!capture.lines.contains { $0.line.contains(fixture.key) })
    }

    @Test func copyDirectoryInsideAgentRootRefused() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let agentRoot = fixture.scratch + "/agent"
        try FileManager.default.createDirectory(atPath: agentRoot, withIntermediateDirectories: true)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [canonicalPath(agentRoot)], exemptCommonDirectories: [])
        let repo = fixture.repo
        let dataRoot = URL(fileURLWithPath: agentRoot + "/data", isDirectory: true)
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitIndexRefusal.dataRootExposed) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: trust, dataRoot: dataRoot, probe: stagingProbe
                ) { (_, _) -> Void in
                    Issue.record("the body ran with the copy inside an agent-writable root")
                }
            }
        }
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(capture.lines.contains { $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=data-root" })
    }

    @Test func indexWriteNeverFollowsALinkedGitDirectory() async throws {
        for linkedWorktree in [false, true] {
            let fixture = try StagingFixture()
            defer { fixture.remove() }
            let decoy = fixture.scratch + "/decoy"
            try FileManager.default.createDirectory(atPath: decoy, withIntermediateDirectories: true)
            try Data("DECOY".utf8).write(to: URL(fileURLWithPath: decoy + "/index"))

            let workTree: String
            let gitDirectory: String
            if linkedWorktree {
                workTree = fixture.scratch + "/wt"
                try stagingGit(["worktree", "add", "-q", "-b", "wt", workTree], in: fixture.repo)
                gitDirectory = fixture.repo + "/.git/worktrees/wt"
            } else {
                workTree = fixture.repo
                gitDirectory = fixture.repo + "/.git"
            }
            let moved = gitDirectory + "-moved"
            // The probe runs after the location was resolved and before GIT_DIR is opened (it drives the build of the
            // profile `S`): at its first call the git directory is renamed and replaced by a link to the decoy; every
            // call then runs real git.
            let once = StagingOnce()
            let swappingProbe: @Sendable ([String], String) async throws -> String = { arguments, directory in
                if once.claim() {
                    try FileManager.default.moveItem(atPath: gitDirectory, toPath: moved)
                    try FileManager.default.createSymbolicLink(atPath: gitDirectory, withDestinationPath: decoy)
                }
                return try stagingRun(arguments, in: directory).raw
            }
            await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                await #expect(throws: HostGitRefusal.self) {
                    try await HostGitStaging.withCheckedIndex(
                        workTree: workTree, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: swappingProbe
                    ) { (_, _) -> Void in
                        Issue.record("the body ran through a linked git directory")
                    }
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: decoy) == ["index"])
            #expect(try String(contentsOfFile: decoy + "/index", encoding: .utf8) == "DECOY")
            #expect(!exists(moved + "/index.lock"))
        }
    }

    // MARK: Fix 1 of review 4 (SF2, MF1's second index) and the identity contract (M1 of review 2)

    /// The identity contract: the work tree swapped for a link to itself (moved, then linked back) after `resolve`
    /// accepted it and before the wrapper takes the baseline identity. `identity(of:)` returns nil for it, and nil is a
    /// change: quarantine, LOG3 `what=shape`, LOG6 and M5's notice; the body never runs. The swap happens in the probe's
    /// first call after the user-program snapshot (`--get-regexp`), which is the builder's first git read: after the
    /// builder took its own identity, and before the wrapper takes the baseline.
    @Test func identityNilBeforeTheBaselineIsAChange() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let workTree = fixture.scratch + "/wt"
        try stagingGit(["worktree", "add", "-q", "-b", "wt", workTree], in: fixture.repo)
        let moved = fixture.scratch + "/wt-moved"
        try stagingWrite("new.txt", "new\n", in: workTree)
        let admin = fixture.repo + "/.git/worktrees/wt"
        let once = StagingOnce()
        let swappingProbe: @Sendable ([String], String) async throws -> String = { arguments, directory in
            if !arguments.contains("--get-regexp"), once.claim() {
                try FileManager.default.moveItem(atPath: workTree, toPath: moved)
                try FileManager.default.createSymbolicLink(atPath: workTree, withDestinationPath: moved)
            }
            return try stagingRun(arguments, in: directory).raw
        }
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitRefusal.quarantined(repositoryHash: fixture.hash)) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: workTree, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: swappingProbe
                ) { (_, _) -> Void in
                    Issue.record("the body ran with a work tree swapped before the baseline identity")
                }
            }
        }
        #expect(once.claimed)
        #expect(HostGitQuarantine.contains(repositoryHash: fixture.key))
        #expect(capture.lines.contains {
            $0.level == "error" && $0.line == "hostgit.location.changed repo=\(fixture.hash) verb=commit what=shape"
        })
        #expect(capture.lines.contains {
            $0.level == "fault" && $0.line == "hostgit.quarantine repo=\(fixture.hash) cause=location"
        })
        #expect(capture.notices.contains { $0.kind == .identityChanged && $0.commonDirectory == fixture.commonDirectory })
        #expect(!exists(admin + "/index.lock"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.copyDirectory).isEmpty)
    }

    /// SF2: the parser's object format comes from the profile `S` (what git reads for the body's calls), never from the
    /// repository-config probe the wrapper used to run. A probe that answers `sha256` to `rev-parse
    /// --show-object-format` for this SHA-1 repository changes nothing: the index is checked as SHA-1 and staged.
    @Test func objectFormatComesFromTheProfile() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        try stagingWrite("new.txt", "new\n", in: fixture.repo)
        let lyingProbe: @Sendable ([String], String) async throws -> String = { arguments, directory in
            if arguments == ["rev-parse", "--show-object-format"] { return "sha256\n" }
            return try stagingRun(arguments, in: directory).raw
        }
        let repo = fixture.repo
        try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: lyingProbe
            ) { (indexPath, beforeCommit) -> Void in
                let env = ["GIT_INDEX_FILE": indexPath]
                try stagingGit(["add", "-A"], in: repo, env: env)
                try beforeCommit()
                try stagingGit(["commit", "-q", "-m", "staged"], in: repo, env: env)
            }
        }
        #expect(try stagingGit(["ls-files"], in: repo).contains("new.txt"))
        #expect(try stagingGit(["status", "--porcelain"], in: repo).isEmpty)
        #expect(!HostGitQuarantine.contains(repositoryHash: fixture.key))
    }

    /// SF2: `<S>/config` naming another object format when `beforeCommit` runs (the runner refreshed `S` from a config
    /// the agent flipped) is handled as a changed location: quarantine, LOG3 `what=object-format`, LOG6 and M5's notice,
    /// and no commit. The flip is written into `S` directly here, as the runner's refresh would carry it.
    @Test func objectFormatChangedBeforeCommitQuarantines() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let head = try stagingGit(["rev-parse", "HEAD"], in: repo)
        try stagingWrite("new.txt", "new\n", in: repo)
        let profileConfig = HostGitProfile.profileDirectory(
            commonDirectory: fixture.commonDirectory, adminDirectoryName: nil, dataRoot: fixture.dataRoot) + "/config"
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitRefusal.quarantined(repositoryHash: fixture.hash)) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (indexPath, beforeCommit) -> Void in
                    let env = ["GIT_INDEX_FILE": indexPath]
                    try stagingGit(["add", "-A"], in: repo, env: env)
                    let text = try String(contentsOfFile: profileConfig, encoding: .utf8)
                    let versionZero = "\trepositoryformatversion = \"0\"\n"
                    try #require(text.contains(versionZero))
                    let flipped = text.replacingOccurrences(of: versionZero, with: "\trepositoryformatversion = \"1\"\n")
                        + "[extensions]\n\tobjectformat = \"sha256\"\n"
                    try Data(flipped.utf8).write(to: URL(fileURLWithPath: profileConfig))
                    try beforeCommit()
                    Issue.record("beforeCommit let the commit run after the object format changed")
                    try stagingGit(["commit", "-q", "-m", "after the flip"], in: repo, env: env)
                }
            }
        }
        #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) == head)
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(HostGitQuarantine.contains(repositoryHash: fixture.key))
        #expect(capture.lines.contains {
            $0.level == "error" && $0.line == "hostgit.location.changed repo=\(fixture.hash) verb=commit what=object-format"
        })
        #expect(capture.lines.contains {
            $0.level == "fault" && $0.line == "hostgit.quarantine repo=\(fixture.hash) cause=location"
        })
        #expect(capture.notices.contains { $0.kind == .identityChanged && $0.commonDirectory == fixture.commonDirectory })
    }

    /// MF1 and N5: the body's second index `<copy>.only`, a `.lock` beside either file, and git's `<copy>.stash.<pid>`
    /// with its `.lock` (which a killed `stash push` leaves) are removed with the copy, after a body that returns and
    /// after one that throws. Protects `removeCopy`'s removal of every `<copy>.` name (the stash names are new).
    @Test func secondIndexRemovedWithTheCopy() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        for throwing in [false, true] {
            let leftovers: @Sendable (String) throws -> Void = { indexPath in
                for name in [indexPath + ".only", indexPath + ".only.lock", indexPath + ".lock",
                             indexPath + ".stash.4242", indexPath + ".stash.4242.lock"] {
                    try Data("left by the body".utf8).write(to: URL(fileURLWithPath: name))
                }
            }
            await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                do {
                    try await HostGitStaging.withCheckedIndex(
                        workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                    ) { (indexPath, _) -> Void in
                        try leftovers(indexPath)
                        if throwing { throw StagingTestFailure() }
                    }
                    #expect(!throwing)
                } catch {
                    #expect(throwing && error is StagingTestFailure)
                }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.copyDirectory).isEmpty, "\(throwing)")
            #expect(!exists(repo + "/.git/index.lock"))
        }
    }

    // MARK: Fix 2 of the fourth delta review (SB, N4, N5) and the work-tree guard (walk-boundary note)

    /// SB, test 3 of the delta review: git itself rewrites `<S>/config` during the body (as a config-writing call in the
    /// same `S` does), in its own unquoted form, which the strict parser cannot read. `beforeCommit` refuses this commit
    /// with `format` (M10) and does not quarantine: no LOG3, no LOG6, no M5, and the next call works. Protects the
    /// `case .none` of `beforeCommit`'s format switch (before the fix, nil counted as a changed format and quarantined).
    @Test func gitsOwnProfileWriteRefusesWithoutQuarantine() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let head = try stagingGit(["rev-parse", "HEAD"], in: repo)
        try stagingWrite("new.txt", "new\n", in: repo)
        let profileConfig = HostGitProfile.profileDirectory(
            commonDirectory: fixture.commonDirectory, adminDirectoryName: nil, dataRoot: fixture.dataRoot) + "/config"
        let capture = HostGitLogCapture()
        let thrown: (any Error)? = await HostGitNotices.$testCapture.withValue(capture) { () async -> (any Error)? in
            do {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (indexPath, beforeCommit) -> Void in
                    let env = ["GIT_INDEX_FILE": indexPath]
                    try stagingGit(["add", "-A"], in: repo, env: env)
                    // git's writer: a new key appended unquoted, an existing one rewritten in place, unquoted.
                    try stagingGit(["config", "--file", profileConfig, "branch.x.remote", "origin"], in: repo)
                    try stagingGit(["config", "--file", profileConfig, "core.repositoryformatversion", "0"], in: repo)
                    let text = try String(contentsOfFile: profileConfig, encoding: .utf8)
                    try #require(text.contains("\tremote = origin\n"))
                    try beforeCommit()
                    try stagingGit(["commit", "-q", "-m", "after git's write"], in: repo, env: env)
                }
                return nil
            } catch {
                return error
            }
        }
        // Never a quarantine. With today's strict parser the commit is refused with `format` (M10); a parser that reads
        // git's own forms would let it run, which is just as right.
        #expect(!HostGitQuarantine.contains(repositoryHash: fixture.key))
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.location.changed") })
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.quarantine") })
        #expect(!capture.notices.contains { $0.kind == .identityChanged })
        #expect(!exists(repo + "/.git/index.lock"))
        if let thrown {
            #expect(thrown as? HostGitIndexRefusal == .format, "\(thrown)")
            #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) == head)
            #expect(capture.lines.contains { $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=format" })
            #expect(capture.notices.contains { $0.kind == .indexRefused && $0.commonDirectory == fixture.commonDirectory })
        } else {
            #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) != head)
        }
    }

    /// The work-tree guard (walk-boundary note, optional extra): a linked worktree inside the main checkout lost its
    /// `.git` file, so resolving from it walks up to the checkout above. The wrapper refuses with
    /// `.location(.pointerMismatch)` and never runs the body on the other repository's index. Protects the `checkWorkTree`
    /// comparison after step 1 (before it, the body staged the main checkout's index).
    @Test func workTreeWithoutItsOwnGitIsRefused() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let workTree = repo + "/wt"
        try stagingGit(["worktree", "add", "-q", "-b", "wt", workTree], in: repo)
        try FileManager.default.removeItem(atPath: workTree + "/.git")
        let before = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await #expect(throws: HostGitRefusal.location(.pointerMismatch, repositoryHash: fixture.hash)) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: workTree, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (_, _) -> Void in
                    Issue.record("the body ran on the checkout above the work tree")
                }
            }
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")) == before)
        #expect(!exists(repo + "/.git/index.lock"))
        // The same call on the checkout itself still runs.
        let ran = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (_, _) -> Bool in true }
        }
        #expect(ran)
    }

    /// N5: the start of a call sweeps the copy folder. A copy, its `.only` and its `.stash.<pid>` left by an earlier call
    /// a day and more ago are removed; a young leftover and a name of another shape stay. A call running in this process
    /// keeps its files whatever their age: here the outer call's copy is aged two days, and a call on a second repository
    /// (same data root) starts inside the outer body. Protects `sweepOrphans` (its age bound and its shape test) and the
    /// registration of running copies (`StagingCopies`).
    @Test func orphansOfEarlierCallsAreSwept() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let second = fixture.scratch + "/second"
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        try stagingGit(["init", "-q", "-b", "main"], in: second)
        try stagingWrite("x.txt", "x\n", in: second)
        try stagingGit(["add", "-A"], in: second)
        try stagingGit(["-c", "user.name=K0", "-c", "user.email=k0@nucleic.invalid", "commit", "-q", "-m", "x"], in: second)
        try FileManager.default.createDirectory(
            atPath: fixture.dataRoot.path + "/host-git/index", withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let folder = fixture.copyDirectory
        let twoDaysAgo = Date(timeIntervalSinceNow: -2 * 24 * 60 * 60)
        let old = UUID().uuidString
        let young = UUID().uuidString
        let stale = [old, old + ".only", old + ".stash.77", old + ".stash.77.lock"]
        for name in stale + [young, "notes.txt"] {
            try Data("left".utf8).write(to: URL(fileURLWithPath: folder + "/" + name))
        }
        for name in stale + ["notes.txt"] {
            try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: folder + "/" + name)
        }
        let trust = fixture.trust
        let dataRoot = fixture.dataRoot
        let survived = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: trust, dataRoot: dataRoot, probe: stagingProbe
            ) { (indexPath, _) -> Bool in
                try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: indexPath)
                try await HostGitStaging.withCheckedIndex(
                    workTree: second, trust: trust, dataRoot: dataRoot, probe: stagingProbe
                ) { (_, _) -> Void in }
                return exists(indexPath)
            }
        }
        #expect(survived)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder))
        #expect(left == [young, "notes.txt"])
    }

    /// N4: a submodule entry the checked index did not have, whose `.git` is a real directory (an agent's own clone in
    /// the work tree), is committed as before. No-regression case of `gitlinkIsInside` (passes without the fix too).
    @Test func embeddedCloneIsCommittedAsBefore() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let clone = repo + "/emb"
        try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: true)
        try stagingGit(["init", "-q"], in: clone)
        try stagingGit(["-c", "user.name=E", "-c", "user.email=e@nucleic.invalid", "commit", "-q", "--allow-empty",
                        "-m", "e"], in: clone)
        try await commitThroughCopy(fixture)
        #expect(try stagingGit(["ls-tree", "HEAD", "emb"], in: repo).hasPrefix("160000 commit "))
    }

    /// N4: a directory whose `.git` file points at a repository outside the work tree and the common directory (its head
    /// commit id is what `add` records) refuses the commit with `entry-name` (M10); nothing is committed and the real
    /// index is unchanged. Protects `newGitlinkRefusal` in `beforeCommit` (before it, the outside head was committed).
    @Test func gitlinkPointingOutsideIsRefused() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        try stagingGit(["init", "-q", "--separate-git-dir", fixture.scratch + "/outside-git", repo + "/sub"], in: fixture.scratch)
        try stagingGit(["-c", "user.name=O", "-c", "user.email=o@nucleic.invalid", "commit", "-q", "--allow-empty",
                        "-m", "outside"], in: repo + "/sub")
        try #require(try String(contentsOfFile: repo + "/sub/.git", encoding: .utf8).hasPrefix("gitdir: "))
        try await expectGitlinkRefused(fixture)
    }

    /// N4: a pointer into the common directory (`<C>/modules/<name>`, where `git submodule add` puts a submodule's git
    /// directory) is allowed. Protects the common-directory branch of `gitlinkIsInside` (without it, an honest
    /// submodule refuses).
    @Test func gitlinkPointingIntoTheCommonDirectoryIsAllowed() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        try FileManager.default.createDirectory(atPath: repo + "/.git/modules", withIntermediateDirectories: true)
        try stagingGit(["init", "-q", "--separate-git-dir", repo + "/.git/modules/m", repo + "/m"], in: fixture.scratch)
        try stagingGit(["-c", "user.name=M", "-c", "user.email=m@nucleic.invalid", "commit", "-q", "--allow-empty",
                        "-m", "m"], in: repo + "/m")
        try await commitThroughCopy(fixture)
        #expect(try stagingGit(["ls-tree", "HEAD", "m"], in: repo).hasPrefix("160000 commit "))
    }

    /// N4: `.git` as a link (here to an outside repository's git directory, which git follows to record its head) is
    /// refused, whatever it points at. Protects the `O_NOFOLLOW`/`fstatat` look of `gitlinkIsInside`.
    @Test func gitlinkThroughALinkedDotGitIsRefused() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let outside = fixture.scratch + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try stagingGit(["init", "-q"], in: outside)
        try stagingGit(["-c", "user.name=O", "-c", "user.email=o@nucleic.invalid", "commit", "-q", "--allow-empty",
                        "-m", "outside"], in: outside)
        try FileManager.default.createDirectory(atPath: repo + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: repo + "/sub/.git", withDestinationPath: outside + "/.git")
        try await expectGitlinkRefused(fixture)
    }

    /// `add -A`, `beforeCommit` and `commit` on the copy, as finalize does; the body must run to its end.
    private func commitThroughCopy(_ fixture: StagingFixture) async throws {
        let repo = fixture.repo
        try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (indexPath, beforeCommit) -> Void in
                let env = ["GIT_INDEX_FILE": indexPath]
                try stagingGit(["add", "-A"], in: repo, env: env)
                try beforeCommit()
                try stagingGit(["commit", "-q", "-m", "with a submodule entry"], in: repo, env: env)
            }
        }
        #expect(try stagingGit(["status", "--porcelain"], in: repo).isEmpty)
    }

    /// The same body, refused at `beforeCommit` with `entry-name`: HEAD and the real index unchanged, no quarantine.
    private func expectGitlinkRefused(_ fixture: StagingFixture) async throws {
        let repo = fixture.repo
        let head = try stagingGit(["rev-parse", "HEAD"], in: repo)
        let before = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        let capture = HostGitLogCapture()
        await HostGitNotices.$testCapture.withValue(capture) {
            await #expect(throws: HostGitIndexRefusal.entryName) {
                try await HostGitStaging.withCheckedIndex(
                    workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
                ) { (indexPath, beforeCommit) -> Void in
                    let env = ["GIT_INDEX_FILE": indexPath]
                    try stagingGit(["add", "-A"], in: repo, env: env)
                    try #require(try stagingGit(["ls-files", "-s", "sub"], in: repo, env: env).hasPrefix("160000 "))
                    try beforeCommit()
                    Issue.record("beforeCommit let a submodule entry pointing outside be committed")
                    try stagingGit(["commit", "-q", "-m", "outside head"], in: repo, env: env)
                }
            }
        }
        #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) == head)
        #expect(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")) == before)
        #expect(!HostGitQuarantine.contains(repositoryHash: fixture.key))
        #expect(capture.lines.contains { $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=entry-name" })
    }
}

// MARK: - Suite 2: through GitWorktreeManager (needs D)

@Suite("Host git staging through GitWorktreeManager (part K0; needs R6 and D)")
struct HostGitStagingManagerTests {
    @Test func outsideEntryNeverHashed() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        // A file outside the work tree, reachable from it as `../secret/id_key`.
        let secret = fixture.scratch + "/secret/id_key"
        try stagingWrite("secret/id_key", "OUTSIDE-MARKER-1\n", in: fixture.scratch)
        let blob = try stagingGit(["hash-object", secret], in: repo)

        // The second critic's fixture: a placeholder of the same length, renamed in the index file, trailer fixed.
        let placeholder = "aaaaaaaaaaaaaaaa"
        try stagingWrite(placeholder, "placeholder\n", in: repo)
        try stagingGit(["add", placeholder], in: repo)
        let indexURL = URL(fileURLWithPath: repo + "/.git/index")
        var bytes = [UInt8](try Data(contentsOf: indexURL))
        let needle = Array(placeholder.utf8)
        let start = try #require((0...(bytes.count - needle.count)).first {
            bytes[$0..<($0 + needle.count)].elementsEqual(needle)
        })
        bytes.replaceSubrange(start..<(start + needle.count), with: Array("../secret/id_key".utf8))
        let body = Array(bytes.dropLast(20))
        bytes = body + Array(Insecure.SHA1.hash(data: body))
        try Data(bytes).write(to: indexURL)
        let before = try Data(contentsOf: indexURL)

        let manager = GitWorktreeManager()
        let baseSHA = try stagingGit(["rev-parse", "HEAD"], in: repo)
        let worktree = NucleicCore.Worktree(
            sessionID: SessionID(rawValue: "k0-outside"), path: repo, branch: "main", baseSHA: baseSHA,
            createdAt: Date())
        let capture = HostGitLogCapture()
        await HostGitTrust.$override.withValue(fixture.trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await #expect(throws: HostGitIndexRefusal.entryName) {
                    try await manager.finalizeForShip(worktree, against: "main", message: "ship")
                }
            }
        }
        // The outside file's content is in no object, nothing was committed, and the real index is unchanged.
        #expect(try stagingRun(["cat-file", "-e", blob], in: repo).status != 0)
        #expect(try Data(contentsOf: indexURL) == before)
        #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) == worktree.baseSHA)
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(capture.notices.contains { $0.kind == .indexRefused && $0.commonDirectory == fixture.commonDirectory })
        #expect(capture.lines.contains {
            $0.level == "notice" && $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=entry-name"
        })
        #expect(!capture.lines.contains { $0.line.contains("secret") })
    }

    /// Review 4's test 13 (test 10 of the fourth delta review): the same planted `../secret/id_key` entry, through
    /// `finalize(.auto)`, the turn-end commit, rather than `finalizeForShip`. The index is refused with `entry-name`, the
    /// outside file is in no object, nothing is committed and the real index is unchanged. Protects finalize's use of
    /// the checked copy (part K0 in `finalize`).
    @Test func outsideEntryNeverHashedByFinalize() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        let secret = fixture.scratch + "/secret/id_key"
        try stagingWrite("secret/id_key", "OUTSIDE-MARKER-13\n", in: fixture.scratch)
        let blob = try stagingGit(["hash-object", secret], in: repo)
        let placeholder = "aaaaaaaaaaaaaaaa"
        try stagingWrite(placeholder, "placeholder\n", in: repo)
        try stagingGit(["add", placeholder], in: repo)
        let indexURL = URL(fileURLWithPath: repo + "/.git/index")
        var bytes = [UInt8](try Data(contentsOf: indexURL))
        let needle = Array(placeholder.utf8)
        let start = try #require((0...(bytes.count - needle.count)).first {
            bytes[$0..<($0 + needle.count)].elementsEqual(needle)
        })
        bytes.replaceSubrange(start..<(start + needle.count), with: Array("../secret/id_key".utf8))
        let body = Array(bytes.dropLast(20))
        bytes = body + Array(Insecure.SHA1.hash(data: body))
        try Data(bytes).write(to: indexURL)
        let before = try Data(contentsOf: indexURL)
        try stagingWrite("turn.txt", "the turn's own work\n", in: repo)

        let manager = GitWorktreeManager()
        let baseSHA = try stagingGit(["rev-parse", "HEAD"], in: repo)
        let worktree = NucleicCore.Worktree(
            sessionID: SessionID(rawValue: "k0-outside-finalize"), path: repo, branch: "main", baseSHA: baseSHA,
            createdAt: Date())
        let capture = HostGitLogCapture()
        await HostGitTrust.$override.withValue(fixture.trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await #expect(throws: HostGitIndexRefusal.entryName) {
                    try await manager.finalize(worktree, commit: .auto(message: "turn"))
                }
            }
        }
        #expect(try stagingRun(["cat-file", "-e", blob], in: repo).status != 0)
        #expect(try Data(contentsOf: indexURL) == before)
        #expect(try stagingGit(["rev-parse", "HEAD"], in: repo) == baseSHA)
        #expect(!exists(repo + "/.git/index.lock"))
        #expect(capture.lines.contains {
            $0.level == "notice" && $0.line == "hostgit.index.refused repo=\(fixture.hash) reason=entry-name"
        })
    }

    @Test func finalizeThroughCopyMatchesPlainRun() async throws {
        let checked = try StagingFixture()
        defer { checked.remove() }
        let plain = try StagingFixture()
        defer { plain.remove() }
        for fixture in [checked, plain] {
            try stagingWrite("README.md", "# k0, changed\n", in: fixture.repo)
            try stagingWrite("src/new.txt", "new\n", in: fixture.repo)
            try stagingWrite("src/deeper/more.txt", "more\n", in: fixture.repo)
        }

        // Through K0.
        let manager = GitWorktreeManager()
        let baseSHA = try stagingGit(["rev-parse", "HEAD"], in: checked.repo)
        let worktree = NucleicCore.Worktree(
            sessionID: SessionID(rawValue: "k0-plain"), path: checked.repo, branch: "main", baseSHA: baseSHA,
            createdAt: Date())
        let capture = HostGitLogCapture()
        try await HostGitTrust.$override.withValue(checked.trust) {
            try await HostGitNotices.$testCapture.withValue(capture) {
                try await manager.finalize(worktree, commit: .auto(message: "work"))
            }
        }

        // Without K0: the same staging helper on an UNCHECKED copy of the real index outside the repository (the SDK
        // refuses the repository's own index, h3-sdk-fix-2 MF2), installed back by the test, then a plain commit.
        let unchecked = plain.scratch + "/unchecked.index"
        try FileManager.default.copyItem(atPath: plain.repo + "/.git/index", toPath: unchecked)
        try await GeneratedOutputGuard.stageAll(
            in: plain.repo, git: HydrangeaCore.GitRunner(executable: "git"), env: ["GIT_INDEX_FILE": unchecked])
        try FileManager.default.removeItem(atPath: plain.repo + "/.git/index")
        try FileManager.default.copyItem(atPath: unchecked, toPath: plain.repo + "/.git/index")
        try stagingGit(["commit", "-q", "-m", "work"], in: plain.repo)

        #expect(try stagingGit(["rev-parse", "HEAD^{tree}"], in: checked.repo)
            == stagingGit(["rev-parse", "HEAD^{tree}"], in: plain.repo))
        #expect(try stagingGit(["ls-files", "--stage"], in: checked.repo)
            == stagingGit(["ls-files", "--stage"], in: plain.repo))
        #expect(try stagingGit(["status", "--porcelain"], in: checked.repo).isEmpty)
        #expect(!exists(checked.repo + "/.git/index.lock"))
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.index.staged repo=\(checked.hash) ") })
    }

    /// h3-sdk-fix-2 MF2: the SDK's staging helper refuses the repository's own index (no `GIT_INDEX_FILE`) and any index
    /// inside the repository (`profileUnavailable`), and stages nothing; the app's checked copy is what it takes.
    @Test func stagingHelperRefusesTheRepositorysOwnIndex() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        try stagingWrite("src/new.txt", "new\n", in: fixture.repo)
        for env: [String: String] in [[:], ["GIT_INDEX_FILE": fixture.repo + "/.git/index"]] {
            var refusal: String?
            do {
                _ = try await GeneratedOutputGuard.stageAll(
                    in: fixture.repo, git: HydrangeaCore.GitRunner(executable: "git"), env: env)
            } catch {
                refusal = String(describing: error)
            }
            #expect(refusal == "profileUnavailable", "\(env)")
        }
        #expect(try stagingGit(["diff", "--cached", "--name-only"], in: fixture.repo).isEmpty)
    }
}

// MARK: - Round 4a, item 4: a pending replay before the profile is read

@Suite("Host git staging: a pending replay is completed first (round 4a, item 4)")
struct HostGitStagingPendingReplayTests {
    /// A config-writing call crashed after git wrote an upstream into `S/config` and before its replay: the journal entry
    /// is pending. The wrapper's next call completes it (through `HostGitRepositoryLock.completePendingReplay`, as the
    /// runner does) before it builds or reads the profile, so the upstream reaches `<C>/config` and the entry is cleared.
    /// Before round 4a the wrapper's build rendered `S/config` again first and the upstream was lost. Protects the pending
    /// step in `HostGitStaging.readProfile`.
    @Test func pendingReplayIsCompletedBeforeTheProfileIsRead() async throws {
        let fixture = try StagingFixture()
        defer { fixture.remove() }
        let repo = fixture.repo
        // A first call builds `S`.
        try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (_, _) -> Void in }
        }
        let profile = HostGitProfile.profileDirectory(
            commonDirectory: fixture.commonDirectory, adminDirectoryName: nil, dataRoot: fixture.dataRoot)
        // The crashed call: journaled with `S/config`'s listing, then git's own write of the upstream into `S/config`.
        let listed = try stagingRun(["config", "--file", profile + "/config", "--null", "--list"], in: fixture.scratch)
        try HostGitReplayJournal.record(
            HostGitReadRepository.parseListing(Array(listed.raw.utf8)), verb: "push", arguments: ["-u", "origin", "main"],
            commonDirectory: fixture.commonDirectory, profileDirectory: profile, dataRoot: fixture.dataRoot)
        try stagingGit(["config", "--file", profile + "/config", "branch.main.remote", "origin"], in: fixture.scratch)
        try stagingGit(["config", "--file", profile + "/config", "branch.main.merge", "refs/heads/main"], in: fixture.scratch)

        try stagingWrite("new.txt", "new\n", in: repo)
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: fixture.trust, dataRoot: fixture.dataRoot, probe: stagingProbe
            ) { (indexPath, beforeCommit) -> Void in
                let env = ["GIT_INDEX_FILE": indexPath]
                try stagingGit(["add", "-A"], in: repo, env: env)
                try beforeCommit()
                try stagingGit(["commit", "-q", "-m", "after a crash"], in: repo, env: env)
            }
        }
        #expect(try stagingGit(["config", "branch.main.remote"], in: repo) == "origin")
        #expect(try stagingGit(["config", "branch.main.merge"], in: repo) == "refs/heads/main")
        #expect(HostGitReplayJournal.pending(commonDirectory: fixture.commonDirectory, dataRoot: fixture.dataRoot) == nil)
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.profile.after repo=\(fixture.hash) verb=commit replayed=0 replay=ok ")
        })
        #expect(try stagingGit(["ls-files"], in: repo).contains("new.txt"))
    }
}

// MARK: - Helpers (private to this file)

private struct StagingTestFailure: Error {}

/// A flag claimed once, from any task.
private final class StagingOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    /// True the first time only.
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }

    var claimed: Bool { lock.withLock { done } }
}

private struct LockObservation: Sendable {
    let lockHeld: Bool
    let copyExists: Bool
    let honestAddStatus: Int32
    let honestAddMentionsLock: Bool
}

/// A throwaway repository `<scratch>/repo` with one commit, a data root `<scratch>/data`, and a trust snapshot with no
/// agent-writable root (the repository is then located without being recorded).
private struct StagingFixture {
    let scratch: String
    let repo: String
    let dataRoot: URL
    let trust: HostGitTrustSnapshot

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("k0-staging-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = canonicalPath(raw)
        repo = scratch + "/repo"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try stagingGit(["init", "-q", "-b", "main"], in: repo)
        try stagingGit(["config", "user.name", "K0 Test"], in: repo)
        try stagingGit(["config", "user.email", "test@nucleic.invalid"], in: repo)
        try stagingGit(["config", "commit.gpgsign", "false"], in: repo)
        try stagingWrite("README.md", "# k0\n", in: repo)
        try stagingGit(["add", "-A"], in: repo)
        try stagingGit(["commit", "-q", "-m", "initial"], in: repo)
    }

    var commonDirectory: String { repo + "/.git" }
    var hash: String { HostGitNotices.repositoryHash(commonDirectory: commonDirectory) }
    var key: String { HostGitProfile.repositoryKey(commonDirectory: commonDirectory) }
    var copyDirectory: String { canonicalPath(dataRoot.path + "/host-git/index") }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }
}

/// `realpath` (the resolver's canonical form; Foundation's `resolvingSymlinksInPath` drops `/private` on macOS).
private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func stagingWrite(_ relative: String, _ contents: String, in directory: String) throws {
    let url = URL(fileURLWithPath: directory + "/" + relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

/// The wrapper's probe: it drives the build of the profile `S` (the user-program snapshot and R1's builder), through
/// real git rather than the app's runner. Output exactly as git wrote it (the builder parses `-z` listings), and a
/// non-zero exit throws, as the runner's `checked` does.
private let stagingProbe: @Sendable ([String], String) async throws -> String = { arguments, directory in
    let result = try stagingRun(arguments, in: directory)
    guard result.status == 0 else {
        throw StagingGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.raw
}

private struct StagingGitFailure: Error, CustomStringConvertible {
    let description: String
}

private struct StagingGitResult {
    let status: Int32
    /// Standard output, trimmed of surrounding whitespace and newlines.
    let output: String
    /// Standard output exactly as git wrote it.
    let raw: String
    let errors: String
}

/// Real git, outside the app's runner: no user or system config, no prompt.
private func stagingRun(
    _ arguments: [String], in directory: String, env: [String: String] = [:]
) throws -> StagingGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
        environment.removeValue(forKey: key)
    }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    for (key, value) in env { environment[key] = value }
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("k0-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("k0-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    let raw = (try? String(contentsOf: output, encoding: .utf8)) ?? ""
    return StagingGitResult(
        status: process.terminationStatus,
        output: raw.trimmingCharacters(in: .whitespacesAndNewlines),
        raw: raw,
        errors: (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
}

@discardableResult
private func stagingGit(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    let result = try stagingRun(arguments, in: directory, env: env)
    guard result.status == 0 else {
        throw StagingGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.output
}
#endif

#if DEBUG && !os(Windows)
/// Integration round 5a (S-B; supervisor batch 4): the profile builder runs its git reads (its listing of the user's
/// configuration, in the work tree) under the repository's in-process lock, which is not re-entrant. Every caller of
/// `withCheckedIndex` passes a full runner as its probe, and since round 6e a `config` read with a location is profiled,
/// so when the builder had to list again (a file the listing watches changed) while the user-program cache still held its
/// answer, the probe re-entered `readLocation` for the same repository and waited for ever (measured: an idle test process;
/// `land` after a plain `git config` change in NvrsionPromotionSafetyTests). Every production caller now passes the
/// runner's own inert probe (`GitRunner.inertProbe(trust:)`; supervisor batch 6: the builder uses the probe it is given,
/// so the probe-driven tests above keep their seam). Measured in the integration copy with the fix (and E12's, and the
/// DEBUG re-entry check) switched off: the landing below did not return within the bound; with the fix it returns in
/// seconds. The trigger the twins use (round 6f, E(f); integration 6a): both caches watch the bound user files, so the
/// change is made to a file the user's `.gitconfig` includes that holds no program key: the listing of the user's
/// configuration names it as an origin and watches it, so the builder lists again under the lock, while the user-program
/// cache (whose `--get-regexp` listing never names that file) still holds its answer.
@Suite("Host git checked index: the profile builder's probe never re-enters the repository's lock")
struct HostGitCheckedIndexProbeReentryTests {
    /// The sequence the deadlock was found in (`NvrsionPromotionSafetyTests`'s rerere test): a trunk made by the app's
    /// runner, the user's own `git config` in the repository, then a landing on the trunk (a linked worktree, through
    /// `withCheckedIndex` with a full-runner probe): it returns within the bound.
    @Test func aLandingAfterTheUsersConfigChangeReturns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // Round 6f (E(f); integration 6a, class T): besides the user's own `git config` in the repository (both caches
        // watch `<C>/config`, so that alone no longer leaves one of them stale), the file the user's `.gitconfig` includes
        // changes (see `aFullRunnerProbeIsCaughtByTheReentryCheck`): "the listing stale, the program cache warm".
        let home = repo.container + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let extra = home + "/extra.gitconfig"
        try "[h5]\n\tvalue = one\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try "[include]\n\tpath = \(extra)\n".write(toFile: home + "/.gitconfig", atomically: true, encoding: .utf8)
        let environment = ["HOME": home]
        let userGlobal = home + "/.gitconfig"
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                try await trunk.ensureTrunk(
                    root: repo.root, trunkPath: trunkPath, trunkBranch: "nucleic/trunk", base: "main")
            }
        }
        #expect(try await repo.plain(["config", "rerere.enabled", "true"]) == 0)
        #expect(try await repo.plain(["config", "rerere.autoUpdate", "true"]) == 0)
        try "[h5]\n\tvalue = two, changed\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try repo.write("f.txt", "trunk\n", in: trunkPath)
        let finished = repo.container + "/landed"
        let session = SessionID.generate()
        let task = Task {
            _ = await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                    await trunk.land(trunkPath: trunkPath, session: session, paths: ["f.txt"], message: "trunk edit")
                }
            }
            try "landed".write(toFile: finished, atomically: true, encoding: .utf8)
        }
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: finished) {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: finished), "the landing did not return within 30 s")
        _ = task
    }

    /// The twin through the worktree manager (`finalize(.auto)`, `GitWorktreeManager`'s first caller of
    /// `withCheckedIndex`): a chat's commit after the user's own `~/.gitconfig` changed returns within the bound. With a
    /// full-runner probe at that caller it would stop at the DEBUG re-entry check (or, in a release build, wait for ever).
    /// Launch recovery (`HostGitLaunchRecovery.run`, the tenth caller) has no twin: every probe call there runs in the
    /// empty working directory (no location, never profiled), so it cannot ask for a repository's lock.
    @Test func aFinalizeAfterTheUsersGitconfigChangedReturns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let home = repo.container + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        // Round 6f (E(f); integration 6a, class T): the trigger is a file the user's `.gitconfig` includes that holds no
        // program key (see `aFullRunnerProbeIsCaughtByTheReentryCheck`): "the listing stale, the program cache warm".
        let extra = home + "/extra.gitconfig"
        try "[h5]\n\tvalue = one\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try "[include]\n\tpath = \(extra)\n".write(toFile: home + "/.gitconfig", atomically: true, encoding: .utf8)
        let environment = ["HOME": home]
        let userGlobal = home + "/.gitconfig"
        // Bound from the worktree's creation on, so that the listing cached for the worktree watches `extra.gitconfig`.
        let worktree = try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                let worktree = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "reentry")
                try repo.write("a.txt", "a\n", in: worktree.path)
                try await manager.finalize(worktree, commit: .auto(message: "first"))
                return worktree
            }
        }
        // The listing is now stale (its origin `extra.gitconfig` changed); the user-program cache is not.
        try "[h5]\n\tvalue = two, changed\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try repo.write("b.txt", "b\n", in: worktree.path)
        let finished = repo.container + "/finalized"
        let task = Task {
            try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                    try await manager.finalize(worktree, commit: .auto(message: "second"))
                }
            }
            try "finalized".write(toFile: finished, atomically: true, encoding: .utf8)
        }
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: finished) {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        #expect(FileManager.default.fileExists(atPath: finished), "finalize did not return (or threw) within 30 s")
        _ = task
    }
}

/// The rule for whoever writes the next caller (supervisor batch 6, item 3; batch 7: in-process, through the DEBUG hook).
@Suite("Host git checked index, a full-runner probe is caught by the DEBUG re-entry check")
struct HostGitRepositoryLockReentryCheckTests {
    /// A caller that passes a FULL runner as the probe, after the builder's listing went stale, asks for the repository's
    /// lock from the task that holds it. A DEBUG build stops there at `HostGitRepositoryLock.withLock`'s `precondition`
    /// (shown by the integration report's proof r6-twin); with `HostGitRepositoryLock.testReentryHook` bound the same
    /// request calls the hook and fails as `buildFailed`, so the call throws instead of waiting for ever. Asserted: the
    /// hook fired exactly once, for this repository, and `withCheckedIndex` threw within 30 s. The repository is recorded
    /// in the trust snapshot, as in the suite where the deadlock was found: only then is a `config` read there a profiled
    /// call (an unrecorded repository's is a no-location call, which never asks for a repository's lock; report, d18).
    @Test func aFullRunnerProbeIsCaughtByTheReentryCheck() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = PlumbingGit.canonical(repo.root)
        let common = root + "/.git"
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: [])
        let dataRoot = URL(fileURLWithPath: repo.container + "/data", isDirectory: true)
        let home = repo.container + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        // Round 6f (E(f); integration 6a, class T): both caches now watch the bound user files, so a change to
        // `.gitconfig` itself refreshes the user-program cache too (outside the lock) and nothing re-enters. The trigger is
        // a file the user's `.gitconfig` includes that holds no program key: the listing (`--list --includes`) names it
        // as an origin and watches it, the user-program cache's `--get-regexp` listing never does. Changing it leaves
        // "the listing stale, the program cache warm". The probes' git reads the bound file as its global
        // (`userGlobalConfig`), so it follows the include.
        let extra = home + "/extra.gitconfig"
        try "[h5]\n\tvalue = one\n".write(toFile: extra, atomically: true, encoding: .utf8)
        try "[include]\n\tpath = \(extra)\n".write(toFile: home + "/.gitconfig", atomically: true, encoding: .utf8)
        let environment = ["HOME": home]
        let userGlobal = home + "/.gitconfig"
        let runner = NucleicCore.GitRunner()   // the app's runner (this file also imports HydrangeaCore's)
        // A linked worktree made by plain git, so that nothing has listed the user's configuration for it yet; one
        // checked-index call with the inert probe then warms both caches, and the listing cached for this work tree
        // watches the bound `.gitconfig`.
        let workTree = PlumbingGit.canonical(repo.container) + "/reentry-wt"
        _ = try PlumbingGit.plain(["worktree", "add", "-q", "-b", "reentry", workTree], in: root)
        try await HostGitTrust.$override.withValue(trust) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                    try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                        let inert = await runner.inertProbe(trust: trust)
                        let warmed = try await HostGitStaging.withCheckedIndex(
                            workTree: workTree, trust: trust, dataRoot: dataRoot, probe: inert
                        ) { _, _ in "warm" }
                        #expect(warmed == "warm")
                    }
                }
            }
        }
        // The listing is now stale (its origin `extra.gitconfig` changed); the user-program cache is not.
        try "[h5]\n\tvalue = two, changed\n".write(toFile: extra, atomically: true, encoding: .utf8)
        let record = ReentryHookRecord()
        let finished = repo.container + "/returned"
        let task = Task {
            var outcome = "returned"
            do {
                _ = try await HostGitTrust.$override.withValue(trust) {
                    try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                        try await HostGitRepositoryLock.$testReentryHook.withValue({ hash in record.add(hash) }) {
                            try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                                try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                                    try await HostGitStaging.withCheckedIndex(
                                        workTree: workTree, trust: trust, dataRoot: dataRoot,
                                        probe: { arguments, cwd in try await runner.checked(arguments, in: cwd) }
                                    ) { _, _ in "the body ran" }
                                }
                            }
                        }
                    }
                }
            } catch {
                outcome = "threw"
            }
            try? outcome.write(toFile: finished, atomically: true, encoding: .utf8)
        }
        for _ in 0..<60 where !FileManager.default.fileExists(atPath: finished) {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        let outcome = try? String(contentsOfFile: finished, encoding: .utf8)
        #expect(outcome == "threw", "withCheckedIndex: \(outcome ?? "still waiting after 30 s")")
        #expect(record.hashes == [HostGitNotices.repositoryHash(commonDirectory: common)], "\(record.hashes)")
        _ = task
    }
}

/// What `HostGitRepositoryLock.testReentryHook` was called with.
private final class ReentryHookRecord: Sendable {
    private let storage = Mutex<[String]>([])
    func add(_ hash: String) { storage.withLock { $0.append(hash) } }
    var hashes: [String] { storage.withLock { $0 } }
}
#endif
