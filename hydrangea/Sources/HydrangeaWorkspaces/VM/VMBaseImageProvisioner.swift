import Foundation

/// A base bundle ready to clone: what a ``VMBaseImageProvisioner`` hands a VM engine (C1 plan §2.3).
public struct VMBundleRef: Sendable, Equatable {
    /// The bundle directory (disk image and aux storage for macOS; kernel, initrd and rootfs for
    /// Linux).
    public let root: URL
    public let guestOS: WorkspaceGuestOS
    /// The bundle came from outside the host's own store (a user-supplied prebuilt base), so a host
    /// must never rebuild, reprovision or delete it.
    public let isPrebuilt: Bool

    public init(root: URL, guestOS: WorkspaceGuestOS, isPrebuilt: Bool = false) {
        self.root = root
        self.guestOS = guestOS
        self.isPrebuilt = isPrebuilt
    }
}

/// Resolves a ``VMBaseImageRef`` to a bundle a VM engine can clone, and reports whether each OS's
/// base is ready (C1 plan §2.3). The engine needs only a ready bundle; building, reprovisioning and
/// deleting a base stay behind the host's implementation (the app's base-image host today, the SDK's
/// `MacOSBaseImageBuilder` for macOS guests after M3).
public protocol VMBaseImageProvisioner: Sendable {
    /// The bundle to clone for `base`. Throws when none is ready, with a reason the user can act on
    /// (build it, wait for a build in flight). Never starts a build: a base build is a deliberate,
    /// one-time action, not a side effect of a session's first boot.
    func readyBase(for base: VMBaseImageRef) async throws -> VMBundleRef

    /// Whether `guestOS`'s default base is ready to clone. Defaulted from ``readyBase(for:)``.
    func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus
}

extension VMBaseImageProvisioner {
    /// The default base for `guestOS`.
    public func readyBase(for guestOS: WorkspaceGuestOS) async throws -> VMBundleRef {
        try await readyBase(for: .default(for: guestOS))
    }

    /// Default: ready when the default base resolves, else unavailable with the provisioner's reason.
    /// A provisioner that can tell a missing base from a stale one or a build in flight overrides
    /// this.
    public func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        do {
            _ = try await readyBase(for: guestOS)
            return .ready
        } catch {
            return .unavailable("\(error)")
        }
    }
}
