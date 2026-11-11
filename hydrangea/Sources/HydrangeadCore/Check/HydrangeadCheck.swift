import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
#if os(Linux)
import HydrangeaWorkspacesLinux
#endif

/// The host ladder (C1 plan §4.3) as the daemon reports it: a plain value on every platform, so the
/// report renders and tests the same everywhere. On Linux it is `LinuxHostProbe`'s report.
public struct HydrangeadLadderReport: Sendable, Equatable {
    public struct Rung: Sendable, Equatable {
        public let number: Int
        public let name: String
        /// nil = chosen; otherwise why it was skipped, or "not reached" below the chosen rung.
        public let skipped: String?
    }

    public let platform: String
    public let kernelRelease: String?
    public let architecture: String?
    public let hydrangeaOSKernel: Bool
    public let kvm: String
    public let gate: String
    public let rungs: [Rung]
    public let chosen: String
    public let linuxVM: String
    public let containers: String
}

/// What `hydrangead --check` prints: the configuration it read, the ladder, the host profile the
/// engines fold into, the workspace naming and policy, the tool endpoint, the plugins and the node.
public struct HydrangeadCheckReport: Sendable {
    public let configurationPath: String?
    public let configuration: HydrangeadConfiguration
    public let ladder: HydrangeadLadderReport
    public let profile: WorkspaceHostProfile
    public let plugins: [(BackendID, HydrangeadPluginRegistry.Availability)]
    /// The plugin targets this build links, with the ids each serves.
    public let linkedPlugins: [HydrangeadPluginRegistry.Plugin]
    /// The provider logins and keys the daemon holds, and the state of each login.
    public let credentials: HydrangeadCredentialReport
    /// The node kind and where it came from (configured, default, or kept from an existing
    /// identity).
    public let nodeKind: HydrangeadNodeKindResolution

    /// The ladder's rung 2 is the one in use.
    public var onHostKernelRung: Bool { ladder.chosen == "hostKernel" }

    /// Why rung 2 is not in use: the first thing that blocks it, spelled out; `nil` when it is in
    /// use or a better rung was taken.
    public var hostKernelBlocker: String? {
        ladder.rungs.first { $0.number == 2 }?.skipped.flatMap { $0 == "not reached" ? nil : $0 }
    }

    /// Probe this host with the engines this build has (the host-kernel engine on Linux; the
    /// microVM engine is L2's).
    public static func probe(
        configuration: HydrangeadConfiguration, path: String?,
        plugins: HydrangeadPluginRegistry = HydrangeadPluginRegistry(), hostInUse: Int = 0,
        nodeKind: HydrangeadNodeKindResolution? = nil
    ) async -> HydrangeadCheckReport {
        let (ladder, profile) = await probeHost(configuration: configuration, hostInUse: hostInUse)
        return HydrangeadCheckReport(
            configurationPath: path, configuration: configuration, ladder: ladder,
            profile: profile, plugins: plugins.report, linkedPlugins: plugins.plugins,
            credentials: HydrangeadCredentialReport.read(configuration: configuration),
            nodeKind: nodeKind ?? HydrangeadNodeKindResolution.resolve(configuration))
    }

    #if os(Linux)
    static func probeHost(configuration: HydrangeadConfiguration, hostInUse: Int) async
        -> (HydrangeadLadderReport, WorkspaceHostProfile)
    {
        let probe = HydrangeadHostKernel(configuration: configuration, execGate: nil).probe
        return (ladder(from: probe.report()), await probe.profile(hostInUse: hostInUse))
    }

    /// The Linux probe's report, as plain text facts.
    public static func ladder(from report: LinuxHostProbeReport) -> HydrangeadLadderReport {
        let rungs = LinuxHostRung.allCases.map { rung -> HydrangeadLadderReport.Rung in
            let skipped: String?
            if rung == report.rung {
                skipped = nil
            } else if rung > report.rung {
                skipped = "not reached"
            } else {
                skipped = report.skipped[rung] ?? "skipped"
            }
            return .init(number: rung.rawValue, name: rung.description, skipped: skipped)
        }
        return HydrangeadLadderReport(
            platform: "linux", kernelRelease: report.kernel.release,
            architecture: report.kernel.architecture,
            hydrangeaOSKernel: report.kernel.isHydrangeaOSBuild, kvm: describe(report.kvm),
            gate: describe(report.gate), rungs: rungs, chosen: report.rung.description,
            linuxVM: report.linuxVMReason.map { "unavailable: \($0)" } ?? "available",
            containers: report.containerReason.map { "unavailable: \($0)" } ?? "available")
    }

    static func describe(_ kvm: LinuxKVMStatus) -> String {
        kvm.reason.map { "unusable (\($0))" } ?? "usable"
    }

    static func describe(_ gate: LinuxHostGateStatus) -> String {
        let presence: String
        switch gate.presence {
        case .present(let mode): presence = "present (mode \(mode?.rawValue ?? "unknown"))"
        case .absent: presence = "absent"
        case .securityfsUnavailable: presence = "securityfs not mounted"
        }
        let writer: String
        switch gate.writer {
        case .absent: writer = "no writer parameter"
        case .rejected(let value): writer = "writer parameter rejected (\(value))"
        case .accepted(let path): writer = "writer cgroup \(path)"
        }
        return "\(presence); \(writer)" + (gate.blocker.map { "; \($0)" } ?? "")
    }
    #else
    static func probeHost(configuration: HydrangeadConfiguration, hostInUse: Int) async
        -> (HydrangeadLadderReport, WorkspaceHostProfile)
    {
        let ladder = HydrangeadLadderReport(
            platform: "other", kernelRelease: nil, architecture: nil, hydrangeaOSKernel: false,
            kvm: "not probed", gate: "not probed",
            rungs: [.init(number: 3, name: "shellOnly", skipped: nil)], chosen: "shellOnly",
            linuxVM: "unavailable: the host ladder is probed on Linux only",
            containers: "unavailable: the host ladder is probed on Linux only")
        let profile = WorkspaceHostProfile(
            offers: [
                .init(
                    workspaceClass: .host, engine: .host, nativeArchitectures: [], capacity: nil,
                    inUse: hostInUse, coverage: .shellOnly, kernelGate: .notApplicable)
            ],
            unavailable: Dictionary(
                uniqueKeysWithValues: WorkspaceClass.allCases.filter { $0 != .host }.map {
                    ($0, "the host ladder is probed on Linux only")
                }))
        return (ladder, profile)
    }
    #endif

    /// The report as `--check` prints it.
    public func rendered() -> String {
        var lines: [String] = []
        lines.append("hydrangead check")
        lines.append("config: \(configurationPath ?? "(defaults)")")
        lines.append("host: \(configuration.hostName)")
        lines.append("")
        lines.append("host ladder (\(ladder.platform))")
        lines.append(
            "  kernel: \(ladder.kernelRelease ?? "unknown") (\(ladder.architecture ?? "unknown arch"))"
                + (ladder.hydrangeaOSKernel ? ", hydrangeaOS build" : ""))
        lines.append("  kvm: \(ladder.kvm)")
        lines.append("  gate: \(ladder.gate)")
        for rung in ladder.rungs {
            lines.append(
                "  rung \(rung.number) \(rung.name): \(rung.skipped.map { "skipped: \($0)" } ?? "CHOSEN")")
        }
        lines.append("  containers: \(ladder.containers)")
        lines.append("  linux VM: \(ladder.linuxVM)")
        lines.append("")
        lines.append("host profile")
        for offer in profile.offers {
            lines.append(
                "  offer \(offer.workspaceClass.rawValue): engine \(offer.engine), arch "
                    + "[\(offer.nativeArchitectures.joined(separator: ", "))], coverage "
                    + "\(offer.coverage.level.rawValue) [\((offer.coverage.facets ?? []).map(\.rawValue).joined(separator: ", "))], kernel gate \(Self.describe(offer.kernelGate)), "
                    + "capacity \(offer.capacity.map(String.init) ?? "unbounded"), in use \(offer.inUse)")
        }
        for workspaceClass in WorkspaceClass.allCases {
            guard let reason = profile.unavailable[workspaceClass] else { continue }
            lines.append("  unavailable \(workspaceClass.rawValue): \(reason)")
        }
        lines.append("")
        let naming = configuration.naming.workspaceNaming
        let policy = configuration.policy
        lines.append("workspaces")
        lines.append(
            "  naming: prefix \(naming.prefix), channel suffix \"\(naming.channelSuffix)\", "
                + "session container e.g. \(naming.sessionContainer(for: SessionID(rawValue: "0123456789ABCDEF")))")
        lines.append(
            "  policy: gate \(policy.gateMode.rawValue) "
                + (onHostKernelRung ? "(the host kernel's gate)" : "(no gate off the host-kernel rung)")
                + ", idle "
                + "\(Int(policy.defaultIdleTimeoutSeconds))s, done-reap grace "
                + "\(Int(policy.doneReapGraceSeconds))s, max VMs \(policy.maxConcurrentVMs)")
        lines.append("  launchers: host" + (onHostKernelRung ? ", container (host-kernel engine)" : ""))
        let kernel = configuration.workspaces
        lines.append("")
        lines.append("host kernel rung")
        lines.append(
            "  cgroups \(kernel.cgroupMount)\(kernel.cgroupParent), writer cgroup "
                + (kernel.writerCgroup ?? "(not compared with the kernel's)")
                + ", runtime \(kernel.runtime), network \(kernel.network)")
        lines.append(
            "  image \(kernel.image) (\(kernel.imageLayouts.count) layouts, "
                + "\(kernel.rootfsDirectories.count) directories), state "
                + configuration.workspacesStateRoot)
        lines.append(
            "  control socket in the container: \(kernel.controlSocketGuestPath), bridge port "
                + "\(kernel.controlBridgePort)")
        lines.append(
            "  " + (onHostKernelRung ? "IN USE" : "not in use: \(hostKernelBlocker ?? "see the ladder")"))
        lines.append("")
        lines.append("tool endpoint")
        lines.append(
            "  server \(configuration.toolEndpoint.serverName), token env "
                + "\(configuration.toolEndpoint.tokenEnvVar)")
        lines.append("  socket \(configuration.toolSocketPath), loopback \(configuration.toolEndpoint.loopbackHost)")
        lines.append("  SDK tools: approve")
        lines.append("")
        lines.append("plugins")
        for plugin in linkedPlugins {
            lines.append(
                "  linked \(plugin.name): serves [\(plugin.backends.map(\.rawValue).joined(separator: ", "))], "
                    + plugin.availability)
        }
        for (id, availability) in plugins {
            switch availability {
            case .installed(let plugin): lines.append("  \(id.rawValue): installed (\(plugin))")
            case .notInstalled(let reason): lines.append("  \(id.rawValue): \(reason)")
            }
        }
        lines.append("")
        lines.append("credentials")
        lines += credentials.rendered
        lines.append("")
        lines.append("node")
        lines.append(
            "  profile headless, \(nodeKind.checkDescription), transports "
                + "[\(configuration.node.transports.map(\.rawValue).sorted().joined(separator: ", "))], "
                + "store \(configuration.nodeStoreRoot.path)")
        if let warning = nodeKind.checkWarning { lines.append("  \(warning)") }
        lines.append(
            "  persistence: identity, paired devices, settings and secrets below the store "
                + "(not the account's home)")
        lines.append("")
        lines.append("control")
        let control = configuration.control
        let access =
            control.allowedGroups.isEmpty
            ? "the daemon's user only"
            : "the daemon's user and groups [\(control.allowedGroups.joined(separator: ", "))]"
        lines.append(
            "  socket \(configuration.controlSocketPath), api hydrangead-control v1, "
                + "peer credentials: \(access)")
        lines.append(
            "  v0 socket: "
                + (control.legacyV0
                    ? "\(configuration.legacyControlSocketPath) (filesystem auth only; removed in a later release)"
                    : "off"))
        lines.append("")
        lines.append("coexistence")
        lines += HydrangeadCoexistence.lines(configuration: configuration)
        return lines.joined(separator: "\n") + "\n"
    }

    static func describe(_ gate: WorkspaceGateAvailability) -> String {
        switch gate {
        case .available: return "available"
        case .unavailable(let why): return "unavailable (\(why))"
        case .notApplicable: return "not applicable"
        }
    }
}
