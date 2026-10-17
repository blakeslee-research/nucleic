import Foundation

/// Where a host's engines get their artifacts and keep their state (C1 plan §1.8, §7.1). Every
/// reference is host-supplied: the SDK carries no default pins until neutral ones are published
/// (the deployed initfs and kernel names still spell the embedding product), and the app's values
/// equal today's bytes exactly, so no published image changes.
public struct WorkspaceArtifacts: Sendable, Equatable {
    /// The default agent image for containers ("ghcr.io/…/hydrangeaos-agent:26.07").
    public var defaultImage: String
    /// The guest kernel package (the hydrangeaOS kernel, §7.1).
    public var kernel: String
    /// The `vminitd` init filesystem image.
    public var initfs: String
    /// Container state: the image store, rootfs clones, per-instance directories.
    public var storageRoot: URL
    /// VM state: bases and clones.
    public var vmStorageRoot: URL
    /// A local kernel file to boot instead of pulling ``kernel`` (a developer override).
    public var kernelOverride: URL?
    /// When the kernel pull fails and nothing is cached, fall back to a kernel already on this
    /// machine (one bundled with the host, or another local container runtime's). The fallback is
    /// recorded as a stand-in, so the next start retries the pull.
    public var reuseLocalKernel: Bool

    public init(
        defaultImage: String, kernel: String, initfs: String, storageRoot: URL, vmStorageRoot: URL,
        kernelOverride: URL? = nil, reuseLocalKernel: Bool = false
    ) {
        self.defaultImage = defaultImage
        self.kernel = kernel
        self.initfs = initfs
        self.storageRoot = storageRoot
        self.vmStorageRoot = vmStorageRoot
        self.kernelOverride = kernelOverride
        self.reuseLocalKernel = reuseLocalKernel
    }

    /// Where a VM engine keeps clones, bases and cached downloads under ``vmStorageRoot`` (C1 D4).
    public var vmLayout: VMStorageLayout { VMStorageLayout(root: vmStorageRoot) }
}
