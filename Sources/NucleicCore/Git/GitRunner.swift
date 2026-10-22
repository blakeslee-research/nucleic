import Foundation
import HydrangeaCore

/// Result of one `git` invocation.
public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
}

/// The write end of a running command's stdin, handed to ``GitRunner/runStreamingInput(_:in:env:timeout:produce:)``'s
/// producer. Capacity one: `write` returns only once that chunk has been handed to the child in
/// full, so the producer is paced by the child's own consumption and never buffers the stream.
public struct GitStreamingInputSink: Sendable {
    private let writeImpl: @Sendable (Data) async throws -> Void

    fileprivate init(writeImpl: @escaping @Sendable (Data) async throws -> Void) {
        self.writeImpl = writeImpl
    }

    public func write(_ bytes: Data) async throws {
        try await writeImpl(bytes)
    }
}

public enum GitError: Error, Sendable, Equatable {
    case spawnFailed(String)
    /// A `git` command exited non-zero. `command` is redaction-safe (argv only, no env/content).
    case commandFailed(command: String, status: Int32, stderr: String)
    /// The command outlived its wall-clock bound (or its awaiting task was cancelled) and was
    /// killed — SIGTERM then SIGKILL across its whole process group. Without this bound a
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
    /// Whether this runner splices Nucleic's Managed Git credentials into the commands it runs.
    public enum CredentialPolicy: Sendable, Equatable {
        /// Every commit/signature/remote operation uses the Managed Git key — or, when the managed
        /// key is configured but unavailable, no key at all. Never the host's ambient signing key.
        /// The default, because every `GitRunner` invocation *is* a Nucleic-originated operation.
        case managed
        /// Run with whatever the user's environment and gitconfig provide. Only for a command that
        /// is genuinely acting on the user's behalf rather than Nucleic's.
        case inherit
    }

    public var executable: String
    /// See ``CredentialPolicy``. Defaults to `.managed` so a new call site is correct by default.
    public var credentialPolicy: CredentialPolicy = .managed
    /// How every stdio pipe this runner hands a child is created. Always ``PipeFactory/system``
    /// outside tests; the seam exists so a test can prove that a failed `pipe(2)` fails the call
    /// before anything is launched, which the real descriptor-exhaustion path can't do safely.
    var pipeFactory: PipeFactory = .system

    /// The dedicated serial queue every fork/exec runs on. Two jobs in one:
    /// (1) `process.run()` blocks in `posix_spawn` for real milliseconds. Executed inline it ran on
    ///     the *calling* Swift cooperative-pool thread, and a reconcile/diff storm of concurrent git
    ///     invocations parked enough of the fixed-width pool to stall every async subsystem in the
    ///     app (the 2026-07-28 hang reports). Callers now suspend on a continuation while the queue
    ///     does the blocking work; no cooperative thread ever waits on a spawn.
    /// (2) Being serial, it *is* the process-wide serialization of the pipe-create → fork/exec
    ///     window — the fd-inheritance race documented at `run(_:in:env:)` — which an `NSLock`
    ///     previously provided (by blocking whoever contended on it). It is the Hydrangea SDK's queue,
    ///     shared rather than duplicated: the SDK runs its own git runner in this process, and two
    ///     queues would serialize each runner only against itself.
    static let spawnQueue = HydrangeaCore.GitRunner.spawnQueue

    public init(executable: String = "git", credentialPolicy: CredentialPolicy = .managed) {
        self.executable = executable
        self.credentialPolicy = credentialPolicy
    }

    /// Resolve the Managed Git credentials this invocation needs, returning the argv/env to actually
    /// run with and the cleanup that shreds the temp key. A no-op under `.inherit`, for read-only
    /// git, and when the call site already provisioned explicitly — see ``GitCredentialPolicy``.
    ///
    /// Also a no-op when `executable` isn't git. This runner drives `gh` too (`openPullRequest`),
    /// and the splice emits *git* global options: no `gh` subcommand shares a name with a classified
    /// git verb today, but `gh -c gpg.format=ssh …` would be a hard failure if one ever did. `gh`'s
    /// own credential needs are handled explicitly at that call site.
    /// `resolve` is injectable so a test can tell "the gate refused" from "the resolver had nothing
    /// to add" — with no Managed Git key configured the real resolver returns its input either way,
    /// which would make a gate test pass vacuously.
    func withCredentials(
        _ args: [String], _ env: [String: String],
        resolve: (([String], [String: String]) -> (
            args: [String], env: [String: String], cleanup: @Sendable () -> Void
        )) = GitCredentialPolicy.resolve
    ) -> (args: [String], env: [String: String], cleanup: @Sendable () -> Void) {
        guard credentialPolicy == .managed,
              (executable as NSString).lastPathComponent == "git"
        else { return (args, env, {}) }
        return resolve(args, env)
    }

    /// Point `process` at `executable`, resolving a bare name (`"git"`) the way the platform
    /// expects — through the one shared ``resolvedSpawnTarget(executable:args:path:)`` that every
    /// host spawn site uses.
    ///
    /// Sharing it is the point. This method and `ChildProcess` briefly each had their own copy of
    /// the rule, the Windows leg landed in only one of them, and every `git` call on Windows failed
    /// with corelibs' "The file doesn't exist" (13 Hydrangea tests). One implementation, three callers.
    ///
    /// The PATH handed to the search is widened (registry + well-known dirs on Windows); the
    /// child's own environment is composed by the caller and deliberately left alone, so a git
    /// subprocess sees exactly what it always has.
    private func pointAtExecutable(
        _ process: Process, args: [String], env: [String: String]
    ) throws {
        let searchPath = LoginShellPATH.augment(
            ProcessInfo.processInfo.environment.merging(env) { _, new in new })["PATH"]
        guard let target = resolvedSpawnTarget(
            executable: executable, args: args, path: searchPath)
        else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }
        // The single choke point for both `run` and `runRedirected`. Over the ceiling `NSTask`
        // raises an ObjC exception rather than returning an error, and an ObjC `@throw` unwinds
        // straight through the `do`/`catch` in `spawn`/`spawnRedirected` into libdispatch and
        // `abort()` — see ``maxSpawnArguments``. Checking here converts the app-killing condition
        // into an ordinary `GitError` the caller can handle.
        if let overflow = spawnArgumentOverflow(target.arguments) {
            throw GitError.spawnFailed("\(executable): \(overflow)")
        }
        process.executableURL = target.executableURL
        process.arguments = target.arguments
    }

    /// How many arguments one invocation may carry: the hard ``maxSpawnArguments`` ceiling less the
    /// slot the executable itself occupies when a bare name (`"git"`) is spawned through
    /// `/usr/bin/env` (``resolvedSpawnTarget(executable:args:path:)``). One reserved slot on every
    /// platform — Windows doesn't need it, but a budget that doesn't vary by host is one fewer way
    /// for a call site to be right on one OS and fatal on another.
    public static var maxArguments: Int { maxSpawnArguments - 1 }

    /// Split `items` into runs that each fit in one invocation alongside `leading` fixed arguments.
    /// Returns `[]` for empty input so a caller can tell "nothing to do" from "one empty batch".
    public static func batches(_ items: [String], leading: Int) -> [[String]] {
        guard !items.isEmpty else { return [] }
        // `max(1, …)` only matters for a nonsensically long `leading`; the spawn guard still
        // rejects that case with a clean error rather than letting this loop forever.
        let room = max(1, maxArguments - leading)
        guard items.count > room else { return [items] }
        return stride(from: 0, to: items.count, by: room).map {
            Array(items[$0..<min($0 + room, items.count)])
        }
    }

    /// `run(leading + items)`, transparently split across as many invocations as the argument
    /// ceiling requires — for the commands whose trailing pathspec/rev list is sized by the repo
    /// rather than by the code (a holder's whole lock set, a branch's whole divergence).
    ///
    /// Only for arguments each invocation may carry a *subset* of: a pathspec-filtered read
    /// (`ls-tree`, `diff`), or a repeated-application write (`add`, `checkout`). A command that
    /// must see the whole set at once (a path-scoped `commit`) takes ``runPathspecFile`` instead.
    ///
    /// stdout is the batches' output concatenated in order, which is exactly what the single
    /// invocation would have produced for every format used here (NUL- and newline-delimited
    /// records, and concatenated patches). `status`/`stderr` come from the first failing batch, so
    /// `ok` still means "all of it succeeded" and existing error handling is unchanged.
    @discardableResult
    public func runSpliced(
        _ leading: [String], _ items: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        // Empty input runs `leading` alone rather than nothing at all: for most git commands an
        // absent pathspec means "everything", so skipping the call would silently change meaning.
        let runs = Self.batches(items, leading: leading.count)
        var stdout = ""
        var failure: GitCommandResult?
        var last: GitCommandResult?
        for batch in (runs.isEmpty ? [[]] : runs) {
            let result = try await run(leading + batch, in: cwd, env: env, timeout: timeout)
            stdout += result.stdout
            if !result.ok, failure == nil { failure = result }
            last = result
        }
        let representative = failure ?? last
        return GitCommandResult(
            status: representative?.status ?? 0,
            stdout: stdout,
            stderr: representative?.stderr ?? "")
    }

    /// ``runSpliced`` with `checked`'s contract: trimmed stdout, or `GitError.commandFailed` when
    /// any batch exited outside `acceptStatuses`.
    @discardableResult
    public func checkedSpliced(
        _ leading: [String], _ items: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> String {
        let result = try await runSpliced(leading, items, in: cwd, env: env, timeout: timeout)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + leading.joined(separator: " ") + " (\(items.count) paths)",
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `run(args)` with `paths` delivered through a NUL-delimited **pathspec file** instead of
    /// argv — for the commands that must see the whole set in one invocation, where
    /// ``runSpliced`` would change the meaning rather than just the shape (splitting a path-scoped
    /// `commit` would split the commit). Supported by `add`/`commit`/`checkout`/`restore`/`rm`
    /// since git 2.25.
    ///
    /// `args` must NOT carry a `--` separator or command-line pathspecs of its own; git rejects
    /// the combination.
    @discardableResult
    public func runPathspecFile(
        _ args: [String], paths: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-pathspec-\(UUID().uuidString)")
        // NUL-delimited (`--pathspec-file-nul`) so paths containing spaces, quotes or newlines
        // survive — the same reason the argv sites pass them as discrete arguments.
        try Data(paths.joined(separator: "\0").utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await run(
            args + ["--pathspec-from-file=\(file.path)", "--pathspec-file-nul"],
            in: cwd, env: env, timeout: timeout)
    }

    /// Wall-clock bound for one invocation. Generous because it exists to catch the
    /// *pathological* hang (a blocking hook, a wedged credential helper), not to police
    /// slow-but-honest work — killing honest work is strictly worse than waiting, since the
    /// killed op (a worktree checkout, a ship's `add -A`) fails the whole flow it serves.
    /// 10 minutes clears the heaviest local ops on a real checkout (a `worktree add` of a
    /// multi-GB tree, a full-tree re-hash) even on a machine saturated by session builds —
    /// at 120s those honest ops were regularly killed (2026-08-03 canary). Network ops
    /// (clone/fetch/push) pass a larger explicit `timeout` at their call sites.
    public static let defaultTimeout: TimeInterval = 600

    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        // Deliberately NOT QoS-clamped (unlike ProcessHost's agent/build children): a git child
        // here runs under `run`'s hard wall-clock bound, and it is usually work a user or a
        // control loop is blocked on (worktree creation, ship's `add -A`, the landed-check
        // diff). A `.utility` clamp confined these to efficiency cores and deprioritized their
        // I/O; under a session build/test storm that pushed honest multi-GB operations past
        // the deadline, and every git op in the app died `timedOut` (2026-08-03 canary).
        // Splice in the Managed Git key before anything reads argv: signing config arrives as
        // leading `-c` flags, so it must be in place before `pointAtExecutable` and before the
        // `command` string used in diagnostics. `cleanup` shreds the temp key on every exit path.
        let (runArgs, runEnv, credCleanup) = withCredentials(args, env)
        defer { credCleanup() }

        let process = Process()
        try pointAtExecutable(process, args: runArgs, env: runEnv)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        // Non-interactive, deterministic git: never block on a credential/auth prompt,
        // never contend on the index lock for read-only queries.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in runEnv { environment[key] = value }
        process.environment = environment

        // Foundation leaves this invocation's pipe write-ends briefly open in the parent while it
        // forks/execs. If a *concurrent* Process spawn forks during that window, its child inherits —
        // and then holds open past its own exit — these write ends, so `readToEnd` below never sees
        // EOF and blocks on `read()` forever. Under the parallel test suite that leaks enough stuck
        // reads to exhaust libdispatch's 64-thread pool and freeze the whole process at ~0% CPU.
        // Serializing just the pipe-create → fork/exec window across every git spawn closes that
        // race without changing how git itself runs (the child still runs fully concurrently).
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (outPipe, errPipe, child) = try await Self.spawn(process, pipes: pipeFactory)
        } catch {
            // Report what we actually tried to launch, not just the requested name: on Windows
            // `executable` is a bare `git` while `executableURL` is the PATH × PATHEXT match, and
            // corelibs' "The file doesn't exist" is otherwise unattributable to either the
            // resolved binary or the working directory.
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        // Drain both pipes concurrently *before* awaiting exit: a command that fills
        // a 64KB pipe buffer would otherwise block on write and never terminate.
        let outTask = Task { await Self.readToEnd(outPipe.fileHandleForReading) }
        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        // Bounded, cancellation-aware wait. The spawn put the child in its own process group
        // before exec, so descendants remain targetable even after they reparent.
        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
            }
            : nil
        var out = Data()
        var err = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            out = await outTask.value
            err = await errTask.value
        } onCancel: {
            killed.set()
            Self.terminateProcessGroup(child, afterGrace: Self.cancellationKillGraceNanos)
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

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// How long a SIGTERMed tree gets to exit cleanly before the SIGKILL sweep.
    private static let killGraceNanos: UInt64 = 3_000_000_000

    /// The same grace, but for a *cancelled* call. A timeout's three seconds are spent on a call
    /// that is already over its budget and whose caller is waiting on nothing in particular; a
    /// cancel is the opposite — the caller is parked on this unwind and measures it. A child that
    /// ignores SIGTERM must therefore not hold the return for seconds: this is long enough for a
    /// well-behaved child to run its handler and exit, short enough that the unwind stays prompt.
    private static let cancellationKillGraceNanos: UInt64 = 250_000_000

    private static func signalProcessGroup(_ pgid: pid_t, _ signal: Int32) {
        guard pgid > 0 else { return }
        #if os(Windows)
        for pid in [pgid] + hostDescendantPIDs(of: pgid) where pid > 0 { kill(pid, signal) }
        #else
        while kill(-pgid, signal) != 0 {
            if errno == EINTR { continue }
            return
        }
        #endif
    }

    /// SIGTERM the child's process group now, then SIGKILL whatever is still standing once
    /// `graceNanos` has passed.
    ///
    /// The second signal is the delicate one: it goes out seconds after the first, and by then the
    /// leader has usually exited — a shell that backgrounds a straggler and returns is the common
    /// case, not the exotic one. A pid whose process has been *reaped* is the kernel's to reissue,
    /// and with it the group id named after it, so a post-grace `kill(-pgid, SIGKILL)` aimed at a
    /// captured number can land on a stranger. The fix is to keep the number: the child is left a
    /// zombie until this call is finished with it (``GitSpawnedProcess``), the kernel will not
    /// hand a zombie's pid out, and the group being swept is therefore still provably ours.
    private static func terminateProcessGroup(
        _ child: GitSpawnedProcess, afterGrace graceNanos: UInt64
    ) {
        signalProcessGroup(child.pid, SIGTERM)
        Task.detached {
            try? await Task.sleep(nanoseconds: graceNanos)
            child.withUnreapedGroup { Self.signalProcessGroup($0, SIGKILL) }
        }
    }

    /// Runs a command with stdin and/or stdout redirected to **files** — for git's binary
    /// plumbing (`pack-objects --stdout`, `index-pack --fix-thin --stdin`), whose byte streams
    /// must not round-trip through the String-decoding pipe path above (Hydrangea, spec §6.1/§9.1).
    /// File redirection also sidesteps pipe-buffer deadlocks for multi-hundred-MB packs.
    /// stderr still rides the drained pipe for diagnostics; `result.stdout` is empty when
    /// `stdoutFile` is set.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        // Same Managed Git splice as `run` — the plumbing this path serves is read-only today, so
        // this is normally a no-op, but a future writing caller shouldn't have to remember.
        let (runArgs, runEnv, credCleanup) = withCredentials(args, env)
        defer { credCleanup() }

        // Not QoS-clamped, for the same reason as `run` (see the comment there).
        let process = Process()
        try pointAtExecutable(process, args: runArgs, env: runEnv)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in runEnv { environment[key] = value }
        process.environment = environment

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let errPipe: Pipe
        let child: GitSpawnedProcess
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
            } else {
                // The documented contract is "`result.stdout` is empty when `stdoutFile` is set" and
                // this caller asked for no file, so the output is discarded *by request*. Leaving
                // `standardOutput` unset would mean "inherit the runner's stdout", which this API
                // never promises. That is the caller's choice, not a failure fallback: a failed
                // pipe creation always throws (see ``PipeFactory``) and never reaches here.
                process.standardOutput = FileHandle.nullDevice
            }
            (errPipe, child) = try await Self.spawnRedirected(process, pipes: pipeFactory)
        } catch {
            try? inHandle?.close()
            try? outHandle?.close()
            // Report what we actually tried to launch, not just the requested name: on Windows
            // `executable` is a bare `git` while `executableURL` is the PATH × PATHEXT match, and
            // corelibs' "The file doesn't exist" is otherwise unattributable to either the
            // resolved binary or the working directory.
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }
        defer {
            try? inHandle?.close()
            try? outHandle?.close()
        }

        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
            }
            : nil
        var err = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            err = await errTask.value
        } onCancel: {
            killed.set()
            Self.terminateProcessGroup(child, afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        if killed.isSet {
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: "",
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// `spawn(_:)`'s sibling for file-redirected IO: only stderr gets a pipe, created on the same
    /// serial spawn queue so no concurrent spawn inherits its write end.
    static func spawnRedirected(
        _ process: Process, pipes: PipeFactory = .system
    ) async throws -> (err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let errPipe: Pipe
                do {
                    errPipe = try pipes.makeAll(1)[0]
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                box.process.standardError = errPipe
                do {
                    let child = try GitSpawnedProcess.launch(box.process)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: nil, stderr: errPipe)
                    continuation.resume(returning: (errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs a command whose stdin is **produced incrementally**, paced by the child's own
    /// consumption — for `index-pack --fix-thin --stdin` fed straight from a restore's decrypted
    /// shard stream (Hydrangea §9.1), where the pack is far larger than the memory the restore may
    /// hold and staging it to a temp file first would cost a second full copy on disk.
    ///
    /// `produce` is handed a capacity-one ``GitStreamingInputSink``: each `write` returns only once
    /// that chunk has been written in full, so the producer can never run ahead of the pipe and the
    /// peak residency is one chunk regardless of stream size.
    ///
    /// Stdin ends exactly two ways. On **success** `produce` returns, EOF is sent once, and the
    /// child reads a complete stream. On **abort** — a producer error, cancellation, the deadline,
    /// an early child exit — the writer closes the descriptor as it unwinds *and* the captured
    /// process group is torn down with the same SIGTERM → grace → SIGKILL discipline `run` uses, so
    /// a truncated stream is never presented to the child as a whole one.
    ///
    /// `timeout` is an **idle** bound, not a total one: every chunk the child actually takes resets
    /// it, so it means "no progress for this long". A multi-gigabyte pack arriving steadily over a
    /// slow mesh is progress, not a hang, and bounding the whole invocation instead turned a slow
    /// fetch into a spurious ``GitError/timedOut(command:seconds:)``. There is deliberately no
    /// absolute upper bound — a caller that wants one composes it from task cancellation, which
    /// this honours. After EOF the same window bounds the child's own exit, and it stops applying
    /// only once the writer is done *and* the child has exited, so a deadline expiring at the last
    /// instant can never relabel a completed run as timed out.
    ///
    /// Liveness does **not** rest on that kill, though. Every blocking descriptor here — stdin's
    /// write end and both output read ends — is non-blocking and parked in `poll(2)` on itself
    /// *plus* a per-call abort self-pipe (``StreamingAbortSignal``), so one teardown wakes the
    /// writer and both drains promptly no matter who still holds the other end. Killing the child
    /// alone is not enough: a grandchild that inherited stdin keeps its read end open and reparents
    /// to init, and the writer would park in `write(2)` forever. Closing the descriptor out from
    /// under an in-flight `write(2)` is not an alternative — the pump owns its end of life.
    ///
    /// stdout and stderr are drained concurrently on dedicated threads (never `DispatchIO` — see
    /// ``drainStreamingOutput(_:abort:)``); the writer and both drains are awaited before this
    /// returns, which is what makes "it returned" mean "no thread of ours is left parked".
    @discardableResult
    public func runStreamingInput(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout,
        produce: @escaping @Sendable (GitStreamingInputSink) async throws -> Void
    ) async throws -> GitCommandResult {
        // Same Managed Git splice as `run`; see the comment there.
        let (runArgs, runEnv, credCleanup) = withCredentials(args, env)
        defer { credCleanup() }

        // Not QoS-clamped, for the same reason as `run` (see the comment there).
        let process = Process()
        try pointAtExecutable(process, args: runArgs, env: runEnv)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in runEnv { environment[key] = value }
        process.environment = environment

        // One wake-up shared by the writer and both drains: whatever tears the stream down fires
        // it once, and all three threads leave `poll(2)` without waiting on the other end of a
        // pipe that a survivor may still hold open. Created *before* the spawn so a kernel that
        // cannot give us the self-pipe costs nothing but this call — without it the writer and
        // drains would fall back to parking on their own descriptors alone, which is precisely
        // the unbounded wait this whole path exists to rule out.
        let streamAbort = StreamingAbortSignal()
        if let reason = streamAbort.creationFailure {
            throw GitError.spawnFailed("git streaming abort pipe unavailable: \(reason)")
        }

        // The idle deadline: armed here so the termination handler below can retire it the moment
        // the child exits. See `runStreamingInput`'s doc for why the bound is idle, not total.
        let idle = StreamingIdleDeadline(window: timeout)

        // Three pipes, created and inherited on the serial spawn queue — see `spawnStreaming`.
        let inPipe: Pipe
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (inPipe, outPipe, errPipe, child) = try await Self.spawnStreaming(
                process, pipes: pipeFactory
            ) {
                idle.noteChildExited()
            }
        } catch {
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()

        // Drain both pipes from the first byte: `index-pack` reports progress on stderr for the
        // whole life of the transfer, and a full stderr buffer would stop it reading stdin — the
        // producer would then park forever on a chunk the child can never take.
        let outTask = Task {
            await Self.drainStreamingOutput(outPipe.fileHandleForReading, abort: streamAbort)
        }
        let errTask = Task {
            await Self.drainStreamingOutput(errPipe.fileHandleForReading, abort: streamAbort)
        }

        // The pump owns stdin's write end from here on — the only thing that writes it and the
        // only thing that closes it, so no teardown can pull the fd out from under a `write(2)`
        // still in flight (and hand that number to an unrelated open).
        let pump = Self.pumpStreamingInput(inPipe.fileHandleForWriting, abort: streamAbort) {
            reason in
            // The teardown is the same either way; only the patience differs. A cancelled call is
            // one the caller is waiting on, so its grace is the short one.
            Self.terminateProcessGroup(
                child,
                afterGrace: reason is CancellationError
                    ? Self.cancellationKillGraceNanos : Self.killGraceNanos)
        }

        // The bound covers production as well as the child: a producer parked on a child that
        // stopped reading is exactly the hang this exists to catch. It is a *stall* detector,
        // though — `idle` is re-armed by every chunk the child swallows — so a long, healthy
        // transfer is never mistaken for one. Aborting the pump runs the tree teardown above,
        // which is what makes a blocked write return.
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                while let remaining = idle.remaining() {
                    if remaining <= 0, idle.claimExpiry() {
                        killed.set()
                        pump.abort(GitError.timedOut(command: command, seconds: timeout))
                        return
                    }
                    // The floor keeps a window that has just been re-armed (or a rounding-thin
                    // `remaining`) from spinning this task against the lock.
                    try? await Task.sleep(
                        nanoseconds: max(UInt64(remaining * 1_000_000_000), 1_000_000))
                    if Task.isCancelled { return }
                }
            }
            : nil

        var producerError: Error?
        do {
            try await withTaskCancellationHandler {
                try await produce(idle.pacing(pump.sink))
                // EOF, exactly once and only on the success path: a truncated stream must never
                // look to `index-pack` like a complete one. It is progress too — the window that
                // now bounds the child's exit starts here, not at the last chunk.
                await pump.finish()
                idle.noteProgress()
            } onCancel: {
                killed.set()
                pump.abort(CancellationError())
            }
        } catch {
            producerError = error
            pump.abort(error)
        }
        // The writer thread closes stdin as it unwinds; nothing here returns while it is alive.
        await pump.wait()
        // Half of the disarm: with the writer gone the only thing left to interrupt is the child,
        // and `noteChildExited` in the termination handler supplies the other half. Whichever
        // lands second retires the deadline under the same lock `claimExpiry` takes, so the
        // timeout cannot be claimed against a call that has already finished.
        idle.noteWriterFinished()

        await Self.finishStreamingProcess(child.termination, killed: killed, pump: pump)
        deadline?.cancel()

        // Both drains are bounded, on every path. The child has exited by now, so whatever the
        // pipes still hold is one buffer away; only a straggler holding a write end open can
        // delay EOF, and firing the abort is what lets the drain thread hand back what it has.
        let drainTimedOut = KilledFlag()
        let out = await Self.collectStreamingOutput(
            outTask, abort: streamAbort, timedOut: drainTimedOut)
        let err = await Self.collectStreamingOutput(
            errTask, abort: streamAbort, timedOut: drainTimedOut)
        if drainTimedOut.isSet {
            killed.set()
            Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
        }

        if killed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }
        // A producer failure is the more specific diagnosis than the non-zero exit it caused.
        if let producerError { throw producerError }

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// Start the dedicated blocking stdin writer for one streaming invocation and return the
    /// capacity-one pump feeding it. `onAbort` fires once, off the pump's lock, the first time the
    /// stream is torn down early, and is handed the reason that tore it down — a teardown for a
    /// cancelled call has a caller waiting on it and cannot afford a timeout's patience.
    private static func pumpStreamingInput(
        _ handle: FileHandle, abort: StreamingAbortSignal,
        onAbort: @escaping @Sendable (any Error) -> Void
    ) -> StreamingInputPump {
        let pump = StreamingInputPump(handle, abortSignal: abort, onAbort: onAbort)
        pump.start()
        return pump
    }

    /// How long a drain gets after the child has exited before the abort signal is fired at it.
    /// Everything still in a pipe whose writers are gone is one read away, so this is not a
    /// transfer budget — it is the grace a straggler holding a write end open is allowed before
    /// its output is written off.
    private static let streamingDrainGraceSeconds: Double = 2.0

    /// Collect one drain's output under a bound, on the success path as well as the killed one.
    /// Waiting on `task` alone is unbounded: EOF needs *every* write end closed, and an orphaned
    /// grandchild that inherited one never closes it. Firing the abort unparks the drain thread's
    /// `poll(2)`, it takes whatever the pipe already holds and returns — so this bounds the wait
    /// without abandoning a thread mid-read or losing the bytes that did arrive.
    private static func collectStreamingOutput(
        _ task: Task<Data, Never>, abort: StreamingAbortSignal, timedOut: KilledFlag
    ) async -> Data {
        let watchdog = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(streamingDrainGraceSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            timedOut.set()
            abort.fire()
        }
        defer { watchdog.cancel() }
        return await task.value
    }

    /// Drain `handle` to EOF on a **dedicated thread**, or until `abort` fires. Deliberately not
    /// ``readToEnd(_:)``: that one's POSIX leg is a `DispatchIO` channel, and a channel whose
    /// descriptor is torn down by the process-tree kill while a read is in flight has crashed the
    /// process on Linux (SIGSEGV inside libdispatch's IO machinery) — which is the ordinary path
    /// here, since a cancelled or timed-out stream *always* kills the child out from under these
    /// reads. A thread parked in `poll(2)` costs one thread for the life of one command and
    /// unwinds cleanly at EOF; the pool-exhaustion `readToEnd` was rewritten to avoid does not
    /// apply, because this is a thread of our own rather than a libdispatch or cooperative worker.
    ///
    /// `readToEnd` would also outlive the child: an orphaned grandchild holding the pipe's write
    /// end keeps it from ever reaching EOF. Polling the abort signal alongside the descriptor is
    /// what bounds that.
    private static func drainStreamingOutput(
        _ handle: FileHandle, abort: StreamingAbortSignal
    ) async -> Data {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            let box = StreamingHandleBox(handle)
            let thread = Thread {
                // Partial data on error is the honest answer, matching `readToEnd`.
                #if os(Windows)
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
                #else
                let data = Self.readToEndOrAbort(box.handle.fileDescriptor, abort: abort)
                try? box.handle.close()
                continuation.resume(returning: data)
                #endif
            }
            thread.name = "nucleic.gitrunner.stream-drain"
            thread.start()
        }
    }

    #if !os(Windows)
    /// Read `fd` to EOF, parking in `poll(2)` on the descriptor *and* the abort signal. On abort
    /// the bytes already buffered in the pipe are taken and the thread lets go — a survivor may
    /// hold the write end open forever, and partial output on a torn-down stream is the honest
    /// answer, matching `readToEnd`.
    private static func readToEndOrAbort(_ fd: Int32, abort: StreamingAbortSignal) -> Data {
        guard fd >= 0 else { return Data() }
        setStreamingNonBlocking(fd)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var aborted = false
        while true {
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                Foundation.read(fd, raw.baseAddress, raw.count)
            }
            if read > 0 {
                data.append(contentsOf: buffer[0..<read])
                continue
            }
            if read == 0 { break }  // EOF: every write end is closed.
            let code = errno
            if code == EINTR { continue }
            guard code == EAGAIN || code == EWOULDBLOCK else { break }
            // The teardown pass above already drained what the pipe held; nothing more is coming
            // that we are willing to wait for.
            if aborted { break }
            switch pollStreaming(fd, events: Int16(POLLIN), abort: abort) {
            case .ready: continue
            case .aborted: aborted = true  // one more read takes whatever is already buffered
            case .failed: return data
            }
        }
        return data
    }

    /// Write `chunk` in full to `fd`, parking in `poll(2)` on the descriptor *and* the abort
    /// signal. This is the only way to free a writer blocked on a full pipe whose read end an
    /// orphaned descendant still holds: killing the child does not close it, and yanking the
    /// descriptor out from under an in-flight `write(2)` is not an option.
    private static func writeAllStreaming(
        _ fd: Int32, _ chunk: Data, abort: StreamingAbortSignal
    ) throws {
        guard fd >= 0 else { throw GitError.spawnFailed("git stdin is not open") }
        let total = chunk.count
        var offset = 0
        while offset < total {
            let written = chunk.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Foundation.write(fd, base + offset, total - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            let code = written == 0 ? EIO : errno
            if code == EINTR { continue }
            guard code == EAGAIN || code == EWOULDBLOCK else {
                throw GitError.spawnFailed(
                    "git stdin write failed: \(String(cString: strerror(code)))")
            }
            switch pollStreaming(fd, events: Int16(POLLOUT), abort: abort) {
            case .ready: continue
            case .aborted: throw CancellationError()
            case .failed: throw GitError.spawnFailed("git stdin poll failed")
            }
        }
    }

    private enum StreamingPollOutcome { case ready, aborted, failed }

    /// Park until `fd` is ready for `events`, the abort signal fires, or polling fails. The abort
    /// signal is level-triggered and never consumed, so every waiter sees a single `fire()`.
    private static func pollStreaming(
        _ fd: Int32, events: Int16, abort: StreamingAbortSignal
    ) -> StreamingPollOutcome {
        var entries = [pollfd(fd: fd, events: events, revents: 0)]
        let abortFD = abort.waitDescriptor
        if abortFD >= 0 {
            entries.append(pollfd(fd: abortFD, events: Int16(POLLIN), revents: 0))
        }
        while true {
            let ready = entries.withUnsafeMutableBufferPointer { buffer in
                poll(buffer.baseAddress, nfds_t(buffer.count), -1)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            // Abort first: a descriptor that is *also* ready still belongs to a stream we are
            // giving up on, and the caller's error is the more specific diagnosis.
            if entries.count > 1, entries[1].revents != 0 { return .aborted }
            if entries[0].revents != 0 { return .ready }
        }
    }

    private static func setStreamingNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }
    #endif

    /// One level-triggered wake-up shared by a streaming call's writer and both drains. A
    /// self-pipe rather than a flag because the threads park in `poll(2)`, and only a readable
    /// descriptor wakes that — a flag would need a spin. Fired at most once and never consumed,
    /// so it stays readable and every waiter sees it. The descriptors close when the last thread
    /// releases its reference.
    fileprivate final class StreamingAbortSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var readEnd: Int32 = -1
        private var writeEnd: Int32 = -1
        private var fired = false

        /// Why the self-pipe could not be created, or nil when it exists. A streaming call whose
        /// threads cannot be woken is not a degraded call, it is an unbounded one — the writer and
        /// both drains would park on descriptors a survivor may hold open forever — so
        /// ``GitRunner/runStreamingInput(_:in:env:timeout:produce:)`` fails on this rather than
        /// starting a command it could not reliably tear down.
        private(set) var creationFailure: String?

        init() {
            #if !os(Windows)
            var pair: [Int32] = [-1, -1]
            guard pipe(&pair) == 0 else {
                creationFailure = String(cString: strerror(errno))
                return
            }
            for fd in pair { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            // Non-blocking on the write end so `fire()` can never park, even in the impossible
            // case of a full one-byte pipe.
            let flags = fcntl(pair[1], F_GETFL)
            if flags >= 0 { _ = fcntl(pair[1], F_SETFL, flags | O_NONBLOCK) }
            readEnd = pair[0]
            writeEnd = pair[1]
            #endif
        }

        /// The descriptor to poll alongside the pipe being written or read, or -1 when the pipe
        /// could not be created (the threads then fall back to waiting on their own descriptor,
        /// which is the pre-poll behaviour).
        var waitDescriptor: Int32 {
            lock.lock()
            defer { lock.unlock() }
            return readEnd
        }

        /// Safe from a cancellation handler and from any thread; repeated calls are no-ops.
        func fire() {
            lock.lock()
            let already = fired
            fired = true
            let fd = writeEnd
            lock.unlock()
            guard !already, fd >= 0 else { return }
            var byte: UInt8 = 1
            #if !os(Windows)
            _ = withUnsafeBytes(of: &byte) { Foundation.write(fd, $0.baseAddress, 1) }
            #endif
        }

        deinit {
            #if !os(Windows)
            if readEnd >= 0 { close(readEnd) }
            if writeEnd >= 0 { close(writeEnd) }
            #endif
        }
    }

    /// The idle bound for one streaming invocation. `window` is the longest the call may go
    /// *without progress*; it is not a bound on the call. A restore feeding a 10 GiB pack across a
    /// slow mesh made steady progress for far longer than any wall-clock budget worth setting, and
    /// a total bound turned that healthy transfer into `timedOut` — while a producer genuinely
    /// wedged on a child that stopped reading was caught by the same number in seconds.
    ///
    /// The disarm is two-sided on purpose. Retiring it when the child exits would leave a writer
    /// parked on stdin a grandchild still holds unbounded; retiring it when the writer finishes
    /// would leave a wedged child after EOF unbounded. Only once *both* have happened is there
    /// nothing left to interrupt, and that transition happens under the same lock `claimExpiry`
    /// takes — which is what makes it impossible for a deadline expiring at the last instant to
    /// relabel a finished, successful call as timed out.
    fileprivate final class StreamingIdleDeadline: @unchecked Sendable {
        private let lock = NSLock()
        private let window: TimeInterval
        private var lastProgress = DispatchTime.now()
        private var writerFinished = false
        private var childExited = false
        private var retired = false

        init(window: TimeInterval) { self.window = window }

        /// Re-arm: the child took a chunk (or the stream was closed at EOF), so the call is alive.
        func noteProgress() {
            lock.lock()
            lastProgress = DispatchTime.now()
            lock.unlock()
        }

        func noteWriterFinished() {
            lock.lock()
            writerFinished = true
            if childExited { retired = true }
            lock.unlock()
        }

        func noteChildExited() {
            lock.lock()
            childExited = true
            if writerFinished { retired = true }
            lock.unlock()
        }

        /// Seconds left in the current window, or nil once the deadline is retired for good.
        func remaining() -> TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            guard !retired else { return nil }
            return max(0, window - elapsedSinceProgressLocked())
        }

        /// Take the expiry, exactly once. False when progress landed first or the call has already
        /// finished — the caller must not kill anything on a false.
        func claimExpiry() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !retired, elapsedSinceProgressLocked() >= window else { return false }
            retired = true
            return true
        }

        /// The producer's sink, wrapped so that a chunk the child actually took re-arms the
        /// window. Deliberately the *completion* of a write rather than its submission: a write
        /// parked on a full pipe is the stall being measured, not progress against it.
        func pacing(_ sink: GitStreamingInputSink) -> GitStreamingInputSink {
            GitStreamingInputSink { [self] bytes in
                try await sink.write(bytes)
                noteProgress()
            }
        }

        private func elapsedSinceProgressLocked() -> TimeInterval {
            Double(DispatchTime.now().uptimeNanoseconds - lastProgress.uptimeNanoseconds) / 1e9
        }
    }

    /// Await the child's exit under the same bounded, cancellation-aware discipline `run` uses.
    /// Cancellation here aborts the pump rather than signalling inline: the pump's teardown *is*
    /// the process-group SIGTERM → grace → SIGKILL sweep, and routing through it also unwinds a
    /// writer still parked in `write(2)`.
    private static func finishStreamingProcess(
        _ termination: TerminationSignal, killed: KilledFlag,
        pump: StreamingInputPump
    ) async {
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            pump.abort(CancellationError())
        }
    }

    /// The capacity-one hand-off between the async producer and the dedicated thread writing the
    /// child's stdin. `write` returns only once its chunk has been written in full (or the write
    /// failed) — that *is* the backpressure.
    ///
    /// A thread rather than `DispatchIO` for the reason ``drainStreamingOutput(_:)`` gives, and
    /// because the write side needs a blocking `write(2)`: the kernel's pipe buffer is the flow
    /// control, and a callback-driven writer would have to re-implement it in userspace.
    fileprivate final class StreamingInputPump: @unchecked Sendable {
        private let condition = NSCondition()
        private let handle: FileHandle
        private let abortSignal: StreamingAbortSignal
        private let onAbort: @Sendable (any Error) -> Void

        /// The single chunk in flight and the producer parked until it lands. Guarded by
        /// `condition`; the writer thread is the only consumer.
        private var pending: Data?
        private var waiter: CheckedContinuation<Void, Error>?
        private var eofRequested = false
        private var failure: Error?
        private var closed = false
        private var closeWaiters: [CheckedContinuation<Void, Never>] = []

        init(
            _ handle: FileHandle, abortSignal: StreamingAbortSignal,
            onAbort: @escaping @Sendable (any Error) -> Void
        ) {
            self.handle = handle
            self.abortSignal = abortSignal
            self.onAbort = onAbort
        }

        func start() {
            let thread = Thread { [self] in pumpLoop() }
            thread.name = "nucleic.gitrunner.stream-stdin"
            thread.start()
        }

        var sink: GitStreamingInputSink {
            GitStreamingInputSink { [self] bytes in try await write(bytes) }
        }

        /// Hand one chunk to the writer and suspend until it has been written or has failed.
        func write(_ bytes: Data) async throws {
            guard !bytes.isEmpty else { return }
            // The pump's whole contribution to peak memory: capacity one, so the largest chunk a
            // producer hands it *is* its high-water mark. Recorded here rather than inferred by
            // the caller so a test can prove the bound end to end.
            HydrangeaStreamingInstrumentation.notePumpBuffered(bytes.count)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Error>) in
                    condition.lock()
                    if let failure {
                        condition.unlock()
                        continuation.resume(throwing: failure)
                        return
                    }
                    if closed {
                        condition.unlock()
                        continuation.resume(
                            throwing: GitError.spawnFailed("git stdin is already closed"))
                        return
                    }
                    guard pending == nil, waiter == nil else {
                        condition.unlock()
                        continuation.resume(
                            throwing: GitError.spawnFailed(
                                "concurrent writes to a git streaming stdin sink"))
                        return
                    }
                    pending = bytes
                    waiter = continuation
                    condition.signal()
                    condition.unlock()
                }
            } onCancel: {
                abort(CancellationError())
            }
        }

        /// Producer finished cleanly: ask for EOF and wait for the writer to close stdin.
        func finish() async {
            requestEOF()
            await wait()
        }

        /// Split out of `finish()` because `NSCondition`'s lock is unavailable from an async
        /// body — the waiting itself is the continuation below, not this hand-off.
        private func requestEOF() {
            condition.lock()
            eofRequested = true
            condition.signal()
            condition.unlock()
        }

        /// Wait for the writer thread to exit (stdin closed either way).
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                condition.lock()
                if closed {
                    condition.unlock()
                    continuation.resume()
                    return
                }
                closeWaiters.append(continuation)
                condition.unlock()
            }
        }

        /// Tear the stream down early. Safe to call repeatedly and from a cancellation handler —
        /// it only touches lock state, then wakes the polling threads and fires `onAbort` (once)
        /// outside the lock. The self-pipe comes first: it is what unparks a writer already
        /// inside `write(2)`, and it does not depend on the child, or anything the child forked,
        /// actually dying.
        func abort(_ error: Error) {
            condition.lock()
            let first = failure == nil
            if first { failure = error }
            let parked = waiter
            waiter = nil
            pending = nil
            condition.signal()
            condition.unlock()
            abortSignal.fire()
            parked?.resume(throwing: error)
            if first { onAbort(error) }
        }

        private func pumpLoop() {
            #if !os(Windows)
            // A write racing the child's death must fail with EPIPE, not raise SIGPIPE and take
            // the whole app down with it. Blocking the signal on *this* thread leaves the
            // process-wide disposition untouched (other subsystems rely on theirs), and a
            // thread-directed SIGPIPE left pending is discarded when the thread exits below.
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGPIPE)
            pthread_sigmask(SIG_BLOCK, &blocked, nil)

            // Non-blocking + `poll(2)` below: a blocking `write(2)` on a full pipe can only be
            // woken by the reader, and the reader may be an orphan we cannot reach.
            GitRunner.setStreamingNonBlocking(handle.fileDescriptor)
            #endif

            condition.lock()
            while true {
                while pending == nil, !eofRequested, failure == nil { condition.wait() }
                if failure != nil { break }
                guard let chunk = pending else { break }  // EOF requested with nothing in flight
                pending = nil
                condition.unlock()

                var thrown: Error?
                do {
                    #if os(Windows)
                    try handle.write(contentsOf: chunk)
                    #else
                    try GitRunner.writeAllStreaming(
                        handle.fileDescriptor, chunk, abort: abortSignal)
                    #endif
                } catch { thrown = error }

                condition.lock()
                let parked = waiter
                waiter = nil
                if let thrown, failure == nil { failure = thrown }
                condition.unlock()
                if let thrown { parked?.resume(throwing: thrown) } else { parked?.resume() }
                condition.lock()
                if failure != nil { break }
            }
            condition.unlock()

            // The writer owns the descriptor's end of life, so this is the one and only close.
            try? handle.close()

            condition.lock()
            closed = true
            let stragglers = closeWaiters
            closeWaiters = []
            let parked = waiter
            waiter = nil
            let reason = failure
            condition.unlock()
            parked?.resume(throwing: reason ?? GitError.spawnFailed("git stdin closed"))
            for straggler in stragglers { straggler.resume() }
        }
    }

    /// Hands a pipe's `FileHandle` (not `Sendable`) to the streaming thread that owns it from
    /// there on. Unlike the Windows-only `HandleBox`, this one exists on every platform, because
    /// the streaming drains take the thread path everywhere.
    fileprivate struct StreamingHandleBox: @unchecked Sendable {
        let handle: FileHandle
        init(_ handle: FileHandle) { self.handle = handle }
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

    /// A stdio pipe that could not be created. Carries the `errno` of the failed `pipe(2)` so the
    /// `GitError.spawnFailed` message a caller sees says *why* (`EMFILE` under descriptor
    /// exhaustion) rather than that git "ran" and produced nothing.
    struct StdioPipeFailure: Error, LocalizedError, Equatable, Sendable {
        /// The failed call's `errno`, or 0 when the platform gave no pipe and left none behind.
        let code: Int32

        var errorDescription: String? {
            code == 0
                ? "could not create a stdio pipe (pipe(2) reported no errno)"
                : "could not create a stdio pipe: errno \(code) (\(String(cString: strerror(code))))"
        }
    }

    /// Creates the pipes a spawn wires to the child's stdio. A failure **throws**
    /// ``StdioPipeFailure`` and never degrades: a pipe the child doesn't get must not turn into
    /// "inherit the runner's stdout" or "/dev/null", because the caller would then read empty
    /// output as if git had produced it (the 2026-10-21 descriptor-exhaustion cascade, where
    /// `rev-parse` SHAs landed in the test log while `blobSha` returned "").
    struct PipeFactory: Sendable {
        let make: @Sendable () throws -> Pipe

        init(_ make: @escaping @Sendable () throws -> Pipe) { self.make = make }

        static let system = PipeFactory { try makeSystemPipe() }

        /// `count` pipes, all or none: a failure closes the ones already made, so a half-built
        /// set never holds descriptors nobody can see.
        func makeAll(_ count: Int) throws -> [Pipe] {
            var pipes: [Pipe] = []
            pipes.reserveCapacity(count)
            for _ in 0..<count {
                do {
                    pipes.append(try make())
                } catch {
                    for made in pipes {
                        try? made.fileHandleForReading.close()
                        try? made.fileHandleForWriting.close()
                    }
                    throw error
                }
            }
            return pipes
        }

        /// Foundation's `Pipe()` is not failable, so exhaustion has to be detected from what it
        /// returns. Darwin's `NSPipe` hands back a **nil object** when `pipe(2)` fails (assigning it
        /// to `Process.standardOutput` then silently means "inherit"); other platforms can return a
        /// pipe whose handles wrap fd -1. Both are refused here.
        private static func makeSystemPipe() throws -> Pipe {
            #if os(Windows)
            return Pipe()
            #else
            errno = 0
            let created = Pipe()
            var code = errno
            // The nil check must not be spelled `created == nil`: the reference is declared
            // non-null, so the compiler is entitled to fold that away. Compare its bits instead.
            let missing = unsafeBitCast(created, to: Int.self) == 0
            if !missing,
               created.fileHandleForReading.fileDescriptor >= 0,
               created.fileHandleForWriting.fileDescriptor >= 0 {
                return created
            }
            if !missing {
                try? created.fileHandleForReading.close()
                try? created.fileHandleForWriting.close()
            }
            if code == 0 {
                // Foundation didn't leave an errno behind: ask the kernel directly. If this probe
                // succeeds the pressure has already cleared, but the failure is still reported.
                var fds: [Int32] = [-1, -1]
                if pipe(&fds) != 0 {
                    code = errno
                } else {
                    close(fds[0])
                    close(fds[1])
                }
            }
            throw StdioPipeFailure(code: code)
            #endif
        }
    }

    /// Create the stdio pipes and fork/exec `process` on `spawnQueue` — serialized process-wide so
    /// no concurrent spawn can inherit this invocation's pipe write-ends during the exec window,
    /// and off the cooperative pool so the caller suspends instead of blocking in `posix_spawn`.
    ///
    /// Pipe creation failure throws ``StdioPipeFailure`` *before* anything is launched: the child
    /// is never started without a stdio stream it was meant to have.
    static func spawn(
        _ process: Process, pipes: PipeFactory = .system
    ) async throws -> (out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let made: [Pipe]
                do {
                    made = try pipes.makeAll(2)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let outPipe = made[0]
                let errPipe = made[1]
                box.process.standardOutput = outPipe
                box.process.standardError = errPipe
                box.process.standardInput = FileHandle.nullDevice
                do {
                    let child = try GitSpawnedProcess.launch(box.process)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: outPipe, stderr: errPipe)
                    continuation.resume(returning: (outPipe, errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `runStreamingInput`'s spawn: three pipes (stdin, stdout, stderr) created and inherited on
    /// the serial spawn queue for the fd-inheritance reason `run` documents. `spawn(_:)` itself
    /// can't be reused: it nails stdin to /dev/null, which is precisely the descriptor this call
    /// has to keep. Pipe creation failure throws ``StdioPipeFailure`` before anything is launched.
    static func spawnStreaming(
        _ process: Process, pipes: PipeFactory = .system,
        onExit: @escaping @Sendable () -> Void
    ) async throws -> (stdin: Pipe, out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let made: [Pipe]
                do {
                    made = try pipes.makeAll(3)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let stdinPipe = made[0]
                let stdoutPipe = made[1]
                let stderrPipe = made[2]
                box.process.standardInput = stdinPipe
                box.process.standardOutput = stdoutPipe
                box.process.standardError = stderrPipe
                do {
                    let child = try GitSpawnedProcess.launch(box.process, onExit: onExit)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
                    continuation.resume(returning: (stdinPipe, stdoutPipe, stderrPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Handler queue for the `DispatchIO` pipe drains — short chunk-append callbacks only.
    private static let ioQueue = DispatchQueue(label: "nucleic.gitrunner.io", qos: .utility)

    /// Drain `handle` to EOF without pinning a thread. The previous implementation parked a
    /// libdispatch *global-pool* worker in a blocking `read()` per pipe for the whole life of the
    /// command — two threads per invocation, which under a git storm (dozens of concurrent
    /// invocations) exhausted the 64-thread dispatch pool and stalled unrelated queue work (the
    /// 2026-07-28 hang reports show 30+ workers in this read). `DispatchIO` delivers chunks via
    /// callbacks instead; an idle pipe costs a kqueue registration, not a thread.
    ///
    /// Windows takes the blocking path instead, on a thread of its own — see the leg below.
    private static func readToEnd(_ handle: FileHandle) async -> Data {
        #if os(Windows)
        // There is no descriptor to give `DispatchIO` here: Foundation's `FileHandle` wraps a Win32
        // `HANDLE`, and `fileDescriptor` is `@available(Windows, unavailable)` — "cannot perform
        // non-owning handle to fd conversion" — so the POSIX path can't be spelled at all, never
        // mind cast into place. Blocking read on a **dedicated** thread: the exhaustion this
        // function was rewritten to avoid is specifically about parking libdispatch's global pool
        // (and, from an async caller, the cooperative pool), neither of which a thread of our own
        // touches. Costs two threads per invocation, parked in `ReadFile` and released at EOF.
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                // Partial data on error is the honest answer, matching the POSIX leg's `done`.
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
            }
            thread.name = "nucleic.gitrunner.drain"
            thread.start()
        }
        #else
        return await withCheckedContinuation { continuation in
            let accumulated = PipeAccumulator()
            let io = DispatchIO(
                type: .stream, fileDescriptor: handle.fileDescriptor, queue: ioQueue
            ) { _ in
                // Cleanup owns the fd's end-of-life: runs once DispatchIO is done with it.
                try? handle.close()
            }
            io.setLimit(lowWater: 1)
            io.read(offset: 0, length: .max, queue: ioQueue) { done, chunk, _ in
                if let chunk { accumulated.append(chunk) }
                guard done else { return }
                // `done` fires exactly once (EOF or error — either way the partial data is the
                // honest answer, matching the old `(try? readToEnd()) ?? Data()` behavior).
                io.close()
                continuation.resume(returning: accumulated.take())
            }
        }
        #endif
    }
}

#if os(Windows)
/// Hands a pipe's `FileHandle` (not `Sendable`) to the drain thread that owns it from there on —
/// the reader thread is the only thing that touches it, and it closes it before resuming.
private struct HandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}
#endif

/// One direct child launched by GitRunner. POSIX children are born into a new process group before
/// exec and reaped exactly once on a dedicated thread; Windows retains Foundation.Process.
final class GitSpawnedProcess: @unchecked Sendable {
    let termination: TerminationSignal
    private let onExit: @Sendable () -> Void

    #if os(Windows)
    private let process: Process
    var pid: pid_t { process.processIdentifier }
    var terminationStatus: Int32 { process.terminationStatus }

    /// Foundation owns the reap here, so `isRunning` is the same question the POSIX leg asks its
    /// own waiter thread: is this identifier still ours to signal? There is correspondingly
    /// nothing for the sweep interlock to hold open.
    func withUnreapedGroup(_ body: (pid_t) -> Void) {
        guard process.isRunning else { return }
        body(process.processIdentifier)
    }

    private init(
        process: Process, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.process = process
        self.termination = termination
        self.onExit = onExit
    }
    #else
    let pid: pid_t
    private let statusLock = NSLock()
    private var status: Int32 = 0
    /// Exit is *detected* and *collected* separately — `waitid(WNOWAIT)` then `waitpid` — and the
    /// gap between them is the whole point. A zombie still owns its pid, so leaving the child
    /// uncollected keeps the kernel from reissuing the number its process group is named after,
    /// which is what makes a post-grace `kill(-pgid, SIGKILL)` provably ours to send. The zombie is
    /// released when this run collects the status, and at the latest when the last reference goes
    /// — and a sweep still in flight holds one.
    private var exited = false
    private var reaped = false
    /// Collecting the child *is* what reading the status does: the caller asks once, when it is
    /// finished with the process, and that is the first moment the pid is safe to give back.
    var terminationStatus: Int32 {
        statusLock.lock()
        defer { statusLock.unlock() }
        reapLocked()
        return status
    }

    /// Run `body` with this child's process-group id, but only while the reap is still pending.
    /// The lock spans the call rather than just the check, so nothing can collect the leader — and
    /// nothing can recycle its id — between the two.
    func withUnreapedGroup(_ body: (pid_t) -> Void) {
        statusLock.lock()
        defer { statusLock.unlock() }
        guard !reaped, pid > 0 else { return }
        body(pid)
    }

    /// Collect the zombie. Returns immediately: the child has already been seen to exit, so there
    /// is nothing left to wait for.
    private func reapLocked() {
        guard exited, !reaped else { return }
        var rawStatus: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &rawStatus, 0) } while result < 0 && errno == EINTR
        if result == pid {
            let signal = rawStatus & 0x7f
            status = signal == 0 ? (rawStatus >> 8) & 0xff : signal
        } else {
            status = -1
        }
        reaped = true
    }

    /// The backstop for a run that threw instead of asking for a status. The waiter thread and any
    /// in-flight sweep both hold this object, so by the time it runs the group is finished with.
    deinit {
        statusLock.lock()
        reapLocked()
        statusLock.unlock()
    }

    private init(
        pid: pid_t, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.pid = pid
        self.termination = termination
        self.onExit = onExit
    }
    #endif

    static func launch(
        _ process: Process, onExit: @escaping @Sendable () -> Void = {}
    ) throws -> GitSpawnedProcess {
        let termination = TerminationSignal()
        #if os(Windows)
        process.terminationHandler = { _ in
            onExit()
            termination.fire()
        }
        try process.run()
        return GitSpawnedProcess(process: process, termination: termination, onExit: onExit)
        #else
        let pid = try launchPOSIX(process)
        let child = GitSpawnedProcess(pid: pid, termination: termination, onExit: onExit)
        child.startWaiter()
        return child
        #endif
    }

    static func closeParentPipeEndsAfterSpawn(
        stdin: Pipe?, stdout: Pipe?, stderr: Pipe?
    ) {
        #if !os(Windows)
        try? stdin?.fileHandleForReading.close()
        try? stdout?.fileHandleForWriting.close()
        try? stderr?.fileHandleForWriting.close()
        #endif
    }

    #if !os(Windows)
    /// How long the waiter keeps re-noticing a child that `waitid` will not report on while
    /// `waitpid` says it is still running. It outlasts the longest teardown grace deliberately: a
    /// timed-out run's SIGKILL lands well inside this window, so the loop ends by collecting the
    /// child rather than by giving up on it.
    private static let noticeRetryLimit = 200
    private static let noticeRetryInterval = 0.025

    private func startWaiter() {
        let thread = Thread { [self] in
            // Notice the exit without collecting it. `WNOWAIT` leaves the child a zombie, and a
            // zombie's pid is one the kernel will not hand out — which is what lets a teardown
            // still SIGKILL this process group a full grace after its leader is gone.
            var info = siginfo_t()
            // Set only on the paths that learn something: a status worth publishing, and whether
            // the pid has been handed back. A plain `waitid` success leaves both alone — the child
            // is a pinned zombie, and collecting it is the status read's job.
            var collectedStatus: Int32?
            var pidReleased = false
            for attempt in 0...Self.noticeRetryLimit {
                var noticed: Int32
                repeat {
                    noticed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
                } while noticed < 0 && errno == EINTR
                if noticed == 0 { break }

                // `waitid` failed without proving that the child was collected. Give `waitpid`
                // one non-blocking chance: a collection or ECHILD makes the pid safe to release.
                // A plain zero is the answer that must not be read as an exit — the child is
                // simply still running, and announcing a termination that has not happened would
                // hand the caller a status for a live process and park the next status read in a
                // blocking `waitpid`. Keep noticing instead.
                var rawStatus: Int32 = 0
                var collected: pid_t
                repeat {
                    collected = waitpid(pid, &rawStatus, WNOHANG)
                } while collected < 0 && errno == EINTR
                let waitErrno = collected < 0 ? errno : 0
                if collected == pid {
                    let signal = rawStatus & 0x7f
                    collectedStatus = signal == 0 ? (rawStatus >> 8) & 0xff : signal
                    pidReleased = true
                    break
                }
                if collected < 0 && waitErrno == ECHILD {
                    collectedStatus = -1
                    pidReleased = true
                    break
                }
                guard attempt < Self.noticeRetryLimit else {
                    // `waitid` is broken *and* the child has outlived every grace a caller is
                    // willing to wait out. Unwind rather than watch forever: `reaped` stays false,
                    // so a sweep still in flight SIGKILLs the group with its id still pinned.
                    collectedStatus = -1
                    break
                }
                Thread.sleep(forTimeInterval: Self.noticeRetryInterval)
            }
            statusLock.lock()
            exited = true
            if let collectedStatus {
                status = collectedStatus
                reaped = pidReleased
            }
            statusLock.unlock()
            onExit()
            termination.fire()
        }
        thread.name = "nucleic.gitrunner.waitpid"
        thread.start()
    }

    private static func launchPOSIX(_ process: Process) throws -> pid_t {
        guard let executable = process.executableURL?.path else {
            throw POSIXSpawnFailure("missing executable")
        }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        defer { posix_spawnattr_destroy(&attributes) }

        code = posix_spawnattr_setpgroup(&attributes, 0)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        code = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        guard code == 0 else { throw POSIXSpawnFailure(code) }

        if let cwd = process.currentDirectoryURL?.path {
            code = cwd.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
            guard code == 0 else { throw POSIXSpawnFailure(code) }
        }

        func addStdio(_ stream: Any?, target: Int32, input: Bool) throws {
            // Every launch wires all three streams explicitly (a pipe, an open file, or
            // `FileHandle.nullDevice`), so a missing one means a requested redirect never got its
            // stream. Skipping it would let the child inherit our stdio while the caller reads
            // empty output as if it were valid — fail the launch instead.
            guard let stream else {
                throw POSIXSpawnFailure("stdio for fd \(target) was requested but has no stream")
            }
            let descriptor: Int32
            if let pipe = stream as? Pipe {
                for fd in [pipe.fileHandleForReading.fileDescriptor,
                           pipe.fileHandleForWriting.fileDescriptor] {
                    let flags = fcntl(fd, F_GETFD)
                    if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
                }
                descriptor = input
                    ? pipe.fileHandleForReading.fileDescriptor
                    : pipe.fileHandleForWriting.fileDescriptor
            } else if let handle = stream as? FileHandle {
                descriptor = handle.fileDescriptor
            } else {
                throw POSIXSpawnFailure("unsupported stdio object")
            }
            // Foundation's POSIX `FileHandle.nullDevice` is a sentinel with fd -1; `Process`
            // recognizes it, but our direct spawn has to materialize the `/dev/null` action.
            if descriptor < 0, stream is FileHandle {
                let flags = input ? O_RDONLY : O_WRONLY
                let result = "/dev/null".withCString {
                    posix_spawn_file_actions_addopen(&actions, target, $0, flags, 0)
                }
                guard result == 0 else { throw POSIXSpawnFailure(result) }
                return
            }
            guard descriptor >= 0 else { throw POSIXSpawnFailure("closed stdio descriptor") }
            if descriptor != target {
                let result = posix_spawn_file_actions_adddup2(&actions, descriptor, target)
                guard result == 0 else { throw POSIXSpawnFailure(result) }
            }
        }
        try addStdio(process.standardInput, target: STDIN_FILENO, input: true)
        try addStdio(process.standardOutput, target: STDOUT_FILENO, input: false)
        try addStdio(process.standardError, target: STDERR_FILENO, input: false)

        let argv = try CStringVector([executable] + (process.arguments ?? []))
        let environment = process.environment ?? ProcessInfo.processInfo.environment
        let envp = try CStringVector(environment.sorted(by: { $0.key < $1.key }).map {
            "\($0.key)=\($0.value)"
        })
        var argvValues = argv.values
        var environmentValues = envp.values
        var pid: pid_t = 0
        code = posix_spawn(
            &pid, executable, &actions, &attributes, &argvValues, &environmentValues)
        guard code == 0, pid > 0 else { throw POSIXSpawnFailure(code == 0 ? EINVAL : code) }
        return pid
    }

    #endif
}

#if !os(Windows)
private final class CStringVector {
    let values: [UnsafeMutablePointer<CChar>?]

    init(_ strings: [String]) throws {
        var allocated: [UnsafeMutablePointer<CChar>?] = []
        allocated.reserveCapacity(strings.count + 1)
        for string in strings {
            guard let pointer = strdup(string) else {
                for case let pointer? in allocated { free(pointer) }
                throw POSIXSpawnFailure(ENOMEM)
            }
            allocated.append(pointer)
        }
        allocated.append(nil)
        values = allocated
    }

    deinit { for case let pointer? in values { free(pointer) } }
}

private struct POSIXSpawnFailure: LocalizedError {
    let errorDescription: String?
    init(_ code: Int32) { errorDescription = String(cString: strerror(code)) }
    init(_ message: String) { errorDescription = message }
}
#endif

/// Hands a configured `Process` (not `Sendable`) across to the spawn queue. Safe: the caller
/// finishes configuring before the hop, doesn't touch the process until the continuation resumes,
/// and every post-spawn read (pid, exit status) happens-after that resume.
private struct ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

/// Collects pipe chunks across `DispatchIO` callbacks. All access happens on the serial
/// `GitRunner.ioQueue`, which is what makes the unchecked `Sendable` sound.
private final class PipeAccumulator: @unchecked Sendable {
    private var data = Data()
    func append(_ chunk: DispatchData) { data.append(contentsOf: chunk) }
    func take() -> Data { data }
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
final class TerminationSignal: @unchecked Sendable {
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
