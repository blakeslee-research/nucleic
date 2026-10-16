#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The rungs of the no-KVM ladder (C1 plan §4.3), best first.
public enum LinuxHostRung: Int, Sendable, Comparable, CaseIterable, CustomStringConvertible {
    /// `/dev/kvm` usable: containers are cloud-hypervisor microVMs (L1–L2).
    case microVM = 1
    /// No KVM, but the host kernel is hydrangeaOS with the gate and accepts this process as its
    /// writer: containers are namespaces and cgroups on the host under `crun` (K2).
    case hostKernel = 2
    /// Neither: sessions run in place with hydrashell as the shell; no container classes.
    case shellOnly = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .microVM: return "microVM"
        case .hostKernel: return "hostKernel"
        case .shellOnly: return "shellOnly"
        }
    }

    /// What a session in a container on this rung gets; rung 3 has no container, only the shell.
    public var coverage: HydrangeaTraceCoverage {
        self == .shellOnly ? .shellOnly : .containerWithShell
    }
}

/// The engine slots the ladder fills a rung from. An empty slot means this build has no engine
/// for that rung yet, and the ladder falls past it with that reason: the microVM slot is L2's
/// `MicroVMContainerEngine`, the host-kernel slot K2's `HostKernelContainerEngine`, and the Linux
/// VM slot the later cloud-hypervisor VM engine. A host that leaves the host-kernel slot empty
/// reports rung 2 as unavailable on a hydrangeaOS host without KVM and takes rung 3;
/// `LinuxHostProbe(view:hostKernel:)` (K2) fills it together with its gate probe.
public struct LinuxHostEngines: Sendable {
    public var microVM: (any ContainerWorkspaceEngine)?
    public var hostKernel: (any ContainerWorkspaceEngine)?
    public var linuxVM: (any VMWorkspaceEngine)?
    /// Why the microVM engine in the slot cannot run even though `/dev/kvm` opens (its VMM or share
    /// daemon is not installed, KVM answers an unexpected API version); `nil` when ready or when
    /// there is no check. L2's `MicroVMRung` supplies it, so a host missing cloud-hypervisor falls to
    /// rung 2 or 3 with that reason instead of offering containers it cannot start.
    public var microVMBlocker: (@Sendable () -> String?)?

    public init(
        microVM: (any ContainerWorkspaceEngine)? = nil,
        hostKernel: (any ContainerWorkspaceEngine)? = nil,
        linuxVM: (any VMWorkspaceEngine)? = nil,
        microVMBlocker: (@Sendable () -> String?)? = nil
    ) {
        self.microVM = microVM
        self.hostKernel = hostKernel
        self.linuxVM = linuxVM
        self.microVMBlocker = microVMBlocker
    }

    /// No container or VM engine: every Linux host is shell-only.
    public static let none = LinuxHostEngines()
}

/// One probe of a Linux host: the facts read, the rung chosen, and why each better rung was not.
public struct LinuxHostProbeReport: Sendable, Equatable {
    public let kernel: LinuxKernelIdentity
    public let kvm: LinuxKVMStatus
    public let gate: LinuxHostGateStatus
    public let rung: LinuxHostRung
    /// For each rung better than `rung`, why it was not taken (actionable).
    public let skipped: [LinuxHostRung: String]
    /// Whether the Linux VM class can be served (KVM and an engine in the slot).
    public let linuxVMReason: String?

    public init(
        kernel: LinuxKernelIdentity, kvm: LinuxKVMStatus, gate: LinuxHostGateStatus,
        rung: LinuxHostRung, skipped: [LinuxHostRung: String], linuxVMReason: String?
    ) {
        self.kernel = kernel
        self.kvm = kvm
        self.gate = gate
        self.rung = rung
        self.skipped = skipped
        self.linuxVMReason = linuxVMReason
    }

    /// Why container classes are unavailable on rung 3; `nil` on rungs 1 and 2. A host with neither
    /// KVM nor a hydrangeaOS kernel gets the plan's one-line advice; otherwise both rungs' reasons.
    public var containerReason: String? {
        guard rung == .shellOnly else { return nil }
        if kvm == .absent, gate.presence == .absent || gate.presence == .securityfsUnavailable,
            !kernel.isHydrangeaOSBuild
        {
            return "no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS"
        }
        return [skipped[.microVM], skipped[.hostKernel]].compactMap { $0 }.joined(separator: "; ")
    }
}

/// The Linux host's side of `WorkspaceHost.probe()` (C1 plan §4.3, slice L3): reads the host,
/// picks the best rung an engine slot can serve, and reports it into the profile. Cheap: a few
/// stats, small procfs/securityfs reads, one open of `/dev/kvm` and, only when every static check
/// passes, one read-only open of the gate's `rules` node. Nothing is written.
public struct LinuxHostProbe: Sendable {
    public let view: any LinuxHostFileView
    public let engines: LinuxHostEngines
    public let gateProbe: any LinuxHostGateProbing

    public init(
        view: any LinuxHostFileView = LinuxHostFileSystem(),
        engines: LinuxHostEngines = .none,
        gateProbe: (any LinuxHostGateProbing)? = nil
    ) {
        self.view = view
        self.engines = engines
        self.gateProbe = gateProbe ?? LinuxHostGateProbe(view: view)
    }

    public func report() -> LinuxHostProbeReport {
        let kernel = LinuxKernelIdentity(reading: view)
        let kvm = LinuxKVMStatus(probing: view)
        let gate = gateProbe.probeGate(kernel: kernel)
        var skipped: [LinuxHostRung: String] = [:]

        let rung: LinuxHostRung
        let microVMReason = kvm.reason
            ?? (engines.microVM == nil
                ? "/dev/kvm is usable, but this build has no microVM container engine"
                : engines.microVMBlocker?())
        let hostKernelReason = gate.blocker
            ?? (engines.hostKernel == nil
                ? "the host kernel's gate accepts this process as its writer, but this build has "
                    + "no host-kernel container engine" : nil)
        if microVMReason == nil {
            rung = .microVM
        } else if hostKernelReason == nil {
            rung = .hostKernel
            skipped[.microVM] = microVMReason
        } else {
            rung = .shellOnly
            skipped[.microVM] = microVMReason
            skipped[.hostKernel] = hostKernelReason
        }

        let linuxVMReason = kvm.reason
            ?? (engines.linuxVM == nil ? "this build has no Linux VM engine" : nil)
        return LinuxHostProbeReport(
            kernel: kernel, kvm: kvm, gate: gate, rung: rung, skipped: skipped,
            linuxVMReason: linuxVMReason)
    }

    /// The host's profile: the host class always (hydrashell, shell-only coverage, no kernel
    /// control), the chosen rung's container engine's own offers, the Linux VM engine's when KVM
    /// allows, and an actionable `unavailable` reason for every class nothing serves.
    public func profile(hostInUse: Int = 0) async -> WorkspaceHostProfile {
        let report = report()
        let host = WorkspaceHostProfile(offers: [
            .init(
                workspaceClass: .host, engine: .host,
                nativeArchitectures: report.kernel.architecture.map { [$0] } ?? [],
                capacity: nil, inUse: hostInUse, coverage: .shellOnly,
                kernelGate: .notApplicable),
        ])
        var profiles = [host]
        switch report.rung {
        case .microVM:
            if let engine = engines.microVM { profiles.append(await engine.probe()) }
        case .hostKernel:
            if let engine = engines.hostKernel { profiles.append(await engine.probe()) }
        case .shellOnly:
            break
        }
        if report.linuxVMReason == nil, let engine = engines.linuxVM {
            profiles.append(await engine.probe())
        }

        var reasons: [WorkspaceClass: String] = [
            .macOSVM: "macOS guests need an Apple silicon Mac",
            .linuxVM: report.linuxVMReason ?? "the Linux VM engine reported no offer",
        ]
        let containerReason = report.containerReason
            ?? "the \(report.rung) container engine reported no offer for this class"
        for workspaceClass in WorkspaceClass.allCases where workspaceClass.isContainer {
            reasons[workspaceClass] = containerReason
        }
        profiles.append(WorkspaceHostProfile(offers: [], unavailable: reasons))
        return .merging(profiles)
    }
}
#endif
