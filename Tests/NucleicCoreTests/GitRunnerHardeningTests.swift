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

#if DEBUG && !os(Windows)

// MARK: - The recording git

@Suite("Host git runner: the hardened app runner")
struct GitRunnerHardeningTests {
    // MARK: D: the spawn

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

    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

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

    // MARK: R2: the profile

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

    // M14's gate (`stash push` with a gitlink, on the checked copy only) is tested in HostGitStashCheckedIndexTests.swift.

    // MARK: R2: the listings of `S/config` only when it changed

    // MARK: Review 5, S3 and N7: the replay

    // MARK: Review 2, M1: the identity baseline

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

    // MARK: Review 2, M3: calls without a location inside an agent-writable root

    // MARK: Review 5, N12: the probe's argv set

    // MARK: Fix round 3, item 1: `init` only where `.git` does not exist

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

    // MARK: Fix round 3, item 3: the comparison right before git-lfs

    /// Delta review 5, SF2 (test 5 of its list): a swap that happens after the comparison before the LFS step and before
    /// git-lfs is spawned (here placed by the DEBUG hook at its second call for this push: in the fixed runner, the one
    /// inside the LFS step; before the fix, the one after the step, when git-lfs had already run) spawns no git-lfs and no
    /// git; the call is quarantined. Protects `lfsPushStep`'s `checkBeforeSpawn` right before `collect`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

    // MARK: Fix round 3, item 4: the stash gate's object format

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

    // MARK: Fix round 3, item 6: the replay

    // MARK: Fix round 3, item 7: `rm` without `--force`

    // MARK: Round 4a, item 1: the cross-process lock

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

    // MARK: Round 5b: the identity is told the call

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

#endif
