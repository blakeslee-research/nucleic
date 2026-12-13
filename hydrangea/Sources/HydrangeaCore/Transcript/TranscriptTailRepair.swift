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

/// Settles a transcript's append boundary before a writer extends it (incident S1, D7). A crash
/// mid-append leaves final bytes without an LF; appending after them glues the next event onto
/// the torn line. Run only by `TranscriptWriter.init(appendingTo:)` — readers stay pure and skip a
/// torn tail on their own.
///
/// - The file ends with LF (or is empty): nothing to do.
/// - The final unterminated line decodes (the event, or line 0 as the header): the missing LF is
///   appended, so the line keeps its place in history.
/// - It does not decode: its bytes are copied to `<name>.torn-<offset>-<UTC>.bin` beside the
///   transcript (file and directory fsynced), then the transcript is truncated to just after its
///   last LF and fsynced. If the copy cannot be made, the transcript is left byte-identical and
///   the error thrown.
/// - An undecodable line 0 with no LF anywhere is never truncated (that would empty the chat).
public enum TranscriptTailRepair {
    public struct Report: Sendable, Equatable {
        public enum Action: Sendable, Equatable {
            /// The file already ended on a line boundary.
            case none
            /// The final line decoded; its LF was appended.
            case appendedNewline
            /// The torn bytes were moved to `quarantine` and the transcript truncated.
            case quarantined(URL)
            /// The torn bytes are line 0 and do not decode as a header; nothing was changed.
            case refusedHeader
        }

        public let action: Action
        /// Offset of the first byte after the last LF (where the torn tail starts).
        public let tailOffset: Int
        public let tailLength: Int

        public init(action: Action, tailOffset: Int, tailLength: Int) {
            self.action = action
            self.tailOffset = tailOffset
            self.tailLength = tailLength
        }
    }

    public enum FaultPoint: Sendable, Equatable {
        case afterQuarantineCreate
        case afterQuarantineWrite
        case afterQuarantineSync
        case beforeTruncate
    }

    /// Test seam: throw from a point to simulate ENOSPC/EIO there. Task-local, so a hook only sees
    /// the repairs its own test runs.
    @TaskLocal static var faultHook: (@Sendable (FaultPoint) throws -> Void)?

    public struct RepairError: Error, Equatable, CustomStringConvertible {
        public let operation: String
        public let code: Int32

        public var description: String { "\(operation) failed (errno \(code))" }
    }

    @discardableResult
    public static func repair(url: URL, now: Date = Date()) throws -> Report {
        // Opened without following a link at the name; a link or special file throws here and
        // nothing is read, appended or truncated through it.
        let handle = try TranscriptFileOpen.openExisting(url, .update)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        guard size > 0 else { return Report(action: .none, tailOffset: 0, tailLength: 0) }
        try handle.seek(toOffset: UInt64(size - 1))
        guard let last = try handle.read(upToCount: 1), last.first != 0x0A else {
            return Report(action: .none, tailOffset: size, tailLength: 0)
        }

        let tailOffset = try offsetAfterLastNewline(handle, size: size)
        try handle.seek(toOffset: UInt64(tailOffset))
        let tail = try handle.readToEnd() ?? Data()
        var content = tail[...]
        if content.last == 0x0D { content = content.dropLast() }

        let decoder = TranscriptLineDecoder()
        let decodable: Bool
        if tailOffset == 0 {
            decodable = (try? decoder.decodeHeader(Data(content))) != nil
        } else {
            decodable = decoder.classify(Data(content)).event != nil
        }
        if decodable {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0x0A]))
            try handle.synchronize()
            return Report(action: .appendedNewline, tailOffset: tailOffset, tailLength: tail.count)
        }
        guard tailOffset > 0 else {
            return Report(action: .refusedHeader, tailOffset: 0, tailLength: tail.count)
        }

        let quarantine = quarantineURL(for: url, tailOffset: tailOffset, now: now)
        try writeQuarantine(tail, to: quarantine)
        try faultHook?(.beforeTruncate)
        try handle.truncate(atOffset: UInt64(tailOffset))
        try handle.synchronize()
        return Report(action: .quarantined(quarantine), tailOffset: tailOffset, tailLength: tail.count)
    }

    /// `transcript.jsonl` → `transcript.torn-<offset>-<yyyyMMdd'T'HHmmss'Z'>.bin` in the same
    /// directory.
    static func quarantineURL(for url: URL, tailOffset: Int, now: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let base = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent(
            "\(base).torn-\(tailOffset)-\(formatter.string(from: now)).bin", isDirectory: false)
    }

    /// One log line for a repair that changed something (the writer's caller logs).
    public static func notice(_ report: Report, for url: URL) {
        let path = url.path
        let offset = report.tailOffset
        let length = report.tailLength
        switch report.action {
        case .none:
            return
        case .appendedNewline:
            transcriptLog.notice(
                "Transcript tail repair \(path, privacy: .public): final line at byte \(offset) decoded; appended its missing LF")
        case .quarantined(let quarantine):
            let saved = quarantine.lastPathComponent
            transcriptLog.notice(
                "Transcript tail repair \(path, privacy: .public): \(length) torn byte(s) at \(offset) saved to \(saved, privacy: .public); truncated to the last complete line")
        case .refusedHeader:
            transcriptLog.error(
                "Transcript tail repair \(path, privacy: .public): line 0 has no LF and does not decode; left untouched")
        }
    }

    private static func offsetAfterLastNewline(_ handle: FileHandle, size: Int) throws -> Int {
        let window = 64 * 1024
        var upper = size
        while upper > 0 {
            let lower = max(0, upper - window)
            try handle.seek(toOffset: UInt64(lower))
            let chunk = try handle.read(upToCount: upper - lower) ?? Data()
            if let newline = chunk.lastIndex(of: 0x0A) {
                return lower + chunk.distance(from: chunk.startIndex, to: newline) + 1
            }
            upper = lower
        }
        return 0
    }

    /// Create (never over an existing file), write, fsync file, fsync directory. On any failure
    /// the partial copy is removed and the error rethrown before the transcript is touched. The
    /// removal unlinks the entry at the (predictable) name only when it is a regular file or a
    /// link; a directory or FIFO swapped in there meanwhile is left alone, never recursed into.
    private static func writeQuarantine(_ bytes: Data, to url: URL) throws {
        let name = url.lastPathComponent
        // O_CREAT|O_EXCL|O_NOFOLLOW: the name holds nothing, else this fails (a link or file
        // planted at the predictable name is never written through, never opened).
        let file: FileHandle
        do {
            file = try TranscriptFileOpen.createExclusive(url, mode: 0o600)
        } catch {
            throw RepairError(operation: "create \(name)", code: 0)
        }
        var created = true
        defer {
            if created { TranscriptFileOpen.removeFileOrLinkEntry(url) }
        }
        do {
            try faultHook?(.afterQuarantineCreate)
            try file.write(contentsOf: bytes)
            try faultHook?(.afterQuarantineWrite)
            try file.synchronize()
            try faultHook?(.afterQuarantineSync)
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
        try syncDirectory(url.deletingLastPathComponent())
        created = false
    }

    private static func syncDirectory(_ dir: URL) throws {
        #if os(Windows)
        // NTFS persists the directory entry with the file's metadata; there is no directory fsync.
        #else
        // Directory-only, no-follow, non-blocking (a FIFO swapped in at the path fails the open
        // instead of hanging it). A filesystem that cannot fsync a directory (EINVAL/ENOTSUP)
        // still has the file fsynced.
        do {
            try TranscriptFileOpen.syncDirectory(dir)
        } catch let failure as TranscriptFileOpen.DirectorySyncFailure {
            throw RepairError(operation: failure.operation, code: failure.code)
        }
        #endif
    }
}
