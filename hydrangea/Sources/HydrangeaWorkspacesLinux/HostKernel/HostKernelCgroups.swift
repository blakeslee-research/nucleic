#if os(Linux)
import Foundation
import Glibc

/// One reading of a container's cgroup v2 files.
public struct HostKernelCgroupReading: Sendable, Equatable {
    /// `cpu.stat` `usage_usec`.
    public let cpuUsageMicros: UInt64?
    /// `memory.current`.
    public let memoryCurrentBytes: UInt64?
    /// `memory.max`; `nil` for `max` (no limit) or no memory controller.
    public let memoryMaxBytes: UInt64?
    /// `io.stat`'s `rbytes` + `wbytes` over every device.
    public let ioBytes: UInt64?
    /// `memory.events` `oom_kill`.
    public let oomKills: Int?

    public init(
        cpuUsageMicros: UInt64?, memoryCurrentBytes: UInt64?, memoryMaxBytes: UInt64?,
        ioBytes: UInt64?, oomKills: Int?
    ) {
        self.cpuUsageMicros = cpuUsageMicros
        self.memoryCurrentBytes = memoryCurrentBytes
        self.memoryMaxBytes = memoryMaxBytes
        self.ioBytes = ioBytes
        self.oomKills = oomKills
    }
}

/// Where the host-kernel engine's cgroups live and how it reads them (C1 plan §4.3.1).
///
/// Each container is `<parent>/<name>` (crun's `cgroupsPath`), and each exec gets
/// `<parent>/<name>/exec-<execID>`, created by this process before the exec starts so the gate can
/// bind it first (what the guest's PID 1 does in a VM). Paths are relative to the cgroup2 mount.
/// The parent must be outside the gate's writer cgroup: nothing a container runs may sit in the
/// subtree the kernel trusts.
public struct HostKernelCgroups: Sendable, Equatable {
    public let mount: String
    /// Absolute within the hierarchy ("/hydrangea.workspaces"), no trailing `/`.
    public let parent: String

    public init(mount: String = HostKernelGate.defaultCgroupMount, parent: String) {
        self.mount = mount
        var parent = parent.hasPrefix("/") ? parent : "/" + parent
        while parent.count > 1 && parent.hasSuffix("/") { parent.removeLast() }
        self.parent = parent
    }

    public func containerGroup(_ name: String) -> String { parent + "/" + name }

    public func execGroup(_ name: String, execID: String) -> String {
        containerGroup(name) + "/" + execID
    }

    /// Create the parent (and its ancestors) if missing.
    public func ensureParent() throws {
        try FileManager.default.createDirectory(
            atPath: mount + parent, withIntermediateDirectories: true)
    }

    /// The controllers a container cgroup can use: the parent's `cgroup.subtree_control`. A
    /// limit the engine cannot enforce is left out of the bundle rather than failing the create.
    public func availableControllers() -> Set<String> {
        guard let text = Self.read(mount + parent + "/cgroup.subtree_control") else { return [] }
        return Set(text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))
    }

    /// Make an exec's cgroup; returns its path relative to the mount.
    public func makeExecGroup(_ name: String, execID: String) throws -> String {
        let group = execGroup(name, execID: execID)
        if mkdir(mount + group, 0o755) != 0, errno != EEXIST {
            throw HostKernelError.cgroup(group, errno)
        }
        return group
    }

    /// Remove an exec's cgroup once its processes are gone; a busy cgroup is left for the
    /// container's teardown.
    public func removeExecGroup(_ name: String, execID: String) {
        _ = rmdir(mount + execGroup(name, execID: execID))
    }

    /// Remove a stopped container's cgroup tree (exec cgroups first).
    public func removeContainerGroup(_ name: String) {
        let root = mount + containerGroup(name)
        if let children = try? FileManager.default.contentsOfDirectory(atPath: root) {
            for child in children where child.hasPrefix("exec-") { _ = rmdir(root + "/" + child) }
        }
        _ = rmdir(root)
    }

    public func reading(_ name: String) -> HostKernelCgroupReading? {
        let root = mount + containerGroup(name)
        guard access(root, F_OK) == 0 else { return nil }
        let cpu = Self.keyed(Self.read(root + "/cpu.stat"))["usage_usec"]
        let current = Self.read(root + "/memory.current").flatMap {
            UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let max = Self.read(root + "/memory.max").flatMap {
            UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let oom = Self.keyed(Self.read(root + "/memory.events"))["oom_kill"].map { Int($0) }
        var io: UInt64?
        if let stat = Self.read(root + "/io.stat") {
            var total: UInt64 = 0
            for field in stat.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
                let pair = field.split(separator: "=", maxSplits: 1)
                if pair.count == 2, pair[0] == "rbytes" || pair[0] == "wbytes",
                    let value = UInt64(pair[1])
                {
                    total &+= value
                }
            }
            io = total
        }
        return HostKernelCgroupReading(
            cpuUsageMicros: cpu, memoryCurrentBytes: current, memoryMaxBytes: max, ioBytes: io,
            oomKills: oom)
    }

    /// `key value` lines (`cpu.stat`, `memory.events`).
    static func keyed(_ text: String?) -> [String: UInt64] {
        var values: [String: UInt64] = [:]
        for line in (text ?? "").split(separator: "\n") {
            let fields = line.split(separator: " ")
            if fields.count == 2, let value = UInt64(fields[1]) { values[String(fields[0])] = value }
        }
        return values
    }

    static func read(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The host-kernel engine's failures, each naming what failed.
public enum HostKernelError: Error, Equatable, CustomStringConvertible {
    case runtime(command: String, status: Int32, output: String)
    case runtimeMissing(String)
    case cgroup(String, Int32)
    case rootfs(String)
    case notRunning(String)
    case relayedSocket(String)

    public var description: String {
        switch self {
        case .runtime(let command, let status, let output):
            return "\(command) exited \(status): \(output)"
        case .runtimeMissing(let binary):
            return "the OCI runtime \(binary) is not installed"
        case .cgroup(let group, let code):
            return "cgroup \(group): \(String(cString: strerror(code)))"
        case .rootfs(let why):
            return "rootfs: \(why)"
        case .notRunning(let name):
            return "container \(name) is not running"
        case .relayedSocket(let why):
            return "relayed socket: \(why)"
        }
    }
}
#endif
