import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The process's `RLIMIT_NOFILE` soft limit: raise it once at startup, and probe how many
/// descriptors are open now.
///
/// Why it matters: a launchd-started GUI process gets a 256 soft limit and a systemd service 1024
/// unless the process raises it, while a busy host legitimately holds thousands of descriptors
/// (transcript files, knowledge stores, sockets, FSEvents/inotify streams, VM and container pipes).
/// At the limit `open`, `pipe` and `socket` fail with `EMFILE`, which surfaces far from the cause
/// (`SQLite error 14`, a child inheriting the parent's stdout because `Pipe()` yielded nothing).
///
/// Only the soft limit moves: the hard limit is an administrator's ceiling and an unprivileged
/// process cannot raise it. The soft limit is never lowered.
public enum FileDescriptorLimit {
    /// What ``raiseSoftLimit(to:log:)`` found and did. All values are descriptor counts; an
    /// unlimited limit is reported as `UInt64.max`.
    public struct Change: Sendable, Equatable {
        public var before: UInt64
        public var after: UInt64
        public var hard: UInt64

        public init(before: UInt64, after: UInt64, hard: UInt64) {
            self.before = before
            self.after = after
            self.hard = hard
        }

        /// `fd-limit: soft 256 -> 65536 (hard unlimited)`, or `... (unchanged)` when nothing moved.
        public var summary: String {
            let hardText = hard == UInt64.max ? "unlimited" : String(hard)
            let move = before == after ? "soft \(before) (unchanged)" : "soft \(before) -> \(after)"
            return "fd-limit: \(move) (hard \(hardText))"
        }
    }

    /// The soft limit a long-running host asks for by default.
    public static let defaultDesiredLimit: UInt64 = 65_536

    #if canImport(Darwin) || canImport(Glibc)

    /// Raises the soft `RLIMIT_NOFILE` toward `desired`, clamped to what the system accepts, and
    /// returns what it found and did. Never lowers the limit, never touches the hard limit, and is
    /// idempotent: a second call finds the already-raised value and changes nothing. A failure of
    /// `getrlimit`/`setrlimit` leaves the limit as it was (`after == before`).
    ///
    /// Darwin quirk: `setrlimit` rejects a soft limit above `kern.maxfilesperproc` (and, on older
    /// systems, above `OPEN_MAX`) with `EINVAL` even when the hard limit is `RLIM_INFINITY`, so the
    /// raise tries `min(desired, hard)` first and then falls back to `kern.maxfilesperproc`, then
    /// to `OPEN_MAX`. Linux accepts anything up to the hard limit.
    ///
    /// - Parameter log: told one line (``Change/summary``) after the attempt, so a caller can put
    ///   the before/after in its own log. The SDK carries no logging backend of its own.
    @discardableResult
    public static func raiseSoftLimit(
        to desired: UInt64 = defaultDesiredLimit, log: ((String) -> Void)? = nil
    ) -> Change {
        let change = raise(to: desired)
        log?(change.summary)
        return change
    }

    /// The number of descriptors this process has open right now (not counting the probe's own
    /// directory handle), or `nil` when the platform exposes no listing. Counts the entries of
    /// `/dev/fd` on Darwin and `/proc/self/fd` on Linux.
    public static func openDescriptorCount() -> Int? {
        #if canImport(Darwin)
        let path = "/dev/fd"
        #else
        let path = "/proc/self/fd"
        #endif
        guard let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        var count = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { count += 1 }
        }
        // The listing includes `dir`'s own descriptor.
        return max(count - 1, 0)
    }

    // MARK: - Implementation

    /// `RLIM_INFINITY` is `INT64_MAX` on Darwin and `~0` on Linux; both import as an unusable
    /// macro, so any value at or above `INT64_MAX` is treated as unlimited.
    private static let infinityThreshold = UInt64(Int64.max)

    private static func read() -> (soft: UInt64, hard: UInt64)? {
        var limit = rlimit()
        guard getrlimit(nofileResource, &limit) == 0 else { return nil }
        return (UInt64(limit.rlim_cur), UInt64(limit.rlim_max))
    }

    private static func write(soft: UInt64, hard: UInt64) -> Bool {
        var limit = rlimit(rlim_cur: rlim_t(soft), rlim_max: rlim_t(hard))
        return setrlimit(nofileResource, &limit) == 0
    }

    #if canImport(Darwin)
    static var nofileResource: Int32 { RLIMIT_NOFILE }
    #else
    // glibc imports `RLIMIT_NOFILE` as an enum case but `getrlimit` takes its `int` raw value.
    static var nofileResource: __rlimit_resource_t {
        __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
    }
    #endif

    private static func raise(to desired: UInt64) -> Change {
        guard let current = read() else { return Change(before: 0, after: 0, hard: 0) }
        let hardIsUnlimited = current.hard >= infinityThreshold
        let reportedHard = hardIsUnlimited ? UInt64.max : current.hard
        let unlimitedSoft = current.soft >= infinityThreshold
        let before = unlimitedSoft ? UInt64.max : current.soft
        // Already at or above the request (or unlimited): nothing to do, and never lower it.
        if unlimitedSoft || current.soft >= desired {
            return Change(before: before, after: before, hard: reportedHard)
        }
        for candidate in candidates(desired: desired, hard: current.hard) where candidate > current.soft {
            if write(soft: candidate, hard: current.hard) {
                let after = read()?.soft ?? candidate
                return Change(
                    before: before, after: max(after, current.soft), hard: reportedHard)
            }
        }
        return Change(before: before, after: before, hard: reportedHard)
    }

    /// Soft limits to try, highest first and without repeats: the request clamped to the hard
    /// limit, then (Darwin) the per-process kernel maximum, then `OPEN_MAX`.
    private static func candidates(desired: UInt64, hard: UInt64) -> [UInt64] {
        var list: [UInt64] = [min(desired, hard)]
        #if canImport(Darwin)
        if let perProcess = kernMaxFilesPerProc() { list.append(min(perProcess, list[0])) }
        list.append(min(UInt64(OPEN_MAX), list[0]))
        #endif
        var seen = Set<UInt64>()
        return list.filter { seen.insert($0).inserted }.sorted(by: >)
    }

    #if canImport(Darwin)
    private static func kernMaxFilesPerProc() -> UInt64? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.maxfilesperproc", &value, &size, nil, 0) == 0, value > 0 else {
            return nil
        }
        return UInt64(value)
    }
    #endif

    #else

    // Windows has no RLIMIT_NOFILE and a different handle model: report nothing, change nothing.
    @discardableResult
    public static func raiseSoftLimit(
        to desired: UInt64 = defaultDesiredLimit, log: ((String) -> Void)? = nil
    ) -> Change {
        let change = Change(before: 0, after: 0, hard: 0)
        log?(change.summary)
        return change
    }

    public static func openDescriptorCount() -> Int? { nil }

    #endif
}
