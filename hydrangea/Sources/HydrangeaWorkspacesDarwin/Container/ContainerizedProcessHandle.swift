#if os(macOS)
import Foundation
import Containerization
import HydrangeaWorkspaces
import class HydrangeaRuntime.ActivityClock
import class HydrangeaRuntime.LineSplitter

/// Bridges a containerization-framework `LinuxProcess` (a process running inside the guest VM,
/// with stdio carried over vsock) onto the existing ``ProcessHandle`` contract — the same
/// protocol a host-spawned ``ChildProcess`` satisfies. Because both conform to ``ProcessHandle``,
/// every agent backend drives an in-container agent with the *exact*
/// same code path it uses for a host spawn: `writeLine` the NDJSON prompt, iterate `stdoutLines`,
/// `wait()` for the exit code, `sendSignal` to interrupt.
///
/// The framework's stdio model is: you attach a ``Writer`` for stdout/stderr and a ``ReaderStream``
/// for stdin on the `LinuxProcessConfiguration` *before* the process starts (there is no
/// re-attaching afterward). ``StreamWriter``/``StreamReader`` below are those attachments; this
/// handle is byte-native (C5 §8.19): the guest's chunks and the bytes written to its stdin pass
/// through unchanged, and the line port is an adapter over them that frames lines identically to
/// the host path (newline-delimited, a CR before the newline trimmed).
public final class ContainerizedProcessHandle: ProcessHandle, @unchecked Sendable {
    public let stdoutBytes: AsyncThrowingStream<Data, Error>
    public let stderrBytes: AsyncThrowingStream<Data, Error>
    private let stdoutView: ProcessLineAdapter
    private let stderrView: ProcessLineAdapter

    public var stdoutLines: AsyncThrowingStream<Data, Error> { stdoutView.lines }
    public var stderrLines: AsyncThrowingStream<Data, Error> { stderrView.lines }
    public var hasByteStreams: Bool { true }

    private let process: LinuxProcess
    private let stdin: StreamReader
    private let stdoutWriter: StreamWriter
    private let stderrWriter: StreamWriter
    private let exitTask: Task<Int32, Never>

    /// The guest process id. Best-effort: the framework exposes it once started.
    public var processID: Int32 { Int32(process.pid) }

    /// Most recent stdout/stderr chunk across both writers (the guest's sign of life). The guest pid
    /// isn't a host pid, so ``supportsHostCPUSampling`` stays `false` and the stall monitor relies on
    /// this output-idle signal alone.
    public var lastActivityNanos: UInt64 {
        max(stdoutWriter.activityNanos, stderrWriter.activityNanos)
    }

    /// Install the per-turn observer used by the shared-container liveness lease. Unlike the
    /// line streams, this fires for every raw stdout/stderr chunk, including partial lines which
    /// never reach a decoder. If output raced attachment, each writer immediately republishes its
    /// most recent real chunk so the turn's activity record does not acquire an artificial gap.
    public func setRawActivityObserver(_ observer: (@Sendable (UInt64) -> Void)?) {
        stdoutWriter.setActivityObserver(observer)
        stderrWriter.setActivityObserver(observer)
    }

    /// Built by ``ContainerizationWorkspaceEngine/exec(name:workdir:env:argv:uid:gid:)`` *after* `process.start()`,
    /// handing in the same stdin reader, stdout/stderr byte streams (the ``StreamWriter``s'
    /// `.bytes` framing), and the writers that were attached to the process configuration. Spins up
    /// the exit waiter immediately so `wait()` is cheap to await repeatedly.
    ///
    /// `stopWatch` is the VM generation's (``ContainerVMStopWatch``). When the wait fails because
    /// that VM stopped on its own, the handle writes one stderr line saying so (a tool that drains
    /// stderr, like a scratch-container exec, shows it), then holds the exit for up to
    /// `settleTimeout` while the container manager tells the attached run. The run then settles on
    /// the manager's retryable message instead of reporting a bare `-1`.
    init(
        process: LinuxProcess,
        stdin: StreamReader,
        stdoutWriter: StreamWriter,
        stderrWriter: StreamWriter,
        stdoutBytes: AsyncThrowingStream<Data, Error>,
        stderrBytes: AsyncThrowingStream<Data, Error>,
        stopWatch: ContainerVMStopWatch? = nil,
        settleTimeout: Duration = .seconds(5)
    ) {
        self.process = process
        self.stdin = stdin
        self.stdoutWriter = stdoutWriter
        self.stderrWriter = stderrWriter
        self.stdoutBytes = stdoutBytes
        self.stderrBytes = stderrBytes
        stdoutView = ProcessLineAdapter(stdoutBytes, trimsCarriageReturn: true)
        stderrView = ProcessLineAdapter(stderrBytes, trimsCarriageReturn: true)
        // `LinuxProcess.wait()` resolves once the guest process exits; cache the code so the backend
        // can await it repeatedly (decode loop, then shutdown). Crucially, the framework does NOT
        // call `Writer.close()` at guest-stdout EOF — but `wait()` returns only AFTER stdio fully
        // drains (its `waitIoComplete`), so closing the writers here flushes any trailing partial
        // line and FINISHES the line streams. Without this the backend's `for await stdoutLines`
        // loop would never end (it relies on EOF, exactly like the host `ChildProcess` path).
        self.exitTask = Task {
            let status: ExitStatus?
            do {
                status = try await process.wait()
            } catch {
                status = nil
                if let stopWatch,
                    await stopWatch.probeStopped(
                        deadline: ContainerizationWorkspaceEngine.vmStateProbeDeadline)
                {
                    stderrWriter.appendNotice(
                        "The container's VM stopped unexpectedly ("
                            + (stopWatch.stopReason ?? "the VM stopped")
                            + "), interrupting every process in it. Run it again; the container is "
                            + "recreated on the next start.")
                    await stopWatch.latch.waitSettled(timeout: settleTimeout)
                }
            }
            try? stdoutWriter.close()
            try? stderrWriter.close()
            // Release the guest exec and its per-exec agent connection now that the process has exited
            // and its stdio has drained. `exec()` dials a DEDICATED vsock/gRPC connection to vminitd
            // per exec (its own `runConnections()` task on the shared event loop); nothing else ever
            // calls `delete()`, so without this every turn in the long-lived shared control container
            // leaks that connection + task + the guest-side exec record — accumulating until the VM is
            // torn down (app quit) and, over a session's worth of turns, degrading the whole box's I/O.
            // Detached so a wedged teardown can't delay `wait()`; `LinuxProcess.delete()` is idempotent
            // (guarded by its `deletionTask`), so the `forceCloseStreams` path may also trigger it.
            Task.detached { [process] in try? await process.delete() }
            return status?.exitCode ?? -1
        }
    }

    /// Frame and forward one NDJSON line to the guest's stdin (newline appended to match
    /// ``ChildProcess/writeLine(_:)``). The agent reads `--input-format stream-json` off stdin.
    public func writeLine(_ data: Data) throws {
        stdin.send(data)
    }

    /// Forward raw bytes to the guest's stdin exactly as given (no newline added).
    public func writeBytes(_ data: Data) throws {
        stdin.write(data)
    }

    /// Signal guest-stdin EOF — the agent's single-shot run ends its input phase. Mirrors closing
    /// the host stdin pipe.
    public func closeStdin() {
        stdin.finish()
    }

    /// Deliver a POSIX signal to the guest process (SIGINT for Stop, SIGTERM/SIGKILL on shutdown).
    /// The framework's `kill` is async/throws; fire-and-forget from this synchronous contract method.
    ///
    /// Signals the agent's whole process GROUP first (it's a `setsid` session leader, so the group
    /// is the agent plus every child it forked — model/turn subprocesses, tool shells), then the
    /// leader directly as a fallback. Leader-only delivery let forked children survive a Stop and
    /// keep running in the long-lived shared container; the group signal reaps them too.
    public func sendSignal(_ sig: Int32) {
        let process = self.process
        Task {
            try? await process.killProcessGroup(Signal(rawValue: sig))
            try? await process.kill(Signal(rawValue: sig))
        }
    }

    /// The guest process's exit code (or -1 if the wait failed). Drives the backend's
    /// exit-handling / OOM-diagnosis path exactly as a host exit status does.
    public func wait() async -> Int32 {
        await exitTask.value
    }

    /// Finish the stdout/stderr line streams NOW, without waiting for the guest's wait RPC.
    ///
    /// Normally the streams finish when `exitTask`'s `process.wait()` resolves and closes the writers.
    /// But that wait rides the same guest⇄host vsock agent channel as the stdio relay, so if that
    /// channel stalls (the bug behind "no output"), `wait()` can hang and the writers never close —
    /// leaving the backend's `for await stdoutLines` decode loop stuck forever, so a Stop kills the
    /// process yet the session never settles. Calling this right after a force-kill closes the writers
    /// host-side, ending the decode loop so the run always settles. Idempotent: the writers' `close()`
    /// finishes each `AsyncThrowingStream` once, and any later guest write is yielded into an
    /// already-finished stream (a no-op).
    public func forceCloseStreams() {
        try? stdoutWriter.close()
        try? stderrWriter.close()
        // On the force-kill / stall path `exitTask`'s `process.wait()` may be blocked on a wedged
        // agent channel, so it never reaches the exit-time `delete()` below. Trigger the (idempotent)
        // release here too, so the per-exec connection + guest exec record are reclaimed even when the
        // run is torn down without a clean exit. Detached: on a wedged channel `delete()` may hang.
        Task.detached { [process] in try? await process.delete() }
    }
}

/// Lease stdin flow control (stage 1): the grantor's writer awaits each element until the
/// framework's relay has written it into the guest, and fails once the process ended.
extension ContainerizedProcessHandle: ProcessStdinPacing {
    package var pacesStdin: Bool { true }

    package func writeStdinPaced(_ data: Data) async throws {
        let exit = exitTask
        try await stdin.writePaced(data, exit: { _ = await exit.value })
    }
}

/// stdout/stderr sink handed to a `LinuxProcessConfiguration`. The framework calls `write(_:)` with
/// each raw byte chunk the guest process emits. In `.lines` framing (the default) we run it through
/// the shared ``LineSplitter`` so the stream carries one newline-stripped line per element —
/// byte-for-byte the same framing as the host ``ChildProcess`` line stream. In `.bytes` framing
/// (the engine's, for ``ContainerizedProcessHandle``'s byte port) the chunks pass through
/// unchanged. `close()` (guest stream EOF) drains a trailing partial line (`.lines`) and finishes
/// the async stream.
final class StreamWriter: Containerization.Writer, @unchecked Sendable {
    enum Framing: Sendable { case lines, bytes }

    private let framing: Framing
    private let splitter = LineSplitter()
    /// `.bytes` only: whether the last byte written was a newline, so a host notice starts a line.
    private var atLineStart = true
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let activity = ActivityClock()
    private let observerLock = NSLock()
    private var activityObserver: (@Sendable (UInt64) -> Void)?
    private var lastPublishedActivityNanos: UInt64?
    /// Monotonic uptime-nanos of the last guest chunk, read by ``ContainerizedProcessHandle`` for
    /// stall detection.
    var activityNanos: UInt64 { activity.lastNanos }

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation, framing: Framing = .lines) {
        self.continuation = continuation
        self.framing = framing
    }

    func write(_ data: Data) throws {
        activity.bump()
        let now = activity.lastNanos
        observerLock.lock()
        lastPublishedActivityNanos = now
        let observer = activityObserver
        if framing == .bytes, let last = data.last { atLineStart = last == 0x0A }
        observerLock.unlock()
        observer?(now)
        switch framing {
        case .lines: for line in splitter.push(data) { continuation.yield(line) }
        case .bytes: if !data.isEmpty { continuation.yield(data) }
        }
    }

    func setActivityObserver(_ observer: (@Sendable (UInt64) -> Void)?) {
        observerLock.lock()
        activityObserver = observer
        let last = lastPublishedActivityNanos
        observerLock.unlock()
        if let observer, let last { observer(last) }
    }

    func close() throws {
        if framing == .lines, let rest = splitter.drain() { continuation.yield(rest) }
        continuation.finish()
    }

    /// Emit one host-authored line after whatever the guest wrote (its partial last line first, so
    /// the two never merge). For notices about the process's fate that only the host knows.
    func appendNotice(_ text: String) {
        switch framing {
        case .lines:
            if let rest = splitter.drain() { continuation.yield(rest) }
            continuation.yield(Data(text.utf8))
        case .bytes:
            // A newline ends the guest's unterminated tail first, then the notice is a line of its own.
            let midLine = observerLock.withLock { () -> Bool in
                defer { atLineStart = true }
                return !atLineStart
            }
            continuation.yield(Data(((midLine ? "\n" : "") + text + "\n").utf8))
        }
    }
}

/// stdin source handed to a `LinuxProcessConfiguration`. The framework iterates `stream()` and
/// forwards each `Data` chunk to the guest process's stdin. ``send(_:)`` appends a newline so each
/// call writes exactly one NDJSON line (matching ``ChildProcess/writeLine(_:)``); ``finish()`` ends
/// the stream, which the framework translates into guest-stdin EOF. ``writePaced(_:exit:)`` returns
/// once the framework's relay has written the bytes into the guest (lease stdin flow control,
/// stage 1; see `PacedStdinStream`).
final class StreamReader: Containerization.ReaderStream, @unchecked Sendable {
    private let paced = PacedStdinStream()
    private let backing: AsyncStream<Data>

    init() {
        backing = paced.stream()
    }

    func stream() -> AsyncStream<Data> { backing }

    func send(_ data: Data) {
        var framed = data
        framed.append(0x0A)
        paced.yield(framed)
    }

    /// Raw bytes, as given (the byte port's stdin).
    func write(_ data: Data) {
        if !data.isEmpty { paced.yield(data) }
    }

    /// Raw bytes, returning once the relay wrote them into the guest; throws once stdin is
    /// finished or the process ended (`exit` returned).
    func writePaced(_ data: Data, exit: @escaping @Sendable () async -> Void) async throws {
        paced.endWhen(exit)
        try await paced.writePaced(data)
    }

    /// Elements queued and not yet taken by the relay (tests).
    var queuedCount: Int { paced.queuedCount }

    func finish() {
        paced.finish()
    }
}
#endif
