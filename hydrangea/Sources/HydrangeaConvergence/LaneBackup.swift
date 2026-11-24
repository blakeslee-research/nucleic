import Foundation
import HydrangeaCore
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One verified pre-image a follower set aside before changing a path (D6).
public struct LaneBackupRecord: Codable, Sendable, Equatable {
    /// The lane path that was preserved.
    public var path: String
    /// The per-call directory under the backup root (`<ms>-<opSeq>-<uuid8>`); the copy is at
    /// `<directory>/<path>`.
    public var directory: String
    public var kind: LaneEntry.Kind
    /// SHA-256 of the copy (a symlink: of its target), read back after the copy was renamed home.
    public var digest: String
    public var size: UInt64
    /// What `lstat` said of the source when it was copied, so a retry can tell an unchanged file.
    public var sourceMtime: TimeInterval

    /// Where the copy is, relative to the backup root.
    public var location: String { "\(directory)/\(path)" }
}

/// Why a pre-image could not be preserved. Nothing at the path is changed when this is thrown.
public enum LaneBackupError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The local copy could not be read (lstat, open, read or readlink failed with this errno).
    case unreadable(Int32)
    /// The local copy's bytes live in the cloud (`SF_DATALESS`): never read, so never copied.
    case dataless
    /// A directory stands where the lane has a file or a symlink.
    case directoryInTheWay
    /// Something that is neither a file, a symlink nor a directory (a FIFO, a socket) is there.
    case notAFile
    /// The copy could not be written (mkdir, create, write, fsync or rename failed with this errno).
    case writeFailed(Int32)
    /// The copy read back to a different digest than what was copied.
    case verifyMismatch

    public var errno: Int32? {
        switch self {
        case .unreadable(let code), .writeFailed(let code): return code
        case .dataless, .directoryInTheWay, .notAFile, .verifyMismatch: return nil
        }
    }

    public var description: String {
        switch self {
        case .unreadable(let code): return "local copy unreadable (\(Self.text(code)))"
        case .dataless: return "local copy is dataless (its bytes are in the cloud); not read"
        case .directoryInTheWay: return "a directory stands at the path"
        case .notAFile: return "something that is not a file or a symlink stands at the path"
        case .writeFailed(let code): return "backup could not be written (\(Self.text(code)))"
        case .verifyMismatch: return "backup did not read back to what was copied"
        }
    }

    private static func text(_ code: Int32) -> String {
        "\(String(cString: strerror(code))), errno \(code)"
    }
}

/// An apply a follower would not make (D6, owner decision 2026-10-26): the pre-image of `path`
/// could not be backed up, or the change itself failed. The lane holds its cursor before
/// `opSeq` (a reset: holds the reset) and retries on every frame until the apply goes through
/// or an operator discards it (`LaneReplica.discardBlockedApply()`).
public struct LaneApplyBlock: Codable, Sendable, Equatable {
    public var path: String
    /// The op that could not apply, or the reset's position when `reset` is set.
    public var opSeq: UInt64
    public var reason: String
    public var errno: Int32?
    /// When the lane first blocked on this path and op (kept across retries and relaunches).
    public var since: Date
    /// Blocked inside a reset: nothing the reset changes was changed (or, in its second phase,
    /// every pre-image it changed is in its backup).
    public var reset: Bool

    public init(
        path: String, opSeq: UInt64, reason: String, errno: Int32? = nil, since: Date = Date(),
        reset: Bool = false
    ) {
        self.path = path
        self.opSeq = opSeq
        self.reason = reason
        self.errno = errno
        self.since = since
        self.reset = reset
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, S5): `path` is a peer's (an op's) and `reason` may name it again (an error's
    /// text): both escaped and bounded (`HydrangeaPathBytes.printable`), so a name holding a newline or a terminal
    /// sequence cannot forge a line. A reason already escaped is escaped once more (its backslashes doubled): safe.
    public var logLine: String {
        "apply blocked at \(reset ? "reset " : "op ")\(opSeq) on \(HydrangeaPathBytes.printable(path)): "
            + "\(HydrangeaPathBytes.printable(reason, limit: 300))"
            + " (since \(Int(since.timeIntervalSince1970)))"
    }
}

/// What `LaneReplica.prepare` found and kept before a path changed.
struct LanePrepared {
    /// What was at the path; nil when nothing was.
    var status: LaneFileStatus?
    /// The pre-image set aside, when one was needed.
    var backup: LaneBackupRecord?
}

/// A reset's second phase in progress (`<stateRoot>/apply-intent.json`): written after every
/// backup the reset needs verified and before the first change, removed once `lane.json` holds
/// the reset's result. One left over at open means the reset stopped half-way.
public struct LaneApplyIntent: Codable, Sendable, Equatable {
    public var epoch: UInt64
    public var opSeq: UInt64
    public var manifestID: String
    /// The backup directories holding the reset's pre-images, relative to the backup root.
    public var backups: [String]
    public var started: Date

    public init(epoch: UInt64, opSeq: UInt64, manifestID: String, backups: [String], started: Date) {
        self.epoch = epoch
        self.opSeq = opSeq
        self.manifestID = manifestID
        self.backups = backups
        self.started = started
    }
}

/// The verified pre-image writer (D6), shared by a follower's backups and its parked edits: every
/// call gets its own directory, the copy is streamed and hashed in pieces, made durable, renamed
/// home and read back, so a record that comes back is a copy that is really there.
public enum LaneBackup {
    /// The largest piece read or written at once.
    public static let pieceBytes = 1 << 20

    /// Copies what is at `<treeRoot>/<path>` to `<backupRoot>/<ms>-<opSeq>-<uuid8>/<path>`.
    /// Two calls never share a directory, so two pre-images of one path are both kept.
    public static func preserve(
        path: String, from treeRoot: URL, into backupRoot: URL, opSeq: UInt64,
        fileSystem fs: any LaneFileSystem = LiveLaneFileSystem(), now: Date = Date()
    ) throws -> LaneBackupRecord {
        let source = treeRoot.appendingPathComponent(path).path
        let status = try inspect(source, fileSystem: fs)
        // Read the symlink before anything is created: a failure leaves no empty directory.
        var target: String?
        if status.kind == .symlink {
            do { target = try fs.readlink(source) } catch { throw unreadable(error) }
        }
        let directory = try makeCallDirectory(in: backupRoot, opSeq: opSeq, now: now, fileSystem: fs)
        let callRoot = backupRoot.appendingPathComponent(directory)
        do {
            let destination = callRoot.appendingPathComponent(path)
            try makeParents(of: path, under: callRoot, fileSystem: fs)
            // h3-sdk-fix-5-q1: the copy's folder cut at 0x2F BYTES, as `makeParents` cuts (corelibs' URL path API cuts at
            // clusters, so for `a/\u{301}b` the temp went to the call directory and the sync below synced another
            // folder). Every write here stays BY PATH through the seam: see the note on the final write in the report
            // h3-sdk-fix-5-q1 (what a descriptor walk would need).
            let folder = HydrangeaPathBytes.parent(destination.path) ?? callRoot.path
            let temp = folder + "/.lane-backup-\(UUID().uuidString.prefix(8))"
            let digest: String
            let size: UInt64
            if let target {
                do { try fs.createSymbolicLink(temp, target: target) } catch { throw written(error) }
                do { try fs.rename(temp, to: destination.path) } catch {
                    try? fs.remove(temp)
                    throw written(error)
                }
                let back: String
                do { back = try fs.readlink(destination.path) } catch { throw LaneBackupError.verifyMismatch }
                guard back == target else { throw LaneBackupError.verifyMismatch }
                digest = HydrangeaLaneKey.digest(Data(target.utf8))
                size = UInt64(target.utf8.count)
            } else {
                let copied: (digest: String, size: UInt64)
                do {
                    copied = try copy(source, to: temp, permissions: status.permissions, fileSystem: fs)
                } catch {
                    try? fs.remove(temp)
                    throw error
                }
                digest = copied.digest
                size = copied.size
                do { try fs.rename(temp, to: destination.path) } catch {
                    try? fs.remove(temp)
                    throw written(error)
                }
                syncDirectory(folder)
                let back: String
                do { back = try self.digest(of: destination.path, fileSystem: fs) } catch {
                    throw LaneBackupError.verifyMismatch
                }
                guard back == digest else { throw LaneBackupError.verifyMismatch }
            }
            return LaneBackupRecord(
                path: path, directory: directory, kind: target == nil ? .file : .symlink,
                digest: digest, size: size, sourceMtime: status.mtime)
        } catch {
            // A copy that did not verify is no backup: leave nothing that looks like one.
            try? FileManager.default.removeItem(at: callRoot)
            throw error
        }
    }

    /// What is at `path`, as far as a backup goes: a file or a symlink, or the reason it cannot
    /// be preserved.
    static func inspect(_ path: String, fileSystem fs: any LaneFileSystem) throws -> LaneFileStatus {
        let status: LaneFileStatus
        do { status = try fs.lstat(path) } catch { throw unreadable(error) }
        switch status.kind {
        case .directory: throw LaneBackupError.directoryInTheWay
        case .other: throw LaneBackupError.notAFile
        case .regular, .symlink: break
        }
        if status.dataless { throw LaneBackupError.dataless }
        return status
    }

    /// SHA-256 of the file at `path`, read in pieces of at most `pieceBytes` (never loaded whole).
    public static func digest(of path: String, fileSystem fs: any LaneFileSystem) throws -> String {
        let reader: any LaneFileReader
        do { reader = try fs.open(path) } catch { throw unreadable(error) }
        defer { reader.close() }
        var hasher = HydrangeaLaneKey.StreamingDigest()
        while true {
            let piece: Data
            do { piece = try reader.read(upTo: pieceBytes) } catch { throw unreadable(error) }
            if piece.isEmpty { break }
            hasher.update(piece)
        }
        return hasher.finalize()
    }

    /// The per-call directory: `mkdir` is exclusive, so a name already taken is never shared.
    private static func makeCallDirectory(
        in backupRoot: URL, opSeq: UInt64, now: Date, fileSystem fs: any LaneFileSystem
    ) throws -> String {
        try? FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        let ms = Int(now.timeIntervalSince1970 * 1000)
        var attempt = 0
        while true {
            attempt += 1
            let name = "\(ms)-\(opSeq)-\(UUID().uuidString.prefix(8).lowercased())"
            do {
                try fs.createDirectory(backupRoot.appendingPathComponent(name).path)
                return name
            } catch let failure as LaneFileError where failure.code == EEXIST && attempt < 8 {
                continue
            } catch {
                throw written(error)
            }
        }
    }

    /// h3-sdk-fix-4-p1 (review 10 S2-9, lane review 2 S5-4): the folders above `path` in the call's directory, cut at
    /// 0x2F BYTES (as `HydrangeaPathBytes.components` cuts; written out here, this file does not import that module).
    /// A `Character` split kept `l\u{600}/a` or `a/\u{301}b` as one "component", so its single-level `mkdir` failed
    /// and the backup blocked the lane. Each one is made through the seam when missing; one that is there must be a
    /// real directory by `lstat` (no link followed), else the backup fails (`ENOTDIR`) rather than write through it.
    /// Everything here is below a call directory this backup has just made exclusively under the node's own backup
    /// root.
    private static func makeParents(
        of path: String, under callRoot: URL, fileSystem fs: any LaneFileSystem
    ) throws {
        let parts = path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }.dropLast()
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            throw LaneBackupError.writeFailed(EINVAL)
        }
        var current = callRoot.path
        for component in parts {
            current += "/" + component
            let status: LaneFileStatus
            do {
                status = try fs.lstat(current)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                do { try fs.createDirectory(current) } catch { throw written(error) }
                continue
            } catch {
                throw written(error)
            }
            guard status.kind == .directory else { throw LaneBackupError.writeFailed(ENOTDIR) }
        }
    }

    /// Streams `source` into a new `temp` (created exclusively), hashing what it reads, and makes
    /// it durable. Returns the digest and the byte count of what was copied.
    private static func copy(
        _ source: String, to temp: String, permissions: UInt16, fileSystem fs: any LaneFileSystem
    ) throws -> (String, UInt64) {
        let reader: any LaneFileReader
        do { reader = try fs.open(source) } catch { throw unreadable(error) }
        defer { reader.close() }
        // Owner-readable and -writable whatever the source's mode, so the copy can be filled
        // and later restored; the rest of the mode (the executable bits) is kept.
        let mode = (permissions & 0o777) | 0o600
        do {
            try fs.createFile(temp, contents: Data(), permissions: 0o600, exclusive: true)
        } catch {
            throw written(error)
        }
        let fd = Foundation.open(temp, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw LaneBackupError.writeFailed(errno) }
        defer { _ = Foundation.close(fd) }
        var hasher = HydrangeaLaneKey.StreamingDigest()
        var total: UInt64 = 0
        while true {
            let piece: Data
            do { piece = try reader.read(upTo: pieceBytes) } catch { throw unreadable(error) }
            if piece.isEmpty { break }
            hasher.update(piece)
            total += UInt64(piece.count)
            var offset = 0
            while offset < piece.count {
                let wrote = piece.withUnsafeBytes { raw -> Int in
                    Foundation.write(fd, raw.baseAddress! + offset, piece.count - offset)
                }
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw LaneBackupError.writeFailed(errno)
                }
                offset += wrote
            }
        }
        guard fchmod(fd, mode_t(mode)) == 0, fsync(fd) == 0 else {
            throw LaneBackupError.writeFailed(errno)
        }
        return (hasher.finalize(), total)
    }

    /// Best effort: the rename that put the copy home survives a power loss.
    private static func syncDirectory(_ path: String) {
        let fd = Foundation.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        _ = Foundation.close(fd)
    }

    private static func unreadable(_ error: Error) -> LaneBackupError {
        if let error = error as? LaneBackupError { return error }
        return .unreadable((error as? LaneFileError)?.code ?? EIO)
    }

    private static func written(_ error: Error) -> LaneBackupError {
        if let error = error as? LaneBackupError { return error }
        return .writeFailed((error as? LaneFileError)?.code ?? EIO)
    }
}
