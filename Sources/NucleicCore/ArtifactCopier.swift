import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Copies one host file into an agent's worktree without granting the agent a host shell.
///
/// The MCP handler supplies the user-approval gate. This type owns the filesystem contract: the
/// source may be any regular file the host can read, while the destination must remain below the
/// worktree and may not replace an existing item.
///
/// Round 6i, part K (K-1): the copy is two steps around the card. ``prepare`` opens the source ONCE
/// and walks the worktree and the existing destination folders link-free from `/`, holding every
/// folder (nothing is resolved through links first, so a worktree an agent renamed and replaced by
/// a link is refused, not trusted as the boundary); ``commit``, after the card, makes the missing
/// folders and creates the file exclusively inside the held folder, reading the held source. Neither
/// step re-reads a path.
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
        /// The worktree cannot be opened as the plain folder Nucleic set up (a link below an agent-writable
        /// root, a missing, empty or relative path). Text M59.
        case worktreeNotPlain
        /// The task was cancelled before the file was in place. Text M61.
        case cancelled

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
            case .worktreeNotPlain:
                HostWriteTexts.copyArtifactWorktreeNotPlain
            case .cancelled:
                HostWriteTexts.copyArtifactCancelled
            }
        }
    }

    /// Everything the card and the commit need, decided before the card is shown: the source opened once and the folders
    /// held. Held across the card's `await`; releasing it closes every descriptor.
    final class Prepared: @unchecked Sendable {
        /// What the user approves as the source: the kernel's path of the OPENED file (links resolved).
        let realSource: String
        /// What the user approves as the destination: the walked worktree path plus the relative destination.
        let realDestination: String
        /// The worktree as given plus the relative destination: the spelling the agent's own mounts use.
        let agentDestination: String
        /// The normalised destination, relative to the worktree.
        let relative: String

        #if !os(Windows)
        fileprivate let source: OpenedSourceFile
        /// The deepest destination folder that already existed.
        fileprivate let folder: HostGitHeldDirectory
        /// The folder names below `folder` that do not exist yet, outermost first.
        fileprivate let missingFolders: [String]
        fileprivate let finalName: String

        fileprivate init(
            realSource: String, realDestination: String, agentDestination: String, relative: String,
            source: OpenedSourceFile, folder: HostGitHeldDirectory, missingFolders: [String], finalName: String
        ) {
            self.realSource = realSource
            self.realDestination = realDestination
            self.agentDestination = agentDestination
            self.relative = relative
            self.source = source
            self.folder = folder
            self.missingFolders = missingFolders
            self.finalName = finalName
        }
        #else
        fileprivate init(realSource: String, realDestination: String, agentDestination: String, relative: String) {
            self.realSource = realSource
            self.realDestination = realDestination
            self.agentDestination = agentDestination
            self.relative = relative
        }
        #endif
    }

    /// Normalize a destination for approval display and conflict locking. ``prepare`` repeats this
    /// lexical check and additionally walks the destination's existing folders without following links.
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

    /// Prepare then commit; for tests and callers that need no card in between.
    static func copy(source: String, destination: String, worktree: String) throws -> Result {
        #if os(Windows)
        return try legacyCopy(source: source, destination: destination, worktree: worktree)
        #else
        return try commit(try prepare(source: source, destination: destination, worktree: worktree))
        #endif
    }

    #if !os(Windows)

    /// Step one (before the card): validate, open the source once, open the worktree and every existing destination
    /// folder link-free from `/`. Touches nothing on disk. Refusals: `.destinationMustBeRelative`,
    /// `.destinationEscapesWorktree`, `.sourceMustBeAbsolute`, `.sourceIsNotARegularFile(source as given)`,
    /// `.worktreeNotPlain`, `.destinationExists`, `.copyFailed`.
    static func prepare(
        source: String, destination: String, worktree: String, trust: HostGitTrustSnapshot = HostGitTrust.current
    ) throws -> Prepared {
        let relative = try relativeDestination(destination)
        guard NSString(string: source).isAbsolutePath else { throw CopyError.sourceMustBeAbsolute }

        let opened: OpenedSourceFile
        do {
            opened = try OpenedSourceFile.open(source)
        } catch {
            // The path as the agent gave it, which is what the agent can act on.
            throw CopyError.sourceIsNotARegularFile(source)
        }

        // The fix for K-1: the worktree is opened by the walk from `/` (a link below an agent-writable root is refused);
        // nothing resolves it through links first.
        guard let rootPath = absoluteWorktree(worktree) else { throw CopyError.worktreeNotPlain }
        let root: HostGitHeldDirectory
        do {
            root = try HeldFolders.open(rootPath, creatingMode: nil, trust: trust)
        } catch {
            throw CopyError.worktreeNotPlain
        }

        // K1-10 (round 6j): cut at the BYTE 0x2F, not at the `Character` "/" (`a/\u{301}b` is two components for the kernel).
        let parts = HostPathBytes.components(relative)
        guard let finalName = parts.last, parts.allSatisfy({ HostPathBytes.isComponent($0) }) else {
            throw CopyError.destinationEscapesWorktree
        }
        var held = root
        var missing: [String] = []
        for name in parts.dropLast() {
            if !missing.isEmpty {
                missing.append(name)
                continue
            }
            do {
                held = try HeldFolders.openChild(named: name, in: held)
            } catch let failure as HostFileFailure {
                switch failure {
                case .missing: missing.append(name)
                case .notPlain: throw CopyError.destinationEscapesWorktree
                default: throw CopyError.copyFailed(describe(failure))
                }
            } catch {
                throw CopyError.copyFailed(describe(.failed(EIO)))
            }
        }

        let agentDestination = join(worktree, relative)
        if missing.isEmpty {
            var info = stat()
            if fstatat(held.descriptor, finalName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                throw CopyError.destinationExists(agentDestination)
            }
        }
        return Prepared(
            realSource: opened.realPath, realDestination: join(root.path, relative),
            agentDestination: agentDestination, relative: relative, source: opened, folder: held,
            missingFolders: missing, finalName: finalName)
    }

    /// Step two (after the card): make the missing folders inside the held folder, then create the file exclusively
    /// from the held source. Folders made before a failure stay. Refusals: `.cancelled`, `.destinationEscapesWorktree`
    /// (a link planted where a folder was to be made), `.destinationExists` (a name planted since `prepare`),
    /// `.copyFailed`.
    static func commit(_ prepared: Prepared) throws -> Result {
        if Task.isCancelled { throw CopyError.cancelled }
        var folder = prepared.folder
        for name in prepared.missingFolders {
            do {
                folder = try HeldFolders.openOrMakeChild(named: name, in: folder)
            } catch let failure as HostFileFailure {
                switch failure {
                case .notPlain: throw CopyError.destinationEscapesWorktree
                case .cancelled: throw CopyError.cancelled
                default: throw CopyError.copyFailed(describe(failure))
                }
            } catch {
                throw CopyError.copyFailed(describe(.failed(EIO)))
            }
        }
        do {
            let bytes = try HeldFolderFiles.createExclusive(
                named: prepared.finalName, in: folder, copyingFrom: prepared.source, mode: prepared.source.mode)
            return Result(source: prepared.realSource, destination: prepared.agentDestination, byteCount: bytes)
        } catch let failure as HostFileFailure {
            switch failure {
            case .exists: throw CopyError.destinationExists(prepared.agentDestination)
            case .cancelled: throw CopyError.cancelled
            case .notPlain: throw CopyError.destinationEscapesWorktree
            default: throw CopyError.copyFailed(describe(failure))
            }
        } catch {
            throw CopyError.copyFailed(describe(.failed(EIO)))
        }
    }

    /// The worktree as an absolute path, or nil (empty, relative: today's code resolved those against the process's
    /// working directory). The walk in `HeldFolders.open` is the one place the path is opened.
    private static func absoluteWorktree(_ worktree: String) -> String? {
        guard worktree.hasPrefix("/") else { return nil }
        return worktree
    }

    /// The system's own words for the errno behind a failure (never a new sentence of ours).
    private static func describe(_ failure: HostFileFailure) -> String {
        let code: Int32
        switch failure {
        case .missing: code = ENOENT
        case .notPlain: code = ENOTDIR
        case .exists: code = EEXIST
        case .notRegular: code = EINVAL
        case .tooLarge: code = EFBIG
        case .cancelled: code = EINTR
        case .failed(let value): code = value
        }
        return String(cString: strerror(code))
    }

    #else

    /// The tool is not built for Windows (POSIX descriptors): `prepare` and `commit` refuse.
    static func prepare(
        source: String, destination: String, worktree: String, trust: HostGitTrustSnapshot = HostGitTrust.current
    ) throws -> Prepared {
        throw CopyError.worktreeNotPlain
    }

    static func commit(_ prepared: Prepared) throws -> Result {
        throw CopyError.worktreeNotPlain
    }

    /// Today's path-based copy, kept for Windows only.
    private static func legacyCopy(source: String, destination: String, worktree: String) throws -> Result {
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
        do {
            try fm.copyItem(at: sourceURL, to: resolvedDestination)
            let attrs = try fm.attributesOfItem(atPath: resolvedDestination.path)
            let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return Result(source: sourceURL.path, destination: resolvedDestination.path, byteCount: bytes)
        } catch {
            throw CopyError.copyFailed(error.localizedDescription)
        }
    }

    private static func contains(_ candidate: URL, in root: URL) -> Bool {
        let rootPrefix = root.path == "/" ? "/" : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(rootPrefix)
    }

    #endif

    /// `directory` + "/" + `name`, without a doubled slash.
    private static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}
