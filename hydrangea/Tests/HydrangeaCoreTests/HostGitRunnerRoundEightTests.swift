import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-8, writer W1 (the runner and hardening): the limit on what a read without the profile and a probe child may
// print (S7-2), no stray descriptor in a child on glibc (S7-3), trace2 off for reads without the profile (S7-4), options
// as git abbreviates them (S7-5) and no streamed read without the profile (S7-7). One test (or more) per item; the
// report (`h3-sdk-fix-8-w1.md`) names for each the one edit that makes it fail. Stand-ins are POSIX `sh` scripts whose
// output is bounded (a little above the lowered limit, never more than 128 KiB); real git runs only in throwaway
// folders with made-up values, an empty or test-made global file and no system file. Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round eight, the runner and hardening", .serialized)
struct HostGitRunnerRoundEightTests {
    // MARK: S7-2: the output of a read without the profile is limited

    /// Protects `GitRunner.capturedOutputLimit` and the counting reader in `run`: in a repository (made by hand), a
    /// stand-in `git` answers `config --get-regexp` with 128 KiB on standard output and `worktree list` with 128 KiB on
    /// standard error, each from a background job, then sleeps 120 s as the group's leader. With the limit lowered to
    /// 64 KiB (DEBUG, task-local) both reads are refused `.readOutputTooLarge` within a few seconds: the reader stopped at
    /// the limit and the child's whole group was killed (the sleeping leader too). A short answer (`rev-parse`) is
    /// returned whole. Fails with the limit off (`capturedOutputLimit` returning nil): both reads end at the call's 60 s
    /// bound with no refusal. (Class T, Linux pass 4: the stand-in slept 20 s against a 15-s bound, which a whole Core
    /// target run on 5 CPUs overran at 16.9 s with the product correct; the bound is now 45 s against 60 s.) Both
    /// platforms.
    @Test(.timeLimit(.minutes(5))) func aReadWithoutTheProfileThatPrintsTooMuchIsRefused() async throws {
        #if DEBUG
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r8HandmadeRepository(at: repo)
        let runner = GitRunner(executable: try r8FloodingStandIn(in: root))
        // The read's own time cap (30 s unless set) is raised past the call's 60 s, so that without the group's kill the
        // call ends at 60 s and not at the cap, which the 45-s bound below would not tell from a kill under load.
        try await HostGitHardening.$testUnprofiledReadTimeout.withValue(100) {
            try await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
                for args in [["config", "--get-regexp", "x"], ["worktree", "list", "--porcelain"]] {
                    let started = ContinuousClock.now
                    await #expect(throws: HostGitSDKRefusal.readOutputTooLarge, "\(args)") {
                        _ = try await runner.run(args, in: repo, timeout: 60)
                    }
                    #expect(ContinuousClock.now - started < .seconds(45), "\(args): the group was not killed at the limit")
                }
                let short = try await runner.run(["rev-parse", "--show-toplevel"], in: repo, timeout: 60)
                #expect(short.ok && short.stdout == r8Line + "\n", "\(short.stderr)")
            }
        }
        #endif
    }

    /// Protects the limit on `runRedirected`'s captured stream (standard error; standard output goes to the caller's
    /// file): the stand-in's 128 KiB on standard error for `worktree list` is refused `.readOutputTooLarge` at the
    /// lowered 64 KiB. Fails with the limit off: the call ends at its 60 s bound without the refusal. (Class T, Linux
    /// pass 4: the bound was 15 s against a 20-s stand-in and was overrun at 15.02 s under a whole Core target run; it
    /// is now 45 s against 60 s.) Both platforms.
    @Test(.timeLimit(.minutes(3))) func aRedirectedReadWithoutTheProfileThatPrintsTooMuchIsRefused() async throws {
        #if DEBUG
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r8HandmadeRepository(at: repo)
        let runner = GitRunner(executable: try r8FloodingStandIn(in: root))
        let started = ContinuousClock.now
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(100) {
            await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.runRedirected(
                        ["worktree", "list", "--porcelain"], in: repo, stdoutFile: URL(fileURLWithPath: root + "/out"),
                        timeout: 60)
                }
            }
        }
        #expect(ContinuousClock.now - started < .seconds(45))
        #endif
    }

    /// Pins that the limit of reads without the profile does not reach a program that is not git (passed through, no
    /// location, no profile): its 128 KiB come back whole with that limit lowered to 64 KiB. (Class T, doc only,
    /// h3-sdk-fix-9 S8-1: such a program now has the general limit, `defaultCapturedOutputLimit`, 64 MiB, which round
    /// nine's `aCallOtherThanAReadIsLimitedToo` proves; before, it had none.) Both platforms.
    @Test(.timeLimit(.minutes(1))) func aPassThroughProgramHasNoOutputLimit() async throws {
        #if DEBUG
        let result = try await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
            try await GitRunner(executable: "/bin/sh").run(["-c", r8FloodScript], in: NSTemporaryDirectory(), timeout: 30)
        }
        #expect(result.ok)
        #expect(result.stdout.utf8.count == r8FloodBytes)
        #endif
    }

    /// Protects the limit in `GitRunner.runProbeChild` (the version, `xcrun` and listing probes; the app's Y6g-3 (b)): a
    /// probe whose child prints 128 KiB from a background job and then sleeps 60 s gives nil within a few seconds when the
    /// limit is 64 KiB (its group killed); the same child's short output is returned whole. Fails with the probe's limit
    /// off (`outputLimit` nil): the probe returns the 128 KiB after the 60 s (its bound is 90 s). (Class T, h3-sdk-fix-9
    /// item 7: the child slept 20 s against a 15-s elapsed bound, the flake class Linux pass 4 found; the elapsed bound is
    /// now 45 s against a 60-s child, and the proof is the nil, which the limit's revert loses whatever the time.) Both
    /// platforms.
    @Test(.timeLimit(.minutes(3))) func aProbeThatPrintsTooMuchIsStopped() async throws {
        #if DEBUG
        let environment = ["PATH": "/usr/bin:/bin"]
        let started = ContinuousClock.now
        let flooded = await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
            await GitRunner.runProbeChild(
                executable: "/bin/sh", arguments: ["-c", r8FloodScript + " & exec sleep 60"], environment: environment,
                cwd: NSTemporaryDirectory(), timeout: 90)
        }
        #expect(flooded == nil, "a cut or whole flood was returned: \(flooded?.utf8.count ?? 0) bytes")
        #expect(ContinuousClock.now - started < .seconds(45))
        let short = await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
            await GitRunner.runProbeChild(
                executable: "/bin/sh", arguments: ["-c", "echo ok"], environment: environment,
                cwd: NSTemporaryDirectory(), timeout: 10)
        }
        #expect(short == "ok\n")
        #endif
    }

    // MARK: S7-7: a read without the profile is never streamed

    /// Protects the check at the top of `runStreamingInput`: a read without the profile (`rev-parse --show-toplevel` in a
    /// repository) is refused `.verbRefusedInProfile` before anything is spawned (the stand-in would answer at once).
    /// Fails with the check removed: the call returns the stand-in's answer. Both platforms.
    @Test(.timeLimit(.minutes(1))) func aReadWithoutTheProfileIsNeverStreamed() async throws {
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r8HandmadeRepository(at: repo)
        let runner = GitRunner(executable: try r8FloodingStandIn(in: root))
        await #expect(throws: HostGitSDKRefusal.verbRefusedInProfile) {
            _ = try await runner.runStreamingInput(["rev-parse", "--show-toplevel"], in: repo, timeout: 10) { _ in }
        }
    }

    // MARK: S7-3: no stray descriptor in a child on glibc

    #if canImport(Glibc)
    /// The glibc twin of round seven's `aChildInheritsNoStrayDescriptor` (Darwin): the test holds a raw pipe (no
    /// `O_CLOEXEC`) and starts a call whose child sleeps; once the child runs, the test closes its write end, and the
    /// read end must see end of file at once, which it does only when no child holds a copy. Protects `launchPOSIX`'s
    /// `posix_spawn_file_actions_addclosefrom_np(&actions, 3)`. Fails with that action removed: the shell and its `sleep`
    /// inherit the write end and the read end stays open until they exit (6 s). Linux (glibc) only.
    @Test func aChildInheritsNoStrayDescriptorOnGlibc() async throws {
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let marker = root + "/started"
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        let readEnd = ends[0]
        let writeEnd = ends[1]
        defer { close(readEnd) }
        let call = Task {
            try await GitRunner(executable: "/bin/sh").run(
                ["-c", "touch '\(marker)'; sleep 6; exit 0"], in: root, timeout: 30)
        }
        var running = false
        for _ in 0..<200 where !running {
            running = FileManager.default.fileExists(atPath: marker)
            if !running { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        close(writeEnd)
        guard running else {
            let outcome = await call.result
            Issue.record("the child never started: \(outcome)")
            return
        }
        var endOfFile = false
        for _ in 0..<50 where !endOfFile {
            var waiting = pollfd(fd: readEnd, events: Int16(POLLIN), revents: 0)
            if poll(&waiting, 1, 0) > 0 {
                var byte: UInt8 = 0
                endOfFile = read(readEnd, &byte, 1) == 0
                if !endOfFile { break }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        #expect(endOfFile, "a child kept a copy of the test's pipe open")
        _ = await call.result
    }
    #endif

    // MARK: S7-4: trace2 off for reads without the profile

    /// Protects the trace2 lock in `prepare` and in `userListingEnvironment` (the app's H3-D168): an inert call runs with
    /// `GIT_TRACE2`, `GIT_TRACE2_EVENT` and `GIT_TRACE2_PERF` at `0` whatever the inherited environment or the caller set;
    /// a profiled call keeps them as before; a call with no location runs with `GIT_TRACE2` at `0` too (round 10, the
    /// owner's answer Q-A6); the user listing has them at `0`. Fails with
    /// the lock removed from `prepare` (the inherited and the caller's values reach git), or from
    /// `userListingEnvironment`. Both platforms.
    @Test func readsWithoutTheProfileRunWithTrace2Off() throws {
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r8HandmadeRepository(at: root + "/handmade")
        let cwd = root + "/handmade"
        let inherited = ["PATH": "/usr/bin:/bin", "GIT_TRACE2": "1", "GIT_TRACE2_EVENT": root + "/inherited"]
        let caller = ["GIT_TRACE2_PERF": root + "/caller", "GIT_TRACE2_EVENT": root + "/caller"]
        func environment(_ args: [String], profile: String?, common: String?) throws -> [String: String] {
            try #require(HostGitHardening.prepare(
                args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: "2.56.0",
                profileCommonDirectory: profile, requiredFilters: [], commonDirectory: common
            ).r8Success).environment
        }
        for args in [["config", "--get", "a.b"], ["rev-parse", "--show-toplevel"], ["worktree", "list", "--porcelain"]] {
            let inert = try environment(args, profile: nil, common: common)
            for key in ["GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF"] {
                #expect(inert[key] == "0", "\(args): \(key) = \(String(describing: inert[key]))")
            }
        }
        let profiled = try environment(["status"], profile: root + "/S", common: common)
        #expect(profiled["GIT_TRACE2"] == "1")
        #expect(profiled["GIT_TRACE2_EVENT"] == root + "/caller")
        #expect(profiled["GIT_TRACE2_PERF"] == root + "/caller")
        let unlocated = try environment(["version"], profile: nil, common: nil)
        #expect(unlocated["GIT_TRACE2"] == "0")
        #expect(HostGitHardening.trace2Disabled == ["GIT_TRACE2": "0", "GIT_TRACE2_EVENT": "0", "GIT_TRACE2_PERF": "0"])

        let listing = HostGitHardening.userListingEnvironment(
            inherited: inherited, caller: caller, gitDirectory: common, listingCommon: root + "/listing",
            searchPath: ["/usr/bin", "/bin"])
        for key in ["GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF"] {
            #expect(listing[key] == "0", "listing: \(key) = \(String(describing: listing[key]))")
        }
    }

    /// Protects the same lock with real git through the runner. A global file the test makes (`GIT_CONFIG_GLOBAL`, no
    /// system file) sets `trace2.eventTarget` (a file in the test folder) and `trace2.configParams`. (1) `config --get
    /// user.name` in a plain repository answers, and no event file appears: trace2 stayed off. (2) With the repository's
    /// `.git/config` including a FIFO (nothing ever writes to it, so an open of it blocks), the same read still answers
    /// within 45 s; the call's bound is 60 s here. Fails with the lock removed from `prepare`: (1) the event file
    /// appears; (2) where git's trace2 lists config parameters through the early config WITH includes (the app's MF-3,
    /// to confirm per version), the read waits on the FIFO, is killed at 60 s (an issue is recorded) and the elapsed check
    /// fails. (Class T, h3-sdk-fix-9 item 7: phase 2 checked `< 15 s` against a 20-s bound; the paging read of round 7
    /// took 11.6-17.4 s under load. The read's own cap is raised to 100 s so that the call's 60 s is the bound.) Both
    /// platforms.
    @Test(.timeLimit(.minutes(3))) func aTrace2SettingNeverMakesAnInertReadOpenAnInclude() async throws {
        #if DEBUG
        guard let git = r8Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r8Repository(git, at: repo)
        let events = root + "/events"
        try r8Write("[trace2]\n\teventTarget = \(events)\n\tconfigParams = user.*\n", to: root + "/trace2.cfg")
        let environment = [
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": root + "/trace2.cfg", "HOME": root,
        ]
        let runner = GitRunner(executable: git)
        try await HostGitHardening.$testUnprofiledReadTimeout.withValue(100) {
            let plain = try await runner.run(["config", "--get", "user.name"], in: repo, env: environment, timeout: 60)
            #expect(plain.ok && plain.stdout == "t\n", "\(plain.stderr)")
            #expect(!FileManager.default.fileExists(atPath: events), "trace2 ran for a read without the profile")

            #expect(mkfifo(root + "/fifo", 0o600) == 0)
            let own = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
            try r8Write(own + "[include]\n\tpath = \(root)/fifo\n", to: repo + "/.git/config")
            let started = Date()
            do {
                let held = try await runner.run(["config", "--get", "user.name"], in: repo, env: environment, timeout: 60)
                #expect(held.ok, "\(held.stderr)")
            } catch {
                Issue.record("the read was held: \(error) after \(Date().timeIntervalSince(started)) s")
            }
            #expect(Date().timeIntervalSince(started) < 45, "the included FIFO was opened")
        }
        #endif
    }

    // MARK: S7-5: options as git abbreviates them

    /// Pins the rule's minimum and its shape (the app's Y6g-4: three bytes, no `=`, a byte prefix).
    @Test func aLongOptionIsReadAsGitAbbreviatesIt() {
        for argument in ["--r", "--re", "--rea", "--reas", "--reaso", "--reason"] {
            #expect(HostGitHardening.spellsLongOption(argument, "--reason"), "\(argument)")
        }
        for argument in ["--", "-r", "--reasons", "--reason=x", "--re=x", "--x", "reason", ""] {
            #expect(!HostGitHardening.spellsLongOption(argument, "--reason"), "\(argument)")
        }
    }

    /// Protects `forwardedBranchName`: `--reason` abbreviated (`--r` … `--reaso`; git 2.39 to 2.47 take each) takes the
    /// next argument as its value, so the path after it is the one checked and a derived branch name that starts with
    /// `-` is refused; an explicit `-b`/`-B` name (next argument, attached, or in a cluster) that starts with `-` is
    /// refused too. Honest forms stay prepared. Fails with `spellsLongOption(argument, "--reason")` back to
    /// `argument == "--reason"` (the `--rea`, `--reas`, `--reaso` rows are prepared; `--r` and `--re` are refused either
    /// way, as every verb's `--r`/`--re` reads as an abbreviation of `--recurse-submodules`), or with the explicit name's
    /// check returning false (the `-b` rows are prepared). Both platforms.
    @Test func anAbbreviatedReasonOrADashBranchIsRefused() {
        var refused: [[String]] = []
        for reason in ["--r", "--re", "--rea", "--reas", "--reaso", "--reason"] {
            refused.append(["worktree", "add", "--lock", reason, "r", "/w/-x"])
        }
        refused += [
            ["worktree", "add", "-b", "-x", "/w/p"], ["worktree", "add", "-B", "--track", "/w/p"],
            ["worktree", "add", "-b-x", "/w/p"], ["worktree", "add", "-fb", "-x", "/w/p"],
            ["worktree", "add", "-qB", "-x", "/w/p", "HEAD"],
        ]
        for args in refused {
            #expect(r8Prepare(args).r8Failure == .verbRefusedInProfile, "\(args)")
        }
        let allowed: [[String]] = [
            ["worktree", "add", "--lock", "--rea", "r", "/w/lane"], ["worktree", "add", "--lock", "--reason=r", "/w/lane"],
            ["worktree", "add", "-b", "nb", "/w/--x"], ["worktree", "add", "-bnb", "/w/--x"],
            ["worktree", "add", "-fb", "nb", "/w/p"], ["worktree", "add", "--no-checkout", "--detach", "/w/--x", "HEAD"],
        ]
        for args in allowed {
            #expect(r8Prepare(args).r8Success != nil, "\(args)")
        }
    }

    /// Protects `parsedInit` (the refusal of an `init` over an existing repository): `--ba` is `--bare`, `--no-bare`
    /// undoes it (the last one wins), `--initial`/`--obj` take the next argument as their value, and `-qb` takes the next
    /// argument as `-b`'s; so the folder checked is the one git initialises. Fails with the full spellings only (before):
    /// each refused row was prepared (the wrong names or the wrong folder were checked). Both platforms.
    @Test func anAbbreviatedInitOptionStillChecksTheRightFolder() throws {
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let bare = root + "/bare"
        try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: false)
        try r8Write("ref: refs/heads/main\n", to: bare + "/HEAD")
        try r8Write("[core]\n\tbare = true\n", to: bare + "/config")
        let tree = root + "/tree"
        _ = try r8HandmadeRepository(at: tree)
        let fresh = root + "/fresh"
        try FileManager.default.createDirectory(atPath: fresh, withIntermediateDirectories: false)
        let refused: [[String]] = [
            ["init", "--ba", bare], ["init", "--b", bare], ["init", "--bare", "--no-bare", tree],
            ["init", "--bare", "--no-b", tree], ["init", "--initial", "main", tree], ["init", "--obj", "sha1", tree],
            ["init", "-qb", "main", tree],
        ]
        for args in refused {
            #expect(r8Prepare(args, cwd: root).r8Failure == .pointerMismatch, "\(args)")
        }
        let allowed: [[String]] = [
            ["init", "--ba", fresh], ["init", "-qb", "main", fresh], ["init", "--initial", "main", fresh],
            ["init", "--bare", "-b", "main", fresh],
        ]
        for args in allowed {
            #expect(r8Prepare(args, cwd: root).r8Success != nil, "\(args)")
        }
    }

    /// Protects `updatesOtherRefs`' `remote add` arm: `--fetch` abbreviated (`--f`, `--fe`, `--fetc`) and `-f` in a
    /// cluster (`-ft`) walk every ref as `-f`/`--fetch` do (a link below `refs` is refused `.linkBelowRoot`); without a
    /// fetch the walk is not made. Fails with the full spellings only: the abbreviated rows are recorded without the
    /// walk. Both platforms.
    @Test func anAbbreviatedFetchOnRemoteAddWalksTheRefs() throws {
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r8HandmadeRepository(at: root + "/handmade")
        try FileManager.default.createDirectory(atPath: common + "/refs/tags", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: false)
        #expect(symlink(root + "/outside", common + "/refs/tags/deep") == 0)
        func record(_ call: [String]) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
            HostGitHardening.writtenNames(gitDirectory: common, commonDirectory: common, packageRoot: nil, forCall: call)
        }
        for call in [["remote", "add", "--f", "o", "u"], ["remote", "add", "--fe", "o", "u"],
                     ["remote", "add", "--fetc", "o", "u"], ["remote", "add", "-ft", "main", "o", "u"],
                     ["remote", "add", "-f", "o", "u"], ["remote", "add", "--fetch", "o", "u"]] {
            #expect(record(call).r8Failure == .linkBelowRoot, "\(call)")
        }
        #expect(record(["remote", "add", "o", "u"]).r8Success != nil)
        #expect(record(["remote", "add", "--tags", "o", "u"]).r8Success != nil)
    }

    /// Protects `isStagingCall` (row g, and the refusal of a staging verb when the profile's staging is unavailable):
    /// `apply --ind`, `update-index --ad` and `read-tree -mu` stage as `apply --index`, `update-index --add` and
    /// `read-tree -u` do; the reading forms do not. Fails with the exact spellings only: the three abbreviated rows read
    /// as not staging. Both platforms.
    @Test func anAbbreviatedStagingFlagStillStages() {
        let staging: [[String]] = [
            ["apply", "--ind", "p"], ["apply", "--index", "p"], ["update-index", "--ad", "f"],
            ["update-index", "--add", "f"], ["read-tree", "-mu", "HEAD"], ["read-tree", "-u", "-m", "HEAD"],
            ["worktree", "add", "/w/x"], ["add", "f"],
        ]
        for args in staging {
            #expect(HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
        let reading: [[String]] = [
            ["apply", "--check", "p"], ["apply", "--stat", "p"], ["update-index", "--refresh"], ["read-tree", "HEAD"],
            ["read-tree", "--prefix=x/", "HEAD"], ["status"],
        ]
        for args in reading {
            #expect(!HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
    }
}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r8Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r8-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r8Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r8HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r8Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// One line of the floods: 63 bytes and a newline.
private let r8Line = String(String(repeating: "0123456789abcdef", count: 4).dropLast())

/// The bytes the flood prints: 2048 lines of 64 bytes (128 KiB), twice the lowered limit of 64 KiB.
private let r8FloodBytes = 2048 * 64

/// POSIX `sh`: print `r8Line` 2048 times (128 KiB) and end; no external program.
private let r8FloodScript =
    "i=0; while [ \"$i\" -lt 2048 ]; do printf '%s\\n' '\(r8Line)'; i=$((i + 1)); done"

/// A stand-in named `git` in `<root>/bin` (POSIX `sh`): `version` answers a made-up version; a call holding the word
/// `config` prints the flood on standard output from a background job and sleeps 120 s as the group's leader; `worktree`
/// does the same on standard error; `rev-parse` prints one line and exits 0; anything else exits 1. Returns its path.
private func r8FloodingStandIn(in root: String) throws -> String {
    let bin = root + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let standIn = bin + "/git"
    try r8Write("""
        #!/bin/sh
        if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
        flood() { \(r8FloodScript); }
        for argument in "$@"; do
          case "$argument" in
            config) flood & exec sleep 120 ;;
            worktree) flood >&2 & exec sleep 120 ;;
            rev-parse) printf '%s\\n' '\(r8Line)'; exit 0 ;;
          esac
        done
        exit 1

        """, to: standIn)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    return standIn
}

/// The machine's git for direct runs; nil when there is none.
private func r8Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

private struct R8GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// git started directly (not through the runner), with no system or global config, `HOME` the folder itself and a
/// made-up identity; bounded at 60 s (then terminated). Throws on a non-zero exit or the bound.
private func r8Run(_ git: String, _ args: [String], in cwd: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 60) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw R8GitFailure(arguments: args, status: -1)
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R8GitFailure(arguments: args, status: process.terminationStatus)
    }
}

/// A repository on an unborn `main`, made with plain git, with a local made-up identity.
private func r8Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r8Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r8Run(git, ["config", "user.name", "t"], in: path)
    try r8Run(git, ["config", "user.email", "t@t.invalid"], in: path)
}

private func r8Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory()
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: [:], inheritedEnvironment: ["PATH": "/usr/bin:/bin"], cwd: cwd,
        gitVersion: "2.56.0", profileCommonDirectory: nil, requiredFilters: [], commonDirectory: nil)
}

extension Result {
    fileprivate var r8Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r8Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
