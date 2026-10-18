#if os(Linux)
import Containerization
import Foundation
import HydrangeaWorkspaces

/// A vendored `LinuxProcess` (a guest exec with stdio over vsock) as the SDK's ``ProcessHandle``:
/// the same contract a host child satisfies, with the same line framing. The SDK twin of the Darwin
/// engine's `ContainerizedProcessHandle` (which stays in the app until that engine moves into the
/// SDK; the two then share this one).
final class MicroVMProcessHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let process: LinuxProcess
    private let stdin: MicroVMStdin
    private let stdoutWriter: MicroVMLineWriter
    private let stderrWriter: MicroVMLineWriter
    private let exitTask: Task<Int32, Never>

    /// The guest pid, not a host one.
    var processID: Int32 { Int32(process.pid) }

    var lastActivityNanos: UInt64 { max(stdoutWriter.activityNanos, stderrWriter.activityNanos) }

    init(
        process: LinuxProcess, stdin: MicroVMStdin, stdoutWriter: MicroVMLineWriter,
        stderrWriter: MicroVMLineWriter, stdoutLines: AsyncThrowingStream<Data, Error>,
        stderrLines: AsyncThrowingStream<Data, Error>
    ) {
        self.process = process
        self.stdin = stdin
        self.stdoutWriter = stdoutWriter
        self.stderrWriter = stderrWriter
        self.stdoutLines = stdoutLines
        self.stderrLines = stderrLines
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

/// A stdout/stderr sink: raw guest chunks in, newline-stripped lines out.
final class MicroVMLineWriter: Containerization.Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var finished = false
    private var lastNanos = DispatchTime.now().uptimeNanoseconds
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    var activityNanos: UInt64 { lock.withLock { lastNanos } }

    func write(_ data: Data) throws {
        let lines: [Data] = lock.withLock {
            lastNanos = DispatchTime.now().uptimeNanoseconds
            pending.append(data)
            var out: [Data] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                out.append(Data(pending[pending.startIndex..<newline]))
                pending = Data(pending[pending.index(after: newline)...])
            }
            return out
        }
        for line in lines { continuation.yield(line) }
    }

    func close() throws {
        let rest: Data? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { pending = Data() }
            return pending.isEmpty ? Data() : pending
        }
        guard let rest else { return }
        if !rest.isEmpty { continuation.yield(rest) }
        continuation.finish()
    }
}

/// The stdin source: each `send` is one newline-terminated line; `finish` is EOF.
final class MicroVMStdin: Containerization.ReaderStream, @unchecked Sendable {
    private let backing: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init() {
        (backing, continuation) = AsyncStream<Data>.makeStream()
    }

    func stream() -> AsyncStream<Data> { backing }

    func send(_ data: Data) {
        var framed = data
        framed.append(0x0A)
        continuation.yield(framed)
    }

    func finish() { continuation.finish() }
}
#endif
