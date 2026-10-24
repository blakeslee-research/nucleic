import Foundation
import Testing

@testable import HydrangeaCore

/// The wall-clock bound + kill semantics of `GitRunner.run` (LOCKING invariant 7's git half):
/// a child that never exits — a blocking hook, a wedged credential helper — must be killed at
/// the deadline (or on caller cancellation) instead of parking the caller and surviving until
/// app quit. `executable` is injectable, so the "hung git" is simply `sleep`.
@Suite("GitRunner — bounded execution")
struct GitRunnerTimeoutTests {
    @Test func hungCommandIsKilledAtTheDeadline() async {
        let started = ContinuousClock.now
        do {
            _ = try await GitRunner(executable: "/bin/sleep").run(["30"], in: "/tmp", timeout: 0.3)
            Issue.record("a hung command must throw, not return")
        } catch let GitError.timedOut(command, seconds) {
            #expect(command.contains("sleep"))
            #expect(seconds == 0.3)
        } catch {
            Issue.record("expected GitError.timedOut, got \(error)")
        }
        // Bounded promptly: deadline (0.3s) + at most the TERM→KILL grace, never the 30s sleep.
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test func cancellationKillsTheChildAndThrows() async {
        let started = ContinuousClock.now
        let run = Task {
            try await GitRunner(executable: "/bin/sleep").run(["30"], in: "/tmp", timeout: 60)
        }
        try? await Task.sleep(for: .milliseconds(200))
        run.cancel()
        do {
            _ = try await run.value
            Issue.record("a cancelled run must throw, not return")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    /// A cancelled call is one its caller is parked on, so the TERM→KILL grace it waits out is the
    /// short one: a tree that *ignores* SIGTERM (`trap ''` is inherited across fork/exec, so the
    /// backgrounded sleep ignores it too) must not hold the unwind for the three seconds a
    /// timed-out call is willing to spend. Timed from the cancel, not from the spawn — the bound
    /// under test is the grace, not the fixture's own setup.
    @Test func cancellingARunThatIgnoresSIGTERMUnwindsWellInsideTheTimeoutGrace() async throws {
        let fixture = try ProcessGroupFixture()
        defer { fixture.cleanup() }
        let task = Task {
            try await GitRunner(executable: "/bin/sh").run(
                ["-c", "trap '' TERM; echo $$ > '\(fixture.pidFile)'; sleep 30 & wait"],
                in: fixture.root, timeout: 60)
        }
        try await fixture.waitForPID()
        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(ContinuousClock.now - cancelled < .seconds(2))
        #expect(await fixture.eventuallyGone(try fixture.recordedPID()))
    }

    @Test func wellBehavedCommandIsUntouchedByTheBound() async throws {
        let result = try await GitRunner(executable: "/bin/echo").run(["ok"], in: "/tmp")
        #expect(result.ok)
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "ok")
    }

    /// The premise is measured before it is relied on. What this asserts is that a run whose leader
    /// has exited still waits on its drains, so it needs a descendant that keeps the run's stdout
    /// and stderr open — and *which* descriptors a shell hands a backgrounded job is not something
    /// POSIX pins down. A shell that drops them lets both drains hit EOF the instant the leader
    /// exits and the run then returns in milliseconds, which would fail the assertion below as "must
    /// time out": a thoroughly misleading way to say "this shell cannot hold the pipes".
    @Test func timedOutGroupKillsReparentedDescendantsWithoutTouchingUnrelatedProcess() async throws {
        let preflight = try ProcessGroupFixture()
        defer { preflight.cleanup() }
        guard shellHoldsPipesInBackgroundedDescendant(preflight.pidFile) else {
            Issue.record("""
                \(shellIdentity()) does not keep a run's stdout and stderr open in a backgrounded \
                descendant, so the drains this test is about cannot outlive the leader. The \
                environment cannot host the test; the runner's teardown is not what failed.
                """)
            return
        }

        let fixture = try ProcessGroupFixture()
        defer { fixture.cleanup() }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() } }

        // timeout 5, not 0.3: the deadline counts from posix_spawn returning, and shell startup under
        // full load exceeded 0.3 s. 5 s is over 16x that yet far inside the holder's 30 s sleep, so
        // the run still has to time out.
        do {
            _ = try await GitRunner(executable: "/bin/sh").run(
                ["-c", detachedHolderScript(pidFile: fixture.pidFile, seconds: 30)],
                in: fixture.root, timeout: 5)
            Issue.record("a group whose reparented child holds the pipes must time out")
        } catch let GitError.timedOut(_, seconds) {
            #expect(seconds == 5)
        } catch {
            Issue.record("expected GitError.timedOut, got \(error)")
        }
        let group = try fixture.recordedPID()
        #expect(await fixture.eventuallyGone(group))
        #expect(unrelated.isRunning)
    }

    @Test func cancelledRedirectedRunKillsItsProcessGroup() async throws {
        let fixture = try ProcessGroupFixture()
        defer { fixture.cleanup() }
        let output = URL(fileURLWithPath: fixture.root).appendingPathComponent("stdout")
        let task = Task {
            try await GitRunner(executable: "/bin/sh").runRedirected(
                ["-c", "echo $$ > '\(fixture.pidFile)'; sleep 30 & wait"],
                in: fixture.root, stdoutFile: output, timeout: 60)
        }
        try await fixture.waitForPID()
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await fixture.eventuallyGone(try fixture.recordedPID()))
    }

    @Test func streamingProducerFailureKillsItsProcessGroup() async throws {
        let fixture = try ProcessGroupFixture()
        defer { fixture.cleanup() }
        do {
            _ = try await GitRunner(executable: "/bin/sh").runStreamingInput(
                ["-c", "echo $$ > '\(fixture.pidFile)'; sleep 30 & cat >/dev/null; wait"],
                in: fixture.root, timeout: 60
            ) { _ in
                try await fixture.waitForPID()
                throw ProducerFailure.expected
            }
            Issue.record("a failed producer must throw")
        } catch ProducerFailure.expected {
            // expected
        } catch {
            Issue.record("expected ProducerFailure.expected, got \(error)")
        }
        #expect(await fixture.eventuallyGone(try fixture.recordedPID()))
    }

    #if os(Linux)
    /// The zombie case `eventuallyGone` reads `/proc` for, built without depending on the environment's
    /// PID 1. The test process becomes a child subreaper, so the leader's orphaned `sleep` is re-parented
    /// to it rather than to init; nothing waits for it, so once killed it stays a zombie in the group.
    /// The leader is spawned into its own group, as the runner's children are, and exits without waiting.
    @Test func groupWhoseOnlyRemainingMembersAreZombiesCountsAsGone() async throws {
        // `prctl` is variadic in C, so Swift cannot import it; its integer arguments pass through a
        // fixed-arity call of the same shape.
        typealias Prctl = @convention(c) (Int32, UInt, UInt, UInt, UInt) -> Int32
        let prctl = unsafeBitCast(dlsym(nil, "prctl"), to: Prctl.self)
        let prSetChildSubreaper: Int32 = 36  // PR_SET_CHILD_SUBREAPER, not exported by Glibc
        #expect(prctl(prSetChildSubreaper, 1, 0, 0, 0) == 0)
        defer { _ = prctl(prSetChildSubreaper, 0, 0, 0, 0) }

        let fixture = try ProcessGroupFixture()
        defer { fixture.cleanup() }
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        let arguments: [String] = ["/bin/sh", "-c", "sleep 30 & echo $$ > '\(fixture.pidFile)'"]
        var argv = arguments.map { strdup($0) } + [nil]
        var envp = ProcessInfo.processInfo.environment
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for value in argv + envp { free(value) } }
        var leader: pid_t = 0
        let spawned = posix_spawn(&leader, "/bin/sh", nil, &attributes, &argv, &envp)
        guard spawned == 0 else {
            Issue.record("posix_spawn failed with \(spawned)")
            return
        }
        var status: Int32 = 0
        waitpid(leader, &status, 0)  // the leader exits as soon as it has recorded the group
        let group = try fixture.recordedPID()
        // Reap what is left in the group once the assertion is made; it is ours, as a subreaper.
        defer { while waitpid(-group, nil, 0) > 0 {} }
        kill(-group, SIGKILL)
        #expect(await fixture.eventuallyGone(group))
    }
    #endif

    // MARK: - Streaming stdin

    /// `runStreamingInput`'s teardown must reap the whole tree, not just the process it spawned.
    /// The abort self-pipe is what guarantees the *call* returns (covered portably in
    /// `HydrangeaSnapshotRestoreTests`); this asserts the other half, which only this package can
    /// make good on: the child is born as a process-group leader, so a grandchild is swept too,
    /// rather than left tailing forever with our stdin read end still open.
    @Test func cancellingAStreamingWriteReapsTheChildsDescendants() async throws {
        let cwd = NSTemporaryDirectory() + "gitrunner-stream-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: cwd, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: cwd) }

        // A file nobody appends to, tailed forever: neither `tail` ever reads stdin, so the pipe
        // fills and the producer parks mid-write. The UUID in the name makes the tree findable.
        let marker = "nucleic-stream-\(UUID().uuidString)"
        let markerFile = cwd + "/" + marker
        #expect(FileManager.default.createFile(atPath: markerFile, contents: Data()))

        // `pgrep -f` on the marker finds the shell and both tails; the pattern is a UUID, so it
        // can never match anything but this test's own tree.
        let survivors: @Sendable () async -> [pid_t] = {
            let found = try? await GitRunner(executable: "/usr/bin/pgrep")
                .run(["-f", marker], in: "/tmp", timeout: 10)
            return (found?.stdout ?? "").split(separator: "\n").compactMap { pid_t($0) }
        }
        defer { Task { for pid in await survivors() { kill(pid, SIGKILL) } } }

        let wrote = StreamWriteCounter()
        let task = Task {
            try await GitRunner(executable: "/bin/sh").runStreamingInput(
                ["-c", "tail -f \(markerFile) & tail -f \(markerFile)"], in: cwd, timeout: 600
            ) { sink in
                let chunk = Data(repeating: 0x33, count: 64 << 10)
                while true {
                    try await sink.write(chunk)
                    await wrote.bump()
                }
            }
        }

        // Wait for the whole tree (shell + both tails) to exist and the producer to stall.
        var tree: [pid_t] = []
        var parked = false
        for _ in 0..<100 {
            let before = await wrote.count
            try? await Task.sleep(for: .milliseconds(100))
            tree = await survivors()
            if tree.count >= 2, before > 0, await wrote.count == before {
                parked = true
                break
            }
        }
        #expect(tree.count >= 2, "the child never forked a descendant: \(tree)")
        #expect(parked, "the producer never became backpressured")

        task.cancel()
        do {
            _ = try await task.value
            Issue.record("a cancelled streaming run must throw, not return")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }

        var left: [pid_t] = []
        for _ in 0..<200 {
            left = await survivors()
            if left.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(left.isEmpty, "descendants survived cancellation: \(left)")
    }
}

private enum ProducerFailure: Error { case expected }

/// A leader that records its pid, hands its stdout and stderr to a backgrounded descendant on fds
/// 3 and 4, and exits — leaving the descendant holding the run's pipes inside the leader's process
/// group. The redirection is written out explicitly so the fixture rests on plain descriptor
/// inheritance rather than on a shell's own idea of what a background job should be given.
/// `trap ''` is inherited across the fork and the exec behind `sleep`, so wherever the shell
/// implements traps the descendant ignores SIGTERM too and only the group's SIGKILL ends it.
private func detachedHolderScript(pidFile: String, seconds: Int) -> String {
    "echo $$ > '\(pidFile)'; exec 3>&1 4>&2; (trap '' HUP TERM; sleep \(seconds) 1>&3 2>&4) &"
}

/// Spawns exactly that shape over a real pipe and answers the one question the teardown test rests
/// on: once the leader has exited, is anything still holding the write ends? Deliberately short
/// lived — nothing sweeps this probe's descendant, so it is given only enough life to outlast the
/// sample.
///
/// `posix_spawn` rather than `Process` on purpose. The premise belongs to the shell, but only as
/// the *runner* starts it: a descendant orphaned by a Foundation-spawned leader does not survive
/// that leader on Linux, so a `Process`-based probe would report every environment as unable to
/// hold the pipes. This mirrors the runner's own spawn — group leader, `/dev/null` stdin, the
/// write end on both output descriptors — and nothing else.
private func shellHoldsPipesInBackgroundedDescendant(_ pidFile: String) -> Bool {
    var ends: [Int32] = [-1, -1]
    guard ends.withUnsafeMutableBufferPointer({ pipe($0.baseAddress!) }) == 0 else { return false }
    let (readEnd, writeEnd) = (ends[0], ends[1])
    defer { close(readEnd) }

    #if canImport(Darwin)
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    #else
    var actions = posix_spawn_file_actions_t()
    var attributes = posix_spawnattr_t()
    #endif
    guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
    defer { posix_spawn_file_actions_destroy(&actions) }
    guard posix_spawnattr_init(&attributes) == 0 else { return false }
    defer { posix_spawnattr_destroy(&attributes) }
    _ = posix_spawnattr_setpgroup(&attributes, 0)
    _ = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
    _ = "/dev/null".withCString {
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0)
    }
    _ = posix_spawn_file_actions_adddup2(&actions, writeEnd, STDOUT_FILENO)
    _ = posix_spawn_file_actions_adddup2(&actions, writeEnd, STDERR_FILENO)

    let arguments: [String] = ["/bin/sh", "-c", detachedHolderScript(pidFile: pidFile, seconds: 3)]
    var argv = arguments.map { strdup($0) } + [nil]
    var envp = ProcessInfo.processInfo.environment
        .map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { for value in argv + envp { free(value) } }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, "/bin/sh", &actions, &attributes, &argv, &envp)
    close(writeEnd)  // from here only the child's copies can keep the pipe open
    guard spawned == 0, pid > 0 else { return false }
    defer {
        var ignored: Int32 = 0
        waitpid(pid, &ignored, 0)
    }

    // The leader exits within milliseconds of the spawn, so a shell that hands the pipes on shows
    // no EOF for the whole window and one that does not shows it almost at once.
    _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL) | O_NONBLOCK)
    for _ in 0..<20 {
        var byte: UInt8 = 0
        if read(readEnd, &byte, 1) == 0 { return false }  // EOF: every write end is gone
        Thread.sleep(forTimeInterval: 0.01)
    }
    return true
}

/// Names the shell the premise failed under — `/bin/sh` is a symlink often enough that the path
/// alone would not identify it.
private func shellIdentity() -> String {
    let resolved = URL(fileURLWithPath: "/bin/sh").resolvingSymlinksInPath().path
    return resolved == "/bin/sh" ? "/bin/sh" : "/bin/sh -> \(resolved)"
}

private struct ProcessGroupFixture: Sendable {
    let root: String
    var pidFile: String { (root as NSString).appendingPathComponent("descendant.pid") }

    init() throws {
        root = NSTemporaryDirectory() + "gitrunner-group-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    func waitForPID() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if (try? recordedPID()) != nil { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        if FileManager.default.fileExists(atPath: pidFile) { _ = try recordedPID() }
        throw ProcessGroupFixtureError.pidWasNotRecorded
    }

    func recordedPID() throws -> pid_t {
        let value = try String(contentsOfFile: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(value), pid > 0 else {
            throw ProcessGroupFixtureError.invalidPID(value)
        }
        return pid
    }

    /// A member that has exited but is not yet reaped is a zombie: it is not running, yet it keeps its
    /// group membership, so `kill(-pid, 0)` still succeeds for it. A container whose PID 1 does not reap
    /// keeps every killed orphan that way, so on Linux the group is also read from `/proc`. Darwin's
    /// launchd reaps orphans, so the signal probe is the whole answer there.
    func eventuallyGone(_ pid: pid_t) async -> Bool {
        func onlyZombiesRemain() -> Bool {
            #if os(Linux)
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else {
                return false
            }
            for entry in entries {
                guard pid_t(entry) != nil,
                    let contents = try? String(contentsOfFile: "/proc/\(entry)/stat", encoding: .utf8),
                    let commEnd = contents.lastIndex(of: ")")
                else { continue }  // not a process, or it exited between the listing and the read
                // Fields after `comm` are state, ppid, pgrp; `comm` may hold spaces or parentheses.
                let fields = contents[contents.index(after: commEnd)...].split(separator: " ")
                guard fields.count > 2, pid_t(fields[2]) == pid else { continue }
                if fields[0] != "Z" { return false }
            }
            return true
            #else
            return false
            #endif
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if kill(-pid, 0) != 0, errno == ESRCH { return true }
            if onlyZombiesRemain() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func cleanup() {
        if let pid = try? recordedPID() { kill(-pid, SIGKILL) }
        try? FileManager.default.removeItem(atPath: root)
    }
}

private enum ProcessGroupFixtureError: Error {
    case pidWasNotRecorded
    case invalidPID(String)
}

/// Chunk tally for the streaming test above — the producer closure is `@Sendable`, so the count
/// it shares with the test body has to cross an isolation boundary.
private actor StreamWriteCounter {
    private(set) var count = 0
    func bump() { count += 1 }
}
