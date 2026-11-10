// Extraction shim: replaces Sources/NucleicCore/Git/GitRunner.swift for the standalone package.
import Foundation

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
    case timedOut(command: String, seconds: Double)
    case notAGitRepo(String)
    case baseResolutionFailed(ref: String, stderr: String)
    case dirtyTree(path: String)
    case worktreeExists(path: String)
}

/// Runs the git plumbing Hydrangea needs without Nucleic's host credential/process machinery.
public struct GitRunner: Sendable {
    public var executable: String

    /// The serial queue every pipe-create → fork/exec window runs on. Public so an embedding app's
    /// own git runner can spawn on this same queue: the serialization only closes the
    /// fd-inheritance race if it is process-wide.
    public static let spawnQueue = DispatchQueue(
        label: "hydrangea.gitrunner.spawn", qos: .utility)

    /// How a bare `git` is looked up: the embedder's chance to widen the search environment (the
    /// process environment overlaid with the call's own), e.g. with a GUI app's login-shell PATH,
    /// so SDK git runs the same binary as the app's. Nil — the default — searches it as given. Only
    /// the search is affected; the child's environment is left exactly as the caller composed it.
    public static var searchEnvironmentAugmenter:
        (@Sendable ([String: String]) -> [String: String])?
    {
        get { searchEnvironmentLock.withLock { installedSearchEnvironmentAugmenter } }
        set { searchEnvironmentLock.withLock { installedSearchEnvironmentAugmenter = newValue } }
    }
    private static let searchEnvironmentLock = NSLock()
    nonisolated(unsafe) private static var installedSearchEnvironmentAugmenter:
        (@Sendable ([String: String]) -> [String: String])?

    public init(executable: String = "git") {
        self.executable = executable
    }

    /// Point `process` at an executable. Foundation `Process` requires a concrete URL, so a
    /// bare `git` name is resolved from the environment's PATH.
    private func pointAtExecutable(
        _ process: Process, args: [String], cwd: String, env: [String: String]
    ) throws {
        var searchEnvironment = ProcessInfo.processInfo.environment
        for (key, value) in env { searchEnvironment[key] = value }
        if let augment = Self.searchEnvironmentAugmenter {
            searchEnvironment = augment(searchEnvironment)
        }

        let manager = FileManager.default
        let requested = executable as NSString
        var candidates: [URL] = []
        if requested.isAbsolutePath {
            candidates.append(URL(fileURLWithPath: executable))
        } else if executable.contains("/") || executable.contains("\\") {
            candidates.append(
                URL(fileURLWithPath: executable, relativeTo: URL(fileURLWithPath: cwd))
                    .standardizedFileURL)
        } else {
            #if os(Windows)
            let separator: Character = ";"
            let extensions = (searchEnvironment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD")
                .split(separator: ";", omittingEmptySubsequences: true)
                .map(String.init)
            let names = requested.pathExtension.isEmpty
                ? [executable] + extensions.map { executable + $0.lowercased() }
                    + extensions.map { executable + $0.uppercased() }
                : [executable]
            #else
            let separator: Character = ":"
            let names = [executable]
            #endif
            let base = URL(fileURLWithPath: cwd, isDirectory: true)
            for component in (searchEnvironment["PATH"] ?? "")
                .split(separator: separator, omittingEmptySubsequences: false)
            {
                let directory = component.isEmpty
                    ? base
                    : URL(fileURLWithPath: String(component), relativeTo: base)
                for name in names {
                    candidates.append(directory.appendingPathComponent(name).standardizedFileURL)
                }
            }
        }

        let target = candidates.first { candidate in
            #if os(Windows)
            return manager.fileExists(atPath: candidate.path)
            #else
            return manager.isExecutableFile(atPath: candidate.path)
            #endif
        }
        guard let target else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }
        process.executableURL = target
        process.arguments = args
    }

    public static let defaultTimeout: TimeInterval = 600

    /// How many `run` / `runRedirected` children this process keeps alive at once. Each live child
    /// holds ~3 descriptors (two pipes' parent ends plus the waiter's), so an unbounded fan-out —
    /// the lanes' serve tick, project-content capture and the snapshotter's root observation all
    /// start at launch — opened ~1,000 descriptors in the first producer pass. Callers beyond the
    /// limit wait in arrival order; the wait is not part of their `timeout`.
    ///
    /// A call takes a slot only if it is short: an explicit `timeout` above
    /// ``spawnSlotTimeoutCeiling`` (fetch/gc/pack-class work) or no deadline at all takes none, so
    /// a long operation can never pin the gate against the quick probes. ``defaultTimeout`` is
    /// the *unspecified* timeout, not a declaration of long work, so a call that left it alone is
    /// still bounded. `runStreamingInput` (a pack stream paced by its producer) never takes one.
    public static let maxConcurrentSpawns = 6

    /// Explicit timeouts above this (other than ``defaultTimeout``) declare long work and bypass
    /// the spawn gate.
    public static let spawnSlotTimeoutCeiling: TimeInterval = 120

    static let spawnGate = GitSpawnGate(
        limit: maxConcurrentSpawns, hostCap: { HydrangeaHostGitCap.shared })

    /// Whether a call with this `timeout` is bounded by ``spawnGate``.
    static func takesSpawnSlot(timeout: TimeInterval) -> Bool {
        guard timeout > 0 else { return false }
        return timeout <= spawnSlotTimeoutCeiling || timeout == defaultTimeout
    }

    /// Waits for a slot when `timeout` calls for one; the returned gate is the one to `release()`
    /// when the child has been reaped and its pipes drained, nil when no slot was taken.
    private static func acquireSpawnSlot(timeout: TimeInterval) async throws -> GitSpawnGate? {
        guard takesSpawnSlot(timeout: timeout) else { return nil }
        try await spawnGate.acquire()
        return spawnGate
    }

    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let slot = try await Self.acquireSpawnSlot(timeout: timeout)
        defer { slot?.release() }
        let process = Process()
        try pointAtExecutable(process, args: args, cwd: cwd, env: env)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (outPipe, errPipe, child) = try await Self.spawn(process)
        } catch {
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        let outTask = Task { await Self.readToEnd(outPipe.fileHandleForReading) }
        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading) }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                child.terminateGroup(afterGrace: Self.killGraceNanos)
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
            child.terminateGroup(afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        if killed.isSet {
            _ = await Self.awaitData(outTask, forAtMost: 2)
            _ = await Self.awaitData(errTask, forAtMost: 2)
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    private static let killGraceNanos: UInt64 = 3_000_000_000

    /// The same grace, but for a *cancelled* call — the streaming path takes it too. A timeout's
    /// three seconds are spent on a call that is already over its budget and whose caller is
    /// waiting on nothing in particular; a cancel is the opposite — the caller is parked on this
    /// unwind and measures it. A child that ignores SIGTERM must therefore not hold the return for
    /// seconds: this is long enough for a well-behaved child to run its handler and exit, short
    /// enough that the unwind stays prompt.
    private static let cancellationKillGraceNanos: UInt64 = 250_000_000

    /// A killed tree normally closes every output pipe. Bound the exceptional survivor case too:
    /// timeout/cancellation must never exchange one wedged process for a wedged drain task.
    private static func awaitData(
        _ task: Task<Data, Never>, forAtMost seconds: TimeInterval
    ) async -> Data? {
        let gate = GitTimeoutResumeGate()
        return await withCheckedContinuation { continuation in
            let sleeper = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: nil) }
            }
            Task {
                let data = await task.value
                if gate.claim() {
                    sleeper.cancel()
                    continuation.resume(returning: data)
                }
            }
        }
    }

    /// Runs a command with stdin and/or stdout redirected to files for git's binary plumbing.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        let slot = try await Self.acquireSpawnSlot(timeout: timeout)
        defer { slot?.release() }
        let process = Process()
        try pointAtExecutable(process, args: args, cwd: cwd, env: env)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            if let stdinFile {
                let handle = try FileHandle(forReadingFrom: stdinFile)
                inHandle = handle
                process.standardInput = handle
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            if let stdoutFile {
                FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
                let handle = try FileHandle(forWritingTo: stdoutFile)
                outHandle = handle
                process.standardOutput = handle
            } else {
                process.standardOutput = FileHandle.nullDevice
            }
            (errPipe, child) = try await Self.spawnRedirected(process)
        } catch {
            try? inHandle?.close()
            try? outHandle?.close()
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
                child.terminateGroup(afterGrace: Self.killGraceNanos)
            }
            : nil
        var err = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            err = await errTask.value
        } onCancel: {
            killed.set()
            child.terminateGroup(afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        if killed.isSet {
            _ = await Self.awaitData(errTask, forAtMost: 2)
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }
        return GitCommandResult(
            status: child.terminationStatus,
            stdout: "",
            stderr: String(decoding: err, as: UTF8.self))
    }

    private static func spawnRedirected(
        _ process: Process
    ) async throws -> (err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let errPipe = Pipe()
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
    /// an early child exit — the writer closes the descriptor as it unwinds *and* the child is
    /// terminated with the same SIGTERM → grace → SIGKILL discipline `run` uses, so a truncated
    /// stream is never presented to the child as a whole one.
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
        let process = Process()
        try pointAtExecutable(process, args: args, cwd: cwd, env: env)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in env { environment[key] = value }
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

        // Three pipes, created and inherited on the serial spawn queue. `spawn(_:)` itself can't
        // be reused: it nails stdin to /dev/null, which is precisely the descriptor this keeps.
        let inPipe: Pipe
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            let processBox = ProcessBox(process)
            (inPipe, outPipe, errPipe, child) = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    (Pipe, Pipe, Pipe, GitSpawnedProcess), Error
                >) in
                Self.spawnQueue.async {
                    let stdinPipe = Pipe()
                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    processBox.process.standardInput = stdinPipe
                    processBox.process.standardOutput = stdoutPipe
                    processBox.process.standardError = stderrPipe
                    do {
                        let child = try GitSpawnedProcess.launch(processBox.process) {
                            idle.noteChildExited()
                        }
                        GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                            stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
                        continuation.resume(
                            returning: (stdinPipe, stdoutPipe, stderrPipe, child))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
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
            child.terminateGroup(
                afterGrace: reason is CancellationError
                    ? Self.cancellationKillGraceNanos : Self.streamingKillGraceNanos)
        }

        // The bound covers production as well as the child: a producer parked on a child that
        // stopped reading is exactly the hang this exists to catch. It is a *stall* detector,
        // though — `idle` is re-armed by every chunk the child swallows — so a long, healthy
        // transfer is never mistaken for one. Aborting the pump terminates the child, which is
        // what makes a blocked write return.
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

        await Self.finishStreamingProcess(
            child.termination, killed: killed, pump: pump)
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
            child.terminateGroup(afterGrace: Self.streamingKillGraceNanos)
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

    /// How long a terminated streaming child gets to exit cleanly before the SIGKILL follow-up.
    private static let streamingKillGraceNanos: UInt64 = 3_000_000_000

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

    /// Drain `handle` to EOF on a **dedicated thread**, or until `abort` fires. Never
    /// `DispatchIO`: a channel whose descriptor is torn down while a read is in flight has crashed
    /// the process on Linux (SIGSEGV inside libdispatch's IO machinery), and that teardown is the
    /// ordinary path here — a cancelled or timed-out stream always kills the child out from under
    /// these reads.
    ///
    /// This shim's ``readToEnd(_:)`` is already thread-based but would outlive the child: an
    /// orphaned grandchild holding the pipe's write end keeps it from ever reaching EOF. Polling
    /// the abort signal alongside the descriptor is what bounds that.
    private static func drainStreamingOutput(
        _ handle: FileHandle, abort: StreamingAbortSignal
    ) async -> Data {
        #if os(Windows)
        return await readToEnd(handle)
        #else
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            let box = HandleBox(handle)
            let thread = Thread {
                // Partial data on early exit is the honest answer, matching `readToEnd`.
                let data = Self.readToEndOrAbort(box.handle.fileDescriptor, abort: abort)
                try? box.handle.close()
                continuation.resume(returning: data)
            }
            thread.name = "nucleic.gitrunner.stream-drain"
            thread.start()
        }
        #endif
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
    /// Cancellation here aborts the pump rather than terminating inline: the pump's teardown *is*
    /// the child termination, and routing through it also unwinds a writer parked in `write(2)`.
    private static func finishStreamingProcess(
        _ termination: TerminationSignal, killed: KilledFlag, pump: StreamingInputPump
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
            thread.name = "hydrangea.gitrunner.stream-stdin"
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
            // the whole process down with it. Blocking the signal on *this* thread leaves the
            // process-wide disposition untouched, and a thread-directed SIGPIPE left pending is
            // discarded when the thread exits below.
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

    private static func spawn(
        _ process: Process
    ) async throws -> (out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let outPipe = Pipe()
                let errPipe = Pipe()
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

    private static func readToEnd(_ handle: FileHandle) async -> Data {
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
            }
            thread.name = "hydrangea.gitrunner.drain"
            thread.start()
        }
    }
}

private final class GitSpawnedProcess: @unchecked Sendable {
    let termination: TerminationSignal
    private let onExit: @Sendable () -> Void

    #if os(Windows)
    private let process: Process
    var pid: pid_t { process.processIdentifier }
    var terminationStatus: Int32 { process.terminationStatus }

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
    /// which is what makes a post-grace `kill(-pid, SIGKILL)` provably ours to send. The zombie is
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

    func signalGroup(_ signal: Int32) {
        #if os(Windows)
        if process.isRunning { process.terminate() }
        #else
        guard pid > 0 else { return }
        while kill(-pid, signal) != 0 {
            if errno == EINTR { continue }
            return
        }
        #endif
    }

    /// SIGTERM the group now, then SIGKILL whatever is still standing once `graceNanos` has passed.
    ///
    /// The second signal is the delicate one: it goes out seconds after the first, and by then the
    /// leader has usually exited — a shell that backgrounds a straggler and returns is the common
    /// case, not the exotic one. A pid whose process has been *reaped* is the kernel's to reissue,
    /// and with it the group id named after it, so a post-grace `kill(-pid, SIGKILL)` aimed at a
    /// remembered number can land on a stranger. The fix is to keep the number: the child is left
    /// a zombie until this run is finished with it, the kernel will not hand a zombie's pid out,
    /// and the group being swept is therefore still provably ours.
    func terminateGroup(afterGrace graceNanos: UInt64) {
        signalGroup(SIGTERM)
        Task.detached { [self] in
            try? await Task.sleep(nanoseconds: graceNanos)
            signalGroupIfUnreaped(SIGKILL)
        }
    }

    /// `signalGroup`, but only while the reap is still pending. The lock spans the signal rather
    /// than just the check, so nothing can collect the leader — and nothing can recycle its id —
    /// between the two.
    private func signalGroupIfUnreaped(_ signal: Int32) {
        #if os(Windows)
        if process.isRunning { process.terminate() }
        #else
        statusLock.lock()
        defer { statusLock.unlock() }
        guard !reaped else { return }
        signalGroup(signal)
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
        thread.name = "hydrangea.gitrunner.waitpid"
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
            guard let stream else { return }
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

private struct HandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

private struct ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

/// Claims exactly one continuation resume when a killed process's pipe drain races its fallback
/// bound. The losing task is harmlessly left to finish after its inherited descriptor closes.
private final class GitTimeoutResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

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

private final class TerminationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        _ = fireIfNeeded()
    }

    @discardableResult
    func fireIfNeeded() -> Bool {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return false
        }
        fired = true
        let saved = continuation
        continuation = nil
        lock.unlock()
        saved?.resume()
        return true
    }

    var hasFired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }

    func wait() async {
        await withCheckedContinuation { (newContinuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                newContinuation.resume()
            } else {
                continuation = newContinuation
                lock.unlock()
            }
        }
    }
}

/// A FIFO, cancellation-aware counting semaphore: at most `limit` holders at once, waiters served
/// in arrival order. A freed slot is handed straight to the head waiter rather than returned to
/// the pool, so a newcomer can never overtake a queued caller. A cancelled waiter leaves the
/// queue and throws `CancellationError` without ever holding a slot.
final class GitSpawnGate: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private let limit: Int
    private var available: Int
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0

    /// The host-wide cap consulted after the in-process slot is taken (node tenancy T0); nil
    /// keeps the in-process gate alone. Read per acquisition, so a host can install it late.
    private let hostCap: @Sendable () -> HydrangeaHostGitCap?
    /// Host slots taken by current holders, with the cap each came from. Any holder's release
    /// gives one back: host slots are interchangeable, and a holder that fell back to the
    /// in-process gate holds none, so the count can only run short of the holders, never over.
    private var hostSlots: [(cap: HydrangeaHostGitCap, slot: HydrangeaHostGitCap.Slot)] = []
    /// Where a slow or fallen-back host-cap wait is reported (at most one line per 10 s).
    private let hostCapNotices: GitHostCapWaitNotices

    init(
        limit: Int, hostCap: @escaping @Sendable () -> HydrangeaHostGitCap? = { nil },
        hostCapNotices: GitHostCapWaitNotices = .shared
    ) {
        precondition(limit > 0, "a spawn gate needs at least one slot")
        self.limit = limit
        self.available = limit
        self.hostCap = hostCap
        self.hostCapNotices = hostCapNotices
    }

    /// Host slots held through this gate right now (for tests and diagnostics).
    var hostSlotsHeld: Int {
        lock.lock()
        defer { lock.unlock() }
        return hostSlots.count
    }

    /// The in-process slot first (FIFO), then a host slot when a cap is installed. A host wait
    /// that is cancelled gives the in-process slot back; one that times out or finds the cap
    /// unusable proceeds on the in-process slot alone.
    func acquire() async throws {
        try await acquireLocal()
        guard let cap = hostCap() else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let slot: HydrangeaHostGitCap.Slot?
        do {
            slot = try await cap.acquire()
        } catch {
            releaseLocal()
            throw error
        }
        if let slot { recordHostSlot(cap, slot) }
        let waited = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
        hostCapNotices.note(
            waitedMilliseconds: waited, held: cap.heldCount, limit: cap.limit,
            fellBack: slot == nil)
    }

    func release() {
        if let held = takeHostSlot() { held.cap.release(held.slot) }
        releaseLocal()
    }

    private func recordHostSlot(_ cap: HydrangeaHostGitCap, _ slot: HydrangeaHostGitCap.Slot) {
        lock.lock()
        hostSlots.append((cap, slot))
        lock.unlock()
    }

    private func takeHostSlot() -> (cap: HydrangeaHostGitCap, slot: HydrangeaHostGitCap.Slot)? {
        lock.lock()
        defer { lock.unlock() }
        return hostSlots.popLast()
    }

    /// Holders right now (for tests and diagnostics).
    var inUse: Int {
        lock.lock()
        defer { lock.unlock() }
        return limit - available
    }

    var waiting: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// Split out of `acquire()` because `NSLock` is unavailable from an async body.
    private func takeFastPath() -> (took: Bool, id: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        guard available > 0, waiters.isEmpty else { return (false, nextID) }
        available -= 1
        return (true, nextID)
    }

    private func acquireLocal() async throws {
        let (took, id) = takeFastPath()
        if took { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                // Cancellation is flagged before its handler runs, and the handler takes this lock:
                // either we see the flag here, or the handler sees the waiter we append below.
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if available > 0, waiters.isEmpty {  // a release landed while we were suspending
                    available -= 1
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let index = waiters.firstIndex { $0.id == id }
            let waiter = index.map { waiters.remove(at: $0) }
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseLocal() {
        lock.lock()
        if waiters.isEmpty {
            available = min(available + 1, limit)
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        lock.unlock()
        next.continuation.resume()
    }

    /// Runs `body` holding a slot, releasing it however `body` leaves.
    func withSlot<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}

/// The host git cap made observable: a wait of ``thresholdMilliseconds`` or more for a host slot,
/// or a fallback to the in-process gate (cap full past its bound, or unusable), is reported as
/// `git host cap: waited <n> ms (slots <held>/<limit>)` — with ` fallback=in-process` when no host
/// slot was taken — at most once per ``interval``; the waits in between are counted into the next
/// line as ` (+<k> more since the last line, max <m> ms)`. `held` is this process's host slots
/// after the wait. Silent until a sink is installed (`GitRunner.setHostCapNoticeSink`).
final class GitHostCapWaitNotices: @unchecked Sendable {
    typealias Sink = @Sendable (String) -> Void

    static let shared = GitHostCapWaitNotices()
    static let thresholdMilliseconds = 100
    static let interval: TimeInterval = 10

    private let lock = NSLock()
    private var sink: Sink?
    private var lastLineAt: Date?
    private var suppressed = 0
    private var suppressedMax = 0

    init(sink: Sink? = nil) {
        self.sink = sink
    }

    func setSink(_ sink: Sink?) {
        lock.lock()
        self.sink = sink
        lock.unlock()
    }

    /// The line to emit for one wait, or nil (fast, or inside the interval: then counted).
    func record(
        waitedMilliseconds: Int, held: Int, limit: Int, fellBack: Bool, now: Date = Date()
    ) -> String? {
        guard waitedMilliseconds >= Self.thresholdMilliseconds || fellBack else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let lastLineAt, now.timeIntervalSince(lastLineAt) < Self.interval {
            suppressed += 1
            suppressedMax = max(suppressedMax, waitedMilliseconds)
            return nil
        }
        var line = "git host cap: waited \(waitedMilliseconds) ms (slots \(held)/\(limit))"
        if fellBack { line += " fallback=in-process" }
        if suppressed > 0 {
            line += " (+\(suppressed) more since the last line, max \(suppressedMax) ms)"
        }
        lastLineAt = now
        suppressed = 0
        suppressedMax = 0
        return line
    }

    /// Records one wait and hands its line, if any, to the sink.
    func note(waitedMilliseconds: Int, held: Int, limit: Int, fellBack: Bool) {
        guard let line = record(
            waitedMilliseconds: waitedMilliseconds, held: held, limit: limit, fellBack: fellBack)
        else { return }
        lock.lock()
        let sink = self.sink
        lock.unlock()
        sink?(line)
    }
}

extension GitRunner {
    /// Where `git host cap: waited …` lines go (``GitHostCapWaitNotices``); nil silences them. The
    /// app installs its `Logger` beside the cap opt-in.
    public static func setHostCapNoticeSink(_ sink: (@Sendable (String) -> Void)?) {
        GitHostCapWaitNotices.shared.setSink(sink)
    }
}
