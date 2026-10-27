import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Checked, explicitly-durable whole-file replacement: `temp → write → fsync → close → rename →
/// fsync(parent)`. Every step is checked and every failure is typed by *what the caller may
/// conclude about the destination*.
///
/// ## Contract (POSIX — Linux and Darwin)
///
/// 1. **The temp is exclusive and ours.** It is created with `O_CREAT|O_EXCL|O_NOFOLLOW` as
///    `.tmp-<UUID>` in the destination's own directory (same filesystem, so `rename(2)` is
///    atomic; the `.tmp-` prefix is the store's recognised-temp shape). A name collision draws a
///    fresh UUID. Cleanup unlinks only that path, only on a failure *before* the rename.
/// 2. **The write is complete or it failed.** Short writes continue; `write` returning 0 for a
///    non-empty remainder is an error (`EIO`), never a silent truncation.
/// 3. **Errno is captured at the failing call**, before any cleanup can overwrite it.
/// 4. **EINTR follows each syscall's contract**: `open`/`write`/`fsync`/`mkdir` are retried
///    (nothing happened). `close` is **never** retried — the descriptor is released even on
///    EINTR on every supported platform, so a retry could close an unrelated, reused fd; an EINTR
///    close is treated as closed (the data was already made durable by the preceding `fsync`).
///    `rename` is retried, and an `ENOENT` on a retry after an `EINTR` is read as "the first
///    attempt completed" (the temp name is unique to this operation).
/// 5. **Errors before the rename preserve the previous destination** byte-for-byte
///    (`Outcome.destinationUnchanged`); directories created on the way are left in place (they are
///    harmless and are not rolled back).
/// 6. **An error from the rename onwards is not "nothing happened".** If the rename *succeeded*
///    and a later step (parent open / fsync / close) failed, the new file **is the destination**
///    but its directory entry may not survive power loss (`Outcome.publishedDurabilityUncertain`).
///    There is **no rollback**: restoring the old content would be a second unverified mutation.
///    Callers must treat any cached view of the destination as stale and reconcile from disk.
///    A failure *of* the rename itself is `destinationUnchanged`.
///
/// ## Guarantees, separated
///
/// - **Process death (`SIGKILL`, crash)**: at every instant the destination is either the complete
///   old content or the complete new content. This needs only the atomic `rename` and holds on
///   every filesystem. A crash may leave a stray `.tmp-*` file; it is never visible under the
///   destination name.
/// - **Power loss / kernel panic**: after a *successful* return, the new content *and* its name
///   survive — the file was `fsync`ed before the rename and the parent directory after it. This
///   requires the filesystem to honour `fsync` on both a file and a directory (ext4, xfs, btrfs,
///   APFS). Where directory `fsync` is reported unsupported (`EINVAL`/`ENOTSUP`/`EOPNOTSUPP`/
///   `ENOSYS`) the write still succeeds and the `Receipt` says `.processDeathAtomicOnly`. A
///   filesystem that lies about `fsync` is out of scope.
/// - **Before a successful return the guarantee is only the process-death one**: after a power
///   loss a failed or interrupted write may leave either the old or the new content.
///
/// ## New directories
///
/// Missing ancestors are created one component at a time (`mkdir`, `EEXIST` tolerated for a
/// racing creator), and each time one is created its *parent* is `fsync`ed, so the chain of new
/// directory entries is durable before the file lands. The leaf directory is `fsync`ed as the
/// destination's parent at the end.
///
/// ## Darwin
///
/// `fsync(2)` on Darwin pushes data to the drive but does not force the drive to flush its own
/// write cache; `F_FULLFSYNC` does. This writer issues `F_FULLFSYNC` first on the file and on the
/// directory and falls back to plain `fsync` where it is unsupported, so a successful return
/// reflects the strongest durability the platform offers.
///
/// ## Windows (own contract, unchanged recipe)
///
/// There is no `fsync` and the CRT `rename` fails on an existing destination, so the POSIX recipe
/// does not apply. The temp is written with `Data.write` (contents flushed by the OS on close, not
/// verified here) and published with `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)`, which
/// replaces atomically and returns once the move is on disk. A failure of that call is reported
/// as `Outcome.indeterminate` — the API does not say whether the move happened — and the temp is
/// removed best-effort. The process-death guarantee is the same; the power-loss guarantee rests on
/// `WRITE_THROUGH` alone, and there are no separate parent-fsync steps. Not compiled or run by the
/// Linux/Darwin suites.
public enum HydrangeaDurableFileWriter {
    // MARK: - Options / receipt / errors

    public struct Options: Sendable {
        /// Create missing ancestor directories (durably — see "New directories").
        public var createIntermediateDirectories: Bool
        /// Creation mode for the temp (and so the destination), filtered by the umask — the
        /// mode `Data.write` used.
        public var fileMode: UInt16

        public init(createIntermediateDirectories: Bool = true, fileMode: UInt16 = 0o666) {
            self.createIntermediateDirectories = createIntermediateDirectories
            self.fileMode = fileMode
        }
    }

    public enum Guarantee: Sendable, Equatable {
        /// New content and its directory entry were flushed; both survive power loss.
        case powerLossDurable
        /// The replacement is atomic against process death, but the filesystem reported
        /// directory `fsync` unsupported, so the entry's power-loss durability is not claimed.
        case processDeathAtomicOnly
    }

    public struct Receipt: Sendable, Equatable {
        public let guarantee: Guarantee
    }

    public enum Stage: String, Sendable, Equatable {
        case createDirectory
        case syncNewDirectoryParent
        case createTemp
        case write
        case syncFile
        case closeFile
        case rename
        /// Windows only: the temp write / single `MoveFileExW` replacement.
        case replace
        case openDirectory
        case syncDirectory
        case closeDirectory
    }

    /// What the caller may conclude about the destination path.
    public enum Outcome: Sendable, Equatable {
        /// The previous destination (or its absence) is exactly as it was.
        case destinationUnchanged
        /// The rename succeeded: the new content *is* the destination, but the directory entry's
        /// durability is unproven. Invalidate caches and reconcile; do not assume nothing happened.
        case publishedDurabilityUncertain
        /// The platform call does not say whether the replacement happened (Windows).
        case indeterminate
    }

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let stage: Stage
        public let errnoValue: Int32
        public let path: String
        public let outcome: Outcome
        /// Set when cleanup could not remove this operation's temp (errno of the unlink); the
        /// temp is left for the stale-temp sweep.
        public let leftoverTempErrno: Int32?
        public let detail: String?

        public var description: String {
            let reason = detail ?? String(cString: strerror(errnoValue))
            let tail: String
            switch outcome {
            case .destinationUnchanged: tail = "destination unchanged"
            case .publishedDurabilityUncertain: tail = "published, durability uncertain"
            case .indeterminate: tail = "outcome indeterminate"
            }
            return "durable write failed at \(stage.rawValue) (\(path)): \(reason) [\(tail)]"
        }

        fileprivate init(
            _ stage: Stage, _ errnoValue: Int32, _ path: String,
            _ outcome: Outcome = .destinationUnchanged,
            leftover: Int32? = nil, detail: String? = nil
        ) {
            self.stage = stage
            self.errnoValue = errnoValue
            self.path = path
            self.outcome = outcome
            self.leftoverTempErrno = leftover
            self.detail = detail
        }
    }

    // MARK: - Injectable syscall seam

    /// Result of one syscall, with errno captured at the call site.
    public struct SyscallResult: Sendable {
        public let value: Int
        public let errnoValue: Int32
        public static func ok(_ value: Int = 0) -> SyscallResult {
            SyscallResult(value: value, errnoValue: 0)
        }
        public static func fail(_ errnoValue: Int32) -> SyscallResult {
            SyscallResult(value: -1, errnoValue: errnoValue)
        }
        public var succeeded: Bool { value >= 0 && errnoValue == 0 }
    }

    public enum PathState: Sendable, Equatable {
        case directory, missing, notDirectory
        case error(Int32)
    }

    /// The syscalls the writer issues. Production uses `.system`; tests wrap it to fail or park at
    /// an exact step.
    public struct IO: Sendable {
        public var pathState: @Sendable (_ path: String) -> PathState
        public var makeDirectory: @Sendable (_ path: String) -> SyscallResult
        public var createExclusive: @Sendable (_ path: String, _ mode: UInt16) -> SyscallResult
        public var write: @Sendable (_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> SyscallResult
        public var syncFile: @Sendable (_ fd: Int32) -> SyscallResult
        public var close: @Sendable (_ fd: Int32) -> SyscallResult
        public var rename: @Sendable (_ from: String, _ to: String) -> SyscallResult
        public var openDirectory: @Sendable (_ path: String) -> SyscallResult
        public var syncDirectory: @Sendable (_ fd: Int32) -> SyscallResult
        public var unlink: @Sendable (_ path: String) -> SyscallResult

        #if !os(Windows)
        public static let system = IO(
            pathState: { path in
                var info = stat()
                if stat(path, &info) == 0 {
                    return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .notDirectory
                }
                let code = errno
                return code == ENOENT ? .missing : (code == ENOTDIR ? .notDirectory : .error(code))
            },
            makeDirectory: { path in
                let rc = mkdir(path, 0o777)
                let code = errno
                return rc == 0 ? .ok() : .fail(code)
            },
            createExclusive: { path, mode in
                let fd = open(
                    path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(mode))
                let code = errno
                return fd >= 0 ? .ok(Int(fd)) : .fail(code)
            },
            write: { fd, bytes in
                let written = platformWrite(fd, bytes.baseAddress, bytes.count)
                let code = errno
                return written >= 0 ? .ok(written) : .fail(code)
            },
            syncFile: { fd in syncDescriptor(fd) },
            close: { fd in
                let rc = platformClose(fd)
                let code = errno
                return rc == 0 ? .ok() : .fail(code)
            },
            rename: { from, to in
                let rc = platformRename(from, to)
                let code = errno
                return rc == 0 ? .ok() : .fail(code)
            },
            openDirectory: { path in
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                let code = errno
                return fd >= 0 ? .ok(Int(fd)) : .fail(code)
            },
            syncDirectory: { fd in syncDescriptor(fd) },
            unlink: { path in
                let rc = platformUnlink(path)
                let code = errno
                return rc == 0 ? .ok() : .fail(code)
            })
        #else
        public static let system = IO(
            pathState: { _ in .error(ENOSYS) }, makeDirectory: { _ in .fail(ENOSYS) },
            createExclusive: { _, _ in .fail(ENOSYS) }, write: { _, _ in .fail(ENOSYS) },
            syncFile: { _ in .fail(ENOSYS) }, close: { _ in .fail(ENOSYS) },
            rename: { _, _ in .fail(ENOSYS) }, openDirectory: { _ in .fail(ENOSYS) },
            syncDirectory: { _ in .fail(ENOSYS) }, unlink: { _ in .fail(ENOSYS) })
        #endif
    }

    // MARK: - Write

    /// Atomically replace `url` with `data`. Throws `Failure`.
    @discardableResult
    public static func write(
        _ data: Data, to url: URL, options: Options = Options(), io: IO = .system
    ) throws -> Receipt {
        #if os(Windows)
        return try writeWindows(data, to: url, options: options)
        #else
        let destination = url.path
        let parent = url.deletingLastPathComponent().path
        let directory = parent.isEmpty ? "." : parent
        if options.createIntermediateDirectories {
            try ensureDirectory(directory, io: io)
        }
        let temp = try createTemp(in: directory, mode: options.fileMode, io: io)
        var descriptorOpen = true
        var tempPresent = true

        /// Pre-rename failure: close once (unretried) if still open, unlink only our temp, then
        /// report the errno captured at the failing call.
        func abort(_ stage: Stage, _ code: Int32, path: String) -> Failure {
            if descriptorOpen { _ = io.close(temp.fd); descriptorOpen = false }
            var leftover: Int32?
            if tempPresent {
                let removed = io.unlink(temp.path)
                if !removed.succeeded && removed.errnoValue != ENOENT {
                    leftover = removed.errnoValue
                }
            }
            return Failure(stage, code, path, .destinationUnchanged, leftover: leftover)
        }

        // 1. complete write
        var writeFailure: Int32?
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let chunk = UnsafeRawBufferPointer(rebasing: raw[offset...])
                let result = retryingInterrupts { io.write(temp.fd, chunk) }
                if !result.succeeded { writeFailure = result.errnoValue; return }
                if result.value == 0 { writeFailure = EIO; return }  // no progress
                offset += result.value
            }
        }
        if let code = writeFailure { throw abort(.write, code, path: temp.path) }

        // 2. fsync the file, then one unretried close
        let synced = retryingInterrupts { io.syncFile(temp.fd) }
        if !synced.succeeded { throw abort(.syncFile, synced.errnoValue, path: temp.path) }
        descriptorOpen = false
        let closed = io.close(temp.fd)
        if !closed.succeeded && closed.errnoValue != EINTR {
            throw abort(.closeFile, closed.errnoValue, path: temp.path)
        }

        // 3. rename — the publication point
        var sawInterrupt = false
        var renamed: SyscallResult
        while true {
            renamed = io.rename(temp.path, destination)
            if renamed.succeeded { break }
            if renamed.errnoValue == EINTR { sawInterrupt = true; continue }
            if renamed.errnoValue == ENOENT && sawInterrupt { renamed = .ok() }
            break
        }
        if !renamed.succeeded { throw abort(.rename, renamed.errnoValue, path: destination) }
        tempPresent = false

        // 4. fsync the parent. From here the destination IS the new file; nothing is undone.
        func published(_ stage: Stage) -> (Int32) -> Failure {
            { Failure(stage, $0, directory, .publishedDurabilityUncertain) }
        }
        let guarantee = try syncDirectory(
            directory, io: io, onOpen: published(.openDirectory),
            onSync: published(.syncDirectory), onClose: published(.closeDirectory))
        return Receipt(guarantee: guarantee)
        #endif
    }

    // MARK: - POSIX helpers

    #if !os(Windows)
    private static func retryingInterrupts(_ body: () -> SyscallResult) -> SyscallResult {
        while true {
            let result = body()
            if result.errnoValue != EINTR { return result }
        }
    }

    private static func isUnsupportedSync(_ code: Int32) -> Bool {
        code == EINVAL || code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS
    }

    /// Open, `fsync`, close a directory. An unsupported-`fsync` answer downgrades the guarantee;
    /// any other failure at any step throws the matching `Failure`.
    private static func syncDirectory(
        _ path: String, io: IO,
        onOpen: (Int32) -> Failure, onSync: (Int32) -> Failure, onClose: (Int32) -> Failure
    ) throws -> Guarantee {
        let opened = retryingInterrupts { io.openDirectory(path) }
        guard opened.succeeded else { throw onOpen(opened.errnoValue) }
        let fd = Int32(opened.value)
        let synced = retryingInterrupts { io.syncDirectory(fd) }
        // The sync's errno is already captured; close next, unretried (EINTR = closed).
        let closed = io.close(fd)
        if !synced.succeeded && !isUnsupportedSync(synced.errnoValue) {
            throw onSync(synced.errnoValue)
        }
        if !closed.succeeded && closed.errnoValue != EINTR { throw onClose(closed.errnoValue) }
        return synced.succeeded ? .powerLossDurable : .processDeathAtomicOnly
    }

    /// Create every missing ancestor top-down, `fsync`ing the parent of each directory created.
    private static func ensureDirectory(_ directory: String, io: IO) throws {
        var missing: [String] = []
        var cursor = directory
        scan: while !cursor.isEmpty {
            switch io.pathState(cursor) {
            case .directory: break scan
            case .missing:
                missing.append(cursor)
                let next = (cursor as NSString).deletingLastPathComponent
                if next == cursor { break scan }
                cursor = next
            case .notDirectory: throw Failure(.createDirectory, ENOTDIR, cursor)
            case .error(let code): throw Failure(.createDirectory, code, cursor)
            }
        }
        for path in missing.reversed() {
            let made = retryingInterrupts { io.makeDirectory(path) }
            if !made.succeeded && made.errnoValue != EEXIST {
                throw Failure(.createDirectory, made.errnoValue, path)
            }
            let up = (path as NSString).deletingLastPathComponent
            let target = up.isEmpty ? "." : up
            let failure: (Int32) -> Failure = { Failure(.syncNewDirectoryParent, $0, target) }
            _ = try syncDirectory(target, io: io, onOpen: failure, onSync: failure, onClose: failure)
        }
    }

    private static func createTemp(
        in directory: String, mode: UInt16, io: IO
    ) throws -> (path: String, fd: Int32) {
        var lastError: Int32 = EEXIST
        for _ in 0..<8 {
            let path = (directory as NSString).appendingPathComponent(".tmp-\(UUID().uuidString)")
            let created = retryingInterrupts { io.createExclusive(path, mode) }
            if created.succeeded { return (path, Int32(created.value)) }
            lastError = created.errnoValue
            if lastError != EEXIST { break }
        }
        throw Failure(.createTemp, lastError, directory)
    }
    #endif

    // MARK: - Windows

    #if os(Windows)
    private static func writeWindows(_ data: Data, to url: URL, options: Options) throws -> Receipt {
        let directoryURL = url.deletingLastPathComponent()
        do {
            if options.createIntermediateDirectories {
                try FileManager.default.createDirectory(
                    at: directoryURL, withIntermediateDirectories: true)
            }
        } catch {
            throw Failure(.createDirectory, 0, directoryURL.path, detail: "\(error)")
        }
        let tmp = directoryURL.appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw Failure(.write, 0, tmp.path, detail: "\(error)")
        }
        do {
            try WindowsAtomicMove.replace(from: tmp.path, to: url.path)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw Failure(.replace, 0, url.path, .indeterminate, detail: "\(error)")
        }
        return Receipt(guarantee: .powerLossDurable)
    }
    #endif
}

#if !os(Windows)
// Module-qualified so the `write`/`close`/`rename` members of `HydrangeaDurableFileWriter.IO`
// cannot capture these calls.
private func platformWrite(_ fd: Int32, _ base: UnsafeRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(fd, base, count)
    #elseif canImport(Musl)
    return Musl.write(fd, base, count)
    #else
    return Glibc.write(fd, base, count)
    #endif
}

private func platformClose(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(fd)
    #elseif canImport(Musl)
    return Musl.close(fd)
    #else
    return Glibc.close(fd)
    #endif
}

private func platformRename(_ from: String, _ to: String) -> Int32 {
    #if canImport(Darwin)
    return Darwin.rename(from, to)
    #elseif canImport(Musl)
    return Musl.rename(from, to)
    #else
    return Glibc.rename(from, to)
    #endif
}

private func platformUnlink(_ path: String) -> Int32 {
    #if canImport(Darwin)
    return Darwin.unlink(path)
    #elseif canImport(Musl)
    return Musl.unlink(path)
    #else
    return Glibc.unlink(path)
    #endif
}

/// `F_FULLFSYNC` first on Darwin (a plain `fsync` leaves the drive cache unflushed), then plain
/// `fsync`; the errno reported is the final call's.
private func syncDescriptor(_ fd: Int32) -> HydrangeaDurableFileWriter.SyscallResult {
    #if canImport(Darwin)
    if fcntl(fd, F_FULLFSYNC) == 0 { return .ok() }
    #endif
    let rc = fsync(fd)
    let code = errno
    return rc == 0 ? .ok() : .fail(code)
}
#endif
