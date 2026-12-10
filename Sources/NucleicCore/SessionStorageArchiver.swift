import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(Linux)
@_spi(HostSafety) import HydrangeaHostSafety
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
/// NucleicCore) writes a `.partial` temp in a private work directory beside the sessions root
/// (`SessionStorageWorkDirectory`: in the default layout no container the app starts mounts the
/// root's parent, which is not enforced until H2's mount guard; there is no fallback inside the
/// root, so on a root at the top of a volume every archive operation is refused with
/// `ArchiveError.workDirectoryUnavailable`), and the finished
/// archive is renamed from there into the root. Compress and extract are each one
/// storage transaction (`SessionStorageArchiver+Transaction.swift`): the partial is verified
/// member for member against the directory before it is renamed into place, the directory is
/// then *renamed* away (the commit point) rather than deleted in place, and an extraction is
/// staged in that work directory (its listing judged before tar writes anything) and published
/// by rename. Whatever a crash leaves behind is settled by `reconcileLocked` at the next entry
/// point (and, in the work directory, by its start-up sweep), which never discards a copy it has
/// not proven redundant. Readers still rely on: **whenever a directory and an archive both exist, the
/// directory wins** for reads — reconcile decides what happens to the other copy.
///
/// Callers serialize through a per-directory lock, so a compress racing an unpack of the same
/// session converges instead of corrupting (the loser blocks, then observes the winner's end
/// state). *Cross-process* exclusion is out of scope — the `AppStore` only compresses sessions
/// with no live controller, no hydration in flight, and no active transfer, which is what keeps
/// tar from ever running under a live reader (see `sweepCompressibleSessionStorage`).
///
/// **Archive mutations are switched off** (`SessionStorageSettings.archiveMutationsKey`, default
/// off) until the data-loss paths in `docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` (D1-D3) are fixed.
/// ``compress``, ``slimArchive`` and ``pruneHistoricCodexRuntime`` keep their mechanics here, but
/// `AppStore` no longer calls them while the switch is off, and archived chats are read through
/// ``withStagedSession(sessionDir:members:_:)`` / ``restoreForHydration(sessionDir:)``, which
/// extract into a staging directory and never delete or replace the archive.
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
        case missingArchive(String)
        /// A staged extraction did not match the archive's own listing (members or sizes).
        case validationFailed(String)
        /// The member walk could not read every entry, so the member list would be partial.
        case incompleteEnumeration(String)
        /// A socket, FIFO or device node: tar cannot archive it faithfully.
        case unsupportedMember(String)
        /// A member the caller requires (`transcript.jsonl` for a session with events) is absent
        /// from the source, so nothing was written.
        case missingRequiredMember(String)
        /// A written archive does not hold exactly the source's members with the same contents.
        case verificationMismatch(String)
        /// The session is in the quarantine index; automatic maintenance leaves it alone.
        case quarantined(String)
        /// No private work directory can be used beside the sessions root (the root is at the
        /// top of a volume, or a folder cannot be created beside it), so the operation was
        /// refused before anything was staged (``SessionStorageWorkDirectory``).
        case workDirectoryUnavailable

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
            case .missingArchive(let path):
                return "session archive missing: \(path)"
            case .validationFailed(let detail):
                return "staged extraction does not match the archive: \(detail)"
            case .incompleteEnumeration(let detail):
                return "session storage could not be listed completely: \(detail)"
            case .unsupportedMember(let path):
                return "session storage holds an entry tar cannot archive: \(path)"
            case .missingRequiredMember(let member):
                return "session storage is missing \(member); nothing was archived"
            case .verificationMismatch(let detail):
                return "archive verification failed: \(detail)"
            case .quarantined(let id):
                return "session \(id) is quarantined; automatic storage maintenance skips it"
            case .workDirectoryUnavailable:
                return "Chat Storage is at the top of a volume, or in a place where Nucleic cannot "
                    + "create a folder beside it, so archived chats cannot be opened or archived "
                    + "there; moving Chat Storage into a folder on that volume fixes it"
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

    static func lock(for dir: URL) -> NSLock {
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
    /// The original archive remains beside the staged, published extraction until the replacement
    /// archive has been fully written and verified against the pruned directory; it is then
    /// replaced by one `rename(2)` and the directory retired. If anything fails before that, the
    /// directory is retired only once reconcile proves the original archive holds everything it
    /// does (plus nothing but prune paths); otherwise both stay and the directory wins for reads.
    /// Nothing here deletes an archive. Native provider sessions and Nucleic transcript files are
    /// never targets. A quarantined session is skipped.
    @discardableResult
    public static func pruneHistoricCodexRuntime(sessionDir dir: URL) throws -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        let names = TransactionNames(sessionDir: dir)
        guard !isQuarantined(names) else { return false }
        guard containsPrunableCodexRuntimeUnlocked(sessionDir: dir) else { return false }
        let wasArchived = isArchived(sessionDir: dir)
        var required: Set<String> = []
        if wasArchived {
            // The rewrite must keep the canonical transcript whenever the original had one.
            if (try? normalizedListing(names.archive))?.contains(names.id + "/transcript.jsonl") == true {
                required = ["transcript.jsonl"]
            }
            guard ensureUnpackedLocked(sessionDir: dir, consumeArchive: false) else { return false }
        }
        pruneCodexRuntimeLocked(sessionDir: dir)
        guard wasArchived else { return true }

        do {
            try compressLocked(sessionDir: dir, requiredMembers: required, replacingPrunedArchive: true)
        } catch {
            // The retire primitive, only where reconcile shows the archive authoritative: the
            // pruned directory ⊂ the original archive with prune paths as the only difference
            // (`retireDirInsideArchive`), or equal to a replacement that was already published.
            reconcileLocked(names, scope: .full)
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

    /// Compress `sessions/<id>/` into `sessions/<id>.tar.gz` and retire the directory, as one
    /// storage transaction:
    ///   1. reconcile; continue only when the directory is the only copy;
    ///   2. write `.<id>.tar.gz.partial` and verify it completely against the directory
    ///      (``writeValidatedArchive(of:to:expected:requiredMembers:verifyRoot:)``), fsync it and
    ///      the parent;
    ///   3. rename it to `<id>.tar.gz`, fsync the parent;
    ///   4. rename `<id>/` to `.<id>.retired`, fsync the parent — **the commit point**;
    ///   5. rename to `.<id>.deleting` and delete it with the transaction's own walker.
    /// A failure before 4 leaves the directory authoritative and removes only the partial; after
    /// 4 the archive is authoritative and the next reconcile collects the rest. No path deletes
    /// the archive. A no-op when the session is already packed (or reconcile kept both copies);
    /// a quarantined session throws ``ArchiveError/quarantined(_:)``.
    ///
    /// - Parameter requiredMembers: session-relative paths that must exist in the directory
    ///   (`transcript.jsonl` for a session with events); absence throws before anything is written.
    public static func compress(sessionDir dir: URL, requiredMembers: Set<String> = []) throws {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        try compressLocked(sessionDir: dir, requiredMembers: requiredMembers)
    }

    /// `replacingPrunedArchive`: the runtime-prune rewrite, which holds the lock across its
    /// extract → prune → compress and knows the archive beside the directory is the original it
    /// just extracted; step 1 is skipped and step 3 replaces that archive atomically.
    private static func compressLocked(
        sessionDir dir: URL, requiredMembers: Set<String> = [], replacingPrunedArchive: Bool = false
    ) throws {
        let fm = FileManager.default
        let names = TransactionNames(sessionDir: dir)
        guard !isQuarantined(names) else { throw ArchiveError.quarantined(names.id) }
        if replacingPrunedArchive {
            guard fm.fileExists(atPath: dir.path) else { throw ArchiveError.missingDirectory(dir.path) }
        } else {
            switch reconcileLocked(names, scope: .full).state {
            case .directoryOnly: break
            // Already packed (a concurrent pass won the race), or reconcile kept both copies.
            case .archiveOnly, .both: return
            // The sweep decided on state that no longer holds.
            case .neither: throw ArchiveError.missingDirectory(dir.path)
            }
            // Reconcile may just have quarantined a copy it could not prove redundant.
            guard !isQuarantined(names) else { throw ArchiveError.quarantined(names.id) }
        }

        // 2. Write and verify, in a private work-directory operation (the member list, the
        // partial and the verification tree never have a name in the sessions root). On failure
        // they are gone and the directory was never touched; the operation directory is removed
        // on every path.
        let operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: names.root)
        defer { SessionStorageWorkDirectory.endOperation(operation) }
        let partial = names.partial(in: operation)
        try writeValidatedArchive(
            of: dir, to: partial, requiredMembers: requiredMembers,
            verifyRoot: names.verify(in: operation), memberList: names.memberList(in: operation))
        do {
            try syncPath(partial)
            try syncPath(names.root)
            // 3. Publish: rename(2) from the work directory (same volume) replaces whatever entry
            // is at `<id>.tar.gz` without following it; a directory there makes it fail.
            try renameDurably(partial, to: names.archive, replacing: replacingPrunedArchive)
        } catch {
            removeCopy(partial)
            throw error
        }
        try fault(.afterPublishArchive)
        // 4. Commit. A failure here leaves directory + equal archive; reconcile retires it later.
        try renameDurably(dir, to: names.retired)
        try fault(.afterRetireRename)
        // 5. Garbage collection only: the archive is authoritative whatever happens from here.
        do {
            try finishRetireLocked(names)
        } catch {
            NSLog("%@", "Session storage: \(names.id) is packed; removing the retired directory "
                + "failed (\(error)) and is retried by the next reconcile")
        }
    }

    /// Write `dir` (minus ``archiveHomeExclusions``) as a gzip tarball at `partial` and prove it
    /// complete: `tar -tzf` must list exactly the walked members (set equality), and an extraction
    /// into `verifyRoot` must match every member's type, size, SHA-256 and link target. Restricts
    /// the result to the owner. Throws — with `partial`, `verifyRoot` and the member list removed —
    /// on any failure; never touches `dir`.
    ///
    /// - Parameters:
    ///   - expected: when given, the walked source must equal it (the slim rewrite passes the kept
    ///     members of the original).
    ///   - requiredMembers: session-relative paths whose absence in the source throws
    ///     ``ArchiveError/missingRequiredMember(_:)`` before anything is written.
    ///   - memberList: where tar's `-T` list is written (exclusive, no-follow, 0600); like
    ///     `partial` and `verifyRoot`, a name inside a private work-directory operation.
    ///
    /// NOT CLOSED HERE (a stopgap): tar still reads the session's files from the sessions root,
    /// which a container can modify. A child swapped for a link between the member walk and tar
    /// is archived as that link, and a directory swapped mid-walk is walked where it now points;
    /// the verification below catches a difference between the walk and the archive, not a walk
    /// that was itself misled. Closing that needs descriptor-relative walking (the redesign).
    private static func writeValidatedArchive(
        of dir: URL, to partial: URL, expected: MemberManifest? = nil,
        requiredMembers: Set<String> = [], verifyRoot: URL, memberList list: URL
    ) throws {
        let fm = FileManager.default
        let name = dir.lastPathComponent
        let parent = dir.deletingLastPathComponent()
        // The member list is walked here rather than expressed as `--exclude` patterns, whose
        // anchoring and wildcard rules differ between bsdtar (macOS, Windows) and GNU tar.
        // Relative member paths (tar runs in `<parent>`) so the archive re-roots wherever the
        // sessions tree lives — a support-dir move or a test fixture both extract cleanly.
        let manifest = try archiveMemberList(of: dir)
        for member in requiredMembers.sorted() where manifest.members[name + "/" + member] == nil {
            throw ArchiveError.missingRequiredMember(member)
        }
        if let expected, expected != manifest {
            throw ArchiveError.verificationMismatch(
                "the source does not hold the expected members: "
                    + describeDifference(listed: expected.names, found: manifest.names))
        }
        defer { removeCopy(list) }
        do {
            removeCopy(partial)
            removeCopy(list)
            try writeMemberList(manifest.nulList, to: list)
            try fault(.afterMemberWalk)
            // `--null`/`--no-recursion` precede `-T`: GNU tar applies them positionally.
            try runTar(
                ["--null", "--no-recursion", "-czf", partial.path, "-T", list.path],
                in: parent)
            let size = ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? Int) ?? 0
            guard size > 0 else { throw ArchiveError.emptyArchive(partial.path) }
            try fault(.afterPartialWrite)
            // Data-integrity gate: the directory is only retired after this if the just-written
            // archive holds exactly the walked members with the walked contents — a truncated
            // stream, a member tar skipped or one that changed underneath fail here rather than
            // at restore time, when the directory is long gone.
            let extracted = try manifestOfArchive(partial, verifyRoot: verifyRoot, sessionName: name)
            guard extracted == manifest else {
                let differing = manifest.members.keys.filter { extracted.members[$0] != manifest.members[$0] }
                throw ArchiveError.verificationMismatch(
                    "the written archive differs from the source at "
                        + differing.sorted().prefix(5).joined(separator: ", "))
            }
            try fault(.afterVerify)
        } catch {
            removeCopy(partial)
            removeCopy(verifyRoot)
            throw error
        }
        // The agent home inside can carry credential material (`.nucleic-git-credentials`),
        // so the archive keeps it owner-only like the directory it replaces.
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
    }

    /// Write tar's member list as a NEW file: `O_CREAT | O_EXCL | O_NOFOLLOW`, mode 0600, so an
    /// entry already at the name (a link, a FIFO) is never written through or blocked on.
    private static func writeMemberList(_ data: Data, to list: URL) throws {
        #if os(Windows)
        try data.write(to: list, options: .withoutOverwriting)
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(
                list.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY, 0o600)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw posixFailure(errno, list.path) }
        defer { _ = close(descriptor) }
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var cursor = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, cursor, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixFailure(errno, list.path)
                }
                cursor += written
                remaining -= written
            }
        }
        #endif
    }

    /// One session's storage, member by member: the parent-relative names tar uses (`<id>` and
    /// `<id>/<path>`, without `./` or a trailing `/`) mapped to what each holds.
    struct MemberManifest: Sendable, Equatable {
        enum Kind: String, Sendable, Codable {
            case directory, regular, symlink
            /// Sockets, FIFOs, devices. Never part of a manifest (``ArchiveError/unsupportedMember(_:)``).
            case other
        }

        struct Member: Sendable, Equatable, Codable {
            var kind: Kind
            /// Bytes, for regular files; 0 otherwise.
            var size: UInt64 = 0
            /// Lowercase hex SHA-256, for regular files.
            var sha256: String?
            /// For symlinks.
            var linkTarget: String?
        }

        var members: [String: Member] = [:]

        var names: Set<String> { Set(members.keys) }

        /// The NUL-separated `-T` list, sorted so every directory precedes its contents.
        var nulList: Data {
            var data = Data()
            for name in members.keys.sorted() {
                data.append(contentsOf: Array(name.utf8))
                data.append(0)
            }
            return data
        }
    }

    /// The complete manifest of `dir`: every entry except, with `applyingExclusions`, the excluded
    /// agent-home paths (an excluded directory is skipped whole rather than walked). Symlinks are
    /// recorded as links, never followed — exactly as tar archives them. The walk is complete or
    /// it throws: an entry that cannot be listed, stat'ed or read throws
    /// ``ArchiveError/incompleteEnumeration(_:)`` (naming every such entry), and a socket, FIFO or
    /// device throws ``ArchiveError/unsupportedMember(_:)``.
    static func archiveMemberList(of dir: URL, applyingExclusions: Bool = true) throws -> MemberManifest {
        let fm = FileManager.default
        let name = dir.lastPathComponent
        guard memberKind(atPath: dir.path) == .directory else {
            throw ArchiveError.missingDirectory(dir.path)
        }
        var manifest = MemberManifest()
        manifest.members[name] = .init(kind: .directory)
        var unreadable: [String] = []
        var pending: [String] = [""]
        while let relative = pending.popLast() {
            let path = relative.isEmpty ? dir.path : dir.path + "/" + relative
            let children: [String]
            do {
                children = try fm.contentsOfDirectory(atPath: path)
            } catch {
                unreadable.append("\(relative.isEmpty ? "." : relative) (\(error.localizedDescription))")
                continue
            }
            for child in children.sorted() {
                let childRelative = relative.isEmpty ? child : relative + "/" + child
                if applyingExclusions, childRelative.hasPrefix("claude-home/"),
                   isExcludedFromArchive(homeRelativePath: String(childRelative.dropFirst("claude-home/".count)))
                { continue }
                do {
                    try fault(.walkEntry(childRelative))
                    let member = try memberAttributes(atPath: path + "/" + child, relative: childRelative)
                    manifest.members[name + "/" + childRelative] = member
                    if member.kind == .directory { pending.append(childRelative) }
                } catch let error as ArchiveError {
                    if case .unsupportedMember = error { throw error }
                    unreadable.append("\(childRelative) (\(error.localizedDescription))")
                } catch {
                    unreadable.append("\(childRelative) (\(error.localizedDescription))")
                }
            }
        }
        guard unreadable.isEmpty else {
            throw ArchiveError.incompleteEnumeration(unreadable.prefix(10).joined(separator: ", "))
        }
        return manifest
    }

    private static func memberAttributes(atPath path: String, relative: String) throws -> MemberManifest.Member {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: path)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?:
            return .init(kind: .directory)
        case .typeSymbolicLink?:
            return .init(kind: .symlink, linkTarget: try fm.destinationOfSymbolicLink(atPath: path))
        case .typeRegular?:
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            return .init(kind: .regular, size: size, sha256: try sha256Hex(ofFileAtPath: path))
        default:
            throw ArchiveError.unsupportedMember(relative)
        }
    }

    static func sha256Hex(ofFileAtPath path: String) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: path])
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Rewrite an existing archive without its ``archiveHomeExclusions`` — the one-time slim of
    /// archives written before those paths were excluded. Returns whether the archive was
    /// rewritten; `false` (nothing excluded inside, not archived, unreadable) leaves it
    /// untouched, which is what makes repeated passes idempotent.
    ///
    /// The original stays authoritative until the replacement is fully written and verified:
    /// the kept set is the original's own listing minus its excluded members; the archive is
    /// extracted into `.<id>.slim/` (never as `<id>/`, so no reader can mistake the staging copy
    /// for the live session) and checked against that listing; the extraction must hold exactly
    /// kept + excluded; the filtered tarball is written to the usual `.partial` with the kept
    /// members' manifest as its expectation and verified member for member; the transcript is
    /// required whenever the original had one; and only then does a single `rename(2)` swap it in.
    /// A failure at any step leaves the original byte-identical; the staging copy is always
    /// removed. A quarantined session is skipped.
    ///
    /// - Parameter requiredMembers: session-relative paths that must be in the original (the
    ///   caller passes `transcript.jsonl` for a session with events); a missing one throws.
    @discardableResult
    public static func slimArchive(sessionDir dir: URL, requiredMembers: Set<String> = []) throws -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        let names = TransactionNames(sessionDir: dir)
        reconcileLocked(names, scope: .full)
        guard !isQuarantined(names) else { return false }
        guard containsSlimmableContentUnlocked(sessionDir: dir) else { return false }
        let archive = names.archive
        let original = try normalizedListing(archive)
        let excluded = original.filter { isExcludedArchiveMember($0, sessionName: names.id) }
        let kept = original.subtracting(excluded)
        var required = requiredMembers
        if original.contains(names.id + "/transcript.jsonl") { required.insert("transcript.jsonl") }
        for member in required.sorted() where !original.contains(names.id + "/" + member) {
            throw ArchiveError.missingRequiredMember(member)
        }

        // The partial, the member list and the verification tree live in a private work-directory
        // operation. The slim staging itself stays `.<id>.slim/` in the root in this stopgap
        // (its listing is judged before extraction like every other).
        let operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: names.root)
        defer { SessionStorageWorkDirectory.endOperation(operation) }
        let partial = names.partial(in: operation)
        let extracted = try stageExtraction(
            archive: archive, into: names.slim, sessionName: names.id, members: nil,
            extract: extractToStaging)
        defer { removeCopy(names.slim) }
        let full = try archiveMemberList(of: extracted, applyingExclusions: false)
        guard full.names == kept.union(excluded) else {
            throw ArchiveError.verificationMismatch(
                "the staged extraction does not hold the archive's members: "
                    + describeDifference(listed: kept.union(excluded), found: full.names))
        }
        let keptManifest = MemberManifest(members: full.members.filter { kept.contains($0.key) })

        try writeValidatedArchive(
            of: extracted, to: partial, expected: keptManifest, requiredMembers: required,
            verifyRoot: names.verify(in: operation), memberList: names.memberList(in: operation))
        // A concurrent unpack is excluded by the lock, but a directory that appeared anyway is
        // authoritative — never replace the archive under it.
        guard isArchived(sessionDir: dir) else {
            removeCopy(partial)
            return false
        }
        do {
            try syncPath(partial)
            try renameDurably(partial, to: archive, replacing: true)
        } catch {
            removeCopy(partial)
            throw error
        }
        try fault(.afterPublishArchive)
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
    /// callers already tolerate).
    ///
    /// One storage transaction: reconcile leftovers; extract into `.<id>.unpack/` (never the
    /// canonical parent); validate the staged tree against the archive's listing and fsync it;
    /// publish it by renaming `.<id>.unpack/<id>` to `<id>`; and only then unlink the archive. A
    /// failure before the publish deletes only `.<id>.unpack/`. A directory beside the archive is
    /// preferred and nothing is deleted (reconcile, not a read, decides about the archive); a
    /// quarantined session's archive is never consumed.
    @discardableResult
    public static func ensureUnpacked(sessionDir dir: URL) -> Bool {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        return ensureUnpackedLocked(sessionDir: dir, consumeArchive: true)
    }

    static func ensureUnpackedLocked(
        sessionDir dir: URL, consumeArchive: Bool, extract: StagingExtractor = extractToStaging
    ) -> Bool {
        let fm = FileManager.default
        let names = TransactionNames(sessionDir: dir)
        reconcileLocked(names, scope: .leftovers)
        // Directory wins for reads (see the invariant above).
        if fm.fileExists(atPath: dir.path) { return true }
        guard fm.fileExists(atPath: names.archive.path) else { return false }
        // The staging root is `<op>/unpack/` in a private work-directory operation, removed on
        // every path below; the archive is consumed only after `<op>/unpack/<id>` was renamed to
        // `<id>`, so the staged tree is never the only copy while it is still staged.
        let operation: URL
        do {
            operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: names.root)
        } catch {
            NSLog("%@", "Session storage: extracting \(names.id) failed (\(error)); the archive is kept")
            return false
        }
        defer { SessionStorageWorkDirectory.endOperation(operation) }
        let unpack = names.unpack(in: operation)
        let staged: URL
        do {
            staged = try stageExtraction(
                archive: names.archive, into: unpack, sessionName: names.id, members: nil,
                extract: extract, durable: true)
        } catch {
            NSLog("%@", "Session storage: extracting \(names.id) failed (\(error)); the archive is kept")
            return false
        }
        // Checked again immediately before the publish: rename(2) would replace an empty
        // directory, so never rely on the rename itself to notice one.
        guard !fm.fileExists(atPath: dir.path) else {
            removeCopy(unpack)
            return true
        }
        do {
            // rename(2) from the work directory: a link or file planted at `<id>` makes it fail
            // (ENOTDIR) and is never followed; a non-empty directory makes it fail (ENOTEMPTY).
            try renameDurably(staged, to: dir)
            try fault(.afterPublishDir)
        } catch {
            if !fm.fileExists(atPath: dir.path) { removeCopy(unpack) }
            return fm.fileExists(atPath: dir.path)
        }
        removeCopy(unpack)
        guard consumeArchive, !isQuarantined(names) else { return true }
        do {
            try fault(.beforeConsumeArchive)
            try fm.removeItem(at: names.archive)
            try syncPath(names.root)
        } catch {
            // Both copies remain and are equal; the next full reconcile settles them.
            NSLog("%@", "Session storage: \(names.id) is unpacked; consuming its archive failed (\(error))")
        }
        return true
    }

    // MARK: - Archive-preserving reads

    /// A session extracted into a private staging directory. `sessionDir` is the extracted
    /// `<id>/` (for a partial extraction, only the requested members exist inside it); the archive
    /// it came from is untouched.
    struct StagedSession {
        let sessionDir: URL
        let stagingRoot: URL
        /// The private work-directory operation holding `stagingRoot`; the caller ends it
        /// (``SessionStorageWorkDirectory/endOperation(_:)``) on every path.
        let operation: URL
    }

    /// The seam tests use to make the tar step fail or stop partway. `members` is empty for a
    /// full extraction, else archive member paths (`<id>/transcript.jsonl`).
    typealias StagingExtractor = (_ archive: URL, _ stagingRoot: URL, _ members: [String]) throws -> Void

    /// Run `body` against a validated, throwaway extraction of an archived session, leaving the
    /// archive byte-identical. This is the read path while archive mutations are disabled
    /// (``SessionStorageSettings``): nothing the archive or the canonical session directory holds
    /// is deleted, replaced or written, so a crash, a kill or a failed tar at any point leaves the
    /// archive exactly as it was and at worst a dot-prefixed staging directory beside it that the
    /// next read of the same session reclaims.
    ///
    /// The extraction goes into `.<id>.read/` inside a work-directory operation beside the
    /// sessions root (``SessionStorageWorkDirectory``; never the canonical parent), is checked
    /// against the archive's own listing before `body` sees it — every listed member present with
    /// the listed type and, for regular files, the listed size, and (for a full extraction) no
    /// more and no fewer entries than listed — and is removed when `body` returns. The per-session
    /// lock is held throughout, so a read cannot race the compress/slim/restore of the same
    /// session; `body` must not call back into this type for that session.
    ///
    /// - Parameter members: session-relative paths (`"transcript.jsonl"`) to extract instead of the
    ///   whole archive; the agent home can be gigabytes and a mesh read wants one file. Each
    ///   requested member (and, for a directory, everything under it) is validated the same way.
    /// - Throws: ``ArchiveError`` when there is no archive, tar fails, or validation fails.
    public static func withStagedSession<R>(
        sessionDir dir: URL, members: [String]? = nil, _ body: (URL) throws -> R
    ) throws -> R {
        try withStagedSession(sessionDir: dir, members: members, extract: extractToStaging, body)
    }

    static func withStagedSession<R>(
        sessionDir dir: URL, members: [String]? = nil, extract: StagingExtractor,
        _ body: (URL) throws -> R
    ) throws -> R {
        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        reconcileLocked(TransactionNames(sessionDir: dir), scope: .leftovers)
        let staged = try stageLocked(
            sessionDir: dir, label: "read", members: members, extract: extract)
        defer { SessionStorageWorkDirectory.endOperation(staged.operation) }
        return try body(staged.sessionDir)
    }

    /// Hydration's restore. With archive mutations **on** this is exactly ``ensureUnpacked(sessionDir:)``
    /// (extract into the canonical parent, delete the archive). With them **off** it extracts into
    /// `.<id>.restore/` in a work-directory operation (beside the sessions root), judges
    /// the listing before and validates the tree after, and renames the finished `<id>/`
    /// into place — the archive stays, so the directory and the archive both exist afterwards, and
    /// the directory wins as always. A directory that already exists is preferred and never
    /// replaced or deleted, whatever it holds, and the archive beside it is left alone; a
    /// directory that appears while the extraction runs is treated the same way and logged as an
    /// ambiguity. Returns whether the directory exists afterwards.
    @discardableResult
    public static func restoreForHydration(sessionDir dir: URL) -> Bool {
        restoreForHydrationReporting(sessionDir: dir) == .present
    }

    @discardableResult
    static func restoreForHydration(
        sessionDir dir: URL, mutationsEnabled: Bool, extract: StagingExtractor = extractToStaging
    ) -> Bool {
        restoreForHydrationReporting(
            sessionDir: dir, mutationsEnabled: mutationsEnabled, extract: extract) == .present
    }

    /// What ``restoreForHydrationReporting(sessionDir:)`` left.
    enum HydrationRestore: Sendable, Equatable {
        /// The directory exists (it was there, or it was restored).
        case present
        /// No directory and nothing that was restorable: no archive, or a read-only data root,
        /// where a restore is never attempted (an archived chat is read from a staged copy).
        case absent
        /// An archive exists but the directory could not be restored from it; it is kept as it
        /// was. `reason` is a sentence for the user (it names no path and no chat content).
        case failed(reason: String)
    }

    /// The user-facing reason of a failed restore whose error says nothing more useful.
    static let restoreFailedReason =
        "This chat's archive could not be opened, so its history cannot be shown; the archive "
        + "is kept as it is"

    /// ``restoreForHydration(sessionDir:)``, reporting why the directory is absent afterwards.
    static func restoreForHydrationReporting(sessionDir dir: URL) -> HydrationRestore {
        restoreForHydrationReporting(
            sessionDir: dir, mutationsEnabled: SessionStorageSettings.archiveMutationsEnabled(),
            extract: extractToStaging)
    }

    static func restoreForHydrationReporting(
        sessionDir dir: URL, mutationsEnabled: Bool, extract: StagingExtractor = extractToStaging
    ) -> HydrationRestore {
        let fm = FileManager.default
        let archive = archiveURL(forSessionDir: dir)
        guard !DataRootFormatVersion.verdict(forSessionDirectory: dir).isReadOnly else {
            return fm.fileExists(atPath: dir.path) ? .present : .absent
        }
        if mutationsEnabled {
            if ensureUnpacked(sessionDir: dir) { return .present }
            guard fm.fileExists(atPath: archive.path) else { return .absent }
            // `ensureUnpacked` logs its error and answers only false; the one cause worth telling
            // the user is a root that cannot be archived at all, which a fresh operation shows.
            return .failed(reason: workDirectoryRefusal(sessionsRoot: dir.deletingLastPathComponent())
                ?? restoreFailedReason)
        }

        let lock = lock(for: dir)
        lock.lock()
        defer { lock.unlock() }

        reconcileLocked(TransactionNames(sessionDir: dir), scope: .leftovers)
        if fm.fileExists(atPath: dir.path) { return .present }
        guard fm.fileExists(atPath: archive.path) else { return .absent }
        let staged: StagedSession
        do {
            staged = try stageLocked(sessionDir: dir, label: "restore", members: nil, extract: extract)
        } catch ArchiveError.workDirectoryUnavailable {
            guard fm.fileExists(atPath: archive.path) else { return .absent }
            return .failed(
                reason: ArchiveError.workDirectoryUnavailable.errorDescription ?? restoreFailedReason)
        } catch {
            guard fm.fileExists(atPath: archive.path) else { return .absent }
            return .failed(reason: restoreFailedReason)
        }
        defer { SessionStorageWorkDirectory.endOperation(staged.operation) }
        // Checked again, under the lock, immediately before the move: rename(2) would replace an
        // empty directory, so never rely on the move itself to notice one.
        if fm.fileExists(atPath: dir.path) {
            NSLog("%@", "Session storage: \(dir.lastPathComponent) appeared during a staged "
                + "restore; keeping the directory and leaving the archive in place")
            return .present
        }
        do {
            // rename(2) from the work directory (placed on the root's volume, see
            // `SessionStorageWorkDirectory.placement`): the entry at
            // `<id>` is replaced, never followed. A link or file planted there makes it fail
            // (ENOTDIR), a non-empty directory too (ENOTEMPTY); an empty directory that appeared
            // after the check above is replaced, exactly as the transactional unpack does.
            try renameDurably(staged.sessionDir, to: dir)
        } catch {
            return fm.fileExists(atPath: dir.path) ? .present : .failed(reason: restoreFailedReason)
        }
        return .present
    }

    /// The explanation of ``ArchiveError/workDirectoryUnavailable`` when `root` has no usable
    /// work directory now (one operation is begun and ended to find out), else nil.
    private static func workDirectoryRefusal(sessionsRoot root: URL) -> String? {
        do {
            let operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: root)
            SessionStorageWorkDirectory.endOperation(operation)
            return nil
        } catch ArchiveError.workDirectoryUnavailable {
            return ArchiveError.workDirectoryUnavailable.errorDescription
        } catch {
            return nil
        }
    }

    /// Extract (all of, or `members` of) the archive into a fresh `.<id>.<label>/` inside a new
    /// private work-directory operation and prove the result against the archive's listing. On
    /// any failure the operation (staging included) is removed and the error thrown; the archive
    /// and the canonical directory are never touched. On success the caller ends
    /// `StagedSession.operation`.
    private static func stageLocked(
        sessionDir dir: URL, label: String, members: [String]?, extract: StagingExtractor
    ) throws -> StagedSession {
        let archive = archiveURL(forSessionDir: dir)
        guard FileManager.default.fileExists(atPath: archive.path) else {
            throw ArchiveError.missingArchive(archive.path)
        }
        let names = TransactionNames(sessionDir: dir)
        let operation = try SessionStorageWorkDirectory.beginOperation(sessionsRoot: names.root)
        let stagingRoot = names.staging(label, in: operation)
        do {
            let sessionDir = try stageExtraction(
                archive: archive, into: stagingRoot, sessionName: names.id, members: members,
                extract: extract)
            return StagedSession(sessionDir: sessionDir, stagingRoot: stagingRoot, operation: operation)
        } catch {
            SessionStorageWorkDirectory.endOperation(operation)
            throw error
        }
    }

    /// The one staged-extraction primitive: the staged reads and restores (`<op>/.<id>.read/`,
    /// `<op>/.<id>.restore/`), the transactional unpack (`<op>/unpack/`) and the slim rewrite
    /// (`.<id>.slim/`, still in the sessions root in this stopgap) all extract through here.
    /// Creates `stagingRoot` fresh (owner-only), then hands the archive to
    /// ``extractJudgedArchive(_:into:sessionName:members:extract:)`` — opened once, its listing
    /// judged BEFORE anything is extracted, extracted from the same descriptor — and validates
    /// the result against that listing a second time (every listed member present with the
    /// listed type and size; for a full extraction, nothing more). `durable` fsyncs the staged
    /// tree before returning (for a tree about to be published). Returns the staged `<id>/`. On
    /// any failure `stagingRoot` is removed and the error thrown; the archive is never touched.
    static func stageExtraction(
        archive: URL, into stagingRoot: URL, sessionName name: String, members: [String]?,
        extract: StagingExtractor, durable: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        // A previous attempt that died leaves at most this one directory, which only ever held a
        // copy of an archive that is still here: reclaiming it removes no data.
        removeCopy(stagingRoot)
        do {
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingRoot.path)
            let wanted = members.map { $0.map { name + "/" + $0 } }
            // `extractJudgedArchive` takes an optional closure, which is implicitly escaping.
            let judged = try withoutActuallyEscaping(extract) { escapable in
                try extractJudgedArchive(
                    archive, into: stagingRoot, sessionName: name, members: wanted ?? [],
                    extract: escapable)
            }
            try fault(.afterStageExtract)
            // The second check: the extracted tree against the listing judged before extraction.
            try validateExtraction(
                stagingRoot: stagingRoot, listing: judged.listing, sizes: judged.sizes,
                members: wanted)
            if durable { try syncTree(stagingRoot) }
            try fault(.afterStagedValidate)
        } catch {
            removeCopy(stagingRoot)
            throw error
        }
        return stagingRoot.appendingPathComponent(name, isDirectory: true)
    }

    /// The production extractor: tar reads the archive ``extractJudgedArchive(_:into:sessionName:members:extract:)``
    /// opened and judged, from standard input (`-f -`), never from the path again. Called
    /// outside that function (no judged descriptor for `archive`), it refuses.
    static func extractToStaging(archive: URL, stagingRoot: URL, members: [String]) throws {
        guard let opened = judgedArchive, opened.url.path == archive.path else {
            throw ArchiveError.validationFailed("the archive was not checked before extraction")
        }
        try runTar(
            extractionArguments(operand: opened.operand, stagingRoot: stagingRoot, members: members),
            input: opened
        ) { pid in
            try fault(.tarStarted(pid: pid))
        }
    }

    /// tar's arguments for extracting an archive (`operand`) into `stagingRoot`. The archive may
    /// have been written by an agent, so on macOS only the permission bits come back (`-p`:
    /// executable bits matter), and the flags AFTER it switch off what `-p` also restores on
    /// bsdtar: ACLs, extended attributes, file flags (`uchg` would make the staged tree
    /// impossible to remove) and Apple metadata. The order matters: bsdtar applies its options
    /// in sequence, so a `-p` after them turns them all back on (checked on macOS's bsdtar 3.5.3,
    /// libarchive 3.7.4). Elsewhere the arguments are unchanged: GNU tar restores no extended
    /// attributes, ACLs or SELinux contexts unless asked, and Windows keeps what it had.
    /// Archive CREATION is unchanged.
    static func extractionArguments(operand: String, stagingRoot: URL, members: [String]) -> [String] {
        #if canImport(Darwin)
        return [
            "-x", "-p", "--no-same-owner", "--no-acls", "--no-xattrs", "--no-fflags",
            "--no-mac-metadata", "-z", "-f", operand, "-C", stagingRoot.path,
        ] + members
        #else
        return ["-xpzf", operand, "-C", stagingRoot.path] + members
        #endif
    }

    // MARK: - Judging an archive before extraction

    /// The archive the current task's ``extractJudgedArchive(_:into:sessionName:members:extract:)``
    /// opened and judged, for the ``StagingExtractor`` it calls (``extractToStaging(archive:stagingRoot:members:)``
    /// reads from it).
    @TaskLocal static var judgedArchive: OpenedArchive?

    /// What a judged extraction read: the plain listing (as `tar -t` prints it) and the per-member
    /// sizes from the detailed listing, in the same order.
    struct JudgedListing {
        let listing: [String]
        let sizes: [Int?]
    }

    /// THE place a (possibly hostile) archive is judged before anything of it is extracted. Every
    /// extraction of archive content in the archiver goes through here: the staged reads and
    /// restores, the transactional unpack and the slim staging (``stageExtraction(archive:into:sessionName:members:extract:durable:)``)
    /// and the verification extraction (``manifestOfArchive(_:verifyRoot:sessionName:)``).
    ///
    /// 1. The archive is opened ONCE by the host (``OpenedArchive``: `O_RDONLY | O_NOFOLLOW |
    ///    O_NONBLOCK | O_CLOEXEC`, then `fstat` of that descriptor must say regular file): a link,
    ///    FIFO or directory at the archive's name refuses, without blocking.
    /// 2. tar lists it twice (`-tzf -`, `-tvzf -`), reading that descriptor from standard input
    ///    (rewound before each run), and ``judgeListing(_:details:sessionName:)`` decides; a
    ///    violation refuses with ``ArchiveError/validationFailed(_:)``, a fixed reason and one log
    ///    line naming the session's short id, BEFORE any extraction.
    /// 3. tar extracts from the same descriptor into `stagingRoot` (`extract` nil: directly;
    ///    otherwise through the seam, with the descriptor in ``judgedArchive``).
    /// 4. `fstat` again: an archive whose size, inode, mtime or ctime changed while it was read
    ///    refuses, and the caller removes what was extracted.
    ///
    /// What actually confines the extraction is tar's own behaviour: without `-P` both tars
    /// refuse absolute names and `..` components and will not write through a link they
    /// extracted. The judge is a second line and can be bypassed: the archive's name is in the
    /// sessions root, so its bytes can be rewritten in place between the listing runs and the
    /// extraction run (the check in step 4 comes only AFTER extraction, and same-size rewrites
    /// within one timestamp tick are invisible to it), and the verbose listing's text can be
    /// imitated by an owner or group name in a header. Nothing caps the total extracted size,
    /// the member count or tar's run time.
    ///
    /// The caller creates `stagingRoot` (private) and removes it on failure.
    @discardableResult
    static func extractJudgedArchive(
        _ archive: URL, into stagingRoot: URL, sessionName: String, members: [String],
        extract: StagingExtractor?
    ) throws -> JudgedListing {
        let opened: OpenedArchive
        do {
            opened = try OpenedArchive(archive)
        } catch ArchiveError.validationFailed(let reason) {
            logArchiveRefusal(sessionName: sessionName, reason: reason)
            throw ArchiveError.validationFailed(reason)
        }
        let listing = try tarListing(opened)
        let details = try tarDetails(opened)
        do {
            try judgeListing(listing, details: details, sessionName: sessionName)
        } catch ArchiveError.validationFailed(let reason) {
            logArchiveRefusal(sessionName: sessionName, reason: reason)
            throw ArchiveError.validationFailed(reason)
        }
        if let extract {
            try $judgedArchive.withValue(opened) {
                try extract(archive, stagingRoot, members)
            }
        } else {
            try runTar(
                extractionArguments(operand: opened.operand, stagingRoot: stagingRoot, members: members),
                input: opened)
        }
        guard opened.isUnchanged() else {
            let reason = "the archive changed while it was read"
            logArchiveRefusal(sessionName: sessionName, reason: reason)
            throw ArchiveError.validationFailed(reason)
        }
        return JudgedListing(listing: listing, sizes: sizes(fromDetails: details))
    }

    /// Judge an archive's listing before extraction. `listing` is `tar -t` output, `details` the
    /// `tar -tv` output for the same archive (line for line). Every member must be
    ///   - named under `<sessionName>/` (or be `<sessionName>/` itself), after at most one leading
    ///     `./` and one trailing `/` (what tar prints for a directory); never absolute, and with no
    ///     empty, `.` or `..` component (names are checked both as printed and with tar's
    ///     backslash escapes decoded);
    ///   - a regular file, a directory, a symbolic link or a hard link (`-`, `d`, `l`, `h`): no
    ///     device, FIFO or socket, which no archive the archiver writes contains.
    /// Links: a symbolic-link member's TARGET is not restricted (agent homes hold legitimate
    /// links, and the existing post-extraction checks do not restrict them either), but nothing
    /// may be extracted THROUGH one: no member (and no hard-link target) lies beneath a
    /// symbolic-link member, a symbolic-link member is listed once, and no hard link points at
    /// one. A hard link's target must satisfy the same name rules as a member. Throws
    /// ``ArchiveError/validationFailed(_:)`` with a fixed reason (never a member name).
    ///
    /// Limits: this parses tar's text. An owner or group name containing ` link to ` (or spaces,
    /// or a newline) can make a hard link's target, or a size, read wrong; names are compared
    /// exactly, while APFS folds case and Unicode normalisation. tar's own refusal of absolute
    /// names, `..` and writing through links is what holds when this is fooled.
    static func judgeListing(_ listing: [String], details: [String], sessionName: String) throws {
        guard listing.count == details.count else {
            throw ArchiveError.validationFailed("the archive's two listings disagree")
        }
        var symlinks = Set<String>()
        var occurrences: [String: Int] = [:]
        var paths: [String] = []
        var hardLinkTargets: [String] = []
        for (raw, line) in zip(listing, details) {
            let name = try judgedMemberName(raw, sessionName: sessionName)
            occurrences[name, default: 0] += 1
            paths.append(name)
            switch line.first ?? " " {
            case "-", "d":
                break
            case "l":
                symlinks.insert(name)
            case "h":
                guard let range = line.range(of: raw + " link to ") else {
                    throw ArchiveError.validationFailed("a hard-link member is not described by the listing")
                }
                hardLinkTargets.append(
                    try judgedMemberName(String(line[range.upperBound...]), sessionName: sessionName))
            default:
                throw ArchiveError.validationFailed(
                    "the archive holds a member that is not a file, a directory or a link")
            }
        }
        for name in symlinks where (occurrences[name] ?? 0) > 1 {
            throw ArchiveError.validationFailed("a symbolic-link member is listed more than once")
        }
        for target in hardLinkTargets where symlinks.contains(target) {
            throw ArchiveError.validationFailed("a hard link points at a symbolic-link member")
        }
        guard !symlinks.isEmpty else { return }
        for path in paths + hardLinkTargets {
            var ancestor = ""
            for component in path.split(separator: "/").dropLast() {
                ancestor = ancestor.isEmpty ? String(component) : ancestor + "/" + String(component)
                if symlinks.contains(ancestor) {
                    throw ArchiveError.validationFailed("a member lies beneath a symbolic-link member")
                }
            }
        }
    }

    /// One member name (or hard-link target) as `tar -t` printed it, judged by the rules on
    /// ``judgeListing(_:details:sessionName:)``; returns it normalized (no `./`, no trailing `/`).
    private static func judgedMemberName(_ raw: String, sessionName: String) throws -> String {
        let absolute = "an archive member has an absolute name"
        guard !raw.hasPrefix("/") else { throw ArchiveError.validationFailed(absolute) }
        for candidate in Set([raw, unescapeTarName(raw)]) {
            var name = candidate
            guard !name.contains("\0") else {
                throw ArchiveError.validationFailed("an archive member name holds a NUL byte")
            }
            if name.hasPrefix("./") { name.removeFirst(2) }
            guard !name.hasPrefix("/") else { throw ArchiveError.validationFailed(absolute) }
            if name.hasSuffix("/") { name.removeLast() }
            let components = name.split(separator: "/", omittingEmptySubsequences: false)
            guard let first = components.first, String(first) == sessionName else {
                throw ArchiveError.validationFailed("an archive member is outside the session's directory")
            }
            guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw ArchiveError.validationFailed(
                    "an archive member name has an empty, '.' or '..' component")
            }
        }
        var name = unescapeTarName(raw)
        if name.hasPrefix("./") { name.removeFirst(2) }
        if name.hasSuffix("/") { name.removeLast() }
        return name
    }

    private static let refusalLock = NSLock()
    nonisolated(unsafe) private static var loggedArchiveRefusals: Set<String> = []

    /// One line per (session, reason) per process: a refused archive is met again on every read.
    /// Never a member name or a path: the archive may be hostile.
    private static func logArchiveRefusal(sessionName: String, reason: String) {
        refusalLock.lock()
        let fresh = loggedArchiveRefusals.insert(sessionName + "|" + reason).inserted
        refusalLock.unlock()
        guard fresh else { return }
        NSLog("%@", "Session storage: refused the archive of \(sessionName.prefix(8)): \(reason)")
    }

    /// An archive opened once by the host for every tar run of one judged extraction or listing:
    /// `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY` (`O_NONBLOCK` cleared once the
    /// descriptor is known to be a regular file), refused unless `fstat` of the DESCRIPTOR says
    /// regular file (a link at the name fails the open with `ELOOP`, a FIFO opens without
    /// blocking and is refused). tar reads it from
    /// standard input (`-f -`), rewound before each run, so every run reads this one file and
    /// never the path again. Windows (no shared container mounts the sessions root there): the
    /// path, as before.
    final class OpenedArchive: @unchecked Sendable {
        static let notRegularFile = "the archive is not a regular file"

        let url: URL
        #if !os(Windows)
        private let descriptor: Int32
        private let openedFingerprint: [Int64]
        #endif

        init(_ url: URL) throws {
            self.url = url
            #if os(Windows)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ArchiveError.missingArchive(url.path)
            }
            #else
            // O_NOFOLLOW: a link at the name fails (ELOOP) instead of being followed;
            // O_NONBLOCK (and O_NOCTTY): a FIFO or device opens without blocking and is refused
            // below by fstat of this descriptor, never by a look at the name.
            var opened: Int32
            repeat {
                opened = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
            } while opened < 0 && errno == EINTR
            guard opened >= 0 else {
                let code = errno
                if code == ENOENT || code == ENOTDIR { throw ArchiveError.missingArchive(url.path) }
                if code == ELOOP || code == ENXIO || code == EISDIR {
                    throw ArchiveError.validationFailed(OpenedArchive.notRegularFile)
                }
                throw ArchiveError.validationFailed("the archive cannot be opened (errno \(code))")
            }
            var info = stat()
            guard fstat(opened, &info) == 0 else {
                let code = errno
                _ = close(opened)
                throw ArchiveError.validationFailed("the archive cannot be inspected (errno \(code))")
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                _ = close(opened)
                throw ArchiveError.validationFailed(OpenedArchive.notRegularFile)
            }
            // Blocking reads for tar on the regular file.
            let flags = fcntl(opened, F_GETFL)
            if flags >= 0 { _ = fcntl(opened, F_SETFL, flags & ~O_NONBLOCK) }
            descriptor = opened
            openedFingerprint = OpenedArchive.fingerprint(info)
            #endif
        }

        #if !os(Windows)
        deinit { _ = close(descriptor) }

        /// Size, device, inode, mtime and ctime: an in-place rewrite changes the ctime, which a
        /// writer cannot set back. Not an equality proof: a same-size rewrite within one
        /// timestamp tick of the last write before the open is invisible on coarse clocks.
        private static func fingerprint(_ info: stat) -> [Int64] {
            #if canImport(Darwin)
            let modified = info.st_mtimespec, changed = info.st_ctimespec
            #else
            let modified = info.st_mtim, changed = info.st_ctim
            #endif
            return [
                Int64(info.st_size), Int64(truncatingIfNeeded: info.st_dev),
                Int64(truncatingIfNeeded: info.st_ino),
                Int64(modified.tv_sec), Int64(modified.tv_nsec),
                Int64(changed.tv_sec), Int64(changed.tv_nsec),
            ]
        }
        #endif

        /// tar's `-f` operand: `-` (standard input) on POSIX, the path on Windows.
        var operand: String {
            #if os(Windows)
            return url.path
            #else
            return "-"
            #endif
        }

        /// What tar's standard input is set to (nil on Windows: the null device).
        var standardInput: FileHandle? {
            #if os(Windows)
            return nil
            #else
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            #endif
        }

        /// Back to the first byte before a tar run (the descriptor's offset is shared with tar).
        func rewind() throws {
            #if !os(Windows)
            guard lseek(descriptor, 0, SEEK_SET) == 0 else {
                throw SessionStorageArchiver.posixFailure(errno, url.path)
            }
            #endif
        }

        /// Whether the opened file still has the size, inode and times it had when opened.
        func isUnchanged() -> Bool {
            #if os(Windows)
            return true
            #else
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return false }
            return OpenedArchive.fingerprint(info) == openedFingerprint
            #endif
        }
    }

    /// Check the extraction in `stagingRoot` against the archive's listing. `members` (already
    /// prefixed with the session name) narrows the expectation and skips the entry count.
    private static func validateExtraction(
        stagingRoot: URL, listing: [String], sizes: [Int?], members: [String]?
    ) throws {
        guard listing.count == sizes.count else {
            throw ArchiveError.validationFailed(
                "listing has \(listing.count) members but the detailed listing has \(sizes.count)")
        }
        let fm = FileManager.default
        var expected: [(path: String, isDirectory: Bool, size: Int?)] = []
        for (raw, size) in zip(listing, sizes) {
            var path = raw
            if path.hasPrefix("./") { path.removeFirst(2) }
            let isDirectory = path.hasSuffix("/")
            if isDirectory { path.removeLast() }
            guard !path.isEmpty, !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
            else { throw ArchiveError.validationFailed("unsafe member name \(raw)") }
            if let members {
                guard members.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else {
                    continue
                }
            }
            expected.append((path, isDirectory, size))
        }
        if members != nil, expected.isEmpty {
            throw ArchiveError.validationFailed("none of the requested members are in the archive")
        }
        for entry in expected {
            let url = stagingRoot.appendingPathComponent(entry.path)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  let type = attributes[.type] as? FileAttributeType
            else { throw ArchiveError.validationFailed("\(entry.path) was not extracted") }
            if entry.isDirectory, type != .typeDirectory {
                throw ArchiveError.validationFailed("\(entry.path) is not a directory")
            }
            if type == .typeRegular, let size = entry.size {
                let actual = (attributes[.size] as? NSNumber)?.intValue ?? -1
                guard actual == size else {
                    throw ArchiveError.validationFailed(
                        "\(entry.path) is \(actual) bytes, the archive lists \(size)")
                }
            }
        }
        guard members == nil else { return }
        // Full extraction: the tree must hold exactly the listed members (a member listed twice
        // extracts once, so compare against the distinct set).
        var failure: String?
        var found = 0
        guard let walker = fm.enumerator(
            at: stagingRoot, includingPropertiesForKeys: nil, options: [],
            errorHandler: { url, error in
                failure = "\(url.path): \(error.localizedDescription)"
                return false
            })
        else { throw ArchiveError.validationFailed("cannot enumerate the staged tree") }
        while walker.nextObject() != nil { found += 1 }
        if let failure { throw ArchiveError.validationFailed("unreadable staged entry \(failure)") }
        let distinct = Set(expected.map(\.path)).count
        guard found == distinct else {
            throw ArchiveError.validationFailed(
                "staged tree has \(found) entries, the archive lists \(distinct)")
        }
    }

    /// Per-member sizes, in listing order, from the verbose listing (`nil` for anything that is not
    /// a regular file or whose line does not parse). The two tars disagree on the column layout —
    /// GNU: `perms owner/group size date time name`, bsdtar: `perms links owner group size …` — so
    /// the size column is picked by whether the second field looks like `owner/group`. An
    /// unparseable size skips only that member's size comparison; its presence is still checked.
    /// `details` is ``tarDetails(_:)`` output.
    private static func sizes(fromDetails details: [String]) -> [Int?] {
        details.map { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count > 5, fields[0].first == "-" else { return nil }
            let column = fields[1].contains("/") ? 2 : 4
            return Int(fields[column])
        }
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

    /// `tar -t` of the archive at `archive`, opened by the host first (``OpenedArchive``: a link,
    /// FIFO or directory at the name throws instead of being followed or blocking tar).
    private static func tarListing(_ archive: URL) throws -> [String] {
        try tarListing(OpenedArchive(archive))
    }

    private static func tarListing(_ archive: OpenedArchive) throws -> [String] {
        try tarOutput(["-tzf", archive.operand], input: archive)
    }

    /// `tar -tv` of an opened archive, line for line with its `tar -t` listing.
    private static func tarDetails(_ archive: OpenedArchive) throws -> [String] {
        try tarOutput(["-tvzf", archive.operand], input: archive)
    }

    /// The archive's member names as a set, normalized the way ``MemberManifest`` keys are: no
    /// `./` prefix, no trailing `/`, and tar's backslash escapes (`\\`, `\ooo`, `\n`, `\t`)
    /// decoded, so a name with a space, a newline or non-ASCII bytes compares equal to the walked
    /// path. An unsafe name (absolute, `..`) throws. The archive is opened as ``OpenedArchive``.
    static func normalizedListing(_ archive: URL) throws -> Set<String> {
        try normalizedNames(try tarListing(archive))
    }

    /// ``normalizedListing(_:)`` of a listing already read.
    static func normalizedNames(_ listing: [String]) throws -> Set<String> {
        var names = Set<String>()
        for raw in listing {
            var name = unescapeTarName(raw)
            while name.hasPrefix("./") { name.removeFirst(2) }
            while name.hasSuffix("/") { name.removeLast() }
            guard !name.isEmpty, !name.hasPrefix("/"),
                  !name.split(separator: "/", omittingEmptySubsequences: false).contains("..")
            else { throw ArchiveError.verificationMismatch("unsafe member name \(raw)") }
            names.insert(name)
        }
        return names
    }

    private static func unescapeTarName(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        var bytes: [UInt8] = []
        let input = Array(raw.utf8)
        var index = 0
        while index < input.count {
            let byte = input[index]
            guard byte == UInt8(ascii: "\\"), index + 1 < input.count else {
                bytes.append(byte)
                index += 1
                continue
            }
            let next = input[index + 1]
            let octal = input[(index + 1)...].prefix(3)
            if octal.count == 3, octal.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }) {
                bytes.append(octal.reduce(0) { $0 &* 8 &+ ($1 - UInt8(ascii: "0")) })
                index += 4
                continue
            }
            switch next {
            case UInt8(ascii: "\\"): bytes.append(UInt8(ascii: "\\"))
            case UInt8(ascii: "n"): bytes.append(UInt8(ascii: "\n"))
            case UInt8(ascii: "t"): bytes.append(UInt8(ascii: "\t"))
            case UInt8(ascii: "r"): bytes.append(UInt8(ascii: "\r"))
            default:
                bytes.append(byte)
                bytes.append(next)
            }
            index += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// stdout lines of a read-only tar invocation. `input`: the opened archive tar reads as its
    /// standard input (rewound first; the arguments name it `-`), else the null device.
    private static func tarOutput(_ arguments: [String], input: OpenedArchive? = nil) throws -> [String] {
        guard let tarURL = tarExecutableOverride ?? Self.tarURL else { throw ArchiveError.tarNotFound }
        let process = Process()
        process.executableURL = tarURL
        process.arguments = arguments
        // Untranslated messages: the listing judge reads GNU tar's ` link to ` (a gettext
        // string) in `-tv` output. Only LC_MESSAGES changes; an LC_ALL (which would override
        // it) moves to LC_CTYPE so name escaping follows the same character set as before.
        var environment = ProcessInfo.processInfo.environment
        if let all = environment.removeValue(forKey: "LC_ALL"), environment["LC_CTYPE"] == nil {
            environment["LC_CTYPE"] = all
        }
        environment["LC_MESSAGES"] = "C"
        process.environment = environment
        try input?.rewind()
        process.standardInput = input?.standardInput ?? FileHandle.nullDevice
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

    /// `onLaunch` runs with tar's pid once it is running (the extraction fault seam); if it
    /// throws, tar is terminated and the error rethrown. `input`: the opened archive tar reads as
    /// its standard input (rewound first; the arguments name it `-`), else the null device.
    static func runTar(
        _ arguments: [String], in directory: URL? = nil, input: OpenedArchive? = nil,
        onLaunch: ((Int32) throws -> Void)? = nil
    ) throws {
        guard let tarURL = tarExecutableOverride ?? Self.tarURL else { throw ArchiveError.tarNotFound }
        let process = Process()
        process.executableURL = tarURL
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        try input?.rewind()
        process.standardInput = input?.standardInput ?? FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        #if os(Linux)
        // An empty mask for tar, so the `process.terminate()` below reaches it.
        try SpawnSignalMask.withEmptyMaskForSpawn { try process.run() }
        #else
        try process.run()
        #endif
        do {
            try onLaunch?(process.processIdentifier)
        } catch {
            process.terminate()
            _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            throw error
        }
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
