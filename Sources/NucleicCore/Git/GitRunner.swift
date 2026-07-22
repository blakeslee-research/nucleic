import Foundation

/// Result of one `git` invocation.
public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
}

public enum GitError: Error, Sendable, Equatable {
    case spawnFailed(String)
    /// A `git` command exited non-zero. `command` is redaction-safe (argv only, no env/content).
    case commandFailed(command: String, status: Int32, stderr: String)
    /// The command outlived its wall-clock bound (or its awaiting task was cancelled) and was
    /// killed — SIGTERM then SIGKILL across its whole captured process tree. Without this bound a
    /// git that hangs (a blocking hook, a wedged credential helper, a stuck filter/fsmonitor
    /// process) parked its caller forever and the child survived until app quit.
    case timedOut(command: String, seconds: Double)
    case notAGitRepo(String)
    case baseResolutionFailed(ref: String, stderr: String)
    case dirtyTree(path: String)
    case worktreeExists(path: String)
}

/// Runs short-lived `git` (and `gh`) commands and collects their full output.
///
/// Git invocations here are quick and bounded, so — unlike `ProcessHost`, which
/// line-streams a long-lived agent — this collects stdout/stderr to EOF and returns
/// once. stdout and stderr are drained concurrently so a command that fills both
/// pipe buffers can't deadlock.
public struct GitRunner: Sendable {
    public var executable: String

    /// Serializes the pipe-create → fork/exec window across every `git` spawn (process-wide) so a
    /// concurrent spawn can't inherit and hold open another invocation's pipe write-ends — the fd
    /// race that otherwise wedges `readToEnd` on `read()` forever. See `run(_:in:env:)`.
    private static let spawnLock = NSLock()

    public init(executable: String = "git") {
        self.executable = executable
    }

    /// Wall-clock bound for one invocation. Generous — every local git op finishes orders of
    /// magnitude faster — because it exists to catch the *pathological* hang (a blocking hook, a
    /// wedged credential helper), not to police slow-but-honest work. Network ops (clone/fetch/
    /// push) pass a larger explicit `timeout` at their call sites.
    public static let defaultTimeout: TimeInterval = 120

    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = args
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + args
        }
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        // Non-interactive, deterministic git: never block on a credential/auth prompt,
        // never contend on the index lock for read-only queries.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        // Termination is delivered via the handler rather than `waitUntilExit()`, which would block
        // a Swift-concurrency cooperative thread for the whole command — under parallel callers
        // (swift-testing's parallel @Tests) that starves the cooperative pool. Installed before
        // `run()` so there's no exit-before-handler race; awaited (outside the spawn lock) below.
        let termination = TerminationSignal()
        process.terminationHandler = { _ in termination.fire() }

        // Foundation leaves this invocation's pipe write-ends briefly open in the parent while it
        // forks/execs. If a *concurrent* Process spawn forks during that window, its child inherits —
        // and then holds open past its own exit — these write ends, so `readToEnd` below never sees
        // EOF and blocks on `read()` forever. Under the parallel test suite that leaks enough stuck
        // reads to exhaust libdispatch's 64-thread pool and freeze the whole process at ~0% CPU.
        // Serializing just the pipe-create → fork/exec window across every git spawn closes that
        // race without changing how git itself runs (the child still runs fully concurrently).
        let outPipe: Pipe
        let errPipe: Pipe
        do {
            (outPipe, errPipe) = try Self.spawn(process)
        } catch {
            process.terminationHandler = nil
            throw GitError.spawnFailed("\(executable): \(error.localizedDescription)")
        }

        // Drain both pipes concurrently *before* awaiting exit: a command that fills
        // a 64KB pipe buffer would otherwise block on write and never terminate.
        let outTask = Task { await Self.readToEnd(outPipe.fileHandleForReading) }
        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        // Bounded, cancellation-aware wait. On deadline or caller cancellation the whole
        // captured process tree is signalled (SIGTERM, grace, SIGKILL) — the tree, not just the
        // child, because the hang is usually a *descendant* (a hook, a helper) that would also
        // hold the pipe write-ends open and wedge the drains above. The snapshot is taken
        // before any signal, while the ancestry links still exist.
        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let pid = process.processIdentifier
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                let tree = Self.captureTree(pid)
                Self.signalTree(tree, SIGTERM)
                try? await Task.sleep(nanoseconds: Self.killGraceNanos)
                Self.signalTree(tree, SIGKILL)
            }
            : nil
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            let tree = Self.captureTree(pid)
            Self.signalTree(tree, SIGTERM)
            Task.detached {
                try? await Task.sleep(nanoseconds: Self.killGraceNanos)
                Self.signalTree(tree, SIGKILL)
            }
        }
        deadline?.cancel()

        if killed.isSet {
            // A killed tree normally closes the pipes, but a survivor (an unkillable or
            // reparented straggler) could hold a write-end open forever — bound the drains and
            // abandon them rather than trading one hang for another.
            _ = await withTimeout(2.0) { await outTask.value as Data? }
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }

        let out = await outTask.value
        let err = await errTask.value

        return GitCommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// How long a SIGTERMed tree gets to exit cleanly before the SIGKILL sweep.
    private static let killGraceNanos: UInt64 = 3_000_000_000

    /// The child plus every transitive descendant, snapshotted in one pass — pids stay valid
    /// across reparenting, so the set is still killable after the root dies (ProcessHost's
    /// `terminateTree` rationale; `Process` children share our group, so `killpg` is not an option).
    private static func captureTree(_ pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        return [pid] + hostDescendantPIDs(of: pid)
    }

    private static func signalTree(_ tree: [pid_t], _ sig: Int32) {
        for p in tree where p > 0 { kill(p, sig) }
    }

    /// Runs a command with stdin and/or stdout redirected to **files** — for git's binary
    /// plumbing (`pack-objects --stdout`, `index-pack --fix-thin --stdin`), whose byte streams
    /// must not round-trip through the String-decoding pipe path above (Carbon, spec §6.1/§9.1).
    /// File redirection also sidesteps pipe-buffer deadlocks for multi-hundred-MB packs.
    /// stderr still rides the drained pipe for diagnostics; `result.stdout` is empty when
    /// `stdoutFile` is set.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = args
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + args
        }
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        let termination = TerminationSignal()
        process.terminationHandler = { _ in termination.fire() }

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let errPipe: Pipe
        do {
            if let stdinFile {
                let h = try FileHandle(forReadingFrom: stdinFile)
                inHandle = h
                process.standardInput = h
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            if let stdoutFile {
                FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
                let h = try FileHandle(forWritingTo: stdoutFile)
                outHandle = h
                process.standardOutput = h
            }
            errPipe = try Self.spawnRedirected(process)
        } catch {
            process.terminationHandler = nil
            try? inHandle?.close()
            try? outHandle?.close()
            throw GitError.spawnFailed("\(executable): \(error.localizedDescription)")
        }
        defer {
            try? inHandle?.close()
            try? outHandle?.close()
        }

        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let pid = process.processIdentifier
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                let tree = Self.captureTree(pid)
                Self.signalTree(tree, SIGTERM)
                try? await Task.sleep(nanoseconds: Self.killGraceNanos)
                Self.signalTree(tree, SIGKILL)
            }
            : nil
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            let tree = Self.captureTree(pid)
            Self.signalTree(tree, SIGTERM)
            Task.detached {
                try? await Task.sleep(nanoseconds: Self.killGraceNanos)
                Self.signalTree(tree, SIGKILL)
            }
        }
        deadline?.cancel()

        if killed.isSet {
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }

        let err = await errTask.value
        return GitCommandResult(
            status: process.terminationStatus,
            stdout: "",
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// `spawn(_:)`'s sibling for file-redirected IO: only stderr gets a pipe, created inside
    /// the same process-wide lock so no concurrent spawn inherits its write end.
    private static func spawnRedirected(_ process: Process) throws -> Pipe {
        spawnLock.lock()
        defer { spawnLock.unlock() }
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        return errPipe
    }

    /// Runs a command and returns trimmed stdout, throwing `GitError.commandFailed`
    /// on a non-zero exit. `acceptStatuses` lets callers treat expected non-zero exits
    /// (e.g. `git diff --no-index` returning 1 for "files differ") as success.
    @discardableResult
    public func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> String {
        let result = try await run(args, in: cwd, env: env, timeout: timeout)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Create the stdio pipes and fork/exec `process`, serialized process-wide so no concurrent
    /// spawn can inherit this invocation's pipe write-ends during the exec window. Synchronous on
    /// purpose — `NSLock` is unavailable from async contexts, and the whole critical section
    /// (pipe-create → `run()`) is non-async — so `run` funnels the spawn through here.
    private static func spawn(_ process: Process) throws -> (out: Pipe, err: Pipe) {
        spawnLock.lock()
        defer { spawnLock.unlock() }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        return (outPipe, errPipe)
    }

    private static func readToEnd(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let data = (try? handle.readToEnd()) ?? Data()
                continuation.resume(returning: data)
            }
        }
    }
}

/// Lock-guarded one-way flag: set once (by the deadline task or the cancellation handler, both
/// off-actor) and read after the wait to tell "exited on its own" from "was killed" — the
/// termination handler fires either way, so the exit alone can't distinguish them.
private final class KilledFlag: @unchecked Sendable {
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

/// One-shot await of a `Process` termination handler: `fire()` from the handler, `wait()` from the
/// caller. Lets `run` install the handler before spawning (no exit-before-handler race) yet await
/// exit *outside* the spawn lock. Idempotent; if termination beat the waiter, `wait()` returns at once.
private final class TerminationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        fired = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                c.resume()
            } else {
                continuation = c
                lock.unlock()
            }
        }
    }
}
