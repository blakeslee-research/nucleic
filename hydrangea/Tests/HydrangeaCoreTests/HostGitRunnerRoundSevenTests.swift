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

// h3-sdk-fix-7, writer W1 (the runner): the cap for reads without the profile (B-1, B-8), the spawn rule (D-1), the
// probe child (D-2) and the held `init` directory (E-1). One test (or more) per item; the writer's report for this round
// names for each the one edit that makes it fail. Real git runs only in throwaway
// folders with made-up values; stand-ins are POSIX `sh` scripts. Every child has a bound; nothing depends on the
// developer's git identity or HOME.

#if !os(Windows)
@Suite("Host git (SDK): round seven, the runner", .serialized)
struct HostGitRunnerRoundSevenTests {
    // MARK: B-1: a FIFO include ends an inert read at the runner's cap (the look is gone)

    /// Protects `GitRunner.effectiveTimeout` as used by `run`: with the include look deleted, a repository whose
    /// `.git/config` includes a FIFO still holds `rev-parse --show-toplevel` and `worktree list --porcelain` (git opens
    /// the FIFO while reading its config) only until the runner's cap for reads without the profile (here the DEBUG
    /// override, 2 s), although the caller asked for 300 s; each throws `.readTimedOut`. Fails without the cap: the first
    /// call waits its caller's 300 s, past the test's three-minute limit.
    ///
    /// h3-sdk-fix-8 (class T, h3-sdk-linux-3 open item 1): the caller's bound was 20 s and the elapsed bound 20 s, which
    /// a loaded Linux box exceeded (38.6 s in a whole-target run; alone 10 s): the proof is that each read ends at the
    /// cap with the refusal at all, which the caller's 300 s and the three-minute limit now separate from "no cap" by a
    /// wide margin; the elapsed bound only has to stay well below that limit.
    @Test(.timeLimit(.minutes(3))) func aFifoIncludeEndsAnInertReadAtItsBound() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        #expect(mkfifo(root + "/fifo", 0o600) == 0)
        // Planted by writing the file, as an agent does (a plain `git config` here would itself open the FIFO).
        let own = try String(contentsOfFile: repo + "/.git/config", encoding: .utf8)
        try r7Write(own + "[include]\n\tpath = \(root)/fifo\n", to: repo + "/.git/config")
        let runner = GitRunner(executable: git)
        let started = ContinuousClock.now
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(2) {
            await #expect(throws: HostGitSDKRefusal.readTimedOut) {
                _ = try await runner.run(["rev-parse", "--show-toplevel"], in: repo, timeout: 300)
            }
            await #expect(throws: HostGitSDKRefusal.readTimedOut) {
                _ = try await runner.run(["worktree", "list", "--porcelain"], in: repo, timeout: 300)
            }
        }
        let elapsed = ContinuousClock.now - started
        #expect(elapsed >= .seconds(3), "returned after \(elapsed): the reads were not waited for")
        #expect(elapsed < .seconds(120), "returned after \(elapsed): the cap did not bound the reads")
        #endif
    }

    // MARK: B-8: the cap and its tie rule

    /// Protects `effectiveTimeout`: a read without the profile that never answers, run with the DEFAULT timeout (600 s),
    /// is killed at the cap (DEBUG override 2 s) and refused `.readTimedOut`. Fails with `effectiveTimeout` returning
    /// `timeout`: the call waits 600 s (the stand-in's sleep ends at 120 s), and the one-minute limit fails the test.
    @Test(.timeLimit(.minutes(1))) func aReadWithoutTheProfileIsCappedAndRefused() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        let standIn = try r7SleepingConfigStandIn(in: root)
        let started = ContinuousClock.now
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(2) {
            await #expect(throws: HostGitSDKRefusal.readTimedOut) {
                _ = try await GitRunner(executable: standIn).run(["config", "--get-regexp", "x"], in: repo)
            }
        }
        #expect(ContinuousClock.now - started < .seconds(15))
        #endif
    }

    /// Protects `timeoutError`'s condition: a caller's bound shorter than the cap stays the caller's own time-out
    /// (`GitError.timedOut` with the bound applied), not the refusal. Fails with the condition reduced to
    /// `call?.unprofiledRead != nil`: the call throws `.readTimedOut`.
    @Test(.timeLimit(.minutes(1))) func aCallersShorterBoundStaysATimeout() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        let standIn = try r7SleepingConfigStandIn(in: root)
        let started = ContinuousClock.now
        let thrown: (any Error)? = await HostGitHardening.$testUnprofiledReadTimeout.withValue(3) {
            do {
                _ = try await GitRunner(executable: standIn).run(["config", "--get-regexp", "x"], in: repo, timeout: 1)
                return nil
            } catch {
                return error
            }
        }
        guard case .timedOut(_, let seconds)? = thrown as? GitError else {
            Issue.record("expected GitError.timedOut, got \(String(describing: thrown))")
            return
        }
        #expect(seconds == 1)
        #expect(ContinuousClock.now - started < .seconds(15))
        #endif
    }

    /// Pins the tie rule (`timeout >= cap`): the package's call sites pass exactly `unprofiledReadTimeout`, the cap, and
    /// expect the refusal there. A caller's bound equal to the cap is the refusal. (Fails with the app's `<` form.)
    @Test(.timeLimit(.minutes(1))) func anEqualBoundIsTheRefusal() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r7Repository(git, at: repo)
        let standIn = try r7SleepingConfigStandIn(in: root)
        await HostGitHardening.$testUnprofiledReadTimeout.withValue(2) {
            await #expect(throws: HostGitSDKRefusal.readTimedOut) {
                _ = try await GitRunner(executable: standIn).run(["config", "--get-regexp", "x"], in: repo, timeout: 2)
            }
        }
        #endif
    }

    // MARK: D-1: every child starts with the default action for termination signals and (Darwin) no stray descriptor

    /// While this process ignores SIGTERM (hydrangead does so on purpose), a child of the runner still dies of SIGTERM:
    /// `launchPOSIX` sets `POSIX_SPAWN_SETSIGDEF` for SIGTERM, SIGINT, SIGHUP, SIGQUIT and SIGPIPE. Without it the shell
    /// inherits the ignored disposition, survives its own `kill -TERM $$`, and prints `survived` after 3 s.
    ///
    /// Why changing the process's disposition is acceptable here: the suite is serialized, the old action is saved with
    /// `sigaction` and restored in a `defer`, and the window lasts one short child (under 2 s when the code is right, 3 s
    /// when not). A child another suite starts meanwhile through Foundation's `Process` may inherit the ignored SIGTERM
    /// for that window; nothing sends this process a SIGTERM during a test run. (The mask half is not tested: the runner
    /// spawns on its queue's thread, so a mask the test sets on its own thread cannot reach the spawn.)
    @Test func aChildDiesOfSIGTERMWhileThisProcessIgnoresIt() async throws {
        var saved = sigaction()
        try #require(sigaction(SIGTERM, nil, &saved) == 0)
        _ = signal(SIGTERM, SIG_IGN)
        defer { _ = sigaction(SIGTERM, &saved, nil) }
        let started = ContinuousClock.now
        let result = try await GitRunner(executable: "/bin/sh").run(
            ["-c", "kill -TERM $$; sleep 3; echo survived"], in: NSTemporaryDirectory(), timeout: 20)
        #expect(!result.stdout.contains("survived"), "the child inherited the ignored SIGTERM")
        #expect(!result.ok)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    #if canImport(Darwin)
    /// The test holds a raw pipe (no `O_CLOEXEC`, as a Foundation `Pipe` of a concurrent probe has) and starts a call
    /// whose child sleeps. Once the child runs, the test closes its write end: the read end must see end of file at once,
    /// which it does only when no child holds a copy of the write end. Without `POSIX_SPAWN_CLOEXEC_DEFAULT` the shell and
    /// its `sleep` inherit it, and the read end stays open until they exit (6 s). The pipe is made immediately before the
    /// call starts, so a child another suite starts is unlikely to hold it (the app's RA-T3 lesson).
    @Test func aChildInheritsNoStrayDescriptor() async throws {
        let root = try r7Temporary()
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

    // MARK: D-2: the probe child runs on the runner's spawn path

    /// Protects `GitRunner.runProbeChild` (the version, `xcrun` and listing probes' spawner): while this process ignores
    /// SIGTERM, the probe's child still dies of SIGTERM (`launchPOSIX`'s `POSIX_SPAWN_SETSIGDEF`), so the probe gives nil
    /// at once. Fails with `POSIX_SPAWN_SETSIGDEF` dropped (or the probe on Foundation's `Process` again): the shell
    /// survives and the probe returns `"survived\n"` after 3 s. Process-wide disposition: as
    /// `aChildDiesOfSIGTERMWhileThisProcessIgnoresIt` (serialized suite, saved and restored, one short child).
    @Test func aProbeChildDiesOfSIGTERMWhileThisProcessIgnoresIt() async throws {
        var saved = sigaction()
        try #require(sigaction(SIGTERM, nil, &saved) == 0)
        _ = signal(SIGTERM, SIG_IGN)
        defer { _ = sigaction(SIGTERM, &saved, nil) }
        let started = ContinuousClock.now
        let output = await GitRunner.runProbeChild(
            executable: "/bin/sh", arguments: ["-c", "kill -TERM $$; sleep 3; echo survived"],
            environment: ["PATH": "/usr/bin:/bin"], cwd: NSTemporaryDirectory(), timeout: 20)
        #expect(output == nil, "the probe's child inherited the ignored SIGTERM: \(String(describing: output))")
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    /// Pins `runProbeChild`'s contract: its standard output on exit 0; nil on another status; nil at its time-out, with
    /// the child's group ended promptly (SIGTERM at the bound).
    @Test func aProbeChildReturnsItsOutputOnExitZero() async throws {
        let environment = ["PATH": "/usr/bin:/bin"]
        let ok = await GitRunner.runProbeChild(
            executable: "/bin/sh", arguments: ["-c", "echo ok"], environment: environment,
            cwd: NSTemporaryDirectory(), timeout: 10)
        #expect(ok == "ok\n")
        let failed = await GitRunner.runProbeChild(
            executable: "/bin/sh", arguments: ["-c", "echo no; exit 3"], environment: environment,
            cwd: NSTemporaryDirectory(), timeout: 10)
        #expect(failed == nil)
        let started = ContinuousClock.now
        let slow = await GitRunner.runProbeChild(
            executable: "/bin/sh", arguments: ["-c", "sleep 30"], environment: environment,
            cwd: NSTemporaryDirectory(), timeout: 1)
        #expect(slow == nil)
        #expect(ContinuousClock.now - started < .seconds(6))
        let missing = await GitRunner.runProbeChild(
            executable: "/nonexistent-r7/sh", arguments: [], environment: environment,
            cwd: NSTemporaryDirectory(), timeout: 5)
        #expect(missing == nil, "a launch that fails is nil")
    }

    // MARK: E-1: `init` runs in the folder it checked

    /// Protects the held working directory (`checkInitTargetBeforeSpawn` → `launchPOSIX`'s `addfchdir`): after the last
    /// check the DEBUG seam moves the checked folder away and makes a new, empty folder at its path. git still runs in the
    /// checked folder (now `t-moved`, which gets the `.git`); the folder now at the path gets nothing; the after-call
    /// check sees the target replaced and fails the call (128). Fails with the working directory set by path again
    /// (`addchdir_np(process.currentDirectoryURL)`): git initialises the new folder at `t`.
    @Test(.timeLimit(.minutes(1))) func anInitRunsInTheFolderItChecked() async throws {
        #if DEBUG
        guard let git = r7Git() else { return }
        let root = try r7Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = root + "/t"
        let moved = root + "/t-moved"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        let moveAway: @Sendable (String) -> Void = { _ in
            _ = rename(target, moved)
            _ = mkdir(target, 0o755)
        }
        let result = try await GitRunner.$testAfterInitCheck.withValue(moveAway) {
            try await GitRunner(executable: git).run(["init", "-q", "-b", "main"], in: target, timeout: 60)
        }
        #expect(result.status == 128, "\(result.status): \(result.stderr)")
        #expect(!FileManager.default.fileExists(atPath: target + "/.git"), "git ran in the folder now at the path")
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: moved + "/.git", isDirectory: &isDirectory))
        #expect(isDirectory.boolValue, "git ran in the folder it checked")
        #endif
    }
}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r7Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r7-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r7Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func r7Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

private struct R7GitFailure: Error {
    let arguments: [String]
    let status: Int32
}

/// git started directly (not through the runner), with no system or global config, `HOME` the folder itself and a
/// made-up identity; bounded at 60 s (then terminated). Throws on a non-zero exit or the bound.
private func r7Run(_ git: String, _ args: [String], in cwd: String) throws {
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
        throw R7GitFailure(arguments: args, status: -1)
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw R7GitFailure(arguments: args, status: process.terminationStatus)
    }
}

/// A repository on an unborn `main`, made with plain git, with a local made-up identity.
private func r7Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r7Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r7Run(git, ["config", "user.name", "t"], in: path)
    try r7Run(git, ["config", "user.email", "t@t.invalid"], in: path)
}

/// A stand-in named `git` in `<root>/bin` (POSIX `sh`): `version` answers a made-up version; any call holding the word
/// `config` sleeps 120 s (it never answers within the tests' bounds); anything else exits 1. Returns its path.
private func r7SleepingConfigStandIn(in root: String) throws -> String {
    let bin = root + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let standIn = bin + "/git"
    try r7Write("""
        #!/bin/sh
        if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
        for argument in "$@"; do
          case "$argument" in config) exec sleep 120 ;; esac
        done
        exit 1

        """, to: standIn)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    return standIn
}
#endif
