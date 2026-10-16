#if os(Linux)
import Foundation
import Glibc
import HydrangeaWorkspaces

/// The microVM rung as one value (C1 plan §4.3 rung 1): the engine, and the readiness check the
/// ladder runs once `/dev/kvm` opens. The check stays cheap (a `PATH` lookup per binary and one
/// ioctl): the VMM and the share daemon must be installed, and KVM must answer API version 12, the
/// only one the kernel has ever reported.
public struct MicroVMRung: Sendable {
    public let engine: MicroVMContainerEngine
    public let binaries: CloudHypervisorBinaries
    /// `nil` skips the ioctl (tests drive the ladder with a fake `/dev/kvm`).
    public let kvmDevice: String?

    public init(
        engine: MicroVMContainerEngine, binaries: CloudHypervisorBinaries = .init(),
        kvmDevice: String? = LinuxKVMStatus.devicePath
    ) {
        self.engine = engine
        self.binaries = binaries
        self.kvmDevice = kvmDevice
    }

    /// The expected `KVM_GET_API_VERSION`.
    public static let kvmAPIVersion: Int32 = 12

    /// Why rung 1 cannot run on this host; `nil` when it can.
    public func blocker() -> String? {
        if !CloudHypervisorBinaries.isInstalled(binaries.cloudHypervisor) {
            return "/dev/kvm is usable, but cloud-hypervisor is not installed: install the "
                + "cloud-hypervisor package"
        }
        if !CloudHypervisorBinaries.isInstalled(binaries.virtiofsd) {
            return "/dev/kvm is usable, but virtiofsd is not installed: install the virtiofsd package"
        }
        if !CloudHypervisorBinaries.isInstalled(binaries.unshare) {
            return "/dev/kvm is usable, but unshare (util-linux) is not installed"
        }
        if let kvmDevice, let version = Self.kvmAPIVersion(device: kvmDevice), version != Self.kvmAPIVersion {
            return "\(kvmDevice) reports KVM API version \(version), not \(Self.kvmAPIVersion)"
        }
        return nil
    }

    /// `KVM_GET_API_VERSION` (`_IO(0xAE, 0x00)`); `nil` when the device cannot be opened or does not
    /// answer the ioctl (the KVM probe already explained an unopenable device).
    public static func kvmAPIVersion(device: String) -> Int32? {
        let fd = open(device, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let version = ioctl(fd, UInt(0xAE00))
        return version < 0 ? nil : version
    }
}

extension LinuxHostProbe {
    /// The ladder with L2's rung filled: the microVM slot holds `microVM.engine`, taken exactly when
    /// `/dev/kvm` opens read-write and `microVM.blocker()` finds nothing; with `hostKernel`, K2's
    /// rung and gate probe fill rung 2 as ``init(view:hostKernel:microVM:linuxVM:)`` does.
    public init(
        view: any LinuxHostFileView = LinuxHostFileSystem(), microVM: MicroVMRung,
        hostKernel: HostKernelRung? = nil, linuxVM: (any VMWorkspaceEngine)? = nil
    ) {
        self.init(
            view: view,
            engines: LinuxHostEngines(
                microVM: microVM.engine, hostKernel: hostKernel?.engine, linuxVM: linuxVM,
                microVMBlocker: { microVM.blocker() }),
            gateProbe: hostKernel?.gateProbe)
    }
}
#endif
