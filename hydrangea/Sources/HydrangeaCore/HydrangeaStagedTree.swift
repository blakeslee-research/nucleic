import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
// @preconcurrency as in `HydrangeaCrypto.swift`: swift-crypto's types are not all marked Sendable.
@preconcurrency import Crypto
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The staged half of a capture, read without ever writing the repository's real index (the index round, D-IDX-1 to
/// D-IDX-3): git's `write-tree` has no read-only mode (it takes `index.lock` on every call and may replace the index),
/// so the capture reads the real index's bytes itself, checks them itself (git checks only the header, never the
/// trailing hash), and hands `write-tree` a copy of exactly those bytes.
///
/// Also the one predicate both the capture and the restores use for an empty staged tree that stands for an index that
/// was not really there: empty beside a non-empty HEAD tree and a non-empty working-files tree.
package enum HydrangeaStagedTree {
    private static let emptyTreeSHA1 = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    private static let emptyTreeSHA256 = "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"

    /// True for exactly git's empty tree in either object format.
    package static func isEmptyTree(_ id: String) -> Bool {
        id == emptyTreeSHA1 || id == emptyTreeSHA256
    }

    /// The empty tree of the object format whose ids have `length` hex digits (40: SHA-1, 64: SHA-256); nil otherwise.
    package static func emptyTree(forObjectIDHexLength length: Int) -> String? {
        switch length {
        case 40: return emptyTreeSHA1
        case 64: return emptyTreeSHA256
        default: return nil
        }
    }

    /// An empty staged tree beside a non-empty working-files tree and a non-empty HEAD tree: the shape an index that was
    /// emptied or lost leaves, recorded and restored as "index unavailable", never as an empty staged state. An empty
    /// index beside an empty work tree (everything deleted) or on an empty HEAD tree is a real empty staged state.
    ///
    /// Limit: the root lane refuses on every tick while the root checkout's index is missing or deliberately emptied
    /// beside a non-empty HEAD, and the periodic pass leaves no diagnostic.
    package static func standsForUnavailableIndex(staged: String, worktree: String, headTree: String) -> Bool {
        isEmptyTree(staged) && !isEmptyTree(worktree) && !isEmptyTree(headTree)
    }

    // MARK: - The checked read of the real index

    /// The largest index read (512 MiB, the app guard's limit for its checked copy); a larger one is refused.
    static let stagedCopyLimit = 512 << 20

    #if DEBUG
    /// Tests only: runs before the second and the third read of the index (`attempt` is 2 or 3). Task-local.
    @TaskLocal static var testBeforeIndexReread: (@Sendable (_ attempt: Int) async -> Void)? = nil
    #endif

    /// What ``checkIndexBytes(_:hashLength:)`` says about an index file's bytes.
    enum IndexBytesCheck: Equatable {
        case intact
        case damaged(String)
    }

    /// What ``readIndex(atPath:hashLength:)`` hands back: bytes that passed the checks, or "no file there".
    enum IndexRead: Equatable {
        case bytes([UInt8])
        case missing
    }

    /// The checks, in this order: the trailer length (20 or 32), the size floor (header and trailer), the `DIRC`
    /// signature, the version (2, 3 or 4), the entry count against the bytes there are (every entry holds at least 40
    /// bytes of stat data, its object id and 2 bytes of flags), and the trailing hash of everything before it. An
    /// all-zero trailer is accepted: it is git's `index.skipHash` form (`feature.manyFiles` sets it), which the app's
    /// guard accepts the same way. Pure.
    static func checkIndexBytes(_ bytes: [UInt8], hashLength: Int) -> IndexBytesCheck {
        guard hashLength == 20 || hashLength == 32 else { return .damaged("format") }
        guard bytes.count >= 12 + hashLength else { return .damaged("short") }
        guard bytes[0] == 0x44, bytes[1] == 0x49, bytes[2] == 0x52, bytes[3] == 0x43 else {
            return .damaged("signature")
        }
        let version = bigEndian32(bytes, at: 4)
        guard version == 2 || version == 3 || version == 4 else { return .damaged("version") }
        let entries = Int(bigEndian32(bytes, at: 8))
        guard entries * (42 + hashLength) <= bytes.count - 12 - hashLength else { return .damaged("entries") }
        let bodyEnd = bytes.count - hashLength
        let trailer = bytes[bodyEnd...]
        if trailer.allSatisfy({ $0 == 0 }) { return .intact }
        let body = bytes[..<bodyEnd]
        let digest: [UInt8] =
            hashLength == 20 ? Array(Insecure.SHA1.hash(data: body)) : Array(SHA256.hash(data: body))
        guard digest.elementsEqual(trailer) else { return .damaged("checksum") }
        return .intact
    }

    /// Reads the index at `path` whole through one descriptor and checks it, without writing anything or taking any
    /// lock. Up to three reads: at once, after 10 ms, after 50 ms. A read whose file was replaced, grew or shrank while
    /// it was read (device, inode, size, modification and change times compared between two `fstat`s of the
    /// descriptor, and the bytes read against the size), or whose bytes fail the checks, is read again. No file at
    /// `path` on all three reads is `.missing`; a file that is there on any read and never whole and intact throws.
    /// A link at `path`, a directory, a FIFO or any other non-regular file, an open error other than "no such file",
    /// and a file over ``stagedCopyLimit`` throw at once. Cancellation during a pause throws.
    static func readIndex(atPath path: String, hashLength: Int) async throws -> IndexRead {
        var sawFile = false
        var lastReason = "missing"
        for attempt in 1...3 {
            if attempt > 1 {
                try await Task.sleep(nanoseconds: attempt == 2 ? 10_000_000 : 50_000_000)
                #if DEBUG
                if let hook = testBeforeIndexReread { await hook(attempt) }
                #endif
            }
            switch try readOnce(atPath: path, hashLength: hashLength) {
            case .whole(let bytes):
                return .bytes(bytes)
            case .absent:
                continue
            case .unsettled(let reason):
                sawFile = true
                lastReason = reason
            }
        }
        guard sawFile else { return .missing }
        throw unreadable("the index could not be read whole: \(lastReason)")
    }

    /// Writes `bytes` to a NEW file at `path` (`O_CREAT | O_EXCL | O_NOFOLLOW`, mode 0600) and closes it; any failure
    /// throws (the caller removes what is there). Never opens an existing file.
    static func writeCopy(_ bytes: [UInt8], to path: String) throws {
        #if os(Windows)
        guard !FileManager.default.fileExists(atPath: path),
            FileManager.default.createFile(atPath: path, contents: Data(bytes))
        else { throw unreadable("the copy could not be written") }
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw unreadable("the copy could not be created (errno \(errno))") }
        var written = 0
        var failure: Int32 = 0
        bytes.withUnsafeBytes { buffer in
            while written < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + written, buffer.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                written += count
            }
        }
        let closed = close(descriptor)
        guard failure == 0, closed == 0 else {
            throw unreadable("the copy could not be written (errno \(failure != 0 ? failure : errno))")
        }
        #endif
    }

    // MARK: - Private

    private enum Attempt {
        case whole([UInt8])
        case absent
        case unsettled(String)
    }

    private static func unreadable(_ reason: String) -> GitError {
        GitError.commandFailed(command: "git write-tree", status: 128, stderr: "hydrangea: \(reason)\n")
    }

    private static func bigEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    /// One read. `.absent` only for "no such file"; `.unsettled` for a file that moved during the read or whose bytes
    /// fail the checks; every other failure throws.
    private static func readOnce(atPath path: String, hashLength: Int) throws -> Attempt {
        #if os(Windows)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .absent }
        guard !isDirectory.boolValue, let before = try? FileManager.default.attributesOfItem(atPath: path),
            before[.type] as? FileAttributeType == .typeRegular
        else { throw unreadable("the index is not a regular file") }
        guard let size = (before[.size] as? NSNumber)?.intValue, size >= 0, size <= stagedCopyLimit else {
            throw unreadable("the index is larger than \(stagedCopyLimit) bytes")
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let after = try? FileManager.default.attributesOfItem(atPath: path),
            (after[.size] as? NSNumber)?.intValue == size, data.count == size,
            after[.modificationDate] as? Date == before[.modificationDate] as? Date
        else { return .unsettled("changed") }
        let bytes = [UInt8](data)
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return .absent }
            throw unreadable("the index could not be opened (errno \(code))")
        }
        defer { _ = close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0 else { throw unreadable("the index could not be read (errno \(errno))") }
        guard UInt32(before.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
            throw unreadable("the index is not a regular file")
        }
        guard before.st_size >= 0, before.st_size <= off_t(stagedCopyLimit) else {
            throw unreadable("the index is larger than \(stagedCopyLimit) bytes")
        }
        let size = Int(before.st_size)
        // One byte more than the size: a file that grew during the read is seen as such.
        var bytes = [UInt8](repeating: 0, count: size + 1)
        var filled = 0
        var failure: Int32 = 0
        bytes.withUnsafeMutableBytes { buffer in
            while filled < buffer.count {
                let count = read(descriptor, buffer.baseAddress! + filled, buffer.count - filled)
                if count < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                if count == 0 { return }
                filled += count
            }
        }
        guard failure == 0 else { throw unreadable("the index could not be read (errno \(failure))") }
        var after = stat()
        guard fstat(descriptor, &after) == 0 else { throw unreadable("the index could not be read (errno \(errno))") }
        guard filled == size, sameFile(before, after) else { return .unsettled("changed") }
        bytes.removeLast()
        #endif
        switch checkIndexBytes(bytes, hashLength: hashLength) {
        case .intact: return .whole(bytes)
        case .damaged(let reason): return .unsettled(reason)
        }
    }

    #if !os(Windows)
    /// The same file, unchanged between two `fstat`s of one descriptor: device, inode, size, modification and change
    /// times to the nanosecond.
    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        #if canImport(Darwin)
        let times =
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        #else
        let times =
            a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec
            && a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
        #endif
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size && times
    }
    #endif
}
