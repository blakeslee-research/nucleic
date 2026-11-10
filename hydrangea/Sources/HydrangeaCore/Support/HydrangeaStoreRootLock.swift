import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

// The store-root claim (node tenancy plan §3.11, wave T0).
//
// Two node processes over one Hydrangea store wedge every lock: the lock ledger is single-writer
// and stamped with the writing host ID (SHARDING §17.2, §17.3), and the shard store, the GC window
// and the compaction ledger are in-process actors with no cross-process lock. So every node takes
// an exclusive advisory `flock(2)` on `<root>/hydrangea/owner.lock` before it opens its store and
// holds it for the process's lifetime. A second opener (another process, or a second claim in the
// same process) fails closed with the holder's identity, read from `owner.json` beside the lock.
//
// Staleness is the kernel's business, not ours: a crashed holder's descriptors close and its
// `flock` goes with them, so the next opener simply wins and `owner.json` (left by the dead holder)
// becomes `previousHolder`. No pid is ever probed. The lock file itself is never deleted, because
// unlinking a lock file another process is about to open is the classic flock race.
//
// Caveat: `flock` on a network file system is advisory at best (emulated with `fcntl` locks on
// Linux NFS, a no-op on some servers). A store root belongs on a local disk.

/// Who holds a store root: written to `owner.json` beside the lock once the lock is taken.
public struct HydrangeaStoreRootHolder: Codable, Sendable, Equatable, CustomStringConvertible {
    public var pid: Int32
    /// The process name (`hydrangead`, `Nucleic`, a product's binary).
    public var program: String
    public var version: String
    /// The node's host ID, once the holder knows it (a daemon records it after resolving it).
    public var hostID: String?
    /// Seconds since 1970, so the file reads the same from every Foundation.
    public var acquiredAt: Double

    public init(
        pid: Int32, program: String, version: String, hostID: String? = nil,
        acquiredAt: Double = Date().timeIntervalSince1970
    ) {
        self.pid = pid
        self.program = program
        self.version = version
        self.hostID = hostID
        self.acquiredAt = acquiredAt
    }

    /// This process.
    public static func current(
        program: String = ProcessInfo.processInfo.processName, version: String? = nil,
        hostID: String? = nil
    ) -> HydrangeaStoreRootHolder {
        let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String
        return HydrangeaStoreRootHolder(
            pid: getpid(), program: program, version: version ?? bundleVersion ?? "unknown",
            hostID: hostID)
    }

    public var description: String {
        "pid \(pid) (\(program) \(version))" + (hostID.map { ", host \($0)" } ?? "")
    }
}

public enum HydrangeaStoreRootLockError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Another opener holds the root. `holder` is nil when `owner.json` is missing or unreadable
    /// (a holder that never wrote one, or a non-Hydrangea process holding the lock).
    case held(root: String, holder: HydrangeaStoreRootHolder?)
    /// The root was last claimed by a node with another host ID (§3.11: a daemon refuses a root
    /// that belongs to a different identity).
    case foreignHost(root: String, recorded: String, expected: String)
    /// The lock file could not be created, opened or locked for a reason other than contention.
    case unavailable(root: String, reason: String)

    public var description: String {
        switch self {
        case .held(let root, let holder):
            return "the Hydrangea store at \(root) is already claimed by "
                + (holder.map(\.description) ?? "an unknown holder (no readable owner.json)")
                + ". Two nodes must never share one store; stop the other process or give this "
                + "one its own root."
        case .foreignHost(let root, let recorded, let expected):
            return "the Hydrangea store at \(root) belongs to host \(recorded), not \(expected). "
                + "Refusing to open another node's store; if this root is meant to change "
                + "identity, remove \(root)/hydrangea/\(HydrangeaStoreRootLock.holderFileName) first."
        case .unavailable(let root, let reason):
            return "cannot claim the Hydrangea store at \(root): \(reason)"
        }
    }
}

/// An exclusive claim on one store root, held until ``release()`` or deinit (normally the
/// process's lifetime: see ``claimForProcess(storeRoot:holder:)``).
public final class HydrangeaStoreRootLock: @unchecked Sendable {
    public static let lockFileName = "owner.lock"
    public static let holderFileName = "owner.json"

    /// The store root as given (the durability store root a node's `HydrangeaPersistencePaths`
    /// derives from).
    public let storeRoot: URL
    /// `<storeRoot>/hydrangea/owner.lock`.
    public let lockURL: URL
    /// `<storeRoot>/hydrangea/owner.json`.
    public let holderURL: URL
    /// What `owner.json` said before this claim overwrote it: the last holder, alive or not.
    public let previousHolder: HydrangeaStoreRootHolder?

    private let lock = NSLock()
    private var descriptor: Int32
    private var currentHolder: HydrangeaStoreRootHolder

    /// The directory the lock and holder files live in: the `hydrangea/` document subtree every
    /// node layout shares (`HydrangeaPersistencePaths.hydrangeaRoot`).
    public static func lockDirectory(forStoreRoot storeRoot: URL) -> URL {
        storeRoot.appendingPathComponent("hydrangea", isDirectory: true)
    }

    private init(
        storeRoot: URL, lockURL: URL, holderURL: URL, descriptor: Int32,
        holder: HydrangeaStoreRootHolder, previousHolder: HydrangeaStoreRootHolder?
    ) {
        self.storeRoot = storeRoot
        self.lockURL = lockURL
        self.holderURL = holderURL
        self.descriptor = descriptor
        self.currentHolder = holder
        self.previousHolder = previousHolder
    }

    deinit { release() }

    /// Whether this claim still holds the lock.
    public var isHeld: Bool { lock.withLock { descriptor >= 0 } }

    /// What this claim wrote to `owner.json`.
    public var holder: HydrangeaStoreRootHolder { lock.withLock { currentHolder } }

    /// Take the root, or throw ``HydrangeaStoreRootLockError/held(root:holder:)`` naming whoever
    /// has it. Never blocks. Creates `<storeRoot>/hydrangea/` (0700) when it is missing.
    public static func acquire(
        storeRoot: URL, holder: HydrangeaStoreRootHolder = .current()
    ) throws -> HydrangeaStoreRootLock {
        let rootPath = storeRoot.path
        let directory = lockDirectory(forStoreRoot: storeRoot)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw HydrangeaStoreRootLockError.unavailable(
                root: rootPath, reason: "cannot create \(directory.path): \(error)")
        }
        let lockURL = directory.appendingPathComponent(lockFileName)
        let holderURL = directory.appendingPathComponent(holderFileName)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            throw HydrangeaStoreRootLockError.unavailable(
                root: rootPath, reason: "cannot open \(lockURL.path): \(String(cString: strerror(code)))")
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw HydrangeaStoreRootLockError.held(
                    root: rootPath, holder: readHolder(storeRoot: storeRoot))
            }
            throw HydrangeaStoreRootLockError.unavailable(
                root: rootPath, reason: "flock \(lockURL.path): \(String(cString: strerror(code)))")
        }
        let previous = readHolder(storeRoot: storeRoot)
        // A holder that does not know its host ID yet carries the root's recorded one forward, so
        // a refused ``recordHostID(_:)`` cannot erase the identity the next claim checks against.
        var recorded = holder
        if recorded.hostID == nil { recorded.hostID = previous?.hostID }
        let claim = HydrangeaStoreRootLock(
            storeRoot: storeRoot, lockURL: lockURL, holderURL: holderURL, descriptor: fd,
            holder: recorded, previousHolder: previous)
        // The record is diagnostics: the lock is what excludes, so a failed write keeps the claim.
        claim.writeHolder(recorded)
        return claim
    }

    /// `owner.json` under `storeRoot`, or nil when absent or unreadable. Readable whether or not
    /// the lock is held (flock is advisory and never blocks a read).
    public static func readHolder(storeRoot: URL) -> HydrangeaStoreRootHolder? {
        let url = lockDirectory(forStoreRoot: storeRoot).appendingPathComponent(holderFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HydrangeaStoreRootHolder.self, from: data)
    }

    /// Record the node's host ID in `owner.json`, refusing first when the root was last claimed
    /// by another host ID (§3.11). A previous record with no host ID (the first claim of a root,
    /// or a holder that never knew it) passes.
    public func recordHostID(_ hostID: String) throws {
        if let recorded = previousHolder?.hostID, !recorded.isEmpty, recorded != hostID {
            throw HydrangeaStoreRootLockError.foreignHost(
                root: storeRoot.path, recorded: recorded, expected: hostID)
        }
        let updated = lock.withLock { () -> HydrangeaStoreRootHolder in
            currentHolder.hostID = hostID
            return currentHolder
        }
        writeHolder(updated)
    }

    /// Drop the claim. `owner.json` is left as it is: the next claim reads it as its
    /// `previousHolder`, and a reader racing the release only sees a holder that just left.
    public func release() {
        let fd = lock.withLock { () -> Int32 in
            defer { descriptor = -1 }
            return descriptor
        }
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func writeHolder(_ holder: HydrangeaStoreRootHolder) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(holder) else { return }
        // Atomic replace, so a reader never sees half a record.
        try? data.write(to: holderURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: holderURL.path)
    }
}

// MARK: - The process's claims

extension HydrangeaStoreRootLock {
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: HydrangeaStoreRootLock] = [:]

    private static func registryKey(_ storeRoot: URL) -> String {
        storeRoot.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Claim `storeRoot` for the rest of this process, or return this process's existing claim on
    /// it. A node's persistence runtime can be built more than once in one process (a restart of
    /// the node, the daemon's start then the node's own runtime), and each must see the same
    /// claim rather than fail against itself. Another process's claim still throws
    /// ``HydrangeaStoreRootLockError/held(root:holder:)``.
    public static func claimForProcess(
        storeRoot: URL, holder: @autoclosure () -> HydrangeaStoreRootHolder = .current()
    ) throws -> HydrangeaStoreRootLock {
        let key = registryKey(storeRoot)
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[key], existing.isHeld { return existing }
        let claim = try acquire(storeRoot: storeRoot, holder: holder())
        registry[key] = claim
        return claim
    }

    /// This process's claim on `storeRoot`, if it holds one.
    public static func processClaim(storeRoot: URL) -> HydrangeaStoreRootLock? {
        let key = registryKey(storeRoot)
        return registryLock.withLock { registry[key].flatMap { $0.isHeld ? $0 : nil } }
    }

    /// Release and forget this process's claim on `storeRoot` (tests, and a host that hands its
    /// store to another process, Stage 2's drain).
    public static func releaseProcessClaim(storeRoot: URL) {
        let key = registryKey(storeRoot)
        let claim = registryLock.withLock { registry.removeValue(forKey: key) }
        claim?.release()
    }
}
