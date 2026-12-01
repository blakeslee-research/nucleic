import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-9, writer W1 (the runner and hardening): every capture of the runner has a limit (S8-1), so does the
// redirected output file (S8-9); the files git reads whole are size-checked before a located call (S8-2); a child on
// musl inherits no stray descriptor (S8-5); the staging forms the shared list missed are counted (S8-12). One test (or
// more) per item; the report (`h3-sdk-fix-9-w1.md`) names for each the one edit that makes it fail. Stand-ins are POSIX
// `sh` scripts whose output is bounded (128 KiB, twice a lowered DEBUG limit of 64 KiB); real git runs only in throwaway
// folders with made-up values, an empty global file and no system file. Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round nine, the runner and hardening", .serialized)
struct HostGitRunnerRoundNineTests {
    // MARK: S8-1: every capture is limited

    /// Pins the choice of the limit (`HostGitHardening.capturedStreamLimit`, `redirectedFileLimit`) and its constants:
    /// a call that is not a read without the profile gets 64 MiB per stream (16 GiB for a redirected file) unless it
    /// passes its own; a read without the profile never more than 8 MiB, whatever it passes; a negative limit is 0; the
    /// repository config bound is the app's 1 MiB. Fails with round 8's choice (no limit but for a read without the
    /// profile): the rows with `unprofiledRead: false` are nil. Both platforms.
    @Test func theLimitIsChosenForEveryCall() {
        #expect(HostGitHardening.defaultCapturedOutputLimit == 64 << 20)
        #expect(HostGitHardening.redirectedOutputLimit == 16 << 30)
        #expect(HostGitHardening.capturedOutputLimit == 8 << 20)
        #expect(HostGitHardening.repositoryConfigLimit == 1 << 20)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: false, explicit: nil) == 64 << 20)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: false, explicit: 64 << 10) == 64 << 10)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: false, explicit: 1 << 34) == 1 << 34)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: false, explicit: -5) == 0)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: true, explicit: nil) == 8 << 20)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: true, explicit: 1 << 30) == 8 << 20)
        #expect(HostGitHardening.capturedStreamLimit(unprofiledRead: true, explicit: 100) == 100)
        #expect(HostGitHardening.redirectedFileLimit(unprofiledRead: false, explicit: nil) == 16 << 30)
        #expect(HostGitHardening.redirectedFileLimit(unprofiledRead: false, explicit: 4096) == 4096)
        #expect(HostGitHardening.redirectedFileLimit(unprofiledRead: true, explicit: nil) == 8 << 20)
        #expect(HostGitHardening.redirectedFileLimit(unprofiledRead: true, explicit: 1 << 30) == 8 << 20)
    }

    /// Protects `GitRunner.capturedOutputLimit(_:explicit:)` in `run` for a call that is not a read without the profile:
    /// a program that is not git (the round-8 runner left it, every profiled call and every call with no location
    /// unlimited) prints 128 KiB on standard output, then on standard error, from a background job and sleeps 60 s as
    /// the group's leader. With the general limit lowered to 64 KiB (DEBUG, task-local) each call is refused
    /// `.readOutputTooLarge` within a few seconds (its group killed). A caller's own larger limit
    /// (`run(_:in:env:timeout:outputLimit:)`) gets the whole 128 KiB; its own smaller one is refused. Fails with round
    /// 8's choice (`capturedStreamLimit` nil for every call but a read without the profile): the first call returns the
    /// flood after 60 s and nothing is thrown. Both platforms.
    @Test(.timeLimit(.minutes(5))) func aCallOtherThanAReadIsLimitedToo() async throws {
        #if DEBUG
        let shell = GitRunner(executable: "/bin/sh")
        let directory = NSTemporaryDirectory()
        try await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
            for script in [r9FloodScript + " & exec sleep 60", "(" + r9FloodScript + ") >&2 & exec sleep 60"] {
                let started = ContinuousClock.now
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge, "\(script)") {
                    _ = try await shell.run(["-c", script], in: directory, timeout: 90)
                }
                #expect(ContinuousClock.now - started < .seconds(45), "the group was not killed at the limit")
            }
            let whole = try await shell.run(["-c", r9FloodScript], in: directory, timeout: 30, outputLimit: 1 << 20)
            #expect(whole.ok && whole.stdout.utf8.count == r9FloodBytes)
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                _ = try await shell.run(["-c", "echo 0123456789"], in: directory, timeout: 30, outputLimit: 4)
            }
            let checked = try await shell.checked(["-c", "echo ok"], in: directory, timeout: 30, outputLimit: 16)
            #expect(checked == "ok")
        }
        #endif
    }

    /// Protects the same limit for a PROFILED call, with real git (the review's S8-1 scenario in small): a commit whose
    /// message is 128 KiB, read by `log -1 --format=%B` (as the follower's `laneFloor` reads its marker) under the
    /// profile, is refused `.readOutputTooLarge` with the general limit lowered to 64 KiB; with the caller's own 1 MiB it
    /// comes back whole. Fails with round 8's choice: the 128 KiB come back with the lowered limit. Records an issue when
    /// no git is found. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aProfiledReadOfAPlantedMessageIsLimited() async throws {
        #if DEBUG
        guard let git = r9Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r9Repository(git, at: repo)
        let message = String(repeating: r9Line + "\n", count: 2048)
        try r9Write(message, to: root + "/message")
        try r9Run(git, ["commit", "-q", "--allow-empty", "--cleanup=verbatim", "-F", root + "/message"], in: repo)
        let runner = GitRunner(executable: git)
        try await r9WithFixtures(root) {
            try await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.run(["log", "-1", "--format=%B", "HEAD", "--"], in: repo, timeout: 60)
                }
                let whole = try await runner.run(
                    ["log", "-1", "--format=%B", "HEAD", "--"], in: repo, timeout: 60, outputLimit: 1 << 20)
                #expect(whole.ok, "\(whole.stderr)")
                #expect(whole.stdout.utf8.count >= message.utf8.count, "\(whole.stdout.utf8.count)")
            }
        }
        #endif
    }

    /// Protects the limit on `runStreamingInput`'s two drains: a program that is not git prints 128 KiB and then sleeps
    /// 60 s; with the general limit lowered to 64 KiB the streamed call is refused `.readOutputTooLarge` within a few
    /// seconds. Fails with the drains unlimited (`outputLimit` nil in `runStreamingInput`): the call returns the 128 KiB
    /// after 60 s. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aStreamedCallIsLimited() async throws {
        #if DEBUG
        let started = ContinuousClock.now
        await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                _ = try await GitRunner(executable: "/bin/sh").runStreamingInput(
                    ["-c", r9FloodScript + "; exec sleep 60"], in: NSTemporaryDirectory(), timeout: 90) { _ in }
            }
        }
        #expect(ContinuousClock.now - started < .seconds(45))
        #endif
    }

    // MARK: S8-9: the redirected output file is limited

    /// Protects the counted copy of `runRedirected`: a program that is not git writes 128 KiB to standard output from a
    /// background job and sleeps 60 s; with the file's limit lowered to 64 KiB (DEBUG) the call is refused
    /// `.readOutputTooLarge` within a few seconds and the file is left empty. With the caller's own 1 MiB the file
    /// holds the 128 KiB exactly. Fails with the copy unlimited (`fileLimit` nil in `runRedirectedCapturing`): the first
    /// call returns 0 after 60 s with the 128 KiB in the file. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aRedirectedOutputFileIsLimited() async throws {
        #if DEBUG
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let shell = GitRunner(executable: "/bin/sh")
        let flooded = URL(fileURLWithPath: root + "/flooded")
        let started = ContinuousClock.now
        await HostGitHardening.$testRedirectedOutputLimit.withValue(64 << 10) {
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                _ = try await shell.runRedirected(
                    ["-c", r9FloodScript + " & exec sleep 60"], in: root, stdoutFile: flooded, timeout: 90)
            }
        }
        #expect(ContinuousClock.now - started < .seconds(45), "the group was not killed at the limit")
        let left = (try? FileManager.default.attributesOfItem(atPath: flooded.path))?[.size] as? NSNumber
        #expect(left?.intValue == 0, "the refused flood was kept: \(String(describing: left))")

        let whole = URL(fileURLWithPath: root + "/whole")
        let result = try await HostGitHardening.$testRedirectedOutputLimit.withValue(64 << 10) {
            try await shell.runRedirected(
                ["-c", r9FloodScript], in: root, stdoutFile: whole, timeout: 30, outputLimit: 1 << 20)
        }
        #expect(result.ok, "\(result.stderr)")
        let written = try Data(contentsOf: whole)
        #expect(written == Data(String(repeating: r9Line + "\n", count: 2048).utf8))
        #endif
    }

    /// Protects the read limit on the redirected file: a read without the profile (`worktree list` in a hand-made
    /// repository, through a stand-in that floods standard output and sleeps) is refused `.readOutputTooLarge` at the
    /// lowered read limit (64 KiB), though the redirected default is 16 GiB. Fails with the read cap left out of
    /// `chosenLimit` (`if unprofiledRead, …` removed): the file takes the flood and the call is killed at its 60 s bound
    /// (`GitError.timedOut`). Both platforms.
    @Test(.timeLimit(.minutes(3))) func aRedirectedReadWithoutTheProfileKeepsTheReadLimit() async throws {
        #if DEBUG
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r9HandmadeRepository(at: repo)
        let runner = GitRunner(executable: try r9StandIn(in: root, worktree: .flood))
        let started = ContinuousClock.now
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(100) {
            await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.runRedirected(
                        ["worktree", "list", "--porcelain"], in: repo,
                        stdoutFile: URL(fileURLWithPath: root + "/out"), timeout: 60, outputLimit: 1 << 30)
                }
            }
        }
        #expect(ContinuousClock.now - started < .seconds(45))
        #endif
    }

    // MARK: S8-2: what git reads whole is size-checked first

    /// Protects `HostGitHardening.checkFilesReadWhole` (step 5a, every located call): in a hand-made repository each of
    /// these refuses the location `.repositoryStateTooLarge` one byte past its bound, and is accepted at its bound:
    /// `<C>/config` and `<C>/config.worktree` (1 MiB, the app's bound), `<C>/HEAD` (8 KiB), and in `<C>/worktrees/x`
    /// `gitdir`, `commondir`, `HEAD` (8 KiB), `locked` (64 KiB), `config.worktree` (1 MiB); more than 4096 entries in
    /// `<C>/worktrees` refuses too. A FIFO for `gitdir` and a link for an admin folder refuse `.linkBelowRoot`. An honest
    /// admin folder is accepted. Sizes are made sparse (no disk). Fails with the check removed
    /// (`checkCommonDirectoryChildren` returning nil instead of `checkFilesReadWhole(common)`): every row resolves.
    /// Both platforms.
    @Test(.timeLimit(.minutes(2))) func aFileGitReadsWholeIsSizeCheckedFirst() throws {
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        func locate(_ repo: String) -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?,
            HostGitSDKRefusal>
        {
            HostGitHardening.location(cwd: repo, args: ["worktree", "list", "--porcelain"])
        }
        var number = 0
        func fresh() throws -> (repo: String, common: String) {
            number += 1
            let repo = root + "/repo\(number)"
            return (repo, try r9HandmadeRepository(at: repo))
        }
        func adminFolder(_ common: String) throws -> String {
            let folder = common + "/worktrees/x"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try r9Write("/w/x/.git\n", to: folder + "/gitdir")
            try r9Write("../..\n", to: folder + "/commondir")
            try r9Write("ref: refs/heads/x\n", to: folder + "/HEAD")
            return folder
        }
        let rows: [(relative: String, limit: Int, admin: Bool)] = [
            ("config", 1 << 20, false), ("config.worktree", 1 << 20, false), ("HEAD", 8 << 10, false),
            ("gitdir", 8 << 10, true), ("commondir", 8 << 10, true), ("HEAD", 8 << 10, true),
            ("locked", 64 << 10, true), ("config.worktree", 1 << 20, true),
        ]
        for row in rows {
            for (size, refused) in [(row.limit, false), (row.limit + 1, true)] {
                let (repo, common) = try fresh()
                let folder = try row.admin ? adminFolder(common) : common
                try r9Sized(folder + "/" + row.relative, bytes: size)
                let found = locate(repo)
                if refused {
                    #expect(found.r9Failure == .repositoryStateTooLarge, "\(row) at \(size)")
                } else {
                    #expect(found.r9Success != nil, "\(row) at \(size): \(String(describing: found.r9Failure))")
                }
            }
        }

        let (honest, honestCommon) = try fresh()
        let honestFolder = try adminFolder(honestCommon)
        try r9Write("lane\n", to: honestFolder + "/locked")
        #expect(locate(honest).r9Success != nil, "an honest admin folder was refused")

        let (fifo, fifoCommon) = try fresh()
        let fifoFolder = fifoCommon + "/worktrees/x"
        try FileManager.default.createDirectory(atPath: fifoFolder, withIntermediateDirectories: true)
        #expect(mkfifo(fifoFolder + "/gitdir", 0o600) == 0)
        #expect(locate(fifo).r9Failure == .linkBelowRoot)

        let (linked, linkedCommon) = try fresh()
        try FileManager.default.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: linkedCommon + "/worktrees", withIntermediateDirectories: false)
        #expect(symlink(root + "/elsewhere", linkedCommon + "/worktrees/y") == 0)
        #expect(locate(linked).r9Failure == .linkBelowRoot)

        let (crowded, crowdedCommon) = try fresh()
        try FileManager.default.createDirectory(atPath: crowdedCommon + "/worktrees", withIntermediateDirectories: false)
        for index in 0..<4097 {
            #expect(FileManager.default.createFile(atPath: crowdedCommon + "/worktrees/e\(index)", contents: nil))
        }
        #expect(locate(crowded).r9Failure == .repositoryStateTooLarge)
        try FileManager.default.removeItem(atPath: crowdedCommon + "/worktrees/e0")
        #expect(locate(crowded).r9Success != nil, "4096 entries were refused")
    }

    /// Protects the same check through the runner: a `worktree list` in a repository whose `worktrees/x/gitdir` is 1 MiB
    /// (sparse) is refused `.repositoryStateTooLarge` before anything is spawned (the stand-in would answer at once).
    /// Fails with the check removed: the stand-in's answer comes back. Both platforms.
    @Test(.timeLimit(.minutes(1))) func aListingOfAnOversizedAdminFileIsNeverSpawned() async throws {
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let common = try r9HandmadeRepository(at: repo)
        try FileManager.default.createDirectory(atPath: common + "/worktrees/x", withIntermediateDirectories: true)
        try r9Sized(common + "/worktrees/x/gitdir", bytes: 1 << 20)
        let runner = GitRunner(executable: try r9StandIn(in: root, worktree: .answer))
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            _ = try await runner.run(["worktree", "list", "--porcelain"], in: repo, timeout: 30)
        }
    }

    // MARK: S8-5: no stray descriptor in a child on musl

    #if os(Linux)
    /// Pins `GitRunner.descriptorsToCloseInChild` (the list `launchPOSIX` closes on musl), on every Linux: a raw pipe the
    /// test holds (no `O_CLOEXEC`) is listed, nothing below 3 is, and the list is ascending. With `/proc` mounted (every
    /// test machine) this is the listing branch. Linux (glibc and musl).
    @Test func theDescriptorListNamesEveryOpenDescriptorAboveTwo() throws {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        defer {
            close(ends[0])
            close(ends[1])
        }
        let listed = GitRunner.descriptorsToCloseInChild()
        #expect(listed.contains(ends[0]) && listed.contains(ends[1]), "\(ends) not in \(listed.prefix(64))")
        #expect(!listed.contains { $0 < 3 })
        #expect(listed == listed.sorted())
    }
    #endif

    #if canImport(Musl)
    /// The musl twin of round eight's `aChildInheritsNoStrayDescriptorOnGlibc`: the test holds a raw pipe (no
    /// `O_CLOEXEC`) and starts a call whose child sleeps; once the child runs, the test closes its write end, and the
    /// read end must see end of file at once, which it does only when no child holds a copy. Protects `launchPOSIX`'s
    /// `#elseif canImport(Musl)` close actions. Fails with that branch removed: the shell and its `sleep` inherit the
    /// write end and the read end stays open until they exit (6 s). Linux (musl, the static build) only.
    @Test func aChildInheritsNoStrayDescriptorOnMusl() async throws {
        let root = try r9Temporary()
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

    // MARK: S8-1: the restore's object walk goes through a file

    /// Protects `HydrangeaRestore.verifyPromisedTips` (class P): the `rev-list --objects` walk is written to a scratch
    /// file and read back line by line. With real git, a promised tip of a one-commit repository verifies (honest use);
    /// with the redirected limit lowered to 16 bytes (DEBUG; the walk prints 3 lines of 41) the verification fails
    /// closed with `.readOutputTooLarge`, never a partial pass; and no `hydrangea-verify-*` scratch folder is left
    /// behind by either call. Fails with the walk back on `git.run` (the old form): the lowered redirected limit does
    /// not apply, and the second call passes. Fails with the scratch's `defer` removal gone: a folder is left. Records an
    /// issue when no git is found. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aPromisedTipWalkPastItsLimitFailsClosedAndLeavesNoScratch() async throws {
        #if DEBUG
        guard let git = r9Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r9Repository(git, at: repo)
        try r9Write("one\n", to: repo + "/f")
        try r9Run(git, ["add", "f"], in: repo)
        try r9Run(git, ["commit", "-q", "-m", "one"], in: repo)
        let tip = try String(contentsOfFile: repo + "/.git/refs/heads/main", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let project = UUID()
        let head = HydrangeaPinnedHead(
            projectUUID: project, stream: .history, writerDeviceID: "device", manifestID: "manifest",
            ownerGeneration: 1, snapshotSeq: 1)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: "device", projectUUID: project, history: head, rootCheckout: head,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)], headBranch: "main",
            headTipSHA: tip)
        let restore = HydrangeaRestore(
            git: GitRunner(executable: git),
            store: HydrangeaShardStore(root: URL(fileURLWithPath: root + "/store"), keyProvider: { _ in nil }),
            keyProvider: { _ in nil })
        let before = r9VerifyScratches()
        try await r9WithFixtures(root) {
            try await restore.verifyPromisedTips(pin, repoPath: repo)
            await HostGitHardening.$testRedirectedOutputLimit.withValue(16) {
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    try await restore.verifyPromisedTips(pin, repoPath: repo)
                }
            }
        }
        // Another suite's restore may hold a scratch folder of its own for a moment: wait for those to go.
        var left = r9VerifyScratches().subtracting(before)
        for _ in 0..<100 where !left.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
            left = r9VerifyScratches().subtracting(before)
        }
        #expect(left.isEmpty, "scratch left behind: \(left)")
        #endif
    }

    // MARK: S8-12: the staging forms the shared list missed

    /// Protects `isStagingCall`'s forms beyond R8's shared list (`stagingFormsBeyondTheSharedList`,
    /// `updateIndexStagesAPath`): `apply -3`/`--3way` (abbreviated too)/`--cached`, `update-index` with a path, `--stdin`
    /// or `--again`, `checkout-index` and `pull` stage or check out; `update-index --refresh` with no path and
    /// `update-index --force-remove` (the follower's own form) do not, nor do `apply --check`/`--stat`. Fails with the
    /// two additions removed from `isStagingCall`: every staging row reads as not staging. Both platforms.
    @Test func theStagingFormsGitWritesAreCounted() {
        let staging: [[String]] = [
            ["apply", "-3", "p"], ["apply", "--3way", "p"], ["apply", "--3w", "p"], ["apply", "-R3", "p"],
            ["apply", "--cached", "p"], ["apply", "--cach", "p"],
            ["update-index", "f"], ["update-index", "--", "f"], ["update-index", "--chmod=+x", "f"],
            ["update-index", "-q", "--stdin"], ["update-index", "--again"], ["update-index", "-g"],
            ["checkout-index", "-a"], ["checkout-index", "--", "f"], ["pull"], ["pull", "origin", "main"],
        ]
        for args in staging {
            #expect(HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
        let reading: [[String]] = [
            ["update-index", "-q", "--refresh"], ["update-index", "--really-refresh"],
            ["update-index", "--force-remove", "--", "f"], ["apply", "--check", "p"], ["apply", "--stat", "p"],
        ]
        for args in reading {
            #expect(!HostGitHardening.stagesOrChecksOut(args), "\(args)")
        }
    }
}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r9Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r9-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r9Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The names of the restore's scratch folders (`hydrangea-verify-*`) in the temporary directory right now.
private func r9VerifyScratches() -> Set<String> {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
    return Set(names.filter { $0.hasPrefix("hydrangea-verify-") })
}

/// A regular file of `bytes` bytes made by truncation (sparse: no disk is written).
private func r9Sized(_ path: String, bytes: Int) throws {
    if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    guard FileManager.default.createFile(atPath: path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(bytes))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r9HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r9Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// One line of the floods: 63 bytes and a newline.
private let r9Line = String(String(repeating: "0123456789abcdef", count: 4).dropLast())

/// The bytes the flood prints: 2048 lines of 64 bytes (128 KiB), twice the lowered limit of 64 KiB.
private let r9FloodBytes = 2048 * 64

/// POSIX `sh`: print `r9Line` 2048 times (128 KiB) and end; no external program.
private let r9FloodScript =
    "i=0; while [ \"$i\" -lt 2048 ]; do printf '%s\\n' '\(r9Line)'; i=$((i + 1)); done"

private enum R9WorktreeAnswer { case flood, answer }

/// A stand-in named `git` in `<root>/bin-<mode>` (POSIX `sh`): `version` answers a made-up version; `worktree` either
/// prints the flood on standard output from a background job and sleeps 60 s as the group's leader (`.flood`), or
/// prints one line and exits 0 (`.answer`); anything else exits 1. Returns its path.
private func r9StandIn(in root: String, worktree: R9WorktreeAnswer) throws -> String {
    let bin = root + (worktree == .flood ? "/bin-flood" : "/bin-answer")
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let standIn = bin + "/git"
    let action = worktree == .flood ? "flood & exec sleep 60" : "printf '%s\\n' 'worktree /w'; exit 0"
    try r9Write("""
        #!/bin/sh
        if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
        flood() { \(r9FloodScript); }
        for argument in "$@"; do
          case "$argument" in
            worktree) \(action) ;;
          esac
        done
        exit 1

        """, to: standIn)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    return standIn
}

/// The machine's git for direct runs; nil when there is none.
private func r9Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

private struct R9GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// git started directly (not through the runner), with no system or global config, `HOME` the folder itself and a
/// made-up identity; bounded at 60 s (then terminated). Throws on a non-zero exit or the bound.
private func r9Run(_ git: String, _ args: [String], in cwd: String) throws {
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
        throw R9GitFailure(arguments: args, status: -1)
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R9GitFailure(arguments: args, status: process.terminationStatus)
    }
}

/// A repository on an unborn `main`, made with plain git, with a local made-up identity.
private func r9Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r9Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r9Run(git, ["config", "user.name", "t"], in: path)
    try r9Run(git, ["config", "user.email", "t@t.invalid"], in: path)
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's), as round six's tests do.
private func r9WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r9Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {
    fileprivate var r9Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r9Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
