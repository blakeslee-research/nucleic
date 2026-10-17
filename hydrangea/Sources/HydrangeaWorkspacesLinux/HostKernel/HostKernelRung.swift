#if os(Linux)
import Foundation
import HydrangeaWorkspaces

/// Rung 2's gate probe (C1 plan §4.3.1, K2), the ladder's ``LinuxHostGateProbing`` slot. It runs
/// L3's ``LinuxHostGateProbe`` (the gate's presence, the boot parameter, this process's cgroup and
/// capabilities, then one read-only open of `rules` as the kernel's own verdict), and adds what
/// only the host-kernel engine knows:
///
/// - the daemon's configured writer cgroup must equal the kernel's writer **as the kernel trimmed
///   it at boot** (`hydrangeaos_gate.writer=/a/b/` is stored as `/a/b`), so a unit file and a
///   cmdline that differ only by a trailing `/` agree, and any other difference is named;
/// - the engine's workspace cgroups must sit outside the writer's subtree, so no container
///   process is ever inside the cgroup the kernel trusts;
/// - the OCI runtime must be installed.
///
/// Nothing is written.
public struct HostKernelGateProbe: LinuxHostGateProbing {
    public let base: LinuxHostGateProbe
    /// The writer cgroup the daemon is configured for (its unit's cgroup); `nil` skips the check.
    public let configuredWriter: String?
    /// Where the engine puts container cgroups; `nil` skips the check.
    public let cgroups: HostKernelCgroups?
    /// The OCI runtime binary; `nil` skips the check.
    public let runtimeBinary: String?

    public init(
        view: any LinuxHostFileView, configuredWriter: String? = nil,
        cgroups: HostKernelCgroups? = nil, runtimeBinary: String? = "crun"
    ) {
        self.base = LinuxHostGateProbe(view: view)
        self.configuredWriter = configuredWriter
        self.cgroups = cgroups
        self.runtimeBinary = runtimeBinary
    }

    public func probeGate(kernel: LinuxKernelIdentity) -> LinuxHostGateStatus {
        let status = base.probeGate(kernel: kernel)
        return LinuxHostGateStatus(
            presence: status.presence, writer: status.writer, credentials: status.credentials,
            kernelVerdict: status.kernelVerdict,
            configurationBlocker: configurationBlocker(writer: status.writer))
    }

    /// The first engine-side reason rung 2 cannot run; `nil` when nothing blocks.
    func configurationBlocker(writer: LinuxGateWriterParameter) -> String? {
        let key = LinuxGateWriterParameter.key
        if let configuredWriter {
            guard let configured = LinuxGateWriterParameter.acceptedPath(configuredWriter) else {
                return "the configured writer cgroup \(configuredWriter) is not a value the kernel "
                    + "accepts for \(key)"
            }
            if let kernel = writer.path, kernel != configured {
                return "the kernel's \(key) is \(kernel) (as trimmed at boot), but this daemon is "
                    + "configured for \(configured)"
            }
        }
        if let cgroups, let kernel = writer.path,
            LinuxGateWriterParameter.cgroup(cgroups.parent, isUnder: kernel)
        {
            return "the workspace cgroups (\(cgroups.parent)) are inside the writer cgroup "
                + "\(kernel): put them outside it, so no container process sits in the subtree "
                + "the kernel trusts"
        }
        if let runtimeBinary, (try? HostKernelCommand.resolve(runtimeBinary)) == nil {
            return "the OCI runtime \(runtimeBinary) is not installed: install the crun package"
        }
        return nil
    }
}

/// The host-kernel rung as one value (C1 plan §4.3.1): the host kernel's gate, the engine over it,
/// and the gate probe that decides whether the ladder may take it.
public struct HostKernelRung: Sendable {
    public let gate: HostKernelGate
    public let engine: HostKernelContainerEngine
    public let gateProbe: HostKernelGateProbe

    /// - Parameters:
    ///   - configuration: the engine's; its `gate` is replaced by `gate`.
    ///   - configuredWriter: the daemon's writer cgroup, compared with the kernel's.
    public init(
        configuration: HostKernelContainerEngine.Configuration,
        gate: HostKernelGate = HostKernelGate(), view: any LinuxHostFileView = LinuxHostFileSystem(),
        configuredWriter: String? = nil, runtimeBinary: String? = "crun"
    ) {
        var configuration = configuration
        configuration.gate = gate
        self.gate = gate
        self.engine = HostKernelContainerEngine(configuration: configuration)
        self.gateProbe = HostKernelGateProbe(
            view: view, configuredWriter: configuredWriter, cgroups: configuration.cgroups,
            runtimeBinary: runtimeBinary)
    }
}

extension LinuxHostProbe {
    /// The ladder with K2's rung filled: the host-kernel slot holds `hostKernel.engine` and the
    /// gate-probe slot `hostKernel.gateProbe`, so rung 2 is taken exactly when the kernel has the
    /// gate, the cmdline names a writer, this process's cgroup and capabilities pass, the kernel
    /// agrees, and the daemon's configuration lines up with all of it.
    public init(
        view: any LinuxHostFileView = LinuxHostFileSystem(), hostKernel: HostKernelRung,
        microVM: (any ContainerWorkspaceEngine)? = nil, linuxVM: (any VMWorkspaceEngine)? = nil
    ) {
        self.init(
            view: view,
            engines: LinuxHostEngines(
                microVM: microVM, hostKernel: hostKernel.engine, linuxVM: linuxVM),
            gateProbe: hostKernel.gateProbe)
    }
}
#endif
