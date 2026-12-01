#if os(Linux)
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
import HydrangeaProtocol

/// The Linux tree watcher (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md S1 and §12): one
/// inotify instance per watch, with a watch on every directory of the tree because inotify is not
/// recursive. A directory created or moved in is watched as it appears, and the files already in
/// it are reported as created, so nothing written between its creation and its watch is lost.
///
/// A kernel queue overflow, or running out of watches (`max_user_watches`), yields one `.rescan`:
/// the node then treats the whole tree as changed. `.git/` is never watched or reported.
///
/// One reader thread (`LinuxInotifyReader`) polls every watch's descriptor, however many there
/// are. A host watching several trees puts this under `HydrangeaTreeWatchRegistry`, which opens
/// one watch per distinct root and coalesces; `changes(under:)` alone is one unshared watch per
/// call, for tests.
public final class LinuxInotifyTreeChangeSource: HydrangeaTreeChangeSource, HydrangeaTreeWatchBackend, Sendable {
    public init() {}

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        unsharedChanges(under: root)
    }

    public func watch(
        root: String, on queue: DispatchQueue,
        deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    ) -> any HydrangeaTreeWatchHandle {
        let watch = LinuxInotifyTreeWatch(root: root) { changes in
            // inotify names each change exactly, so the registry never stats for it.
            let events = changes.map {
                $0.kind == .rescan ? HydrangeaTreeWatchEvent.rescan
                    : HydrangeaTreeWatchEvent(path: $0.path, hint: .kind($0.kind))
            }
            queue.async { deliver(events) }
        }
        // Walking the tree adds a watch per directory: off the caller's (the registry's) queue.
        DispatchQueue.global(qos: .utility).async { watch.start() }
        return watch
    }
}

/// The one thread that reads every inotify descriptor. A watch hands itself over once set up;
/// from then on only this thread touches its descriptor and directory map, and it closes the
/// descriptor of a cancelled watch.
final class LinuxInotifyReader: @unchecked Sendable {
    static let shared = LinuxInotifyReader()

    private let condition = NSCondition()
    private var watches: [ObjectIdentifier: LinuxInotifyTreeWatch] = [:]
    private var thread: Thread?

    /// How many watches the reader holds. Read by tests.
    var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return watches.count
    }

    func add(_ watch: LinuxInotifyTreeWatch) {
        condition.lock()
        watches[ObjectIdentifier(watch)] = watch
        if thread == nil {
            let started = Thread { [self] in run() }
            started.name = "hydrangea.inotify"
            thread = started
            started.start()
        }
        condition.signal()
        condition.unlock()
    }

    private func run() {
        // `Thread.name` does not reach the kernel here, and `pthread_setname_np` is not imported:
        // name the thread for `top -H` through procfs (15 bytes at most).
        try? "hydrangea.inot".write(
            toFile: "/proc/thread-self/comm", atomically: false, encoding: .utf8)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            condition.lock()
            while watches.isEmpty { condition.wait() }
            let current = Array(watches.values)
            condition.unlock()

            var finished: [LinuxInotifyTreeWatch] = []
            var fds = current.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&fds, nfds_t(fds.count), 100)
            for (index, watch) in current.enumerated() {
                if watch.isCancelled { finished.append(watch); continue }
                guard ready > 0 else { continue }
                let revents = Int32(fds[index].revents)
                if revents & Int32(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    finished.append(watch)
                } else if revents & Int32(POLLIN) != 0, !watch.drain(&buffer) {
                    finished.append(watch)
                }
            }
            if ready < 0, errno != EINTR {
                finished = current
            }
            guard !finished.isEmpty else { continue }
            condition.lock()
            for watch in finished { watches[ObjectIdentifier(watch)] = nil }
            condition.unlock()
            for watch in finished { watch.close() }
        }
    }
}

/// One tree's watch. `start` sets it up and hands it to the reader thread, which from then on
/// owns the descriptor and the directory map; `cancel` only raises a flag the reader polls, so the
/// descriptor is closed by the thread that reads it.
final class LinuxInotifyTreeWatch: HydrangeaTreeWatchHandle, @unchecked Sendable {
    private static let mask = UInt32(
        IN_CREATE | IN_DELETE | IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_MOVED_FROM
            | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW)
    private static let eventHeaderBytes = 16

    private let root: String
    private let sink: @Sendable ([HydrangeaTreeChange]) -> Void
    private let finish: @Sendable () -> Void
    private let lock = NSLock()
    private var cancelled = false
    private(set) var fd: Int32 = -1
    /// Watch descriptor → directory, relative to the root ("" is the root).
    private var directories: [Int32: String] = [:]

    init(
        root: String, sink: @escaping @Sendable ([HydrangeaTreeChange]) -> Void,
        finish: @escaping @Sendable () -> Void = {}
    ) {
        self.root = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
        self.sink = sink
        self.finish = finish
    }

    /// A watch that yields into `continuation` and finishes it when the watch ends.
    convenience init(root: String, continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation) {
        self.init(
            root: root, sink: { continuation.yield($0) }, finish: { continuation.finish() })
    }

    func start() {
        guard !isCancelled else { return }
        fd = inotify_init1(Int32(IN_NONBLOCK | IN_CLOEXEC))
        guard fd >= 0 else {
            sink([.rescan])
            finish()
            return
        }
        var overflowed = false
        _ = addTree("", overflowed: &overflowed, reportingContents: false)
        if overflowed { sink([.rescan]) }
        LinuxInotifyReader.shared.add(self)
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Reads what the descriptor holds now; false when it failed for good. Reader thread only.
    func drain(_ buffer: inout [UInt8]) -> Bool {
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                return errno == EAGAIN || errno == EINTR
            }
            if count == 0 { return true }
            let batch = parse(buffer, count: count)
            if !batch.isEmpty { sink(batch) }
        }
    }

    /// Reader thread only, once.
    func close() {
        #if canImport(Musl)
        if fd >= 0 { Musl.close(fd) }
        #else
        if fd >= 0 { Glibc.close(fd) }
        #endif
        fd = -1
        finish()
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
                if HydrangeaTreeWatchPath.isGitInternal(path) { continue }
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
