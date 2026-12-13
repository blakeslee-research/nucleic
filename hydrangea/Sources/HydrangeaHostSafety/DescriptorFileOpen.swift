import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How a host opens, reads, creates, replaces and removes a file it keeps BY NAME in a directory that code it does
/// not trust can write: a session directory (a shared container mounts the whole sessions root read-write), an agent
/// home, a git administrative folder inside a work tree. Any entry there can be replaced at any time by a symbolic
/// link to a file of the user (an append through it would write agent-written bytes into, say, a shell start-up
/// file), by a FIFO (an `open` would block forever), by a directory, or by a huge file. Everything here therefore
///
/// - does not follow a link at the file's own final name (`O_NOFOLLOW`, plus `O_CLOEXEC`);
/// - does not block on a special file (`O_NONBLOCK | O_NOCTTY` at the open; `O_NONBLOCK` is cleared once the
///   descriptor is known to be a regular file);
/// - decides "is this a regular file" by `fstat` on the DESCRIPTOR it opened, not by looking at the name first (a
///   check of the name is a race, the descriptor cannot be swapped). Anything but a regular file is closed and
///   refused; nothing is read, written or truncated through it;
/// - does not itself remove or replace an entry it refused: the callers decide. `removeEntry` is an `unlink` of that
///   one entry, not recursive;
/// - creates new files with `O_CREAT | O_EXCL | O_NOFOLLOW` (`O_EXCL` fails with `EEXIST` for ANY existing entry, a
///   dangling link included, so nothing is created through a link planted at the name), and installs a rewritten
///   file by staging an exclusive temp file with an unpredictable name in the same directory and `rename`-ing it
///   over the name (a rename replaces a link entry, it does not follow it);
/// - bounds every whole-file read: more than `limit` bytes is refused (`EFBIG`) instead of being read.
///
/// WHAT THESE PRIMITIVES DO NOT COVER. They protect the file's own final NAME, and that is all:
///
/// - A link, or a swap, at an INTERMEDIATE directory (the containing directory itself, or any component above it,
///   replaced by a link, even between two calls) is followed; that needs a descriptor-relative (`openat`) design.
/// - A hard link at the name is not detected (`st_nlink` is not looked at). A container cannot hard-link out of its
///   own mounts, but inside them a hard link at the name to another file the container can write is read, and
///   refused only where a pinned identity no longer matches.
/// - Two calls that each open by path may see two different files (a validate followed by a second open, a size by
///   `lstat` followed by a read); only a single descriptor is consistent. Callers that pair such calls tolerate stale
///   offsets and re-check what they use.
/// - A file mapped by `mapRegularFile` (see there) and cut short by another process raises `SIGBUS` on access and
///   kills the host process.
///
/// One implementation for two callers: the host app reaches it through the `HostSafety` SPI (under its own name for
/// it, a `typealias`); the hydrangea package's transcript code reaches it through the `package` extension at the end
/// of THIS file (`URL`, `FileHandle` and `CocoaError` based, under the name `TranscriptFileOpen`, a `package
/// typealias` in HydrangeaCore). The helpers both share (the flags of an access, the one guarded open, the bounded
/// read, the map-or-read) are `private` here: nothing outside this file can call them with other flags or lengths.
///
/// Windows: the data-level calls keep the Foundation behaviour they replaced, which does not guard against links or
/// special files; the descriptor-level calls (`openExisting`, `createExclusive`, `identity(ofDescriptor:)`) are POSIX
/// only. The Windows branches are the code the two files this one replaced carried (the app's `SessionFileOpen` and the
/// transcript code's `TranscriptFileOpen`), moved verbatim except for the changes noted at them. Who compiles them: any
/// Windows build of the FULL manifest (`swift build --target NucleicCore`: `windows/build.ps1`'s core leg, the root
/// `windows-gha.yml`'s core job) compiles this file; only the protocol-only leg (`HYDRANGEA_PROTOCOL_ONLY=1`, which
/// builds HydrangeaProtocol alone) does not. No CI under `.github/` or `.gitea/` runs a Windows build (the root
/// `windows-gha.yml` is parked), so these branches are unverified: nobody has compiled or run them since they moved here.
@_spi(HostSafety) public enum DescriptorFileOpen {
    /// Device + inode of an opened file (read by `fstat` of the descriptor). A file replaced by a rename always lands
    /// a new inode while the old one is still linked, so a replaced file never matches its predecessor.
    @_spi(HostSafety) public struct Identity: Equatable, Sendable {
        @_spi(HostSafety) public let device: UInt64
        @_spi(HostSafety) public let inode: UInt64

        @_spi(HostSafety) public init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }

        #if !os(Windows)
        /// The identity in a `stat` record (from `fstat`, `lstat` or `stat`): the one conversion every pinned
        /// identity is compared with.
        @_spi(HostSafety) public init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
        }
        #endif
    }

    /// A regular file's identity and size, from one `fstat` of one descriptor.
    @_spi(HostSafety) public struct FileInfo: Equatable, Sendable {
        @_spi(HostSafety) public let identity: Identity
        @_spi(HostSafety) public let size: UInt64

        init(identity: Identity, size: UInt64) {
            self.identity = identity
            self.size = size
        }
    }

    /// A refused or failed open/read/create: the POSIX errno. `ELOOP` is a link at the name, `EISDIR` a directory,
    /// `EINVAL` another special file (FIFO, socket, device), `ENXIO` a FIFO with no reader or a socket, `EFBIG` a file
    /// over the caller's limit, `EEXIST` an exclusive create over an existing entry.
    @_spi(HostSafety) public struct Failure: Error, Equatable, Sendable, CustomStringConvertible {
        @_spi(HostSafety) public let code: Int32

        @_spi(HostSafety) public init(code: Int32) {
            self.code = code
        }

        @_spi(HostSafety) public var description: String {
            "errno \(code) (\(String(cString: strerror(code))))"
        }
    }

    /// How an existing file is opened.
    @_spi(HostSafety) public enum Access: Sendable {
        /// `O_RDONLY`.
        case read
        /// `O_WRONLY | O_APPEND`: every write lands at end-of-file, whatever else happens to the file.
        case append
        /// `O_WRONLY` (no `O_APPEND`: callers position themselves).
        case write
        /// `O_RDWR`.
        case update
    }

    /// How ``mapRegularFile(_:limit:strategy:)`` obtains the bytes. Production callers use `.automatic`; `.map` and
    /// `.read` exist so a test can force each path.
    @_spi(HostSafety) public enum MapStrategy: Sendable {
        /// Map where the volume is local and not removable (Apple platforms), otherwise read.
        case automatic
        /// Always map.
        case map
        /// Always read the bytes into memory with positioned reads.
        case read
    }

    #if !os(Windows)

    // MARK: - Descriptor-level opens (POSIX)

    /// Opens the EXISTING entry at `path`. The result is a close-on-exec, blocking descriptor on a REGULAR file
    /// (decided by `fstat` of that descriptor). Throws ``Failure``: `ENOENT` when missing, `ELOOP` for a link,
    /// `EISDIR` for a directory, `EINVAL` for any other special file. The caller owns the descriptor and must
    /// `close` it.
    @_spi(HostSafety) public static func openExisting(_ path: String, _ access: Access) throws -> Int32 {
        try openRegularFile(path, flags: accessFlags(access), mode: 0)
    }

    /// Creates a NEW file at `path` for writing (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, permissions `mode`
    /// under the umask). When the name already holds ANYTHING (a regular file, a link, dangling or not, a FIFO, a
    /// directory) this throws `Failure(code: EEXIST)` and leaves the entry alone. The caller owns the descriptor and
    /// must `close` it.
    @_spi(HostSafety) public static func createExclusive(_ path: String, mode: mode_t) throws -> Int32 {
        try openRegularFile(path, flags: O_WRONLY | O_CREAT | O_EXCL, mode: mode)
    }

    /// Device and inode of an opened descriptor (`fstat`), never of a name. Nil when `fstat` fails.
    @_spi(HostSafety) public static func identity(ofDescriptor descriptor: Int32) -> Identity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return Identity(info)
    }

    /// The access-mode flags of `access`.
    private static func accessFlags(_ access: Access) -> Int32 {
        switch access {
        case .read: return O_RDONLY
        case .append: return O_WRONLY | O_APPEND
        case .write: return O_WRONLY
        case .update: return O_RDWR
        }
    }

    /// THE open. `flags` are the access mode plus, for a create, `O_CREAT | O_EXCL`; the guards are added here.
    /// Throws ``Failure``; on success the descriptor is a REGULAR file (decided by `fstat` on it), close-on-exec, and
    /// in blocking mode. On every refusal the descriptor is closed.
    private static func openRegularFile(_ path: String, flags: Int32, mode: mode_t) throws -> Int32 {
        // O_NONBLOCK: a FIFO opens (or fails with ENXIO) instead of blocking; O_NOCTTY: a terminal device never
        // becomes a controlling terminal. Both are moot for a regular file.
        let all = flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY
        var descriptor: Int32
        repeat {
            descriptor = open(path, all, mode)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw Failure(code: errno) }

        // The decision: fstat the descriptor that was opened, never the name.
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            _ = close(descriptor)
            throw Failure(code: code)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            let code: Int32 = (info.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EINVAL
            _ = close(descriptor)
            throw Failure(code: code)
        }
        // Blocking reads and writes on the regular file (O_APPEND and the access mode are kept).
        let status = fcntl(descriptor, F_GETFL)
        if status >= 0 { _ = fcntl(descriptor, F_SETFL, status & ~O_NONBLOCK) }
        return descriptor
    }

    // MARK: - Reads (POSIX)

    /// Identity and size of the regular file at `path`, from one `fstat` of a descriptor opened by the rules above
    /// (opened read-only and closed again). Throws ``Failure`` like `openExisting`.
    @_spi(HostSafety) public static func inspectRegularFile(_ path: String) throws -> FileInfo {
        let descriptor = try openExisting(path, .read)
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
        return FileInfo(identity: Identity(info), size: UInt64(max(0, info.st_size)))
    }

    /// The whole contents of the regular file at `path`, read into memory, at most `limit` bytes: a file longer than
    /// `limit` (by its `fstat` size, or by what the read finds when it grows while being read: at most `limit + 1`
    /// bytes are ever read) throws `Failure(code: EFBIG)`. The bytes are copied, never mapped.
    @_spi(HostSafety) public static func readRegularFile(_ path: String, limit: Int) throws -> Data {
        try readBounded(path, limit: limit, tooLarge: { Failure(code: EFBIG) })
    }

    /// The whole-file read behind ``readRegularFile(_:limit:)``, with the too-large error supplied by the caller
    /// (the package's transcript reads throw their own). The `fstat` size is checked against `max(0, limit)`, at most
    /// `max(0, limit) + 1` bytes are read (no overflow at `Int.max`), and the bytes read are checked against `limit`
    /// itself. Open and read failures throw ``Failure``.
    private static func readBounded(_ path: String, limit: Int, tooLarge: () -> any Error) throws -> Data {
        let descriptor = try openExisting(path, .read)
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
        let bound = max(0, limit)
        guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(bound) else { throw tooLarge() }
        let ceiling = bound == Int.max ? Int.max : bound + 1
        let data = try readBytes(descriptor, atMost: ceiling, expected: Int(info.st_size))
        guard data.count <= limit else { throw tooLarge() }
        return data
    }

    /// ``mapRegularFile(_:limit:strategy:)`` with `.automatic`.
    ///
    /// The whole file, read-only, from a descriptor opened by the rules above, for a file that is legitimately large
    /// and read by byte range. The result is `Data` that must not be assumed to be a mapping or a copy: it is MAPPED
    /// (not copied into the heap) only where that is safe, as `Data(contentsOf:options: .mappedIfSafe)` did, and
    /// otherwise READ into memory.
    ///
    /// - Apple platforms: mapped only when `fstatfs` of the open descriptor says the volume is local and not removable
    ///   (`MNT_LOCAL` set, `MNT_REMOVABLE` clear). A mapping of a file on a network or removable volume kills the
    ///   process when the file is cut short or the volume goes away, so those files are read instead.
    /// - Every other platform: always read.
    ///
    /// The limit is enforced both against the descriptor's size (`fstat`) and, on the read path, against the bytes
    /// actually read: at most `limit + 1` bytes are ever read, so a file that grows during the read is refused
    /// (`EFBIG`), and one that shrinks ends the read cleanly with the bytes that were there. More than `limit` bytes
    /// throws `Failure(code: EFBIG)`. An empty file is an empty `Data`.
    ///
    /// WHAT REMAINS. On a local volume the file is still mapped, and a process that shares the file and cuts a mapped
    /// file short raises `SIGBUS` in the host process.
    @_spi(HostSafety) public static func mapRegularFile(_ path: String, limit: Int) throws -> Data {
        try mapRegularFile(path, limit: limit, strategy: .automatic)
    }

    /// ``mapRegularFile(_:limit:)`` with the map-or-read decision forced by `strategy` (tests).
    @_spi(HostSafety) public static func mapRegularFile(_ path: String, limit: Int, strategy: MapStrategy) throws -> Data {
        let descriptor = try openExisting(path, .read)
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
        guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(max(0, limit)) else {
            throw Failure(code: EFBIG)
        }
        let length = Int(info.st_size)
        guard length > 0 else { return Data() }
        let ceiling = limit == Int.max ? Int.max : max(0, limit) + 1
        let data = try mapOrRead(descriptor, length: length, strategy: strategy, readCeiling: ceiling)
        // A mapping holds `length` bytes, which passed the size check; the read path may find more (the file grew).
        guard data.count <= limit else { throw Failure(code: EFBIG) }
        return data
    }

    /// The bytes of the open regular file `descriptor` (`length` > 0, from its `fstat`): mapped (`PROT_READ`,
    /// `MAP_PRIVATE`, `length` bytes; the mapping outlives the descriptor and is released with the `Data`) when
    /// `strategy` says so or `.automatic` finds the volume safe to map; otherwise read from offset 0 with positioned
    /// reads, at most `readCeiling` bytes, stopping early at end-of-file. Throws ``Failure``.
    private static func mapOrRead(
        _ descriptor: Int32, length: Int, strategy: MapStrategy, readCeiling: Int
    ) throws -> Data {
        let mapIt: Bool
        switch strategy {
        case .map: mapIt = true
        case .read: mapIt = false
        case .automatic: mapIt = volumeAllowsMapping(descriptor)
        }
        guard mapIt else { return try readBytes(descriptor, atMost: readCeiling, expected: length) }
        // `mmap` returns an implicitly unwrapped pointer; MAP_FAILED is (void *)-1.
        guard let base = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0),
              base != UnsafeMutableRawPointer(bitPattern: -1)
        else { throw Failure(code: errno) }
        return Data(
            bytesNoCopy: base, count: length,
            deallocator: .custom { pointer, size in _ = munmap(pointer, size) })
    }

    /// Whether the file behind `descriptor` may be mapped: Apple platforms only, and only on a local, non-removable
    /// volume. When `fstatfs` fails the answer is no (read instead).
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

    /// Reads from offset 0 with positioned reads (`pread`, which does not move the file offset), at most `ceiling`
    /// bytes, stopping early at end-of-file (a file that shrank). `expected` only sizes the first allocation, never
    /// more than 256 MiB. Throws ``Failure``.
    private static func readBytes(_ descriptor: Int32, atMost ceiling: Int, expected: Int) throws -> Data {
        var result = Data()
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
                throw Failure(code: code)
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[0..<count])
        }
        return result
    }

    // MARK: - Write, replace, remove (POSIX)

    /// Installs `contents` as a NEW file at `path` and returns the identity of the file that now holds the name: the
    /// bytes are written to an exclusive temp file (`.<name>.<uuid>.tmp`, an unpredictable name) in the same
    /// directory, and the temp file is renamed over `path`. An existing regular file or link at `path` is replaced
    /// (the link entry itself, never its target); a directory at `path` makes the rename fail (`EISDIR`) and it is
    /// left alone. The returned identity comes from `fstat` of the descriptor that wrote the bytes, and a rename keeps
    /// the inode, so it is the identity of the file that was installed, as long as nothing else touched the temp
    /// entry. The temp name is visible to a directory listing, so a process that can write the directory can swap
    /// another entry in over it between the write and the rename; the entry that then holds the name is not the one
    /// this call wrote, and the returned identity does not match it. Callers that pin the identity then refuse to
    /// append to it, so nothing is written through it. The temp file is unlinked on failure.
    @_spi(HostSafety) public static func writeNewFile(_ path: String, contents: Data, mode: mode_t) throws -> Identity {
        let temporary = temporaryPath(besides: path)
        let descriptor = try createExclusive(temporary, mode: mode)
        var installed = false
        defer {
            _ = close(descriptor)
            if !installed { _ = unlink(temporary) }
        }
        try writeAll(descriptor, contents)
        guard let written = Self.identity(ofDescriptor: descriptor) else {
            throw Failure(code: errno)
        }
        try replaceEntry(from: temporary, to: path)
        installed = true
        return written
    }

    /// `rename(from, to)`: atomic, and it replaces whatever entry is at `to` WITHOUT following it (a link at `to` is
    /// replaced as an entry; a directory at `to` makes it throw and stays). Replaces `FileManager.replaceItemAt` /
    /// `moveItem`, which resolve the destination.
    @_spi(HostSafety) public static func replaceEntry(from: String, to: String) throws {
        guard rename(from, to) == 0 else { throw Failure(code: errno) }
    }

    /// A path for an exclusive temp file in the same directory as `path`, with an unpredictable name
    /// (`.<name>.<uuid>.tmp`).
    @_spi(HostSafety) public static func temporaryPath(besides path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
    }

    /// Removes the ONE entry at `path` with `unlink` (a link at the final name is removed, not its target; a FIFO,
    /// socket or device node at the name is removed as an entry too). A missing entry is not an error. Not recursive:
    /// a directory at `path` is left alone and this throws (`EISDIR`, or `EPERM` on Darwin). The Windows branch
    /// below differs.
    @_spi(HostSafety) public static func removeEntry(_ path: String) throws {
        guard unlink(path) == 0 else {
            let code = errno
            if code == ENOENT { return }
            throw Failure(code: code)
        }
    }

    private static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var cursor = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, cursor, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure(code: errno)
                }
                cursor += written
                remaining -= written
            }
        }
    }

    #else

    // MARK: - Windows: the Foundation behaviour these calls replaced (carried verbatim; unverified, see the type's note)

    @_spi(HostSafety) public static func inspectRegularFile(_ path: String) throws -> FileInfo {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return FileInfo(identity: Identity(device: 0, inode: inode), size: size)
    }

    @_spi(HostSafety) public static func readRegularFile(_ path: String, limit: Int) throws -> Data {
        guard try inspectRegularFile(path).size <= UInt64(max(0, limit)) else {
            throw Failure(code: EFBIG)
        }
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    @_spi(HostSafety) public static func mapRegularFile(_ path: String, limit: Int) throws -> Data {
        guard try inspectRegularFile(path).size <= UInt64(max(0, limit)) else {
            throw Failure(code: EFBIG)
        }
        return try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    }

    @_spi(HostSafety) public static func writeNewFile(_ path: String, contents: Data, mode: Int) throws -> Identity {
        try contents.write(to: URL(fileURLWithPath: path), options: .atomic)
        return try inspectRegularFile(path).identity
    }

    @_spi(HostSafety) public static func replaceEntry(from: String, to: String) throws {
        if FileManager.default.fileExists(atPath: to) {
            _ = try FileManager.default.replaceItemAt(
                URL(fileURLWithPath: to), withItemAt: URL(fileURLWithPath: from))
        } else {
            try FileManager.default.moveItem(atPath: from, toPath: to)
        }
    }

    @_spi(HostSafety) public static func temporaryPath(besides path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
    }

    // NOTE: unlike the POSIX `removeEntry` (an `unlink` of one entry, never recursive), this is
    // `FileManager.removeItem`, which REMOVES A DIRECTORY AND EVERYTHING IN IT, and `fileExists` follows a link. It
    // matters because the name may hold a directory an untrusted container planted, and a recursive removal of it
    // would delete whatever it holds. This branch is carried over from the app's old Windows code and is unverified
    // (no CI builds Windows); it must be made non-recursive before the app runs there, with the descriptor-relative
    // rewrite.
    @_spi(HostSafety) public static func removeEntry(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        try FileManager.default.removeItem(atPath: path)
    }

    #endif
}

// MARK: - The hydrangea package's `URL` and `FileHandle` API (`TranscriptFileOpen` in HydrangeaCore)

/// The transcript code's API over the core above, moved here verbatim from HydrangeaCore's
/// `TranscriptFileOpen.swift` in round U1 (only access levels and the calls into the shared core changed). It lives
/// in this module, not in HydrangeaCore, because a `package` member of an extension of an `@_spi` type declared in
/// another module is not visible to a third module of the same package (swiftc 6.3.3); declared here it is.
/// Errors are `CocoaError`s carrying the errno, as `FileHandle(forReadingFrom:)` and friends threw (see
/// `TranscriptFileOpen`'s documentation in HydrangeaCore).
extension DescriptorFileOpen {
    // MARK: - Open an existing transcript

    /// Open the existing transcript at `url`; the result is a `FileHandle` that owns its
    /// descriptor. Throws when the entry is missing, a link, or not a regular file.
    package static func openExisting(_ url: URL, _ access: Access) throws -> FileHandle {
        #if os(Windows)
        return try foundationHandle(url, access)
        #else
        return try translating(url, access) { () -> FileHandle in
            let descriptor = try openRegularFile(url.path, flags: accessFlags(access), mode: 0)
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
            var last = Failure(code: EIO)
            // The entry can vanish between the failed exclusive create and the plain open (EEXIST,
            // then ENOENT); a few rounds settle that, a hostile swap loop only costs it these.
            for _ in 0..<4 {
                do {
                    let created = try openRegularFile(
                        url.path, flags: O_WRONLY | O_CREAT | O_EXCL, mode: 0o666)
                    return FileHandle(fileDescriptor: created, closeOnDealloc: true)
                } catch let failure as Failure where failure.code == EEXIST {
                    last = failure
                }
                do {
                    let existing = try openRegularFile(url.path, flags: O_WRONLY, mode: 0)
                    // Emptied only now: the descriptor is a regular file and no link was followed.
                    if ftruncate(existing, 0) != 0 {
                        let code = errno
                        _ = close(existing)
                        throw Failure(code: code)
                    }
                    return FileHandle(fileDescriptor: existing, closeOnDealloc: true)
                } catch let failure as Failure where failure.code == ENOENT {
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
    package static func createExclusive(_ url: URL, mode: Int, access: Access) throws -> FileHandle {
        #if os(Windows)
        // Not exclusive (a check, then a create) and `mode` is ignored: the Foundation behaviour.
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil)
        else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path]) }
        return try foundationHandle(url, access)
        #else
        return try translating(url, access) { () -> FileHandle in
            let descriptor = try openRegularFile(
                url.path, flags: accessFlags(access) | O_CREAT | O_EXCL, mode: mode_t(mode))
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
        // A negative limit reads as 0 here (an empty file is an empty `Data`), as it always did.
        return try translating(url, .read) { () -> Data in
            try readBounded(url.path, limit: bound, tooLarge: { tooLarge(url) })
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
    /// Unlike the host app's `mapRegularFile(_:limit:)` this has no limit, and its read path stops
    /// at the `fstat` length (a file that grew during the read is cut there).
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
    package static func mappedContents(of url: URL, strategy: MapStrategy) throws -> Data {
        #if os(Windows)
        return try Data(contentsOf: url, options: .mappedIfSafe)
        #else
        return try translating(url, .read) { () -> Data in
            let descriptor = try openRegularFile(url.path, flags: O_RDONLY, mode: 0)
            defer { _ = close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
            let length = Int(info.st_size)
            guard length > 0 else { return Data() }
            return try mapOrRead(descriptor, length: length, strategy: strategy, readCeiling: length)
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
    package static func removeFileOrLinkEntry(_ url: URL) {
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
    package struct DirectorySyncFailure: Error {
        package let operation: String
        package let code: Int32
    }

    /// `fsync`s `directory`, opened `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK |
    /// O_CLOEXEC`: a FIFO (or anything but a directory) swapped in at the path fails the open
    /// (`ENOTDIR`) instead of blocking, and a link at the directory's final name fails it
    /// (`ELOOP`) instead of being followed. A filesystem that cannot fsync a directory
    /// (`EINVAL`/`ENOTSUP`) is not an error. Throws ``DirectorySyncFailure``.
    package static func syncDirectory(_ directory: URL) throws {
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

    // MARK: - Errors

    #if os(Windows)
    /// The Foundation handle each access gives (`.append`: a write handle positioned at the end; the
    /// Foundation API has no append mode).
    private static func foundationHandle(_ url: URL, _ access: Access) throws -> FileHandle {
        switch access {
        case .read: return try FileHandle(forReadingFrom: url)
        case .write: return try FileHandle(forWritingTo: url)
        case .update: return try FileHandle(forUpdating: url)
        case .append:
            let handle = try FileHandle(forWritingTo: url)
            _ = try handle.seekToEnd()
            return handle
        }
    }
    #else
    /// The `CocoaError` the callers have always seen for an unopenable file, for the errno of a
    /// ``DescriptorFileOpen/Failure``: `ENOENT` -> `.fileReadNoSuchFile` (read) / `.fileNoSuchFile`;
    /// `EACCES`, `EPERM`, `EROFS` -> `.fileReadNoPermission` / `.fileWriteNoPermission`; anything else
    /// -> `.fileReadUnknown` / `.fileWriteUnknown`; the errno as the underlying error.
    private static func cocoaError(_ code: Int32, for url: URL, access: Access) -> any Error {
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

    /// Runs `body` (which throws raw ``DescriptorFileOpen/Failure``s) and rethrows each as the
    /// `CocoaError` the callers have always seen for an unopenable file. Any other error passes
    /// through unchanged.
    private static func translating<T>(
        _ url: URL, _ access: Access, _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch let failure as Failure {
            throw cocoaError(failure.code, for: url, access: access)
        }
    }
    #endif
}
