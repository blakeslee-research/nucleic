import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How this package opens a transcript file BY PATH: the one place that decides what a directory
/// entry named `transcript.jsonl` (or an agent's native transcript, or a side file beside either)
/// may be.
///
/// The session directory is writable by code the host does not trust (a shared "control"
/// container mounts the whole sessions root read-write; a per-session container can write its
/// own agent home), so the entry can be replaced by a symbolic link to a file of the user (an
/// append through it would write agent-written JSON lines into, say, a shell start-up file), by
/// a FIFO (an open would block forever) or by a directory. Every open here therefore
///
/// - never follows a link at the file's FINAL name (`O_NOFOLLOW`, plus `O_CLOEXEC`);
/// - never blocks on a special file (`O_NONBLOCK` and `O_NOCTTY` at the open, `O_NONBLOCK` cleared
///   afterwards once the descriptor is known to be a regular file);
/// - decides "is this a regular file" by `fstat` on the DESCRIPTOR it opened, never by a look at
///   the name beforehand (a name check is a race; the descriptor cannot be swapped);
/// - when the entry is a link or anything but a regular file, FAILS: it throws a `CocoaError`
///   (`.fileReadNoSuchFile`/`.fileNoSuchFile` for a missing entry, `.fileRead/WriteNoPermission`
///   for a permission refusal, `.fileRead/WriteUnknown` otherwise) carrying the POSIX errno as its
///   underlying error (`ELOOP` for a link, `EISDIR` for a directory, `EINVAL` for another special
///   file) — the same family of error `FileHandle(forReadingFrom:)` and friends threw for an
///   unopenable file, so every caller's existing handling of "cannot open" applies unchanged.
///   Nothing is read, truncated or written through the entry, and the entry itself is left alone
///   (it is never unlinked: the app decides what to do with a tampered transcript);
/// - creates a file that does not exist with `O_CREAT | O_EXCL | O_NOFOLLOW`: `O_EXCL` makes the
///   call fail with `EEXIST` when the name is ANY existing entry, a dangling link included
///   (POSIX: with `O_CREAT | O_EXCL` a symbolic link at the name is never followed), so a link
///   planted at the name is never created through. `O_NOFOLLOW` is kept alongside as a second
///   guard; the code relies on `O_EXCL` only (what a bare `O_CREAT | O_NOFOLLOW` does with a
///   dangling link is platform detail this file does not depend on).
///
/// What this does NOT cover, said plainly:
///
/// - Only the FINAL name. A swapped intermediate directory (the session directory itself, or any
///   component above it, replaced by a link) is followed; closing that needs descriptor-relative
///   opens (`openat` from a directory descriptor), a later slice.
/// - Hard links. A hard link placed at the name is a regular file and is opened. A container can
///   only create one to a file inside its own mounts (across mounts `link` fails with `EXDEV`), so
///   it reaches nothing it could not already write.
/// - Swaps between two calls that each use a path. Each open here is safe on its own; a caller
///   that opens a name twice, or opens it and later renames or links it by path, can see a
///   different entry the second time. `DurableFileReplace` lists what remains on the restore path.
/// - Callers outside this file that still open a transcript with Foundation by path are not
///   covered until they call these functions.
///
/// Windows: the same surface exists there, because the shared container mounts the sessions root
/// too (the `shared` branch of `SessionController.containerSpec` has no Windows gate). Every
/// function keeps the Foundation behaviour it replaces, which follows links and does not guard
/// against special files, so none of the guards above applies there.
package enum TranscriptFileOpen {
    package enum Access: Sendable {
        /// `O_RDONLY` (what `FileHandle(forReadingFrom:)` opens).
        case read
        /// `O_WRONLY`, no `O_APPEND`: callers position with `seekToEnd()`, as they always did
        /// (what `FileHandle(forWritingTo:)` opens).
        case write
        /// `O_RDWR` (what `FileHandle(forUpdating:)` opens).
        case update
    }

    // MARK: - Open an existing transcript

    /// Open the existing transcript at `url`; the result is a `FileHandle` that owns its
    /// descriptor. Throws when the entry is missing, a link, or not a regular file.
    package static func openExisting(_ url: URL, _ access: Access) throws -> FileHandle {
        #if os(Windows)
        switch access {
        case .read: return try FileHandle(forReadingFrom: url)
        case .write: return try FileHandle(forWritingTo: url)
        case .update: return try FileHandle(forUpdating: url)
        }
        #else
        return try translating(url, access) { () -> FileHandle in
            let descriptor = try openRegularFile(url, access: access, extraFlags: 0, mode: 0)
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        #endif
    }

    // MARK: - Create a transcript

    /// Create the transcript at `url` for writing (empty, mode `0666` under the umask — what
    /// `FileManager.createFile(atPath:contents: nil)` gave). A name that holds nothing is created
    /// with `O_CREAT | O_EXCL`. A name that already holds a REGULAR file keeps the old behaviour
    /// (the file is emptied: callers that mean "create new" over a leftover regular file always
    /// got that), but only after the opened descriptor proved to be a regular file; a link,
    /// directory or other special file at the name makes this throw and is left as it is.
    package static func createTruncated(_ url: URL) throws -> FileHandle {
        #if os(Windows)
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        return try FileHandle(forWritingTo: url)
        #else
        return try translating(url, .write) { () -> FileHandle in
            var last = OpenFailure(code: EIO)
            // The entry can vanish between the failed exclusive create and the plain open (EEXIST,
            // then ENOENT); a few rounds settle that, a hostile swap loop only costs it these.
            for _ in 0..<4 {
                do {
                    let created = try openRegularFile(
                        url, access: .write, extraFlags: O_CREAT | O_EXCL, mode: 0o666)
                    return FileHandle(fileDescriptor: created, closeOnDealloc: true)
                } catch let failure as OpenFailure where failure.code == EEXIST {
                    last = failure
                }
                do {
                    let existing = try openRegularFile(url, access: .write, extraFlags: 0, mode: 0)
                    // Emptied only now: the descriptor is a regular file and no link was followed.
                    if ftruncate(existing, 0) != 0 {
                        let code = errno
                        _ = close(existing)
                        throw OpenFailure(code: code)
                    }
                    return FileHandle(fileDescriptor: existing, closeOnDealloc: true)
                } catch let failure as OpenFailure where failure.code == ENOENT {
                    last = failure
                }
            }
            throw last
        }
        #endif
    }

    // MARK: - Create a side file exclusively

    /// Create a NEW file at `url` for writing, with `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`
    /// and permissions `mode` (under the umask). Unlike ``createTruncated(_:)`` this NEVER falls
    /// back to the existing entry: when the name already holds anything (a regular file, a link —
    /// dangling or not — a FIFO, a directory) it throws (underlying errno `EEXIST`) and leaves the
    /// entry alone. For side files with a predictable name that must not be written through a
    /// planted entry (the torn-tail quarantine).
    package static func createExclusive(_ url: URL, mode: Int) throws -> FileHandle {
        try createExclusive(url, mode: mode, access: .write)
    }

    /// ``createExclusive(_:mode:)`` with the descriptor opened for `access` (the restore stage is
    /// created `.update`, so the same descriptor that wrote it can be read back for the backup
    /// comparison and never has to be reopened by name).
    static func createExclusive(_ url: URL, mode: Int, access: Access) throws -> FileHandle {
        #if os(Windows)
        // Not exclusive (a check, then a create) and `mode` is ignored: the Foundation behaviour.
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil)
        else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path]) }
        switch access {
        case .read: return try FileHandle(forReadingFrom: url)
        case .write: return try FileHandle(forWritingTo: url)
        case .update: return try FileHandle(forUpdating: url)
        }
        #else
        return try translating(url, access) { () -> FileHandle in
            let descriptor = try openRegularFile(
                url, access: access, extraFlags: O_CREAT | O_EXCL, mode: mode_t(mode))
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        #endif
    }

    // MARK: - Read a whole file

    /// The whole contents of a regular file, opened without following a link at its final name
    /// and without blocking on a FIFO. Throws `CocoaError(.fileReadTooLarge)` when the file is
    /// larger than `limit` bytes (checked against the descriptor's size and against the bytes
    /// actually read: at most `limit + 1` bytes are ever read, so a file that grows past the limit
    /// during the read throws, and one that shrinks ends the read cleanly with the bytes that were
    /// there); other failures as ``openExisting(_:_:)`` reports them. An empty file is an empty
    /// `Data`. The bytes are copied into memory, never mapped.
    ///
    /// Windows: a size check by path, then `Data(contentsOf:)` (follows links, no FIFO guard), and
    /// the same limit on the bytes read.
    package static func readContents(of url: URL, limit: Int) throws -> Data {
        let bound = max(0, limit)
        #if os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = (attributes[.size] as? NSNumber)?.uint64Value, size > UInt64(bound) {
            throw tooLarge(url)
        }
        let data = try Data(contentsOf: url)
        guard data.count <= bound else { throw tooLarge(url) }
        return data
        #else
        return try translating(url, .read) { () -> Data in
            let descriptor = try openRegularFile(url, access: .read, extraFlags: 0, mode: 0)
            defer { _ = close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw OpenFailure(code: errno) }
            guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(bound) else {
                throw tooLarge(url)
            }
            let ceiling = bound == Int.max ? Int.max : bound + 1
            let data = try readBytes(descriptor, atMost: ceiling, expected: Int(info.st_size))
            guard data.count <= bound else { throw tooLarge(url) }
            return data
        }
        #endif
    }

    private static func tooLarge(_ url: URL) -> CocoaError {
        CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: url.path])
    }

    // MARK: - Read a window of an open transcript

    /// Up to `count` bytes starting at `offset` of a file already opened by
    /// ``openExisting(_:_:)`` (so a link, a FIFO or a directory was refused at the open). The read
    /// is positioned (`pread`: the handle's offset does not move) and never holds more than
    /// `count` bytes; fewer come back only at end-of-file (a file that shrank), and an `offset`
    /// at or past the end is empty `Data`. Throws a `CocoaError` (`.fileReadUnknown`, the errno as
    /// its underlying error) on a read failure.
    ///
    /// Windows: seeks the handle, then reads.
    package static func readWindow(of handle: FileHandle, at offset: UInt64, atMost count: Int) throws
        -> Data
    {
        guard count > 0 else { return Data() }
        #if os(Windows)
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
        #else
        // No file reaches this size; the bound keeps `offset + count` inside `off_t`.
        guard offset <= UInt64(Int64.max) - UInt64(count) else { return Data() }
        var result = Data()
        result.reserveCapacity(min(count, 1 << 22))
        let chunkSize = 256 * 1024
        var chunk = [UInt8](repeating: 0, count: min(chunkSize, count))
        while result.count < count {
            let wanted = min(chunk.count, count - result.count)
            let position = off_t(offset + UInt64(result.count))
            let got = chunk.withUnsafeMutableBytes { buffer -> Int in
                pread(handle.fileDescriptor, buffer.baseAddress, wanted, position)
            }
            if got < 0 {
                let code = errno
                if code == EINTR { continue }
                throw CocoaError(
                    .fileReadUnknown,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
            }
            if got == 0 { break }
            result.append(contentsOf: chunk[0..<got])
        }
        return result
        #endif
    }

    // MARK: - Map a transcript for reading

    /// How ``mappedContents(of:strategy:)`` obtains the bytes. Production uses `.automatic`;
    /// `.map` and `.read` exist so a test can force each path.
    enum MapStrategy: Sendable {
        /// Map where the volume is local and not removable (Apple platforms), otherwise read.
        case automatic
        /// Always map.
        case map
        /// Always read the bytes into memory with positioned reads.
        case read
    }

    /// The whole file's bytes, read-only, from a descriptor opened by the rules above. An empty
    /// file is an empty `Data`. Throws when the entry is missing, a link, or not a regular file.
    ///
    /// The result must not be assumed to be a mapping or a copy. As
    /// `Data(contentsOf:options: .mappedIfSafe)` did before this file existed, it is MAPPED only
    /// where that is safe, and otherwise READ into memory with positioned reads (at most the
    /// length `fstat` reported; a file that shrinks during the read ends it cleanly):
    ///
    /// - Apple platforms: mapped only when `fstatfs` of the open descriptor says the volume is
    ///   local and not removable (`MNT_LOCAL` set, `MNT_REMOVABLE` clear); a file on a network or
    ///   removable volume is read.
    /// - Every other platform: always read.
    ///
    /// WHAT REMAINS. On a local volume the file is mapped, and a process that shares the file and
    /// cuts it short while it is mapped (the shared container, for a canonical transcript under a
    /// session directory) raises `SIGBUS` in the host process, which kills it. That exposure is
    /// older than this file and is not closed here; for canonical transcripts it ends when the
    /// shared container stops mounting chat directories (the slice called H2).
    package static func mappedContents(of url: URL) throws -> Data {
        try mappedContents(of: url, strategy: .automatic)
    }

    /// ``mappedContents(of:)`` with the map-or-read decision forced by `strategy` (tests).
    static func mappedContents(of url: URL, strategy: MapStrategy) throws -> Data {
        #if os(Windows)
        return try Data(contentsOf: url, options: .mappedIfSafe)
        #else
        return try translating(url, .read) { () -> Data in
            let descriptor = try openRegularFile(url, access: .read, extraFlags: 0, mode: 0)
            defer { _ = close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw OpenFailure(code: errno) }
            let length = Int(info.st_size)
            guard length > 0 else { return Data() }
            let mapIt: Bool
            switch strategy {
            case .map: mapIt = true
            case .read: mapIt = false
            case .automatic: mapIt = volumeAllowsMapping(descriptor)
            }
            guard mapIt else {
                return try readBytes(descriptor, atMost: length, expected: length)
            }
            // `mmap` returns an implicitly unwrapped pointer; MAP_FAILED is (void *)-1.
            guard let base = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0),
                  base != UnsafeMutableRawPointer(bitPattern: -1)
            else { throw OpenFailure(code: errno) }
            // The mapping outlives the descriptor (closed by the defer) and is released with
            // the Data.
            return Data(
                bytesNoCopy: base, count: length,
                deallocator: .custom { pointer, size in _ = munmap(pointer, size) })
        }
        #endif
    }

    // MARK: - Remove a side file

    /// Removes the ONE entry at `url` when, by `lstat`, it is a regular file or a symbolic link
    /// (the link itself is unlinked, never its target). A missing entry, a directory, a FIFO or
    /// any other special file is left alone. Never recursive, never throws: for removing the
    /// stage, backups and quarantine files whose names a container can predict or see. An entry
    /// swapped between the `lstat` and the `unlink` is at worst unlinked as an entry (a directory
    /// makes `unlink` fail and stays).
    ///
    /// Windows: a type check by path, then `FileManager.removeItem` of a regular file or link; not
    /// atomic with the check.
    static func removeFileOrLinkEntry(_ url: URL) {
        #if os(Windows)
        guard let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type]
                as? FileAttributeType,
              type == .typeRegular || type == .typeSymbolicLink
        else { return }
        try? FileManager.default.removeItem(at: url)
        #else
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else { return }
        _ = unlink(url.path)
        #endif
    }

    #if !os(Windows)
    // MARK: - Sync a directory

    /// A directory sync that failed: the step (`"open directory"` or `"fsync directory"`) and its
    /// errno. Callers rethrow it as their own error type, as they always reported these steps.
    struct DirectorySyncFailure: Error {
        let operation: String
        let code: Int32
    }

    /// `fsync`s `directory`, opened `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK |
    /// O_CLOEXEC`: a FIFO (or anything but a directory) swapped in at the path fails the open
    /// (`ENOTDIR`) instead of blocking, and a link at the directory's final name fails it
    /// (`ELOOP`) instead of being followed. A filesystem that cannot fsync a directory
    /// (`EINVAL`/`ENOTSUP`) is not an error. Throws ``DirectorySyncFailure``.
    static func syncDirectory(_ directory: URL) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var descriptor: Int32
        repeat {
            descriptor = open(directory.path, flags)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else {
            throw DirectorySyncFailure(operation: "open directory", code: errno)
        }
        defer { _ = close(descriptor) }
        if fsync(descriptor) != 0 {
            let code = errno
            if code != EINVAL, code != ENOTSUP {
                throw DirectorySyncFailure(operation: "fsync directory", code: code)
            }
        }
    }
    #endif

    // MARK: - The open

    #if !os(Windows)
    /// An errno from the open, or a refusal the open itself could not report.
    private struct OpenFailure: Error {
        let code: Int32

        func error(for url: URL, access: Access) -> any Error {
            let reading = access == .read
            let cocoaCode: CocoaError.Code
            switch code {
            case ENOENT: cocoaCode = reading ? .fileReadNoSuchFile : .fileNoSuchFile
            case EACCES, EPERM, EROFS:
                cocoaCode = reading ? .fileReadNoPermission : .fileWriteNoPermission
            default: cocoaCode = reading ? .fileReadUnknown : .fileWriteUnknown
            }
            return CocoaError(
                cocoaCode,
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
                ])
        }
    }

    /// Runs `body` (which throws raw ``OpenFailure``s) and rethrows each as the `CocoaError` the
    /// callers have always seen for an unopenable file. Any other error passes through unchanged.
    private static func translating<T>(
        _ url: URL, _ access: Access, _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch let failure as OpenFailure {
            throw failure.error(for: url, access: access)
        }
    }

    /// The open. Throws ``OpenFailure``; on success the descriptor is a REGULAR file (decided by
    /// `fstat` on it), close-on-exec, and in blocking mode.
    private static func openRegularFile(
        _ url: URL, access: Access, extraFlags: Int32, mode: mode_t
    ) throws -> Int32 {
        var flags: Int32
        switch access {
        case .read: flags = O_RDONLY
        case .write: flags = O_WRONLY
        case .update: flags = O_RDWR
        }
        // O_NONBLOCK: a FIFO opens (or fails with ENXIO) instead of blocking; O_NOCTTY: a terminal
        // device never becomes a controlling terminal. Both are moot for a regular file.
        flags |= extraFlags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY

        let path = url.path
        var descriptor: Int32
        repeat {
            descriptor = open(path, flags, mode)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw OpenFailure(code: errno) }

        // The decision: fstat the descriptor that was opened, never the name.
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            _ = close(descriptor)
            throw OpenFailure(code: code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            let code: Int32 = (info.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EINVAL
            _ = close(descriptor)
            throw OpenFailure(code: code)
        }
        // Blocking reads and writes on the regular file, as before the O_NONBLOCK guard.
        let status = fcntl(descriptor, F_GETFL)
        if status >= 0 { _ = fcntl(descriptor, F_SETFL, status & ~O_NONBLOCK) }
        return descriptor
    }

    /// Whether the file behind `descriptor` may be mapped: Apple platforms only, and only on a
    /// local, non-removable volume. When `fstatfs` fails the answer is no (read instead).
    private static func volumeAllowsMapping(_ descriptor: Int32) -> Bool {
        #if canImport(Darwin)
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return false }
        let flags = volume.f_flags
        return flags & UInt32(MNT_LOCAL) != 0 && flags & UInt32(MNT_REMOVABLE) == 0
        #else
        return false
        #endif
    }

    /// Reads from offset 0 with positioned reads (`pread`, which does not move the file offset),
    /// at most `ceiling` bytes, stopping early at end-of-file (a file that shrank). `expected`
    /// only sizes the first allocation. Throws ``OpenFailure``.
    private static func readBytes(_ descriptor: Int32, atMost ceiling: Int, expected: Int) throws
        -> Data
    {
        var result = Data()
        // Bounded up front: a file near a large limit must not be reserved in one allocation.
        result.reserveCapacity(min(max(0, expected), ceiling, 1 << 28))
        let chunkSize = 256 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while result.count < ceiling {
            let wanted = min(chunkSize, ceiling - result.count)
            let offset = off_t(result.count)
            let count = chunk.withUnsafeMutableBytes { buffer -> Int in
                pread(descriptor, buffer.baseAddress, wanted, offset)
            }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw OpenFailure(code: code)
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[0..<count])
        }
        return result
    }
    #endif
}
