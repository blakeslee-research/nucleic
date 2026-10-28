import Foundation

/// What `lstat(2)` says of one path, as much of it as a lane needs.
public struct LaneFileStatus: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case regular, symlink, directory, other }

    public var kind: Kind
    public var size: UInt64
    public var mtime: TimeInterval
    /// The permission bits (`st_mode & 0o7777`).
    public var permissions: UInt16
    /// Darwin's `SF_DATALESS`: the bytes live in the cloud (iCloud Drive's optimized storage),
    /// and reading them would download them, or fail offline. A lane never reads such a file.
    public var dataless: Bool

    public init(
        kind: Kind, size: UInt64, mtime: TimeInterval, permissions: UInt16, dataless: Bool = false
    ) {
        self.kind = kind
        self.size = size
        self.mtime = mtime
        self.permissions = permissions
        self.dataless = dataless
    }
}

/// A failed file system call and the errno it failed with, which `FileManager` does not keep.
public struct LaneFileError: Error, Sendable, Equatable, CustomStringConvertible {
    public let code: Int32
    public let operation: String
    public let path: String

    public init(code: Int32, operation: String, path: String) {
        self.code = code
        self.operation = operation
        self.path = path
    }

    public var description: String {
        "\(operation) \(path): \(String(cString: strerror(code))) (errno \(code))"
    }
}

/// An open file, read in pieces.
public protocol LaneFileReader: AnyObject {
    /// Up to `count` bytes from the current position; empty at the end of the file.
    func read(upTo count: Int) throws -> Data
    func close()
}

/// The file system calls a lane makes, behind one seam so a test can fail any of them (with an
/// errno, a dataless file, or a crash between mutations) where `chmod` cannot: a scratch container
/// runs as root, and root ignores permission bits. Every call throws `LaneFileError`.
public protocol LaneFileSystem: Sendable {
    func lstat(_ path: String) throws -> LaneFileStatus
    func open(_ path: String) throws -> any LaneFileReader
    func readlink(_ path: String) throws -> String
    func rename(_ from: String, to: String) throws
    /// Unlinks a file or symlink; never a directory, never recursively.
    func remove(_ path: String) throws
    /// Writes `contents` to `path` with exactly `permissions`, and fsyncs it. `exclusive` fails
    /// with EEXIST rather than replace a file already there.
    func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws
    func createSymbolicLink(_ path: String, target: String) throws
    /// One directory, mode 0755; EEXIST when anything is already there.
    func createDirectory(_ path: String) throws
}

extension LaneFileSystem where Self == LiveLaneFileSystem {
    /// The real file system.
    public static var live: LiveLaneFileSystem { LiveLaneFileSystem() }
}

/// The real file system, through the raw calls (errno kept).
public struct LiveLaneFileSystem: LaneFileSystem {
    public init() {}

    public func lstat(_ path: String) throws -> LaneFileStatus {
        var info = stat()
        guard Foundation.lstat(path, &info) == 0 else { throw Self.failure("lstat", path) }
        let kind: LaneFileStatus.Kind
        switch UInt32(info.st_mode) & UInt32(S_IFMT) {
        case UInt32(S_IFREG): kind = .regular
        case UInt32(S_IFLNK): kind = .symlink
        case UInt32(S_IFDIR): kind = .directory
        default: kind = .other
        }
        #if canImport(Darwin)
        let mtime = TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        // SF_DATALESS, spelled out: older SDKs do not export it.
        let dataless = info.st_flags & 0x4000_0000 != 0
        #else
        let mtime = TimeInterval(info.st_mtim.tv_sec)
            + TimeInterval(info.st_mtim.tv_nsec) / 1_000_000_000
        let dataless = false
        #endif
        return LaneFileStatus(
            kind: kind, size: UInt64(max(0, info.st_size)), mtime: mtime,
            permissions: UInt16(UInt32(info.st_mode) & 0o7777), dataless: dataless)
    }

    public func open(_ path: String) throws -> any LaneFileReader {
        // Never through a symlink swapped in since the lstat, and never blocking on a FIFO.
        let fd = Foundation.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Self.failure("open", path) }
        return LiveLaneFileReader(fd: fd, path: path)
    }

    public func readlink(_ path: String) throws -> String {
        var capacity = 1024
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = Foundation.readlink(path, &buffer, capacity)
            guard count >= 0 else { throw Self.failure("readlink", path) }
            if count < capacity {
                return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            capacity *= 4
        }
    }

    public func rename(_ from: String, to: String) throws {
        guard Foundation.rename(from, to) == 0 else { throw Self.failure("rename", from) }
    }

    public func remove(_ path: String) throws {
        guard Foundation.unlink(path) == 0 else { throw Self.failure("unlink", path) }
    }

    public func createFile(
        _ path: String, contents: Data, permissions: UInt16, exclusive: Bool
    ) throws {
        let flags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW | (exclusive ? O_EXCL : 0)
        let fd = Foundation.open(path, flags, mode_t(permissions))
        guard fd >= 0 else { throw Self.failure("open", path) }
        defer { _ = Foundation.close(fd) }
        var offset = 0
        while offset < contents.count {
            let written = contents.withUnsafeBytes { raw -> Int in
                Foundation.write(fd, raw.baseAddress! + offset, contents.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw Self.failure("write", path)
            }
            offset += written
        }
        // The umask narrowed the mode `open` was given.
        guard fchmod(fd, mode_t(permissions)) == 0 else { throw Self.failure("fchmod", path) }
        guard fsync(fd) == 0 else { throw Self.failure("fsync", path) }
    }

    public func createSymbolicLink(_ path: String, target: String) throws {
        guard symlink(target, path) == 0 else { throw Self.failure("symlink", path) }
    }

    public func createDirectory(_ path: String) throws {
        guard mkdir(path, 0o755) == 0 else { throw Self.failure("mkdir", path) }
    }

    private static func failure(_ operation: String, _ path: String) -> LaneFileError {
        LaneFileError(code: errno, operation: operation, path: path)
    }
}

final class LiveLaneFileReader: LaneFileReader {
    private var fd: Int32
    private let path: String

    init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    deinit { close() }

    func read(upTo count: Int) throws -> Data {
        guard fd >= 0 else { throw LaneFileError(code: EBADF, operation: "read", path: path) }
        var buffer = Data(count: max(0, count))
        while true {
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                Foundation.read(fd, raw.baseAddress, raw.count)
            }
            if got < 0 {
                if errno == EINTR { continue }
                throw LaneFileError(code: errno, operation: "read", path: path)
            }
            buffer.count = got
            return buffer
        }
    }

    func close() {
        if fd >= 0 { _ = Foundation.close(fd) }
        fd = -1
    }
}

/// A `LaneFileSystem` that fails on demand, for the fault tests: per path, per call number, or by
/// a rule over both; and a "crash" after N mutations. Everything it does not fail goes to `base`.
/// Paths match exactly as the caller passes them (a capturer passes `root + "/" + path`).
public final class FaultyLaneFileSystem: LaneFileSystem, @unchecked Sendable {
    public enum Operation: String, Sendable, CaseIterable {
        case lstat, open, read, readlink, rename, remove, createFile, createSymbolicLink,
            createDirectory

        public var isMutation: Bool {
            switch self {
            case .rename, .remove, .createFile, .createSymbolicLink, .createDirectory: return true
            case .lstat, .open, .read, .readlink: return false
            }
        }
    }

    public enum Fault: Sendable, Equatable {
        /// The call fails with this errno.
        case errno(Int32)
        /// `lstat` reports the file dataless; nothing else fails, so a test can see whether the
        /// caller opened it anyway (`opened`).
        case dataless

        public static let eacces = Fault.errno(EACCES)
        public static let emfile = Fault.errno(EMFILE)
        public static let eio = Fault.errno(EIO)
    }

    /// Decides a fault for one call from its operation, path and number (1-based, over every call).
    public typealias Rule = @Sendable (Operation, String, Int) -> Fault?

    private struct PathFault {
        var operations: Set<Operation>?
        var fault: Fault
        var remaining: Int?
    }

    private let base: any LaneFileSystem
    private let lock = NSLock()
    private var pathFaults: [String: [PathFault]] = [:]
    private var callFaults: [Int: Fault] = [:]
    private var rule: Rule?
    private var crash: (after: Int, body: @Sendable () throws -> Void)?
    private var callCount = 0
    private var mutationCount = 0
    private var largestRead = 0
    private var readBytes: [String: Int] = [:]
    private var openedPaths: [String] = []

    public init(base: any LaneFileSystem = LiveLaneFileSystem()) {
        self.base = base
    }

    // MARK: - Arming

    /// Fails calls on `path` (all operations, or only `operations`) with `fault`, every time or
    /// the next `times` times.
    public func fail(
        _ path: String, with fault: Fault, on operations: Set<Operation>? = nil, times: Int? = nil
    ) {
        lock.withLock {
            pathFaults[path, default: []].append(
                PathFault(operations: operations, fault: fault, remaining: times))
        }
    }

    /// Fails the `number`th call (1-based, counting every call this file system has taken).
    public func fail(call number: Int, with fault: Fault) {
        lock.withLock { callFaults[number] = fault }
    }

    /// Fails whatever `rule` names, consulted after the per-path and per-call faults.
    public func fail(where rule: @escaping Rule) {
        lock.withLock { self.rule = rule }
    }

    /// Clears the faults on `path`, or every fault and the rule when nil. A crash stays armed.
    public func heal(_ path: String? = nil) {
        lock.withLock {
            if let path {
                pathFaults[path] = nil
            } else {
                pathFaults.removeAll()
                callFaults.removeAll()
                rule = nil
            }
        }
    }

    /// Calls `body` before every mutation after the first `count`; a `body` that throws stops the
    /// mutation, as if the process had died just before it.
    public func crash(afterMutations count: Int, _ body: @escaping @Sendable () throws -> Void) {
        lock.withLock { crash = (count, body) }
    }

    // MARK: - What happened

    public var calls: Int { lock.withLock { callCount } }
    public var mutations: Int { lock.withLock { mutationCount } }
    /// The most bytes any one read returned.
    public var maxReadBytes: Int { lock.withLock { largestRead } }
    /// Bytes read per path, in total.
    public var bytesRead: [String: Int] { lock.withLock { readBytes } }
    /// Every path opened for reading, in order.
    public var opened: [String] { lock.withLock { openedPaths } }

    // MARK: - LaneFileSystem

    public func lstat(_ path: String) throws -> LaneFileStatus {
        let fault = try enter(.lstat, path)
        var status = try base.lstat(path)
        if fault == .dataless { status.dataless = true }
        return status
    }

    public func open(_ path: String) throws -> any LaneFileReader {
        _ = try enter(.open, path)
        let reader = try base.open(path)
        lock.withLock { openedPaths.append(path) }
        return FaultyLaneFileReader(base: reader, path: path, owner: self)
    }

    public func readlink(_ path: String) throws -> String {
        _ = try enter(.readlink, path)
        return try base.readlink(path)
    }

    public func rename(_ from: String, to: String) throws {
        _ = try enter(.rename, from)
        try base.rename(from, to: to)
    }

    public func remove(_ path: String) throws {
        _ = try enter(.remove, path)
        try base.remove(path)
    }

    public func createFile(
        _ path: String, contents: Data, permissions: UInt16, exclusive: Bool
    ) throws {
        _ = try enter(.createFile, path)
        try base.createFile(path, contents: contents, permissions: permissions, exclusive: exclusive)
    }

    public func createSymbolicLink(_ path: String, target: String) throws {
        _ = try enter(.createSymbolicLink, path)
        try base.createSymbolicLink(path, target: target)
    }

    public func createDirectory(_ path: String) throws {
        _ = try enter(.createDirectory, path)
        try base.createDirectory(path)
    }

    fileprivate func read(_ reader: any LaneFileReader, path: String, upTo count: Int) throws -> Data {
        _ = try enter(.read, path)
        let data = try reader.read(upTo: count)
        lock.withLock {
            largestRead = max(largestRead, data.count)
            readBytes[path, default: 0] += data.count
        }
        return data
    }

    /// Counts the call, throws its errno fault, and returns a dataless fault for `lstat` to apply.
    private func enter(_ operation: Operation, _ path: String) throws -> Fault? {
        let (fault, crashBody): (Fault?, (@Sendable () throws -> Void)?) = lock.withLock {
            callCount += 1
            var crashBody: (@Sendable () throws -> Void)?
            if operation.isMutation {
                mutationCount += 1
                if let crash, mutationCount > crash.after { crashBody = crash.body }
            }
            if let fault = callFaults.removeValue(forKey: callCount) { return (fault, crashBody) }
            if var faults = pathFaults[path],
                let index = faults.firstIndex(where: { $0.operations?.contains(operation) ?? true })
            {
                let fault = faults[index].fault
                if let remaining = faults[index].remaining {
                    if remaining <= 1 { faults.remove(at: index) } else { faults[index].remaining = remaining - 1 }
                    pathFaults[path] = faults.isEmpty ? nil : faults
                }
                return (fault, crashBody)
            }
            return (rule?(operation, path, callCount), crashBody)
        }
        try crashBody?()
        switch fault {
        case .errno(let code)?:
            throw LaneFileError(code: code, operation: operation.rawValue, path: path)
        case .dataless?:
            return operation == .lstat ? .dataless : nil
        case nil:
            return nil
        }
    }
}

private final class FaultyLaneFileReader: LaneFileReader {
    private let base: any LaneFileReader
    private let path: String
    private let owner: FaultyLaneFileSystem

    init(base: any LaneFileReader, path: String, owner: FaultyLaneFileSystem) {
        self.base = base
        self.path = path
        self.owner = owner
    }

    func read(upTo count: Int) throws -> Data {
        try owner.read(base, path: path, upTo: count)
    }

    func close() { base.close() }
}
