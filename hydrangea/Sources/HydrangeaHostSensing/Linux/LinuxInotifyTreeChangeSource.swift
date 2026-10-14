#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol

/// The Linux `HydrangeaTreeChangeSource` (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md S1):
/// one inotify instance per watch, with a watch on every directory of the tree because inotify is
/// not recursive. A directory created or moved in is watched as it appears, and the files already
/// in it are reported as created, so nothing written between its creation and its watch is lost.
///
/// A kernel queue overflow, or running out of watches (`max_user_watches`), yields one `.rescan`:
/// the node then treats the whole tree as changed. `.git/` is never watched or reported.
public final class LinuxInotifyTreeChangeSource: HydrangeaTreeChangeSource, Sendable {
    public init() {}

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        let (stream, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream()
        let watch = LinuxInotifyTreeWatch(root: root, continuation: continuation)
        continuation.onTermination = { _ in watch.cancel() }
        watch.start()
        return stream
    }
}

/// One tree's watch. Its reader thread owns the descriptor and the directory map; `cancel` only
/// raises a flag the thread polls, so the descriptor is closed by the thread that reads it.
final class LinuxInotifyTreeWatch: @unchecked Sendable {
    private static let mask = UInt32(
        IN_CREATE | IN_DELETE | IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_MOVED_FROM
            | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW)
    private static let eventHeaderBytes = 16

    private let root: String
    private let continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation
    private let lock = NSLock()
    private var cancelled = false
    private var fd: Int32 = -1
    /// Watch descriptor → directory, relative to the root ("" is the root).
    private var directories: [Int32: String] = [:]

    init(root: String, continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation) {
        self.root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        self.continuation = continuation
    }

    func start() {
        fd = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard fd >= 0 else {
            continuation.yield([.rescan])
            continuation.finish()
            return
        }
        var overflowed = false
        _ = addTree("", overflowed: &overflowed, reportingContents: false)
        if overflowed { continuation.yield([.rescan]) }
        let thread = Thread { [self] in self.run() }
        thread.name = "hydrangea.inotify"
        thread.start()
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func run() {
        defer {
            close(fd)
            continuation.finish()
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !isCancelled {
            var pollfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollfd, 1, 100)
            if ready < 0, errno != EINTR { return }
            guard ready > 0 else { continue }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                return
            }
            let batch = parse(buffer, count: count)
            if !batch.isEmpty { continuation.yield(batch) }
        }
    }

    /// One `read`'s worth of kernel records as changes. Internal for the overflow test.
    func parse(_ buffer: [UInt8], count: Int) -> [HydrangeaTreeChange] {
        var changes: [HydrangeaTreeChange] = []
        var seen = Set<HydrangeaTreeChange>()
        var rescan = false
        func emit(_ change: HydrangeaTreeChange) {
            if seen.insert(change).inserted { changes.append(change) }
        }
        buffer.withUnsafeBytes { bytes in
            var offset = 0
            while offset + Self.eventHeaderBytes <= count {
                let wd = bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                let mask = bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
                let length = Int(bytes.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self))
                let nameStart = offset + Self.eventHeaderBytes
                offset = nameStart + length
                if mask & UInt32(IN_Q_OVERFLOW) != 0 { rescan = true; continue }
                if mask & UInt32(IN_IGNORED) != 0 { directories[wd] = nil; continue }
                guard let directory = directories[wd] else { continue }
                if mask & UInt32(IN_DELETE_SELF | IN_MOVE_SELF) != 0 {
                    // The root itself went away or moved: nothing under it can be trusted.
                    if directory.isEmpty { rescan = true }
                    continue
                }
                guard length > 0 else { continue }
                let nameBytes = UnsafeRawBufferPointer(rebasing: bytes[nameStart..<nameStart + length])
                let name = String(decoding: nameBytes.prefix { $0 != 0 }, as: UTF8.self)
                guard !name.isEmpty else { continue }
                let path = directory.isEmpty ? name : directory + "/" + name
                if HydrangeaTreeChange.isGitInternal(path) { continue }
                let isDirectory = mask & UInt32(IN_ISDIR) != 0
                if isDirectory, mask & UInt32(IN_CREATE | IN_MOVED_TO) != 0 {
                    var overflowed = false
                    for created in addTree(path, overflowed: &overflowed, reportingContents: true) {
                        emit(HydrangeaTreeChange(path: created, kind: .created))
                    }
                    if overflowed { rescan = true }
                }
                let kind: HydrangeaTreeChange.Kind
                if mask & UInt32(IN_CREATE) != 0 {
                    kind = .created
                } else if mask & UInt32(IN_DELETE) != 0 {
                    kind = .removed
                } else if mask & UInt32(IN_MOVED_FROM | IN_MOVED_TO) != 0 {
                    kind = .renamed
                } else if isDirectory {
                    continue  // A directory's own modify/attrib says nothing about its files.
                } else {
                    kind = .modified
                }
                emit(HydrangeaTreeChange(path: path, kind: kind))
            }
        }
        if rescan { return [.rescan] + changes }
        return changes
    }

    /// Watches `relative` and every directory under it; returns the paths found inside when
    /// `reportingContents` (a directory that arrived with content), relative to the root.
    private func addTree(
        _ relative: String, overflowed: inout Bool, reportingContents: Bool
    ) -> [String] {
        let absolute = relative.isEmpty ? root : root + "/" + relative
        let wd = inotify_add_watch(fd, absolute, Self.mask)
        guard wd >= 0 else {
            if errno == ENOSPC { overflowed = true }
            return []
        }
        directories[wd] = relative
        var found: [String] = []
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: absolute)) ?? []
        for name in entries.sorted() where name != ".git" {
            let child = relative.isEmpty ? name : relative + "/" + name
            if reportingContents { found.append(child) }
            var info = stat()
            // Never follow a symlink: a link to a directory is a file to the tree.
            guard lstat(root + "/" + child, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR
            else { continue }
            found.append(contentsOf: addTree(
                child, overflowed: &overflowed, reportingContents: reportingContents))
        }
        return found
    }
}
#endif
