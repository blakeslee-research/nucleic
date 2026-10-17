#if os(Linux)
import Foundation
import HydrangeaWorkspaces

/// The network a host-kernel container gets.
public enum HostKernelNetwork: String, Sendable, Equatable {
    /// The host's network namespace (the K2 default): the agent reaches model APIs directly, and
    /// the host's control endpoint arrives as a bind-mounted socket, so nothing listens on IP.
    case host
    /// A fresh network namespace with only loopback.
    case none
}

/// The OCI documents the host-kernel engine writes: a container's `config.json` and each exec's
/// process JSON (C1 plan §4.3.1). Pure, so the bytes are tested without a runtime.
public enum HostKernelBundle {
    static let gib: UInt64 = 1 << 30
    static let defaultPath = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

    /// What a root process inside a container may do: the OCI runtime's default set. Never
    /// `CAP_MAC_ADMIN` (the gate's writer capability) or `CAP_SYS_ADMIN`.
    public static let rootCapabilities = [
        "CAP_AUDIT_WRITE", "CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_FOWNER", "CAP_FSETID", "CAP_KILL",
        "CAP_MKNOD", "CAP_NET_BIND_SERVICE", "CAP_NET_RAW", "CAP_SETFCAP", "CAP_SETGID",
        "CAP_SETPCAP", "CAP_SETUID", "CAP_SYS_CHROOT",
    ]

    static func capabilities(uid: Int) -> [String: Any] {
        // A non-root exec is the agent: it holds and can regain nothing (the Darwin engine's rule).
        let set = uid == 0 ? rootCapabilities : []
        return ["bounding": set, "effective": set, "permitted": set]
    }

    static func environment(_ env: [String: String]) -> [String] {
        var env = env
        if env["PATH"] == nil { env["PATH"] = defaultPath }
        return env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }

    /// The container's `config.json`.
    /// - Parameters:
    ///   - relayedSockets: (host path, guest path) pairs, each bind-mounted as a file.
    ///   - controllers: what the container cgroup can use; a limit without its controller is left
    ///     out rather than failing the create.
    public static func config(
        spec: ContainerSpec, rootfs: String, initArgv: [String], cgroupsPath: String,
        relayedSockets: [(host: String, guest: String)], network: HostKernelNetwork,
        controllers: Set<String>
    ) -> [String: Any] {
        var mounts: [[String: Any]] = [
            ["destination": "/proc", "type": "proc", "source": "proc"],
            [
                "destination": "/dev", "type": "tmpfs", "source": "tmpfs",
                "options": ["nosuid", "strictatime", "mode=755", "size=65536k"],
            ],
            [
                "destination": "/dev/pts", "type": "devpts", "source": "devpts",
                "options": ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620"],
            ],
            [
                "destination": "/dev/shm", "type": "tmpfs", "source": "shm",
                "options": ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"],
            ],
            ["destination": "/dev/mqueue", "type": "mqueue", "source": "mqueue",
             "options": ["nosuid", "noexec", "nodev"]],
            ["destination": "/sys", "type": "sysfs", "source": "sysfs",
             "options": ["nosuid", "noexec", "nodev", "ro"]],
            ["destination": "/sys/fs/cgroup", "type": "cgroup", "source": "cgroup",
             "options": ["nosuid", "noexec", "nodev", "relatime", "ro"]],
            ["destination": "/tmp", "type": "tmpfs", "source": "tmpfs",
             "options": ["nosuid", "nodev", "mode=1777"]],
        ]
        if network == .host {
            mounts.append(
                ["destination": "/etc/resolv.conf", "type": "bind", "source": "/etc/resolv.conf",
                 "options": ["rbind", "ro"]])
        }
        // The worktree and its siblings at their identical host paths (git worktree links and
        // cwd hashes resolve unchanged), then the relayed sockets.
        for mount in spec.mounts {
            mounts.append(
                ["destination": mount.container, "type": "bind", "source": mount.host,
                 "options": ["rbind", mount.readOnly ? "ro" : "rw"]])
        }
        for socket in relayedSockets {
            mounts.append(
                ["destination": socket.guest, "type": "bind", "source": socket.host,
                 "options": ["bind", "rw"]])
        }

        var namespaces: [[String: Any]] = ["pid", "ipc", "uts", "mount", "cgroup"].map {
            ["type": $0]
        }
        if network == .none { namespaces.append(["type": "network"]) }

        var resources: [String: Any] = [:]
        if controllers.contains("memory") {
            resources["memory"] = ["limit": UInt64(spec.memoryGiB) * gib]
        }
        if controllers.contains("cpu") {
            resources["cpu"] = ["quota": Int64(spec.cpus) * 100_000, "period": UInt64(100_000)]
        }
        if controllers.contains("pids") { resources["pids"] = ["limit": Int64(32_768)] }

        var linux: [String: Any] = [
            "namespaces": namespaces,
            "cgroupsPath": cgroupsPath,
            "maskedPaths": [
                "/proc/acpi", "/proc/kcore", "/proc/keys", "/proc/latency_stats",
                "/proc/timer_list", "/proc/timer_stats", "/proc/sched_debug", "/proc/scsi",
                "/sys/firmware", "/sys/kernel/security",
            ],
            "readonlyPaths": [
                "/proc/asound", "/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys",
                "/proc/sysrq-trigger",
            ],
        ]
        if !resources.isEmpty { linux["resources"] = resources }

        return [
            "ociVersion": "1.0.2",
            "process": [
                "terminal": false,
                "user": ["uid": 0, "gid": 0],
                "args": initArgv,
                "env": environment([:]),
                "cwd": "/",
                "capabilities": capabilities(uid: 0),
                "noNewPrivileges": true,
            ] as [String: Any],
            "root": ["path": rootfs, "readonly": false],
            "hostname": String(spec.name.prefix(63)),
            "mounts": mounts,
            "linux": linux,
        ]
    }

    /// One exec's process JSON, from the typed exec: its argv, env, workdir and user, with no
    /// capabilities for a non-root user and `noNewPrivileges` always.
    public static func process(_ exec: WorkspaceExec) -> [String: Any] {
        let uid = exec.user?.uid ?? 0
        let gid = exec.user?.gid ?? 0
        return [
            "terminal": false,
            "user": ["uid": uid, "gid": gid],
            "args": exec.argv,
            "env": environment(exec.env),
            "cwd": exec.workdir.isEmpty ? "/" : exec.workdir,
            "capabilities": capabilities(uid: uid),
            "noNewPrivileges": true,
        ]
    }

    /// Stable bytes: sorted keys, no escaped slashes.
    public static func encode(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }
}
#endif
