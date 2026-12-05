import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Parts D and R2 of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.1, 3.5.4, 3.7, 3.10, 3.11,
// 3.12.4 and 5.3 D / 5.4 R2): the app runner under the host-git rule.
// - `GitRunnerHardeningPureTests`: no process (the production-runner scan, the batching budget).
// - `GitRunnerHardeningTests`: a recording `git` (a shell script named `git` that appends its argv and a few environment
//   keys to a log, then runs the real git) in throwaway repositories under a fresh temporary folder. Every test runs inside
//   its own data root (`NucleicPaths.$testDataRoot`), trust snapshot (`HostGitTrust.$override`) and log capture
//   (`HostGitNotices.$testCapture`): nothing is created under the real data root. Marker programs only append a word.

// MARK: - Pure

@Suite("Host git runner: pure")
struct GitRunnerHardeningPureTests {
    /// 3.1 step 2 (H3-D58): production constructs a runner only with `git` or `gh`, so no new program slips through as
    /// pass-through. Non-literal executables (a variable naming git) are allowed.
    @Test func productRunnersAreGitOrGh() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pattern = try NSRegularExpression(pattern: #"GitRunner\(\s*executable:\s*"([^"]*)""#)
        var scanned = 0
        var offenders: [String] = []
        for folder in ["Sources", "hydrangea/Sources"] {
            let base = root.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                scanned += 1
                let range = NSRange(text.startIndex..., in: text)
                for match in pattern.matches(in: text, range: range) {
                    guard let literal = Range(match.range(at: 1), in: text).map({ String(text[$0]) }) else { continue }
                    if literal != "git" && literal != "gh" { offenders.append("\(file.lastPathComponent): \(literal)") }
                }
            }
        }
        #expect(scanned > 0)
        #expect(offenders.isEmpty, "production runners must run git or gh: \(offenders)")
    }

    /// 3.1: every batch, with its leading arguments and the rule's whole prefix, fits under the hard ceiling.
    @Test func batchesFitUnderCeilingWithPrefix() {
        let leading = 6
        let items = (0..<(GitRunner.maxArguments * 3)).map { "p\($0)" }
        let batches = GitRunner.batches(items, leading: leading)
        #expect(batches.count > 1)
        #expect(batches.flatMap { $0 } == items)
        #expect(batches.allSatisfy {
            1 + HostGitHardening.maxPrefixCount + leading + $0.count <= maxSpawnArguments
        })
    }
}

#if DEBUG && !os(Windows)

// MARK: - The recording git

@Suite("Host git runner: the hardened app runner")
struct GitRunnerHardeningTests {
    // MARK: D: the spawn

    @Test func allThreeSpawnPathsGetTheSamePrefix() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try await f.scope {
            _ = try await f.runner.run(["ls-files"], in: f.repo)
            _ = try await f.runner.runRedirected(["ls-files"], in: f.repo)
            _ = try await f.runner.runStreamingInput(["ls-files"], in: f.repo) { _ in }
        }
        let calls = f.calls(verb: "ls-files")
        #expect(calls.count == 3)
        let prefixes = calls.map { Array($0.args.prefix(while: { $0 != "ls-files" })) }
        #expect(prefixes.count == 3 && prefixes.allSatisfy { $0 == prefixes[0] })
        #expect(prefixes.first?.contains("core.fsmonitor=false") == true)
    }

    /// Chain 17: a bare `git` is never looked up in a relative PATH entry (no `/usr/bin/env`, no `cwd`).
    @Test func spawnsAbsoluteExecutableNotEnv() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let local = f.repo + "/bin"
        try FileManager.default.createDirectory(atPath: local, withIntermediateDirectories: true)
        try f.writeScript(local + "/git", "#!/bin/sh\necho ran >> '\(f.marker)'\nexit 0\n")
        let result = try await f.scope {
            try await GitRunner().run(
                ["status", "--porcelain"], in: f.repo,
                env: ["PATH": "bin:" + (f.realGit as NSString).deletingLastPathComponent + ":/usr/bin:/bin"])
        }
        #expect(result.ok)
        #expect(!FileManager.default.fileExists(atPath: f.marker))
    }

    // Review 1, SF1 replaces the old order (the caller's `-c` after every pin): it now follows the variable rows it beats and
    // precedes every fixed pin.
    @Test func credentialFlagsComeBeforeFixedPins() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try await f.scope {
            _ = try await f.runner.run(["-c", "user.signingkey=KEY-MARKER-1", "status"], in: f.repo)
        }
        let call = try #require(f.calls(verb: "status").first)
        let caller = try #require(call.args.firstIndex(of: "user.signingkey=KEY-MARKER-1"))
        // d2's pin. Round 6d (H1-3), changed on purpose: d2 pins `user.signingKey` only when the user names a key (the
        // probe takes it from the Mac's global config, which may have none), so its `commit.gpgSign` marks the row.
        let variable = try #require(call.args.firstIndex { $0.hasPrefix("commit.gpgSign=") })
        let firstFixed = try #require(call.args.firstIndex(of: "core.fsmonitor=false"))
        let verb = try #require(call.args.firstIndex(of: "status"))
        #expect(variable < caller && caller < firstFixed && firstFixed < verb)
    }

    /// The splice decides from the caller's own argv (H3-D2): the caller's arguments reach git unchanged, with the verb's
    /// flags inserted only after the verb.
    // Review 1, SF1 replaces the old order (the caller's `-c` right before the verb): it now precedes the fixed pins.
    @Test func spliceStillSeesUnhardenedArgs() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let args = ["-c", "core.quotePath=false", "ls-files", "-z"]
        try await f.scope { _ = try await f.runner.run(args, in: f.repo) }
        let call = try #require(f.calls(verb: "ls-files").first)
        #expect(Array(call.args.suffix(2)) == ["ls-files", "-z"])
        let quotePath = try #require(call.args.firstIndex(of: "core.quotePath=false"))
        let firstFixed = try #require(call.args.firstIndex(of: "core.fsmonitor=false"))
        #expect(quotePath > 0 && call.args[quotePath - 1] == "-c" && quotePath < firstFixed)
        #expect(call.args.count > args.count)
    }

    @Test func diagnosticCommandStringHasNoPins() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction("status", "sleep 5")
        do {
            _ = try await f.scope { try await f.runner.run(["status"], in: f.repo, timeout: 0.5) }
            Issue.record("expected a timeout")
        } catch let GitError.timedOut(command, _) {
            #expect(command.hasSuffix(" status"))
            #expect(!command.contains("fsmonitor"))
        }
    }

    /// Pinned where it now is: the rule's prefix plus `maxArguments` arguments spawns; past the hard ceiling throws.
    @Test func gitArgumentBoundaryIsPinned() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let atBudget = ["ls-files", "--"] + Array(repeating: "none", count: GitRunner.maxArguments - 2)
        let ok = try await f.scope { try await f.runner.run(atBudget, in: f.repo) }
        #expect(ok.ok)
        let call = try #require(f.calls(verb: "ls-files").first)
        let prefix = call.args.count - atBudget.count
        #expect(prefix > 0 && prefix <= HostGitHardening.maxPrefixCount)
        let over = ["ls-files", "--"] + Array(repeating: "none", count: maxSpawnArguments - prefix - 1)
        do {
            _ = try await f.scope { try await f.runner.run(over, in: f.repo) }
            Issue.record("an argv over the ceiling must throw")
        } catch let GitError.spawnFailed(message) {
            #expect(message.contains("too many arguments"))
        }
    }

    @Test func locationRefusalThrowsBeforeSpawn() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let other = try f.makeRepository("other")
        let forged = f.agent + "/forged"
        try FileManager.default.createDirectory(atPath: forged, withIntermediateDirectories: true)
        try "gitdir: \(other)/.git/worktrees/x\n".write(toFile: forged + "/.git", atomically: true, encoding: .utf8)
        do {
            _ = try await f.scope { try await f.runner.run(["status"], in: forged) }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
        }
        #expect(f.calls(verb: "status").isEmpty)
    }

    /// Nothing is refused by version (H3-D54): on 2.54.x a commit and a status both run, in the profile.
    @Test func version254RunsCommitInProfile() async throws {
        let f = try Fixture(version: "2.54.1")
        defer { f.cleanup() }
        try "x\n".write(toFile: f.repo + "/x.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "x.txt"])
        let (commit, status) = try await f.scope {
            (try await f.runner.run(["commit", "-m", "x"], in: f.repo), try await f.runner.run(["status"], in: f.repo))
        }
        #expect(commit.ok && status.ok)
        for verb in ["commit", "status"] {
            #expect(f.calls(verb: verb).first?.env["GIT_COMMON_DIR"] == f.profileMain)
        }
    }

    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

    @Test(.pinIgnored) func localRemoteRefusedOutsideTrait() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bare = try f.bareRemote()
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) {
            try await f.runner.run(["push", "origin", "main"], in: f.repo)
        }
        #expect(!result.ok)
        #expect(result.stderr.contains("transport 'file' not allowed"))
        #expect(capture.notices.contains { $0.kind == .localRemote && $0.detail == "origin" })
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.transport.refused ") && $0.line.hasSuffix("reason=local-remote") })
        _ = bare
    }

    /// Runs concurrently with the test above (S3): the trait's task-local reaches only this task.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func localRemoteAllowedInsideTrait() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try f.bareRemote()
        let result = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await f.scope { try await f.runner.run(["push", "origin", "main"], in: f.repo) }
        }
        #expect(result.ok, "\(result.stderr)")
    }

    /// 3.11: the git-lfs step runs before git's own push, against `S`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func lfsStepRunsBeforePush() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["config", "filter.lfs.clean", "git-lfs clean -- %f"])
        try f.plain(["config", "filter.lfs.required", "true"])
        try f.plain(["remote", "add", "origin", "https://example.invalid/repo.git"])
        try FileManager.default.createDirectory(atPath: f.common + "/lfs", withIntermediateDirectories: true)
        let lfsDir = f.scratch + "/lfsbin"
        try FileManager.default.createDirectory(atPath: lfsDir, withIntermediateDirectories: true)
        try f.writeScript(
            lfsDir + "/git-lfs",
            "#!/bin/sh\nprintf 'LFS %s %s\\n' \"$*\" \"$GIT_COMMON_DIR\" >> '\(f.log)'\nexit 0\n")
        let capture = HostGitLogCapture()
        _ = try await HostGitLFS.$testSearchPath.withValue([lfsDir]) {
            try await f.scope(capture: capture) {
                try await f.runner.run(["push", "origin", "main"], in: f.repo, timeout: 60)
            }
        }
        let text = (try? String(contentsOfFile: f.log, encoding: .utf8)) ?? ""
        let lfsLine = try #require(text.components(separatedBy: "\n").first { $0.hasPrefix("LFS ") })
        #expect(lfsLine == "LFS push origin main \(f.profileMain)")
        let lfsAt = try #require(text.range(of: "LFS push"))
        let pushAt = text.range(of: "\nARG push\n")
        #expect(pushAt.map { lfsAt.lowerBound < $0.lowerBound } ?? true)
        #expect(capture.lines.contains { $0.line.contains("hostgit.lfs.push ") && $0.line.contains("profile=app-owned") })
    }

    /// 3.5.2: a worktree whose `.git` names another repository is refused, and that repository is unchanged.
    @Test func commitNeverLandsInForeignRepo() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let victim = try f.makeRepository("victim")
        _ = try f.plainIn(victim, ["worktree", "add", "-q", f.agent + "/victim-wt", "-b", "wt"])
        let head = try f.plainIn(victim, ["rev-parse", "HEAD"]).out
        let planted = f.agent + "/planted"
        try FileManager.default.createDirectory(atPath: planted, withIntermediateDirectories: true)
        try "gitdir: \(victim)/.git/worktrees/victim-wt\n".write(
            toFile: planted + "/.git", atomically: true, encoding: .utf8)
        try "evil\n".write(toFile: planted + "/evil.txt", atomically: true, encoding: .utf8)
        await #expect(throws: HostGitRefusal.self) {
            try await f.scope { _ = try await f.runner.run(["commit", "-am", "x"], in: planted) }
        }
        #expect(try f.plainIn(victim, ["rev-parse", "HEAD"]).out == head)
        #expect(f.calls(verb: "commit").isEmpty)
    }

    /// M6 (H3-D37): a read in a sandboxed folder with no repository gets status 128 without a spawn; the folder can then
    /// be initialised and used once its common directory is recorded.
    @Test func firstSessionInitialisesSandboxedFolder() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let trust = f.trust(recorded: [folder + "/.git"])
        let (probe, initialised, status) = try await f.scope(trust: trust) {
            (
                try await f.runner.run(["rev-parse", "--show-toplevel"], in: folder),
                try await f.runner.run(["init", "-q", "-b", "main"], in: folder),
                try await f.runner.run(["status", "--porcelain"], in: folder)
            )
        }
        #expect(probe.status == 128)
        #expect(probe.stderr.contains("not a git repository"))
        #expect(f.calls(verb: "rev-parse").allSatisfy { $0.cwd != folder })
        #expect(initialised.ok && status.ok)
    }

    @Test func identityChangeAfterCallPostsM5() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction("status", "echo planted > '\(f.common)/commondir'")
        let capture = HostGitLogCapture()
        _ = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
        #expect(capture.lines.contains { $0.level == "error" && $0.line.contains("what=commondir") })
        #expect(capture.lines.contains { $0.level == "fault" && $0.line.hasPrefix("hostgit.quarantine ") })
        #expect(capture.notices.contains { $0.kind == .identityChanged && $0.commonDirectory == f.common })
        let key = HostGitProfile.repositoryKey(commonDirectory: f.common)
        #expect(HostGitQuarantine.contains(repositoryHash: key))
        #expect(!capture.lines.contains { $0.line.contains(key) })
    }

    @Test func quarantinedRepositoryRefusedBeforeSpawn() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let other = try f.makeRepository("unaffected")
        try f.setAction("status", "echo planted > '\(f.common)/commondir'")
        let trust = f.trust(recorded: [other + "/.git"])
        _ = try await f.scope(trust: trust) { try await f.runner.run(["status"], in: f.repo) }
        // Fix round 6c, G6 (E5): the planted `<C>/commondir` is removed, so the resolver's own shape rule ("`<C>/commondir`
        // is absent") accepts the location again and the quarantine, not the shape rule, is what refuses the next call.
        try f.setAction("status", ":")
        try FileManager.default.removeItem(atPath: f.common + "/commondir")
        let before = f.calls(verb: "status").count
        do {
            _ = try await f.scope(trust: trust) { try await f.runner.run(["status"], in: f.repo) }
            Issue.record("expected the quarantine")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "status").count == before)
        let elsewhere = try await f.scope(trust: trust) { try await f.runner.run(["status"], in: other) }
        #expect(elsewhere.ok)
    }

    /// M3 (3.5.4): a work tree renamed and replaced by a link while git runs.
    @Test func workTreeSwapAfterCallPostsM5() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction("status", "mv '\(f.repo)' '\(f.repo).moved' && ln -s '\(f.repo).moved' '\(f.repo)'")
        let capture = HostGitLogCapture()
        _ = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
        #expect(capture.lines.contains { $0.line.contains("what=worktree-identity") })
        #expect(capture.notices.contains { $0.kind == .identityChanged })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common)))
    }

    /// e7 (3.6.6): the exemption comes from the snapshot; an exempt location gets no reset of its own helpers.
    @Test func runnerSetsKeepsRepositoryProgramsFromSnapshot() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let exempt = HostGitTrustSnapshot(
            recordedCommonDirectories: [f.common], agentWritableRoots: [f.agent], exemptCommonDirectories: [f.common])
        try await f.scope(trust: exempt) { _ = try await f.runner.run(["log", "-1"], in: f.repo) }
        try await f.scope { _ = try await f.runner.run(["status"], in: f.repo) }
        #expect(f.calls(verb: "log").first.map { !$0.args.contains("credential.helper=") } == true)
        #expect(f.calls(verb: "status").first.map { $0.args.contains("credential.helper=") } == true)
    }

    // MARK: R2: the profile

    @Test func everyNonInertCallGetsTheProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let fresh = f.scratch + "/outside"
        try FileManager.default.createDirectory(atPath: fresh, withIntermediateDirectories: true)
        try await f.scope {
            _ = try await f.runner.run(["status"], in: f.repo)
            _ = try await f.runner.run(["rev-parse", "HEAD"], in: f.repo)
            _ = try await f.runner.run(["rev-parse", "--show-toplevel"], in: f.repo)
            _ = try await f.runner.run(["init", "-q"], in: fresh)
        }
        let global = f.dataRoot.path + "/host-git/global"
        #expect(f.calls(verb: "status").first?.env["GIT_COMMON_DIR"] == f.profileMain)
        #expect(f.calls(verb: "status").first?.env["GIT_CONFIG_NOSYSTEM"] == "1")
        let revParse = f.calls(verb: "rev-parse").filter { $0.cwd == f.repo }
        #expect(revParse.contains { $0.args.last == "HEAD" && $0.env["GIT_COMMON_DIR"] == f.profileMain })
        #expect(revParse.contains {
            $0.args.last == "--show-toplevel" && $0.env["GIT_COMMON_DIR"] == f.common && $0.env["GIT_NO_LAZY_FETCH"] == "1"
        })
        #expect(f.calls(verb: "init").first?.env["GIT_CONFIG_GLOBAL"] == global)
    }

    @Test func profileUnavailableRefusesBeforeSpawn() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        // The data root inside an agent-writable root: `S` must not be built there (M11, `data-root`).
        let exposed = URL(fileURLWithPath: f.agent + "/data", isDirectory: true)
        do {
            _ = try await f.scope(dataRoot: exposed) { try await f.runner.run(["status"], in: f.repo) }
            Issue.record("expected M11")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .profileUnavailable(
                .dataRootExposed, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "status").isEmpty)
    }

    /// A config-writing call (`checkout`) is replayed only after success.
    @Test func replayRunsAfterSuccessOnly() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        let write = "'\(f.realGit)' config --file \"$GIT_COMMON_DIR/config\" branch.KEY.remote origin"
        try f.setAction("checkout", write.replacingOccurrences(of: "KEY", with: "failed") + "; exit 1")
        _ = try await f.scope { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(!f.repositoryConfig.contains("[branch \"failed\"]"))
        try f.setAction("checkout", write.replacingOccurrences(of: "KEY", with: "landed"))
        _ = try await f.scope { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(f.repositoryConfig.contains("[branch \"landed\"]"))
    }

    @Test func replaySkippedWhenIdentityCheckFailed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction(
            "status",
            "'\(f.realGit)' config --file \"$GIT_COMMON_DIR/config\" branch.swap.remote origin; "
                + "echo planted > '\(f.common)/commondir'")
        let capture = HostGitLogCapture()
        _ = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
        #expect(!f.repositoryConfig.contains("[branch \"swap\"]"))
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replay=lost") })
    }

    @Test func fixUpRunsAfterWorktreeSubcommandsOnly() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let worktree = f.agent + "/wt"
        let result = try await f.scope { try await f.runner.run(["worktree", "add", "-q", worktree, "-b", "wt"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        let pointer = try String(contentsOfFile: worktree + "/.git", encoding: .utf8)
        #expect(pointer == "gitdir: \(f.common)/worktrees/wt\n")
        let status = try await f.scope { try await f.runner.run(["status"], in: worktree) }
        #expect(status.ok)
    }

    @Test func fixUpTouchesOnlyThePathPassed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bystander = f.agent + "/bystander"
        try FileManager.default.createDirectory(atPath: bystander, withIntermediateDirectories: true)
        let planted = "gitdir: \(f.profileMain)/worktrees/bystander\n"
        try f.setAction("worktree", "printf '%s\\n' 'gitdir: '\"$GIT_COMMON_DIR\"'/worktrees/bystander' > '\(bystander)/.git'")
        _ = try await f.scope { try await f.runner.run(["worktree", "add", "-q", f.agent + "/wt2", "-b", "wt2"], in: f.repo) }
        #expect(try String(contentsOfFile: bystander + "/.git", encoding: .utf8) == planted)
        #expect(try String(contentsOfFile: f.agent + "/wt2/.git", encoding: .utf8) == "gitdir: \(f.common)/worktrees/wt2\n")
    }

    @Test func nothingStagedCommitNeverSpawnsCommit() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let result = try await f.scope { try await f.runner.run(["commit", "-m", "nothing"], in: f.repo) }
        #expect(result.status == 1)
        #expect(result.stdout.contains("nothing to commit"))
        #expect(f.calls(verb: "commit").isEmpty)
        #expect(f.calls(verb: "diff").contains { $0.args.contains("--cached") && $0.args.contains("--quiet") })
    }

    @Test func commitGetsAllowEmptyOnlyAfterPrecheck() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try "y\n".write(toFile: f.repo + "/y.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "y.txt"])
        let (first, second) = try await f.scope {
            (
                try await f.runner.run(["commit", "-m", "y"], in: f.repo),
                try await f.runner.run(["commit", "--allow-empty", "-m", "seed"], in: f.repo)
            )
        }
        #expect(first.ok && second.ok)
        let commits = f.calls(verb: "commit")
        #expect(commits.count == 2)
        if commits.count == 2 {
            let verb = try #require(commits[0].args.firstIndex(of: "commit"))
            #expect(commits[0].args[verb + 1] == "--allow-empty")
            #expect(commits[1].args.filter { $0 == "--allow-empty" }.count == 1)
        }
        #expect(f.calls(verb: "diff").count == 1)
    }

    /// Chain 23 (step 0b, H3-D89): nvrsion's pathspec commit with nothing to commit never reaches the submodule child.
    @Test func pathspecCommitWithNothingToCommitNeverStartsSubmoduleChild() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = try f.makeRepository("subsource")
        try f.plain(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, "sm"])
        try f.plain(["commit", "-qm", "add sm"])
        try f.plain(["config", "-f", ".gitmodules", "submodule.sm.ignore", "none"])
        try f.plain(["commit", "-qam", "ignore none"])
        let sub = f.repo + "/sm"
        _ = try f.plainIn(sub, ["config", "filter.m.clean", "sh -c 'echo ran >> \(f.marker); cat'"])
        try "* filter=m\n".write(toFile: sub + "/.gitattributes", atomically: true, encoding: .utf8)
        try "a\n".write(toFile: f.repo + "/a.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "a.txt"])
        try f.plain(["commit", "-qm", "a"])
        // A stat-only change inside the submodule.
        let readme = sub + "/README.md"
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: readme)
        let result = try await f.scope {
            try await f.runner.runPathspecFile(["commit", "-m", "x"], paths: ["a.txt"], in: f.repo)
        }
        #expect(result.status == 1)
        #expect(f.calls(verb: "commit").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.marker))
    }

    // M14's gate (`stash push` with a gitlink, on the checked copy only) is tested in HostGitStashCheckedIndexTests.swift.

    @Test func partialCloneWriteRefusedUpFrontOnlyWhenFetchCannotMatchPlainGit() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "side"])
        try f.plain(["config", "core.repositoryformatversion", "1"])
        try f.plain(["config", "extensions.partialclone", "origin"])
        try f.plain(["config", "remote.origin.promisor", "true"])
        try f.plain(["config", "remote.origin.url", f.scratch + "/nowhere.git"])
        do {
            _ = try await f.scope { try await f.runner.run(["checkout", "-q", "side"], in: f.repo) }
            Issue.record("expected M13")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .partialCloneWrite(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "checkout").isEmpty)
        try f.plain(["config", "remote.origin.url", "https://example.invalid/repo.git"])
        let ok = try await f.scope { try await f.runner.run(["checkout", "-q", "side"], in: f.repo) }
        #expect(ok.ok, "\(ok.stderr)")
    }

    @Test func stagingRefusedWhenExcludesFileOutside() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let elsewhere = f.agent + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try "*.tmp\n".write(toFile: elsewhere + "/excludes", atomically: true, encoding: .utf8)
        try f.plain(["config", "core.excludesFile", elsewhere + "/excludes"])
        let status = try await f.scope { try await f.runner.run(["status"], in: f.repo) }
        #expect(status.ok)
        do {
            _ = try await f.scope { try await f.runner.run(["add", "-A"], in: f.repo) }
            Issue.record("expected M11b")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .profileUnavailable(
                .excludesOutsideRepository, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "add").isEmpty)
    }

    /// An excludes file the repository's config names in ANOTHER work tree of the same repository (the main checkout's,
    /// inside the agent-writable root) is no file of a linked checkout's: there the staging verbs are refused with M11b, as
    /// for any file outside (r1r6-fix-1's rule for `namedFileSource`: a file in the calling work tree, `<C>/info/exclude` or
    /// `<C>/info/attributes`, else unavailable when C lies in a root), while the main checkout copies it and stages.
    /// Integration round 4a (N2): the R4 kind `excludesFileCopy` now names a file in each checkout; this keeps the refusal.
    @Test func stagingRefusedInALinkedCheckoutWhenTheExcludesFileIsInAnotherWorkTree() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try "*.tmp\n".write(toFile: f.repo + "/.excludes", atomically: true, encoding: .utf8)
        try f.plain(["config", "core.excludesFile", f.repo + "/.excludes"])
        let linked = f.agent + "/linked"
        try f.plain(["worktree", "add", "-q", "-b", "linked", linked])
        let main = try await f.scope { try await f.runner.run(["add", "-A"], in: f.repo) }
        #expect(main.ok, "\(main.stderr)")
        let before = f.calls(verb: "add").count
        do {
            _ = try await f.scope { try await f.runner.run(["add", "-A"], in: linked) }
            Issue.record("expected M11b")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .profileUnavailable(
                .excludesOutsideRepository, repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(f.calls(verb: "add").count == before)
    }

    @Test func profileRefusesBranchRenamePruneAndRepair() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let cases: [([String], HostGitRefusal)] = [
            (["branch", "-m", "main", "renamed"], .verbRefusedInProfile(argument: "branch -m")),
            (["worktree", "prune"], .verbRefusedInProfile(argument: "worktree prune")),
            (["worktree", "repair"], .verbRefusedInProfile(argument: "worktree repair")),
            (["fetch", "--depth", "1", "origin"], .shallowWriteInProfile(flag: "--depth")),
        ]
        for (args, expected) in cases {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: f.repo) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == expected)
            }
        }
        #expect(f.calls(verb: "branch").isEmpty && f.calls(verb: "worktree").isEmpty && f.calls(verb: "fetch").isEmpty)
    }

    @Test func branchDeleteAndGuessingCheckoutAreJournaled() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "gone"])
        try f.plain(["branch", "other"])
        let journal = f.dataRoot.path + "/host-git/journal/" + HostGitProfile.repositoryKey(commonDirectory: f.common)
        let check = "[ -f '\(journal)' ] && echo journaled >> '\(f.marker)'"
        try f.setAction("branch", check)
        _ = try await f.scope { try await f.runner.run(["branch", "-D", "gone"], in: f.repo) }
        try f.setAction("checkout", check)
        _ = try await f.scope { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        let marks = (try? String(contentsOfFile: f.marker, encoding: .utf8)) ?? ""
        #expect(marks == "journaled\njournaled\n")
        #expect(!FileManager.default.fileExists(atPath: journal))
    }

    @Test func worktreeRemoveWithoutForceRefusedInProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let worktree = f.agent + "/gone-wt"
        try f.plain(["worktree", "add", "-q", worktree, "-b", "gone"])
        // The worktree's own `S` exists once it has run a profiled call.
        _ = try await f.scope { try await f.runner.run(["status"], in: worktree) }
        let folder = HostGitArgsForTests.parent(f.profileMain)
        let before = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("wt-") }
        #expect(before.count == 1)
        do {
            _ = try await f.scope { try await f.runner.run(["worktree", "remove", worktree], in: f.repo) }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .verbRefusedInProfile(argument: "worktree remove without --force"))
        }
        let removed = try await f.scope { try await f.runner.run(["worktree", "remove", "--force", worktree], in: f.repo) }
        #expect(removed.ok, "\(removed.stderr)")
        let after = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix("wt-") }
        #expect(after.isEmpty)
    }

    // MARK: R2: the listings of `S/config` only when it changed

    /// A `status` and a `commit` start the git processes the call itself needs (the commit's pre-check `diff` included)
    /// and no listing of `S/config`: its bytes were equal before and after.
    @Test func readCallsStartNoListing() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try "z\n".write(toFile: f.repo + "/z.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "z.txt"])
        let (status, commit) = try await f.scope {
            (try await f.runner.run(["status"], in: f.repo), try await f.runner.run(["commit", "-m", "z"], in: f.repo))
        }
        #expect(status.ok && commit.ok, "\(commit.stderr)")
        #expect(f.calls(verb: "status").count == 1)
        #expect(f.calls(verb: "commit").count == 1)
        #expect(f.calls(verb: "diff").count == 1)
        #expect(Self.profileListings(f).isEmpty)
    }

    /// A config-writing call lists `S/config` before the spawn for its journal; when its bytes did not change, no
    /// after-listing runs and LOG18 says what an empty replay says.
    @Test func configWritingCallListsOnceWhenNothingChanged() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        let listings = Self.profileListings(f)
        #expect(listings.count == 1)
        #expect(listings.first.flatMap(Self.listedFile) == f.profileMain + "/config")
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replayed=0 replay=none ")
        })
    }

    @Test func changedProfileConfigIsListedAndReplayed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) {
            try await f.runner.run(["remote", "add", "origin", "https://example.invalid/repo.git"], in: f.repo)
        }
        #expect(result.ok, "\(result.stderr)")
        // Two listings of `S/config` (before, for the journal, and after). The three-way rule now reads `<C>/config` under
        // its lock, from the replay's own copy in the data root (fix round 3, item 6): no copy is made in `S`.
        let files = Self.profileListings(f).compactMap(Self.listedFile)
        #expect(files.filter { $0 == f.profileMain + "/config" }.count == 2)
        #expect(files.count == 2)
        let left = try FileManager.default.contentsOfDirectory(atPath: f.profileMain)
        #expect(!left.contains { $0.hasPrefix(".replay-before-") })
        #expect(f.repositoryConfig.contains("[remote \"origin\"]"))
        #expect(f.repositoryConfig.contains("https://example.invalid/repo.git"))
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replay=ok ") })
    }

    /// Review 5, S3(b): a verb outside the config-writing list that writes `S/config` anyway is never replayed into the
    /// real config (nothing is listed for it either); one line marks it as unexpected. Protects `finishAfterCall`'s
    /// non-journaled branch (formerly a replay after the fact) and `prepareHardened`'s listing only for config-writing calls.
    @Test func unexpectedConfigWriteByAReadVerbIsLoggedNotReplayed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction("status", "'\(f.realGit)' config --file \"$GIT_COMMON_DIR/config\" branch.unexpected.remote origin")
        let capture = HostGitLogCapture()
        let before = f.repositoryConfig
        let result = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.repositoryConfig == before)
        #expect(!f.repositoryConfig.contains("[branch \"unexpected\"]"))
        #expect(Self.profileListings(f).isEmpty)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        #expect(capture.lines.contains { $0.line == "hostgit.profile.replay repo=\(hash) verb=status unexpected=1" })
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") })
    }

    /// `S/config` that cannot be read after a call that is not config-writing (here replaced by a link while git runs):
    /// nothing is listed, nothing replayed, nothing logged as unexpected, and the real config is untouched.
    @Test func unreadableProfileConfigOfAReadVerbIsNeverReplayed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.setAction(
            "status",
            "mv \"$GIT_COMMON_DIR/config\" \"$GIT_COMMON_DIR/config.real\" && ln -s config.real \"$GIT_COMMON_DIR/config\"")
        let capture = HostGitLogCapture()
        let before = f.repositoryConfig
        let result = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        #expect(Self.profileListings(f).isEmpty)
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.profile.replay ") })
        #expect(f.repositoryConfig == before)
    }

    // MARK: Review 5, S3 and N7: the replay

    /// S3(a): `worktree add <path> <branch>` without `-b`, where only `origin/<branch>` exists, makes git create the branch
    /// and write its upstream into `S/config`; the call is journaled before the spawn and its upstream replayed. Protects
    /// `HostGitArgs.isConfigWriting`'s `worktree add` (every form).
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func worktreeAddGuessIsJournaledAndReplayed() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["remote", "add", "origin", "https://example.invalid/repo.git"])
        try f.plain(["update-ref", "refs/remotes/origin/feat", "HEAD"])
        let journal = f.dataRoot.path + "/host-git/journal/" + HostGitProfile.repositoryKey(commonDirectory: f.common)
        try f.setAction("worktree", "[ -f '\(journal)' ] && echo journaled >> '\(f.marker)'")
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) {
            try await f.runner.run(["worktree", "add", "-q", f.agent + "/feat-wt", "feat"], in: f.repo)
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(((try? String(contentsOfFile: f.marker, encoding: .utf8)) ?? "") == "journaled\n")
        #expect(f.repositoryConfig.contains("[branch \"feat\"]"))
        #expect(!capture.lines.contains { $0.line.contains("unexpected=1") })
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replay=ok ") })
        #expect(!FileManager.default.fileExists(atPath: journal))
    }

    /// S3(c): during a config-writing call another process refreshed `S/config` (a new `remote.origin.url`) and the user
    /// then changed that key again in `<C>/config`; git itself set an upstream. The replay applies git's own change (the
    /// upstream lands in `<C>/config`) and leaves the user's later value alone, and the answer is `lost`: since round 6i
    /// `contradicted > 0` makes it so even though the call's own change applied (H3-D204; for `remote`/`config` the app
    /// then says so with M51, "or saved only part of it"). Protects `replayAgainstRepository`'s three-way step.
    @Test func replayNeverRevertsALaterChangeToTheSameKey() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        try f.plain(["remote", "add", "origin", "https://example.invalid/original.git"])
        let profileConfig = "\"$GIT_COMMON_DIR/config\""
        try f.setAction("checkout", [
            "'\(f.realGit)' config --file \(profileConfig) branch.other.remote origin",
            "'\(f.realGit)' config --file \(profileConfig) remote.origin.url https://example.invalid/refreshed.git",
            "'\(f.realGit)' config --file '\(f.common)/config' remote.origin.url https://example.invalid/later.git",
        ].joined(separator: "; "))
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        let url = try f.plain(["config", "remote.origin.url"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(url == "https://example.invalid/later.git")
        #expect(f.repositoryConfig.contains("[branch \"other\"]"))
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replayed=1 replay=lost ")
        })
    }

    /// N7: a key carried only from the user's own files (`http.*`) that git wrote into `S/config` during a config-writing
    /// call never reaches `<C>/config`. Protects `HostGitReplayKeys.isCarriedFromRepository` in the replay.
    @Test func replayNeverCopiesAUserFilesOnlyKey() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        try f.setAction("checkout", "'\(f.realGit)' config --file \"$GIT_COMMON_DIR/config\" http.sslVerify false")
        let result = try await f.scope { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        #expect(!f.repositoryConfig.lowercased().contains("[http]"))
    }

    // MARK: Review 2, M1: the identity baseline

    /// The baseline is taken right after `resolve`: a swap made during the first await after it (here the user-program
    /// probe, `config --show-origin …`, replaces `<C>/logs` with another real directory) is seen before the spawn. The call
    /// is refused as quarantined and `status` never starts. Protects `prepareHardened`'s `earlyIdentity` (with the identity
    /// taken late, the swapped `logs` was the baseline and nothing was seen).
    @Test func baselineTakenRightAfterResolve() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let logs = f.common + "/logs"
        try f.setAction("--show-origin", "[ -d '\(logs).moved' ] || { mv '\(logs)' '\(logs).moved' && mkdir '\(logs)'; }")
        let capture = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: capture) { try await f.runner.run(["status"], in: f.repo) }
            Issue.record("expected the quarantine")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(FileManager.default.fileExists(atPath: logs + ".moved"), "the swap did not happen")
        #expect(f.calls(verb: "status").isEmpty)
        #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=status what=child-identity") })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common)))
    }

    /// The comparison right before the spawn, after the last await (the DEBUG hook places the swap there): the work tree
    /// replaced by a link. No spawn on any of the three paths; LOG3, quarantine, LOG6, M5 and LOG18 `replay=lost`, as after
    /// a call. Protects `checkBeforeSpawn` and its three call sites.
    @Test func swapBeforeTheSpawnIsRefusedOnEveryPath() async throws {
        for path in ["run", "runRedirected", "runStreamingInput"] {
            let f = try Fixture()
            defer { f.cleanup() }
            let repo = f.repo
            let swap: @Sendable (String) -> Void = { verb in
                guard verb == "ls-files", !FileManager.default.fileExists(atPath: repo + ".moved") else { return }
                try? FileManager.default.moveItem(atPath: repo, toPath: repo + ".moved")
                try? FileManager.default.createSymbolicLink(atPath: repo, withDestinationPath: repo + ".moved")
            }
            let capture = HostGitLogCapture()
            do {
                try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
                    try await f.scope(capture: capture) {
                        switch path {
                        case "run": _ = try await f.runner.run(["ls-files"], in: repo)
                        case "runRedirected": _ = try await f.runner.runRedirected(["ls-files"], in: repo)
                        default: _ = try await f.runner.runStreamingInput(["ls-files"], in: repo) { _ in }
                        }
                    }
                }
                Issue.record("\(path): expected the quarantine")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
            }
            #expect(f.calls(verb: "ls-files").isEmpty, "\(path) spawned")
            #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("what=worktree-identity") })
            #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.quarantine ") })
            #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replay=lost") })
            #expect(capture.notices.contains { $0.kind == .identityChanged && $0.commonDirectory == f.common })
        }
    }

    /// An identity that can no longer be taken right before the spawn (`<C>/config` replaced by a directory, which the
    /// comparison of identities and step 5b's name lists do not look at but the shape check does) is a change too:
    /// `what=common-identity`, no spawn. A config-writing call's journal entry is cleared. Protects `checkBeforeSpawn`'s
    /// `identity(of:) == nil` branch.
    /// Since step 5b (the identity of a repository inside a root carries C's named children), `<C>/HEAD` replaced by a
    /// link is found by the comparison itself, as `what=child-identity`, before the identity-nil branch is asked
    /// (h3-round-6c-1, E8): that swap is kept as the second case and states the step-5b rule.
    @Test func shapeLostBeforeTheSpawnIsAChange() async throws {
        for (target, what) in [("config", "common-identity"), ("HEAD", "child-identity")] {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.plain(["branch", "other"])
            let entry = f.common + "/" + target
            let swap: @Sendable (String) -> Void = { verb in
                guard verb == "checkout", !FileManager.default.fileExists(atPath: entry + ".real") else { return }
                try? FileManager.default.moveItem(atPath: entry, toPath: entry + ".real")
                if target == "HEAD" {
                    try? FileManager.default.createSymbolicLink(atPath: entry, withDestinationPath: "HEAD.real")
                } else {
                    try? FileManager.default.createDirectory(atPath: entry, withIntermediateDirectories: false)
                }
            }
            let capture = HostGitLogCapture()
            await #expect(throws: HostGitRefusal.self, "\(target)") {
                try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
                    try await f.scope(capture: capture) { _ = try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
                }
            }
            #expect(f.calls(verb: "checkout").isEmpty, "\(target)")
            #expect(capture.lines.contains { $0.line.hasSuffix("verb=checkout what=\(what)") },
                    "\(target): \(capture.lines.map(\.line))")
            let journal = f.dataRoot.path + "/host-git/journal/" + HostGitProfile.repositoryKey(commonDirectory: f.common)
            #expect(!FileManager.default.fileExists(atPath: journal), "\(target)")
        }
    }

    // MARK: Review 2, M3: calls without a location inside an agent-writable root

    /// Inside an agent-writable root, a call the resolver gives no location is spawned only for `clone` and `init`: a
    /// `version` there gets "no repository" without a spawn; outside every root it runs. Protects `HostGitNoLocationRule`'s
    /// closed verb rule.
    @Test func noLocationCallInsideARootSpawnsOnlyCloneAndInit() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let inside = f.agent + "/empty"
        let outside = f.scratch + "/outside"
        for folder in [inside, outside] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let capture = HostGitLogCapture()
        do {
            let result = try await f.scope(capture: capture) {
                try await f.runner.run(["version", "--build-options"], in: inside)
            }
            #expect(result.status == 128)
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .location(.noRepository, repositoryHash: nil))
        }
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=version reason=no-repository") })
        let outsideResult = try await f.scope { try await f.runner.run(["version", "--build-options"], in: outside) }
        #expect(outsideResult.ok)
        let versions = f.calls(verb: "version")
        #expect(versions.count == 1)
        #expect(versions.allSatisfy { $0.cwd == outside })
        // `clone` is spawned there, with no location of its own (here it fails: the file transport is not allowed).
        let bare = try f.bareRemote()
        _ = try await f.scope { try await f.runner.run(["clone", "-q", bare, "copy"], in: inside) }
        #expect(f.calls(verb: "clone").count == 1)
        #expect(f.calls(verb: "clone").first?.env["GIT_DIR"] == nil)
    }

    /// `init` inside a root gets `GIT_DIR=<cwd>/.git` explicitly and creates the same repository as plain `init` (checked
    /// with real git in the fix note). Protects the `GIT_DIR` set in `prepareHardened`.
    @Test func initInsideARootGetsAnExplicitGitDir() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) {
            try await f.runner.run(["init", "-q", "-b", "trunk"], in: folder)
        }
        #expect(result.ok, "\(result.stderr)")
        // What an honest `init` makes passes the after-call check (no `commondir`, no link at two levels).
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.location.changed ") })
        // Integration round 5a (class T): since round 6e (E-fd section 3) `init` runs with the walked folder held as its
        // working directory and `GIT_DIR` relative to it (`.git`), no longer the absolute path.
        #expect(f.calls(verb: "init").first?.env["GIT_DIR"] == ".git")
        #expect(try String(contentsOfFile: folder + "/.git/HEAD", encoding: .utf8) == "ref: refs/heads/trunk\n")
        let config = try String(contentsOfFile: folder + "/.git/config", encoding: .utf8)
        #expect(!config.contains("worktree"))
        #expect(config.contains("bare = false"))
    }

    /// `init` where `<cwd>/.git` is a pointer file naming another repository, or a link: refused before the spawn (git
    /// follows a `.git` file even with `GIT_DIR` set, and would re-initialise the repository it names). Also the forms the
    /// app never issues. Protects `HostGitNoLocationRule.check`'s `lstat` and its closed list of `init` forms.
    @Test func initOverAPointerOrALinkIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let victim = try f.makeRepository("victim")
        let victimConfig = try String(contentsOfFile: victim + "/.git/config", encoding: .utf8)
        let planted = f.agent + "/planted"
        let linked = f.agent + "/linked"
        let elsewhere = f.scratch + "/elsewhere"
        for folder in [planted, linked, elsewhere] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "gitdir: \(victim)/.git\n".write(toFile: planted + "/.git", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: linked + "/.git", withDestinationPath: elsewhere)
        for folder in [planted, linked] {
            do {
                _ = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
                Issue.record("expected a refusal")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
            }
        }
        let fresh = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: fresh, withIntermediateDirectories: true)
        for args in [["init", "-q", "sub"], ["init", "--template=" + f.agent, "-q"], ["-C", "sub", "init"]] {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: fresh) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "init"))
            }
        }
        #expect(f.calls(verb: "init").isEmpty)
        #expect(try String(contentsOfFile: victim + "/.git/config", encoding: .utf8) == victimConfig)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    /// A `.git` pointer planted while `init` runs (here by the recording git, just before the real one). Protects
    /// `finishNoLocationAfterCall`'s `init` branch.
    ///
    /// Round 6f (class T, review RA S2-1, H3-D124; restated by W1): git now runs in the app's staging folder outside every
    /// root, so it never meets the pointer (round 6e: git followed it, and the after-call check reported `what=commondir`
    /// with an `identityChanged` notice and returned git's result). The `.git` git made is moved into the folder by a
    /// rename that never replaces an entry: the planted pointer is there, so nothing is moved, the staged repository is
    /// removed, and the call throws M31 (`setupDestinationReplaced(.initialise)`, after the call). The record is still made,
    /// by M31's path: LOG3 `what=worktree-identity`, the would-be repository quarantined, the `setupReplaced` notice for
    /// the folder. The agent's pointer is left exactly as written, never adopted as a repository, and the victim it names
    /// is untouched.
    @Test func initPointerPlantedDuringTheCallIsReported() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let victim = try f.makeRepository("victim")
        let victimConfig = try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config"))
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try f.setAction("init", "printf 'gitdir: %s\\n' '\(victim)/.git' > '\(folder)/.git'")
        let capture = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: capture) { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            Issue.record("expected M31: the pointer was found where the repository was to be moved")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.initialise, _, false) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(f.calls(verb: "init").count == 1)
        #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=init what=worktree-identity") })
        #expect(capture.notices.contains { $0.kind == .setupReplaced && $0.workTree == folder })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")))
        #expect(try String(contentsOfFile: folder + "/.git", encoding: .utf8) == "gitdir: \(victim)/.git\n")
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config")) == victimConfig)
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
    }

    // MARK: Review 5, N12: the probe's argv set

    /// The probe runs any argv as an inert query, so its set is closed: the forms its callers use pass, anything else
    /// (another verb, a `config` write without `--file`, a global option) does not. Protects `HostGitArgs.isProbeForm`;
    /// fix round 3 narrowed the `--file` forms to the listing and the replay's five writes (delta review 5, N10) and
    /// dropped `rev-parse --show-object-format` (item 4: the stash gate no longer asks the repository's config).
    @Test func probeArgvSetIsClosed() {
        let accepted: [[String]] = [
            ["config", "--file", "/x/config", "--null", "--list"],
            ["config", "--file", "/x/copy", "--replace-all", "remote.origin.url", "u"],
            ["config", "--file", "/x/copy", "--add", "remote.origin.fetch", "-x"],
            ["config", "--file", "/x/copy", "--unset-all", "branch.main.remote"],
            ["config", "--file", "/x/copy", "--rename-section", "remote.a", "remote.b"],
            ["config", "--file", "/x/copy", "--remove-section", "remote.a"],
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--list"],
            ["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp", "^credential\\."],
            // Round 6g (decision a1, H3-D133 revised): the global listing in the work tree (exactly this form) and the
            // programs probe's repository part without includes.
            ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"],
            ["config", "--no-includes", "--show-scope", "--show-origin", "-z", "--get-regexp", "^user\\."],
        ]
        let refused: [[String]] = [
            ["status"], ["rev-parse", "HEAD"], ["config", "remote.origin.url", "u"], ["config", "--add", "a.b", "c"],
            ["config", "--list", "--edit"], ["-c", "a.b=c", "config", "--list"], ["log", "-1"], [],
            ["rev-parse", "--show-object-format"],
            ["config", "--file", "/x/config", "--edit"], ["config", "--file", "/x/config", "--includes", "--list"],
            ["config", "--file", "/x/config", "--null", "--list", "--includes"], ["config", "--file", "/x/config"],
            ["config", "--null", "--list", "--file", "/x/config"],
            ["config", "--file", "/x/copy", "--replace-all", "k"],
            // Round 6g: no other form with `--global` or `--system` (order, extra or missing words, writes).
            ["config", "--global", "--list"], ["config", "--system", "--list"],
            ["config", "--global", "--show-scope", "--includes", "--show-origin", "-z", "--list"],
            ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list", "--edit"],
            ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--get-regexp", "x"],
            ["config", "--system", "--includes", "--show-scope", "--show-origin", "-z", "--list"],
            ["config", "--global", "--add", "a.b", "c"],
        ]
        for args in accepted { #expect(GitRunner.HostGitTestHooks.probeAccepts(args), "\(args)") }
        for args in refused { #expect(!GitRunner.HostGitTestHooks.probeAccepts(args), "\(args)") }
    }

    // MARK: Fix round 3, item 1: `init` only where `.git` does not exist

    /// Delta review 5, MF1 (with test 1 of its list): a `.git` that is a real directory is the agent's. Holding only a
    /// `commondir` that names a bare repository outside the root, or a `hooks` link to an outside folder, or nothing at all,
    /// it is refused before the spawn; `--bare` is not accepted inside a root; and a call whose working directory lies
    /// outside every root but that names a directory inside one (an operand, `--bare <dir>`, `-C`) is refused too. The bare
    /// repository's config stays byte-identical and the outside folder empty. Protects `HostGitNoLocationRule.check`'s
    /// `entry == .missing`, the closed `InitArguments.isAppForm` without `--bare`, and the rule on named directories.
    @Test func initOverARealGitDirectoryIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bare = f.scratch + "/victim.git"
        try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
        try f.plainIn(bare, ["init", "-q", "--bare"])
        let bareConfig = try Data(contentsOf: URL(fileURLWithPath: bare + "/config"))
        let outside = f.scratch + "/outside-hooks"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)

        let withCommondir = f.agent + "/with-commondir"
        let withHooksLink = f.agent + "/with-hooks-link"
        let withEmptyGit = f.agent + "/with-empty-git"
        for folder in [withCommondir, withHooksLink, withEmptyGit] {
            try FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
        }
        try "\(bare)\n".write(toFile: withCommondir + "/.git/commondir", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: withHooksLink + "/.git/hooks", withDestinationPath: outside)
        for folder in [withCommondir, withHooksLink, withEmptyGit] {
            do {
                _ = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
                Issue.record("expected a refusal in \((folder as NSString).lastPathComponent)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
            }
        }

        // `--bare` inside a root, by working directory and with `commondir` beside it.
        let bareHere = f.agent + "/bare-here.git"
        try FileManager.default.createDirectory(atPath: bareHere, withIntermediateDirectories: true)
        try "\(bare)\n".write(toFile: bareHere + "/commondir", atomically: true, encoding: .utf8)
        // By argument: the working directory outside every root, the directory the call creates inside one.
        let outsideCwd = f.scratch + "/cwd-outside"
        try FileManager.default.createDirectory(atPath: outsideCwd, withIntermediateDirectories: true)
        let cases: [([String], String)] = [
            (["init", "-q", "--bare"], bareHere),
            (["init", "-q", f.agent + "/by-operand"], outsideCwd),
            (["init", "-q", "--bare", bareHere], outsideCwd),
            (["-C", f.agent + "/by-dash-c", "init", "-q"], outsideCwd),
            (["init", "-q", "--separate-git-dir=" + f.agent + "/separate", f.scratch + "/plain-target"], outsideCwd),
        ]
        try FileManager.default.createDirectory(atPath: f.agent + "/by-dash-c", withIntermediateDirectories: true)
        for (args, cwd) in cases {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: cwd) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "init"), "\(args)")
            }
        }
        #expect(f.calls(verb: "init").isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: bare + "/config")) == bareConfig)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.agent + "/by-operand"))

        // Outside every root, a directory named outside every root: as before.
        let fine = try await f.scope { try await f.runner.run(["init", "-q", f.scratch + "/plain-new"], in: outsideCwd) }
        #expect(fine.ok, "\(fine.stderr)")
    }

    /// The check right before the spawn (the DEBUG hook plants a real `.git` directory with a `commondir` after the
    /// rule accepted an absent one): no spawn, the refusal of the check before it. Protects `checkBeforeSpawn`'s
    /// `changedBeforeSpawn` (with the former `!= .other` a real directory passed).
    @Test func gitDirectoryPlantedBeforeTheInitSpawnIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let victim = try f.makeRepository("victim")
        let victimConfig = try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config"))
        let folder = f.agent + "/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let plant: @Sendable (String) -> Void = { verb in
            guard verb == "init" else { return }
            try? FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
            try? "\(victim)/.git\n".write(toFile: folder + "/.git/commondir", atomically: true, encoding: .utf8)
        }
        do {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(plant) {
                try await f.scope { _ = try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
        }
        #expect(f.calls(verb: "init").isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim + "/.git/config")) == victimConfig)
    }

    /// Delta review 5, SF1 (test 2 of its list) and item 1's after-call check: what the recording git leaves after an
    /// `init` that exited 0 (`.git` removed again; a `hooks` link; a `commondir` file; a link one level down, at
    /// `refs/heads`) is a change: LOG3 with its `what=`, the would-be repository `<cwd>/.git` quarantined, M5. Protects
    /// `finishNoLocationAfterCall` and `HostGitDirectoryScan.planted` (before, only a `.git` that was not a directory was
    /// reported).
    ///
    /// Round 6f (class T, review RA S2-1, H3-D124; restated by W1): git runs in the staging folder, so `$GIT_DIR` (the
    /// relative `.git`) is the STAGED repository and each plant lands there, outside every root. The record is unchanged
    /// (LOG3 with its `what=`, the quarantine, `identityChanged` for the folder), but the call no longer returns git's
    /// result: the staged repository is removed, never moved in, and the call throws M31 (after the call). Nothing appears
    /// at `<folder>/.git`, no link was followed (the outside folder is still there and empty), and the staging folder is
    /// empty again.
    @Test func initLeftOtherThanAnHonestGitDirectoryIsReported() async throws {
        let cases: [(name: String, script: String, what: String)] = [
            ("removed", "rm -rf \"$GIT_DIR\"", "common-identity"),
            ("hooks", "rm -rf \"$GIT_DIR/hooks\" && ln -s OUTSIDE \"$GIT_DIR/hooks\"", "child-identity"),
            ("commondir", "echo OUTSIDE > \"$GIT_DIR/commondir\"", "commondir"),
            ("refs-heads", "rm -rf \"$GIT_DIR/refs/heads\" && ln -s OUTSIDE \"$GIT_DIR/refs/heads\"", "child-identity"),
        ]
        for item in cases {
            let f = try Fixture()
            defer { f.cleanup() }
            let outside = f.scratch + "/outside"
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            let folder = f.agent + "/fresh"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // The real `init` first, then the plant, then exit 0 without running git again.
            let script = item.script.replacingOccurrences(of: "OUTSIDE", with: "'\(outside)'")
            try f.setAction("init", "'\(f.realGit)' \"$@\" >/dev/null 2>&1; \(script); exit 0")
            let capture = HostGitLogCapture()
            do {
                _ = try await f.scope(capture: capture) {
                    try await f.runner.run(["init", "-q", "-b", "main"], in: folder)
                }
                Issue.record("\(item.name): expected M31")
            } catch let refusal as HostGitRefusal {
                guard case .setupDestinationReplaced(.initialise, _, false) = refusal else {
                    Issue.record("\(item.name): unexpected refusal \(refusal)")
                    continue
                }
            }
            #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=init what=\(item.what)") },
                    "\(item.name)")
            #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.quarantine ") }, "\(item.name)")
            #expect(capture.notices.contains { $0.kind == .identityChanged && $0.workTree == folder }, "\(item.name)")
            #expect(HostGitQuarantine.contains(
                repositoryHash: HostGitProfile.repositoryKey(commonDirectory: folder + "/.git")), "\(item.name)")
            #expect(!FileManager.default.fileExists(atPath: folder + "/.git"), "\(item.name)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "\(item.name)")
            let staging = f.dataRoot.path + "/host-git/staging"
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty, "\(item.name)")
        }
    }

    // MARK: Fix round 3, item 2: `clone`'s destination

    /// Delta review 5, N6: inside a root, a destination that exists (a link to an empty outside folder, an empty real
    /// directory) or lies below a linked folder is refused before the spawn; forms that move the repository, and a clone
    /// with no destination, are refused; a working directory outside every root with a destination inside one is ruled
    /// the same way. No clone is spawned and the outside folder stays empty. Protects `HostGitNoLocationRule.check`'s
    /// `clone` branch and `CloneArguments`.
    @Test func cloneIntoAPlantedDestinationIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = "https://example.invalid/repo.git"
        let outside = f.scratch + "/outside-empty"
        let outsideCwd = f.scratch + "/cwd-outside"
        let inside = f.agent + "/clones"
        for folder in [outside, outsideCwd, inside, inside + "/empty"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: inside + "/linked", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: inside + "/below", withDestinationPath: outside)
        let pointerCases: [([String], String)] = [
            (["clone", "-q", source, "linked"], inside),
            (["clone", "-q", source, inside + "/empty"], inside),
            (["clone", "-q", source, "below/copy"], inside),
            (["clone", "--branch", "main", source, inside + "/linked"], outsideCwd),
        ]
        for (args, cwd) in pointerCases {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: cwd) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                // Round 6j (S6i-1, H3-D188; class T): a refusal with no repository carries the route key of its working
                // directory: outside every agent-writable folder the key says so (the route is withheld), inside none.
                let expectedKey: String? = cwd == outsideCwd ? "route:outside-agent-folders" : nil
                #expect(refusal == .location(.pointerMismatch, repositoryHash: expectedKey), "\(args)")
            }
        }
        let formCases: [([String], String)] = [
            (["clone", "-q", source], inside),
            (["clone", "--bare", source, "copy.git"], inside),
            (["clone", "--separate-git-dir=" + outside + "/g", source, "copy"], inside),
            (["clone", "--templ=" + outside, source, "copy"], inside),
            (["-C", inside, "clone", "-q", source, "copy"], outsideCwd),
        ]
        for (args, cwd) in formCases {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: cwd) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "clone"), "\(args)")
            }
        }
        #expect(f.calls(verb: "clone").isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)
    }

    /// The destination after the call: a link planted at it while `clone` runs (here by the recording git, which then
    /// exits 0 without cloning) is a change: LOG3 `verb=clone what=worktree-identity`, `<destination>/.git` quarantined,
    /// M5. An honest local clone into a fresh destination is not reported. Protects `finishNoLocationAfterCall`'s `clone`
    /// branch (before, nothing was checked after a clone).
    ///
    /// Round 6f (class T, review RA S1-1/S3-1, H3-D124; restated by W1): the honest clone runs in the staging folder and is
    /// moved to `copy` (same expectations). In the planted case the destination does not exist while git runs (the clone
    /// is staged), so the action's `mv` finds nothing and its link lands at the name; git then exits 0 having cloned
    /// nothing. The staged result is checked first (no `.git`: LOG3 `what=common-identity`, quarantine, `identityChanged`
    /// for the destination), then, instead of returning git's result (round 6e), the call throws M31 (after the call),
    /// whose record adds LOG3 `what=worktree-identity`. Nothing was moved through the agent's link: it is left as it is,
    /// the outside folder stays empty, and the staging folder is empty again.
    ///
    /// Round 6g (class T, review RA, RA-T2; H3-D124 revised): that planted case threw from the staged `.git` check, before
    /// the move, so it no longer showed that the MOVE refuses a filled name (the link case is
    /// `HostGitDescriptorSpawnTests.cloneDestinationSwappedForALinkLeavesTheVictimEmpty`). Now git really clones in the
    /// staging folder, and right before the move (`beforeSetupMove`) a file is put into the placeholder that reserves the
    /// destination: the plain rename refuses a non-empty folder, so the call throws M31 after the call (LOG3
    /// `what=worktree-identity` only: the staged clone itself was what git makes, so no `common-identity`), quarantines
    /// `<destination>/.git`, leaves the planted file exactly as it was, and the staging folder is empty again.
    @Test func cloneDestinationAfterTheCallIsChecked() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let bare = try f.bareRemote()
        try f.plain(["push", "-q", "origin", "main"])
        let inside = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        let honest = HostGitLogCapture()
        let cloned = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await f.scope(capture: honest) { try await f.runner.run(["clone", "-q", bare, "copy"], in: inside) }
        }
        #expect(cloned.ok, "\(cloned.stderr)")
        #expect(FileManager.default.fileExists(atPath: inside + "/copy/.git/HEAD"))
        #expect(!honest.lines.contains { $0.line.hasPrefix("hostgit.location.changed ") })

        // Round 6g (class T, RA-T2): the plant goes into the placeholder right before the move.
        let planted = inside + "/swapped"
        let plant: @Sendable (String) -> Void = { finalPath in
            guard finalPath == planted else { return }
            // Integration 6c (class T): since round 6h (X6g-4) the placeholder is mode 0500; the agent makes it writable
            // first, as it can (it is the same user), then puts its file in.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: planted)
            try? "the agent's\n".write(toFile: planted + "/agent.txt", atomically: false, encoding: .utf8)
        }
        let capture = HostGitLogCapture()
        do {
            _ = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(plant) {
                    try await f.scope(capture: capture) {
                        try await f.runner.run(["clone", "-q", bare, "swapped"], in: inside)
                    }
                }
            }
            Issue.record("expected M31: the destination's placeholder was filled before the move")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(!capture.lines.contains { $0.line.hasSuffix("verb=clone what=common-identity") })
        #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=clone what=worktree-identity") })
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: inside + "/swapped/.git")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: planted) == ["agent.txt"])
        #expect(try String(contentsOfFile: planted + "/agent.txt", encoding: .utf8) == "the agent's\n")
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
    }

    // MARK: Fix round 3, item 3: the comparison right before git-lfs

    /// Delta review 5, SF2 (test 5 of its list): a swap that happens after the comparison before the LFS step and before
    /// git-lfs is spawned (here placed by the DEBUG hook at its second call for this push: in the fixed runner, the one
    /// inside the LFS step; before the fix, the one after the step, when git-lfs had already run) spawns no git-lfs and no
    /// git; the call is quarantined. Protects `lfsPushStep`'s `checkBeforeSpawn` right before `collect`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func swapBeforeTheGitLFSSpawnSpawnsNoGitLFS() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["config", "filter.lfs.clean", "git-lfs clean -- %f"])
        try f.plain(["config", "filter.lfs.required", "true"])
        try f.plain(["remote", "add", "origin", "https://example.invalid/repo.git"])
        try FileManager.default.createDirectory(atPath: f.common + "/lfs", withIntermediateDirectories: true)
        let lfsDir = f.scratch + "/lfsbin"
        try FileManager.default.createDirectory(atPath: lfsDir, withIntermediateDirectories: true)
        try f.writeScript(lfsDir + "/git-lfs", "#!/bin/sh\nprintf 'LFS %s\\n' \"$*\" >> '\(f.log)'\nexit 0\n")
        let logs = f.common + "/logs"
        let counter = HookCounter()
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "push", counter.next() == 2 else { return }
            try? FileManager.default.moveItem(atPath: logs, toPath: logs + ".moved")
            try? FileManager.default.createDirectory(atPath: logs, withIntermediateDirectories: true)
        }
        let capture = HostGitLogCapture()
        do {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
                try await HostGitLFS.$testSearchPath.withValue([lfsDir]) {
                    try await f.scope(capture: capture) {
                        _ = try await f.runner.run(["push", "origin", "main"], in: f.repo, timeout: 60)
                    }
                }
            }
            Issue.record("expected the quarantine")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect(FileManager.default.fileExists(atPath: logs + ".moved"), "the swap did not happen")
        let text = (try? String(contentsOfFile: f.log, encoding: .utf8)) ?? ""
        #expect(!text.contains("LFS "), "git-lfs was spawned after the swap")
        #expect(f.calls(verb: "push").isEmpty)
        #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=push what=child-identity") })
    }

    // MARK: Fix round 3, item 4: the stash gate's object format

    /// Delta review 4, SC (test 4 of its list): a probe of the repository's config that answers `sha256` for this SHA-1
    /// repository changes nothing: the gate takes the format from `S/config`, and the honest stash on the checked copy runs.
    /// Before the fix the probe's answer made the copy unparsable and the stash was refused as "may hold a gitlink".
    @Test func stashGateTakesTheFormatFromTheProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try "changed\n".write(toFile: f.repo + "/README.md", atomically: true, encoding: .utf8)
        try f.setAction("--show-object-format", "echo sha256; exit 0")
        let runner = f.runner
        let repo = f.repo
        let trust = f.trust()
        let dataRoot = f.dataRoot
        let result = try await f.scope {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: trust, dataRoot: dataRoot,
                probe: { arguments, cwd in try await runner.checked(arguments, in: cwd) }
            ) { (indexPath, _) -> GitCommandResult in
                try await runner.run(["stash", "push", "-q", "-m", "format"], in: repo, env: ["GIT_INDEX_FILE": indexPath])
            }
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.calls(verb: "stash").count == 1)
        #expect(!f.calls(verb: "rev-parse").contains { $0.args.contains("--show-object-format") })
    }

    // MARK: Fix round 3, item 5: the merge gate

    /// This round's finding (`h3-c-fix-2.md`, F1): a non-fast-forward `merge` (and `--squash`, and `pull`) runs `git stash
    /// create` first, which runs `git status` inside a populated submodule under the submodule's own config, whose clean
    /// filter here leaves a marker. Through the runner such a call is refused before the spawn when the index holds a
    /// gitlink (LOG2 `merge-gitlink`, the stash gate's refusal and notice), and no marker appears; `merge --ff-only` goes
    /// through. The control at the end, plain git's own merge, leaves the marker. Protects the merge gate
    /// (`HostGitArgs.startsStatusInSubmodules`, `submoduleIndexGate`).
    @Test func mergeWithASubmoduleEntryIsRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let source = try f.makeRepository("subsource")
        try f.plain(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, "sm"])
        try f.plain(["commit", "-qm", "add sm"])
        try f.plain(["config", "-f", ".gitmodules", "submodule.sm.ignore", "none"])
        try f.plain(["commit", "-qam", "ignore none"])
        let sub = f.repo + "/sm"
        _ = try f.plainIn(sub, ["config", "filter.m.clean", "sh -c 'echo ran >> \(f.marker); cat'"])
        try "* filter=m\n".write(toFile: sub + "/.gitattributes", atomically: true, encoding: .utf8)
        // `other` diverges from `main` (a merge of it is never a fast-forward); `ahead` is one commit past `main`.
        try f.plain(["branch", "other"])
        try f.plain(["checkout", "-q", "other"])
        try "o\n".write(toFile: f.repo + "/o.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "o.txt"])
        try f.plain(["commit", "-qm", "o"])
        try f.plain(["checkout", "-q", "main"])
        try "a\n".write(toFile: f.repo + "/a.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "a.txt"])
        try f.plain(["commit", "-qm", "a"])
        try f.plain(["checkout", "-q", "-b", "ahead"])
        try "h\n".write(toFile: f.repo + "/h.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "h.txt"])
        try f.plain(["commit", "-qm", "h"])
        try f.plain(["checkout", "-q", "main"])
        let readme = sub + "/README.md"
        func touch(_ seconds: TimeInterval) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: seconds)], ofItemAtPath: readme)
        }
        try touch(60)

        // Review 1, MF6: the gate reads the app's checked copy, the file `GIT_INDEX_FILE` names; the merges run inside
        // the wrapper, exactly as the product's merge call sites do, and the copy holds the submodule entry.
        let runner = f.runner
        let repo = f.repo
        let trust = f.trust()
        let dataRoot = f.dataRoot
        let capture = HostGitLogCapture()
        for args in [["merge", "--no-edit", "other"], ["merge", "--squash", "other"], ["merge", "--no-ff", "-m", "m", "ahead"],
                     ["merge", "--ff-only", "--no-ff", "other"], ["pull", "--no-rebase", ".", "other"]] {
            do {
                _ = try await f.scope(capture: capture) {
                    try await HostGitStaging.withCheckedIndex(
                        workTree: repo, trust: trust, dataRoot: dataRoot,
                        probe: { arguments, cwd in try await runner.checked(arguments, in: cwd) }
                    ) { (indexPath, _) -> GitCommandResult in
                        try await runner.run(args, in: repo, env: ["GIT_INDEX_FILE": indexPath])
                    }
                }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .mergeWithGitlink(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
            }
        }
        #expect(f.calls(verb: "merge").isEmpty && f.calls(verb: "pull").isEmpty)
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=merge reason=merge-gitlink") })
        #expect(capture.notices.contains { $0.kind == .mergeGitlink })
        #expect(!FileManager.default.fileExists(atPath: f.marker))
        // Without the copy the same merge is refused before anything is read (`merge-index`), with no notice.
        let bare = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: bare) { try await f.runner.run(["merge", "--no-edit", "other"], in: f.repo) }
            Issue.record("expected a refusal without the checked copy")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .verbRefusedInProfile(argument: "merge"))
        }
        #expect(bare.lines.contains { $0.line.hasSuffix("verb=merge reason=merge-index") })
        #expect(f.calls(verb: "merge").isEmpty)

        // A fast-forward the call makes certain, and `merge --abort` (nothing to abort here: git's own answer).
        let fastForward = try await f.scope { try await f.runner.run(["merge", "--ff-only", "ahead"], in: f.repo) }
        #expect(fastForward.ok, "\(fastForward.stderr)")
        _ = try await f.scope { try await f.runner.run(["merge", "--abort"], in: f.repo) }
        #expect(f.calls(verb: "merge").count == 2)
        #expect(!FileManager.default.fileExists(atPath: f.marker))

        // The control: plain git's own non-fast-forward merge runs the submodule's filter.
        try touch(120)
        try f.plain(["-c", "core.hooksPath=/dev/null", "merge", "--no-edit", "other"])
        #expect(FileManager.default.fileExists(atPath: f.marker), "the fixture does not reach the submodule's filter")
    }

    /// Without a submodule entry a non-fast-forward merge on the app's checked copy runs as before; the same merge on
    /// the repository's own index (no `GIT_INDEX_FILE`), or with an index the gate cannot name safely (a relative
    /// `GIT_INDEX_FILE`), is refused with LOG2 `merge-index` (review 1, MF6). Guards the gate's `.allowed` and
    /// `.notTheCheckedCopy`.
    @Test func mergeWithoutASubmoduleEntryRunsAsBefore() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["checkout", "-q", "-b", "other"])
        try "o\n".write(toFile: f.repo + "/o.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "o.txt"])
        try f.plain(["commit", "-qm", "o"])
        try f.plain(["checkout", "-q", "main"])
        try "a\n".write(toFile: f.repo + "/a.txt", atomically: true, encoding: .utf8)
        try f.plain(["add", "a.txt"])
        try f.plain(["commit", "-qm", "a"])
        let capture = HostGitLogCapture()
        for env in [["GIT_INDEX_FILE": "index"], [:]] {
            do {
                _ = try await f.scope(capture: capture) {
                    try await f.runner.run(["merge", "--no-edit", "other"], in: f.repo, env: env)
                }
                Issue.record("expected a refusal for \(env)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "merge"))
            }
        }
        // Both refusals are the thrown errors above; the identical LOG2 line is written once (the log deduplicates it).
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=merge reason=merge-index") })
        #expect(f.calls(verb: "merge").isEmpty)
        let runner = f.runner
        let repo = f.repo
        let trust = f.trust()
        let dataRoot = f.dataRoot
        let merged = try await f.scope {
            try await HostGitStaging.withCheckedIndex(
                workTree: repo, trust: trust, dataRoot: dataRoot,
                probe: { arguments, cwd in try await runner.checked(arguments, in: cwd) }
            ) { (indexPath, _) -> GitCommandResult in
                try await runner.run(["merge", "--no-edit", "other"], in: repo, env: ["GIT_INDEX_FILE": indexPath])
            }
        }
        #expect(merged.ok, "\(merged.stderr)")
        #expect(f.calls(verb: "merge").count == 1)
        #expect(FileManager.default.fileExists(atPath: f.repo + "/o.txt"))
        #expect(try f.plain(["status", "--porcelain"]).out.isEmpty)
    }

    // MARK: Fix round 3, item 6: the replay

    /// Delta review 5, N2 (test 7 of its list), the runner's path: another writer holds `<C>/config.lock` while git runs
    /// and, a second later, installs a new `remote.origin.url` by git's own lock protocol (rename of the lock onto
    /// `config`); git itself set an upstream and the profile holds a refreshed URL. The replay waits for the lock, then
    /// compares under it: the other writer's URL stays, the upstream lands. Before the fix the comparison was made before
    /// the wait, saw the old URL, and the replay overwrote the other writer's. Protects `applyReplay(_:before:…)`'s
    /// three-way rule under the lock.
    @Test func replayComparesUnderTheConfigLock() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        try f.plain(["remote", "add", "origin", "https://example.invalid/original.git"])
        let profileConfig = "\"$GIT_COMMON_DIR/config\""
        let common = f.common
        try f.setAction("checkout", [
            "'\(f.realGit)' config --file \(profileConfig) branch.other.remote origin",
            "'\(f.realGit)' config --file \(profileConfig) remote.origin.url https://example.invalid/refreshed.git",
            "cp '\(common)/config' '\(common)/config.lock'",
            "'\(f.realGit)' config --file '\(common)/config.lock' remote.origin.url https://example.invalid/later.git",
            "( sleep 1; mv '\(common)/config.lock' '\(common)/config' ) </dev/null >/dev/null 2>&1 &",
        ].joined(separator: "; "))
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        let url = try f.plain(["config", "remote.origin.url"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(url == "https://example.invalid/later.git")
        #expect(f.repositoryConfig.contains("[branch \"other\"]"))
        #expect(!FileManager.default.fileExists(atPath: common + "/config.lock"))
        let hash = HostGitNotices.repositoryHash(commonDirectory: common)
        #expect(capture.lines.contains {
            $0.line == "hostgit.profile.replay repo=\(hash) verb=checkout unattributed=0 contradicted=1"
        })
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replayed=1 replay=lost ")
        })
    }

    /// Delta review 5, N4 and section 5: a journaled call whose `S/config` changed with no carried change in it (here git
    /// wrote only a key that is not carried, as a re-render by another process would leave it) is logged as unattributed,
    /// and nothing reaches `<C>/config`. Protects `replayProfileConfig`'s `logUnattributed` (before: LOG18 `none`, silent).
    @Test func unattributedProfileChangeOfAJournaledCallIsLogged() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        try f.setAction("checkout", "'\(f.realGit)' config --file \"$GIT_COMMON_DIR/config\" alias.marker '!echo x'")
        let before = f.repositoryConfig
        let capture = HostGitLogCapture()
        let result = try await f.scope(capture: capture) { try await f.runner.run(["checkout", "-q", "other"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.repositoryConfig == before)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        #expect(capture.lines.contains {
            $0.line == "hostgit.profile.replay repo=\(hash) verb=checkout unattributed=1 contradicted=0"
        })
    }

    /// Delta review 5, N14 and item 6(c): a `.replay-before-*` copy an earlier build left in `S` (it may hold credentials
    /// in URLs) is removed by the next profiled call; nothing else in `S` is touched. Protects `removeStaleReplayCopies`.
    @Test func staleReplayCopiesAreRemoved() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        _ = try await f.scope { try await f.runner.run(["status"], in: f.repo) }
        let stale = f.profileMain + "/.replay-before-0123"
        try "[remote \"origin\"]\n\turl = https://user:secret@example.invalid/r.git\n".write(
            toFile: stale, atomically: true, encoding: .utf8)
        let status = try await f.scope { try await f.runner.run(["status"], in: f.repo) }
        #expect(status.ok)
        #expect(!FileManager.default.fileExists(atPath: stale))
        #expect(FileManager.default.fileExists(atPath: f.profileMain + "/config"))
    }

    // MARK: Fix round 3, item 7: `rm` without `--force`

    /// Delta review 5, MF3, the second line: `rm` without `-f`/`--force` is refused in a profile before the spawn; `rm -f`
    /// runs. Protects `RefusedForms.rm` through the runner.
    @Test func rmWithoutForceIsRefusedInAProfile() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for args in [["rm", "--cached", "-q", "--ignore-unmatch", "--", "README.md"], ["rm", "-q", "README.md"]] {
            do {
                _ = try await f.scope { try await f.runner.run(args, in: f.repo) }
                Issue.record("expected a refusal for \(args)")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .verbRefusedInProfile(argument: "rm without --force"))
            }
        }
        #expect(f.calls(verb: "rm").isEmpty)
        let forced = try await f.scope {
            try await f.runner.run(["rm", "--cached", "-f", "-q", "--", "README.md"], in: f.repo)
        }
        #expect(forced.ok, "\(forced.stderr)")
    }

    // MARK: Round 4a, item 1: the cross-process lock

    /// Delta review 5, N4. A journaled `checkout` writes an upstream into `S/config` and is held inside git (FIFOs, no
    /// sleep). Meanwhile "another app process" (`HostGitRepositoryLock.$testProcess`: its own in-process locks, the same
    /// `P/.lock`) builds the same `S`. Its byte comparison fails, so it must wait (the contention hook says so) rather than
    /// render `S/config` again. Then the call goes on, its upstream is replayed into `<C>/config`, and the other render
    /// takes it from there. Protects the runner's held lock taking `P/.lock` (`HostGitHeldRepositoryLock.acquire`) and the
    /// builder's slow path taking it (`buildOrRefresh`). Before round 4a the render ran at once and wiped the upstream
    /// (LOG18 `none`, lost).
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func renderByAnotherProcessWaitsForAJournaledCallsReplay() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        try f.plain(["remote", "add", "origin", "https://example.invalid/repo.git"])
        let ready = f.scratch + "/ready.fifo"
        let go = f.scratch + "/go.fifo"
        #expect(mkfifo(ready, 0o600) == 0 && mkfifo(go, 0o600) == 0)
        let profileConfig = "\"$GIT_COMMON_DIR/config\""
        try f.setAction("checkout", [
            "'\(f.realGit)' config --file \(profileConfig) branch.other.remote origin",
            "'\(f.realGit)' config --file \(profileConfig) branch.other.merge refs/heads/other",
            "echo ready > '\(ready)'",
            "read line < '\(go)'",
        ].joined(separator: "; "))
        let trust = f.trust()
        guard case .success(let location) = HostGitLocationResolver.checkWorkTree(f.repo, trust: trust) else {
            Issue.record("the fixture's repository did not resolve")
            return
        }
        let capture = HostGitLogCapture()
        let (events, event) = AsyncStream<String>.makeStream()
        var iterator = events.makeAsyncIterator()

        let call = Task { () async -> Result<GitCommandResult, Error> in
            let result: Result<GitCommandResult, Error>
            do {
                result = .success(try await f.scope(capture: capture) {
                    try await f.runner.run(["checkout", "-q", "other"], in: f.repo)
                })
            } catch {
                result = .failure(error)
            }
            event.yield("call-ended")
            return result
        }
        Task {
            _ = await RunnerFifo.read(ready)
            event.yield("git-started")
        }
        let first = await iterator.next()
        guard first == "git-started" else {
            RunnerFifo.unblockReader(ready)
            let ended = try? await call.value.get()
            Issue.record("the call ended before git started: \(String(describing: ended))")
            return
        }

        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            try f.plainIn(cwd, arguments).out
        }
        let render = Task { () async -> Result<HostGitReadLocation, HostGitProfileFailure> in
            let result = (try? await f.scope(capture: capture) {
                await HostGitRepositoryLock.$testProcess.withValue("other-app-process") {
                    await HostGitRepositoryFileLock.$testOnContention.withValue({ _ in event.yield("contended") }) {
                        await HostGitReadRepository.readLocation(
                            for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: false,
                            dataRoot: f.dataRoot, probe: probe)
                    }
                }
            }) ?? .failure(.buildFailed)
            event.yield("render-ended")
            return result
        }
        let second = await iterator.next()
        #expect(second == "contended", "the other process rendered S while the journaled call was in flight")
        // While it waits, `S/config` still holds what git wrote.
        let during = (try? String(contentsOfFile: f.profileMain + "/config", encoding: .utf8)) ?? ""
        #expect(during.contains("[branch \"other\"]"))

        await RunnerFifo.write(go, "go\n")
        let result = try await call.value.get()
        #expect(result.ok, "\(result.stderr)")
        let rendered = try await render.value.get()
        #expect(f.repositoryConfig.contains("[branch \"other\"]"))
        let after = (try? String(contentsOfFile: rendered.commonDirectory + "/config", encoding: .utf8)) ?? ""
        #expect(after.contains("[branch \"other\"]"))
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.after ") && $0.line.contains("replay=ok ") })
        #expect(!capture.lines.contains { $0.line.hasPrefix("hostgit.profile.busy ") })
    }

    /// A config-writing call whose `P/.lock` another process holds past the bound: refused as an unavailable profile,
    /// nothing spawned, no journal entry left, one busy line. Protects the runner's refusal when
    /// `HostGitHeldRepositoryLock.acquire` gives nil.
    @Test func configWritingCallRefusedWhenAnotherProcessHoldsTheLock() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.plain(["branch", "other"])
        _ = try await f.scope { try await f.runner.run(["status"], in: f.repo) }
        let key = HostGitProfile.repositoryKey(commonDirectory: f.common)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        let dataRoot = f.dataRoot
        try await HostGitRepositoryLock.$testProcess.withValue("other-app-process") {
            try await HostGitRepositoryLock.forRepository(hash: key).withLock(dataRoot: dataRoot, site: "other") {
                () async throws -> Void in
                try await HostGitRepositoryLock.$testProcess.withValue(nil) {
                    try await HostGitRepositoryFileLock.$testWaitBound.withValue(0.05) {
                        do {
                            _ = try await f.scope(capture: capture) {
                                try await f.runner.run(["checkout", "-q", "other"], in: f.repo)
                            }
                            Issue.record("expected the profile-unavailable refusal")
                        } catch let refusal as HostGitRefusal {
                            // Round 6d (T5), changed on purpose: another Nucleic process holding `P/.lock` is
                            // `repositoryBusy` (M26), no longer `buildFailed`.
                            #expect(refusal == .profileUnavailable(.repositoryBusy, repositoryHash: hash))
                        }
                    }
                }
            }
        }
        #expect(f.calls(verb: "checkout").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.dataRoot.path + "/host-git/journal/" + key))
        // `site=call` (the held lock); `site=build` if this call's own `S` needed a refresh first.
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.profile.busy repo=\(hash) site=") })
    }

    // MARK: Round 4a, item 2: the quarantine's key (delta review 2, D7)

    /// The set: an entry is found by its path key, by the folded path (another letter case of the same path), and on
    /// Darwin by the common directory's device and inode after any rename. A deleted and re-created repository at the
    /// same path is still found by its path key. Another repository is not. Runs on every volume. Protects
    /// `HostGitQuarantine.add(repositoryHash:commonDirectory:commonIdentity:)` and both new `contains`.
    @Test func quarantineFindsAnotherSpellingOfTheSameRepository() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        func key(_ common: String) -> String { HostGitProfile.repositoryKey(commonDirectory: common) }
        let baseline = try #require(HostGitQuarantine.identity(ofCommonDirectory: f.common))
        HostGitQuarantine.add(repositoryHash: key(f.common), commonDirectory: f.common, commonIdentity: baseline)

        let upper = f.repo + "/.GIT"
        #expect(HostGitQuarantine.contains(repositoryHash: key(upper), commonDirectory: upper))
        let other = try f.makeRepository("unrelated") + "/.git"
        #expect(!HostGitQuarantine.contains(repositoryHash: key(other), commonDirectory: other))
        let otherIdentity = HostGitQuarantine.identity(ofCommonDirectory: other)
        #expect(!HostGitQuarantine.contains(repositoryHash: key(other), commonIdentity: otherIdentity))

        // Renamed to a name that does not fold alike: found by its identity where identities count (Darwin).
        let renamed = f.agent + "/renamed"
        try FileManager.default.moveItem(atPath: f.repo, toPath: renamed)
        let moved = renamed + "/.git"
        #if canImport(Darwin)
        #expect(HostGitQuarantine.contains(repositoryHash: key(moved), commonDirectory: moved))
        #expect(HostGitQuarantine.contains(repositoryHash: key(moved), commonIdentity: baseline))
        #else
        #expect(!HostGitQuarantine.contains(repositoryHash: key(moved), commonDirectory: moved))
        #endif

        // Deleted and created again at the quarantined path: a new inode, still found by the path key.
        _ = try f.makeRepository("repo")
        #expect(HostGitQuarantine.identity(ofCommonDirectory: f.common) != baseline)
        #expect(HostGitQuarantine.contains(repositoryHash: key(f.common), commonDirectory: f.common))
    }

    /// D7 through the runner, where the volume ignores letter case (skipped elsewhere): a quarantined repository whose
    /// `.git` the agent renames to `.GIT` is still refused before any spawn. Protects the runner's `contains` by the folded
    /// path and by identity.
    @Test func quarantinedRepositoryRenamedToAnotherCaseIsStillRefused() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        guard FileManager.default.fileExists(atPath: f.repo + "/.GIT") else { return }   // the volume tells case apart
        let identity = HostGitQuarantine.identity(ofCommonDirectory: f.common)
        HostGitQuarantine.add(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common), commonDirectory: f.common,
            commonIdentity: identity)
        try FileManager.default.moveItem(atPath: f.common, toPath: f.repo + "/.git-case")
        try FileManager.default.moveItem(atPath: f.repo + "/.git-case", toPath: f.repo + "/.GIT")
        let trust = f.trust(recorded: [f.repo + "/.GIT"])
        do {
            _ = try await f.scope(trust: trust) { try await f.runner.run(["status"], in: f.repo) }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            // Fix round 6c, G6 (E6): the resolver's spelling rule (`ResolverSpelling`, round 5b) refuses `.git` found as
            // `.GIT` before the quarantine is asked (no key without a location). Either refusal comes before any spawn.
            switch refusal {
            case .quarantined, .location(.pointerMismatch, _): break
            default: Issue.record("expected the quarantine or the resolver's refusal, got \(refusal)")
            }
        }
        #expect(f.calls(verb: "status").isEmpty)

        // A rename the resolver accepts, so the quarantine's own lookup is what refuses: the whole work-tree folder renamed
        // to another case, `.git` kept, the trust recording the new spelling. The location's key is new (another path);
        // the folded path (and on Darwin C's identity) still finds the quarantined repository.
        let g = try Fixture()
        defer { g.cleanup() }
        HostGitQuarantine.add(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: g.common), commonDirectory: g.common,
            commonIdentity: HostGitQuarantine.identity(ofCommonDirectory: g.common))
        let renamed = g.agent + "/REPO"
        try FileManager.default.moveItem(atPath: g.repo, toPath: g.agent + "/repo-case")
        try FileManager.default.moveItem(atPath: g.agent + "/repo-case", toPath: renamed)
        let renamedTrust = HostGitTrustSnapshot(
            recordedCommonDirectories: [renamed + "/.git"], agentWritableRoots: [g.agent], exemptCommonDirectories: [])
        do {
            _ = try await g.scope(trust: renamedTrust) { try await g.runner.run(["status"], in: renamed) }
            Issue.record("expected the quarantine for the folder renamed in case")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: renamed + "/.git")))
        }
        #expect(g.calls(verb: "status").isEmpty)
    }

    // MARK: Round 5b: the identity is told the call

    /// A verb that updates other refs through the runner, with a link planted below `logs/refs` after `resolve` (the DEBUG
    /// hook runs at the start of the comparison before the spawn): the walk the identity recorded is repeated there, the
    /// call is refused as quarantined, and `branch` never starts. A link at that depth is looked at by no other check, so
    /// without the walk (the identity taken with no call, as when it relied on a slot left by `resolve`) the spawn would
    /// go ahead and git would append through the link. Protects `prepareHardened`'s `identity(of:forCall: args)`.
    @Test func linkBelowLogsRefsPlantedAfterResolveIsRefusedBeforeTheSpawn() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let reflogs = f.common + "/logs/refs/remotes/origin"
        try FileManager.default.createDirectory(atPath: reflogs, withIntermediateDirectories: true)
        let target = f.scratch + "/outside-target"
        try "sentinel\n".write(toFile: target, atomically: true, encoding: .utf8)
        let plant: @Sendable (String) -> Void = { verb in
            guard verb == "branch" else { return }
            try? FileManager.default.createSymbolicLink(atPath: reflogs + "/b", withDestinationPath: target)
        }
        let capture = HostGitLogCapture()
        do {
            try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(plant) {
                try await f.scope(capture: capture) { _ = try await f.runner.run(["branch", "other"], in: f.repo) }
            }
            Issue.record("expected the quarantine")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .quarantined(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: reflogs + "/b")) == target, "the plant did not happen")
        #expect(f.calls(verb: "branch").isEmpty, "branch was spawned")
        #expect(capture.lines.contains { $0.level == "error" && $0.line.hasSuffix("verb=branch what=child-identity") })
        #expect(HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: f.common)))
        #expect(try String(contentsOfFile: target, encoding: .utf8) == "sentinel\n", "nothing was written through the link")
    }

    /// The recorded `git config --file <file in S> … --list` calls: the listings of `S/config` (or of its saved bytes).
    private static func profileListings(_ f: Fixture) -> [RecordedCall] {
        f.calls(verb: "config").filter { call in
            call.args.contains("--list") && (listedFile(call)?.hasPrefix(f.profileMain + "/") ?? false)
        }
    }

    private static func listedFile(_ call: RecordedCall) -> String? {
        guard let index = call.args.firstIndex(of: "--file"), index + 1 < call.args.count else { return nil }
        return call.args[index + 1]
    }
}

// MARK: - FIFOs between a test and the recording git (round 4a): blocking opens on threads of their own, no sleep

private enum RunnerFifo {
    /// Opens `path` for reading (the open blocks until a writer comes) and reads to the end.
    static func read(_ path: String) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            Thread {
                var bytes: [UInt8] = []
                let descriptor = open(path, O_RDONLY)
                if descriptor >= 0 {
                    var buffer = [UInt8](repeating: 0, count: 256)
                    while true {
                        let count = buffer.withUnsafeMutableBytes { Glue.read(descriptor, $0.baseAddress, 256) }
                        if count <= 0 { break }
                        bytes += buffer[0..<count]
                    }
                    close(descriptor)
                }
                continuation.resume(returning: String(decoding: bytes, as: UTF8.self))
            }.start()
        }
    }

    /// Opens `path` for writing (the open blocks until a reader comes) and writes `text`.
    static func write(_ path: String, _ text: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread {
                let descriptor = open(path, O_WRONLY)
                if descriptor >= 0 {
                    let bytes = Array(text.utf8)
                    _ = bytes.withUnsafeBytes { Glue.write(descriptor, $0.baseAddress, bytes.count) }
                    close(descriptor)
                }
                continuation.resume()
            }.start()
        }
    }

    /// A reader blocked in `read` gets end of file: a writer that opens without blocking and closes at once.
    static func unblockReader(_ path: String) {
        let descriptor = open(path, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 { close(descriptor) }
    }

    /// The C library's `read` and `write`, named apart from `RunnerFifo`'s own.
    private enum Glue {
        static func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
            #if canImport(Darwin)
            return Darwin.read(descriptor, buffer, count)
            #elseif canImport(Glibc)
            return Glibc.read(descriptor, buffer, count)
            #else
            return Musl.read(descriptor, buffer, count)
            #endif
        }

        static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
            #if canImport(Darwin)
            return Darwin.write(descriptor, buffer, count)
            #elseif canImport(Glibc)
            return Glibc.write(descriptor, buffer, count)
            #else
            return Musl.write(descriptor, buffer, count)
            #endif
        }
    }
}

// MARK: - Fixture (private to this file)

private enum HostGitArgsForTests {
    static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }
}

/// Counts the calls of a DEBUG hook (which runs on any thread).
private final class HookCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// The number of this call, from 1.
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// One recorded call of the recording git.
private struct RecordedCall {
    var cwd = ""
    var args: [String] = []
    var env: [String: String] = [:]

    /// The verb: the first argument after the global options (`-c <pair>` and the like).
    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("-") else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct ShellResult {
    let status: Int32
    let out: String
    let err: String
}

private final class Fixture: @unchecked Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let marker: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }
    var profileMain: String {
        HostGitProfile.profileDirectory(commonDirectory: common, adminDirectoryName: nil, dataRoot: dataRoot)
    }
    var repositoryConfig: String { (try? String(contentsOfFile: common + "/config", encoding: .utf8)) ?? "" }

    init(version: String = "2.56.1") throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        marker = scratch + "/marker"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        try writeScript(bin + "/git", Fixture.recordingScript(
            version: version, log: log, action: action, realGit: realGit))
        _ = try makeRepository("repo")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// The data root, the trust snapshot (this fixture's repository recorded, its agent folder the one root) and a capture.
    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, dataRoot: URL? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot ?? self.dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    func trust(recorded extra: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: Set([common] + extra), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    /// A repository with one commit at `<agent>/<name>`, made with plain git (never through the runner).
    func makeRepository(_ name: String) throws -> String {
        let path = agent + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        _ = try plainIn(path, ["init", "-q", "-b", "main"])
        _ = try plainIn(path, ["config", "user.name", "Runner Test"])
        _ = try plainIn(path, ["config", "user.email", "runner@test.invalid"])
        _ = try plainIn(path, ["config", "commit.gpgsign", "false"])
        try "# \(name)\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
        _ = try plainIn(path, ["add", "README.md"])
        _ = try plainIn(path, ["commit", "-q", "-m", "initial"])
        return path
    }

    /// A bare repository beside the agent folder, as this repository's `origin`.
    func bareRemote() throws -> String {
        let path = scratch + "/origin.git"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        _ = try plainIn(path, ["init", "-q", "--bare"])
        try plain(["remote", "add", "origin", path])
        return path
    }

    /// Runs `script` (sh) inside the recording git, before the real git, for a call whose arguments contain `verb`.
    func setAction(_ verb: String, _ script: String) throws {
        try "case \" $* \" in *\" \(verb) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    func writeScript(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    @discardableResult
    func plain(_ args: [String]) throws -> ShellResult {
        try plainIn(repo, args)
    }

    @discardableResult
    func plainIn(_ cwd: String, _ args: [String]) throws -> ShellResult {
        let result = try Fixture.shell(realGit, args, cwd: cwd, environment: [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ])
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    /// The recorded calls with `verb`, in order.
    func calls(verb: String) -> [RecordedCall] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [RecordedCall] = []
        var current: RecordedCall?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = RecordedCall()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("CWD ") {
                current?.cwd = String(line.dropFirst(4))
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            } else if line.hasPrefix("ENV "), let equals = line.firstIndex(of: "=") {
                let key = String(line[line.index(line.startIndex, offsetBy: 4)..<equals])
                let value = String(line[line.index(after: equals)...])
                if value != "UNSET" { current?.env[key] = value }
            }
        }
        return calls.filter { $0.verb == verb }
    }

    private static func recordingScript(version: String, log: String, action: String, realGit: String) -> String {
        """
        #!/bin/sh
        if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version \(version)"; exit 0; fi
        {
          echo "CALL"
          echo "CWD $(pwd -P)"
          for a in "$@"; do printf 'ARG %s\\n' "$a"; done
          for k in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL GIT_NO_LAZY_FETCH GIT_INDEX_FILE; do
            eval "v=\\${$k-UNSET}"; printf 'ENV %s=%s\\n' "$k" "$v"
          done
          echo "END"
        } >> '\(log)'
        if [ -f '\(action)' ]; then . '\(action)'; fi
        exec '\(realGit)' "$@"

        """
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

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func shell(
        _ executable: String, _ args: [String], cwd: String, environment: [String: String]
    ) throws -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ShellResult(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
    }
}

// MARK: - gh's own git (review 1, MF5)

/// Review 1, MF5 and test 6: `gh pr create` runs a plain `git status --porcelain` by itself (gh up to at least v2.70.0),
/// which gets the pins but no verb flag; with a populated submodule whose `.gitmodules` says `ignore = none`, that status
/// starts a git inside the submodule under the submodule's own config (V). A fake `gh` (a script named `gh`) records its
/// working directory and git variables and runs what gh runs: `git status --porcelain`, `git remote -v` and a config read.
@Suite("Host git runner: gh starts with no work tree")
struct GitRunnerGhWorkTreeTests {
    /// gh starts in the app's empty directory with `GIT_WORK_TREE` naming it, `GIT_DIR` the location's: its status runs
    /// no submodule program, and its remote and config reads still answer. Protects the gh lines of `GitRunner.run` (the
    /// working directory) and of `HostGitHardening.prepare` (`GIT_WORK_TREE`).
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func ghStatusChildStartsNoSubmoduleGit() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let ghBin = f.scratch + "/gh-bin"
        try FileManager.default.createDirectory(atPath: ghBin, withIntermediateDirectories: true)
        let ghLog = f.scratch + "/gh.log"
        try f.writeScript(ghBin + "/gh", """
            #!/bin/sh
            {
              echo "CWD $(pwd -P)"
              echo "WT ${GIT_WORK_TREE-UNSET}"
              echo "GD ${GIT_DIR-UNSET}"
              echo "ARGS $*"
            } >> '\(ghLog)'
            '\(f.realGit)' status --porcelain >> '\(ghLog).status' 2>&1
            '\(f.realGit)' remote -v >> '\(ghLog).remote' 2>&1
            '\(f.realGit)' config --get-regexp '^remote\\..*\\.url$' >> '\(ghLog).config' 2>&1
            echo https://github.com/example/repo/pull/7

            """)
        // The fixture: a populated submodule, `ignore = none` committed, a clean filter in the submodule's OWN config
        // (a marker), a stat-dirty file in it, and an `origin`.
        let origin = try f.makeRepository("sub-origin")
        try "* filter=mk\n".write(toFile: origin + "/.gitattributes", atomically: true, encoding: .utf8)
        try f.plainIn(origin, ["add", ".gitattributes"])
        try f.plainIn(origin, ["commit", "-q", "-m", "attributes"])
        try f.plain(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", origin, "sub"])
        try f.plain(["config", "-f", ".gitmodules", "submodule.sub.ignore", "none"])
        try f.plain(["add", ".gitmodules"])
        try f.plain(["commit", "-q", "-m", "submodule"])
        try f.plain(["remote", "add", "origin", "https://github.com/example/repo.git"])
        try f.plainIn(f.repo + "/sub", ["config", "filter.mk.clean", "sh -c 'echo ran >> \(f.marker); cat'"])
        func touch() throws {
            let date = Date().addingTimeInterval(-Double.random(in: 10_000...10_000_000))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: f.repo + "/sub/README.md")
        }

        // Control: plain `git status --porcelain` in the work tree runs the submodule's filter.
        try touch()
        try f.plain(["status", "--porcelain"])
        #expect(FileManager.default.fileExists(atPath: f.marker), "the fixture does not reproduce MF5's git half")
        try? FileManager.default.removeItem(atPath: f.marker)

        try touch()
        let result = try await f.scope {
            try await GitRunner(executable: ghBin + "/gh").run(
                ["pr", "create", "--base", "main", "--head", "b", "--title", "t", "--body", "b"], in: f.repo)
        }
        #expect(result.ok, "\(result.stderr)")
        #expect(!FileManager.default.fileExists(atPath: f.marker), "gh's git ran the submodule's filter")
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        let lines = ((try? String(contentsOfFile: ghLog, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        #expect(lines.contains("CWD \(empty)"), "\(lines)")
        #expect(lines.contains("WT \(empty)"), "\(lines)")
        #expect(lines.contains("GD \(f.common)") || lines.contains("GD \(Fixture.realPath(f.common))"), "\(lines)")
        // gh still reads the remotes and their URLs through `GIT_DIR`.
        let remotes = (try? String(contentsOfFile: ghLog + ".remote", encoding: .utf8)) ?? ""
        #expect(remotes.contains("origin\thttps://github.com/example/repo.git"), "\(remotes)")
        let config = (try? String(contentsOfFile: ghLog + ".config", encoding: .utf8)) ?? ""
        #expect(config.contains("remote.origin.url https://github.com/example/repo.git"), "\(config)")
        // The empty directory is still empty afterwards (gh's git wrote nothing into its work tree).
        #expect((try FileManager.default.contentsOfDirectory(atPath: empty)).isEmpty)
    }

    /// A gh call with no location (`gh auth token`, from a folder that holds no repository) starts in the empty directory
    /// too and gets no `GIT_WORK_TREE`.
    @Test func ghWithoutALocationStartsInTheEmptyDirectory() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let ghBin = f.scratch + "/gh-bin"
        let outside = f.scratch + "/outside"
        for folder in [ghBin, outside] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let ghLog = f.scratch + "/gh.log"
        try f.writeScript(ghBin + "/gh", """
            #!/bin/sh
            { echo "CWD $(pwd -P)"; echo "WT ${GIT_WORK_TREE-UNSET}"; } >> '\(ghLog)'
            echo gho_0123456789abcdefghij

            """)
        let result = try await f.scope {
            try await GitRunner(executable: ghBin + "/gh").run(["auth", "token", "--hostname", "github.com"], in: outside)
        }
        #expect(result.ok, "\(result.stderr)")
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        let lines = ((try? String(contentsOfFile: ghLog, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        #expect(lines.contains("CWD \(empty)"), "\(lines)")
        #expect(lines.contains("WT UNSET"), "\(lines)")
    }
}

#endif
