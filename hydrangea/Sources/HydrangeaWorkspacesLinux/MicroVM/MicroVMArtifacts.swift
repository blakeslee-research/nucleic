#if os(Linux)
import Containerization
import ContainerizationOCI
import Foundation
import HydrangeaWorkspaces

/// The four artifacts a Linux host pulls by reference (C1 plan §4.2, §4.4 step 4).
public enum MicroVMArtifactKind: String, Sendable, CaseIterable {
    /// The hydrangeaOS kernel: an OCI artifact whose single layer is the raw kernel image.
    case kernel
    /// The vminitd initial filesystem, materialized as a read-only ext4 (the VM's `/dev/vda`).
    case initfs
    /// A container image unpacked into an ext4 the microVM engine clones per container.
    case rootfs
    /// A container image exported as an OCI image layout, which K2's host-kernel engine unpacks to
    /// a directory (``HostKernelRegistryRootfs``).
    case layout
}

/// The registry half (the network), behind a port so the cache's keying is testable offline. Each
/// call writes exactly `destination` (a file, or a directory for `.layout`) and returns the manifest
/// digest it came from.
public protocol MicroVMArtifactFetching: Sendable {
    func fetch(
        _ kind: MicroVMArtifactKind, reference: String, to destination: URL,
        progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String
    /// The registry's current manifest digest for `reference`, without downloading layers.
    func remoteDigest(_ reference: String) async throws -> String
}

/// Kernel, initfs, rootfs and layout caches keyed by **reference** (C1 plan §7.1–7.2): a cached
/// artifact is reused only when its recorded reference is exactly the one asked for, so bumping a
/// pin refetches instead of booting whatever was materialized first. Each entry lives in
/// `<root>/<kind>/<key>/` with the artifact, `reference` and `digest`; a fetch goes to a staging
/// directory and is published by rename, so an interrupted pull never leaves a half artifact. Two
/// callers asking for the same artifact share one fetch.
///
/// One cache serves both Linux container rungs: the microVM engine takes `.kernel`, `.initfs` and
/// `.rootfs`, and the host-kernel engine (K2) takes `.layout` through ``HostKernelRegistryRootfs``,
/// so both pull through the same registry client and content store.
public actor MicroVMArtifactCache {
    public nonisolated let root: String
    private let fetcher: any MicroVMArtifactFetching
    private var inFlight: [String: Task<URL, Error>] = [:]

    public init(root: String, fetcher: any MicroVMArtifactFetching) {
        self.root = root
        self.fetcher = fetcher
    }

    /// The directory an artifact's entry lives in: a readable, filesystem-safe spelling of the
    /// reference plus a hash of the exact reference, so two references that sanitize alike stay
    /// apart.
    public nonisolated func entry(_ kind: MicroVMArtifactKind, _ reference: String) -> String {
        "\(root)/\(kind.rawValue)/\(Self.key(reference))"
    }

    public nonisolated func artifactPath(_ kind: MicroVMArtifactKind, _ reference: String) -> String {
        entry(kind, reference) + "/" + Self.fileName(kind)
    }

    static func fileName(_ kind: MicroVMArtifactKind) -> String {
        switch kind {
        case .kernel: return "kernel"
        case .initfs: return "initfs.ext4"
        case .rootfs: return "rootfs.ext4"
        case .layout: return "layout"
        }
    }

    static func key(_ reference: String) -> String {
        let readable = String(reference.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "_" }
            .prefix(80))
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in reference.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return readable + "-" + String(hash, radix: 16)
    }

    /// Whether `reference`'s artifact is ready without a fetch.
    public nonisolated func isCached(_ kind: MicroVMArtifactKind, _ reference: String) -> Bool {
        recordedReference(kind, reference) == reference
            && FileManager.default.fileExists(atPath: artifactPath(kind, reference))
    }

    /// The manifest digest the cached artifact came from.
    public nonisolated func digest(_ kind: MicroVMArtifactKind, _ reference: String) -> String? {
        (try? String(contentsOfFile: entry(kind, reference) + "/digest", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated func recordedReference(_ kind: MicroVMArtifactKind, _ reference: String) -> String? {
        (try? String(contentsOfFile: entry(kind, reference) + "/reference", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The artifact's path, fetching it first when it is not cached for exactly this reference.
    public func artifact(
        _ kind: MicroVMArtifactKind, _ reference: String,
        progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        if isCached(kind, reference) { return URL(fileURLWithPath: artifactPath(kind, reference)) }
        let slot = kind.rawValue + "|" + reference
        if let task = inFlight[slot] { return try await task.value }
        let task = Task<URL, Error> {
            defer { self.clear(slot) }
            return try await self.fetch(kind, reference, progress: progress)
        }
        inFlight[slot] = task
        return try await task.value
    }

    private func clear(_ slot: String) { inFlight[slot] = nil }

    private func fetch(
        _ kind: MicroVMArtifactKind, _ reference: String,
        progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> URL {
        let entry = entry(kind, reference)
        let staging = entry + ".partial-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        do {
            let digest = try await fetcher.fetch(
                kind, reference: reference,
                to: URL(fileURLWithPath: staging + "/" + Self.fileName(kind)), progress: progress)
            try Data(reference.utf8).write(to: URL(fileURLWithPath: staging + "/reference"))
            try Data(digest.utf8).write(to: URL(fileURLWithPath: staging + "/digest"))
            try? FileManager.default.removeItem(atPath: entry)
            try FileManager.default.moveItem(atPath: staging, toPath: entry)
        } catch {
            try? FileManager.default.removeItem(atPath: staging)
            if let failure = error as? MicroVMError { throw failure }
            throw MicroVMError.artifact("\(kind.rawValue) \(reference): \(error)")
        }
        return URL(fileURLWithPath: artifactPath(kind, reference))
    }

    /// Drop `reference`'s cached artifact so the next request refetches it.
    public func remove(_ kind: MicroVMArtifactKind, _ reference: String) {
        try? FileManager.default.removeItem(atPath: entry(kind, reference))
    }

    /// Whether the registry has moved past the cached artifact: `.notInstalled` when nothing is
    /// cached, `.unknown` when the check cannot be made (it never blocks a start).
    public func updateStatus(_ kind: MicroVMArtifactKind, _ reference: String) async -> WorkspaceImageUpdateStatus {
        guard isCached(kind, reference) else { return .notInstalled }
        guard let local = digest(kind, reference) else { return .unknown("no recorded digest") }
        do {
            return try await fetcher.remoteDigest(reference) == local ? .upToDate : .updateAvailable
        } catch {
            return .unknown("\(error)")
        }
    }
}

/// The real fetcher: the vendored registry client and image store (content-addressed under
/// `<storeRoot>`), so layers shared between images download once. Anonymous pulls for public
/// packages, the host's credentials port for private ones.
public struct MicroVMRegistryFetcher: MicroVMArtifactFetching {
    public let storeRoot: URL
    public let platform: SystemPlatform
    public let credentials: (any WorkspaceRegistryCredentials)?
    /// The ext4 the rootfs is unpacked into (sparse; room for the agent's working files).
    public let rootfsBytes: UInt64

    public init(
        storeRoot: URL, platform: SystemPlatform = MicroVMRegistryFetcher.hostPlatform,
        credentials: (any WorkspaceRegistryCredentials)? = nil, rootfsBytes: UInt64 = 8 << 30
    ) {
        self.storeRoot = storeRoot
        self.platform = platform
        self.credentials = credentials
        self.rootfsBytes = rootfsBytes
    }

    public static var hostPlatform: SystemPlatform {
        HostKernelOCILayoutRootfs.hostArchitecture == "amd64" ? .linuxAmd : .linuxArm
    }

    private func auth(_ reference: String) -> (any Authentication)? {
        credentials?.credential(for: reference).map {
            BasicAuthentication(username: $0.username, password: $0.token)
        }
    }

    private func store() throws -> ImageStore {
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        return try ImageStore(path: storeRoot)
    }

    public func fetch(
        _ kind: MicroVMArtifactKind, reference: String, to destination: URL,
        progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        switch kind {
        case .kernel:
            return try await fetchSingleBlob(reference, to: destination)
        case .initfs:
            progress(WorkspaceDownloadProgress(phase: .initfs))
            let image = try await store().getInitImage(reference: reference, auth: auth(reference))
            _ = try await image.initBlock(at: destination, for: platform)
            return try await store().get(reference: reference).digest
        case .rootfs:
            progress(WorkspaceDownloadProgress(phase: .image))
            let image = try await store().pull(
                reference: reference, platform: platform.ociPlatform(), auth: auth(reference))
            progress(WorkspaceDownloadProgress(phase: .unpack))
            _ = try await EXT4Unpacker(blockSizeInBytes: rootfsBytes)
                .unpack(image, for: platform.ociPlatform(), at: destination)
            return image.digest
        case .layout:
            progress(WorkspaceDownloadProgress(phase: .image))
            let store = try store()
            let image = try await store.pull(
                reference: reference, platform: platform.ociPlatform(), auth: auth(reference))
            try await store.save(references: [reference], out: destination, platform: platform.ociPlatform())
            return image.digest
        }
    }

    public func remoteDigest(_ reference: String) async throws -> String {
        let (client, name, tag) = try client(reference)
        return try await client.resolve(name: name, tag: tag).digest
    }

    private func client(_ reference: String) throws -> (RegistryClient, String, String) {
        let parsed = try Reference.parse(reference)
        guard let tag = parsed.tag ?? parsed.digest else {
            throw MicroVMError.artifact("\(reference) names no tag or digest")
        }
        return (try RegistryClient(reference: reference, auth: auth(reference)), parsed.path, tag)
    }

    /// The kernel package: its manifest's single layer, written raw.
    private func fetchSingleBlob(_ reference: String, to destination: URL) async throws -> String {
        let (client, name, tag) = try client(reference)
        let root = try await client.resolve(name: name, tag: tag)
        var descriptor = root
        if root.mediaType.contains("index") || root.mediaType.contains("manifest.list") {
            let index: Index = try await client.fetch(name: name, descriptor: root)
            let architecture = platform.ociPlatform().architecture
            guard let match = index.manifests.first(where: { $0.platform?.architecture == architecture })
                ?? index.manifests.first
            else { throw MicroVMError.artifact("\(reference): empty index") }
            descriptor = match
        }
        let manifest: Manifest = try await client.fetch(name: name, descriptor: descriptor)
        guard manifest.layers.count == 1, let layer = manifest.layers.first else {
            throw MicroVMError.artifact(
                "\(reference): a kernel package has one layer, this has \(manifest.layers.count)")
        }
        _ = try await client.fetchBlob(name: name, descriptor: layer, into: destination, progress: nil)
        return descriptor.digest
    }
}
#endif
