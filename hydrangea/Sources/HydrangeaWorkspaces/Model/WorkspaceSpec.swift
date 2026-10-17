import Foundation

/// What a lease asks a host to bring up (C1 plan §1.4).
public enum WorkspaceSpec: Sendable, Equatable {
    case host
    /// A session, control or scratch container.
    case container(ContainerSpec)
    /// A macOS or Linux guest.
    case vm(VMSpec)

    /// The logical name the policy layer keys this workspace on; `nil` for the host.
    public var logicalName: String? {
        switch self {
        case .host: return nil
        case .container(let spec): return spec.name
        case .vm(let spec): return spec.name
        }
    }
}

/// Which base a VM clones. Opaque to the model: the host's `VMBaseImageProvisioner` resolves it to a
/// bundle (a macOS base built by the base-image pipeline, or a Linux base from hydrangeaOS artifacts).
public struct VMBaseImageRef: Sendable, Hashable, Codable {
    public let guestOS: WorkspaceGuestOS
    /// A provisioner-defined variant ("default", a pinned OS version, a debug build). Empty means the
    /// provisioner's default base for `guestOS`.
    public let variant: String

    public init(guestOS: WorkspaceGuestOS, variant: String = "") {
        self.guestOS = guestOS
        self.variant = variant
    }

    public static func `default`(for guestOS: WorkspaceGuestOS) -> VMBaseImageRef {
        VMBaseImageRef(guestOS: guestOS)
    }
}

/// A VM booted with a host-side screen for computer use. Absent on a spec means exec-only (headless).
public struct VMDisplay: Sendable, Hashable, Codable {
    public let widthPixels: Int
    public let heightPixels: Int
    public let pixelsPerInch: Int

    public init(widthPixels: Int = 1920, heightPixels: Int = 1200, pixelsPerInch: Int = 80) {
        self.widthPixels = max(1, widthPixels)
        self.heightPixels = max(1, heightPixels)
        self.pixelsPerInch = max(1, pixelsPerInch)
    }
}

/// Request to bring up a guest VM for a session: the generalization of the app's `MacVMSpec`
/// (C1 plan §1.4). The guest is a copy-on-write clone of a provisioned base.
public struct VMSpec: Sendable, Equatable {
    /// One shared host directory made visible inside the guest with virtiofs.
    public struct Mount: Sendable, Equatable, Codable {
        /// Host directory to share (the session's repo or worktree).
        public let host: String
        /// Logical share name; a filesystem-safe single token.
        public let name: String
        public let readOnly: Bool
        /// Re-create the share's original host path inside the guest (the identical-path mount git
        /// worktrees and the cwd hash rely on). Default on; off for auxiliary automounted shares.
        public let recreateHostPath: Bool
        /// An explicit mountpoint inside the guest, overriding both the original host path and the
        /// automount location.
        public let guestPath: String?

        public init(
            host: String, name: String, readOnly: Bool, recreateHostPath: Bool = true,
            guestPath: String? = nil
        ) {
            self.host = host
            self.name = name
            self.readOnly = readOnly
            self.recreateHostPath = recreateHostPath
            self.guestPath = guestPath
        }
    }

    /// Stable logical VM name for the session; doubles as the clone directory name.
    public let name: String
    public let guestOS: WorkspaceGuestOS
    public let cpus: Int
    public let memoryGiB: Int
    /// Clone disk size, `nil` = the base's size.
    public let diskGiB: Int?
    public let mounts: [Mount]
    /// Default working directory for execs; `nil` = the guest user's home.
    public let workdir: String?
    /// Environment exported into every exec inside the guest.
    public let env: [String: String]
    public let idleTimeout: TimeInterval
    /// The in-guest account execs run as.
    public let guestUser: String
    public let baseImage: VMBaseImageRef
    /// `nil` = exec-only. Linux guests on Linux hosts are exec-only in C1 (owner decision
    /// 2026-10-14), so an engine without a screen rejects a non-nil display.
    public let display: VMDisplay?

    public init(
        name: String, guestOS: WorkspaceGuestOS, cpus: Int, memoryGiB: Int, diskGiB: Int? = nil,
        mounts: [Mount] = [], workdir: String? = nil, env: [String: String] = [:],
        idleTimeout: TimeInterval, guestUser: String, baseImage: VMBaseImageRef? = nil,
        display: VMDisplay? = nil
    ) {
        self.name = name
        self.guestOS = guestOS
        self.cpus = max(1, cpus)
        self.memoryGiB = max(1, memoryGiB)
        self.diskGiB = diskGiB.map { max(1, $0) }
        self.mounts = mounts
        self.workdir = workdir
        self.env = env
        self.idleTimeout = idleTimeout
        self.guestUser = guestUser
        self.baseImage = baseImage ?? .default(for: guestOS)
        self.display = display
    }

    /// The workspace class this VM serves.
    public var workspaceClass: WorkspaceClass { guestOS.workspaceClass }

    /// Whether the guest needs a host-side screen (computer use).
    public var wantsDisplay: Bool { display != nil }
}
