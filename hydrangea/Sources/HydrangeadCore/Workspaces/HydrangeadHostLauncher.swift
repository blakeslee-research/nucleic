import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
#if os(Linux)
@_spi(HostSafety) import HydrangeaHostSafety
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The daemon's host launcher: a host child process with line-framed pipes. The only launcher on
/// the shell-only rung. A2 P11 moves the app's process host (login shells, Windows job objects, the
/// escalation ladder) into the SDK; this one is deliberately small until then.
///
/// On Linux a child is spawned with `posix_spawn`, given only its three stdio descriptors, and
/// reaped with `waitpid`. Foundation's `Process` there learns of a child's exit through a socket the
/// child inherits, so a child that leaves a daemon behind (a container runtime's init, a shell's
/// background job) keeps that socket open and `Process` never reports the exit
/// (swift-corelibs-foundation; the same fix as K2's runtime spawn).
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
    var processID: Int32 { pid }

    /// Set once the child exists, before any handler can run (the `Process` branch learns it only
    /// after `run()`).
    private var pid: Int32 = 0
    private let stdin: FileHandle?
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var lastActivity = DispatchTime.now().uptimeNanoseconds

    #if os(Linux)
    init(
        executable: String, args: [String], cwd: String, environment: [String: String],
        stdinMode: StdinMode
    ) throws {
        var out: [Int32] = [-1, -1]
        var err: [Int32] = [-1, -1]
        var input: [Int32] = [-1, -1]
        func closeAll() { (out + err + input).filter { $0 >= 0 }.forEach { close($0) } }
        /// A pipe whose ends do not leak into other children (`pipe2` is not exported to Swift).
        func makePipe(_ fds: inout [Int32]) -> Bool {
            guard pipe(&fds) == 0 else { return false }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            return true
        }
        guard makePipe(&out), makePipe(&err) else {
            closeAll()
            throw HostChildProcessError.spawn(executable, EMFILE)
        }
        switch stdinMode {
        case .pipe:
            guard makePipe(&input) else {
                closeAll()
                throw HostChildProcessError.spawn(executable, EMFILE)
            }
        case .closed:
            input[0] = open("/dev/null", O_RDONLY | O_CLOEXEC)
        }
        let spawned: pid_t
        do {
            spawned = try Self.spawn(
                executable, args, cwd: cwd, environment: environment, stdin: input[0],
                stdout: out[1], stderr: err[1])
        } catch {
            closeAll()
            throw error
        }
        close(out[1])
        close(err[1])
        close(input[0])
        pid = spawned
        stdin = input[1] >= 0 ? FileHandle(fileDescriptor: input[1], closeOnDealloc: true) : nil
        let (outStream, outContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let (errStream, errContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutLines = outStream
        stderrLines = errStream
        Self.pump(
            FileHandle(fileDescriptor: out[0], closeOnDealloc: true), into: outContinuation
        ) { [weak self] in self?.touchActivity() }
        Self.pump(
            FileHandle(fileDescriptor: err[0], closeOnDealloc: true), into: errContinuation
        ) { [weak self] in self?.touchActivity() }
        Thread.detachNewThread { [weak self] in
            var status: Int32 = 0
            var reaped = true
            while waitpid(spawned, &status, 0) < 0 {
                if errno != EINTR {
                    reaped = false
                    break
                }
            }
            // The exit code, or for a signaled child the signal number: what Foundation's `Process`
            // reported (`terminationStatus`), so a consumer sees no change.
            let signal = status & 0x7f
            self?.finish(status: !reaped ? -1 : signal == 0 ? (status >> 8) & 0xff : signal)
        }
    }

    /// `posix_spawn` with only stdio open in the child, `cwd` as its working directory and
    /// exactly `environment` as its environment.
    private static func spawn(
        _ executable: String, _ args: [String], cwd: String, environment: [String: String],
        stdin: Int32, stdout: Int32, stderr: Int32
    ) throws -> pid_t {
        let path = try resolve(executable, path: environment["PATH"])
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        if !cwd.isEmpty { posix_spawn_file_actions_addchdir_np(&actions, cwd) }
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] =
            environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        // An empty signal mask for the child: it would otherwise inherit this thread's, with
        // SIGTERM, SIGINT and SIGHUP blocked, and never receive the signals sent to stop it.
        let result = SpawnSignalMask.withEmptyMaskAttributes { attributes in
            posix_spawn(&pid, path, &actions, attributes, argv, envp)
        }
        guard result == 0 else { throw HostChildProcessError.spawn(path, result) }
        return pid
    }

    #else
    private let process: Process

    init(
        executable: String, args: [String], cwd: String, environment: [String: String],
        stdinMode: StdinMode
    ) throws {
        let process = Process()
        // `Process` does not search `PATH` for a bare name: resolve it on the child's own `PATH`,
        // as the Linux branch does.
        process.executableURL = URL(
            fileURLWithPath: try Self.resolve(executable, path: environment["PATH"]))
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
            stdin = input.fileHandleForWriting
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
        pid = process.processIdentifier
        Self.pump(out.fileHandleForReading, into: outContinuation) { [weak self] in self?.touchActivity() }
        Self.pump(err.fileHandleForReading, into: errContinuation) { [weak self] in self?.touchActivity() }
    }
    #endif

    /// `executable` as a path: one with a `/` is used as given, a bare name is searched on the
    /// child's own `PATH`.
    static func resolve(_ executable: String, path: String?) throws -> String {
        if executable.contains("/") { return executable }
        for directory in (path ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":") {
            let candidate = "\(directory)/\(executable)"
            // A regular file only: `access(X_OK)` is also true for a directory named like the
            // tool, which would end the search and fail the spawn instead of trying the next entry.
            var info = stat()
            if stat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                access(candidate, X_OK) == 0
            {
                return candidate
            }
        }
        throw HostChildProcessError.spawn(executable, ENOENT)
    }

    var lastActivityNanos: UInt64 { lock.withLock { lastActivity } }
    var supportsHostCPUSampling: Bool { true }

    func writeLine(_ data: Data) throws {
        guard let stdin else { throw HostChildProcessError.stdinClosed }
        var line = data
        line.append(0x0A)
        try stdin.write(contentsOf: line)
    }

    func closeStdin() {
        try? stdin?.close()
    }

    /// Whether the child has exited and been reaped (its pid may belong to another process now).
    var hasExited: Bool { lock.withLock { exitStatus != nil } }

    func sendSignal(_ sig: Int32) {
        guard lock.withLock({ exitStatus == nil }) else { return }
        kill(pid, sig)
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
            // `buffer` is always zero-based. Lines are cut by a head index (the unconsumed rest is
            // moved down once per chunk, not once per line), and bytes already searched for a
            // newline are not searched again, so a long line arriving in small chunks is linear too.
            var buffer = Data()
            var searched = 0
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                onChunk()
                buffer.append(chunk)
                var head = 0
                while let newline = buffer[max(head, searched)...].firstIndex(of: 0x0A) {
                    continuation.yield(Data(buffer[head..<newline]))
                    head = newline + 1
                }
                if head > 0 { buffer = Data(buffer[head...]) }
                searched = buffer.count
            }
            if !buffer.isEmpty { continuation.yield(buffer) }
            continuation.finish()
        }
    }
}

enum HostChildProcessError: Error, Equatable, CustomStringConvertible {
    case stdinClosed
    case spawn(String, Int32)

    var description: String {
        switch self {
        case .stdinClosed: return "the child's stdin is closed"
        case .spawn(let path, let code): return "cannot start \(path): \(String(cString: strerror(code)))"
        }
    }
}
