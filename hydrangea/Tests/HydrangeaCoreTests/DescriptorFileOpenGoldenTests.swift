// The golden capture of round U1 (OPT-2.6): the app's descriptor-safe file opens (`SessionFileOpen`, now
// `DescriptorFileOpen` in HydrangeaHostSafety) and the package's (`TranscriptFileOpen`, now a `package` extension
// of the same type) became one implementation. This harness runs every function of both sides on every kind of
// directory entry a hostile container can plant and renders one line per (side, function, kind): the result
// (descriptor flags, bytes, or the error with its errno) and the side effects (the sentinel a link points at, the
// entry itself, leftover temporary files, descriptors left open inside the scratch folder, the created mode).
//
// The golden text (`DescriptorFileOpenGoldenText.swift`, one per platform) was captured by running THIS file at the
// round's base, where `GoldenAppOpen` was a verbatim copy of the app's old `SessionFileOpen.swift` compiled into
// this test target and `TranscriptFileOpen` was the package's old enum. After the move the same rows must render
// byte-identical. To re-capture: set `DESCRIPTOR_GOLDEN_CAPTURE=<file>` (the rendered table is written there).
//
// POSIX only. Every fixture lives under a fresh `mkdtemp` folder that is removed at the end, also when a row blocks
// (the removal then runs from the deadline path). No row touches a file outside it except `/dev/null`, which only
// the functions that cannot change an entry meet (the opens, inspect, the reads and maps, `createExclusive`, which
// refuses an existing name, `syncDirectory`): every function that removes, renames over, truncates or writes runs
// on `changingKinds`, which has no device, so a regression in one of them cannot touch the device node (the Linux
// capture ran as root). The golden text has no row of those functions on the device kind.

import Foundation
import Testing

@testable import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if !os(Windows)

@Suite("Descriptor file opens: the U1 golden capture", .serialized)
struct DescriptorFileOpenGoldenTests {
    @Test("every function of both sides on every kind of entry renders as the golden")
    func everyRowMatchesTheGolden() async throws {
        let output = try await DescriptorGolden.runOnDedicatedThread(deadlineSeconds: 240)
        let rendered = output.rows.joined(separator: "\n") + "\n"
        if let capture = ProcessInfo.processInfo.environment["DESCRIPTOR_GOLDEN_CAPTURE"], !capture.isEmpty {
            try Data(rendered.utf8).write(to: URL(fileURLWithPath: capture))
        }
        #if canImport(Darwin)
        let golden = DescriptorFileOpenGoldenText.darwin
        #else
        let golden = DescriptorFileOpenGoldenText.linux
        #endif
        let expected = golden.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        #expect(!expected.isEmpty, "no golden text for this platform")
        let differing = DescriptorGolden.difference(expected: expected, actual: output.rows)
        #expect(differing.isEmpty, "golden rows differ:\n\(differing.prefix(60).joined(separator: "\n"))")
        #expect(output.rows.count == expected.count, "rows: \(output.rows.count), golden: \(expected.count)")
        // Unreadable entries: the golden holds them on Darwin (tests run as the user). On Linux the build container
        // runs as root, where mode 000 does not refuse; they are checked inline when not root.
        #if !canImport(Darwin)
        if geteuid() != 0 {
            for row in output.unreadable {
                #expect(row.contains("EACCES"), "unreadable row without EACCES: \(row)")
            }
        }
        #endif
    }
}

// MARK: - The harness

enum DescriptorGolden {
    static let limit = 4096

    struct Output: Sendable {
        let rows: [String]
        let unreadable: [String]
    }

    struct Blocked: Error, CustomStringConvertible {
        let row: String
        var description: String { "a row did not finish within the deadline (blocked?): \(row)" }
    }

    enum Kind: String, CaseIterable, Sendable {
        case regular, empty
        case atLimit = "at-limit"
        case overLimit = "over-limit"
        case linkLast = "link-last"
        case linkParent = "link-parent"
        case dangling, fifo, directory, device, socket, missing
        case missingParent = "missing-parent"
        case parentIsFile = "parent-is-file"
        case unreadable
    }

    /// Kinds for functions that remove, rename over or write the entry: never `/dev/null`.
    static let changingKinds = Kind.allCases.filter { $0 != .device }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var current = "(none)"
        func set(_ row: String) { lock.lock(); current = row; lock.unlock() }
        var row: String { lock.lock(); defer { lock.unlock() }; return current }
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// Runs the whole table on one dedicated thread (a row that blocks must not hold a cooperative thread) and
    /// gives up after `deadlineSeconds`, naming the row that was running. One deadline covers the whole table. The
    /// scratch folder is created here and removed here on every path: when the table finishes or throws, and from
    /// the deadline path when a row blocks (the blocked thread is left behind, the folder is not).
    static func runOnDedicatedThread(deadlineSeconds: UInt64) async throws -> Output {
        let once = Once()
        let progress = Progress()
        let scratch = try Scratch()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Output, any Error>) in
            let thread = Thread {
                let result = Result { try runAll(progress, scratch: scratch) }
                scratch.remove()
                if once.claim() { continuation.resume(with: result) }
            }
            thread.stackSize = 8 << 20
            thread.start()
            Task {
                try? await Task.sleep(nanoseconds: deadlineSeconds * 1_000_000_000)
                if once.claim() {
                    scratch.remove()
                    continuation.resume(throwing: Blocked(row: progress.row))
                }
            }
        }
    }

    static func difference(expected: [String], actual: [String]) -> [String] {
        let expectedSet = Set(expected)
        let actualSet = Set(actual)
        let missing = expected.filter { !actualSet.contains($0) }.map { "- \($0)" }
        let extra = actual.filter { !expectedSet.contains($0) }.map { "+ \($0)" }
        return missing + extra
    }

    // MARK: Scratch folder

    /// Used by one row at a time on the table's thread; `remove()` may also run from the deadline path.
    final class Scratch: @unchecked Sendable {
        let root: String
        let sentinel: String
        private var counter = 0

        init() throws {
            var template = Array((FileManager.default.temporaryDirectory.path + "/dfo-XXXXXX").utf8CString)
            guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
            var resolved = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            guard realpath(made, &resolved) != nil else { throw POSIXError(.EIO) }
            root = String(cString: resolved)
            sentinel = root + "/outside/sentinel.txt"
            try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: false)
            try write(sentinel, Data("sentinel\n".utf8))
        }

        func rowDirectory() throws -> String {
            counter += 1
            let directory = root + "/r\(counter)"
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            return directory
        }

        /// "same", or "CHANGED" (and the sentinel is restored for the next row).
        func sentinelState() -> String {
            var info = stat()
            let intact = lstat(sentinel, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
                && FileManager.default.contents(atPath: sentinel) == Data("sentinel\n".utf8)
            if intact { return "same" }
            _ = unlink(sentinel)
            try? write(sentinel, Data("sentinel\n".utf8))
            return "CHANGED"
        }

        func remove() {
            // A mode-000 file does not stop its removal (the folder is writable).
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    static func write(_ path: String, _ data: Data) throws {
        guard FileManager.default.createFile(atPath: path, contents: data) else { throw POSIXError(.EIO) }
    }

    static func pattern(_ count: Int) -> Data { Data((0..<count).map { UInt8($0 % 251) }) }

    /// Plants `kind` in `directory` and returns the path the function under test is given.
    static func plant(_ kind: Kind, in directory: String, scratch: Scratch) throws -> String {
        let name = directory + "/name"
        switch kind {
        case .regular: try write(name, Data("regular-contents\n".utf8))
        case .empty: try write(name, Data())
        case .atLimit: try write(name, pattern(limit))
        case .overLimit:
            try write(name, Data())
            guard truncate(name, off_t(limit + 1)) == 0 else { throw POSIXError(.EIO) }
        case .linkLast:
            guard symlink(scratch.sentinel, name) == 0 else { throw POSIXError(.EIO) }
        case .linkParent:
            try FileManager.default.createDirectory(atPath: directory + "/real", withIntermediateDirectories: false)
            try write(directory + "/real/name", Data("behind-link\n".utf8))
            guard symlink(directory + "/real", directory + "/via") == 0 else { throw POSIXError(.EIO) }
            return directory + "/via/name"
        case .dangling:
            guard symlink(directory + "/nowhere", name) == 0 else { throw POSIXError(.EIO) }
        case .fifo:
            guard mkfifo(name, 0o600) == 0 else { throw POSIXError(.EIO) }
        case .directory:
            try FileManager.default.createDirectory(atPath: name, withIntermediateDirectories: false)
            try write(name + "/inner.txt", Data("inner\n".utf8))
        case .device:
            return "/dev/null"
        case .socket:
            try bindSocket(at: name)
        case .missing:
            break
        case .missingParent:
            return directory + "/nodir/name"
        case .parentIsFile:
            try write(directory + "/file", Data("file\n".utf8))
            return directory + "/file/name"
        case .unreadable:
            try write(name, Data("secret\n".utf8))
            guard chmod(name, 0) == 0 else { throw POSIXError(.EIO) }
        }
        return name
    }

    /// Binds a unix socket whose node lands at `path`. A socket address is limited to about 100 bytes (104 on Darwin,
    /// 108 on Linux), and the scratch folder's real path can be longer (a Mac's `TMPDIR` is a long
    /// `/var/folders/...` path). So the bind goes through a SHORT path made here: a folder `/tmp/dfs-XXXXXX` holding
    /// one link `d` to the row's directory; the kernel resolves the link, the node is created in the row directory
    /// under its own name, and the short folder and link are removed before returning.
    static func bindSocket(at path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        var template = Array("/tmp/dfs-XXXXXX".utf8CString)
        guard let shortFolder = mkdtemp(&template) else { throw POSIXError(.EIO) }
        let short = String(cString: shortFolder)
        defer {
            _ = unlink(short + "/d")
            _ = rmdir(short)
        }
        guard symlink(directory, short + "/d") == 0 else { throw POSIXError(.EIO) }
        try bindSocketAtAddress(short + "/d/" + name)
    }

    private static func bindSocketAtAddress(_ path: String) throws {
        #if canImport(Darwin)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { _ = close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
            buffer[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.EIO) }
    }

    // MARK: Describing results

    static let errnoNames: [(Int32, String)] = [
        (ENOENT, "ENOENT"), (ELOOP, "ELOOP"), (EISDIR, "EISDIR"), (EINVAL, "EINVAL"), (ENXIO, "ENXIO"),
        (EEXIST, "EEXIST"), (ENOTDIR, "ENOTDIR"), (EACCES, "EACCES"), (EPERM, "EPERM"), (EFBIG, "EFBIG"),
        (EOPNOTSUPP, "EOPNOTSUPP"), (ENOTSUP, "ENOTSUP"), (ENODEV, "ENODEV"), (EMLINK, "EMLINK"),
        (EROFS, "EROFS"), (EBADF, "EBADF"), (ENOTEMPTY, "ENOTEMPTY"), (EBUSY, "EBUSY"), (EXDEV, "EXDEV"),
    ]

    static func errnoName(_ code: Int32) -> String {
        errnoNames.first { $0.0 == code }?.1 ?? "errno\(code)"
    }

    static func cocoaName(_ code: CocoaError.Code) -> String {
        switch code {
        case .fileReadNoSuchFile: return "fileReadNoSuchFile"
        case .fileNoSuchFile: return "fileNoSuchFile"
        case .fileReadNoPermission: return "fileReadNoPermission"
        case .fileWriteNoPermission: return "fileWriteNoPermission"
        case .fileReadUnknown: return "fileReadUnknown"
        case .fileWriteUnknown: return "fileWriteUnknown"
        case .fileReadTooLarge: return "fileReadTooLarge"
        case .fileWriteFileExists: return "fileWriteFileExists"
        default: return "code\(code.rawValue)"
        }
    }

    static func describe(_ error: any Error, path: String) -> String {
        if let failure = error as? GoldenAppOpen.Failure {
            return "errno \(errnoName(failure.code))"
        }
        if let sync = error as? TranscriptFileOpen.DirectorySyncFailure {
            return "syncfail \(sync.operation) errno \(errnoName(sync.code))"
        }
        if let cocoa = error as? CocoaError {
            var text = "cocoa \(cocoaName(cocoa.code))"
            if let underlying = cocoa.userInfo[NSUnderlyingErrorKey] as? NSError {
                text += underlying.domain == NSPOSIXErrorDomain
                    ? " errno \(errnoName(Int32(underlying.code)))" : " underlying \(underlying.domain)"
            }
            if (cocoa.userInfo[NSFilePathErrorKey] as? String) != path { text += " path?" }
            return text
        }
        return "other \(type(of: error))"
    }

    static func describe(descriptor: Int32) -> String {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return "fd fstat-failed" }
        let type = (info.st_mode & S_IFMT) == S_IFREG ? "reg" : "NOT-REG"
        let flags = fcntl(descriptor, F_GETFL)
        let access: String
        switch flags & O_ACCMODE {
        case O_RDONLY: access = "r"
        case O_WRONLY: access = "w"
        case O_RDWR: access = "rw"
        default: access = "?"
        }
        var text = "fd \(type) \(access)"
        if flags & O_APPEND != 0 { text += "+append" }
        if flags & O_NONBLOCK != 0 { text += " NONBLOCK" }
        text += fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0 ? " cloexec" : " NO-CLOEXEC"
        return text
    }

    static func describe(bytes data: Data) -> String {
        if data.count <= 64 {
            let text = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
            return "bytes(\(data.count)) \"\(text)\""
        }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return "bytes(\(data.count)) fnv=\(String(hash, radix: 16))"
    }

    /// What is at `path` now, by `lstat`: kind, and for a regular file its size and inode.
    static func entry(_ path: String) -> (text: String, inode: UInt64?) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return ("none", nil) }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return ("reg(\(info.st_size))", UInt64(truncatingIfNeeded: info.st_ino))
        case S_IFLNK: return ("lnk", UInt64(truncatingIfNeeded: info.st_ino))
        case S_IFIFO: return ("fifo", UInt64(truncatingIfNeeded: info.st_ino))
        case S_IFDIR: return ("dir", UInt64(truncatingIfNeeded: info.st_ino))
        case S_IFCHR: return ("chr", UInt64(truncatingIfNeeded: info.st_ino))
        case S_IFSOCK: return ("sock", UInt64(truncatingIfNeeded: info.st_ino))
        default: return ("other", nil)
        }
    }

    static func temporaries(in directories: [String]) -> Int {
        directories.reduce(0) { total, directory in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
            return total + names.filter { $0.hasPrefix(".") && $0.hasSuffix(".tmp") }.count
        }
    }

    /// Open descriptors of this process whose path lies inside `root` (descriptors other tests hold elsewhere
    /// do not count).
    static func descriptors(inside root: String) -> Set<Int32> {
        #if canImport(Darwin)
        let listing = "/dev/fd"
        #else
        let listing = "/proc/self/fd"
        #endif
        let names = (try? FileManager.default.contentsOfDirectory(atPath: listing)) ?? []
        var found = Set<Int32>()
        for name in names {
            guard let descriptor = Int32(name) else { continue }
            #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { continue }
            let path = String(cString: buffer)
            #else
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlink("/proc/self/fd/\(name)", &buffer, buffer.count - 1)
            guard count > 0 else { continue }
            let path = String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            #endif
            if path.hasPrefix(root + "/") { found.insert(descriptor) }
        }
        return found
    }

    // MARK: Running rows

    struct Context {
        let scratch: Scratch
        let directory: String
        let path: String
        let kind: Kind
    }

    /// Plants `kind`, runs `body`, and renders the row with its side effects.
    static func row(
        _ side: String, _ function: String, _ kind: Kind, scratch: Scratch, progress: Progress,
        into rows: inout [String], unreadable: inout [String], _ body: (Context) throws -> String
    ) throws {
        let key = "\(side.padding(toLength: 4, withPad: " ", startingAt: 0)) "
            + "\(function.padding(toLength: 34, withPad: " ", startingAt: 0)) "
            + "\(kind.rawValue.padding(toLength: 15, withPad: " ", startingAt: 0))"
        progress.set(key)
        let directory = try scratch.rowDirectory()
        let path = try plant(kind, in: directory, scratch: scratch)
        let before = entry(path)
        let openBefore = descriptors(inside: scratch.root)
        let result: String
        do {
            result = try body(Context(scratch: scratch, directory: directory, path: path, kind: kind))
        } catch {
            result = describe(error, path: path)
        }
        let after = entry(path)
        var effects = "sentinel=\(scratch.sentinelState())"
        if kind != .device {
            effects += after.text == before.text && after.inode == before.inode
                ? " entry=same" : " entry=\(after.text)\(after.inode != nil && after.inode == before.inode ? ":sameino" : "")"
        }
        if kind == .dangling {
            effects += FileManager.default.fileExists(atPath: directory + "/nowhere") ? " target=CREATED" : " target=absent"
        }
        let leftovers = temporaries(in: [directory, directory + "/real"])
        if leftovers != 0 { effects += " tmp=\(leftovers)" }
        let leaked = descriptors(inside: scratch.root).subtracting(openBefore)
        effects += " fds=+\(leaked.count)"
        for descriptor in leaked { _ = close(descriptor) }
        let line = "\(key) -> \(result) | \(effects)"
        if kind == .unreadable { unreadable.append(line) } else { rows.append(line) }
        #if canImport(Darwin)
        if kind == .unreadable { rows.append(line) }
        #endif
    }

    /// The mode a plain `open(O_CREAT, mode)` gives under the current umask, from a reference file.
    static func referenceMode(in directory: String, mode: mode_t) -> mode_t? {
        let reference = directory + "/.reference"
        let descriptor = open(reference, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard descriptor >= 0 else { return nil }
        _ = close(descriptor)
        defer { _ = unlink(reference) }
        var info = stat()
        guard lstat(reference, &info) == 0 else { return nil }
        return info.st_mode & 0o777
    }

    static func modeNote(_ path: String, directory: String, requested: mode_t) -> String {
        var info = stat()
        guard lstat(path, &info) == 0, let expected = referenceMode(in: directory, mode: requested) else {
            return "mode=?"
        }
        return (info.st_mode & 0o777) == expected ? "mode=asRef" : "mode=\(String(info.st_mode & 0o777, radix: 8))"
    }

    static func identityOfName(_ path: String) -> (UInt64, UInt64)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino))
    }

    static func runAll(_ progress: Progress, scratch: Scratch) throws -> Output {
        var rows: [String] = []
        var unreadable: [String] = []
        let all = Kind.allCases

        func run(_ side: String, _ function: String, _ kinds: [Kind], _ body: (Context) throws -> String) throws {
            for kind in kinds {
                try row(side, function, kind, scratch: scratch, progress: progress,
                        into: &rows, unreadable: &unreadable, body)
            }
        }

        // ---- The app's side (B7 to B17).
        let appAccesses: [(String, GoldenAppOpen.Access)] = [("read", .read), ("append", .append), ("write", .write)]
        for (label, access) in appAccesses {
            try run("app", "openExisting(\(label))", all) { context in
                let descriptor = try GoldenAppOpen.openExisting(context.path, access)
                defer { _ = close(descriptor) }
                return describe(descriptor: descriptor)
            }
        }
        for mode: mode_t in [0o666, 0o600] {
            try run("app", "createExclusive(mode:\(String(mode, radix: 8)))", all) { context in
                let descriptor = try GoldenAppOpen.createExclusive(context.path, mode: mode)
                defer { _ = close(descriptor) }
                return describe(descriptor: descriptor) + " "
                    + modeNote(context.path, directory: context.directory, requested: mode)
            }
        }
        try run("app", "identity(ofDescriptor:)", all) { context in
            let descriptor = try GoldenAppOpen.openExisting(context.path, .read)
            defer { _ = close(descriptor) }
            guard let identity = GoldenAppOpen.identity(ofDescriptor: descriptor) else { return "nil" }
            guard let named = identityOfName(context.path) else { return "identity, name gone" }
            return identity == GoldenAppOpen.Identity(device: named.0, inode: named.1)
                ? "identity == stat(name)" : "identity != stat(name)"
        }
        try run("app", "identity(ofDescriptor: -1)", [.missing]) { _ in
            GoldenAppOpen.identity(ofDescriptor: -1) == nil ? "nil" : "NOT-NIL"
        }
        try run("app", "inspectRegularFile", all) { context in
            let info = try GoldenAppOpen.inspectRegularFile(context.path)
            guard let named = identityOfName(context.path) else { return "size=\(info.size), name gone" }
            let same = info.identity == GoldenAppOpen.Identity(device: named.0, inode: named.1)
            return "size=\(info.size) identity\(same ? "==" : "!=")stat(name)"
        }
        for readLimit in [limit, 0, -1] {
            let kinds = readLimit == limit ? all : [Kind.empty, .regular]
            try run("app", "readRegularFile(limit:\(readLimit))", kinds) { context in
                describe(bytes: try GoldenAppOpen.readRegularFile(context.path, limit: readLimit))
            }
        }
        try run("app", "mapRegularFile(limit:)", all) { context in
            describe(bytes: try GoldenAppOpen.mapRegularFile(context.path, limit: limit))
        }
        let strategies: [(String, GoldenAppOpen.MapStrategy)] = [("automatic", .automatic), ("map", .map), ("read", .read)]
        for (label, strategy) in strategies {
            try run("app", "mapRegularFile(limit:strategy:\(label))", all) { context in
                describe(bytes: try GoldenAppOpen.mapRegularFile(context.path, limit: limit, strategy: strategy))
            }
        }
        try run("app", "mapRegularFile(limit:-1)", [.empty, .regular]) { context in
            describe(bytes: try GoldenAppOpen.mapRegularFile(context.path, limit: -1))
        }
        try run("app", "writeNewFile(mode:666)", changingKinds) { context in
            let identity = try GoldenAppOpen.writeNewFile(context.path, contents: Data("new-contents\n".utf8), mode: 0o666)
            guard let named = identityOfName(context.path) else { return "ok, name gone" }
            let same = identity == GoldenAppOpen.Identity(device: named.0, inode: named.1)
            return "ok identity\(same ? "==" : "!=")stat(name) "
                + describe(bytes: FileManager.default.contents(atPath: context.path) ?? Data()) + " "
                + modeNote(context.path, directory: context.directory, requested: 0o666)
        }
        try run("app", "writeNewFile(mode:600)", [.missing, .regular]) { context in
            _ = try GoldenAppOpen.writeNewFile(context.path, contents: Data("x\n".utf8), mode: 0o600)
            return "ok " + modeNote(context.path, directory: context.directory, requested: 0o600)
        }
        try run("app", "replaceEntry(from:to:)", changingKinds) { context in
            let source = context.directory + "/source"
            try write(source, Data("source\n".utf8))
            try GoldenAppOpen.replaceEntry(from: source, to: context.path)
            return "ok source=\(entry(source).text) "
                + describe(bytes: FileManager.default.contents(atPath: context.path) ?? Data())
        }
        try run("app", "replaceEntry(from: missing)", [.regular]) { context in
            try GoldenAppOpen.replaceEntry(from: context.directory + "/absent", to: context.path)
            return "ok"
        }
        try run("app", "temporaryPath(besides:)", [.missing]) { context in
            let temporary = GoldenAppOpen.temporaryPath(besides: context.path)
            let url = URL(fileURLWithPath: temporary)
            let name = url.lastPathComponent
            let sameFolder = url.deletingLastPathComponent().path == context.directory
            let shaped = name.hasPrefix(".name.") && name.hasSuffix(".tmp")
                && UUID(uuidString: String(name.dropFirst(6).dropLast(4))) != nil
            let distinct = GoldenAppOpen.temporaryPath(besides: context.path) != temporary
            return "sameFolder=\(sameFolder) shape=\(shaped) distinct=\(distinct)"
        }
        try run("app", "removeEntry", changingKinds) { context in
            try GoldenAppOpen.removeEntry(context.path)
            return "ok"
        }
        try run("app", "openExisting(read)+swap", [.regular]) { context in
            let descriptor = try GoldenAppOpen.openExisting(context.path, .read)
            defer { _ = close(descriptor) }
            let replacement = context.directory + "/replacement"
            try write(replacement, Data("replacement\n".utf8))
            guard rename(replacement, context.path) == 0 else { return "rename failed" }
            let mine = GoldenAppOpen.identity(ofDescriptor: descriptor)
            let named = try GoldenAppOpen.inspectRegularFile(context.path).identity
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = pread(descriptor, &buffer, 64, 0)
            return "identity\(mine == named ? "==" : "!=")name read=" + describe(bytes: Data(buffer[0..<max(0, count)]))
        }

        // ---- The package's side (TranscriptFileOpen).
        let packageAccesses: [(String, TranscriptFileOpen.Access)] = [("read", .read), ("write", .write), ("update", .update)]
        for (label, access) in packageAccesses {
            try run("pkg", "openExisting(\(label))", all) { context in
                let handle = try TranscriptFileOpen.openExisting(URL(fileURLWithPath: context.path), access)
                defer { try? handle.close() }
                return describe(descriptor: handle.fileDescriptor)
            }
        }
        try run("pkg", "createTruncated", changingKinds) { context in
            let handle = try TranscriptFileOpen.createTruncated(URL(fileURLWithPath: context.path))
            defer { try? handle.close() }
            return describe(descriptor: handle.fileDescriptor) + " "
                + modeNote(context.path, directory: context.directory, requested: 0o666)
        }
        try run("pkg", "createExclusive(mode:600)", all) { context in
            let handle = try TranscriptFileOpen.createExclusive(URL(fileURLWithPath: context.path), mode: 0o600)
            defer { try? handle.close() }
            return describe(descriptor: handle.fileDescriptor) + " "
                + modeNote(context.path, directory: context.directory, requested: 0o600)
        }
        try run("pkg", "createExclusive(mode:666,access:update)", all) { context in
            let handle = try TranscriptFileOpen.createExclusive(
                URL(fileURLWithPath: context.path), mode: 0o666, access: .update)
            defer { try? handle.close() }
            return describe(descriptor: handle.fileDescriptor) + " "
                + modeNote(context.path, directory: context.directory, requested: 0o666)
        }
        for readLimit in [limit, 0, -1] {
            let kinds = readLimit == limit ? all : [Kind.empty, .regular]
            try run("pkg", "readContents(limit:\(readLimit))", kinds) { context in
                describe(bytes: try TranscriptFileOpen.readContents(of: URL(fileURLWithPath: context.path), limit: readLimit))
            }
        }
        let windows: [(UInt64, Int)] = [(0, 5), (5, 100), (17, 4), (100, 4), (3, 0)]
        for (offset, count) in windows {
            try run("pkg", "readWindow(at:\(offset),atMost:\(count))", [.regular]) { context in
                let handle = try TranscriptFileOpen.openExisting(URL(fileURLWithPath: context.path), .read)
                defer { try? handle.close() }
                return describe(bytes: try TranscriptFileOpen.readWindow(of: handle, at: offset, atMost: count))
            }
        }
        try run("pkg", "mappedContents", all) { context in
            describe(bytes: try TranscriptFileOpen.mappedContents(of: URL(fileURLWithPath: context.path)))
        }
        let packageStrategies: [(String, TranscriptFileOpen.MapStrategy)] = [
            ("automatic", .automatic), ("map", .map), ("read", .read),
        ]
        for (label, strategy) in packageStrategies {
            try run("pkg", "mappedContents(strategy:\(label))", all) { context in
                describe(bytes: try TranscriptFileOpen.mappedContents(of: URL(fileURLWithPath: context.path), strategy: strategy))
            }
        }
        try run("pkg", "removeFileOrLinkEntry", changingKinds) { context in
            TranscriptFileOpen.removeFileOrLinkEntry(URL(fileURLWithPath: context.path))
            return "returned"
        }
        try run("pkg", "syncDirectory", all) { context in
            try TranscriptFileOpen.syncDirectory(URL(fileURLWithPath: context.path))
            return "ok"
        }
        try run("pkg", "syncDirectory(folder)", [.missing]) { context in
            try TranscriptFileOpen.syncDirectory(URL(fileURLWithPath: context.directory))
            return "ok"
        }
        try run("pkg", "openExisting(read)+swap", [.regular]) { context in
            let handle = try TranscriptFileOpen.openExisting(URL(fileURLWithPath: context.path), .read)
            defer { try? handle.close() }
            let replacement = context.directory + "/replacement"
            try write(replacement, Data("replacement\n".utf8))
            guard rename(replacement, context.path) == 0 else { return "rename failed" }
            return "read=" + describe(bytes: try TranscriptFileOpen.readWindow(of: handle, at: 0, atMost: 64))
        }

        return Output(rows: rows.sorted(), unreadable: unreadable.sorted())
    }
}

#endif
