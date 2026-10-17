#if os(Linux)
import Foundation
import HydrangeaWorkspaces

/// The host-kernel engine's registry source (C1 plan §4.3.1, reconciled in L2): an image named by
/// reference is pulled through L2's shared ``MicroVMArtifactCache`` (the vendored registry client
/// and content store, keyed by reference) as an OCI image layout, then unpacked to a directory by
/// K2's own ``HostKernelOCILayoutRootfs`` (platform choice, layer order, whiteouts). So both Linux
/// container rungs pull through one client and one content store, and the unpacking K2 tested is
/// the one used.
public struct HostKernelRegistryRootfs: HostKernelRootfsSource {
    public let artifacts: MicroVMArtifactCache
    /// Where unpacked templates go, one per manifest digest.
    public let cacheRoot: String
    public let architecture: String

    public init(
        artifacts: MicroVMArtifactCache, cacheRoot: String,
        architecture: String = HostKernelOCILayoutRootfs.hostArchitecture
    ) {
        self.artifacts = artifacts
        self.cacheRoot = cacheRoot
        self.architecture = architecture
    }

    func unpacker(_ image: String) -> HostKernelOCILayoutRootfs {
        HostKernelOCILayoutRootfs(
            layouts: [image: artifacts.artifactPath(.layout, image)], cacheRoot: cacheRoot,
            architecture: architecture)
    }

    public func rootfs(
        for image: String, progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        _ = try await artifacts.artifact(.layout, image, progress: progress)
        return try await unpacker(image).rootfs(for: image, progress: progress)
    }

    public func isCached(_ image: String) -> Bool {
        artifacts.isCached(.layout, image) && unpacker(image).isCached(image)
    }

    public func remove(_ image: String) async {
        await unpacker(image).remove(image)
        await artifacts.remove(.layout, image)
    }
}
#endif
