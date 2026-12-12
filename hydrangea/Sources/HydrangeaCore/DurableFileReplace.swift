import Foundation
import HydrangeaProtocol
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Whole-file replacement that is either the old bytes or the new bytes, never a mixture (incident
/// S1, D10/D11). The canonical transcript, a restored native transcript and a mirror used to be
/// rewritten in place (`seek 0, write, truncate`, a plain `write(to:)`, `removeItem` then
/// `moveItem`); a crash, ENOSPC or an empty in-memory list in the middle of those left the chat
/// with a torn or empty file and no copy of what it replaced.
///
/// `replace(at:writing:)` stages the new content as `.<name>.<uuid>.tmp` in the destination's own
/// directory (same filesystem, so `rename` is atomic), lets the caller write it, `fsync`s the stage
/// and checks that, renames it over the destination, and `fsync`s the parent directory. Every
/// failure before the rename removes the stage and leaves the destination untouched. The rename
/// is the commit point: a failure after it surfaces as ``PublishedWithError`` — the new bytes *are*
/// the destination, only the directory entry's durability is unproven.
///
/// The directory may be writable by a container the host does not trust. What is delivered: the
/// stage is created `O_EXCL | O_NOFOLLOW` and only ever written and read through that one
/// descriptor; the destination is opened no-follow and non-blocking for the comparison, and the
/// backup is the file that descriptor inspected (``makeBackup(of:from:at:)``); every removal
/// (stage, stale backups) unlinks a regular file or link as an entry and leaves anything else
/// alone; the directory sync open is directory-only, no-follow and non-blocking. What REMAINS
/// (swaps between two calls that each use a path, and what no-follow at a FINAL name cannot
/// cover):
///
/// - The rename publishes whatever entry holds the stage's name at that moment: a container that
///   swaps the stage during the writer closure has its own entry (a link included) installed at
///   the destination. That gives it nothing it could not do by writing the destination itself.
/// - The kept mode comes from an `lstat` of the destination before the stage exists, so a
///   container chooses it (setuid/setgid bits included), as before.
/// - A swap of the destination between the `lstat` and the no-follow open makes the backup
///   either nothing (the open refuses) or the container's own regular file.
/// - A planted directory or FIFO at the (predictable) backup name, or a new entry at the stage's
///   (visible) name, makes the replacement fail before the rename: a denial of service only.
/// - A swapped intermediate directory (the parent replaced by a link) is followed by every call
///   here; that needs descriptor-relative calls, a later slice. Hard links within a container's
///   own mounts are not detected.
/// - ``moveOver(from:to:backup:)`` opens its source by name for the comparison and renames it by
///   name: the first point above applies to it for the whole time the source exists.
///
/// Windows has no `fsync` and its CRT `rename` refuses an existing destination, so the publish is
/// `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)` (``WindowsAtomicMove``) and the directory sync
/// is skipped. Not compiled or run by the Linux/Darwin suites.
public enum DurableFileReplace {
    /// Where a test may fail the replacement. Task-local, so a hook only sees the replacements its
    /// own test runs.
    public enum FaultPoint: Sendable, Equatable {
        /// The writer closure returned; nothing is synced yet.
        case afterStage
        /// The stage is fsynced; its descriptor stays open until the backup comparison is done.
        case afterFsync
        /// A differing destination was linked/copied to its `.pre-restore-*` backup.
        case afterBackup
        /// The rename succeeded; the parent directory is not synced yet.
        case afterRename
    }

    @TaskLocal static var faultHook: (@Sendable (FaultPoint) throws -> Void)?

    /// A failed syscall, with the errno captured at the call.
    public struct SyscallError: Error, Equatable, CustomStringConvertible {
        public let operation: String
        public let code: Int32

        public var description: String { "\(operation) failed (errno \(code))" }
    }

    /// A staged file did not come out the size its writer computed (a short or misplaced write, a
    /// gap in a segment chain): it is never published.
    public struct SizeMismatch: Error, Equatable, CustomStringConvertible {
        public let expected: UInt64
        public let actual: UInt64

        public init(expected: UInt64, actual: UInt64) {
            self.expected = expected
            self.actual = actual
        }

        public var description: String { "staged file is \(actual) byte(s), expected \(expected)" }
    }

    /// The rename completed and a later step failed: the destination holds the **new** bytes.
    /// Nothing is rolled back (restoring the old file would be a second unverified mutation);
    /// callers treat the replacement as done and reconcile any cached view from disk.
    public struct PublishedWithError: Error, CustomStringConvertible {
        public let underlying: any Error

        public var description: String { "replacement published, then failed: \(underlying)" }
    }

    /// Keep what a replacement overwrites. The previous destination, when its bytes differ from the
    /// new ones, is hard-linked (copied where links are unsupported) to
    /// `.<name>.<label>-<UTC>`; the destination itself is never absent. Only the latest such backup
    /// is kept.
    public struct Backup: Sendable, Equatable {
        public var label: String

        public init(label: String = "pre-restore") { self.label = label }
    }

    // MARK: - Replace

    public static func replace(
        at url: URL, backup: Backup? = nil, writing body: (FileHandle) throws -> Void
    ) throws {
        let (staged, handle) = try createStage(for: url)
        do {
            try body(handle)
            try finishStage(handle, staged: staged, over: url, backup: backup)
        } catch {
            abandonStage(handle, staged: staged)
            throw error
        }
    }

    /// ``replace(at:backup:writing:)`` for a writer that must `await` while it produces the bytes
    /// (a restore assembling shard payloads). Same stage, same failure rules.
    public static func replaceAsync(
        at url: URL, backup: Backup? = nil, writing body: (FileHandle) async throws -> Void
    ) async throws {
        let (staged, handle) = try createStage(for: url)
        do {
            try await body(handle)
            try finishStage(handle, staged: staged, over: url, backup: backup)
        } catch {
            abandonStage(handle, staged: staged)
            throw error
        }
    }

    /// Creates the stage and returns the ONE descriptor it is ever written and read through.
    private static func createStage(for url: URL) throws -> (URL, FileHandle) {
        let staged = stagingURL(for: url)
        // The mode of the entry at the destination's OWN name, and only when that is a regular
        // file: a link planted there is not looked through (default mode instead).
        let mode = ownRegularFileMode(at: url)
        #if os(Windows)
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any]? = mode.map { [.posixPermissions: $0] }
        guard fm.createFile(atPath: staged.path, contents: nil, attributes: attributes) else {
            throw SyscallError(operation: "create \(staged.lastPathComponent)", code: errno)
        }
        do {
            // Readable as well, for the backup comparison (see `contentsEqual`).
            return (staged, try FileHandle(forUpdating: staged))
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        #else
        // O_CREAT|O_EXCL|O_NOFOLLOW, read-write: nothing planted at the name is created or
        // written through, and the stage is never opened by name a second time. The kept mode is
        // set on the descriptor (`fchmod`, not under the umask, as the chmod it replaces).
        let handle = try TranscriptFileOpen.createExclusive(staged, mode: 0o666, access: .update)
        if let mode, fchmod(handle.fileDescriptor, mode_t(mode)) != 0 {
            let code = errno
            try? handle.close()
            TranscriptFileOpen.removeFileOrLinkEntry(staged)
            throw SyscallError(operation: "chmod \(staged.lastPathComponent)", code: code)
        }
        return (staged, handle)
        #endif
    }

    /// The permission bits of the entry AT `url`'s own name (`lstat`: a link is not followed), when
    /// and only when that entry is a regular file; nil for a missing entry, a link, a directory or
    /// any special file.
    private static func ownRegularFileMode(at url: URL) -> Int? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return nil }
        return (attributes[.posixPermissions] as? NSNumber)?.intValue
        #else
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(info.st_mode & 0o7777)
        #endif
    }

    /// fsync (checked) the stage, then publish it; the stage's descriptor stays open for the
    /// backup comparison and ``publish(staged:stageHandle:over:backup:)`` closes it before the
    /// rename. A throw from here means the stage may already be gone (published);
    /// ``abandonStage(_:staged:)`` only removes what is left.
    private static func finishStage(
        _ handle: FileHandle, staged: URL, over url: URL, backup: Backup?
    ) throws {
        try faultHook?(.afterStage)
        try handle.synchronize()
        try faultHook?(.afterFsync)
        try publish(staged: staged, stageHandle: handle, over: url, backup: backup)
    }

    private static func abandonStage(_ handle: FileHandle, staged: URL) {
        try? handle.close()
        // A regular file or a link at the stage's name is unlinked as an entry; anything else
        // planted there (a directory, a FIFO) is left alone, never recursed into.
        TranscriptFileOpen.removeFileOrLinkEntry(staged)
    }

    /// Rename an already-complete `source` over `destination` with the same guarantees (and the
    /// same optional backup) as ``replace(at:backup:writing:)``. `source` must have been synced by
    /// whoever wrote it. On a failure before the rename `source` is left where it was.
    public static func moveOver(from source: URL, to destination: URL, backup: Backup? = nil) throws {
        try publish(staged: source, stageHandle: nil, over: destination, backup: backup)
    }

    /// The stage for `url`: a dot-prefixed, uniquely named sibling.
    static func stagingURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
    }

    /// `stageHandle` is the descriptor `replace` wrote the stage through (read-write), or nil for
    /// ``moveOver(from:to:backup:)``, whose source is then opened no-follow for the comparison.
    private static func publish(
        staged: URL, stageHandle: FileHandle?, over destination: URL, backup: Backup?
    ) throws {
        var newBackup: URL?
        if let backup {
            newBackup = try preserve(
                destination, differingFrom: staged, stageHandle: stageHandle, label: backup.label)
            if newBackup != nil { try faultHook?(.afterBackup) }
        }
        // The stage's descriptor is not needed past the comparison; a failed close is still a
        // failure before the commit point (the destination is untouched).
        try stageHandle?.close()
        try renameFile(staged, to: destination)
        // The new bytes are the destination from here on.
        do {
            try faultHook?(.afterRename)
            try syncDirectory(destination.deletingLastPathComponent())
            if let backup { pruneBackups(of: destination, label: backup.label, keeping: newBackup) }
        } catch {
            if let backup { pruneBackups(of: destination, label: backup.label, keeping: newBackup) }
            throw PublishedWithError(underlying: error)
        }
    }

    // MARK: - Backup

    private static func backupPrefix(of destination: URL, label: String) -> String {
        ".\(destination.lastPathComponent).\(label)-"
    }

    /// Test seam: runs after the destination was opened and compared and before its backup is
    /// made (a test swaps the destination's entry here). Task-local, like ``faultHook``.
    @TaskLocal static var beforeBackupHook: (@Sendable (URL) throws -> Void)?

    /// Keep the destination under a fresh backup name when it exists and differs from the stage.
    /// Returns the backup, or nil when there was nothing to keep.
    ///
    /// Only a REGULAR file at the destination's own name is worth keeping. It is decided by an
    /// `lstat` and then by the descriptor ``TranscriptFileOpen/openExisting(_:_:)`` returns (no
    /// link at the final name followed, no blocking, regular by `fstat`); a link, a directory or
    /// a special file is "nothing to keep" and is never read or copied into a backup (the final
    /// rename replaces the entry itself, as before). The backup is then made from THAT inspected
    /// file, never from whatever the name holds by then (see ``makeBackup(of:from:at:)``).
    private static func preserve(
        _ destination: URL, differingFrom staged: URL, stageHandle: FileHandle?, label: String
    ) throws -> URL? {
        guard ownRegularFileMode(at: destination) != nil,
              let current = try? TranscriptFileOpen.openExisting(destination, .read)
        else {
            return nil
        }
        defer { try? current.close() }
        guard !contentsEqual(current, stageHandle: stageHandle, staged: staged) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        let backup = destination.deletingLastPathComponent().appendingPathComponent(
            backupPrefix(of: destination, label: label) + formatter.string(from: Date()),
            isDirectory: false)
        try beforeBackupHook?(destination)
        // An entry already at the (predictable) backup name: a regular file or link is unlinked as
        // an entry; a directory or FIFO is left alone (and the backup below then fails on it).
        TranscriptFileOpen.removeFileOrLinkEntry(backup)
        try makeBackup(of: destination, from: current, at: backup)
        return backup
    }

    /// Makes `backup` hold the file open as `current` (the inspected destination).
    ///
    /// POSIX: `linkat(dest, backup, 0)` — flag 0 never follows a link at the destination's name
    /// (unlike Darwin's `link(2)`) — then checks by `lstat` that the new backup entry is a regular
    /// file with `current`'s device and inode. It keeps today's backup for honest use exactly (a
    /// hard link: the old transcript's bytes and mode, no copy). When the link fails (a volume
    /// without hard links, or the name already held something) or links a different entry (the
    /// destination was swapped after it was inspected), the wrong entry is unlinked and the bytes
    /// are COPIED from `current` itself into an exclusively created backup with `current`'s mode,
    /// so nothing is ever read through a link.
    ///
    /// Windows: `FileManager.linkItem`, else `copyItem`, by path (no container surface there).
    private static func makeBackup(of destination: URL, from current: FileHandle, at backup: URL)
        throws
    {
        #if os(Windows)
        let fm = FileManager.default
        do {
            try fm.linkItem(at: destination, to: backup)
        } catch {
            try fm.copyItem(at: destination, to: backup)
        }
        #else
        var inspected = stat()
        guard fstat(current.fileDescriptor, &inspected) == 0 else {
            throw SyscallError(operation: "stat \(destination.lastPathComponent)", code: errno)
        }
        if linkat(AT_FDCWD, destination.path, AT_FDCWD, backup.path, 0) == 0 {
            var linked = stat()
            if lstat(backup.path, &linked) == 0,
               (linked.st_mode & S_IFMT) == S_IFREG,
               linked.st_dev == inspected.st_dev, linked.st_ino == inspected.st_ino
            {
                return
            }
            // Not the inspected file: drop the entry just made, copy from the descriptor instead.
            TranscriptFileOpen.removeFileOrLinkEntry(backup)
        }
        try copyBackup(from: current, size: inspected.st_size, mode: inspected.st_mode, to: backup)
        #endif
    }

    #if !os(Windows)
    /// Copies at most `size` bytes of `current` (from offset 0; fewer when it shrank) into a new,
    /// exclusively created `backup`, then sets `mode` on the new descriptor. The partial backup is
    /// unlinked on any failure.
    private static func copyBackup(
        from current: FileHandle, size: off_t, mode: mode_t, to backup: URL
    ) throws {
        let target = try TranscriptFileOpen.createExclusive(backup, mode: 0o600)
        do {
            if fchmod(target.fileDescriptor, mode & 0o7777) != 0 {
                throw SyscallError(operation: "chmod \(backup.lastPathComponent)", code: errno)
            }
            try current.seek(toOffset: 0)
            var remaining = UInt64(max(0, size))
            while remaining > 0 {
                let want = Int(min(UInt64(chunkSize), remaining))
                guard let chunk = try current.read(upToCount: want), !chunk.isEmpty else { break }
                try target.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            try target.close()
        } catch {
            try? target.close()
            TranscriptFileOpen.removeFileOrLinkEntry(backup)
            throw error
        }
    }
    #endif

    /// Drop every backup but `keep`. With no new backup (the destination matched, or was absent)
    /// the earlier one is the latest there is and stays. Each name with the prefix is removed only
    /// when it is a regular file or a link (the entry itself); a directory or FIFO planted under
    /// such a name is left alone, never recursed into.
    private static func pruneBackups(of destination: URL, label: String, keeping keep: URL?) {
        guard let keep else { return }
        let fm = FileManager.default
        let directory = destination.deletingLastPathComponent()
        let prefix = backupPrefix(of: destination, label: label)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(prefix) && name != keep.lastPathComponent {
            TranscriptFileOpen.removeFileOrLinkEntry(directory.appendingPathComponent(name))
        }
    }

    /// Whether the open destination `current` holds the same bytes as the stage. The stage is read
    /// through `stageHandle`, the descriptor that wrote it, never reopened by name (a FIFO planted
    /// at the stage's name cannot block this, a link there is never read). With no handle
    /// (``moveOver(from:to:backup:)``) the source is opened no-follow and non-blocking. Any
    /// failure reads as "differs".
    private static func contentsEqual(
        _ current: FileHandle, stageHandle: FileHandle?, staged: URL
    ) -> Bool {
        let second: FileHandle
        var opened: FileHandle?
        if let stageHandle {
            second = stageHandle
        } else {
            guard let handle = try? TranscriptFileOpen.openExisting(staged, .read) else {
                return false
            }
            second = handle
            opened = handle
        }
        defer { try? opened?.close() }
        let first = current
        guard let sizeA = try? first.seekToEnd(), let sizeB = try? second.seekToEnd(),
              sizeA == sizeB,
              (try? first.seek(toOffset: 0)) != nil, (try? second.seek(toOffset: 0)) != nil
        else { return false }
        while true {
            // End of file reads back as nil or as empty data depending on the platform.
            let x: Data, y: Data
            do {
                x = try first.read(upToCount: chunkSize) ?? Data()
                y = try second.read(upToCount: chunkSize) ?? Data()
            } catch {
                return false
            }
            if x != y { return false }
            if x.isEmpty { return true }
        }
    }

    // MARK: - Syscalls

    private static func renameFile(_ source: URL, to destination: URL) throws {
        #if os(Windows)
        do {
            try WindowsAtomicMove.replace(from: source.path, to: destination.path)
        } catch {
            throw SyscallError(operation: "replace \(destination.lastPathComponent)", code: 0)
        }
        #else
        while true {
            if rename(source.path, destination.path) == 0 { return }
            let code = errno
            if code == EINTR { continue }
            throw SyscallError(operation: "rename to \(destination.lastPathComponent)", code: code)
        }
        #endif
    }

    private static func syncDirectory(_ directory: URL) throws {
        #if os(Windows)
        // MOVEFILE_WRITE_THROUGH returned only once the move was on disk.
        #else
        // Directory-only, no-follow, non-blocking (a FIFO swapped in at the path fails the open
        // instead of hanging it). A filesystem that cannot fsync a directory (EINVAL/ENOTSUP)
        // still has the file fsynced.
        do {
            try TranscriptFileOpen.syncDirectory(directory)
        } catch let failure as TranscriptFileOpen.DirectorySyncFailure {
            throw SyscallError(operation: failure.operation, code: failure.code)
        }
        #endif
    }

    // MARK: - Streaming copy

    static let chunkSize = 1 << 20

    /// Copy `length` bytes of `source` starting at `offset` to the end of `destination`, one
    /// bounded chunk at a time. Fewer bytes than asked for is an error (the file shrank).
    static func copyBytes(
        from source: FileHandle, offset: UInt64, length: UInt64, to destination: FileHandle
    ) throws {
        try source.seek(toOffset: offset)
        var remaining = length
        while remaining > 0 {
            let want = Int(min(UInt64(chunkSize), remaining))
            guard let chunk = try source.read(upToCount: want), !chunk.isEmpty else {
                throw SyscallError(operation: "read source (short by \(remaining) byte(s))", code: EIO)
            }
            try destination.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
    }
}

/// One streaming pass over a transcript that finds the byte range a revert keeps (incident S1,
/// D10). The retained range is described in bytes — `[line0End, prefixEnd)` — so that whatever
/// sits inside it, including lines no reader could decode, is copied verbatim instead of being
/// re-encoded from an in-memory list that a failed decode may have emptied.
struct TranscriptPrefixScan {
    /// Line 0's bytes, without its LF.
    var headerLine = Data()
    /// The file has a line 0 at all (an empty file does not).
    var hasHeader = false
    /// Offset of the first byte after line 0's LF (the file size when line 0 has no LF).
    var line0End = 0
    /// Offset after the last retained event line; `line0End` when no event is retained.
    var prefixEnd = 0
    /// The last retained line is the unterminated end of the file: the copy appends its LF.
    var prefixNeedsLF = false
    var lastRetainedSeq: UInt64?
    /// The retained events, filled only when asked for.
    var retainedEvents: [AgentEvent] = []
    /// Number of retained event lines (whether or not events are collected).
    var retainedEventCount = 0
    /// Every retained line is a plain event or an unknown kind kept as raw — what the derived
    /// render index can be rebuilt for from the retained events alone. A corrupt or glued line in
    /// the prefix makes the index's record count differ from the event count.
    var indexRebuildSafe = true
    /// An event line with `seq > throughSeq` follows the retained range.
    var eventsDropped = false

    /// Retain every line up to and including the last event line with `seq <= throughSeq`,
    /// stopping at the first event line beyond it.
    static func scan(
        url: URL, throughSeq: UInt64, collectEvents: Bool
    ) throws -> TranscriptPrefixScan {
        // No link at the transcript's name is followed (a refused entry throws before any read).
        let handle = try TranscriptFileOpen.openExisting(url, .read)
        defer { try? handle.close() }
        let decoder = TranscriptLineDecoder()
        var result = TranscriptPrefixScan()
        var buffer = Data()
        var bufferOffset = 0
        var sawHeader = false
        var anomaly = false
        var finished = false

        func line(_ bytes: Data.SubSequence, end: Int, terminated: Bool) {
            if !sawHeader {
                sawHeader = true
                result.hasHeader = true
                result.headerLine = Data(bytes)
                result.line0End = end
                result.prefixEnd = end
                return
            }
            var content = bytes
            if content.last == 0x0D { content = content.dropLast() }
            guard !content.isEmpty else { return }
            let classified = decoder.classify(Data(content))
            guard let event = classified.event else {
                anomaly = true
                return
            }
            if event.seq > throughSeq {
                result.eventsDropped = true
                finished = true
                return
            }
            switch classified {
            case .event, .unknownKind: break
            case .recovered, .corrupt: anomaly = true
            }
            result.prefixEnd = end
            result.prefixNeedsLF = !terminated
            result.lastRetainedSeq = event.seq
            result.retainedEventCount += 1
            result.indexRebuildSafe = !anomaly
            if collectEvents { result.retainedEvents.append(event) }
        }

        while !finished, let chunk = try handle.read(upToCount: DurableFileReplace.chunkSize), !chunk.isEmpty {
            buffer.append(chunk)
            var lineStart = buffer.startIndex
            while !finished, lineStart < buffer.endIndex,
                  let newline = buffer[lineStart...].firstIndex(of: 0x0A)
            {
                let end = bufferOffset + buffer.distance(from: buffer.startIndex, to: newline) + 1
                line(buffer[lineStart..<newline], end: end, terminated: true)
                lineStart = buffer.index(after: newline)
            }
            if lineStart > buffer.startIndex {
                bufferOffset += buffer.distance(from: buffer.startIndex, to: lineStart)
                buffer.removeSubrange(buffer.startIndex..<lineStart)
            }
        }
        if !finished, !buffer.isEmpty {
            let end = bufferOffset + buffer.count
            line(buffer[buffer.startIndex..<buffer.endIndex], end: end, terminated: false)
        }
        return result
    }
}
