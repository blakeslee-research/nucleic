import Foundation

/// Where a VM engine keeps each kind of state under ``WorkspaceArtifacts/vmStorageRoot`` (C1 D4).
/// The directory names are neutral and are the ones the app's engine has always used, so an
/// existing store is read in place: a renamed leaf would orphan every clone, base and cached
/// download, and launch reconcile would then delete the clones it no longer recognizes.
public struct VMStorageLayout: Sendable, Equatable {
    /// The VM store (`WorkspaceArtifacts.vmStorageRoot`).
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Per-session copy-on-write clone bundles, one directory per VM name.
    public var instances: URL { root.appendingPathComponent("instances", isDirectory: true) }
    /// The engine-built macOS base bundle.
    public var macOSBase: URL { root.appendingPathComponent("base", isDirectory: true) }
    /// The engine-built Linux base bundle (kernel, initrd, provisioned rootfs).
    public var linuxBase: URL { root.appendingPathComponent("linux-base", isDirectory: true) }
    /// Cached Linux boot artifacts (kernel, initrd, rootfs tarball), keyed by source file name.
    public var linuxArtifacts: URL {
        root.appendingPathComponent("linux-artifacts", isDirectory: true)
    }
    /// Cached macOS restore images.
    public var restoreImages: URL { root.appendingPathComponent("restore", isDirectory: true) }
    /// Small persisted credentials a base build needs (the guest account's password).
    public var credentials: URL { root.appendingPathComponent("credentials", isDirectory: true) }

    /// The clone bundle for the VM `name`.
    public func instance(named name: String) -> URL {
        instances.appendingPathComponent(name, isDirectory: true)
    }

    /// The engine-built base bundle for `guestOS`.
    public func builtBase(for guestOS: WorkspaceGuestOS) -> URL {
        switch guestOS {
        case .macOS: return macOSBase
        case .linux: return linuxBase
        }
    }
}
