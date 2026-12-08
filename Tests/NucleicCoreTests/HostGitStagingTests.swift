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

    // MARK: Fix 2 of the fourth delta review (SB, N4, N5) and the work-tree guard (walk-boundary note)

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

#endif
