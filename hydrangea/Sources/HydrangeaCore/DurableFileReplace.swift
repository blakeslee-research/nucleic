import Foundation
import HydrangeaProtocol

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
/// Windows has no `fsync` and its CRT `rename` refuses an existing destination, so the publish is
/// `MoveFileExW(REPLACE_EXISTING | WRITE_THROUGH)` (``WindowsAtomicMove``) and the directory sync
/// is skipped. Not compiled or run by the Linux/Darwin suites.
public enum DurableFileReplace {
    /// Where a test may fail the replacement. Task-local, so a hook only sees the replacements its
    /// own test runs.
    public enum FaultPoint: Sendable, Equatable {
        /// The writer closure returned; nothing is synced yet.
        case afterStage
        /// The stage is fsynced and closed.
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

    private static func createStage(for url: URL) throws -> (URL, FileHandle) {
        let fm = FileManager.default
        let staged = stagingURL(for: url)
        var attributes: [FileAttributeKey: Any]?
        if let mode = (try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions] {
            attributes = [.posixPermissions: mode]
        }
        guard fm.createFile(atPath: staged.path, contents: nil, attributes: attributes) else {
            throw SyscallError(operation: "create \(staged.lastPathComponent)", code: errno)
        }
        do {
            return (staged, try FileHandle(forWritingTo: staged))
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    /// fsync (checked) and close the stage, then publish it. A throw from here means the stage
    /// may already be gone (published); ``abandonStage(_:staged:)`` only removes what is left.
    private static func finishStage(
        _ handle: FileHandle, staged: URL, over url: URL, backup: Backup?
    ) throws {
        try faultHook?(.afterStage)
        try handle.synchronize()
        try handle.close()
        try faultHook?(.afterFsync)
        try publish(staged: staged, over: url, backup: backup)
    }

    private static func abandonStage(_ handle: FileHandle, staged: URL) {
        try? handle.close()
        try? FileManager.default.removeItem(at: staged)
    }

    /// Rename an already-complete `source` over `destination` with the same guarantees (and the
    /// same optional backup) as ``replace(at:backup:writing:)``. `source` must have been synced by
    /// whoever wrote it. On a failure before the rename `source` is left where it was.
    public static func moveOver(from source: URL, to destination: URL, backup: Backup? = nil) throws {
        try publish(staged: source, over: destination, backup: backup)
    }

    /// The stage for `url`: a dot-prefixed, uniquely named sibling.
    static func stagingURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
    }

    private static func publish(staged: URL, over destination: URL, backup: Backup?) throws {
        var newBackup: URL?
        if let backup {
            newBackup = try preserve(destination, differingFrom: staged, label: backup.label)
            if newBackup != nil { try faultHook?(.afterBackup) }
        }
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

    /// Link (else copy) the destination to a fresh backup name when it exists and differs from
    /// `staged`. Returns the backup, or nil when there was nothing to keep.
    private static func preserve(
        _ destination: URL, differingFrom staged: URL, label: String
    ) throws -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path), !contentsEqual(destination, staged) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        let backup = destination.deletingLastPathComponent().appendingPathComponent(
            backupPrefix(of: destination, label: label) + formatter.string(from: Date()),
            isDirectory: false)
        try? fm.removeItem(at: backup)
        do {
            try fm.linkItem(at: destination, to: backup)
        } catch {
            try fm.copyItem(at: destination, to: backup)
        }
        return backup
    }

    /// Drop every backup but `keep`. With no new backup (the destination matched, or was absent)
    /// the earlier one is the latest there is and stays.
    private static func pruneBackups(of destination: URL, label: String, keeping keep: URL?) {
        guard let keep else { return }
        let fm = FileManager.default
        let directory = destination.deletingLastPathComponent()
        let prefix = backupPrefix(of: destination, label: label)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(prefix) && name != keep.lastPathComponent {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func contentsEqual(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let sizeA = (try? fm.attributesOfItem(atPath: a.path))?[.size] as? NSNumber,
              let sizeB = (try? fm.attributesOfItem(atPath: b.path))?[.size] as? NSNumber,
              sizeA == sizeB,
              let first = try? FileHandle(forReadingFrom: a),
              let second = try? FileHandle(forReadingFrom: b)
        else { return false }
        defer { try? first.close(); try? second.close() }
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
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { throw SyscallError(operation: "open directory", code: errno) }
        defer { _ = close(fd) }
        // A filesystem that cannot fsync a directory (EINVAL/ENOTSUP) still has the file fsynced.
        if fsync(fd) != 0, errno != EINVAL, errno != ENOTSUP {
            throw SyscallError(operation: "fsync directory", code: errno)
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
        let handle = try FileHandle(forReadingFrom: url)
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
