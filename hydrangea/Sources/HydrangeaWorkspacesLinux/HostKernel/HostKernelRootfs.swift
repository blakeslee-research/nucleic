#if os(Linux)
import Foundation
import Glibc
import HydrangeaWorkspaces

/// Where the host-kernel engine gets an image's root filesystem (C1 plan §4.3.1). The result is a
/// read-only template directory; the engine clones it per container. L2 extracts the shared
/// registry pull and rootfs cache for the microVM engine; until then K2 carries these two sources
/// of its own (a plain directory, and an OCI image layout it unpacks), to be reconciled with L2's
/// helpers when they land.
public protocol HostKernelRootfsSource: Sendable {
    /// The template directory for `image`, unpacking it first if needed.
    func rootfs(
        for image: String, progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String
    /// Whether `image` is ready without work.
    func isCached(_ image: String) -> Bool
    /// Drop `image`'s cached template so the next start rebuilds it.
    func remove(_ image: String) async
}

/// Images that are already directories on the host (an unpacked rootfs a package or an operator
/// put there). Nothing is ever written to them.
public struct HostKernelDirectoryRootfs: HostKernelRootfsSource {
    public let directories: [String: String]
    /// Used for an image the map does not name; `nil` makes such an image an error.
    public let fallback: String?

    public init(directories: [String: String] = [:], fallback: String? = nil) {
        self.directories = directories
        self.fallback = fallback
    }

    public func rootfs(
        for image: String, progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        guard let path = directories[image] ?? fallback else {
            throw HostKernelError.rootfs("no rootfs directory for \(image)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw HostKernelError.rootfs("\(path) is not a directory")
        }
        return path
    }

    public func isCached(_ image: String) -> Bool {
        guard let path = directories[image] ?? fallback else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    public func remove(_ image: String) async {}
}

/// Images given as OCI image layouts on the host (`index.json` + `blobs/sha256/…`, what
/// `skopeo copy … oci:<dir>` or a registry mirror writes), unpacked once per manifest digest into
/// `cacheRoot`. Layers are applied in order with OCI whiteouts (`.wh.<name>` deletes a lower
/// entry, `.wh..wh..opq` empties a directory); compression is whatever `tar` detects.
public struct HostKernelOCILayoutRootfs: HostKernelRootfsSource {
    public let layouts: [String: String]
    public let cacheRoot: String
    /// The platform architecture to pick from a multi-platform index ("arm64", "amd64").
    public let architecture: String
    public let tar: String

    public init(
        layouts: [String: String], cacheRoot: String, architecture: String = Self.hostArchitecture,
        tar: String = "tar"
    ) {
        self.layouts = layouts
        self.cacheRoot = cacheRoot
        self.architecture = architecture
        self.tar = tar
    }

    public static var hostArchitecture: String {
        var name = utsname()
        uname(&name)
        let machine = withUnsafeBytes(of: &name.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return machine == "x86_64" ? "amd64" : machine == "aarch64" ? "arm64" : machine
    }

    public func rootfs(
        for image: String, progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        guard let layout = layouts[image] else {
            throw HostKernelError.rootfs("no OCI layout for \(image)")
        }
        let manifest = try manifest(in: layout)
        let target = cacheRoot + "/" + manifest.digest.replacingOccurrences(of: ":", with: "-")
        if FileManager.default.fileExists(atPath: target + "/.complete") { return target + "/rootfs" }
        let staging = target + ".partial"
        try? FileManager.default.removeItem(atPath: staging)
        try FileManager.default.createDirectory(
            atPath: staging + "/rootfs", withIntermediateDirectories: true)
        let total = manifest.layers.count
        for (index, layer) in manifest.layers.enumerated() {
            progress(WorkspaceDownloadProgress(phase: .unpack, receivedBytes: Int64(index), totalBytes: Int64(total)))
            try apply(layer: blobPath(layout, layer), to: staging + "/rootfs")
        }
        progress(WorkspaceDownloadProgress(phase: .unpack, receivedBytes: Int64(total), totalBytes: Int64(total)))
        FileManager.default.createFile(atPath: staging + "/.complete", contents: Data(image.utf8))
        try? FileManager.default.removeItem(atPath: target)
        try FileManager.default.moveItem(atPath: staging, toPath: target)
        return target + "/rootfs"
    }

    public func isCached(_ image: String) -> Bool {
        guard let layout = layouts[image], let manifest = try? manifest(in: layout) else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: cacheRoot + "/" + manifest.digest.replacingOccurrences(of: ":", with: "-")
                + "/.complete")
    }

    public func remove(_ image: String) async {
        guard let layout = layouts[image], let manifest = try? manifest(in: layout) else { return }
        try? FileManager.default.removeItem(
            atPath: cacheRoot + "/" + manifest.digest.replacingOccurrences(of: ":", with: "-"))
    }

    struct Manifest: Equatable {
        let digest: String
        let layers: [String]
    }

    /// Resolve `index.json` to one image manifest (descending into a nested index by platform).
    func manifest(in layout: String) throws -> Manifest {
        var descriptor = try pick(json(layout + "/index.json"))
        for _ in 0..<4 {
            guard let digest = descriptor["digest"] as? String else {
                throw HostKernelError.rootfs("descriptor without a digest in \(layout)")
            }
            let object = try json(blobPath(layout, digest))
            if let layers = object["layers"] as? [[String: Any]] {
                return Manifest(digest: digest, layers: layers.compactMap { $0["digest"] as? String })
            }
            descriptor = try pick(object)
        }
        throw HostKernelError.rootfs("index nesting too deep in \(layout)")
    }

    private func pick(_ index: [String: Any]) throws -> [String: Any] {
        guard let manifests = index["manifests"] as? [[String: Any]], !manifests.isEmpty else {
            throw HostKernelError.rootfs("index has no manifests")
        }
        let matching = manifests.first {
            (($0["platform"] as? [String: Any])?["architecture"] as? String) == architecture
        }
        return matching ?? manifests[0]
    }

    private func json(_ path: String) throws -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw HostKernelError.rootfs("unreadable \(path)") }
        return object
    }

    func blobPath(_ layout: String, _ digest: String) -> String {
        let parts = digest.split(separator: ":", maxSplits: 1)
        return parts.count == 2 ? "\(layout)/blobs/\(parts[0])/\(parts[1])" : "\(layout)/blobs/\(digest)"
    }

    /// One layer: whiteouts it names are applied to the lower layers first, then it is extracted
    /// and its whiteout markers removed.
    func apply(layer: String, to root: String) throws {
        let listing = try HostKernelCommand.run(tar, ["-tf", layer])
        guard listing.status == 0 else {
            throw HostKernelError.rootfs("tar -t \(layer): \(listing.output)")
        }
        let entries = listing.output.split(separator: "\n").map {
            String($0.hasPrefix("./") ? $0.dropFirst(2) : $0[...])
        }
        var markers: [String] = []
        for entry in entries {
            let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            let name = (trimmed as NSString).lastPathComponent
            let parent = (trimmed as NSString).deletingLastPathComponent
            guard name.hasPrefix(".wh.") else { continue }
            markers.append(trimmed)
            guard Self.isSafe(trimmed) else { continue }
            let directory = parent.isEmpty ? root : root + "/" + parent
            if name == ".wh..wh..opq" {
                for child in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                    try? FileManager.default.removeItem(atPath: directory + "/" + child)
                }
            } else {
                try? FileManager.default.removeItem(
                    atPath: directory + "/" + String(name.dropFirst(4)))
            }
        }
        let extract = try HostKernelCommand.run(
            tar, ["-xf", layer, "-C", root, "--numeric-owner", "--same-permissions"])
        guard extract.status == 0 else {
            throw HostKernelError.rootfs("tar -x \(layer): \(extract.output)")
        }
        for marker in markers where Self.isSafe(marker) {
            try? FileManager.default.removeItem(atPath: root + "/" + marker)
        }
    }

    /// A relative layer path with no `..` component.
    static func isSafe(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }
}
#endif
