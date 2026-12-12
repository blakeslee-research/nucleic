import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6i, part K (`h3-6i-partk-plan.md` section 3; writer K-W0): the app's own file operations in folders an agent can
// write. One question ("is this folder agent-writable?", (a)), a folder opened link-free from `/` and held (b), an
// exclusive no-follow create inside a held folder and a source opened once (c), bounded non-blocking reads of small
// configuration files (d), the pure decisions (e) and every new text (M56-M66).
//
// Every function is synchronous and nonisolated, callable from any thread or actor; none opens a file except where it says
// so; every descriptor is `O_CLOEXEC`. `HeldFolders`, `OpenedSourceFile`, `HeldFolderFiles` and `SmallFileReads` are POSIX
// only (`#if !os(Windows)`): on Windows the callers keep their Foundation code (the app ships on macOS).

// MARK: - The one error type

/// The one error every helper of this file throws.
enum HostFileFailure: Error, Equatable, Sendable {
    /// `ENOENT` for the folder or the name.
    case missing
    /// A link where none may be, a component that is not a folder, a refused walk.
    case notPlain
    /// The name is taken (any kind of entry, a link or FIFO included).
    case exists
    /// The file is a FIFO, device, socket or folder.
    case notRegular
    /// More bytes than the caller's limit.
    case tooLarge
    /// The task was cancelled between chunks.
    case cancelled
    /// Any other errno (`ENOSPC`, `EACCES`, `EIO`, ...).
    case failed(Int32)
}

// MARK: - (a) The one "is this folder agent-writable?" question (D-K7)

/// Part K section 3 (a). Asks the trust snapshot with every spelling of a path, because the snapshot compares bytes
/// (folded) and one folder has several spellings: `/tmp/x` and `/private/tmp/x`, Foundation's (it strips `/private`),
/// `realpath`'s (it keeps it), the link-free walk's. Fails towards "inside". Never opens a file: only `lstat`, `readlink`
/// (inside `HostGitLocationResolver.linkFreePath`) and `realpath`, none of which blocks on a FIFO.
enum AgentWritableFolders {
    /// True when `path`, in ANY of the spellings below, is an agent-writable root or lies below one; true also when a
    /// spelling cannot be made (fails towards "inside"). False only when every spelling was made and none is inside.
    static func contains(_ path: String, trust: HostGitTrustSnapshot = HostGitTrust.current) -> Bool {
        // K1-7 (H3-D198 round 6j; j-dotdot): every spelling below is made of the LEXICAL path, which cuts `a/../b` before
        // any link is followed, while the kernel follows `a` first: `<link>/../x` can land elsewhere than `/x`. A raw
        // path holding a `..` component is therefore asked as "inside" (the cautious answer) without being resolved.
        if HostPathBytes.components(path).contains(where: { HostPathBytes.same($0, "..") }) { return true }
        guard let asked = spellings(of: path, trust: trust) else { return true }
        // Step 6: each check folds both sides already.
        return asked.contains { trust.isInsideAgentWritableRoot($0) }
    }

    /// The spellings `contains` asks, in order; nil when it would answer true without asking (tests, logs).
    static func spellings(of path: String, trust: HostGitTrustSnapshot) -> [String]? {
        // Step 1: lexical by bytes; nil, empty or relative: "inside".
        guard let lexical = HostPathBytes.lexical(path), lexical.utf8.first == HostPathBytes.slash else { return nil }
        // Step 2: the link-free walk; nil (a link or non-folder below a root, a missing component below one, an unreadable
        // link): "inside".
        guard let walked = HostGitLocationResolver.linkFreePath(lexical, trust: trust) else { return nil }
        // Step 3: Foundation's spelling (strips `/private` for an existing path).
        let foundation = GitWorktreeManager.canonical(lexical)
        // Step 4: `realpath` of the deepest existing ancestor, the missing tail appended; it cannot be made: "inside".
        guard let real = realSpelling(of: lexical) else { return nil }
        var result: [String] = []
        var seen = Set<HostPathBytes.PathKey>()
        func add(_ spelling: String) {
            if seen.insert(HostPathBytes.PathKey(spelling)).inserted { result.append(spelling) }
        }
        let base = [lexical, walked, foundation, real]
        for spelling in base { add(spelling) }
        // Step 5: the `/private` twins (k-twins: this loop is the step).
        for spelling in base { if let twin = privateTwin(of: spelling) { add(twin) } }
        return result
    }

    /// The top-level names macOS links into `/private`.
    private static let privateLinked = ["/var", "/tmp", "/etc"]

    /// `/private/var…` without `/private`, or `/var…` with it (the same for `tmp` and `etc`), whole components by bytes;
    /// nil for any other path.
    private static func privateTwin(of spelling: String) -> String? {
        for short in privateLinked {
            let long = "/private" + short
            if HostPathBytes.isInside(spelling, root: long) {
                return short + String(decoding: Array(spelling.utf8).dropFirst(long.utf8.count), as: UTF8.self)
            }
            if HostPathBytes.isInside(spelling, root: short) { return "/private" + spelling }
        }
        return nil
    }

    /// `realpath(3)` of the deepest existing ancestor of `lexical` (found by `lstat`, walking up with
    /// `HostPathBytes.parent`), with the missing tail appended by `/`. Nil when `realpath` fails, when its answer is not
    /// valid UTF-8, or when an `lstat` fails for another reason than a missing entry.
    private static func realSpelling(of lexical: String) -> String? {
        #if os(Windows)
        return GitWorktreeManager.canonical(lexical)
        #else
        var existing = lexical
        var tail: [String] = []
        while true {
            var info = stat()
            if lstat(existing, &info) == 0 { break }
            let code = errno
            guard code == ENOENT || code == ENOTDIR, let parent = HostPathBytes.parent(existing) else { return nil }
            tail.append(HostPathBytes.lastComponent(existing))
            existing = parent
        }
        guard let resolved = realpath(existing, nil) else { return nil }
        defer { free(resolved) }
        guard var result = HostWriteCalls.string(fromCString: resolved) else { return nil }
        for part in tail.reversed() {
            result = HostPathBytes.same(result, "/") ? "/" + part : result + "/" + part
        }
        return result
        #endif
    }
}

#if !os(Windows)

// MARK: - (b) A folder opened link-free from `/`, held

/// Part K section 3 (b): `WorktreeFolders.open` with typed errors. The check and the use are one walk: `linkFreePath`
/// follows links only above every agent-writable root (the rule the scratch mounts apply), and
/// `HostGitHeldDirectory.open(walking:)` opens every component `O_NOFOLLOW` from `/`; a swap after the walk cannot move
/// the held descriptor.
enum HeldFolders {
    /// Opens the existing folder `folder` (absolute), or makes its missing tail when `creatingMode` is given.
    /// Throws HostFileFailure only: `.notPlain`, `.missing` (only when `creatingMode == nil`), `.failed(errno)`.
    static func open(
        _ folder: String, creatingMode: Int? = nil, trust: HostGitTrustSnapshot = HostGitTrust.current
    ) throws -> HostGitHeldDirectory {
        guard let lexical = HostPathBytes.lexical(folder), lexical.utf8.first == HostPathBytes.slash else {
            throw HostFileFailure.notPlain
        }
        var existing = lexical
        var missing: [String] = []
        while !entryExists(existing) {
            guard let parent = HostPathBytes.parent(existing) else { throw HostFileFailure.notPlain }
            missing.append(HostPathBytes.lastComponent(existing))
            existing = parent
        }
        guard let walked = HostGitLocationResolver.linkFreePath(existing, trust: trust),
              let full = HostPathBytes.lexical(([walked] + missing.reversed()).joined(separator: "/"))
        else { throw HostFileFailure.notPlain }
        if !missing.isEmpty && creatingMode == nil { throw HostFileFailure.missing }
        do {
            return try HostGitHeldDirectory.open(walking: full, creatingMode: creatingMode)
        } catch let failure as SessionFileOpen.Failure {
            switch failure.code {
            case ENOENT: throw HostFileFailure.missing
            case ELOOP, ENOTDIR, EINVAL, ESTALE: throw HostFileFailure.notPlain
            default: throw HostFileFailure.failed(failure.code)
            }
        } catch let failure as HostFileFailure {
            throw failure
        } catch {
            throw HostFileFailure.failed(EIO)
        }
    }

    /// The real folder `name` inside `folder`, made (`mkdirat`, `mode`) when missing; a link, file or FIFO at `name`:
    /// `.notPlain`. Throws HostFileFailure only.
    static func openOrMakeChild(named name: String, in folder: HostGitHeldDirectory, mode: Int = 0o755) throws
        -> HostGitHeldDirectory
    {
        guard HostPathBytes.isComponent(name) else { throw HostFileFailure.notPlain }
        let descriptor: Int32
        do {
            descriptor = try HostGitDescriptorFiles.openOrCreateDirectory(named: name, in: folder.descriptor, mode: mode)
        } catch let failure as SessionFileOpen.Failure {
            throw childFailure(failure.code)
        } catch {
            throw HostFileFailure.failed(EIO)
        }
        guard let identity = SessionFileOpen.identity(ofDescriptor: descriptor) else {
            HostGitDescriptorFiles.close(descriptor)
            throw HostFileFailure.failed(EIO)
        }
        return HostGitHeldDirectory(adopting: descriptor, path: join(folder.path, name), identity: identity)
    }

    /// The existing real folder `name` inside `folder` (`openChild`): ENOENT → `.missing`, ELOOP/ENOTDIR → `.notPlain`.
    static func openChild(named name: String, in folder: HostGitHeldDirectory) throws -> HostGitHeldDirectory {
        guard HostPathBytes.isComponent(name) else { throw HostFileFailure.notPlain }
        do {
            return try folder.openChild(named: name)
        } catch let failure as SessionFileOpen.Failure {
            throw childFailure(failure.code)
        } catch {
            throw HostFileFailure.failed(EIO)
        }
    }

    /// The errno of an `openat` of one child folder, as a HostFileFailure.
    private static func childFailure(_ code: Int32) -> HostFileFailure {
        switch code {
        case ENOENT: return .missing
        case ELOOP, ENOTDIR, EINVAL: return .notPlain
        default: return .failed(code)
        }
    }

    /// `lstat` finds an entry (of any kind) at `path`, or fails for another reason than a missing entry (the walk then
    /// reports that reason).
    private static func entryExists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.utf8.last == HostPathBytes.slash ? directory + name : directory + "/" + name
    }
}

// MARK: - (c) A source opened once, and an exclusive no-follow create inside a held folder

/// A source file opened ONCE for a copy; owns its descriptor (closed in deinit).
final class OpenedSourceFile: @unchecked Sendable {
    let descriptor: Int32
    /// `st_size` at the fstat; the copy never reads more.
    let byteCount: Int64
    /// `st_mode & 0o777`.
    let mode: UInt32
    let identity: SessionFileOpen.Identity
    /// `F_GETPATH` (Darwin) / `/proc/self/fd` (Linux) / `realpath(path)` fallback / `path`.
    let realPath: String

    private init(
        descriptor: Int32, byteCount: Int64, mode: UInt32, identity: SessionFileOpen.Identity, realPath: String
    ) {
        self.descriptor = descriptor
        self.byteCount = byteCount
        self.mode = mode
        self.identity = identity
        self.realPath = realPath
    }

    /// `stat(path)` FIRST (links followed: the source may be any host file, S2b; it never opens, so it never blocks and
    /// never touches a device), refused unless S_IFREG (K1-3, H3-D200; j-stat-first); then
    /// `open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)`, `fstat` must say S_IFREG with the SAME device and inode
    /// as the `stat` (a swap in between costs a refusal), then O_NONBLOCK is cleared. ENOENT → `.missing`; not regular →
    /// `.notRegular`. The card's path comes from the descriptor; the by-path fallback is accepted only when it names the
    /// same file (K1-4; j-realpath-verify), else `.notPlain`.
    static func open(_ path: String) throws -> OpenedSourceFile {
        guard !path.isEmpty, !HostPathBytes.containsNUL(path) else { throw HostFileFailure.notPlain }
        // K1-3: the type is known before anything is opened.
        var before = stat()
        guard HostWriteCalls.statFollowing(path, &before) == 0 else {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR: throw HostFileFailure.missing
            case ELOOP: throw HostFileFailure.notPlain
            default: throw HostFileFailure.failed(code)
            }
        }
        guard (before.st_mode & S_IFMT) == S_IFREG else { throw HostFileFailure.notRegular }
        #if DEBUG
        OpenedSourceFile.testAfterStat?()
        #endif
        let descriptor = HostWriteCalls.openFollowingNonBlocking(path)
        guard descriptor >= 0 else {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR: throw HostFileFailure.missing
            case ELOOP: throw HostFileFailure.notPlain
            case EISDIR, ENXIO, ENODEV, EOPNOTSUPP: throw HostFileFailure.notRegular
            default: throw HostFileFailure.failed(code)
            }
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            HostGitDescriptorFiles.close(descriptor)
            throw HostFileFailure.failed(code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            HostGitDescriptorFiles.close(descriptor)
            throw HostFileFailure.notRegular
        }
        let identity = SessionFileOpen.Identity(info)
        // K1-3: the file opened is the file `stat` saw (a swap in between costs a refusal, never a read).
        guard SessionFileOpen.Identity(before) == identity else {
            HostGitDescriptorFiles.close(descriptor)
            throw HostFileFailure.notPlain
        }
        HostWriteCalls.clearNonBlocking(descriptor)
        // K1-4: the descriptor's own path; else the by-path answer, only when it names the file that was opened.
        var resolved: String? = nil
        #if DEBUG
        if !OpenedSourceFile.testNoDescriptorPath { resolved = HostWriteCalls.descriptorPath(descriptor) }
        #else
        resolved = HostWriteCalls.descriptorPath(descriptor)
        #endif
        if resolved == nil {
            #if DEBUG
            OpenedSourceFile.testBeforeFallbackRealPath?()
            #endif
            if let fallback = HostWriteCalls.realPath(path) {
                var named = stat()
                // j-realpath-verify: this identity check is the one line of K1-4.
                if HostWriteCalls.statFollowing(fallback, &named) == 0, SessionFileOpen.Identity(named) == identity {
                    resolved = fallback
                }
            }
        }
        guard let realPath = resolved else {
            HostGitDescriptorFiles.close(descriptor)
            throw HostFileFailure.notPlain
        }
        return OpenedSourceFile(
            descriptor: descriptor, byteCount: Int64(info.st_size), mode: UInt32(info.st_mode & 0o777),
            identity: identity, realPath: realPath)
    }

    #if DEBUG
    /// Tests (K1-4): while true, the descriptor's own path is treated as unavailable, so the by-path fallback decides.
    /// Release: compiled out.
    @TaskLocal static var testNoDescriptorPath = false

    /// Tests (K1-4): called after the open and before the by-path fallback runs: what a test swaps here is in place
    /// when the fallback resolves the path. Release: compiled out.
    @TaskLocal static var testBeforeFallbackRealPath: (@Sendable () -> Void)? = nil

    /// Tests (K1-3): called after the `stat` said S_IFREG and before the non-blocking open: what a test swaps here (a FIFO
    /// for the regular file) is what the open meets, which is what `O_NONBLOCK` is for. Release: compiled out.
    @TaskLocal static var testAfterStat: (@Sendable () -> Void)? = nil
    #endif

    deinit {
        HostGitDescriptorFiles.close(descriptor)
    }
}

/// Part K section 3 (c): a NEW regular file inside a held folder, written under an unpredictable temporary name and moved
/// to its name with an exclusive rename, so a link, FIFO, file or folder planted at the name (at any time) is never
/// replaced and never written through. Not atomic against a concurrent writer of the temporary entry inside the held
/// folder: that entry is in the agent's own folder, and whatever it renames there stays there.
enum HeldFolderFiles {
    /// The size of one chunk of a write or a copy; cancellation is checked before each.
    private static let chunkSize = 1 << 20

    /// Round 6j, H3-D198 (K1-2; j-clone): on Darwin a copy from a held source is a CLONE first (`fclonefileat`, flags
    /// `CLONE_NOFOLLOW`, onto the exclusive temporary name), as dev's `FileManager.copyItem` was: no space, no time, holes
    /// kept (measured on APFS). The loop runs only where the clone is refused (`ENOTSUP`, `EXDEV`, `EPERM`, `EINVAL`,
    /// `ENOSYS`) or the source grew after the open. The ONE switch of the decision: `false` always copies by the loop.
    static let clonesFirst = true

    /// Round 6j, H3-D198 (j-holes): the loop (Darwin) copies only the data ranges of the source (`SEEK_DATA`/`SEEK_HOLE`)
    /// and ends with `ftruncate`, so a sparse source stays sparse (measured: a read/write loop expands it). `false`
    /// reads every byte.
    static let skipsHoles = true

    /// `CLONE_NOFOLLOW` of `<sys/clonefile.h>` (0x0001), spelled as its value as `RENAME_EXCL` is. NEVER 0: measured on
    /// macOS 27.2 (facts2 C(2)), `fclonefileat` with flags 0 FOLLOWS a dangling link at the destination name and creates
    /// the file at the link's target (outside the held folder); with `CLONE_NOFOLLOW` it answers `EEXIST` and creates
    /// nothing (j-clone-nofollow: this value).
    private static let cloneNoFollow: UInt32 = 0x0001

    #if canImport(Darwin)
    /// Round 6k, H3-D218 (RJ4-1; measured facts3 B1): the file flags that stop a clone: `UF_IMMUTABLE` (0x2), `UF_APPEND`
    /// (0x4), `UF_NOUNLINK` (0x10), `SF_IMMUTABLE` (0x20000), `SF_APPEND` (0x40000) and `SF_NOUNLINK` (0x100000), spelled
    /// as their values as `RENAME_EXCL` is. A clone CARRIES the source's flags, and on a clone that holds one of them
    /// `fchmod` and `unlinkat` answer `EPERM`: the copy would fail after the user approved it and could leave its
    /// temporary file behind. A source that holds one is copied by the loop (a plain new file, no flag); a clone found
    /// holding one is unlocked by descriptor and discarded; `create`'s clean-up clears them before it unlinks. The ONE
    /// switch of the decision: `cloneTemporary`'s two checks. Darwin only (no clone elsewhere).
    static let cloneRefusingFlags: UInt32 =
        0x0000_0002 | 0x0000_0004 | 0x0000_0010 | 0x0002_0000 | 0x0004_0000 | 0x0010_0000
    #endif

    /// Creates the NEW regular file `name` in `folder` holding `contents`; never replaces, never follows. Throws HostFileFailure.
    static func createExclusive(named name: String, in folder: HostGitHeldDirectory, contents: Data, mode: UInt32 = 0o600) throws {
        _ = try create(named: name, in: folder, mode: mode) { descriptor in
            try contents.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int64 in
                var offset = 0
                repeat {
                    if Task.isCancelled { throw HostFileFailure.cancelled }
                    let end = min(offset + chunkSize, raw.count)
                    try writeAll(descriptor, UnsafeRawBufferPointer(rebasing: raw[offset..<end]))
                    offset = end
                } while offset < raw.count
                return Int64(raw.count)
            }
        }
    }

    /// The same, copying at most `source.byteCount` bytes from `source`; returns the size of the file made. Darwin: a clone
    /// first (`clonesFirst`), then the loop. Throws HostFileFailure.
    @discardableResult
    static func createExclusive(
        named name: String, in folder: HostGitHeldDirectory, copyingFrom source: OpenedSourceFile, mode: UInt32
    ) throws -> Int64 {
        try create(named: name, in: folder, mode: mode, cloning: source) { descriptor in
            try copyLoop(from: source, to: descriptor)
        }
    }

    /// The loop copy: `pread` from the source's own descriptor (never its path, k-once, and never its file offset, so a
    /// second copy from the same source reads the same bytes) and `pwrite` at the same offset. Darwin skips holes
    /// (H3-D198; j-holes); the file ends with `ftruncate` to its size, which is `byteCount` unless the source shrank.
    /// Returns that size.
    private static func copyLoop(from source: OpenedSourceFile, to descriptor: Int32) throws -> Int64 {
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let total = source.byteCount
        var offset: Int64 = 0
        var end = total
        #if canImport(Darwin)
        var holeAware = skipsHoles
        #endif
        while offset < total {
            if Task.isCancelled { throw HostFileFailure.cancelled }    // k-cancel: the per-chunk check
            #if canImport(Darwin)
            var limit = total
            if holeAware {
                // The next data at or after `offset`, and where that run of data ends (EOF counts as a hole).
                let data = lseek(source.descriptor, off_t(offset), SEEK_DATA)
                if data >= 0 {
                    offset = Int64(data)
                    if offset >= total { break }
                    let hole = lseek(source.descriptor, off_t(offset), SEEK_HOLE)
                    if hole > off_t(offset) { limit = min(total, Int64(hole)) }
                } else {
                    let code = errno
                    if code == EINTR { continue }
                    if code == ENXIO {
                        // No data at or after `offset`: the rest is one hole (`ftruncate` makes it), unless the file shrank.
                        var info = stat()
                        if fstat(source.descriptor, &info) == 0, Int64(info.st_size) < total { end = Int64(info.st_size) }
                        break
                    }
                    // `EINVAL`, `ENOTSUP`: no data/hole map here; plain reads from now on.
                    holeAware = false
                }
            }
            #else
            let limit = total
            #endif
            let wanted = Int(min(Int64(chunkSize), limit - offset))
            let count = buffer.withUnsafeMutableBytes { raw in
                pread(source.descriptor, raw.baseAddress, wanted, off_t(offset))
            }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
            // A file that shrank stops early; one that grew is not read past `byteCount`.
            if count == 0 {
                end = offset
                break
            }
            try buffer.withUnsafeBytes { raw in
                try writeAll(descriptor, UnsafeRawBufferPointer(rebasing: raw[0..<count]), at: offset)
            }
            offset += Int64(count)
        }
        // The size of the copy: the holes (and a trailing hole) take their length from here.
        guard ftruncate(descriptor, off_t(end)) == 0 else { throw HostFileFailure.failed(errno) }
        return end
    }

    #if DEBUG
    /// Tests: every write of a create fails with this errno (ENOSPC stands in for a full disk). Release: compiled out.
    @TaskLocal static var testWriteFailure: Int32? = nil

    /// Tests (H3-D198): while true the clone is not tried, so the loop copies. Release: compiled out.
    @TaskLocal static var testClonesDisabled = false

    /// Tests (H3-D198): while set, counts the clones a create made (`peak`). Release: compiled out.
    @TaskLocal static var testClones: HostGitHeldPeak? = nil

    /// Tests (H3-D198): while set, the clone call answers this errno instead of being made. Release: compiled out.
    @TaskLocal static var testCloneFailure: Int32? = nil

    /// Tests (H3-D198): the first temporary name a create tries (later tries are random), so a test can plant an entry at
    /// it. Release: compiled out.
    @TaskLocal static var testFirstTemporaryName: String? = nil

    /// Tests (round 6k, H3-D218): while true neither flag check of the clone runs (the source's before the clone, the
    /// clone's after it), so a locked source is cloned and the clean-up of the locked clone can be proved. Release:
    /// compiled out.
    @TaskLocal static var testCloneIgnoresSourceFlags = false

    /// Tests (round 6l, RK3-1): while true ONLY the source's flag check before the clone is skipped; the clone's own
    /// check after it (the backstop) still runs, so a test can prove the backstop alone (l-lock-backstop). Release:
    /// compiled out.
    @TaskLocal static var testCloneSkipsSourceCheck = false

    /// Tests (H3-D199): while true the exclusive rename answers `ENOTSUP` without running (a volume that has none).
    /// Release: compiled out.
    @TaskLocal static var testExclusiveRenameUnsupported = false
    #endif

    /// `.nucleic-new-<UUID>`; a test may fix the first one.
    private static func temporaryName(attempt: Int) -> String {
        #if DEBUG
        if attempt == 0, let fixed = testFirstTemporaryName { return fixed }
        #endif
        return ".nucleic-new-" + UUID().uuidString
    }

    /// Steps 1-6 of contract (c) around `write`, which fills the temporary file's descriptor and returns the size of the
    /// file it made. With `cloning`, Darwin first tries to make the temporary file as a clone of the source (H3-D198);
    /// every later step is the same for both ways of making it.
    private static func create(
        named name: String, in folder: HostGitHeldDirectory, mode: UInt32, cloning source: OpenedSourceFile? = nil,
        write: (Int32) throws -> Int64
    ) throws -> Int64 {
        // Step 1: one component.
        guard HostPathBytes.isComponent(name) else { throw HostFileFailure.notPlain }
        let permissions = mode_t(mode & 0o777)
        var temporary = ""
        var descriptor: Int32 = -1
        var closed = false
        var installed = false
        defer {
            #if canImport(Darwin)
            // Round 6k, H3-D218 (RJ4-1; k-lock-cleanup: this block): a clone carries the source's file flags (measured, facts3
            // B1), and a locked entry answers `EPERM` to `unlinkat`. So before the temporary entry is removed its
            // immutable, append-only and no-unlink bits are cleared BY DESCRIPTOR (the owner may; nothing needs elevated
            // rights), and a temporary file is never left in the folder. Only a descriptor still open can be asked.
            if !installed && !closed && descriptor >= 0 && !temporary.isEmpty {
                var flagged = stat()
                if fstat(descriptor, &flagged) == 0, flagged.st_flags & cloneRefusingFlags != 0 {
                    _ = fchflags(descriptor, flagged.st_flags & ~cloneRefusingFlags)
                }
            }
            #endif
            if descriptor >= 0 && !closed { HostGitDescriptorFiles.close(descriptor) }
            // Step 6: on any failure after step 2 the temporary entry goes; the name is as it was (k-temp: this line).
            if !temporary.isEmpty && !installed { _ = unlinkat(folder.descriptor, temporary, 0) }
        }
        var tries = 0
        // Step 2a (Darwin, H3-D198): a clone of the held source, made under an exclusive temporary name.
        var cloneSize: Int64? = nil
        #if canImport(Darwin)
        #if DEBUG
        let cloneAllowed = clonesFirst && !testClonesDisabled
        #else
        let cloneAllowed = clonesFirst
        #endif
        if let source, cloneAllowed {
            cloneSize = try cloneTemporary(
                of: source, into: folder, tries: &tries, temporary: &temporary, descriptor: &descriptor)
        }
        #else
        cloneSize = nil
        #endif
        // Step 2b: an unpredictable temporary name, created exclusively without following; a FIFO or link at it only
        // costs a retry.
        if cloneSize == nil {
            while descriptor < 0 {
                guard tries < 3 else { throw HostFileFailure.exists }
                let candidate = temporaryName(attempt: tries)
                let opened = openat(folder.descriptor, candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
                if opened >= 0 {
                    temporary = candidate
                    descriptor = opened
                    break
                }
                let code = errno
                if code == EINTR { continue }
                guard code == EEXIST else {
                    switch code {
                    case ENOENT: throw HostFileFailure.missing
                    case ELOOP, ENOTDIR: throw HostFileFailure.notPlain
                    default: throw HostFileFailure.failed(code)
                    }
                }
                tries += 1
            }
        }
        // Step 3.
        #if DEBUG
        if let injected = testWriteFailure { throw HostFileFailure.failed(injected) }
        #endif
        let written = try cloneSize ?? write(descriptor)
        // Step 4: the umask must not narrow an executable artifact.
        guard fchmod(descriptor, permissions) == 0 else { throw HostFileFailure.failed(errno) }
        guard fsync(descriptor) == 0 else { throw HostFileFailure.failed(errno) }
        closed = true
        HostGitDescriptorFiles.close(descriptor)
        // Step 5.
        try moveIntoPlace(temporary: temporary, as: name, in: folder)
        installed = true
        return written
    }

    #if canImport(Darwin)
    /// H3-D198 (K1-2; j-clone, j-clone-nofollow): makes the temporary entry as a clone of `source`, inside the held folder,
    /// by `fclonefileat(source.descriptor, folder.descriptor, name, CLONE_NOFOLLOW)`. Never flags 0: that follows a
    /// dangling link planted at the name (facts2 C(2)). Per errno of the clone:
    /// - `EEXIST` (the name is taken, a link included, which `CLONE_NOFOLLOW` leaves alone): the next random name, up to 3;
    /// - `ENOTSUP`, `EOPNOTSUPP`, `EXDEV`, `EPERM`, `EINVAL`, `ENOSYS` (this volume or this file cannot clone), and `ENOENT`
    ///   (a source unlinked since the open, or a folder removed: the loop, which reads the held descriptor, decides): returns nil and nothing
    ///   was made, so the loop copies;
    /// - `ELOOP`/`ENOTDIR` → `.notPlain`; any other (`ENOSPC`, `EACCES`, ...) → `.failed(errno)`.
    /// On success the new entry is opened `O_NOFOLLOW`, must be a regular file on the folder's own device, and its size is
    /// returned; `temporary` and `descriptor` are set as soon as each exists, so the caller's clean-up owns them. A clone
    /// larger than `source.byteCount` (the source grew after the open) is removed and nil returned: the loop copies
    /// exactly `byteCount` bytes. The caller continues with `fchmod`, `fsync` and the exclusive rename.
    private static func cloneTemporary(
        of source: OpenedSourceFile, into folder: HostGitHeldDirectory, tries: inout Int, temporary: inout String,
        descriptor: inout Int32
    ) throws -> Int64? {
        // One check before the clone: it has no chunks between which to look (k-cancel for the clone).
        if Task.isCancelled { throw HostFileFailure.cancelled }
        // Round 6k, H3-D218 (RJ4-1; k-lock-noclone: this guard): a source that holds an immutable, append-only or no-unlink
        // flag is not cloned (the clone would carry it); nothing was made, so the loop copies. A source that cannot be
        // asked (`fstat` fails) is not cloned either.
        #if DEBUG
        let cloneChecks = !testCloneIgnoresSourceFlags && !testCloneSkipsSourceCheck
        #else
        let cloneChecks = true
        #endif
        if cloneChecks {
            var sourceInfo = stat()
            guard fstat(source.descriptor, &sourceInfo) == 0, sourceInfo.st_flags & cloneRefusingFlags == 0 else {
                return nil
            }
        }
        var candidate = ""
        while true {
            guard tries < 3 else { throw HostFileFailure.exists }
            candidate = temporaryName(attempt: tries)
            let code: Int32
            #if DEBUG
            if let injected = testCloneFailure {
                code = injected
            } else {
                code = cloneOnce(source, folder, candidate)
            }
            #else
            code = cloneOnce(source, folder, candidate)
            #endif
            switch code {
            case 0: break
            case EINTR: continue
            case EEXIST:
                tries += 1
                continue
            case ENOTSUP, EOPNOTSUPP, EXDEV, EPERM, EINVAL, ENOSYS, ENOENT: return nil
            case ELOOP, ENOTDIR: throw HostFileFailure.notPlain
            default: throw HostFileFailure.failed(code)
            }
            break
        }
        temporary = candidate
        // `O_NONBLOCK`: a FIFO swapped in for the new name by an agent must not block this open.
        var opened: Int32
        repeat {
            opened = openat(folder.descriptor, candidate, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        } while opened < 0 && errno == EINTR
        guard opened >= 0 else {
            let code = errno
            throw code == ELOOP ? HostFileFailure.notPlain : HostFileFailure.failed(code)
        }
        descriptor = opened
        var info = stat()
        guard fstat(opened, &info) == 0 else { throw HostFileFailure.failed(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG, SessionFileOpen.Identity(info).device == folder.identity.device else {
            throw HostFileFailure.notPlain
        }
        // Round 6k, H3-D218 (backstop; l-lock-backstop: this block): a clone that holds a lock flag (the user locked the
        // source between the check above and the clone) is unlocked by descriptor and discarded; the loop copies.
        // Round 6l (RK3-2): only the six lock bits are cleared, the clone's other flags kept, as `create`'s clean-up does:
        // a value that drops a system bit the owner may not clear makes the whole `fchflags` fail (`EPERM`, measured), and
        // the lock would stay. The descriptor is kept until the unlink has succeeded: if it fails, `descriptor` and
        // `temporary` stay set and the copy fails, so `create`'s clean-up can ask the descriptor again, clear, and unlink.
        #if DEBUG
        let lockedClone = info.st_flags & cloneRefusingFlags != 0 && !testCloneIgnoresSourceFlags
        #else
        let lockedClone = info.st_flags & cloneRefusingFlags != 0
        #endif
        if lockedClone {
            _ = fchflags(opened, info.st_flags & ~cloneRefusingFlags)
            if unlinkat(folder.descriptor, candidate, 0) != 0 {
                let code = errno
                guard code == ENOENT else { throw HostFileFailure.failed(code) }
            }
            HostGitDescriptorFiles.close(opened)
            descriptor = -1
            temporary = ""
            return nil
        }
        if Int64(info.st_size) > source.byteCount {
            HostGitDescriptorFiles.close(opened)
            descriptor = -1
            _ = unlinkat(folder.descriptor, candidate, 0)
            temporary = ""
            return nil
        }
        #if DEBUG
        testClones?.note(1)
        #endif
        return Int64(info.st_size)
    }

    /// The one `fclonefileat` call: 0, or its errno. Flags: `cloneNoFollow` and nothing else.
    private static func cloneOnce(_ source: OpenedSourceFile, _ folder: HostGitHeldDirectory, _ name: String) -> Int32 {
        fclonefileat(source.descriptor, folder.descriptor, name, cloneNoFollow) == 0 ? 0 : errno
    }
    #endif

    /// Step 5 (k-excl: the first call; `renameat` would replace a link, FIFO, file or folder planted at `name`): the
    /// exclusive rename of the temporary entry onto `name`.
    ///
    /// Round 6j, H3-D199 (K1-5; j-rename-fallback): a volume that has no exclusive rename (exFAT, FAT, SMB, NFS: Darwin
    /// answers `ENOTSUP` for every free name, measured) falls back to `fstatat(… AT_SYMLINK_NOFOLLOW)`, which must answer
    /// `ENOENT`, and a plain `renameat`. The fallback cannot replace what is there: an entry at `name` (a link and a
    /// FIFO included) ends it with `.exists` before `renameat` runs. Only an entry made between the two calls is replaced,
    /// and only by an agent inside its own folder; `renameat` replaces a link and never writes through it, and a folder
    /// at `name` makes it fail.
    private static func moveIntoPlace(temporary: String, as name: String, in folder: HostGitHeldDirectory) throws {
        do {
            #if DEBUG
            if testExclusiveRenameUnsupported { throw SessionFileOpen.Failure(code: ENOTSUP) }
            #endif
            try HostGitDescriptorFiles.renameExclusive(
                named: temporary, in: folder.descriptor, to: name, in: folder.descriptor)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOTSUP || failure.code == EINVAL {
            var info = stat()
            if fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw HostFileFailure.exists }
            let missing = errno
            guard missing == ENOENT else { throw HostFileFailure.failed(missing) }
            while renameat(folder.descriptor, temporary, folder.descriptor, name) != 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
        } catch let failure as SessionFileOpen.Failure {
            throw failure.code == EEXIST ? HostFileFailure.exists : HostFileFailure.failed(failure.code)
        } catch {
            throw HostFileFailure.failed(EIO)
        }
    }

    /// Writes every byte of `bytes`, retrying `EINTR`; a write error throws `.failed(errno)` (`ENOSPC` included).
    private static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer) throws {
        guard var cursor = bytes.baseAddress else { return }
        var remaining = bytes.count
        while remaining > 0 {
            // The global `write(2)`: this enum has no member named `write` (`create`'s parameter is local to it).
            let written = write(descriptor, cursor, remaining)
            if written < 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
            cursor += written
            remaining -= written
        }
    }

    /// The same at `offset` (`pwrite(2)`; the descriptor's own offset is never used or moved).
    private static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard var cursor = bytes.baseAddress else { return }
        var remaining = bytes.count
        var position = offset
        while remaining > 0 {
            let written = pwrite(descriptor, cursor, remaining, off_t(position))
            if written < 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
            cursor += written
            remaining -= written
            position += Int64(written)
        }
    }
}

// MARK: - (d) Bounded, non-blocking, regular-file-only reads of small configuration files

/// Part K section 3 (d). The non-blocking open returns at once on a FIFO (no writer needed) and the fstat refuses it; a
/// device is refused the same way; the size is checked before reading and again while reading. Limits are the callers'.
enum SmallFileReads {
    #if DEBUG
    /// Tests (K1-3): called in follow mode after the `fstatat` said S_IFREG and before the non-blocking open (see
    /// `OpenedSourceFile.testAfterStat`). Release: compiled out.
    @TaskLocal static var testAfterStat: (@Sendable () -> Void)? = nil
    #endif

    /// `HeldFolders.open(folder)` then the read below. Throws HostFileFailure.
    static func readRegularFile(
        named name: String, inFolder folder: String, limit: Int, finalLinkAllowed: Bool,
        trust: HostGitTrustSnapshot = HostGitTrust.current
    ) throws -> Data {
        let held = try HeldFolders.open(folder, trust: trust)
        return try readRegularFile(named: name, in: held, limit: limit, finalLinkAllowed: finalLinkAllowed)
    }

    /// `finalLinkAllowed == false`: `HostGitDescriptorFiles.readRegularFile(named:in:limit:)` (O_NOFOLLOW).
    /// `finalLinkAllowed == true`: `openat(folder, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)` (a final link is
    /// followed), then the same fstat / limit / read loop. ENOENT → `.missing`; ELOOP → `.notPlain`; EISDIR/EINVAL or a
    /// non-regular fstat → `.notRegular`; EFBIG or more than `limit` → `.tooLarge`.
    static func readRegularFile(
        named name: String, in folder: HostGitHeldDirectory, limit: Int, finalLinkAllowed: Bool
    ) throws -> Data {
        guard HostPathBytes.isComponent(name) else { throw HostFileFailure.notPlain }
        guard finalLinkAllowed else {
            do {
                return try HostGitDescriptorFiles.readRegularFile(named: name, in: folder.descriptor, limit: limit)
            } catch let failure as SessionFileOpen.Failure {
                throw readFailure(failure.code)
            } catch {
                throw HostFileFailure.failed(EIO)
            }
        }
        // K1-3 (H3-D200; j-stat-first): the entry's type is known (`fstatat` follows a final link, never opens) before
        // anything is opened: a device or a FIFO behind the name is never opened.
        var before = stat()
        guard fstatat(folder.descriptor, name, &before, 0) == 0 else { throw readFailure(errno) }
        guard (before.st_mode & S_IFMT) == S_IFREG else { throw HostFileFailure.notRegular }
        #if DEBUG
        SmallFileReads.testAfterStat?()
        #endif
        // k-nonblock: `O_NONBLOCK` in this open is what keeps a FIFO swapped in since the `fstatat` from blocking the reader.
        var descriptor: Int32
        repeat {
            descriptor = openat(folder.descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw readFailure(errno) }
        defer { HostGitDescriptorFiles.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw HostFileFailure.failed(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw HostFileFailure.notRegular }
        // The file opened is the file `fstatat` saw; a swap in between costs a refusal.
        guard SessionFileOpen.Identity(before) == SessionFileOpen.Identity(info) else { throw HostFileFailure.notPlain }
        guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(max(0, limit)) else { throw HostFileFailure.tooLarge }
        HostWriteCalls.clearNonBlocking(descriptor)
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count <= limit {
            let wanted = min(chunk.count, max(0, limit) + 1 - result.count)
            let count = chunk.withUnsafeMutableBytes { raw in read(descriptor, raw.baseAddress, wanted) }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[0..<count])
        }
        guard result.count <= limit else { throw HostFileFailure.tooLarge }
        return result
    }

    /// `fstatat(folder, name, finalLinkAllowed ? 0 : AT_SYMLINK_NOFOLLOW)` says S_IFREG. Never opens, never blocks.
    static func regularFileExists(named name: String, in folder: HostGitHeldDirectory, finalLinkAllowed: Bool) -> Bool {
        guard HostPathBytes.isComponent(name) else { return false }
        var info = stat()
        guard fstatat(folder.descriptor, name, &info, finalLinkAllowed ? 0 : AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The errno of a refused read, as a HostFileFailure.
    private static func readFailure(_ code: Int32) -> HostFileFailure {
        switch code {
        case ENOENT: return .missing
        case ELOOP, ENOTDIR: return .notPlain
        case EISDIR, EINVAL, ENXIO, ENODEV, EOPNOTSUPP: return .notRegular
        case EFBIG: return .tooLarge
        default: return .failed(code)
        }
    }
}

#endif

// MARK: - (d2) The one public bounded reader for the app target

/// Round 6j, H3-D200 (F-1, F-2; j-editor-fifo, j-transfer-fifo): a bounded, non-blocking read of ONE regular file by
/// path, for the in-app editor and the transfer probe (both read a file an agent can name). `stat` first (links
/// followed, never opens): a FIFO, device, socket or folder is refused as not regular WITHOUT being opened, so nothing
/// blocks; then the same descriptor-checked open as `copy_artifact`'s source (identity compared with the `stat`'s), a size
/// check before reading (`byteCount > limit` is refused before one byte is read), and a bounded `pread` loop that stops
/// at `limit + 1` bytes (a file that grew after the check). Throws `HostFileFailure` (internal; callers ask
/// `isNotRegular`, `isTooLarge`).
public enum HostFileReads {
    public static func readRegularFile(atPath path: String, limit: Int) throws -> Data {
        #if os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else { throw HostFileFailure.notRegular }
        guard let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0, limit >= 0, size <= Int64(limit) else {
            throw HostFileFailure.tooLarge
        }
        return try Data(contentsOf: URL(fileURLWithPath: path))
        #else
        let source = try OpenedSourceFile.open(path)
        guard limit >= 0, limit < Int.max, source.byteCount <= Int64(limit) else { throw HostFileFailure.tooLarge }
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count <= limit {
            let wanted = min(chunk.count, limit + 1 - result.count)
            let offset = off_t(result.count)
            let count = chunk.withUnsafeMutableBytes { raw in pread(source.descriptor, raw.baseAddress, wanted, offset) }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw HostFileFailure.failed(code)
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[0..<count])
        }
        guard result.count <= limit else { throw HostFileFailure.tooLarge }
        return result
        #endif
    }

    /// True when `error` (thrown by `readRegularFile`) says the item is a FIFO, device, socket or folder.
    public static func isNotRegular(_ error: Error) -> Bool {
        (error as? HostFileFailure) == HostFileFailure.notRegular
    }

    /// True when `error` (thrown by `readRegularFile`) says the file is larger than the limit.
    public static func isTooLarge(_ error: Error) -> Bool {
        (error as? HostFileFailure) == HostFileFailure.tooLarge
    }
}

// MARK: - (e) The pure decisions (each the ONE place its decision can be switched)

/// D-K2: whether `copy_artifact` shows its approval card.
enum CopyArtifactGate {
    /// D-K2. `runsInSandbox` = the run has a container spec; `hostExecAllowed` = `run.allowHostExec`.
    static func needsCard(autoApprove: Bool, runsInSandbox: Bool, hostExecAllowed: Bool) -> Bool {
        if !autoApprove { return true }
        return runsInSandbox && !hostExecAllowed          // D-K2: the one line to change
    }
}

/// D-K3: whether Build and Run ask before running the folder's own commands.
public enum BuildRunCaution {
    /// D-K3. Nil (no answer) asks.
    public static func needsConfirmation(insideAgentWritableRoot: Bool?) -> Bool { insideAgentWritableRoot ?? true }

    /// `needsConfirmation(insideAgentWritableRoot: AgentWritableFolders.contains(workingDirectory))`; an empty path asks.
    /// Reads `HostGitTrust.current` (global, lock-protected).
    public static func needsConfirmation(workingDirectory: String) -> Bool {
        guard !workingDirectory.isEmpty else { return true }
        return needsConfirmation(
            insideAgentWritableRoot: AgentWritableFolders.contains(workingDirectory, trust: HostGitTrust.current))
    }
}

/// K-8: whether the Obsidian direct-file tier may serve a vault.
enum ObsidianDirectFiles {
    /// K-8: the direct-file tier may serve the vault only when none of `vaultPaths` (its configured and its resolved path)
    /// is inside.
    static func allowed(vaultPaths: [String], trust: HostGitTrustSnapshot = HostGitTrust.current) -> Bool {
        !vaultPaths.contains { AgentWritableFolders.contains($0, trust: trust) }
    }
}

// MARK: - Every new text (part K section 4), verbatim

/// Part K's texts M56-M66 (all "supervisor to confirm"). No git or shell command and no "terminal" for a folder an agent
/// can write; agent-written strings appear only as labelled data, bounded by `boundedData`.
public enum HostWriteTexts {
    /// M56 (D-K3): the Build/Run confirmation's title.
    public static func buildRunWarningTitle(kind: BuildRunCommand.Kind) -> String {
        switch kind {
        case .build: return "Build on your Mac with this folder's own commands?"
        case .run: return "Run on your Mac with this folder's own commands?"
        }
    }

    /// M57 (D-K3): the Build/Run confirmation's message; `commandLabel` is agent-influenced data, bounded to 160. Round 6k
    /// (M57'', W6-5, the owner's choice): "outside any sandbox" (the project may have none).
    public static func buildRunWarningText(commandLabel: String) -> String {
        "Agents can change every file in this folder, including the files Build and Run take their commands from (such as "
            + "Makefile or package.json) and the programs those commands start. Nucleic runs the command on your Mac, "
            + "outside any sandbox, with your rights and with your Managed Git credential if you set one up. Continue only "
            + "if you have looked at what agents changed in this folder."
            + "\n\n"
            + "Command (from the folder's own files): " + boundedData(commandLabel, limit: 160)
    }

    /// M58 (D-K3): the confirming button (the other is SwiftUI's "Cancel" with `role: .cancel`).
    public static func buildRunConfirmLabel(kind: BuildRunCommand.Kind) -> String {
        switch kind {
        case .build: return "Build"
        case .run: return "Run"
        }
    }

    /// M59 (D-K1; to the AGENT as `{"ok":false,"message":…}`).
    static let copyArtifactWorktreeNotPlain: String =
        "This copy was not made: Nucleic could not open this chat's working folder as the folder it set up, so it cannot "
        + "be sure where the file would land. Nothing was copied. Tell the user that copy_artifact refused because of the "
        + "chat's working folder, and do not retry the call."

    /// M60 (D-K2): the card's title; `name` bounded to 80.
    static func copyArtifactCardTitle(name: String) -> String {
        "Copy artifact: " + boundedData(name, limit: 80)
    }

    /// M61 (to the agent).
    static let copyArtifactCancelled: String = "The copy was stopped before it finished; nothing was copied."

    /// M62 (S9; after the store's prefix "Attaching files failed: ").
    static let attachmentFolderNotPlain: String =
        "Nucleic didn't attach the files: in this chat's working folder, `.nucleic` or the `attachments` folder inside it "
        + "is not a plain folder (it may be a link an agent made), so the files could land somewhere else. The message was "
        + "sent without them. Ask the chat's agent to replace it with a plain folder, then attach the files again."

    /// M92 (round 6j, K2-6; after the store's prefix "Attaching files failed: "): the FIRST open of the chat's working
    /// folder failed (a link on the way, or the folder replaced), before any `.nucleic` question could be asked.
    static let attachmentWorktreeNotPlain: String =
        "Nucleic didn't attach the files: this chat's working folder isn't the plain folder Nucleic set up (it may be "
        + "reached through a link), so the files could land somewhere else. The message was sent without them. If an agent "
        + "moved or replaced the chat's folder, ask it to put the folder back, then attach the files again."

    /// M93a (round 6j; moved from ComposerAttachment.swift, words unchanged): after "Could not write the attachment: ".
    static let attachmentWorkingFolderMissing: String = "the working folder is missing"

    /// M93b (round 6j; moved, words unchanged).
    static let attachmentNameTaken: String = "the file name was already taken"

    /// M93c (round 6j; moved, words unchanged).
    static let attachmentNotCreated: String = "the attachment could not be created"

    /// M94 (round 6j, F-1): shown by the editor in place of the content of an item that is not a regular file (a pipe, a
    /// device, a socket): the editor opens none of those.
    public static let editorNotARegularFile: String = "This item isn't a regular file, so the editor doesn't open it."

    /// M63 (S16; a warning; `folder` is the app's own worktree or project path, not agent-chosen).
    static func mcpFileNotPlain(folder: String) -> String {
        "Nucleic didn't read `.mcp.json` in \u{201C}\(folder)\u{201D}: it is not a plain file Nucleic can read safely (it "
            + "may be a link, a pipe or a folder, or larger than 1 MB), so its MCP servers are not offered. If an agent made "
            + "it that way, ask the chat's agent to replace it with a plain file."
    }

    /// M64 (K-8; to the AGENT through `ObsidianError.invalidVaultConfiguration`).
    static let obsidianVaultInsideAgentFolder: String =
        "Nucleic doesn't read or write this vault's files directly: the vault lies inside a folder agents can change, where "
        + "Nucleic can't make sure a file stays inside the vault. Use the vault through the Nucleic Obsidian bridge while "
        + "Obsidian is open, or ask the user to keep the vault outside the folders agents work in."

    /// M65 (D-K2; appended, leading space included, to the host-execution caption in Settings).
    public static let hostExecSettingsCopyNote: String =
        " While it is off, every copy_artifact request from a sandboxed chat (an agent copying one file from your Mac into "
        + "its folder) asks you first, also in Auto."

    /// M66 (D-K2; appended, leading space included, to the project's host-execution caption).
    public static let projectHostExecCopyNote: String =
        " While this is off, every copy_artifact request asks you first, also in Auto."

    /// The bounded data form of an agent-written string: newlines and tabs → one space, every control, format (bidirectional
    /// overrides, zero-width marks), private-use and unassigned code point, a backslash and the curly quotation marks shown
    /// as `\u{XXXX}` (round 6j, H3-D202, T6i-2: `GitRecoveryText.escaped`, the escaping every other agent-written name in the
    /// app's texts already has), at most `limit` code points (a longer string keeps its first `limit - 1` and ends in "…").
    static func boundedData(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        var flat = ""
        flat.reserveCapacity(text.utf8.count)
        for character in text {
            flat.append(character.isNewline || character == "\t" ? " " : character)
        }
        // `escaped` cuts after `limit` code points and then adds "…"; the contract here is `limit` in all, so the cut is asked
        // for at `limit - 1` and only when the whole escaped text does not fit.
        let whole = GitRecoveryText.escaped(flat, limit: Int.max)
        guard whole.unicodeScalars.count > limit else { return whole }
        return GitRecoveryText.escaped(flat, limit: limit - 1)
    }
}

// MARK: - The POSIX calls behind this file

#if !os(Windows)
/// Calls that must not be looked up inside a type with a member of the same name (`OpenedSourceFile.open`).
private enum HostWriteCalls {
    /// `open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)`, `EINTR` retried; links followed. A negative result
    /// leaves its `errno`.
    static func openFollowingNonBlocking(_ path: String) -> Int32 {
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        } while descriptor < 0 && errno == EINTR
        return descriptor
    }

    /// `stat(path)` (links followed; it never opens, so it never blocks), `EINTR` retried: 0, or -1 with its `errno`.
    static func statFollowing(_ path: String, _ info: inout stat) -> Int32 {
        var status: Int32
        repeat {
            status = stat(path, &info)
        } while status != 0 && errno == EINTR
        return status
    }

    /// Clears `O_NONBLOCK` on a descriptor known to be a regular file.
    static func clearNonBlocking(_ descriptor: Int32) {
        let status = fcntl(descriptor, F_GETFL)
        if status >= 0 { _ = fcntl(descriptor, F_SETFL, status & ~O_NONBLOCK) }
    }

    /// The path the kernel holds for `descriptor`: Darwin `F_GETPATH`, Linux `/proc/self/fd/<n>`; nil when neither
    /// answers an absolute, valid UTF-8 path.
    static func descriptorPath(_ descriptor: Int32) -> String? {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let status = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
            guard let base = pointer.baseAddress else { return -1 }
            return fcntl(descriptor, F_GETPATH, UnsafeMutableRawPointer(base))
        }
        guard status != -1 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard bytes.first == HostPathBytes.slash else { return nil }
        return HostPathBytes.validUTF8(bytes)
        #else
        let capacity = 4096
        var buffer = [CChar](repeating: 0, count: capacity + 1)
        let count = buffer.withUnsafeMutableBufferPointer { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return readlink("/proc/self/fd/\(descriptor)", base, capacity)
        }
        guard count > 0, count <= capacity else { return nil }
        let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
        guard bytes.first == HostPathBytes.slash, let text = HostPathBytes.validUTF8(bytes),
              !text.hasSuffix(" (deleted)")
        else { return nil }
        return text
        #endif
    }

    /// `realpath(path)`; nil when it fails or its answer is not valid UTF-8.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return string(fromCString: resolved)
    }

    /// The bytes before the first NUL as a `String` when they are valid UTF-8 (never a U+FFFD substitute).
    static func string(fromCString pointer: UnsafePointer<CChar>) -> String? {
        let count = strlen(pointer)
        let bytes = UnsafeBufferPointer(start: pointer, count: Int(count)).map { UInt8(bitPattern: $0) }
        return HostPathBytes.validUTF8(bytes)
    }
}
#endif
