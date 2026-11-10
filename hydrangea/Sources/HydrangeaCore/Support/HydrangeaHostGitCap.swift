import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// A host-wide cap on gated git children, shared by every process of one user that points at the
/// same directory (node tenancy plan §3.11 "Git", wave T0).
///
/// `GitSpawnGate` bounds one process at ``GitRunner/maxConcurrentSpawns``. The app and a
/// `hydrangead` on the same Mac would each take that many, doubling the pressure the gate exists
/// to bound. This cap is a counting semaphore made of `limit` slot files
/// (`<directory>/slot-<n>.lock`): a holder owns slot *n* while it holds an exclusive `flock(2)` on
/// that file. The kernel drops a dead holder's locks with its descriptors, so a crash never leaks a
/// slot (a POSIX named semaphore would). Processes that agree on the directory share the slots; a
/// process with a smaller `limit` uses only the low slots, so the host total never exceeds the
/// largest limit in use.
///
/// It is a cap, not a queue: waiters poll with a short backoff and are not served in arrival order
/// across processes (the in-process gate keeps its FIFO ahead of this). Every failure degrades to
/// the in-process gate alone: ``acquire()`` returns nil (run without a host slot) when the
/// directory is unusable or when ``maxWait`` passes with every slot taken, so another process
/// holding slots for long work can slow this one by at most `maxWait` per call, never wedge it.
///
/// Off unless a host opts in with ``configureShared(_:)``: `hydrangead` does at start when its
/// configuration's `git.hostCap` is on (the agent-mode configuration turns it on); the app is to
/// do the same at launch with the same ``defaultDirectory(home:)``.
public final class HydrangeaHostGitCap: @unchecked Sendable {
    /// One held host slot. Release it through ``HydrangeaHostGitCap/release(_:)`` (idempotent).
    public struct Slot: Sendable, Equatable {
        public let index: Int
    }

    public static let defaultMaxWait: TimeInterval = 10

    public let directory: URL
    public let limit: Int
    public let maxWait: TimeInterval

    private let lock = NSLock()
    private var descriptors: [Int32]
    private var held: Set<Int> = []
    private var unusableReason: String?
    private var directoryReady = false
    private var fallbackCount = 0
    private var nextStart = 0

    public init(
        directory: URL, limit: Int = GitRunner.maxConcurrentSpawns,
        maxWait: TimeInterval = HydrangeaHostGitCap.defaultMaxWait
    ) {
        precondition(limit > 0, "a host git cap needs at least one slot")
        self.directory = directory
        self.limit = limit
        self.maxWait = max(0, maxWait)
        self.descriptors = Array(repeating: -1, count: limit)
    }

    deinit {
        for fd in descriptors where fd >= 0 { close(fd) }
    }

    /// Slots this process holds right now.
    public var heldCount: Int { lock.withLock { held.count } }

    /// How many acquisitions ran without a host slot (unusable directory or `maxWait` passed).
    public var fallbacks: Int { lock.withLock { fallbackCount } }

    /// Why the cap is not in use, once it has found out (nil while it works).
    public var unusable: String? { lock.withLock { unusableReason } }

    private enum Attempt {
        case took(Slot)
        case busy
        case unusable
    }

    /// One non-blocking pass over the slots.
    public func tryAcquire() -> Slot? {
        if case .took(let slot) = attempt() { return slot }
        return nil
    }

    /// Wait up to ``maxWait`` for a host slot. Nil means "run on the in-process gate alone": the
    /// cap is unusable, or every slot stayed taken. Throws only `CancellationError`, holding
    /// nothing.
    public func acquire() async throws -> Slot? {
        let deadline = Date().addingTimeInterval(maxWait)
        var pause: UInt64 = 2_000_000
        while true {
            try Task.checkCancellation()
            switch attempt() {
            case .took(let slot): return slot
            case .unusable:
                noteFallback()
                return nil
            case .busy:
                if Date() >= deadline {
                    noteFallback()
                    return nil
                }
                try await Task.sleep(nanoseconds: pause)
                pause = min(pause * 2, 50_000_000)
            }
        }
    }

    /// Give a slot back. Releasing a slot this process does not hold does nothing.
    public func release(_ slot: Slot) {
        lock.lock()
        defer { lock.unlock() }
        guard held.remove(slot.index) != nil else { return }
        let fd = descriptors[slot.index]
        if fd >= 0 { _ = flock(fd, LOCK_UN) }
    }

    private func noteFallback() {
        lock.withLock { fallbackCount += 1 }
    }

    private func slotPath(_ index: Int) -> String {
        directory.appendingPathComponent("slot-\(index).lock").path
    }

    /// Every syscall here is non-blocking, so the lock is held across them.
    private func attempt() -> Attempt {
        lock.lock()
        defer { lock.unlock() }
        if unusableReason != nil { return .unusable }
        if !directoryReady {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                directoryReady = true
            } catch {
                unusableReason = "cannot create \(directory.path): \(error)"
                return .unusable
            }
        }
        // Start where the last pass left off, so one process does not always fight for slot 0.
        let start = nextStart
        nextStart = (nextStart + 1) % limit
        for offset in 0..<limit {
            let index = (start + offset) % limit
            if held.contains(index) { continue }
            var fd = descriptors[index]
            if fd < 0 {
                // O_CLOEXEC: a git child must never inherit (and so outlive us holding) a slot.
                fd = open(slotPath(index), O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    unusableReason = "cannot open \(slotPath(index)): \(String(cString: strerror(errno)))"
                    return .unusable
                }
                descriptors[index] = fd
            }
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    held.insert(index)
                    return .took(Slot(index: index))
                }
                let code = errno
                if code == EINTR { continue }
                if code == EWOULDBLOCK || code == EAGAIN { break }
                unusableReason = "flock \(slotPath(index)): \(String(cString: strerror(code)))"
                return .unusable
            }
        }
        return .busy
    }
}

// MARK: - The process's cap

extension HydrangeaHostGitCap {
    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var sharedCap: HydrangeaHostGitCap?

    /// The cap `GitRunner`'s process-wide gate consults; nil (the default) keeps the in-process
    /// gate alone.
    public static var shared: HydrangeaHostGitCap? { sharedLock.withLock { sharedCap } }

    /// Install (or with nil, remove) the process's cap. Slots held through a replaced cap are
    /// still released through it.
    public static func configureShared(_ cap: HydrangeaHostGitCap?) {
        sharedLock.withLock { sharedCap = cap }
    }

    /// The per-user directory every same-user Hydrangea host agrees on: `<home>/.hydrangea/run/git-slots`.
    /// Short and outside any app container, beside the agent-mode daemon's runtime directory
    /// (§3.11 "Sockets": `~/.hydrangea/run`). Processes under different uids never share it,
    /// which is intended: a 0700 directory is one user's.
    public static func defaultDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".hydrangea", isDirectory: true)
            .appendingPathComponent("run", isDirectory: true)
            .appendingPathComponent("git-slots", isDirectory: true)
    }
}
