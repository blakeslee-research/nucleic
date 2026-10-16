#if os(Linux)
import Containerization
import Foundation

/// One host directory shared into the guest. `name` is the vendored `Mount.tagHash` of its source,
/// the subdirectory the guest finds it under: `LinuxContainer` mounts the one `virtiofs` tag at
/// `/run/virtiofs` and bind-mounts `/run/virtiofs/<name>` at the spec's (identical) path.
public struct VirtioFSShare: Sendable, Hashable {
    public let source: String
    public let name: String
    public let readOnly: Bool

    public init(source: String, name: String, readOnly: Bool) {
        self.source = source
        self.name = name
        self.readOnly = readOnly
    }

    /// The share a vendored virtiofs `Mount` asks for.
    public init(_ mount: Containerization.Mount) throws {
        self.init(source: mount.source, name: try mount.tagHash, readOnly: mount.options.contains("ro"))
    }
}

/// How the share daemon gets the private mount namespace its staging binds live in.
public enum VirtioFSSandbox: Sendable, Equatable {
    /// `unshare --mount`: needs `CAP_SYS_ADMIN` (a root daemon). Ownership passes through unchanged.
    case privileged
    /// `unshare --user --map-root-user --mount` for a daemon without `CAP_SYS_ADMIN`; the guest's ids
    /// are squashed onto the daemon's own uid and gid (virtiofsd `--translate-uid/gid`).
    /// **UNVERIFIED** against a real guest: file ownership as the agent sees it.
    case userNamespace

    /// The default for this process: privileged when it is root.
    public static var current: VirtioFSSandbox { geteuid() == 0 ? .privileged : .userNamespace }
}

/// The one `virtiofsd` a microVM runs (C1 plan §4.2). Virtualization's multiple-directory share has
/// no cloud-hypervisor equivalent, and `virtiofsd` serves exactly one directory, so the daemon serves
/// a per-VM staging directory with every share bind-mounted under its name, inside the daemon's own
/// private mount namespace (the host sees only empty directories). Hotplug binds one more share in
/// that namespace through `nsenter`; virtiofsd serves it on the guest's next lookup.
public struct VirtioFSPlan: Sendable, Equatable {
    /// The vhost-user socket cloud-hypervisor connects to.
    public let socket: String
    public let stagingDirectory: String
    public let log: String
    public let shares: [VirtioFSShare]
    public let sandbox: VirtioFSSandbox
    /// virtiofsd `--cache`.
    public let cache: String

    public init(
        socket: String, stagingDirectory: String, log: String, shares: [VirtioFSShare],
        sandbox: VirtioFSSandbox = .current, cache: String = "auto"
    ) {
        self.socket = socket
        self.stagingDirectory = stagingDirectory
        self.log = log
        self.shares = shares
        self.sandbox = sandbox
        self.cache = cache
    }

    /// Binds the shares (positional `src name ro|rw` triples) under the staging directory, then
    /// becomes virtiofsd, so the daemon is the spawned pid and its namespace holds the binds.
    static let launchScript = """
        set -e
        vfs="$1"; stage="$2"; sock="$3"; cache="$4"; translate="$5"; shift 5
        while [ "$#" -ge 3 ]; do
          mkdir -p "$stage/$2"
          mount --bind "$1" "$stage/$2"
          if [ "$3" = ro ]; then mount -o remount,bind,ro "$stage/$2"; fi
          shift 3
        done
        if [ -n "$translate" ]; then
          exec "$vfs" --shared-dir "$stage" --socket-path "$sock" --sandbox none --cache "$cache" \
            --translate-uid "squash-guest:0:0:4294967295" --translate-gid "squash-guest:0:0:4294967295"
        fi
        exec "$vfs" --shared-dir "$stage" --socket-path "$sock" --sandbox none --cache "$cache"
        """

    static let addScript = """
        set -e
        mkdir -p "$2"
        mount --bind "$1" "$2"
        if [ "$3" = ro ]; then mount -o remount,bind,ro "$2"; fi
        """

    func launchArguments(binaries: CloudHypervisorBinaries) throws -> (binary: String, arguments: [String]) {
        let unshare = try HostKernelCommand.resolve(binaries.unshare)
        let virtiofsd = try HostKernelCommand.resolve(binaries.virtiofsd)
        let namespace: [String] = sandbox == .privileged
            ? ["--mount", "--propagation", "private"]
            : ["--user", "--map-root-user", "--mount", "--propagation", "private"]
        var arguments = namespace + [
            "/bin/sh", "-c", Self.launchScript, "virtiofs-stage", virtiofsd, stagingDirectory, socket,
            cache, sandbox == .userNamespace ? "1" : "",
        ]
        for share in shares {
            arguments += [share.source, share.name, share.readOnly ? "ro" : "rw"]
        }
        return (unshare, arguments)
    }

    func addShareArguments(_ share: VirtioFSShare, daemonPID: Int32, binaries: CloudHypervisorBinaries)
        throws -> [String]
    {
        namespaceArguments(daemonPID) + [
            "/bin/sh", "-c", Self.addScript, "virtiofs-add", share.source,
            stagingDirectory + "/" + share.name, share.readOnly ? "ro" : "rw",
        ]
    }

    func removeShareArguments(_ share: VirtioFSShare, daemonPID: Int32) throws -> [String] {
        namespaceArguments(daemonPID) + ["umount", "-l", stagingDirectory + "/" + share.name]
    }

    private func namespaceArguments(_ pid: Int32) -> [String] {
        sandbox == .privileged
            ? ["--target", "\(pid)", "--mount", "--"]
            : ["--target", "\(pid)", "--user", "--preserve-credentials", "--mount", "--"]
    }
}
#endif
