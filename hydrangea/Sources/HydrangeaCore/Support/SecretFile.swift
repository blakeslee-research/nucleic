import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Whether an atomic secret-file write reached its rename commit point.
///
/// `notCommitted` guarantees the destination name was not changed by that attempt. In
/// `committedButNotDurable`, the rename succeeded and the destination contains the attempted
/// bytes, but synchronizing the parent directory failed, so crash persistence is not proven.
public enum SecretFileError: Swift.Error, Equatable, @unchecked Sendable {
    case notOwnerOnly(path: String)
    case notCommitted(underlying: any Swift.Error)
    case committedButNotDurable(underlying: any Swift.Error)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.notOwnerOnly(lhsPath), .notOwnerOnly(rhsPath)):
            return lhsPath == rhsPath
        case let (.notCommitted(lhsError), .notCommitted(rhsError)),
             let (.committedButNotDurable(lhsError), .committedButNotDurable(rhsError)):
            let lhs = lhsError as NSError
            let rhs = rhsError as NSError
            return lhs.domain == rhs.domain && lhs.code == rhs.code
        default:
            return false
        }
    }
}

/// Owner-only file and directory hardening, in one place, for every platform
/// (docs/WINDOWS_PORT.md §4.3).
///
/// Secret writes use an explicitly created owner-only inode and replace the destination only after
/// its mode, owner and contents are durable. This avoids the interval in which Foundation's atomic
/// writer has installed a new inode but a later permission repair has not yet succeeded.
public enum SecretFile {
    public typealias Error = SecretFileError

    public enum CommitState: Sendable, Equatable {
        case committed
    }

    /// Fault-injection seams for filesystem failure tests. Hooks are scoped to a path prefix so
    /// independently running suites cannot replace one another's injection.
    struct TestingHooks: @unchecked Sendable {
        var beforeSecureWriteModeSet: (@Sendable (String) throws -> Void)? = nil
        var beforeRestrictToOwner: (@Sendable (String, Bool) throws -> Void)? = nil
        var beforeParentDirectorySync: (@Sendable (String) throws -> Void)? = nil
    }

    private static let testingHooksLock = NSLock()
    private nonisolated(unsafe) static var testingHooksByPath: [String: TestingHooks] = [:]

    static func installTestingHooks(_ hooks: TestingHooks?, forPathPrefix prefix: String) {
        let canonicalPrefix = canonicalTestingPath(prefix)
        testingHooksLock.lock()
        defer { testingHooksLock.unlock() }
        if let hooks {
            testingHooksByPath[canonicalPrefix] = hooks
        } else {
            testingHooksByPath.removeValue(forKey: canonicalPrefix)
        }
    }

    private static func testingHooks(for path: String) -> TestingHooks? {
        let canonicalPath = canonicalTestingPath(path)
        testingHooksLock.lock()
        defer { testingHooksLock.unlock() }
        return testingHooksByPath
            .filter {
                canonicalPath == $0.key || canonicalPath.hasPrefix($0.key + "/")
            }
            .max { $0.key.count < $1.key.count }?
            .value
    }

    /// XCTest temporary directories use `/var/...` on Darwin even though filesystem operations
    /// may report the same path beneath `/private/var/...`. Resolve the nearest existing ancestor
    /// and append any missing suffix lexically: a hook queried after its target was unlinked must
    /// keep the same spelling it had when the prefix was installed.
    private static func canonicalTestingPath(_ path: String) -> String {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL
        var ancestor = standardized
        var missingComponents: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { return standardized.path }
            missingComponents.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in missingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    /// Create `url` (and any missing parents) restricted to the current user.
    public static func createDirectory(at url: URL) throws {
        #if os(Windows)
        let existed = FileManager.default.fileExists(atPath: url.path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if !existed { try restrictToOwner(path: url.path, isDirectory: true) }
        #else
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // `createDirectory` is also an access-preparation API. Harden and verify an existing
        // directory too; accepting its prior mode would make security depend on who created it.
        try restrictToOwner(path: url.path, isDirectory: true)
        #endif
    }

    /// Atomically replace `url` with an owner-only, fully synchronized regular file.
    ///
    /// The temporary inode is created in the destination directory with `O_EXCL` and mode `0600`.
    /// It is explicitly hardened and verified before its name can replace the destination. Every
    /// pre-rename failure removes the temporary name. A successful rename is followed by a parent
    /// directory sync so the directory entry, not just the file contents, is durable.
    @discardableResult
    public static func write(_ data: Data, to url: URL) throws -> CommitState {
        #if os(Windows)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try data.write(to: temporary)
            try restrictToOwner(path: temporary.path, isDirectory: false)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            throw SecretFileError.notCommitted(underlying: error)
        }
        return .committed
        #else
        return try writePOSIX(data, to: url)
        #endif
    }

    /// Restrict and verify an existing file or directory for the current user.
    public static func restrictToOwner(path: String, isDirectory: Bool) throws {
        try testingHooks(for: path)?.beforeRestrictToOwner?(path, isDirectory)
        #if os(Windows)
        try WindowsFilePermissions.restrictToOwner(path: path, isDirectory: isDirectory)
        #else
        try FileManager.default.setAttributes(
            [.posixPermissions: isDirectory ? 0o700 : 0o600], ofItemAtPath: path)
        try verifyOwnerOnly(path: path, isDirectory: isDirectory)
        #endif
    }

    /// Verify exact mode, type and ownership after a permission repair.
    public static func verifyOwnerOnly(path: String, isDirectory: Bool) throws {
        #if !os(Windows)
        var status = stat()
        guard lstat(path, &status) == 0 else { throw posixError(path) }
        let expectedMode: mode_t = isDirectory ? 0o700 : 0o600
        let actualMode = status.st_mode & mode_t(0o7777)
        let expectedType = isDirectory ? mode_t(S_IFDIR) : mode_t(S_IFREG)
        guard actualMode == expectedMode,
              status.st_uid == geteuid(),
              status.st_mode & mode_t(S_IFMT) == expectedType
        else { throw Error.notOwnerOnly(path: path) }
        #endif
    }

    /// Synchronize the directory entry containing `url` after a rename or removal.
    public static func synchronizeParentDirectory(of url: URL) throws {
        #if !os(Windows)
        try testingHooks(for: url.path)?.beforeParentDirectorySync?(url.path)
        let directory = url.deletingLastPathComponent().path
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(directory) }
        defer { _ = close(descriptor) }
        try synchronize(descriptor, path: directory)
        #endif
    }

    #if !os(Windows)
    private static func writePOSIX(_ data: Data, to url: URL) throws -> CommitState {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        var descriptor = open(
            temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
            mode_t(0o600))
        guard descriptor >= 0 else {
            throw SecretFileError.notCommitted(underlying: posixError(temporary.path))
        }
        var installed = false
        defer {
            if descriptor >= 0 { _ = close(descriptor) }
            if !installed { _ = unlink(temporary.path) }
        }

        do {
            try testingHooks(for: url.path)?.beforeSecureWriteModeSet?(url.path)
            guard fchmod(descriptor, mode_t(0o600)) == 0 else {
                throw posixError(temporary.path)
            }
            try verifyDescriptor(descriptor, path: temporary.path)
            try writeAll(data, descriptor: descriptor, path: temporary.path)
            try synchronize(descriptor, path: temporary.path)
            try verifyDescriptor(descriptor, path: temporary.path)

            let closingDescriptor = descriptor
            descriptor = -1
            guard close(closingDescriptor) == 0 else { throw posixError(temporary.path) }
            guard rename(temporary.path, url.path) == 0 else { throw posixError(url.path) }
            installed = true
        } catch {
            throw SecretFileError.notCommitted(underlying: error)
        }
        do {
            try synchronizeParentDirectory(of: url)
        } catch {
            throw SecretFileError.committedButNotDurable(underlying: error)
        }
        return .committed
    }

    private static func verifyDescriptor(_ descriptor: Int32, path: String) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw posixError(path) }
        guard status.st_mode & mode_t(0o7777) == mode_t(0o600),
              status.st_uid == geteuid(),
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        else { throw Error.notOwnerOnly(path: path) }
    }

    private static func writeAll(_ data: Data, descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard var address = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let written = systemWrite(descriptor, address, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixError(path)
                }
                guard written > 0 else { throw posixError(path, code: EIO) }
                remaining -= written
                address = address.advanced(by: written)
            }
        }
    }

    private static func synchronize(_ descriptor: Int32, path: String) throws {
        while fsync(descriptor) != 0 {
            if errno == EINTR { continue }
            throw posixError(path)
        }
    }

    private static func posixError(_ path: String, code: Int32 = errno) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSFilePathErrorKey: path])
    }

    private static func systemWrite(
        _ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int
    ) -> Int {
        #if canImport(Darwin)
        return Darwin.write(descriptor, buffer, count)
        #elseif canImport(Musl)
        return Musl.write(descriptor, buffer, count)
        #else
        return Glibc.write(descriptor, buffer, count)
        #endif
    }
    #endif
}
