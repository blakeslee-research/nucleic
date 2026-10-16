#if os(Linux)
import Foundation
import HydrangeaWorkspaces

/// This process as the gate's writer predicate sees it (`hg_caller_may_write`, C1 plan §4.3.1):
/// its cgroup v2 path, its effective uid and capabilities, and whether it is in the initial user
/// namespace (the capability must hold there).
public struct LinuxProcessCredentials: Sendable, Equatable {
    /// The `0::` line of `/proc/self/cgroup`, as seen from this process's cgroup namespace. A path
    /// starting `/..` means the process's cgroup is outside its namespace's root.
    public let cgroupPath: String?
    public let effectiveUID: UInt32?
    /// `CapEff` from `/proc/self/status`.
    public let effectiveCapabilities: UInt64?
    /// `/proc/self/uid_map` is the identity map of the whole range.
    public let initialUserNamespace: Bool

    public static let capDACOverride = 1
    public static let capMACAdmin = 33

    public init(
        cgroupPath: String?, effectiveUID: UInt32?, effectiveCapabilities: UInt64?,
        initialUserNamespace: Bool
    ) {
        self.cgroupPath = cgroupPath
        self.effectiveUID = effectiveUID
        self.effectiveCapabilities = effectiveCapabilities
        self.initialUserNamespace = initialUserNamespace
    }

    public init(reading view: any LinuxHostFileView) {
        let cgroupPath = view.contents(of: "/proc/self/cgroup").flatMap { contents in
            contents.split(separator: "\n").first { $0.hasPrefix("0::") }.map {
                String($0.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
        }
        var uid: UInt32?
        var caps: UInt64?
        for line in (view.contents(of: "/proc/self/status") ?? "").split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if fields.first == "Uid:", fields.count >= 3 { uid = UInt32(fields[2]) }
            if fields.first == "CapEff:", fields.count >= 2 { caps = UInt64(fields[1], radix: 16) }
        }
        let uidMap = (view.contents(of: "/proc/self/uid_map") ?? "")
            .split(separator: "\n").map { $0.split(separator: " ") }
        let initial = uidMap.count == 1 && uidMap[0] == ["0", "0", "4294967295"]
        self.init(
            cgroupPath: cgroupPath, effectiveUID: uid, effectiveCapabilities: caps,
            initialUserNamespace: initial)
    }

    public func has(capability bit: Int) -> Bool {
        guard let effectiveCapabilities else { return false }
        return effectiveCapabilities & (UInt64(1) << UInt64(bit)) != 0
    }

    /// The gate's nodes are root-owned `0600`, so a writer also needs DAC access.
    public var hasDACAccess: Bool { effectiveUID == 0 || has(capability: Self.capDACOverride) }
}

/// Is the hydrangeaOS gate in the running kernel, and does it accept this process as the writer?
/// The rung-2 half of the ladder (C1 plan §4.3).
public struct LinuxHostGateStatus: Sendable, Equatable {
    public enum Presence: Sendable, Equatable {
        /// `/sys/kernel/security/hydrangeaos_gate/` exists; `mode` is its world-readable mode file.
        case present(mode: WorkspaceGateMode?)
        /// securityfs is mounted and the gate is not among its LSMs.
        case absent
        /// securityfs is not mounted, so the kernel cannot be asked.
        case securityfsUnavailable
    }

    public let presence: Presence
    public let writer: LinuxGateWriterParameter
    public let credentials: LinuxProcessCredentials
    /// The kernel's own verdict: opening `rules` read-only, attempted only when every static check
    /// passed (a non-writer gets `EPERM` on open). `nil` when not attempted.
    public let kernelVerdict: LinuxHostOpenResult?
    /// What a gate probe in the slot found beyond the kernel's facts (K2's
    /// `HostKernelGateProbe`: the daemon's configured writer against the kernel's trimmed value,
    /// where the workspace cgroups sit, the OCI runtime); `nil` when nothing else blocks.
    public let configurationBlocker: String?

    public init(
        presence: Presence, writer: LinuxGateWriterParameter,
        credentials: LinuxProcessCredentials, kernelVerdict: LinuxHostOpenResult?,
        configurationBlocker: String? = nil
    ) {
        self.presence = presence
        self.writer = writer
        self.credentials = credentials
        self.kernelVerdict = kernelVerdict
        self.configurationBlocker = configurationBlocker
    }

    public var isPresent: Bool {
        if case .present = presence { return true }
        return false
    }

    public var mode: WorkspaceGateMode? {
        if case .present(let mode) = presence { return mode }
        return nil
    }

    /// The first reason this process cannot drive the host kernel's gate, actionable; `nil` when it
    /// can (the kernel accepted it).
    public var blocker: String? {
        if let blocker = staticBlocker { return blocker }
        if let configurationBlocker { return configurationBlocker }
        switch kernelVerdict {
        case .opened?: return nil
        case .denied?: return "the kernel refused this process as the gate's writer"
        case .missing?: return "the gate's rules node is missing"
        case .failed(let code)?: return "the gate's rules node could not be opened (errno \(code))"
        case nil: return "the gate's writer check was not run"
        }
    }

    /// The blocker from what can be read without asking the kernel: presence, the boot parameter
    /// and this process's credentials.
    var staticBlocker: String? {
        switch presence {
        case .securityfsUnavailable:
            return "securityfs is not mounted at /sys/kernel/security, so the host kernel's gate "
                + "cannot be checked"
        case .absent:
            return "the host kernel has no hydrangeaOS gate: install hydrangeaOS"
        case .present:
            break
        }
        let key = LinuxGateWriterParameter.key
        let writerPath: String
        switch writer {
        case .absent:
            return "the host kernel's gate accepts only PID 1: boot it with "
                + "\(key)=<this service's cgroup>"
        case .rejected(let value):
            return "the kernel ignored \(key)=\(value): it must be an absolute cgroup path below /"
        case .accepted(let path):
            writerPath = path
        }
        guard let own = credentials.cgroupPath else {
            return "this process's cgroup v2 path is unknown (no 0:: line in /proc/self/cgroup)"
        }
        if own.hasPrefix("/..") {
            return "this process runs in a cgroup namespace, so its cgroup cannot be matched "
                + "against \(key)=\(writerPath)"
        }
        if !LinuxGateWriterParameter.cgroup(own, isUnder: writerPath) {
            return "this process's cgroup \(own) is not \(writerPath) or below it"
        }
        if !credentials.initialUserNamespace {
            return "this process runs in a user namespace, so it cannot hold CAP_MAC_ADMIN in the "
                + "initial one"
        }
        if !credentials.has(capability: LinuxProcessCredentials.capMACAdmin) {
            return "this process lacks CAP_MAC_ADMIN"
        }
        if !credentials.hasDACAccess {
            return "the gate's control nodes are root-only: run as root or with CAP_DAC_OVERRIDE"
        }
        return nil
    }

    /// The kernel accepts this process as the gate's writer, so a host-kernel engine (K2) could
    /// drive it.
    public var writerReady: Bool { blocker == nil }
}

/// The gate-probe slot (C1 plan §4.3.1): the ladder asks it for rung 2's gate half. L3 ships
/// `LinuxHostGateProbe`; K2 may supply its own (for example one that also checks the daemon's
/// configured cgroup) without touching the ladder.
public protocol LinuxHostGateProbing: Sendable {
    func probeGate(kernel: LinuxKernelIdentity) -> LinuxHostGateStatus
}

/// The default gate probe: securityfs presence and mode, the boot parameter, this process's
/// credentials, and, only when all of those pass, one read-only open of `rules` so the kernel
/// itself confirms the predicate. Nothing is ever written.
public struct LinuxHostGateProbe: LinuxHostGateProbing {
    public static let securityfsRoot = "/sys/kernel/security"
    public static let gateDirectory = "/sys/kernel/security/hydrangeaos_gate"

    public let view: any LinuxHostFileView

    public init(view: any LinuxHostFileView) {
        self.view = view
    }

    public func probeGate(kernel: LinuxKernelIdentity) -> LinuxHostGateStatus {
        let presence = presence()
        let writer = kernel.commandLine.gateWriter
        let credentials = LinuxProcessCredentials(reading: view)
        let unconfirmed = LinuxHostGateStatus(
            presence: presence, writer: writer, credentials: credentials, kernelVerdict: nil)
        guard unconfirmed.staticBlocker == nil else { return unconfirmed }
        return LinuxHostGateStatus(
            presence: presence, writer: writer, credentials: credentials,
            kernelVerdict: view.open(Self.gateDirectory + "/rules", mode: .readOnly))
    }

    func presence() -> LinuxHostGateStatus.Presence {
        if view.kind(of: Self.gateDirectory) == .directory {
            let mode = view.contents(of: Self.gateDirectory + "/mode")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap(WorkspaceGateMode.init(rawValue:))
            return .present(mode: mode)
        }
        // `/sys/kernel/security` exists as an empty mount point when securityfs is not mounted;
        // its `lsm` file is what proves the mount.
        return view.contents(of: Self.securityfsRoot + "/lsm") == nil
            ? .securityfsUnavailable : .absent
    }
}
#endif
