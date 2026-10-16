import Foundation
import HydrangeaRuntime
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The daemon's host launcher: a host child process over Foundation's `Process`, with line-framed
/// pipes. The only launcher on the shell-only rung. A2 P11 moves the app's process host (login
/// shells, Windows job objects, the escalation ladder) into the SDK; this one is deliberately small
/// until then.
public struct HydrangeadHostLauncher: WorkspaceProcessLauncher {
    /// The daemon's own environment, the base every child inherits before its spec's env.
    public let baseEnvironment: [String: String]

    public init(baseEnvironment: [String: String] = ProcessInfo.processInfo.environment) {
        self.baseEnvironment = baseEnvironment
    }

    public func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle {
        var environment = baseEnvironment.merging(spec.env) { _, new in new }
        for key in spec.removeFromEnvironment { environment.removeValue(forKey: key) }
        return try HostChildProcess(
            executable: spec.executable, args: spec.args, cwd: spec.cwd, environment: environment,
            stdinMode: spec.stdinMode)
    }
}

/// One host child process.
final class HostChildProcess: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    var processID: Int32 { process.processIdentifier }

    private let process: Process
    private let stdin: Pipe?
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var lastActivity = DispatchTime.now().uptimeNanoseconds

    init(
        executable: String, args: [String], cwd: String, environment: [String: String],
        stdinMode: StdinMode
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if !cwd.isEmpty { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        switch stdinMode {
        case .pipe:
            let input = Pipe()
            process.standardInput = input
            stdin = input
        case .closed:
            process.standardInput = FileHandle.nullDevice
            stdin = nil
        }
        self.process = process
        let (outStream, outContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let (errStream, errContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutLines = outStream
        stderrLines = errStream
        process.terminationHandler = { [weak self] finished in
            self?.finish(status: finished.terminationStatus)
        }
        try process.run()
        Self.pump(out.fileHandleForReading, into: outContinuation) { [weak self] in self?.touchActivity() }
        Self.pump(err.fileHandleForReading, into: errContinuation) { [weak self] in self?.touchActivity() }
    }

    var lastActivityNanos: UInt64 { lock.withLock { lastActivity } }
    var supportsHostCPUSampling: Bool { true }

    func writeLine(_ data: Data) throws {
        guard let stdin else { throw HostChildProcessError.stdinClosed }
        var line = data
        line.append(0x0A)
        try stdin.fileHandleForWriting.write(contentsOf: line)
    }

    func closeStdin() {
        try? stdin?.fileHandleForWriting.close()
    }

    func sendSignal(_ sig: Int32) {
        guard lock.withLock({ exitStatus == nil }) else { return }
        kill(processID, sig)
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let status: Int32? = lock.withLock {
                if let exitStatus { return exitStatus }
                waiters.append(continuation)
                return nil
            }
            if let status { continuation.resume(returning: status) }
        }
    }

    private func touchActivity() {
        lock.withLock { lastActivity = DispatchTime.now().uptimeNanoseconds }
    }

    private func finish(status: Int32) {
        let pending: [CheckedContinuation<Int32, Never>] = lock.withLock {
            exitStatus = status
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume(returning: status) }
    }

    /// Read `handle` until EOF, yielding one element per newline-terminated line (newline stripped)
    /// and a final unterminated tail, then finish the stream.
    private static func pump(
        _ handle: FileHandle, into continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onChunk: @escaping @Sendable () -> Void
    ) {
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                onChunk()
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    continuation.yield(Data(buffer[buffer.startIndex..<newline]))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
            }
            if !buffer.isEmpty { continuation.yield(buffer) }
            continuation.finish()
        }
    }
}

enum HostChildProcessError: Error, Equatable {
    case stdinClosed
}
