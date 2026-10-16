#if os(Linux)
import Foundation

/// Whether this process can drive KVM, which rung 1 (microVMs) needs (C1 plan §4.3).
public enum LinuxKVMStatus: Sendable, Equatable {
    /// `/dev/kvm` is a character device this process can open read-write.
    case usable
    /// No `/dev/kvm`: no hardware virtualization, or a guest without nested virtualization.
    case absent
    /// `/dev/kvm` exists but is not a character device.
    case notADevice
    /// `/dev/kvm` exists but this process may not open it (not in the `kvm` group).
    case denied
    case failed(Int32)

    public static let devicePath = "/dev/kvm"

    /// Stat, then open read-write and close: what a VMM does first, and nothing more. The KVM API
    /// version ioctl is left to the microVM engine (L1), which opens the device for real.
    public init(probing view: any LinuxHostFileView) {
        switch view.kind(of: Self.devicePath) {
        case nil:
            self = .absent
        case .characterDevice?:
            switch view.open(Self.devicePath, mode: .readWrite) {
            case .opened: self = .usable
            case .missing: self = .absent
            case .denied: self = .denied
            case .failed(let code): self = .failed(code)
            }
        case .some:
            self = .notADevice
        }
    }

    public var isUsable: Bool { self == .usable }

    /// Actionable, for the profile's `unavailable` reasons; `nil` when usable.
    public var reason: String? {
        switch self {
        case .usable: return nil
        case .absent: return "no /dev/kvm: enable nested virtualization on this instance"
        case .notADevice: return "/dev/kvm is not a character device"
        case .denied:
            return "/dev/kvm is not accessible to this process: add its user to the kvm group"
        case .failed(let code): return "/dev/kvm could not be opened (errno \(code))"
        }
    }
}
#endif
