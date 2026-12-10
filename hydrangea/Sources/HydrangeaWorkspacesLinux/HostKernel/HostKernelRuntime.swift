#if os(Linux)
import Foundation
import Glibc
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaProtocol
import HydrangeaWorkspaces

/// An OCI container's state as the runtime reports it.
public struct HostKernelContainerState: Sendable, Equatable {
    /// `created`, `running`, `paused` or `stopped`.
    public let status: String
    /// The init process's host pid; 0 when it has none.
    public let pid: Int32

    public init(status: String, pid: Int32) {
        self.status = status
        self.pid = pid
    }

    public var isRunning: Bool { status == "running" }
}

/// The OCI runtime the host-kernel engine drives (C1 plan §4.3.1). ``CrunRuntime`` is the real one;
/// tests supply a fake.
public protocol HostKernelRuntime: Sendable {
    /// The runtime's identity for reports ("crun version 1.21"); `nil` when it is not installed.
    func version() async -> String?
    func create(id: String, bundle: String) async throws
    func start(id: String) async throws
    func state(id: String) async -> HostKernelContainerState?
    func kill(id: String, signal: Int32) async
    func delete(id: String) async
    /// Every container this runtime's state root holds.
    func list() async -> [String]
    /// Start `process` (an OCI process JSON file) in the container, its process in `cgroup` (a
    /// sub-cgroup of the container's), with its stdio as the returned handle's.
    func exec(
        id: String, process: String, cgroup: String?, pidFile: String, stdin: StdinMode
    ) throws -> any ProcessHandle
}

/// `crun` over its CLI, with its own state root so the engine's containers are its alone, and the
/// cgroupfs manager so the engine names every cgroup itself (the gate keys subjects by them).
public struct CrunRuntime: HostKernelRuntime {
    public let binary: String
    /// `--root`: crun's state directory for this engine.
    public let stateRoot: String

    public init(binary: String = "crun", stateRoot: String) {
        self.binary = binary
        self.stateRoot = stateRoot
    }

    var globalArguments: [String] { ["--root", stateRoot, "--cgroup-manager", "cgroupfs"] }

    public func version() async -> String? {
        guard let result = try? HostKernelCommand.run(binary, ["--version"]), result.status == 0
        else { return nil }
        return result.output.split(separator: "\n").first.map(String.init)
    }

    /// The container's init inherits the runtime's stdio, so `create`'s output file in the bundle
    /// (`init.log`) is also the init's.
    public func create(id: String, bundle: String) async throws {
        try check(["create", "--bundle", bundle, id], outputFile: bundle + "/init.log")
    }

    public func start(id: String) async throws {
        try check(["start", id])
    }

    public func state(id: String) async -> HostKernelContainerState? {
        guard let result = try? HostKernelCommand.run(binary, globalArguments + ["state", id]),
            result.status == 0,
            let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8))
                as? [String: Any],
            let status = object["status"] as? String
        else { return nil }
        return HostKernelContainerState(
            status: status, pid: Int32((object["pid"] as? NSNumber)?.intValue ?? 0))
    }

    public func kill(id: String, signal: Int32) async {
        _ = try? HostKernelCommand.run(binary, globalArguments + ["kill", id, String(signal)])
    }

    public func delete(id: String) async {
        _ = try? HostKernelCommand.run(binary, globalArguments + ["delete", "--force", id])
    }

    public func list() async -> [String] {
        guard
            let result = try? HostKernelCommand.run(
                binary, globalArguments + ["list", "--format", "json"]),
            result.status == 0,
            let array = try? JSONSerialization.jsonObject(with: Data(result.output.utf8))
                as? [[String: Any]]
        else { return [] }
        return array.compactMap { $0["id"] as? String }.sorted()
    }

    public func exec(
        id: String, process: String, cgroup: String?, pidFile: String, stdin: StdinMode
    ) throws -> any ProcessHandle {
        var arguments = globalArguments + ["exec", "--process", process, "--pid-file", pidFile]
        if let cgroup { arguments += ["--cgroup", cgroup] }
        arguments.append(id)
        return try HostKernelExecProcess(
            executable: try HostKernelCommand.resolve(binary), arguments: arguments,
            pidFile: pidFile, stdinMode: stdin)
    }

    private func check(_ arguments: [String], outputFile: String? = nil) throws {
        let result = try HostKernelCommand.run(
            binary, globalArguments + arguments, outputFile: outputFile)
        guard result.status == 0 else {
            throw HostKernelError.runtime(
                command: "\(binary) \(arguments.first ?? "")", status: result.status,
                output: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// Host children the engine starts, over `posix_spawn` and `waitpid`. Not Foundation's `Process`:
/// on Linux it learns of a child's exit from a socket the child inherits, and an OCI runtime hands
/// its descriptors to the container init it leaves behind, so `create` would never be seen to
/// return (nor an exec whose process left a daemon running). A spawned child has only its three
/// stdio descriptors open.
enum HostKernelSpawn {
    /// Spawn `path` with `arguments` and the given stdio descriptors (the caller keeps and closes
    /// its own copies).
    static func spawn(
        _ path: String, _ arguments: [String], stdin: Int32, stdout: Int32, stderr: Int32
    ) throws -> pid_t {
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        // An empty signal mask for the child: it would otherwise inherit this thread's, with
        // SIGTERM, SIGINT and SIGHUP blocked, and never receive `runc kill`'s or a client's signal.
        let result = SpawnSignalMask.withEmptyMaskAttributes { attributes in
            posix_spawn(&pid, path, &actions, attributes, argv, environ)
        }
        guard result == 0 else {
            throw HostKernelError.runtime(
                command: path, status: -1, output: String(cString: strerror(result)))
        }
        return pid
    }

    /// Reap `pid`: its exit code, or 128 + the signal that ended it.
    static func wait(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return -1 }
        }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

/// A short host command run to completion.
enum HostKernelCommand {
    static func resolve(_ binary: String) throws -> String {
        if binary.contains("/") { return binary }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/sbin:/usr/bin:/sbin:/bin")
            .split(separator: ":")
        {
            let candidate = "\(directory)/\(binary)"
            if access(candidate, X_OK) == 0 { return candidate }
        }
        throw HostKernelError.runtimeMissing(binary)
    }

    /// Combined stdout and stderr, and the exit status. Output goes through a file, never a pipe:
    /// a child that leaves a descendant holding its stdio (an OCI `create`, whose container init
    /// inherits it) would keep a pipe open forever. With `outputFile` that file is kept; otherwise
    /// a temporary one is used and removed.
    static func run(_ binary: String, _ arguments: [String], outputFile: String? = nil) throws
        -> (status: Int32, output: String)
    {
        let path = try resolve(binary)
        let file = outputFile
            ?? (ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp")
            + "/host-kernel-\(getpid())-\(UUID().uuidString.prefix(8)).out"
        defer { if outputFile == nil { unlink(file) } }
        let output = open(file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard output >= 0 else {
            throw HostKernelError.runtime(command: binary, status: -1, output: "cannot open \(file)")
        }
        let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer {
            close(output)
            close(input)
        }
        let pid = try HostKernelSpawn.spawn(
            path, arguments, stdin: input, stdout: output, stderr: output)
        let status = HostKernelSpawn.wait(pid)
        let data = FileManager.default.contents(atPath: file) ?? Data()
        return (status, String(decoding: data, as: UTF8.self))
    }
}

/// One `crun exec`: a host child whose stdio is the container process's stdio. Signals go to the
/// container process itself (its host pid, from the runtime's pid file) once it is known: on rung 2
/// a container process is an ordinary host process in its own namespaces, so its pid is a real
/// host pid and its CPU time can be sampled. Byte-native (C5 §8.19): the pipes' chunks and the
/// bytes written to stdin pass through unchanged; the line port is an adapter over them.
final class HostKernelExecProcess: ProcessHandle, @unchecked Sendable {
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    let stderrBytes: AsyncThrowingStream<Data, Error>
    private let stdoutView: ProcessLineAdapter
    private let stderrView: ProcessLineAdapter

    var stdoutLines: AsyncThrowingStream<Data, Error> { stdoutView.lines }
    var stderrLines: AsyncThrowingStream<Data, Error> { stderrView.lines }
    var hasByteStreams: Bool { true }

    private let runtimePID: pid_t
    private let stdin: FileHandle?
    private let pidFile: String
    private let lock = NSLock()
    private var exitStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var lastActivity = DispatchTime.now().uptimeNanoseconds
    private var containerPID: Int32?
    private let outContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let errContinuation: AsyncThrowingStream<Data, Error>.Continuation

    init(executable: String, arguments: [String], pidFile: String, stdinMode: StdinMode) throws {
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
            throw HostKernelError.runtime(command: executable, status: -1, output: "pipe failed")
        }
        switch stdinMode {
        case .pipe:
            guard makePipe(&input) else {
                closeAll()
                throw HostKernelError.runtime(command: executable, status: -1, output: "pipe failed")
            }
        case .closed:
            input[0] = open("/dev/null", O_RDONLY | O_CLOEXEC)
        }
        let pid: pid_t
        do {
            pid = try HostKernelSpawn.spawn(
                executable, arguments, stdin: input[0], stdout: out[1], stderr: err[1])
        } catch {
            closeAll()
            throw error
        }
        close(out[1])
        close(err[1])
        close(input[0])
        runtimePID = pid
        stdin = input[1] >= 0 ? FileHandle(fileDescriptor: input[1], closeOnDealloc: true) : nil
        self.pidFile = pidFile
        (stdoutBytes, outContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        (stderrBytes, errContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutView = ProcessLineAdapter(stdoutBytes)
        stderrView = ProcessLineAdapter(stderrBytes)
        let outCont = outContinuation
        let errCont = errContinuation
        Self.pump(out[0], into: outCont) { [weak self] in self?.touch() }
        Self.pump(err[0], into: errCont) { [weak self] in self?.touch() }
        Thread.detachNewThread { [weak self] in
            let status = HostKernelSpawn.wait(pid)
            self?.finish(status: status)
        }
    }

    /// The container process's host pid once the runtime wrote it, else the runtime's own.
    var processID: Int32 {
        if let pid = lock.withLock({ containerPID }) { return pid }
        if let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
            let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0
        {
            lock.withLock { containerPID = pid }
            return pid
        }
        return runtimePID
    }

    var lastActivityNanos: UInt64 { lock.withLock { lastActivity } }
    var supportsHostCPUSampling: Bool { true }

    func writeLine(_ data: Data) throws {
        guard let stdin else { throw HostKernelError.notRunning("stdin is closed") }
        var line = data
        line.append(0x0A)
        try stdin.write(contentsOf: line)
    }

    func writeBytes(_ data: Data) throws {
        guard let stdin else { throw HostKernelError.notRunning("stdin is closed") }
        guard !data.isEmpty else { return }
        try stdin.write(contentsOf: data)
    }

    func closeStdin() {
        try? stdin?.close()
    }

    func sendSignal(_ sig: Int32) {
        guard lock.withLock({ exitStatus == nil }) else { return }
        Glibc.kill(processID, sig)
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

    func forceCloseStreams() {
        outContinuation.finish()
        errContinuation.finish()
    }

    private func touch() {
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

    /// Read `fd` to EOF, one element per read (the bytes as the pipe delivered them), then close it.
    private static func pump(
        _ fd: Int32, into continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onChunk: @escaping @Sendable () -> Void
    ) {
        Thread.detachNewThread {
            defer { close(fd) }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                onChunk()
                continuation.yield(Data(chunk[0..<count]))
            }
            continuation.finish()
        }
    }
}
#endif
