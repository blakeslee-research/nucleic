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

    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:]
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
        async let outData = Self.readToEnd(outPipe.fileHandleForReading)
        async let errData = Self.readToEnd(errPipe.fileHandleForReading)

        await termination.wait()

        let out = await outData
        let err = await errData

        return GitCommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// Runs a command and returns trimmed stdout, throwing `GitError.commandFailed`
    /// on a non-zero exit. `acceptStatuses` lets callers treat expected non-zero exits
    /// (e.g. `git diff --no-index` returning 1 for "files differ") as success.
    @discardableResult
    public func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0]
    ) async throws -> String {
        let result = try await run(args, in: cwd, env: env)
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
