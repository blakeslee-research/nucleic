#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux

/// A scratch directory removed when the value is dropped by the test.
final class ScratchDirectory: @unchecked Sendable {
    let path: String

    init(_ label: String) throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
        path = "\(base)/k2-\(label)-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

/// A fake securityfs directory with the gate's five nodes as regular files (`events` a FIFO when
/// asked), and a fake cgroup2 mount whose directories give real inode numbers.
struct FakeGateHost {
    let scratch: ScratchDirectory
    var nodes: String { scratch.path + "/hydrangeaos_gate" }
    var cgroupMount: String { scratch.path + "/cgroup" }

    init(eventsFIFO: Bool = false, mode: String = "off\n") throws {
        scratch = try ScratchDirectory("gate")
        let fm = FileManager.default
        try fm.createDirectory(atPath: scratch.path + "/hydrangeaos_gate", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: scratch.path + "/cgroup", withIntermediateDirectories: true)
        for node in ["rules", "subjects", "roots"] {
            fm.createFile(atPath: scratch.path + "/hydrangeaos_gate/" + node, contents: Data())
        }
        fm.createFile(atPath: scratch.path + "/hydrangeaos_gate/mode", contents: Data(mode.utf8))
        if eventsFIFO {
            _ = mkfifo(scratch.path + "/hydrangeaos_gate/events", 0o600)
        } else {
            fm.createFile(atPath: scratch.path + "/hydrangeaos_gate/events", contents: Data())
        }
    }

    func gate() -> HostKernelGate {
        HostKernelGate(directory: nodes, cgroupMount: cgroupMount)
    }

    func bytes(_ node: String) -> [UInt8] {
        Array(FileManager.default.contents(atPath: nodes + "/" + node) ?? Data())
    }

    func text(_ node: String) -> String {
        String(decoding: bytes(node), as: UTF8.self)
    }

    /// Make a cgroup directory and return its id (the inode, as the kernel keys it).
    @discardableResult
    func makeCgroup(_ group: String) throws -> UInt64 {
        try FileManager.default.createDirectory(
            atPath: cgroupMount + group, withIntermediateDirectories: true)
        var info = stat()
        stat(cgroupMount + group, &info)
        return UInt64(info.st_ino)
    }

    /// Append records to `events` (a regular file, read by the pump as it grows).
    func appendEvents(_ events: [HydrangeaGateRawEvent]) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: nodes + "/events"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(events.flatMap(HostKernelGateWire.encodeEvent)))
        try handle.close()
    }
}

/// Decoders for what the fake nodes hold, so tests assert the kernel-visible bytes.
enum GateBytes {
    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes[offset..<offset + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// (op, cgroup id, subject id) per record of one `subjects` write.
    static func subjects(_ bytes: [UInt8]) -> [(UInt32, UInt64, UInt64)] {
        guard bytes.count >= 8 else { return [] }
        return stride(from: 8, to: bytes.count, by: 24).map {
            (u32(bytes, $0), u64(bytes, $0 + 8), u64(bytes, $0 + 16))
        }
    }

    /// (subject, mask, action, path) per rule of one `rules` write.
    static func rules(_ bytes: [UInt8]) -> [(UInt64, UInt8, UInt8, String)] {
        guard bytes.count >= 16 else { return [] }
        var out: [(UInt64, UInt8, UInt8, String)] = []
        var offset = 16
        for _ in 0..<Int(u32(bytes, 8)) {
            let length = Int(bytes[offset + 10]) | Int(bytes[offset + 11]) << 8
            out.append(
                (u64(bytes, offset), bytes[offset + 8], bytes[offset + 9],
                 String(decoding: bytes[(offset + 12)..<(offset + 12 + length)], as: UTF8.self)))
            offset += 12 + length
        }
        return out
    }
}

/// Every call a fake runtime saw, in order, shared across copies.
final class RuntimeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    var all: [String] { lock.withLock { entries } }
}

/// An OCI runtime that keeps state in memory and runs nothing.
final class FakeRuntime: HostKernelRuntime, @unchecked Sendable {
    let log: RuntimeLog
    private let lock = NSLock()
    private var states: [String: HostKernelContainerState] = [:]
    var installed = true
    var failCreate = false
    /// What each exec's handle prints and exits with.
    var execOutput: [String] = []
    var execStatus: Int32 = 0
    /// Where a real runtime would make the container's cgroup (the engine's parent).
    var cgroupParent: String?

    init(log: RuntimeLog = RuntimeLog()) {
        self.log = log
    }

    func version() async -> String? { installed ? "crun version fake" : nil }

    func create(id: String, bundle: String) async throws {
        log.record("create \(id) \(bundle)")
        if failCreate { throw HostKernelError.runtime(command: "crun create", status: 1, output: "boom") }
        if let cgroupParent { mkdir(cgroupParent + "/" + id, 0o755) }
        lock.withLock { states[id] = HostKernelContainerState(status: "created", pid: 100) }
    }

    func start(id: String) async throws {
        log.record("start \(id)")
        lock.withLock { states[id] = HostKernelContainerState(status: "running", pid: 100) }
    }

    func state(id: String) async -> HostKernelContainerState? { lock.withLock { states[id] } }

    func kill(id: String, signal: Int32) async {
        log.record("kill \(id) \(signal)")
        lock.withLock { states[id] = HostKernelContainerState(status: "stopped", pid: 0) }
    }

    func delete(id: String) async {
        log.record("delete \(id)")
        _ = lock.withLock { states.removeValue(forKey: id) }
    }

    func list() async -> [String] { lock.withLock { states.keys.sorted() } }

    func exec(
        id: String, process: String, cgroup: String?, pidFile: String, stdin: StdinMode
    ) throws -> any ProcessHandle {
        let json = (try? String(contentsOfFile: process, encoding: .utf8)) ?? ""
        log.record("exec \(id) cgroup=\(cgroup ?? "-") process=\(json)")
        return ScriptedHandle(lines: execOutput, status: execStatus)
    }
}

/// A handle that prints fixed lines and exits.
struct ScriptedHandle: ProcessHandle {
    let lines: [String]
    let status: Int32

    var stdoutLines: AsyncThrowingStream<Data, Error> {
        let lines = self.lines
        return AsyncThrowingStream { continuation in
            for line in lines { continuation.yield(Data(line.utf8)) }
            continuation.finish()
        }
    }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 4242 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { status }
}

/// The exec gate's calls, recorded into the runtime's log so their order against the runtime is
/// visible.
struct RecordingExecGate: WorkspaceExecGate {
    let log: RuntimeLog

    func willStartExec(container name: String, execID: String, session: SessionID) async {
        log.record("bind \(name) \(execID) \(session.rawValue)")
    }

    func containerStopped(_ name: String) async {
        log.record("gate-stopped \(name)")
    }
}
#endif
