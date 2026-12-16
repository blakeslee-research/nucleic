#if os(Linux)
import Containerization
import Foundation
import HydrangeaWorkspaces

/// A vendored `LinuxProcess` (a guest exec with stdio over vsock) as the SDK's ``ProcessHandle``:
/// the same contract a host child satisfies. Byte-native: the guest's stdout/stderr chunks and the
/// bytes written to its stdin pass through unchanged (C5 §8.19), and the line port is an adapter
/// over them. The SDK twin of the Darwin engine's `ContainerizedProcessHandle` (which stays in the
/// app until that engine moves into the SDK; the two then share this one).
final class MicroVMProcessHandle: ProcessHandle, @unchecked Sendable {
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    let stderrBytes: AsyncThrowingStream<Data, Error>
    private let stdoutView: ProcessLineAdapter
    private let stderrView: ProcessLineAdapter
    private let process: LinuxProcess
    private let stdin: MicroVMStdin
    private let stdoutWriter: MicroVMOutputWriter
    private let stderrWriter: MicroVMOutputWriter
    private let exitTask: Task<Int32, Never>

    var stdoutLines: AsyncThrowingStream<Data, Error> { stdoutView.lines }
    var stderrLines: AsyncThrowingStream<Data, Error> { stderrView.lines }
    var hasByteStreams: Bool { true }

    /// The guest pid, not a host one.
    var processID: Int32 { Int32(process.pid) }

    var lastActivityNanos: UInt64 { max(stdoutWriter.activityNanos, stderrWriter.activityNanos) }

    init(
        process: LinuxProcess, stdin: MicroVMStdin, stdoutWriter: MicroVMOutputWriter,
        stderrWriter: MicroVMOutputWriter, stdoutBytes: AsyncThrowingStream<Data, Error>,
        stderrBytes: AsyncThrowingStream<Data, Error>
    ) {
        self.process = process
        self.stdin = stdin
        self.stdoutWriter = stdoutWriter
        self.stderrWriter = stderrWriter
        self.stdoutBytes = stdoutBytes
        self.stderrBytes = stderrBytes
        stdoutView = ProcessLineAdapter(stdoutBytes)
        stderrView = ProcessLineAdapter(stderrBytes)
        // `wait()` returns once the guest process exited and its stdio drained; the writers are
        // closed then (the framework never closes them at EOF) and the guest exec record released.
        self.exitTask = Task {
            let status = try? await process.wait()
            try? stdoutWriter.close()
            try? stderrWriter.close()
            Task.detached { [process] in try? await process.delete() }
            return status?.exitCode ?? -1
        }
    }

    func writeLine(_ data: Data) throws { stdin.send(data) }

    func writeBytes(_ data: Data) throws { stdin.write(data) }

    func closeStdin() { stdin.finish() }

    /// The whole process group first (the agent is a session leader), then the leader.
    func sendSignal(_ sig: Int32) {
        let process = self.process
        Task {
            try? await process.killProcessGroup(Signal(rawValue: sig))
            try? await process.kill(Signal(rawValue: sig))
        }
    }

    func wait() async -> Int32 { await exitTask.value }

    func forceCloseStreams() {
        try? stdoutWriter.close()
        try? stderrWriter.close()
        Task.detached { [process] in try? await process.delete() }
    }
}

/// Lease stdin flow control (stage 1): the grantor's writer awaits each element until the
/// framework's relay has written it into the guest, and fails once the process ended.
extension MicroVMProcessHandle: ProcessStdinPacing {
    var pacesStdin: Bool { true }

    func writeStdinPaced(_ data: Data) async throws {
        let exit = exitTask
        try await stdin.writePaced(data, exit: { _ = await exit.value })
    }
}

/// A stdout/stderr sink: the guest's raw chunks in, the same chunks out with no framing, for the
/// byte port. Closing ends the stream.
final class MicroVMOutputWriter: Containerization.Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var lastNanos = DispatchTime.now().uptimeNanoseconds
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    var activityNanos: UInt64 { lock.withLock { lastNanos } }

    func write(_ data: Data) throws {
        lock.withLock { lastNanos = DispatchTime.now().uptimeNanoseconds }
        if !data.isEmpty { continuation.yield(data) }
    }

    func close() throws {
        let first = lock.withLock { () -> Bool in
            defer { finished = true }
            return !finished
        }
        if first { continuation.finish() }
    }
}

/// The stdin source: each `send` is one newline-terminated line, each `write` is raw bytes; `finish`
/// is EOF. `writePaced` returns once the framework's relay has written the bytes into the guest
/// (lease stdin flow control, stage 1; see `PacedStdinStream`).
final class MicroVMStdin: Containerization.ReaderStream, @unchecked Sendable {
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

    /// Raw bytes, as given.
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

    func finish() { paced.finish() }
}
#endif
