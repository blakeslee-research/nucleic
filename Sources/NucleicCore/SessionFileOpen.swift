import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How the app opens, reads, creates, replaces and removes the files it keeps BY NAME inside a
/// session directory (`<sessions root>/<session>/`): the render-index and settled-history side
/// files today, other session files in later slices. It also opens the transcript itself for
/// reads by path (the render-index seam check, `hydrate`, `previewEvents`, the index rebuild and
/// `SessionDiagnosticReport`), with the same guards.
///
/// The session directory is writable by code the app does not trust (a shared "control" container
/// mounts the whole sessions root read-write), so any entry in it can be replaced at any time by
/// a symbolic link to a file of the user (an append through it would write agent-written JSON
/// lines into, say, a shell start-up file), by a FIFO (an `open` would block forever), by a
/// directory, or by a huge file. Everything here therefore
///
/// - does not follow a link at the file's own final name (`O_NOFOLLOW`, plus `O_CLOEXEC`);
/// - does not block on a special file (`O_NONBLOCK | O_NOCTTY` at the open; `O_NONBLOCK` is
///   cleared once the descriptor is known to be a regular file);
/// - decides "is this a regular file" by `fstat` on the DESCRIPTOR it opened, not by looking at
///   the name first (a check of the name is a race, the descriptor cannot be swapped). Anything
///   but a regular file is closed and refused; nothing is read, written or truncated through it;
/// - does not itself remove or replace an entry it refused: the callers decide. (A caller may:
///   the render-index appender unlinks its settled-history entry when that side file fails for
///   any reason, a refusal included. That removes the entry, never what a link points at.)
///   `removeEntry` is an `unlink` of that one entry, not recursive;
/// - creates new files with `O_CREAT | O_EXCL | O_NOFOLLOW` (`O_EXCL` fails with `EEXIST` for ANY
///   existing entry, a dangling link included, so nothing is created through a link planted at
///   the name), and installs a rewritten file by staging an exclusive temp file with an
///   unpredictable name in the same directory and `rename`-ing it over the name (a rename
///   replaces a link entry, it does not follow it);
/// - bounds every read: more than `limit` bytes is refused (`EFBIG`) instead of being read.
///
/// WHAT THESE PRIMITIVES DO NOT COVER. They protect the file's own final NAME, and that is all:
///
/// - A link, or a swap, at an INTERMEDIATE directory (the session directory itself, or any
///   component above it, replaced by a link, even between two calls) is not handled; that needs a
///   descriptor-relative (`openat`) design in a later slice.
/// - A hard link at the name is not detected (`st_nlink` is not looked at). A container cannot
///   hard-link out of its own mounts, but inside them a hard link at the name to another file the
///   container can write is read, and refused only where a pinned identity no longer matches.
/// - Two calls that each open by path may see two different files (a validate followed by a
///   second open, a size by `lstat` followed by a read); only a single descriptor is consistent.
///   Callers that pair such calls tolerate stale offsets and re-check what they use.
/// - A file mapped by `mapRegularFile` (see there) and cut short by another process raises
///   `SIGBUS` on access and kills the app.
///
/// Windows: the shared container mounts the sessions root there too (the `shared` branch of
/// `SessionController.containerSpec` has no Windows gate), so the exposure is the same. The
/// data-level calls keep the Foundation behaviour they replace, which does not guard against
/// links or special files (that branch is not compiled today); the descriptor-level calls
/// (`openExisting`, `createExclusive`, `identity(ofDescriptor:)`) are POSIX only, like their
/// one caller.
enum SessionFileOpen {
  /// Device + inode of an opened file (read by `fstat` of the descriptor). A file replaced by a
  /// rename always lands a new inode while the old one is still linked, so a replaced file never
  /// matches its predecessor.
  struct Identity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64

    init(device: UInt64, inode: UInt64) {
      self.device = device
      self.inode = inode
    }

    #if !os(Windows)
    init(_ info: stat) {
      device = UInt64(truncatingIfNeeded: info.st_dev)
      inode = UInt64(truncatingIfNeeded: info.st_ino)
    }
    #endif
  }

  /// A regular file's identity and size, from one `fstat` of one descriptor.
  struct FileInfo: Equatable, Sendable {
    let identity: Identity
    let size: UInt64
  }

  /// A refused or failed open/read/create: the POSIX errno. `ELOOP` is a link at the name,
  /// `EISDIR` a directory, `EINVAL` another special file (FIFO, socket, device), `ENXIO` a FIFO
  /// with no reader or a socket, `EFBIG` a file over the caller's limit, `EEXIST` an exclusive
  /// create over an existing entry.
  struct Failure: Error, Equatable, Sendable, CustomStringConvertible {
    let code: Int32

    var isMissing: Bool {
      #if os(Windows)
      return code == ENOENT
      #else
      return code == ENOENT || code == ENOTDIR
      #endif
    }

    /// The entry exists but is a link, a directory or another special file.
    var isNotRegularFile: Bool {
      #if os(Windows)
      return code == EISDIR || code == EINVAL
      #else
      return code == ELOOP || code == EISDIR || code == EINVAL || code == ENXIO
        || code == EMLINK || code == ENODEV || code == EOPNOTSUPP
      #endif
    }

    var isTooLarge: Bool { code == EFBIG }

    /// The entry is hostile or unusable (not merely absent): worth one log line.
    var isRefusal: Bool { isNotRegularFile || isTooLarge }

    var description: String {
      "errno \(code) (\(String(cString: strerror(code))))"
    }
  }

  /// How an existing file is opened.
  enum Access: Sendable {
    /// `O_RDONLY`.
    case read
    /// `O_WRONLY | O_APPEND`: every write lands at end-of-file, whatever else happens to the file.
    case append
    /// `O_WRONLY`.
    case write
  }

  #if !os(Windows)

  // MARK: - Descriptor-level opens (POSIX)

  /// Opens the EXISTING entry at `path`. The result is a close-on-exec, blocking descriptor on a
  /// REGULAR file (decided by `fstat` of that descriptor). Throws ``Failure``: `ENOENT` when
  /// missing, `ELOOP` for a link, `EISDIR` for a directory, `EINVAL` for any other special file.
  /// The caller owns the descriptor and must `close` it.
  static func openExisting(_ path: String, _ access: Access) throws -> Int32 {
    let flags: Int32
    switch access {
    case .read: flags = O_RDONLY
    case .append: flags = O_WRONLY | O_APPEND
    case .write: flags = O_WRONLY
    }
    return try openRegularFile(path, flags: flags, mode: 0)
  }

  /// Creates a NEW file at `path` for writing (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`,
  /// permissions `mode` under the umask). When the name already holds ANYTHING (a regular file,
  /// a link, dangling or not, a FIFO, a directory) this throws `Failure(code: EEXIST)` and leaves
  /// the entry alone. The caller owns the descriptor and must `close` it.
  static func createExclusive(_ path: String, mode: mode_t = 0o666) throws -> Int32 {
    try openRegularFile(path, flags: O_WRONLY | O_CREAT | O_EXCL, mode: mode)
  }

  /// Device and inode of an opened descriptor (`fstat`), never of a name. Nil when `fstat` fails.
  static func identity(ofDescriptor descriptor: Int32) -> Identity? {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return nil }
    return Identity(info)
  }

  private static func openRegularFile(_ path: String, flags: Int32, mode: mode_t) throws -> Int32 {
    // O_NONBLOCK: a FIFO opens (or fails with ENXIO) instead of blocking; O_NOCTTY: a terminal
    // device never becomes a controlling terminal. Both are moot for a regular file.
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

  /// Identity and size of the regular file at `path`, from one `fstat` of a descriptor opened by
  /// the rules above (opened read-only and closed again). Throws ``Failure`` like `openExisting`.
  static func inspectRegularFile(_ path: String) throws -> FileInfo {
    let descriptor = try openExisting(path, .read)
    defer { _ = close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
    return FileInfo(identity: Identity(info), size: UInt64(max(0, info.st_size)))
  }

  /// The whole contents of the regular file at `path`, read into memory, at most `limit` bytes:
  /// a file longer than `limit` (by its `fstat` size, or by what the read finds when it grows
  /// while being read: at most `limit + 1` bytes are ever read) throws `Failure(code: EFBIG)`.
  static func readRegularFile(_ path: String, limit: Int) throws -> Data {
    let descriptor = try openExisting(path, .read)
    defer { _ = close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
    guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(max(0, limit)) else {
      throw Failure(code: EFBIG)
    }
    var result = Data()
    result.reserveCapacity(Int(info.st_size))
    let chunkSize = 64 * 1024
    var chunk = [UInt8](repeating: 0, count: chunkSize)
    while result.count <= limit {
      let wanted = min(chunkSize, limit + 1 - result.count)
      let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
      if count < 0 {
        if errno == EINTR { continue }
        throw Failure(code: errno)
      }
      if count == 0 { break }
      result.append(contentsOf: chunk[0..<count])
    }
    guard result.count <= limit else { throw Failure(code: EFBIG) }
    return result
  }

  /// How ``mapRegularFile(_:limit:strategy:)`` obtains the bytes. The production callers always
  /// use `.automatic`; `.map` and `.read` exist so a test can force each path.
  enum MapStrategy: Sendable {
    /// Map where the volume is local and not removable (Apple platforms), otherwise read.
    case automatic
    /// Always map.
    case map
    /// Always read the bytes into memory with positioned reads.
    case read
  }

  /// The whole file, read-only, from a descriptor opened by the rules above, for a file that is
  /// legitimately large and read by byte range (the render index, the canonical transcript, a
  /// diagnostic transcript). The result is `Data` that must not be assumed to be a mapping or a
  /// copy: it is MAPPED (not copied into the heap) only where that is safe, as
  /// `Data(contentsOf:options: .mappedIfSafe)` did, and otherwise READ into memory.
  ///
  /// - Apple platforms: mapped only when `fstatfs` of the open descriptor says the volume is
  ///   local and not removable (`MNT_LOCAL` set, `MNT_REMOVABLE` clear). A mapping of a file on
  ///   a network or removable volume kills the process when the file is cut short or the volume
  ///   goes away, so those files are read instead.
  /// - Every other platform: always read.
  ///
  /// The limit is enforced both against the descriptor's size (`fstat`) and, on the read path,
  /// against the bytes actually read: at most `limit + 1` bytes are ever read, so a file that
  /// grows during the read is refused (`EFBIG`), and one that shrinks ends the read cleanly with
  /// the bytes that were there. More than `limit` bytes throws `Failure(code: EFBIG)`. An empty
  /// file is an empty `Data`.
  ///
  /// WHAT REMAINS. On a local volume the file is still mapped, and a process that shares the
  /// file and cuts a mapped file short (the shared container, for a file under a session
  /// directory) raises `SIGBUS` in the app. That exposure is older than the no-follow open and is
  /// not closed here; it ends for transcripts and side files when the next slice (H2) stops the
  /// shared container from mounting session directories.
  static func mapRegularFile(_ path: String, limit: Int) throws -> Data {
    try mapRegularFile(path, limit: limit, strategy: .automatic)
  }

  /// ``mapRegularFile(_:limit:)`` with the map-or-read decision forced by `strategy` (tests).
  static func mapRegularFile(_ path: String, limit: Int, strategy: MapStrategy) throws -> Data {
    let descriptor = try openExisting(path, .read)
    defer { _ = close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw Failure(code: errno) }
    guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(max(0, limit)) else {
      throw Failure(code: EFBIG)
    }
    let length = Int(info.st_size)
    guard length > 0 else { return Data() }
    let mapIt: Bool
    switch strategy {
    case .map: mapIt = true
    case .read: mapIt = false
    case .automatic: mapIt = volumeAllowsMapping(descriptor)
    }
    guard mapIt else { return try readBytes(descriptor, expectedSize: length, limit: limit) }
    // `mmap` returns an implicitly unwrapped pointer; MAP_FAILED is (void *)-1.
    guard let base = mmap(nil, length, PROT_READ, MAP_PRIVATE, descriptor, 0),
      base != UnsafeMutableRawPointer(bitPattern: -1)
    else { throw Failure(code: errno) }
    // The mapping outlives the descriptor (closed by the defer) and is released with the Data.
    return Data(
      bytesNoCopy: base, count: length,
      deallocator: .custom { pointer, size in _ = munmap(pointer, size) })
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

  /// Reads the file into memory with positioned reads (`pread`, which does not move the file
  /// offset), at most `limit + 1` bytes: more than `limit` bytes read throws `EFBIG` (the file
  /// grew after the size check); a short file (it shrank) ends the read at end-of-file.
  private static func readBytes(_ descriptor: Int32, expectedSize: Int, limit: Int) throws -> Data {
    let ceiling = limit == Int.max ? Int.max : max(0, limit) + 1
    var result = Data()
    // Bounded up front: a file near the limit must not be reserved in one allocation.
    result.reserveCapacity(min(expectedSize, 1 << 28))
    let chunkSize = 256 * 1024
    var chunk = [UInt8](repeating: 0, count: chunkSize)
    while result.count < ceiling {
      let wanted = min(chunkSize, ceiling - result.count)
      let count = chunk.withUnsafeMutableBytes {
        pread(descriptor, $0.baseAddress, wanted, off_t(result.count))
      }
      if count < 0 {
        if errno == EINTR { continue }
        throw Failure(code: errno)
      }
      if count == 0 { break }
      result.append(contentsOf: chunk[0..<count])
    }
    guard result.count <= limit else { throw Failure(code: EFBIG) }
    return result
  }

  // MARK: - Write, replace, remove (POSIX)

  /// Installs `contents` as a NEW file at `path` and returns the identity of the file that now
  /// holds the name: the bytes are written to an exclusive temp file (`.<name>.<uuid>.tmp`, an
  /// unpredictable name) in the same directory, and the temp file is renamed over `path`. An
  /// existing regular file or link at `path` is replaced (the link entry itself, never its
  /// target); a directory at `path` makes the rename fail (`EISDIR`) and it is left alone. The
  /// returned identity comes from `fstat` of the descriptor that wrote the bytes, and a rename
  /// keeps the inode, so it is the identity of the file that was installed, as long as nothing
  /// else touched the temp entry. The temp name is visible to a directory listing, so a process
  /// that can write the directory (the shared container) can swap another entry in over it
  /// between the write and the rename; the entry that then holds the name is not the one this
  /// call wrote, and the returned identity does not match it. Callers that pin the identity
  /// (the appenders) then refuse to append to it, so nothing is written through it. The temp
  /// file is unlinked on failure.
  static func writeNewFile(_ path: String, contents: Data, mode: mode_t = 0o666) throws
    -> Identity
  {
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

  /// `rename(from, to)`: atomic, and it replaces whatever entry is at `to` WITHOUT following it
  /// (a link at `to` is replaced as an entry; a directory at `to` makes it throw and stays).
  /// Replaces `FileManager.replaceItemAt` / `moveItem`, which resolve the destination.
  static func replaceEntry(from: String, to: String) throws {
    guard rename(from, to) == 0 else { throw Failure(code: errno) }
  }

  /// A path for an exclusive temp file in the same directory as `path`, with an unpredictable
  /// name (`.<name>.<uuid>.tmp`).
  static func temporaryPath(besides path: String) -> String {
    let url = URL(fileURLWithPath: path)
    return url.deletingLastPathComponent()
      .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
  }

  /// Removes the ONE entry at `path` with `unlink` (a link at the final name is removed, not its
  /// target). A missing entry is not an error. Not recursive: a directory at `path` is left alone
  /// and this throws (`EISDIR`, or `EPERM` on Darwin). The Windows branch below differs.
  static func removeEntry(_ path: String) throws {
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

  // MARK: - Windows: the Foundation behaviour these calls replace

  static func inspectRegularFile(_ path: String) throws -> FileInfo {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    return FileInfo(identity: Identity(device: 0, inode: inode), size: size)
  }

  static func readRegularFile(_ path: String, limit: Int) throws -> Data {
    guard try inspectRegularFile(path).size <= UInt64(max(0, limit)) else {
      throw Failure(code: EFBIG)
    }
    return try Data(contentsOf: URL(fileURLWithPath: path))
  }

  static func mapRegularFile(_ path: String, limit: Int) throws -> Data {
    guard try inspectRegularFile(path).size <= UInt64(max(0, limit)) else {
      throw Failure(code: EFBIG)
    }
    return try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
  }

  static func writeNewFile(_ path: String, contents: Data, mode: Int = 0o666) throws -> Identity {
    try contents.write(to: URL(fileURLWithPath: path), options: .atomic)
    return try inspectRegularFile(path).identity
  }

  static func replaceEntry(from: String, to: String) throws {
    if FileManager.default.fileExists(atPath: to) {
      _ = try FileManager.default.replaceItemAt(
        URL(fileURLWithPath: to), withItemAt: URL(fileURLWithPath: from))
    } else {
      try FileManager.default.moveItem(atPath: from, toPath: to)
    }
  }

  static func temporaryPath(besides path: String) -> String {
    let url = URL(fileURLWithPath: path)
    return url.deletingLastPathComponent()
      .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
  }

  // NOTE: unlike the POSIX `removeEntry` (an `unlink` of one entry, never recursive), this is
  // `FileManager.removeItem`, which REMOVES A DIRECTORY AND EVERYTHING IN IT, and
  // `fileExists` follows a link. It matters because the name may hold a directory an
  // untrusted container planted, and a recursive removal of it would delete whatever it holds.
  // This branch is not compiled today (NucleicCore does not build for Windows); it must be
  // made non-recursive before it is, with the descriptor-relative rewrite.
  static func removeEntry(_ path: String) throws {
    guard FileManager.default.fileExists(atPath: path) else { return }
    try FileManager.default.removeItem(atPath: path)
  }

  #endif
}
