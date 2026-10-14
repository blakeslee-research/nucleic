import Foundation
import HydrangeaProtocol

/// What kind of place a process runs in. The role decides privilege, gate subjects and lifetime;
/// the engine that serves it is the host's business (C1 plan §1.2).
public enum WorkspaceClass: String, Sendable, Codable, CaseIterable {
    /// The host itself (host_exec, host-placed runs).
    case host
    /// One session's own Linux container (per-session sandbox).
    case sessionContainer
    /// A shared Linux container that several sessions exec into.
    case controlContainer
    /// An agent-created throwaway box; root inside.
    case scratchContainer
    /// A macOS guest (Virtualization; Apple silicon only).
    case macOSVM
    /// A full Linux guest with a desktop (computer use).
    case linuxVM

    /// The wire class presence publishes for this workspace class (RUNNER §4.1). `nil` for
    /// `.host`, which is not an environment another member can lease.
    public var environmentClass: EnvironmentClass? {
        switch self {
        case .host: return nil
        case .sessionContainer, .controlContainer, .scratchContainer: return .linuxContainer
        case .macOSVM: return .macVM
        case .linuxVM: return .linuxVM
        }
    }

    /// Whether this class is a Linux container served by a `ContainerWorkspaceEngine`.
    public var isContainer: Bool {
        switch self {
        case .sessionContainer, .controlContainer, .scratchContainer: return true
        case .host, .macOSVM, .linuxVM: return false
        }
    }

    /// Whether this class is a full guest served by a `VMWorkspaceEngine`.
    public var isVM: Bool { self == .macOSVM || self == .linuxVM }
}

/// Which guest operating system a VM boots. Raw values equal the embedding app's `GuestOS`, which
/// becomes a typealias of this type when the VM engine moves (C1 plan §1.1 name rule, slice D4).
public enum WorkspaceGuestOS: String, Sendable, Equatable, Codable, CaseIterable {
    case macOS
    case linux

    /// The workspace class a VM of this OS serves.
    public var workspaceClass: WorkspaceClass {
        switch self {
        case .macOS: return .macOSVM
        case .linux: return .linuxVM
        }
    }
}

/// A workspace's logical identity: the stable name the policy layer keys it on, and its class.
/// Shared control containers run under a different, randomized physical name (see
/// `WorkspaceLease.physicalName`).
public struct WorkspaceID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let name: String
    public let workspaceClass: WorkspaceClass

    public init(name: String, workspaceClass: WorkspaceClass) {
        self.name = name
        self.workspaceClass = workspaceClass
    }

    public var description: String { "\(workspaceClass.rawValue):\(name)" }
}

/// Opaque identity of the engine serving a class, for the profile and diagnostics
/// (`darwin.containerization`, `linux.cloudHypervisor`, `windows.wslc`, ...). Open by design: a
/// host may bring an engine the SDK does not name.
public struct WorkspaceEngineKind: RawRepresentable, Sendable, Hashable, Codable,
    ExpressibleByStringLiteral, CustomStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public static let darwinContainerization: WorkspaceEngineKind = "darwin.containerization"
    public static let darwinVirtualization: WorkspaceEngineKind = "darwin.virtualization"
    public static let linuxCloudHypervisor: WorkspaceEngineKind = "linux.cloudHypervisor"
    public static let linuxHostKernel: WorkspaceEngineKind = "linux.hostKernel"
    public static let windowsWslc: WorkspaceEngineKind = "windows.wslc"
    public static let windowsHCS: WorkspaceEngineKind = "windows.hcs"
    public static let host: WorkspaceEngineKind = "host"
}
