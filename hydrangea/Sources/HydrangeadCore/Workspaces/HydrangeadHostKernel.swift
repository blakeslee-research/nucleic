#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux

/// The host-kernel rung as `hydrangead` builds it (D1 slice 3, C1 plan §4.3.1): K2's engine over
/// `crun`, the one host gate, and the ladder probe that decides whether any of it may be used.
///
/// Nothing here starts a process or writes a file: building the rung is cheap, and the engine acts
/// only when a lease asks for a container. The ladder takes rung 2 exactly when the kernel has the
/// gate, its cmdline names a writer cgroup, this process sits in that cgroup as uid 0 with
/// `CAP_MAC_ADMIN`, the configured writer and workspace cgroup line up with the kernel's, and
/// `crun` is installed. Every other daemon (an ordinary user, a stock kernel) stays shell-only and
/// is told which of those did not hold.
public struct HydrangeadHostKernel: Sendable {
    public let configuration: HydrangeadConfiguration.Workspaces
    public let view: any LinuxHostFileView
    public let rung: HostKernelRung
    public let probe: LinuxHostProbe
    public let guestContract: WorkspaceGuestContract

    /// - Parameter execGate: the daemon's gate coordinator, which binds each attributed exec to its
    ///   session's subject before the process starts.
    public init(configuration: HydrangeadConfiguration, execGate: (any WorkspaceExecGate)?) {
        let workspaces = configuration.workspaces
        self.configuration = workspaces
        let view = LinuxHostFileSystem(root: workspaces.hostRoot)
        self.view = view
        let contract = Self.guestContract(workspaces)
        self.guestContract = contract
        let gate = HostKernelGate(
            directory: Self.gateDirectory(root: workspaces.hostRoot),
            cgroupMount: workspaces.cgroupMount)
        let stateRoot = configuration.workspacesStateRoot
        let rung = HostKernelRung(
            configuration: .init(
                stateRoot: stateRoot,
                cgroups: HostKernelCgroups(
                    mount: workspaces.cgroupMount, parent: workspaces.cgroupParent),
                rootfs: HydrangeadRootfsSource(
                    directories: HostKernelDirectoryRootfs(directories: workspaces.rootfsDirectories),
                    layouts: HostKernelOCILayoutRootfs(
                        layouts: workspaces.imageLayouts, cacheRoot: stateRoot + "/rootfs")),
                runtime: CrunRuntime(binary: workspaces.runtime, stateRoot: stateRoot + "/run"),
                defaultImage: workspaces.image,
                network: HostKernelNetwork(rawValue: workspaces.network) ?? .host,
                guestContract: contract, gate: gate, execGate: execGate),
            gate: gate, view: view, configuredWriter: workspaces.writerCgroup,
            runtimeBinary: workspaces.runtime)
        self.rung = rung
        self.probe = LinuxHostProbe(
            view: view, engines: LinuxHostEngines(hostKernel: rung.engine),
            gateProbe: HydrangeadRungGateProbe(inner: rung.gateProbe))
    }

    /// The engine rung 2 serves containers through.
    public var engine: HostKernelContainerEngine { rung.engine }

    /// The gate's securityfs directory under `root` (`/` is the real host).
    static func gateDirectory(root: String) -> String {
        guard root != "/", !root.isEmpty else { return HostKernelGate.defaultDirectory }
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        return base + HostKernelGate.defaultDirectory
    }

    /// The control socket the engine relays into every container, as the image's ABI names it.
    static func guestContract(_ workspaces: HydrangeadConfiguration.Workspaces)
        -> WorkspaceGuestContract
    {
        WorkspaceGuestContract(
            relayedSockets: [
                .init(
                    name: WorkspaceGuestContract.controlSocketName,
                    guestPath: workspaces.controlSocketGuestPath,
                    bridgePort: workspaces.controlBridgePort)
            ], controlBridgeGuestPath: "", vmAgentPort: 0)
    }
}

/// K2's gate probe plus the one fact only the daemon knows: rung 2 runs containers with `crun` as
/// root (no user namespace, cgroups created under the cgroup2 mount), so the daemon must be uid 0
/// as well as pass the kernel's writer check. Without it an ordinary-user daemon with
/// `CAP_MAC_ADMIN` and `CAP_DAC_OVERRIDE` would be offered a rung it could not run.
struct HydrangeadRungGateProbe: LinuxHostGateProbing {
    let inner: HostKernelGateProbe

    func probeGate(kernel: LinuxKernelIdentity) -> LinuxHostGateStatus {
        let status = inner.probeGate(kernel: kernel)
        var blocker = status.configurationBlocker
        if blocker == nil, let uid = status.credentials.effectiveUID, uid != 0 {
            blocker = "the host-kernel engine runs containers with crun as root: run hydrangead "
                + "as uid 0 (this process is uid \(uid))"
        }
        return LinuxHostGateStatus(
            presence: status.presence, writer: status.writer, credentials: status.credentials,
            kernelVerdict: status.kernelVerdict, configurationBlocker: blocker)
    }
}

/// Image roots from either of the daemon's two sources: a local OCI layout when the image has one
/// configured, else an unpacked directory.
struct HydrangeadRootfsSource: HostKernelRootfsSource {
    let directories: HostKernelDirectoryRootfs
    let layouts: HostKernelOCILayoutRootfs

    private func source(for image: String) -> any HostKernelRootfsSource {
        layouts.layouts[image] != nil ? layouts : directories
    }

    func rootfs(
        for image: String, progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        try await source(for: image).rootfs(for: image, progress: progress)
    }

    func isCached(_ image: String) -> Bool { source(for: image).isCached(image) }

    func remove(_ image: String) async { await source(for: image).remove(image) }
}
#endif
