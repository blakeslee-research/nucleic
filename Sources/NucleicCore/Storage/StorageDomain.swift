import Foundation
import HydrangeaCore
import HydrangeaNode
#if canImport(Darwin)
import Darwin
import IOKit
#endif

/// Stable identity for the filesystem backing a storage root.
///
/// `deviceNumber` is Foundation's portable spelling of `st_dev`, but it is only a boot-local
/// routing number and can be reused after an unmount. `volumeUUID` names the durable filesystem,
/// while `physicalDeviceID` binds that filesystem to its backing media. Linux additionally records
/// the owning mount's `root` and mount point from mountinfo, so a vanished bind mount cannot be
/// confused with the empty directory exposed underneath it. Resolving the nearest existing ancestor
/// lets launch preflight identify a root that has not itself been created.
struct StorageVolumeIdentity: Sendable, Equatable {
    static let rootAuthorityRelativePath = "control/store-authority"
    private static let rootAuthorityPrefix = "hydrangea-store-authority-v1:"

    enum RootAuthorityError: Error, CustomStringConvertible {
        case malformed
        case unexpectedIdentifier(expected: UUID?, actual: UUID?)
        case verificationFailed

        var description: String {
            switch self {
            case .malformed:
                return "the Hydrangea store-authority file is malformed"
            case .unexpectedIdentifier(let expected, let actual):
                return "the Hydrangea store-authority file changed (expected "
                    + "\(expected?.uuidString.lowercased() ?? "absent"), found "
                    + "\(actual?.uuidString.lowercased() ?? "absent"))"
            case .verificationFailed:
                return "the Hydrangea store-authority file did not read back after its durable write"
            }
        }
    }

    struct LinuxMountProvenance: Sendable, Equatable {
        let root: String
        let mountPoint: String
    }

    let deviceNumber: UInt64
    let volumeUUID: String
    let physicalDeviceID: String
    let linuxMountProvenance: LinuxMountProvenance?

    init(
        deviceNumber: UInt64, volumeUUID: String, physicalDeviceID: String,
        linuxMountProvenance: LinuxMountProvenance? = nil
    ) {
        self.deviceNumber = deviceNumber
        self.volumeUUID = volumeUUID
        self.physicalDeviceID = physicalDeviceID
        self.linuxMountProvenance = linuxMountProvenance
    }

    struct LinuxByIDAlias: Sendable, Equatable {
        let basename: String
        let resolvedTarget: String

        init(basename: String, resolvedTarget: String) {
            self.basename = basename
            self.resolvedTarget = resolvedTarget
        }
    }

    /// Select the stable alias for the exact mounted partition. Exact target equality is
    /// intentional: a whole-disk alias must never identify a mounted partition merely because
    /// its basename lacks the corresponding `-partN` suffix.
    static func preferredLinuxByIDAlias(
        mountedSource: String, aliases: [LinuxByIDAlias]
    ) -> String? {
        aliases
            .filter { $0.resolvedTarget == mountedSource }
            .sorted { lhs, rhs in
                let left = linuxByIDAliasRank(lhs.basename)
                let right = linuxByIDAliasRank(rhs.basename)
                return left == right ? lhs.basename < rhs.basename : left < right
            }
            .first?.basename
    }

    private static func linuxByIDAliasRank(_ basename: String) -> Int {
        if basename.hasPrefix("wwn-") { return 0 }
        if basename.hasPrefix("nvme-eui.") { return 1 }
        if basename.hasPrefix("ata-") { return 2 }
        if basename.hasPrefix("scsi-") { return 3 }
        return 4
    }

    struct Resolution: Sendable, Equatable {
        /// The complete requested path after resolving symlinks in its nearest existing ancestor.
        /// Missing leaf components are appended lexically so a not-yet-created root still has a
        /// canonical launch identity.
        let resolvedURL: URL
        let identity: StorageVolumeIdentity

        init(resolvedURL: URL, identity: StorageVolumeIdentity) {
            self.resolvedURL = StorageVolumeIdentity.canonicalDirectoryURL(resolvedURL)
            self.identity = identity
        }

        /// URL equality includes directory syntax. Compare this spelling whenever a root observed
        /// at two different times is used as authority, so creating the leaf cannot change the
        /// answer merely by adding a trailing slash.
        var canonicalResolvedPath: String {
            StorageVolumeIdentity.canonicalComparisonPath(for: resolvedURL)
        }

        func resolvesSameRoot(as other: Resolution) -> Bool {
            StorageVolumeIdentity.canonicalPathsEqual(
                canonicalResolvedPath, other.canonicalResolvedPath,
                volumeContaining: resolvedURL)
        }
    }

    typealias Resolver = (URL, FileManager) -> Resolution?

    static func rootAuthorityURL(for root: URL) -> URL {
        root.appendingPathComponent(rootAuthorityRelativePath, isDirectory: false)
    }

    /// Read the durable incarnation of one physical Hydrangea root. Only a genuinely absent file
    /// returns nil; permissions, I/O errors, an unexpected type, or malformed bytes fail closed.
    static func readRootAuthorityIdentifier(
        at root: URL, fileManager: FileManager = .default
    ) throws -> UUID? {
        let url = rootAuthorityURL(for: root)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileReadNoSuchFileError
        {
            return nil
        }
        try SecretFile.verifyOwnerOnly(path: url.path, isDirectory: false)
        guard let text = String(data: data, encoding: .utf8),
              text.hasPrefix(rootAuthorityPrefix), text.hasSuffix("\n")
        else { throw RootAuthorityError.malformed }
        let raw = String(text.dropFirst(rootAuthorityPrefix.count).dropLast())
        guard raw == raw.lowercased(), let identifier = UUID(uuidString: raw),
              text == rootAuthorityContents(identifier)
        else { throw RootAuthorityError.malformed }
        return identifier
    }

    /// Prepare an owner-only, directory-durable incarnation file. A readable existing identity
    /// is never rewritten; the final read verifies the first-use result.
    static func prepareRootAuthorityIdentifier(
        at root: URL, fileManager: FileManager = .default
    ) throws -> UUID {
        if let existing = try readRootAuthorityIdentifier(at: root, fileManager: fileManager) {
            return existing
        }
        let url = rootAuthorityURL(for: root)
        try SecretFile.createDirectory(at: url.deletingLastPathComponent())
        let proposed = UUID()
        try SecretFile.write(Data(rootAuthorityContents(proposed).utf8), to: url)
        guard let verified = try readRootAuthorityIdentifier(at: root, fileManager: fileManager)
        else { throw RootAuthorityError.verificationFailed }
        return verified
    }

    /// Replace an expected authority file with a caller-provided fresh identifier. Relocation is
    /// the only production caller: a copied root must never carry its source's authority. The
    /// expected value makes both the copy (absent) and rename (the source UUID) paths fail closed
    /// if anything changed between planning and the authority transition.
    static func replaceRootAuthorityIdentifier(
        at root: URL, expected: UUID?, with identifier: UUID,
        fileManager: FileManager = .default
    ) throws {
        let current = try readRootAuthorityIdentifier(at: root, fileManager: fileManager)
        guard current == expected else {
            throw RootAuthorityError.unexpectedIdentifier(expected: expected, actual: current)
        }
        let url = rootAuthorityURL(for: root)
        try SecretFile.createDirectory(at: url.deletingLastPathComponent())
        try SecretFile.write(Data(rootAuthorityContents(identifier).utf8), to: url)
        guard try readRootAuthorityIdentifier(at: root, fileManager: fileManager) == identifier
        else { throw RootAuthorityError.verificationFailed }
    }

    private static func rootAuthorityContents(_ identifier: UUID) -> String {
        rootAuthorityPrefix + identifier.uuidString.lowercased() + "\n"
    }

    /// Canonicalize a requested directory while preserving missing leaf components. Unlike the
    /// stable-volume resolver this does not require a filesystem UUID, so it can classify the
    /// default path on Linux filesystems that do not expose `/dev/disk/by-uuid`.
    static func resolvingCanonicalDirectoryURL(
        of url: URL, fileManager: FileManager = .default
    ) -> URL? {
        let requested = url.standardizedFileURL
        var candidate = requested
        var missingComponents: [String] = []
        while true {
            if fileManager.fileExists(atPath: candidate.path) {
                let resolvedAncestor = canonicalDirectoryURL(
                    candidate.resolvingSymlinksInPath())
                return missingComponents.reversed().reduce(resolvedAncestor) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            missingComponents.append(candidate.lastPathComponent)
            candidate = parent
        }
    }

    /// Canonicalize only the trusted data-root boundary, then append the computed default's
    /// relative components lexically. Following a symlink at any child (including the default's
    /// parent) would compare the external target with itself and incorrectly classify it as the
    /// proof-free default.
    static func lexicalDefaultRoot(
        dataRoot: URL, computedDefault: URL, fileManager: FileManager = .default
    ) -> URL? {
        guard let trustedRoot = resolvingCanonicalDirectoryURL(
            of: dataRoot, fileManager: fileManager)
        else { return nil }
        let requestedRoot = dataRoot.standardizedFileURL.pathComponents
        let requestedDefault = computedDefault.standardizedFileURL.pathComponents
        guard requestedDefault.count >= requestedRoot.count,
              Array(requestedDefault.prefix(requestedRoot.count)) == requestedRoot
        else { return nil }
        return requestedDefault.dropFirst(requestedRoot.count).reduce(trustedRoot) {
            $0.appendingPathComponent($1, isDirectory: true)
        }.standardizedFileURL
    }

    static func resolvingNearestExistingAncestor(
        of url: URL, fileManager: FileManager = .default
    ) -> Resolution? {
        let requested = url.standardizedFileURL
        var candidate = requested
        var missingComponents: [String] = []
        while true {
            if fileManager.fileExists(atPath: candidate.path) {
                let resolvedAncestor = canonicalDirectoryURL(
                    candidate.resolvingSymlinksInPath())
                guard
                    let attributes = try? fileManager.attributesOfItem(
                        atPath: resolvedAncestor.path),
                    let number = attributes[.systemNumber] as? NSNumber,
                    let identity = stableVolumeIdentity(
                        for: resolvedAncestor, deviceNumber: number.uint64Value,
                        fileManager: fileManager)
                else { return nil }
                let resolvedURL = missingComponents.reversed().reduce(resolvedAncestor) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
                return Resolution(resolvedURL: resolvedURL, identity: identity)
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            missingComponents.append(candidate.lastPathComponent)
            candidate = parent
        }
    }

    private static func canonicalDirectoryURL(_ url: URL) -> URL {
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [.canonicalPathKey]),
           let canonicalPath = values.canonicalPath, !canonicalPath.isEmpty
        {
            return URL(fileURLWithPath: canonicalPath, isDirectory: true).standardizedFileURL
        }
        #endif
        return URL(
            fileURLWithPath: url.standardizedFileURL.path,
            isDirectory: true
        ).standardizedFileURL
    }

    static func canonicalComparisonPath(for url: URL) -> String {
        let canonical = canonicalDirectoryURL(url)
        var path = canonical.standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static func lexicalComparisonPath(for url: URL) -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Darwin path equality follows the containing filesystem's name semantics. Linux remains an
    /// exact comparison: mount identity already supplies the stronger proof there, and blindly
    /// folding case would merge distinct roots on its ordinary case-sensitive filesystems.
    static func canonicalPathsEqual(
        _ lhs: String, _ rhs: String, volumeContaining referenceURL: URL
    ) -> Bool {
        if lhs == rhs { return true }
        #if canImport(Darwin)
        if let values = try? referenceURL.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
           values.volumeSupportsCaseSensitiveNames == false
        {
            return lhs.compare(rhs, options: [.caseInsensitive, .literal]) == .orderedSame
        }
        #endif
        return false
    }

    private static func stableVolumeIdentity(
        for existingURL: URL, deviceNumber: UInt64, fileManager: FileManager
    ) -> StorageVolumeIdentity? {
        #if canImport(Darwin)
        guard
            let value = try? existingURL.resourceValues(
                forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            !value.isEmpty,
            let mediaUUID = darwinMountedMediaUUID(for: existingURL)
        else { return nil }
        return StorageVolumeIdentity(
            deviceNumber: deviceNumber, volumeUUID: value.lowercased(),
            physicalDeviceID: "darwin-iomedia:\(mediaUUID)")
        #elseif canImport(Glibc)
        guard
            let mountInfo = try? String(
                contentsOfFile: "/proc/self/mountinfo", encoding: .utf8),
            let entry = linuxMountEntry(containing: existingURL.path, mountInfo: mountInfo),
            entry.source.hasPrefix("/dev/")
        else { return nil }
        let source = URL(fileURLWithPath: entry.source).resolvingSymlinksInPath().path
        let uuidDirectory = URL(fileURLWithPath: "/dev/disk/by-uuid", isDirectory: true)
        guard let uuidCandidates = try? fileManager.contentsOfDirectory(
            at: uuidDirectory, includingPropertiesForKeys: nil)
        else { return nil }
        guard let volumeUUID = uuidCandidates.first(where: {
            $0.resolvingSymlinksInPath().standardizedFileURL.path == source
        })?.lastPathComponent.lowercased()
        else { return nil }
        let byIDDirectory = URL(fileURLWithPath: "/dev/disk/by-id", isDirectory: true)
        guard let byIDCandidates = try? fileManager.contentsOfDirectory(
            at: byIDDirectory, includingPropertiesForKeys: nil)
        else { return nil }
        let aliases = byIDCandidates.map {
            LinuxByIDAlias(
                basename: $0.lastPathComponent,
                resolvedTarget: $0.resolvingSymlinksInPath().standardizedFileURL.path)
        }
        guard let physicalAlias = preferredLinuxByIDAlias(
            mountedSource: source, aliases: aliases)
        else { return nil }
        return StorageVolumeIdentity(
            deviceNumber: deviceNumber, volumeUUID: volumeUUID,
            physicalDeviceID: "linux-by-id:\(physicalAlias)",
            linuxMountProvenance: LinuxMountProvenance(
                root: entry.root, mountPoint: entry.mountPoint))
        #else
        return nil
        #endif
    }

    #if canImport(Darwin)
    private static func darwinMountedMediaUUID(for existingURL: URL) -> String? {
        var fileSystem = statfs()
        guard existingURL.path.withCString({ statfs($0, &fileSystem) }) == 0 else {
            return nil
        }
        let mountedFromCapacity = MemoryLayout.size(ofValue: fileSystem.f_mntfromname)
        let mountedFrom = withUnsafePointer(to: &fileSystem.f_mntfromname) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: mountedFromCapacity) {
                String(cString: $0)
            }
        }
        let devicePrefix = "/dev/"
        guard mountedFrom.hasPrefix(devicePrefix) else { return nil }
        let bsdName = String(mountedFrom.dropFirst(devicePrefix.count))
        let media = bsdName.withCString { name -> io_service_t in
            guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, name) else {
                return IO_OBJECT_NULL
            }
            return IOServiceGetMatchingService(kIOMainPortDefault, matching)
        }
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        guard let property = IORegistryEntrySearchCFProperty(
            media, kIOServicePlane, "UUID" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? String
        else { return nil }
        let normalized = property.lowercased()
        guard UUID(uuidString: normalized) != nil else { return nil }
        return normalized
    }
    #endif

    #if canImport(Glibc)
    private static func linuxMountEntry(
        containing path: String, mountInfo: String
    ) -> (root: String, mountPoint: String, source: String)? {
        var best: (root: String, mountPoint: String, source: String)?
        for line in mountInfo.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 6, let separator = fields.firstIndex(of: "-") else { continue }
            let sourceIndex = fields.index(separator, offsetBy: 2)
            guard sourceIndex < fields.endIndex else { continue }
            let root = decodeMountInfoField(String(fields[3]))
            let mountPoint = decodeMountInfoField(String(fields[4]))
            let containsPath = mountPoint == "/"
                || path == mountPoint
                || path.hasPrefix(mountPoint + "/")
            guard containsPath else { continue }
            if best == nil || mountPoint.count > best!.mountPoint.count {
                best = (
                    root, mountPoint, decodeMountInfoField(String(fields[sourceIndex])))
            }
        }
        return best
    }

    private static func decodeMountInfoField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\040", with: " ")
            .replacingOccurrences(of: "\\011", with: "\t")
            .replacingOccurrences(of: "\\012", with: "\n")
            .replacingOccurrences(of: "\\134", with: "\\")
    }
    #endif
}

/// One of Nucleic's relocatable on-disk roots.
///
/// These five are the roots that actually fill a disk, and they are the only ones a user may
/// move. Everything else Nucleic writes stays at the canonical ``NucleicPaths/dataRoot``
/// forever, for reasons that are specific rather than conservative:
///
///   * `nucleic.sqlite` — the metadata store is small, is opened before anything else at launch,
///     and is the one file whose loss can't be re-derived from the mesh.
///   * `Secrets/` — owner-only key material, deliberately not on a removable volume.
///   * `run/` — the AF_UNIX `sun_path` cap is ~104 bytes, so these paths can't move deeper.
///   * logs and `storage-locations.json` itself — the file recording where everything went
///     obviously can't be one of the things that went somewhere.
///
/// `~/.nucleic/control` (Nucleic Control repo checkouts) is also excluded: git worktrees record
/// absolute `gitdir` pointers and the metadata store holds project paths, so relocating it needs
/// a fixup pass this mechanism deliberately doesn't attempt.
public enum StorageDomain: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Hydrangea's content-addressed shard store — the "Copies" (`<support>/carbon`). The reason
    /// this feature exists: an All-Copies Mac carries the mesh's full storage burden.
    case hydrangeaStore
    /// Per-chat session storage: transcripts and each session's agent home (`<support>/sessions`).
    case sessions
    /// Sandbox container filesystems — per-session ext4 rootfs clones (`<support>/containers`).
    case containers
    /// macOS and Linux VM bundles: base images, restore images, per-session clones
    /// (`<support>/macvms`).
    case virtualMachines
    /// Per-project state too big or churny for the metadata store — currently each project's
    /// knowledge graph (`<support>/projects`).
    case projects

    public var id: String { rawValue }

    /// Declaration order is the on-screen order in Settings ▸ Disk Space, largest-first.
    public static let allCases: [StorageDomain] = [
        .hydrangeaStore, .sessions, .containers, .virtualMachines, .projects,
    ]

    public var displayName: String {
        switch self {
        case .hydrangeaStore: "Hydrangea Copies"
        case .sessions: "Chat Storage"
        case .containers: "Sandbox Containers"
        case .virtualMachines: "Virtual Machines"
        case .projects: "Project Data"
        }
    }

    public var explanation: String {
        switch self {
        case .hydrangeaStore:
            "Encrypted Copies of every project's uncommitted work. On a Mac set to All Copies "
                + "this is by far the largest thing Nucleic stores — the usual reason to move it "
                + "to an external drive."
        case .sessions:
            "Each chat's transcript and the agent's home directory for that chat."
        case .containers:
            "The Linux filesystem each sandboxed chat runs in. Regenerable — a moved or deleted "
                + "container is rebuilt from the image on the next turn."
        case .virtualMachines:
            "macOS and Linux VM disk images, including the golden base images. Tens of gigabytes "
                + "each."
        case .projects:
            "Per-project knowledge graphs. Small, but kept beside the rest of a project's state."
        }
    }

    /// The directory Nucleic creates inside the folder the user picks.
    ///
    /// The user chooses a *parent* and Nucleic owns a named child of it. This is what makes the
    /// move safe to reverse: the source it deletes after a verified copy is always a directory
    /// Nucleic created, so picking `/Volumes/Big` can never make `/Volumes/Big` itself the
    /// deletable tree.
    public var destinationDirectoryName: String {
        switch self {
        case .hydrangeaStore: "Nucleic Copies"
        case .sessions: "Nucleic Chats"
        case .containers: "Nucleic Containers"
        case .virtualMachines: "Nucleic Virtual Machines"
        case .projects: "Nucleic Project Data"
        }
    }

    /// Whether this domain's engine uses `clonefile(2)` to make per-session copies, and so is
    /// materially slower and larger on a non-APFS volume (see `MacVMEngine+Base.swift`'s
    /// full-copy fallback). Surfaced as a warning on the move sheet, not a refusal.
    public var usesFileCloning: Bool {
        switch self {
        case .containers, .virtualMachines: true
        case .hydrangeaStore, .sessions, .projects: false
        }
    }

    /// This domain's root when the user hasn't moved it.
    ///
    /// `hydrangeaStore` is the one case that isn't a fixed child of the data root: the store
    /// directory is frozen at `carbon/` for every install that has one, and only an install with
    /// nothing to lose starts at the post-flip path — so its default is whatever
    /// ``HydrangeaStoreLocation/resolve(applicationSupport:activated:fileManager:)`` decides. That
    /// probe stays the sole authority; this type never second-guesses it.
    public func defaultRoot(dataRoot: URL, fileManager: FileManager = .default) -> URL {
        switch self {
        case .hydrangeaStore:
            HydrangeaStoreLocation.resolve(
                applicationSupport: dataRoot, fileManager: fileManager
            ).root
        case .sessions:
            dataRoot.appendingPathComponent("sessions", isDirectory: true)
        case .containers:
            dataRoot.appendingPathComponent("containers", isDirectory: true)
        case .virtualMachines:
            dataRoot.appendingPathComponent("macvms", isDirectory: true)
        case .projects:
            dataRoot.appendingPathComponent("projects", isDirectory: true)
        }
    }
}
