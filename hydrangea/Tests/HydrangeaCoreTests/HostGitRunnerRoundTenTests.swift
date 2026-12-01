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

// h3-sdk-fix-10, writer R10-WB (the runner): a git call that is not a read, with a location, whose captured output passes
// its limit is no longer killed there (P10-5, R9-4, H3-D228, the twin of the app's H3-D178): it drains to its end, its
// after-call steps run on git's real status, and then it throws `.readOutputTooLarge`; a read is still killed as round 9
// built it. A discarding streaming drain stops at the abort (TW-X6i-2). The report (`h3-sdk-fix-10-wb.md`) names for each
// test the one edit that makes it fail. Real git runs only in throwaway folders with made-up values, an empty global file
// and no system file; every child has a bound and every test a time limit. Floods are small (at most about 190 KiB, a
// few times a lowered limit of 64 KiB or less), never real-size.

#if !os(Windows)
@Suite("Host git (SDK): round ten, the drain of writes", .serialized)
struct DrainRoundTenTests {
    // MARK: WB-1: a write past its limit runs to its end

    /// Protects `GitRunner.drainsPastLimit` in `runCapturing` (P10-5, H3-D228): `rm -r -f --cached .` over 3,000 tracked
    /// files with 58-byte names prints one `rm '<path>'` line per file (about 188 KiB, three times the call's own limit
    /// of 64 KiB, and more than the limit plus a pipe's buffer). The call throws `.readOutputTooLarge` AND git ran to its
    /// end: `ls-files` afterwards lists nothing (git wrote the index after its last line). Fails with `drainsPastLimit`
    /// returning `false` (the readers close at the limit and the group is killed: git dies of SIGPIPE or SIGTERM before
    /// it writes the index, so `ls-files` still lists the files). Both platforms.
    @Test(.timeLimit(.minutes(5))) func aWriteThatFloodsRunsToItsEndAndThrowsAfter() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        for index in 0..<3000 {
            try r10Write("\(index)\n", to: repo + "/" + r10LongName(index, length: 58))
        }
        try r10Run(git, ["add", "-A"], in: repo)
        let before = try r10Output(git, ["ls-files"], in: repo, root: root)
        #expect(before.split(separator: "\n").count == 3000)

        let runner = GitRunner(executable: git)
        let started = ContinuousClock.now
        try await r10WithFixtures(root) {
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                _ = try await runner.run(
                    ["rm", "-r", "-f", "--cached", "."], in: repo, timeout: 120, outputLimit: 64 << 10)
            }
        }
        #expect(ContinuousClock.now - started < .seconds(110))
        let after = try r10Output(git, ["ls-files"], in: repo, root: root)
        #expect(after.isEmpty, "git did not run to its end: \(after.split(separator: "\n").count) entries left")
        #endif
    }

    /// Protects the after-steps of a drained call (R9-4): `worktree add --detach <dir> HEAD` with the call's own limit of
    /// 16 bytes (git's "Preparing worktree …" line passes it) throws `.readOutputTooLarge`, AND the profile's after-steps
    /// ran (the DEBUG hook `HostGitHardening.testBeforeReplay`, run only by `finishProfiledCall`, recorded it) and left
    /// the pointers as `HostGitSDKProfile.fixUpWorktree` leaves them: `<dir>/.git` names the admin folder
    /// `<repo>/.git/worktrees/<n>` (never the profile's copy) and that folder's `gitdir` names `<dir>/.git`. Fails with
    /// `drainsPastLimit` returning `false` (the call throws before its after-steps: the hook never ran; git, killed at its
    /// first line, may not have made the worktree). The pointer half alone may hold under that revert with a git that
    /// writes the real admin folder itself (git 2.56); the hook half bites with every git. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aWorktreeAddThatFloodsGetsItsFixUp() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        try r10Run(git, ["commit", "-q", "--allow-empty", "-m", "r10 base"], in: repo)
        let worktree = root + "/lane"
        let afterSteps = R10Flag()
        let runner = GitRunner(executable: git)
        try await r10WithFixtures(root) {
            await HostGitHardening.$testBeforeReplay.withValue({ afterSteps.set() }) {
                _ = await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.run(
                        ["worktree", "add", "--detach", worktree, "HEAD"], in: repo, timeout: 60, outputLimit: 16)
                }
            }
        }
        #expect(afterSteps.isSet, "the after-steps of the drained call did not run")
        let pointer = try #require(r10Read(worktree + "/.git"), "the worktree was not made")
        #expect(pointer.hasPrefix("gitdir: "), "\(pointer)")
        let admin = String(pointer.dropFirst("gitdir: ".count))
        #expect(admin.hasPrefix(repo + "/.git/worktrees/"), "the pointer names \(admin)")
        #expect(r10Read(admin + "/gitdir") == worktree + "/.git")
        #endif
    }

    /// Protects the drain of `runStreamingInput` (P10-5): `hash-object -w --stdin-paths` fed 4,000 paths of small files
    /// (about 250 KB of paths, more than a pipe holds, in chunks of 50 paths) prints one 41-byte id per path (about
    /// 160 KiB) against the general limit lowered to 64 KiB (DEBUG, task-local). The call throws `.readOutputTooLarge`
    /// after git has run to its end: the object of the LAST path exists (`cat-file -e`). Fails with the line
    /// `guard !drains else { return }` deleted from `runStreamingInput`'s `onOverflow` (the abort fires and the group is
    /// killed at the limit: the pump stops, the last path is never sent, its object is never written). Both platforms.
    @Test(.timeLimit(.minutes(5))) func aStreamedWriteThatFloodsRunsToItsEnd() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        try FileManager.default.createDirectory(atPath: repo + "/d", withIntermediateDirectories: true)
        var paths: [String] = []
        for index in 0..<4000 {
            let path = "d/" + r10LongName(index, length: 60)
            try r10Write("r10 object \(index)\n", to: repo + "/" + path)
            paths.append(path)
        }
        let chunks = stride(from: 0, to: paths.count, by: 50).map { start in
            Data(paths[start..<min(start + 50, paths.count)].map { $0 + "\n" }.joined().utf8)
        }
        let runner = GitRunner(executable: git)
        try await r10WithFixtures(root) {
            await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
                _ = await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.runStreamingInput(
                        ["hash-object", "-w", "--stdin-paths"], in: repo, timeout: 90
                    ) { sink in
                        for chunk in chunks { try await sink.write(chunk) }
                    }
                }
            }
        }
        let last = try r10Output(git, ["hash-object", paths[paths.count - 1]], in: repo, root: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!last.isEmpty)
        do {
            try r10Run(git, ["cat-file", "-e", last], in: repo)
        } catch {
            Issue.record("the last object was not written: \(error)")
        }
        #endif
    }

    /// Protects the drain of `runRedirected`'s output file (P10-5, `copyToEnd`'s `discardPastLimit`): `pack-objects
    /// --stdout --revs` (stdin `HEAD`) of a repository holding a 192 KiB blob of made-up incompressible bytes, with the
    /// file's own limit of 1 KiB, throws `.readOutputTooLarge`, leaves the file empty, AND ran its after-steps on git's
    /// real status 0 (the DEBUG hook `HostGitHardening.testBeforeReplay` recorded it: git exited by itself, the copy
    /// having read on to EOF). With a limit of 1 MiB the file holds a pack (`PACK`). Fails with the copy started with
    /// `discardPastLimit: false` in `runRedirectedCapturing` (the copy stops at the limit and kills the group: git dies
    /// before its end, the call throws before its after-steps, the hook never ran). Both platforms.
    @Test(.timeLimit(.minutes(3))) func aRedirectedWriteThatOverflowsItsFileDrains() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        try r10MadeUpBytes(192 << 10).write(to: URL(fileURLWithPath: repo + "/blob.bin"))
        try r10Run(git, ["add", "blob.bin"], in: repo)
        try r10Run(git, ["commit", "-q", "-m", "r10 blob"], in: repo)
        try r10Write("HEAD\n", to: root + "/revs")
        let revs = URL(fileURLWithPath: root + "/revs")
        let flooded = URL(fileURLWithPath: root + "/flooded.pack")
        let whole = URL(fileURLWithPath: root + "/whole.pack")
        let afterSteps = R10Flag()
        let runner = GitRunner(executable: git)
        try await r10WithFixtures(root) {
            await HostGitHardening.$testBeforeReplay.withValue({ afterSteps.set() }) {
                await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                    _ = try await runner.runRedirected(
                        ["pack-objects", "--stdout", "--revs"], in: repo, stdinFile: revs, stdoutFile: flooded,
                        timeout: 60, outputLimit: 1024)
                }
            }
            #expect(afterSteps.isSet, "the drained call did not run to its end and its after-steps")
            let left = (try? FileManager.default.attributesOfItem(atPath: flooded.path))?[.size] as? NSNumber
            #expect(left?.intValue == 0, "the refused output was kept: \(String(describing: left))")

            let result = try await runner.runRedirected(
                ["pack-objects", "--stdout", "--revs"], in: repo, stdinFile: revs, stdoutFile: whole,
                timeout: 60, outputLimit: 1 << 20)
            #expect(result.ok, "\(result.stderr)")
            let pack = try Data(contentsOf: whole)
            #expect(pack.prefix(4) == Data("PACK".utf8))
        }
        #endif
    }

    /// Pins round 9's kill of a READ (H3-D228 leaves it): `log -1 --format=%B` of a commit whose message is 128 KiB,
    /// under the profile, with the general limit lowered to 64 KiB (DEBUG), throws `.readOutputTooLarge` well within
    /// its 60 s bound, and its after-steps never ran (the DEBUG hook `HostGitHardening.testBeforeReplay` stayed unset:
    /// the call was refused at the limit). Fails with `drainsPastLimit` returning `true` for every call (the read runs
    /// to its end and its after-steps run: the hook is set). Both platforms.
    @Test(.timeLimit(.minutes(3))) func aReadThatFloodsIsStillKilled() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        try r10Write(String(repeating: r10Line + "\n", count: 2048), to: root + "/message")
        try r10Run(git, ["commit", "-q", "--allow-empty", "--cleanup=verbatim", "-F", root + "/message"], in: repo)
        let afterSteps = R10Flag()
        let runner = GitRunner(executable: git)
        let started = ContinuousClock.now
        try await r10WithFixtures(root) {
            await HostGitHardening.$testBeforeReplay.withValue({ afterSteps.set() }) {
                await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
                    _ = await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
                        _ = try await runner.run(["log", "-1", "--format=%B", "HEAD", "--"], in: repo, timeout: 60)
                    }
                }
            }
        }
        #expect(ContinuousClock.now - started < .seconds(45))
        #expect(!afterSteps.isSet, "the read was let run to its end")
        #endif
    }

    // MARK: WB-2: a discarding drain stops at the abort

    /// Protects TW-X6i-2 (`readToEndOrAbort`'s `if abort.hasFired { break }` while discarding): the drain's loop in
    /// discard mode (DEBUG seam `GitRunner.testDiscardingDrain`) over a 512 KiB sparse regular file (a read never meets
    /// `EAGAIN` there, as a pipe a writer keeps full), limit 1 KiB, with the abort already fired, keeps at most 1 KiB and
    /// stops within two chunks of 64 KiB (the file's offset is at most 128 KiB). With the abort not fired it reads the
    /// file to its end (offset 512 KiB) and keeps nothing. Fails with `if abort.hasFired { break }` deleted (the loop
    /// reads the file to its end: offset 512 KiB). A pipe would not show it: there the loop meets `EAGAIN` and sees the
    /// abort through `poll(2)`. Both platforms.
    @Test(.timeLimit(.minutes(1))) func aDiscardingDrainStopsAtTheAbort() throws {
        #if DEBUG
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let path = root + "/sparse"
        guard FileManager.default.createFile(atPath: path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 512 << 10)
        try handle.close()
        for fired in [true, false] {
            let fd = open(path, O_RDONLY)
            #expect(fd >= 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            let kept = GitRunner.testDiscardingDrain(fd, limit: 1024, abortFired: fired)
            let offset = lseek(fd, 0, SEEK_CUR)
            #expect(kept <= 1024, "kept \(kept)")
            if fired {
                #expect(offset <= 128 << 10, "the drain read on after the abort: offset \(offset)")
            } else {
                #expect(offset == 512 << 10, "the drain did not read to the end: offset \(offset)")
            }
        }
        #endif
    }

    // MARK: FC (RR2-7): the branches of the drain that the tests above leave alone
    //
    // A stand-in named `git` (POSIX `sh`, in the test's folder) stands for git where real git cannot be made to hold a
    // state at will: for the verbs `rm`, `pack-objects` and `hash-object` it prints 96 KiB (more than every limit the
    // tests lower) and then, by the word in the file `<root>/mode`, parks (`sleep 60`, bounded; it touches `flooded`
    // first), ends by itself with status 0 (`finish`), or closes its standard output, sleeps 3 s and ends with status 0
    // (`close`; it touches `ended` last); every other word is passed to the real git (`exec`), so the profile's own
    // calls work. The three verbs are located writes the profile accepts, one for each of the runner's three paths
    // (`run`, `runRedirected`, `runStreamingInput`). Nothing here sleeps to wait for the runner: a marker file or a hook
    // places each step; the one pause (1 s) lets a drain that has just been flooded count the bytes before a step that
    // would hide the count (the producer's error, a cancel) is taken. Whatever a test starts is ended on every path: a
    // call is ended by its own time limit or by the cancel of the task that runs it (`defer`), which kills the child's
    // group, and the stand-in's `sleep` is bounded at 60 s.

    #if DEBUG
    /// The three paths of the runner, each with the located write that reaches it.
    private enum R10FcPath: CaseIterable { case captured, redirected, streamed }

    private struct R10FcProducerFailure: Error {}

    /// A count raised from a `@Sendable` closure and read by the test.
    private final class R10FcCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func bump() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    /// The stand-in `git` of this section, in `<root>/bin/git`; `git` is the real one it passes everything else to.
    private static func r10FcStandIn(root: String, git: String) throws {
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let standIn = bin + "/git"
        try r10Write("""
            #!/bin/sh
            PATH=/usr/bin:/bin
            HOLD='\(root)'
            for argument in "$@"; do
              case "$argument" in
                rm|pack-objects|hash-object)
                  case "$(cat "$HOLD/mode")" in
                    errflood) exec head -c 98304 /dev/zero >&2 ;;
                  esac
                  head -c 98304 /dev/zero
                  case "$(cat "$HOLD/mode")" in
                    park) : > "$HOLD/flooded"; exec sleep 60 ;;
                    finish) exit 0 ;;
                    close) exec >&-; sleep 3; : > "$HOLD/ended"; exit 0 ;;
                  esac
                  exit 1 ;;
              esac
            done
            exec \(git) "$@"

            """, to: standIn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    }

    /// One call of `path`'s runner entry point against the stand-in, with `afterStep` as the DEBUG hook that only the
    /// profile's after-steps run. `.captured`: `run(["rm", "-r", "-f", "--cached", "."])` with its own limit of 1 KiB;
    /// `.redirected`: `runRedirected(["pack-objects", "--stdout", "--revs"])` into `<root>/out.pack` with its own file
    /// limit of 1 KiB; `.streamed`: `runStreamingInput(["hash-object", "-w", "--stdin-paths"])` with the general limit
    /// lowered to 64 KiB, whose producer is `producer` (none: it returns at once and EOF is sent). `timeout` is the
    /// call's time limit (the idle one for `.streamed`).
    private static func r10FcDrive(
        _ path: R10FcPath, runner: GitRunner, repo: String, root: String, timeout: TimeInterval,
        afterStep: (@Sendable () async -> Void)?,
        producer: (@Sendable (GitStreamingInputSink) async throws -> Void)? = nil
    ) async throws {
        try await r10WithFixtures(root) {
            try await HostGitHardening.$testBeforeReplay.withValue(afterStep) {
                switch path {
                case .captured:
                    _ = try await runner.run(
                        ["rm", "-r", "-f", "--cached", "."], in: repo, timeout: timeout, outputLimit: 1024)
                case .redirected:
                    _ = try await runner.runRedirected(
                        ["pack-objects", "--stdout", "--revs"], in: repo, stdinFile: nil,
                        stdoutFile: URL(fileURLWithPath: root + "/out.pack"), timeout: timeout, outputLimit: 1024)
                case .streamed:
                    try await HostGitHardening.$testDefaultCapturedOutputLimit.withValue(64 << 10) {
                        _ = try await runner.runStreamingInput(
                            ["hash-object", "-w", "--stdin-paths"], in: repo, timeout: timeout
                        ) { sink in
                            if let producer { try await producer(sink) }
                        }
                    }
                }
            }
        }
    }

    /// True once `path` exists, false after `seconds` without it (polled every 20 ms).
    private static func r10FcWait(for path: String, seconds: Double) async -> Bool {
        let limit = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < limit {
            if FileManager.default.fileExists(atPath: path) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return FileManager.default.fileExists(atPath: path)
    }

    /// The folder, repository and stand-in of one test of this section, and the runner that uses the stand-in.
    private static func r10FcSetUp(_ git: String) throws -> (root: String, repo: String, runner: GitRunner) {
        let root = try r10Temporary()
        let repo = root + "/repo"
        try r10Repository(git, at: repo)
        try r10FcStandIn(root: root, git: git)
        return (root, repo, GitRunner(executable: root + "/bin/git"))
    }
    #endif

    /// r10-fc-1 (RR2-7 (a), Difference 1): a draining call that is ended anyway by its time limit is refused for its
    /// output, not for its time: on each of the runner's three paths the stand-in prints 96 KiB, past the call's limit,
    /// and then does not end; the time limit (4 s) ends it. The call throws `.readOutputTooLarge` (not `GitError
    /// .timedOut`) within 30 s and no after-step runs (the DEBUG hook `testBeforeReplay` stays unset). Fails, each path
    /// on its own, with one edit: in `runCapturing` `if overflowed.isSet && (!drains || killed.isSet) {` changed to
    /// `if overflowed.isSet && !drains {` (row r10-fc-1a: `.captured` throws the time-out); in `runRedirectedCapturing`
    /// `if overLimit && (!drains || killed.isSet) {` changed to `if overLimit && !drains {` (r10-fc-1b); in
    /// `runStreamingInput` `if overflowed.isSet && (!drains || killed.isSet || producerError != nil) {` changed to
    /// `if overflowed.isSet && (!drains || producerError != nil) {` (r10-fc-1c). The stand-in's flood is read in
    /// milliseconds; the margin before the time limit is the 4 s. Both platforms.
    @Test(.timeLimit(.minutes(5))) func aDrainEndedByItsTimeLimitIsRefusedForItsOutput() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in R10FcPath.allCases {
            try r10Write("park", to: root + "/mode")
            let afterSteps = R10Flag()
            let started = ContinuousClock.now
            await #expect(throws: HostGitSDKRefusal.readOutputTooLarge, "\(path)") {
                try await Self.r10FcDrive(
                    path, runner: runner, repo: repo, root: root, timeout: 4, afterStep: { afterSteps.set() })
            }
            #expect(ContinuousClock.now - started < .seconds(30), "\(path): the child was not ended at the time limit")
            #expect(!afterSteps.isSet, "\(path): an after-step ran for a call that was ended")
        }
        #endif
    }

    /// r10-fc-2 (RR2-7 (c)): a draining streamed call whose producer fails after the output passed the limit is refused
    /// for its output, before the producer's error, and runs no after-step. The stand-in prints 96 KiB (limit 64 KiB)
    /// and touches `flooded`; the producer waits for that file and for a further second (the drains count the flood
    /// in that time, before the producer's failure tears the stream down), then throws. The call throws `.readOutputTooLarge`
    /// (the order the code gives: the overflow is named first, as the app orders it) within 30 s, not the producer's
    /// error; the DEBUG hook `testBeforeReplay` stays unset. Fails with one edit: in `runStreamingInput`
    /// `if overflowed.isSet && (!drains || killed.isSet || producerError != nil) {` changed to
    /// `if overflowed.isSet && (!drains || killed.isSet) {` (the producer's error is thrown). Both platforms.
    @Test(.timeLimit(.minutes(3))) func aDrainWhoseProducerFailsIsRefusedForItsOutputFirst() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try r10Write("park", to: root + "/mode")
        let marker = root + "/flooded"
        let afterSteps = R10Flag()
        let started = ContinuousClock.now
        await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
            try await Self.r10FcDrive(
                .streamed, runner: runner, repo: repo, root: root, timeout: 120, afterStep: { afterSteps.set() },
                producer: { _ in
                    _ = await Self.r10FcWait(for: marker, seconds: 60)
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    throw R10FcProducerFailure()
                })
        }
        #expect(ContinuousClock.now - started < .seconds(30), "the child was not ended with the failed producer")
        #expect(!afterSteps.isSet, "an after-step ran for a call whose producer failed")
        #endif
    }

    /// r10-fc-3 (RR2-7 (d), cancel during the drain): the calling task is cancelled while the call is draining. On each
    /// of the three paths the stand-in prints 96 KiB and parks (it touched `flooded`); the test waits for the file and
    /// one second more (the flood is counted), cancels the task, and the call throws `CancellationError` (not
    /// `.readOutputTooLarge`, though the output passed the limit) well within 40 s of its 60-s park: the cancel ended
    /// the child; no after-step ran (the DEBUG hook stays unset). Fails, each path on its own, with one edit: the line
    /// `if Task.isCancelled { throw CancellationError() }` deleted from the block that follows the line named in
    /// r10-fc-1a, `-1b` or `-1c` (rows r10-fc-3a, `-3b`, `-3c`): the call then throws `.readOutputTooLarge`. Both
    /// platforms.
    @Test(.timeLimit(.minutes(5))) func aDrainCancelledWhileDrainingEndsInCancellation() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in R10FcPath.allCases {
            try r10Write("park", to: root + "/mode")
            try? FileManager.default.removeItem(atPath: root + "/flooded")
            let afterSteps = R10Flag()
            let started = ContinuousClock.now
            let task = Task {
                try await Self.r10FcDrive(
                    path, runner: runner, repo: repo, root: root, timeout: 120, afterStep: { afterSteps.set() })
            }
            defer { task.cancel() }
            let flooded = await Self.r10FcWait(for: root + "/flooded", seconds: 60)
            #expect(flooded, "\(path): the stand-in did not flood")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            task.cancel()
            await #expect(throws: CancellationError.self, "\(path)") { try await task.value }
            #expect(ContinuousClock.now - started < .seconds(40), "\(path): the cancel did not end the child")
            #expect(!afterSteps.isSet, "\(path): an after-step ran for a cancelled call")
        }
        #endif
    }

    /// r10-fc-4 (RR2-7 (d), cancel after git ended): the task is cancelled after git has ended and before the call
    /// returns, placed by the DEBUG hook `testBeforeReplay` (run by the after-steps, inline in the call's own task),
    /// which cancels the current task. On each path the stand-in prints 96 KiB and ends with status 0; the after-steps
    /// run once (the hook counted once: they ran on git's real status), and the call then throws `CancellationError`,
    /// not `.readOutputTooLarge`. Fails, each path on its own, with one edit: the line `if Task.isCancelled { throw
    /// CancellationError() }` deleted from the last `if overflowed.isSet {` block of `runCapturing` (r10-fc-4a), from
    /// the last `if overLimit {` block of `runRedirectedCapturing` (r10-fc-4b) or from the last `if overflowed.isSet {`
    /// block of `runStreamingInput` (r10-fc-4c): the call then throws `.readOutputTooLarge`. Deterministic: no wait.
    /// Both platforms.
    @Test(.timeLimit(.minutes(3))) func aDrainCancelledAfterGitEndedRunsItsStepsOnceThenCancels() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in R10FcPath.allCases {
            try r10Write("finish", to: root + "/mode")
            let steps = R10FcCount()
            let task = Task {
                try await Self.r10FcDrive(
                    path, runner: runner, repo: repo, root: root, timeout: 60,
                    afterStep: {
                        steps.bump()
                        withUnsafeCurrentTask { (current: UnsafeCurrentTask?) in
                            if let current { current.cancel() }
                        }
                    })
            }
            defer { task.cancel() }
            await #expect(throws: CancellationError.self, "\(path)") { try await task.value }
            #expect(steps.value == 1, "\(path): the after-steps ran \(steps.value) times")
        }
        #endif
    }

    /// r10-fc-5 (RR2-7, `copyToEnd`'s `if !discardPastLimit { onStop() }`): a draining redirected call whose output
    /// passed the file's limit is not killed when the copy ends, even if git has closed its standard output and not yet
    /// exited. The stand-in prints 96 KiB (file limit 1 KiB), closes its standard output, sleeps 3 s, touches `ended`
    /// and exits 0. The copy reaches EOF at once; the call must wait for the exit: it throws `.readOutputTooLarge`
    /// AFTER the stand-in ended (`ended` exists), its after-steps ran on the real status 0 (the DEBUG hook is set), and
    /// the file is empty. Fails with one edit: in `copyToEnd` `if !discardPastLimit { onStop() }` changed to `onStop()`
    /// (the group is killed at the copy's end, long before the 3 s: `ended` is never touched, the status is a signal and
    /// the hook never runs). Timing: the 3 s is the margin the copy has to end and kill before the stand-in exits; it
    /// ends in milliseconds. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aRedirectedDrainIsNotKilledWhenItsCopyEnds() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try r10Write("close", to: root + "/mode")
        let afterSteps = R10Flag()
        await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
            try await Self.r10FcDrive(
                .redirected, runner: runner, repo: repo, root: root, timeout: 60, afterStep: { afterSteps.set() })
        }
        #expect(FileManager.default.fileExists(atPath: root + "/ended"), "git was ended before its own exit")
        #expect(afterSteps.isSet, "the after-steps did not run on git's real status")
        let left = (try? FileManager.default.attributesOfItem(atPath: root + "/out.pack"))?[.size] as? NSNumber
        #expect(left?.intValue == 0, "the refused output was kept: \(String(describing: left))")
        #endif
    }

    /// r10-fd-2 (RR4-4, from RR2-7): a draining call on the plain `run` path whose flood is on STANDARD ERROR only. The
    /// stand-in (mode `errflood`) prints nothing on standard output, 96 KiB on standard error (the call's own limit is
    /// 1 KiB) and ends with status 0. The call throws `.readOutputTooLarge` AND its write finished with its steps run
    /// (the DEBUG hook `testBeforeReplay` is set). Fails with one edit: in `runCapturing` the standard-error reader's
    /// `discardPastLimit: drains` changed to `discardPastLimit: false`: that reader then stops at the limit and the
    /// call is ended there, not drained, so the stand-in is cut off before its exit, the status is not git's real 0, the
    /// after-steps are skipped and the hook stays unset (the expectation on the hook fails; the call still throws
    /// `.readOutputTooLarge`). The stand-in `exec`s `head` for the flood, so that a closed pipe ends the stand-in itself
    /// (a script that ran `head` and then `exit 0` would exit 0 whatever became of `head`: measured on Linux, the edit
    /// above then did not fail). Timing: the flood is read in milliseconds. Both platforms.
    @Test(.timeLimit(.minutes(3))) func aDrainWhoseFloodIsOnStandardErrorAloneRunsItsSteps() async throws {
        #if DEBUG
        guard let git = r10Git() else {
            Issue.record("no git found for this test")
            return
        }
        let (root, repo, runner) = try Self.r10FcSetUp(git)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try r10Write("errflood", to: root + "/mode")
        let afterSteps = R10Flag()
        let started = ContinuousClock.now
        await #expect(throws: HostGitSDKRefusal.readOutputTooLarge) {
            try await Self.r10FcDrive(
                .captured, runner: runner, repo: repo, root: root, timeout: 60, afterStep: { afterSteps.set() })
        }
        #expect(ContinuousClock.now - started < .seconds(30), "the call was not ended")
        #expect(afterSteps.isSet, "the after-steps of the drained call did not run")
        #endif
    }
}

// MARK: helpers

/// A fresh folder under the temporary directory (`nucleic-tests-r10-<8 hex>`), canonical; the caller removes it.
private func r10Temporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-\(suffix)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r10Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The file's text, nil when it cannot be read; one trailing newline dropped.
private func r10Read(_ path: String) -> String? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    var text = String(decoding: data, as: UTF8.self)
    if text.hasSuffix("\n") { text.removeLast() }
    return text
}

/// A file name of exactly `length` bytes: `f<index, 5 digits>-` padded with `x`.
private func r10LongName(_ index: Int, length: Int) -> String {
    var digits = String(index)
    while digits.count < 5 { digits = "0" + digits }
    let stem = "f" + digits + "-"
    return stem + String(repeating: "x", count: max(0, length - stem.count))
}

/// `count` made-up bytes that do not compress (a fixed linear congruential sequence; no secret, no randomness).
private func r10MadeUpBytes(_ count: Int) -> Data {
    var state: UInt64 = 0x2545_F491_4F6C_DD1D
    var bytes = [UInt8](repeating: 0, count: count)
    for index in 0..<count {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        bytes[index] = UInt8(truncatingIfNeeded: state >> 56)
    }
    return Data(bytes)
}

/// One line of the planted message: 63 bytes and a newline (2048 of them: 128 KiB).
private let r10Line = String(String(repeating: "0123456789abcdef", count: 4).dropLast())

/// The machine's git for direct runs; nil when there is none.
private func r10Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

private struct R10GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// A flag set from a `@Sendable` closure and read by the test.
private final class R10Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// git started directly (not through the runner), with no system or global config, `HOME` the folder itself and a
/// made-up identity; standard output to `stdoutPath` (else discarded); bounded at 60 s (then terminated). Throws on a
/// non-zero exit or the bound.
private func r10Run(_ git: String, _ args: [String], in cwd: String, stdoutPath: String? = nil) throws {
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
    var output: FileHandle?
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        output = try FileHandle(forWritingTo: URL(fileURLWithPath: stdoutPath))
        process.standardOutput = output
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer { try? output?.close() }
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 60) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw R10GitFailure(arguments: args, status: -1)
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R10GitFailure(arguments: args, status: process.terminationStatus)
    }
}

/// `r10Run` returning what git printed on standard output (through a file under `root`, so no pipe can fill).
private func r10Output(_ git: String, _ args: [String], in cwd: String, root: String) throws -> String {
    let path = root + "/output-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try r10Run(git, args, in: cwd, stdoutPath: path)
    return String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
}

/// A repository on an unborn `main`, made with plain git, with a local made-up identity.
private func r10Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r10Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r10Run(git, ["config", "user.name", "t"], in: path)
    try r10Run(git, ["config", "user.email", "t@t.invalid"], in: path)
}

/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's), as round nine's tests do.
#if DEBUG
private func r10WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r10Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif
#endif
