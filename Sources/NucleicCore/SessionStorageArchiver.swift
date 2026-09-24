import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Compresses one session's on-disk storage — the `…/sessions/<id>/` directory holding the
/// canonical `transcript.jsonl`, its render sidecars, and the agent home (`claude-home/`) — into
/// a sibling `…/sessions/<id>.tar.gz`, and transparently unpacks it the moment anything needs
/// the files again. At hundreds-to-thousands of sessions those directories are what balloons
/// Nucleic's storage into the tens-to-hundreds of gigabytes; the JSONL transcripts and seeded
/// agent homes they contain are exactly the kind of redundant text gzip collapses by an order
/// of magnitude.
///
/// Mechanics are deliberately boring: the system `tar` (present on macOS, Linux, and modern
/// Windows — macOS has no system zstd, and the vendored libarchive module is not linked into
/// NucleicCore) writes a `.partial` temp in the same directory, which is renamed into place
/// only after tar exits cleanly, and only then is the directory removed. Every step degrades
/// safely: a crash mid-compress leaves the directory authoritative (the stale temp/archive is
/// swept on the next attempt), and a failed extraction leaves the archive in place for the next
/// try. The invariant readers rely on: **whenever a directory and an archive both exist, the
/// directory wins** — `compress` deletes the directory last, so its presence proves the archive
/// may be stale.
///
/// Callers serialize through a per-directory lock, so a compress racing an unpack of the same
/// session converges instead of corrupting (the loser blocks, then observes the winner's end
/// state). *Cross-process* exclusion is out of scope — the `AppStore` only compresses sessions
/// with no live controller, no hydration in flight, and no active transfer, which is what keeps
/// tar from ever running under a live reader (see `sweepCompressibleSessionStorage`).
public enum SessionStorageArchiver {

    /// Codex-owned runtime caches that are regenerated on demand and are safe to remove from an
    /// inactive sandbox home. Native thread state (`.codex/sessions`), login/config files, and
    /// every Nucleic-owned transcript/render file are intentionally absent from this allowlist.
    public static let codexRuntimePrunePaths = [
        ".tmp",
        "tmp",
        "computer-use",
        "plugins/.remote-plugin-install-staging",
        "plugins/.plugin-appserver",
    ]

    /// Paths under `<session>/claude-home` that never go into an archive. Everything here is
    /// regenerable: plugin payloads the next turn re-links from the host (see
    /// `SessionController.seedClaudeHomeTemplate`), toolchains and package caches agents install
    /// into `$HOME`, Codex's plugin/runtime caches (re-seeded from the host on the next turn), and
    /// Claude's per-process scratch. The resume state hydrate depends on — Claude's
    /// `projects/**.jsonl`, Codex's `.codex/sessions`, the `.claude.json` / auth files — and every
    /// Nucleic transcript/render file at the session root are deliberately absent.
    ///
    /// Growing this list must bump ``archiveSlimVersion`` so existing archives are re-slimmed.
    public static let archiveHomeExclusions: [String] = [
        // Claude plugin payloads (the plugin *configuration* files beside them are kept).
        "plugins/marketplaces", "plugins/cache",
        ".claude/plugins/marketplaces", ".claude/plugins/cache",
        // Claude scratch: debug logs, edit backups, paste buffers, shell snapshots.
        "debug", "file-history", "paste-cache", "shell-snapshots",
        // Toolchains and package caches.
        ".rustup", ".cargo/registry", ".cargo/git", ".cache", ".npm", ".local/lib",
        ".local/share/pnpm", "go/pkg/mod",
        // Codex plugin payloads and runtime caches.
        ".codex/plugins", ".codex/cache",
    ] + codexRuntimePrunePaths.filter { !$0.hasPrefix("plugins/") }.map { ".codex/" + $0 }

    /// Path components excluded wherever they appear under `claude-home` — dependency trees that
    /// `npm`/`pnpm` rebuild from a lockfile.
    public static let archiveHomeExcludedComponents: Set<String> = ["node_modules"]

    /// The exclusion generation existing archives were last slimmed to. Stored as a marker in the
    /// sessions root by the one-time re-slim pass (`AppStore.sweepSlimmableSessionArchives`).
    public static let archiveSlimVersion = 1

    /// Whether `relativePath` (relative to `<session>/claude-home`, no leading slash) is excluded
    /// from archives — itself, or through an excluded ancestor.
    static func isExcludedFromArchive(homeRelativePath relativePath: String) -> Bool {
        let path = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        guard !path.isEmpty else { return false }
        if path.split(separator: "/").contains(where: {
            archiveHomeExcludedComponents.contains(String($0))
        }) { return true }
        return archiveHomeExclusions.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Whether an archive member name (`<id>/claude-home/…`, as `tar -t` prints it) is excluded.
    static func isExcludedArchiveMember(_ member: String, sessionName: String) -> Bool {
        var name = member
        if name.hasPrefix("./") { name.removeFirst(2) }
        let prefix = sessionName + "/claude-home/"
        guard name.hasPrefix(prefix) else { return false }
        return isExcludedFromArchive(homeRelativePath: String(name.dropFirst(prefix.count)))
    }

    public enum ArchiveError: Error, LocalizedError {
        case tarNotFound
        case missingDirectory(String)
        case tarFailed(status: Int32, stderr: String)
        case emptyArchive(String)

        public var errorDescription: String? {
            switch self {
            case .tarNotFound:
                return "no `tar` executable found — session storage cannot be (un)compressed"
            case .missingDirectory(let path):
                return "session storage directory missing: \(path)"
            case .tarFailed(let status, let stderr):
                return "tar exited \(status): \(stderr)"
            case .emptyArchive(let path):
                return "tar produced an empty archive at \(path)"
            }
        }
    }

    /// One lock per session directory path, created on demand and never discarded — the map
    /// grows by one small object per session ever (un)compressed in this process, which is
    /// bounded by the session count and far cheaper than the correctness it buys: a compress
    /// and an unpack of the *same* session serialize, while different sessions proceed in
    /// parallel. `stateLock` guards only the map itself.
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var dirLocks: [String: NSLock] = [:]

    private static func lock(for dir: URL) -> NSLock {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = dirLocks[dir.path] { return existing }
        let fresh = NSLock()
        dirLocks[dir.path] = fresh
        return fresh
    }

    /// The archive a session directory compresses into: a `.tar.gz` sibling named after the
    /// directory (`sessions/<id>/` ↔ `sessions/<id>.tar.gz`), so a glance at `sessions/`
    /// shows exactly which chats are packed away.
    public static func archiveURL(forSessionDir dir: URL) -> URL {
        URL(fileURLWithPath: dir.path + ".tar.gz", isDirectory: false)
    }

    /// The temp the archive is assembled in before the atomic rename — dot-prefixed and
    /// deterministic, so a crash leaves at most one stale partial per session and the next
    /// attempt reclaims it.
    private static func partialURL(forSessionDir dir: URL) -> URL {
        let name = dir.lastPathComponent
        return dir.deletingLastPathComponent()
            .appendingPathComponent(".\(name).tar.gz.partial", isDirectory: false)
    }

    /// Whether this session's storage currently lives as a compressed archive (and only as
    /// one — a directory that still exists wins, see the type comment's invariant).
    public static func isArchived(sessionDir dir: URL) -> Bool {
        let fm = FileManager.default
        return !fm.fileExists(atPath: dir.path)
            && fm.fileExists(atPath: archiveURL(forSessionDir: dir).path)
    }

    /// Remove only the known-regenerable Codex runtime caches from
    /// `<session>/claude-home/.codex`. The session directory remains in place: in particular this
    /// never touches Codex's native `.codex/sessions`, Claude's `projects`, or Nucleic's canonical
    /// transcript and render sidecars.
    ///
    /// The same per-session lock as archive/restore serializes direct callers. Parent components
    /// must be real directories rather than symlinks before a child is removed, so a sandboxed
    /// agent cannot point `.codex` or `plugins` outside its session and make the sweep follow it.
    public static func pruneCodexRuntime(sessionDir dir: URL) {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        pruneCodexRuntimeLocked(sessionDir: dir)
    }

    private static func pruneCodexRuntimeLocked(sessionDir dir: URL) {
        for target in prunableCodexRuntimeURLs(sessionDir: dir) {
            try? FileManager.default.removeItem(at: target)
        }
    }

    /// Apply the runtime-prune migration to either an unpacked historic session or a legacy
    /// whole-session archive. Archived sessions are extracted, pruned, and re-compressed before
    /// returning, so existing installations retain their current storage representation while
    /// shedding the caches seeded by older Nucleic versions.
    ///
    /// The original archive remains beside the temporary extracted directory until the replacement
    /// archive has been fully written and validated. If rewriting fails before replacement, the
    /// extraction is discarded and the original archive stays authoritative; if failure happens
    /// after replacement, the complete directory stays authoritative under the normal archive
    /// invariant. Native provider sessions and Nucleic transcript files are never targets.
    @discardableResult
    public static func pruneHistoricCodexRuntime(sessionDir dir: URL) throws -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        guard containsPrunableCodexRuntimeUnlocked(sessionDir: dir) else { return false }
        let wasArchived = isArchived(sessionDir: dir)
        if wasArchived {
            guard ensureUnpackedLocked(sessionDir: dir, consumeArchive: false) else { return false }
        }
        pruneCodexRuntimeLocked(sessionDir: dir)
        guard wasArchived else { return true }

        do {
            try compressLocked(sessionDir: dir)
        } catch {
            // Before archive replacement the original is still complete, so return to the exact
            // packed state we started from. If no archive remains, compression failed at its final
            // directory-removal edge and the directory is the only authoritative copy — keep it.
            if FileManager.default.fileExists(atPath: archiveURL(forSessionDir: dir).path) {
                try? FileManager.default.removeItem(at: dir)
            }
            throw error
        }
        return true
    }

    /// Cheap eligibility probe used by the idle sweep so already-pruned sessions do not consume
    /// its bounded work slots forever. `pruneCodexRuntime` repeats all safety checks under the
    /// per-session lock; this probe is not relied on for correctness.
    public static func containsPrunableCodexRuntime(sessionDir dir: URL) -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        return containsPrunableCodexRuntimeUnlocked(sessionDir: dir)
    }

    private static func containsPrunableCodexRuntimeUnlocked(sessionDir dir: URL) -> Bool {
        if FileManager.default.fileExists(atPath: dir.path) {
            return prunableCodexRuntimeURLs(sessionDir: dir).isEmpty == false
        }
        guard isArchived(sessionDir: dir) else { return false }
        let root = dir.lastPathComponent + "/claude-home/.codex/"
        guard let listing = try? tarListing(archiveURL(forSessionDir: dir)) else { return false }
        return codexRuntimePrunePaths.contains { relativePath in
            let target = root + relativePath
            return listing.contains { $0 == target || $0 == target + "/" || $0.hasPrefix(target + "/") }
        }
    }

    private static func prunableCodexRuntimeURLs(sessionDir dir: URL) -> [URL] {
        let home = dir.appendingPathComponent("claude-home", isDirectory: true)
        let codex = home.appendingPathComponent(".codex", isDirectory: true)
        guard isPlainDirectory(home), isPlainDirectory(codex) else { return [] }

        let fm = FileManager.default
        var targets: [URL] = []
        for relativePath in codexRuntimePrunePaths {
            let components = relativePath.split(separator: "/").map(String.init)
            guard let leaf = components.last else { continue }
            var parent = codex
            var safe = true
            for component in components.dropLast() {
                parent.appendPathComponent(component, isDirectory: true)
                guard isPlainDirectory(parent) else {
                    safe = false
                    break
                }
            }
            guard safe else { continue }
            let target = parent.appendingPathComponent(leaf)
            if fm.fileExists(atPath: target.path)
                || (try? fm.attributesOfItem(atPath: target.path))?[.type]
                    as? FileAttributeType == .typeSymbolicLink
            { targets.append(target) }
        }
        return targets
    }

    private static func isPlainDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType
        else { return false }
        return type == .typeDirectory
    }

    /// Compress `sessions/<id>/` into `sessions/<id>.tar.gz` and remove the directory.
    /// A no-op when the directory is already compressed away. Throws without touching the
    /// directory on any failure, so the worst outcome of a bad pass is a stale partial the
    /// next pass reclaims.
    public static func compress(sessionDir dir: URL) throws {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        try compressLocked(sessionDir: dir)
    }

    private static func compressLocked(sessionDir dir: URL) throws {
        let fm = FileManager.default
        let archive = archiveURL(forSessionDir: dir)
        guard fm.fileExists(atPath: dir.path) else {
            // Already packed (a concurrent pass won the race) — done. Neither present is a
            // caller error: the sweep decided on state that no longer holds.
            if fm.fileExists(atPath: archive.path) { return }
            throw ArchiveError.missingDirectory(dir.path)
        }

        let partial = partialURL(forSessionDir: dir)
        try writeValidatedArchive(of: dir, to: partial)

        // A stale archive here means an earlier pass died between rename and directory
        // removal — the directory stayed authoritative, so replace the archive wholesale.
        try? fm.removeItem(at: archive)
        try fm.moveItem(at: partial, to: archive)
        do {
            try fm.removeItem(at: dir)
        } catch {
            // Couldn't clear the directory → it must stay authoritative. Drop the archive so
            // no reader ever prefers it over the (complete) directory, and let the next
            // sweep retry the whole pass.
            try? fm.removeItem(at: archive)
            throw error
        }
    }

    /// Write `dir` (minus ``archiveHomeExclusions``) as a gzip tarball at `partial`, then prove
    /// it listable and restrict it to the owner. Throws — with `partial` removed — on any
    /// failure; never touches `dir`.
    private static func writeValidatedArchive(of dir: URL, to partial: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: partial)
        // The member list is walked here rather than expressed as `--exclude` patterns, whose
        // anchoring and wildcard rules differ between bsdtar (macOS, Windows) and GNU tar.
        // Relative member paths (tar runs in `<parent>`) so the archive re-roots wherever the
        // sessions tree lives — a support-dir move or a test fixture both extract cleanly.
        let parent = dir.deletingLastPathComponent()
        let list = parent.appendingPathComponent(".\(dir.lastPathComponent).members", isDirectory: false)
        defer { try? fm.removeItem(at: list) }
        try archiveMemberList(of: dir).write(to: list)
        do {
            // `--null`/`--no-recursion` precede `-T`: GNU tar applies them positionally.
            try runTar(
                ["--null", "--no-recursion", "-czf", partial.path, "-T", list.path],
                in: parent)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        let size = ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? Int) ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: partial)
            throw ArchiveError.emptyArchive(partial.path)
        }
        // Data-integrity gate: the directory is only removed after this if the just-written
        // archive proves *listable* — a truncated or corrupt gzip stream fails `tar -tzf` here
        // rather than being discovered at restore time, when the directory is long gone.
        do {
            try runTar(["-tzf", partial.path])
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        // The agent home inside can carry credential material (`.nucleic-git-credentials`),
        // so the archive keeps it owner-only like the directory it replaces.
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
    }

    /// The NUL-separated, parent-relative member list for `dir`: every entry except the
    /// excluded agent-home paths. The enumerator does not descend through symlinks (they are
    /// archived as links, exactly as a recursive tar would), and an excluded directory is
    /// skipped whole rather than walked.
    private static func archiveMemberList(of dir: URL) throws -> Data {
        let name = dir.lastPathComponent
        guard let walker = FileManager.default.enumerator(atPath: dir.path) else {
            throw ArchiveError.missingDirectory(dir.path)
        }
        var list = Data(name.utf8)
        list.append(0)
        while let relative = walker.nextObject() as? String {
            if relative == "claude-home" || relative.hasPrefix("claude-home/"),
               isExcludedFromArchive(homeRelativePath: String(relative.dropFirst("claude-home".count + 1)))
            {
                walker.skipDescendants()
                continue
            }
            list.append(contentsOf: Array("\(name)/\(relative)".utf8))
            list.append(0)
        }
        return list
    }

    /// Rewrite an existing archive without its ``archiveHomeExclusions`` — the one-time slim of
    /// archives written before those paths were excluded. Returns whether the archive was
    /// rewritten; `false` (nothing excluded inside, not archived, unreadable) leaves it
    /// untouched, which is what makes repeated passes idempotent.
    ///
    /// The original stays authoritative until the replacement is fully written and validated:
    /// the archive is extracted into a dot-prefixed staging directory beside it (never as
    /// `<id>/`, so no reader can mistake the staging copy for the live session), the filtered
    /// tarball is written to the usual `.partial`, and a single `rename(2)` swaps it in. A
    /// failure at any earlier step leaves the original byte-identical; the staging copy is
    /// always removed. Nothing else in the archive changes — every kept member is re-archived
    /// from an extraction that preserved its bytes, mode and mtime.
    @discardableResult
    public static func slimArchive(sessionDir dir: URL) throws -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        guard containsSlimmableContentUnlocked(sessionDir: dir) else { return false }
        let fm = FileManager.default
        let parent = dir.deletingLastPathComponent()
        let archive = archiveURL(forSessionDir: dir)
        let staging = parent.appendingPathComponent(".\(dir.lastPathComponent).slim", isDirectory: true)
        try? fm.removeItem(at: staging)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
        try runTar(["-xpzf", archive.path, "-C", staging.path])
        let extracted = staging.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
        guard isPlainDirectory(extracted) else { return false }

        let partial = partialURL(forSessionDir: dir)
        try writeValidatedArchive(of: extracted, to: partial)
        // A concurrent unpack is excluded by the lock, but a directory that appeared anyway is
        // authoritative — never replace the archive under it.
        guard isArchived(sessionDir: dir) else {
            try? fm.removeItem(at: partial)
            return false
        }
        #if os(Windows)
        _ = try fm.replaceItemAt(archive, withItemAt: partial)
        #else
        guard rename(partial.path, archive.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: partial)
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: archive.path,
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
            ])
        }
        #endif
        return true
    }

    /// Whether the session is archived with members ``slimArchive(sessionDir:)`` would drop.
    /// An unreadable archive reports `false` — the slim pass skips it rather than failing.
    public static func containsSlimmableContent(sessionDir dir: URL) -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        return containsSlimmableContentUnlocked(sessionDir: dir)
    }

    private static func containsSlimmableContentUnlocked(sessionDir dir: URL) -> Bool {
        guard isArchived(sessionDir: dir),
              let listing = try? tarListing(archiveURL(forSessionDir: dir))
        else { return false }
        let name = dir.lastPathComponent
        return listing.contains { isExcludedArchiveMember($0, sessionName: name) }
    }

    /// Restore `sessions/<id>/` from its archive if — and only if — the directory itself is
    /// gone. Returns whether the directory exists once this returns: `true` means callers can
    /// read the session's files as if compression never happened; `false` means there was
    /// neither a directory nor a restorable archive (the same "transcript gone" state those
    /// callers already tolerate). A failed extraction leaves the archive in place for the
    /// next attempt rather than destroying the only copy.
    @discardableResult
    public static func ensureUnpacked(sessionDir dir: URL) -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        return ensureUnpackedLocked(sessionDir: dir, consumeArchive: true)
    }

    private static func ensureUnpackedLocked(sessionDir dir: URL, consumeArchive: Bool) -> Bool {
        let fm = FileManager.default
        let archive = archiveURL(forSessionDir: dir)
        if fm.fileExists(atPath: dir.path) {
            // Directory wins (see the invariant above): any archive alongside it is a
            // leftover from an interrupted compress and must not shadow newer writes.
            if consumeArchive { try? fm.removeItem(at: archive) }
            return true
        }
        guard fm.fileExists(atPath: archive.path) else { return false }
        do {
            try runTar(["-xzf", archive.path, "-C", dir.deletingLastPathComponent().path])
        } catch {
            return false
        }
        guard fm.fileExists(atPath: dir.path) else { return false }
        if consumeArchive { try? fm.removeItem(at: archive) }
        return true
    }

    // MARK: - tar plumbing

    /// The system tar, resolved once. macOS and every mainstream Linux ship `/usr/bin/tar`
    /// (BusyBox distros `/bin/tar`); Windows 10+ ships `tar.exe` in System32. No PATH search:
    /// this runs against user data, so only well-known absolute locations are trusted.
    nonisolated(unsafe) private static let tarURL: URL? = {
        #if os(Windows)
        let candidates = ["C:\\Windows\\System32\\tar.exe"]
        #else
        let candidates = ["/usr/bin/tar", "/bin/tar"]
        #endif
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }()

    private static func tarListing(_ archive: URL) throws -> [String] {
        guard let tarURL else { throw ArchiveError.tarNotFound }
        let process = Process()
        process.executableURL = tarURL
        process.arguments = ["-tzf", archive.path]
        process.standardInput = FileHandle.nullDevice
        // A shared pipe drains stdout and stderr together before waiting, avoiding either pipe's
        // bounded buffer stalling a large archive listing. Successful tar writes no stderr.
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ArchiveError.tarFailed(
                status: process.terminationStatus,
                stderr: String(data: output, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        }
        return String(decoding: output, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private static func runTar(_ arguments: [String], in directory: URL? = nil) throws {
        guard let tarURL else { throw ArchiveError.tarNotFound }
        let process = Process()
        process.executableURL = tarURL
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        try process.run()
        // Drain stderr *before* waiting so a chatty tar can't deadlock on a full pipe.
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ArchiveError.tarFailed(
                status: process.terminationStatus,
                stderr: String(data: stderrData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        }
    }
}
