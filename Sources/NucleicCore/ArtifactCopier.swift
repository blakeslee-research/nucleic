import Foundation

/// Copies one host file into an agent's worktree without granting the agent a host shell.
///
/// The MCP handler supplies the user-approval gate. This type owns the filesystem contract: the
/// source may be any regular file the host can read, while the destination must remain below the
/// worktree after symlink resolution and may not replace an existing item.
enum ArtifactCopier {
    struct Result: Sendable, Equatable {
        let source: String
        let destination: String
        let byteCount: Int64
    }

    enum CopyError: LocalizedError, Equatable {
        case sourceMustBeAbsolute
        case destinationMustBeRelative
        case destinationEscapesWorktree
        case sourceIsNotARegularFile(String)
        case destinationExists(String)
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .sourceMustBeAbsolute:
                "The artifact source must be an absolute host path."
            case .destinationMustBeRelative:
                "The destination must be a non-empty path relative to the agent worktree."
            case .destinationEscapesWorktree:
                "The destination must stay inside the agent worktree (including through symlinks)."
            case .sourceIsNotARegularFile(let path):
                "The artifact source is not a readable regular file: \(path)"
            case .destinationExists(let path):
                "The destination already exists; copy_artifact never overwrites files: \(path)"
            case .copyFailed(let message):
                "Could not copy the artifact: \(message)"
            }
        }
    }

    /// Normalize a destination for approval display and conflict locking. ``copy`` repeats this
    /// lexical check and additionally checks resolved parent directories before writing.
    static func relativeDestination(_ destination: String) throws -> String {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !NSString(string: trimmed).isAbsolutePath else {
            throw CopyError.destinationMustBeRelative
        }
        let normalized = NSString(string: trimmed).standardizingPath
        guard normalized != ".", normalized != "..", !normalized.hasPrefix("../") else {
            throw CopyError.destinationEscapesWorktree
        }
        return normalized
    }

    static func copy(source: String, destination: String, worktree: String) throws -> Result {
        let fm = FileManager.default
        guard NSString(string: source).isAbsolutePath else { throw CopyError.sourceMustBeAbsolute }
        let relative = try relativeDestination(destination)

        let sourceURL = URL(fileURLWithPath: source).standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              (try? sourceURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw CopyError.sourceIsNotARegularFile(sourceURL.path) }

        let root = URL(fileURLWithPath: worktree, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let destinationURL = root.appendingPathComponent(relative).standardizedFileURL
        guard contains(destinationURL, in: root) else { throw CopyError.destinationEscapesWorktree }

        let parent = destinationURL.deletingLastPathComponent()
        // Check the nearest parent that already exists *before* creating anything. Otherwise a
        // path such as `escape/new/file`, where `escape` is a symlink outside the worktree, could
        // create `new` outside the boundary before the later resolved-parent check rejected it.
        var existingAncestor = parent
        while !fm.fileExists(atPath: existingAncestor.path), existingAncestor.path != root.path {
            existingAncestor.deleteLastPathComponent()
        }
        guard contains(existingAncestor.resolvingSymlinksInPath(), in: root) else {
            throw CopyError.destinationEscapesWorktree
        }
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            throw CopyError.copyFailed(error.localizedDescription)
        }
        let resolvedParent = parent.resolvingSymlinksInPath()
        guard contains(resolvedParent, in: root) else { throw CopyError.destinationEscapesWorktree }
        let resolvedDestination = resolvedParent.appendingPathComponent(destinationURL.lastPathComponent)
        guard !fm.fileExists(atPath: resolvedDestination.path) else {
            throw CopyError.destinationExists(resolvedDestination.path)
        }

        // Stage beside the target and rename into place so a failed copy never leaves a truncated
        // file bearing the requested destination name.
        let staging = resolvedParent.appendingPathComponent(".nucleic-copy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.copyItem(at: sourceURL, to: staging)
            try fm.moveItem(at: staging, to: resolvedDestination)
            let attrs = try fm.attributesOfItem(atPath: resolvedDestination.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return Result(
                source: sourceURL.path, destination: resolvedDestination.path, byteCount: bytes)
        } catch {
            throw CopyError.copyFailed(error.localizedDescription)
        }
    }

    private static func contains(_ candidate: URL, in root: URL) -> Bool {
        let rootPrefix = root.path == "/" ? "/" : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(rootPrefix)
    }
}
