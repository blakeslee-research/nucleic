import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The bridge and direct-file tier use lowercase SHA-256 of the exact UTF-8/file bytes. Keeping the
/// algorithm named here makes optimistic `ifMatch` values portable between tiers.
public enum ObsidianContentHash {
    public static let algorithm = "sha256"

    public static func etag(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct ObsidianFileEntry: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable { case file, folder }
    public let path: String
    public let kind: Kind
    public let size: Int64?
    public let etag: String?
    public let modifiedAt: Date?

    public init(
        path: String, kind: Kind, size: Int64? = nil, etag: String? = nil,
        modifiedAt: Date? = nil
    ) {
        self.path = path; self.kind = kind; self.size = size; self.etag = etag
        self.modifiedAt = modifiedAt
    }
}

public struct ObsidianFileRead: Sendable, Equatable {
    public let path: String
    public let content: String
    public let etag: String
    public let byteCount: Int
    public let modifiedAt: Date?

    public init(
        path: String, content: String, etag: String, byteCount: Int, modifiedAt: Date? = nil
    ) {
        self.path = path; self.content = content; self.etag = etag; self.byteCount = byteCount
        self.modifiedAt = modifiedAt
    }
}

public struct ObsidianFileStat: Sendable, Equatable {
    public let path: String
    public let etag: String
    public let byteCount: Int64
    public let modifiedAt: Date?

    public init(path: String, etag: String, byteCount: Int64, modifiedAt: Date?) {
        self.path = path; self.etag = etag; self.byteCount = byteCount; self.modifiedAt = modifiedAt
    }
}

/// Tier-3 vault access. Every operation resolves symlinks at the filesystem boundary; a lexical
/// `..` check alone is explicitly insufficient because Obsidian vaults commonly contain symlinked
/// folders.
public actor ObsidianVaultFiles {
    /// Folders this tier never reads or writes, matched on the *first* path component. Plugin and
    /// workspace configuration is a bridge-tier concern: a note write that reaches `.obsidian`
    /// can replace an enabled plugin's `main.js`, which Obsidian then executes outside the
    /// sandbox, so the direct-file tier exposes none of it.
    public static let protectedRoots: Set<String> = [".obsidian", ".trash"]

    public let rootURL: URL
    /// The vault folder as given (standardized, links NOT resolved): round 6i (K-8) asks the trust snapshot about both
    /// this and the resolved `rootURL`, because a folder that was a link when the store was built is still a folder an
    /// agent can swap.
    private let configuredURL: URL
    private let fileManager: FileManager

    public init(rootURL: URL, fileManager: FileManager = .default) throws {
        let root = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw ObsidianError.invalidVaultConfiguration("Vault directory does not exist: \(root.path)") }
        self.configuredURL = rootURL.standardizedFileURL
        self.rootURL = root
        self.fileManager = fileManager
    }

    /// Round 6i (K-8): the direct-file tier checks a path and then uses it by name, which cannot be made safe inside a
    /// folder an agent can change, so it serves a vault only when neither its configured nor its resolved path is inside
    /// one. Asked at every operation (a project sandboxed after the store was cached is covered). The bridge tier is
    /// untouched.
    private func requireDirectAccess() throws {
        guard ObsidianDirectFiles.allowed(vaultPaths: [configuredURL.path, rootURL.path]) else {
            throw ObsidianError.invalidVaultConfiguration(HostWriteTexts.obsidianVaultInsideAgentFolder)
        }
    }

    public func list(
        path: String? = nil, recursive: Bool = true,
        include: @Sendable (ObsidianFileEntry) -> Bool = { _ in true }
    ) throws -> [ObsidianFileEntry] {
        try requireDirectAccess()
        let base = try resolvedExisting(path ?? "", allowRoot: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: base.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw ObsidianError.unsupported("List path is not a folder: \(path ?? "")") }
        var entries: [ObsidianFileEntry] = []
        try walk(base, recursive: recursive, into: &entries, include: include)
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    public func read(_ path: String) throws -> ObsidianFileRead {
        try requireDirectAccess()
        let url = try resolvedExisting(path)
        let data = try Data(contentsOf: url)
        guard let content = String(data: data, encoding: .utf8) else {
            throw ObsidianError.unsupported("Only UTF-8 text files can be read directly: \(path)")
        }
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        return ObsidianFileRead(
            path: relativePath(url), content: content, etag: ObsidianContentHash.etag(data),
            byteCount: data.count, modifiedAt: attributes[.modificationDate] as? Date)
    }

    @discardableResult
    public func write(
        _ path: String, content: String, mode: ObsidianWriteMode,
        ifMatch: String? = nil, createDirs: Bool = false
    ) throws -> ObsidianFileStat {
        try requireDirectAccess()
        let destination = try resolvedDestination(path, createDirs: createDirs)
        let exists = fileManager.fileExists(atPath: destination.path)
        if mode == .create, exists { throw ObsidianError.conflict(expected: "missing", found: "exists") }
        if mode != .create, !exists, mode != .overwrite {
            throw ObsidianError.unsupported("Cannot \(mode.rawValue) a missing note: \(path)")
        }
        if let ifMatch {
            guard exists else { throw ObsidianError.conflict(expected: ifMatch, found: "missing") }
            let found = ObsidianContentHash.etag(try Data(contentsOf: destination))
            guard found == ifMatch else { throw ObsidianError.conflict(expected: ifMatch, found: found) }
        }

        var data = Data(content.utf8)
        if exists, mode == .append || mode == .prepend {
            let old = try Data(contentsOf: destination)
            data = mode == .append ? old + data : data + old
        }
        // Atomic replacement avoids leaving a half-written note if the app is interrupted.
        try data.write(to: destination, options: .atomic)
        return try statURL(destination)
    }

    /// Direct deletion always moves into the vault's `.trash`; permanent deletion is intentionally
    /// absent from this API so a fallback can never bypass Obsidian's recovery semantics.
    @discardableResult
    public func deleteToTrash(_ path: String, ifMatch: String? = nil) throws -> String {
        try requireDirectAccess()
        let source = try resolvedExisting(path)
        if let ifMatch {
            let found = ObsidianContentHash.etag(try Data(contentsOf: source))
            guard found == ifMatch else { throw ObsidianError.conflict(expected: ifMatch, found: found) }
        }
        let trash = rootURL.appendingPathComponent(".trash", isDirectory: true)
        try fileManager.createDirectory(at: trash, withIntermediateDirectories: true)
        guard Self.contains(trash.resolvingSymlinksInPath(), in: rootURL) else {
            throw ObsidianError.pathEscapesVault(".trash")
        }
        var destination = trash.appendingPathComponent(source.lastPathComponent)
        if fileManager.fileExists(atPath: destination.path) {
            destination = trash.appendingPathComponent(
                "\(source.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).\(source.pathExtension)")
        }
        try fileManager.moveItem(at: source, to: destination)
        return relativePath(destination)
    }

    public func stat(_ path: String) throws -> ObsidianFileStat {
        try requireDirectAccess()
        return try statURL(resolvedExisting(path))
    }

    public func search(
        query: String, path: String? = nil, limit: Int = 50
    ) throws -> [(path: String, line: Int, text: String)] {
        let files = try list(path: path, recursive: true) { $0.kind == .file }
        var matches: [(String, Int, String)] = []
        for entry in files where matches.count < limit {
            guard ["md", "txt", "canvas"].contains(
                URL(fileURLWithPath: entry.path).pathExtension.lowercased()),
                  let content = try? read(entry.path).content
            else { continue }
            for (offset, line) in content.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.localizedCaseInsensitiveContains(query) {
                matches.append((entry.path, offset + 1, String(line)))
                if matches.count == limit { break }
            }
        }
        return matches
    }

    // MARK: - Containment

    private func resolvedExisting(_ relative: String, allowRoot: Bool = false) throws -> URL {
        let lexical = try lexicalURL(relative, allowRoot: allowRoot)
        let resolved = lexical.resolvingSymlinksInPath()
        guard Self.contains(resolved, in: rootURL) else {
            throw ObsidianError.pathEscapesVault(relative)
        }
        try checkResolvedProtected(resolved, reporting: relative)
        guard fileManager.fileExists(atPath: resolved.path) else {
            throw ObsidianError.bridge(code: .notFound, message: "No vault item at \(relative)", details: nil)
        }
        return resolved
    }

    private func resolvedDestination(_ relative: String, createDirs: Bool) throws -> URL {
        let destinationURL = try lexicalURL(relative)
        let parent = destinationURL.deletingLastPathComponent()
        // Check the nearest parent that already exists *before* creating anything. Otherwise a
        // path such as `escape/new/file`, where `escape` is a symlink outside the vault, could
        // create `new` outside the boundary before the later resolved-parent check rejected it.
        var existingAncestor = parent
        while !fileManager.fileExists(atPath: existingAncestor.path),
              existingAncestor.path != rootURL.path {
            existingAncestor.deleteLastPathComponent()
        }
        let resolvedAncestor = existingAncestor.resolvingSymlinksInPath()
        guard Self.contains(resolvedAncestor, in: rootURL) else {
            throw ObsidianError.pathEscapesVault(relative)
        }
        // Re-run the protected check against where the write would *actually* land, before
        // `createDirectory` below can materialize folders. `existingAncestor` is the deepest
        // folder that already exists, so resolving it catches an in-vault symlink such as
        // `notes/link -> .obsidian`, which stays inside the vault and therefore passes every
        // containment check while still naming protected state.
        let effective = resolvedAncestor.path + destinationURL.path.dropFirst(existingAncestor.path.count)
        try Self.checkProtected(Self.vaultRelative(effective, in: rootURL), reporting: relative)
        if !fileManager.fileExists(atPath: parent.path) {
            guard createDirs else {
                throw ObsidianError.unsupported("Parent folder is missing; set createDirs to create it.")
            }
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let resolvedParent = parent.resolvingSymlinksInPath()
        guard Self.contains(resolvedParent, in: rootURL) else {
            throw ObsidianError.pathEscapesVault(relative)
        }
        let resolvedDestination = resolvedParent.appendingPathComponent(destinationURL.lastPathComponent)
        try checkResolvedProtected(resolvedDestination, reporting: relative)
        if fileManager.fileExists(atPath: resolvedDestination.path) {
            let final = resolvedDestination.resolvingSymlinksInPath()
            guard Self.contains(final, in: rootURL) else {
                throw ObsidianError.pathEscapesVault(relative)
            }
            try checkResolvedProtected(final, reporting: relative)
            return final
        }
        return resolvedDestination
    }

    private func lexicalURL(_ relative: String, allowRoot: Bool = false) throws -> URL {
        // Canonicalize *before* the protected check: `./.obsidian/x`, `.//.obsidian/x` and
        // `.obsidian/./x` all name `.obsidian/x`, and a check that ran on the raw string would
        // miss every one of them because `standardizedFileURL` only collapses them afterwards.
        let clean = try Self.canonical(relative)
        guard allowRoot || !clean.isEmpty else { throw ObsidianError.pathEscapesVault(relative) }
        try Self.checkProtected(clean, reporting: relative)
        let candidate = rootURL.appendingPathComponent(clean).standardizedFileURL
        guard Self.contains(candidate, in: rootURL) else { throw ObsidianError.pathEscapesVault(relative) }
        return candidate
    }

    /// The canonical vault-relative form of a caller-supplied path: `\` becomes `/`, absolute
    /// paths and any `..` component are refused outright, and empty/`.` components are dropped.
    /// The bridge tier applies the identical rule so both tiers protect the same set of paths.
    static func canonical(_ relative: String) throws -> String {
        let normalized = relative.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/") else { throw ObsidianError.pathEscapesVault(relative) }
        var components: [String] = []
        for component in normalized.split(separator: "/", omittingEmptySubsequences: false) {
            guard component != ".." else { throw ObsidianError.pathEscapesVault(relative) }
            guard !component.isEmpty, component != "." else { continue }
            components.append(String(component))
        }
        return components.joined(separator: "/")
    }

    /// Whether a canonical vault-relative path's *first* component is protected. The comparison is
    /// case-folded because APFS is case-insensitive by default, so `.Obsidian/plugins/…` and
    /// `.obsidian/plugins/…` open the same file.
    static func isProtected(_ canonical: String) -> Bool {
        guard let first = canonical.split(separator: "/").first else { return false }
        return protectedRoots.contains(first.lowercased())
    }

    static func checkProtected(_ canonical: String, reporting relative: String) throws {
        guard isProtected(canonical) else { return }
        throw ObsidianError.protectedPath(relative)
    }

    /// Applies the protected check to a resolved absolute path. Containment alone is not enough:
    /// a symlink that stays inside the vault can still point at protected state.
    private func checkResolvedProtected(_ resolved: URL, reporting relative: String) throws {
        try Self.checkProtected(Self.vaultRelative(resolved.path, in: rootURL), reporting: relative)
    }

    /// The vault-relative form of an absolute path already known to be inside `root`.
    private static func vaultRelative(_ path: String, in root: URL) -> String {
        let prefix = root.path == "/" ? "/" : root.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : ""
    }

    private static func contains(_ candidate: URL, in root: URL) -> Bool {
        let rootPrefix = root.path == "/" ? "/" : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(rootPrefix)
    }

    // MARK: - File helpers

    private func walk(
        _ directory: URL, recursive: Bool, into entries: inout [ObsidianFileEntry],
        include: @Sendable (ObsidianFileEntry) -> Bool
    ) throws {
        let children = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [])
        for child in children {
            let relative = relativePath(child)
            if Self.isProtected(relative) { continue }
            let resolved = child.resolvingSymlinksInPath()
            guard Self.contains(resolved, in: rootURL) else { continue }
            // A symlink that stays inside the vault can still point into protected state, so the
            // resolved location is checked as well as the lexical one.
            if Self.isProtected(Self.vaultRelative(resolved.path, in: rootURL)) { continue }
            let values = try resolved.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            let isDirectory = values.isDirectory == true
            let entry = ObsidianFileEntry(
                path: relative, kind: isDirectory ? .folder : .file,
                size: isDirectory ? nil : Int64(values.fileSize ?? 0), etag: nil,
                modifiedAt: values.contentModificationDate)
            if include(entry) { entries.append(entry) }
            if recursive, isDirectory { try walk(resolved, recursive: true, into: &entries, include: include) }
        }
    }

    private func statURL(_ url: URL) throws -> ObsidianFileStat {
        let data = try Data(contentsOf: url)
        let attrs = try fileManager.attributesOfItem(atPath: url.path)
        return ObsidianFileStat(
            path: relativePath(url), etag: ObsidianContentHash.etag(data),
            byteCount: (attrs[.size] as? NSNumber)?.int64Value ?? Int64(data.count),
            modifiedAt: attrs[.modificationDate] as? Date)
    }

    private func relativePath(_ url: URL) -> String {
        // Normalize exactly the way `rootURL` was normalized in `init`. `contentsOfDirectory(at:)`
        // hands back `/private/var/…` for the same file the root records as `/var/…`, and without
        // this the prefix check misses and every listed path collapses to its bare filename.
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = rootURL.path == "/" ? "/" : rootURL.path + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : url.lastPathComponent
    }
}
