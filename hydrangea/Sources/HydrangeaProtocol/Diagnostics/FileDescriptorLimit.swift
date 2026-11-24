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

    /// What kind of object a descriptor names.
    public enum DescriptorKind: Sendable, Equatable {
        case vnode, socket, pipe, kqueue, other
    }

    /// The vnode descriptors a breakdown resolves to a path. A path lookup costs far more than the
    /// type listing, so a burst of a thousand descriptors is sampled, not looked up in full.
    public static let breakdownVnodeSampleLimit = 64

    /// The path prefixes a breakdown names.
    public static let breakdownTopPrefixes = 3

    /// The components of a path a breakdown keeps: `/Users/me` of `/Users/me/Library/x/file`. Never
    /// a file name.
    public static let breakdownPrefixComponents = 2

    /// How many descriptors are open, by kind, and where the sampled vnodes live: what to read when
    /// the count is high (canary 1032 saw 1,145 one minute after launch) and the footprint says
    /// nothing about what holds them.
    public struct DescriptorBreakdown: Sendable, Equatable {
        public struct PathCount: Sendable, Equatable {
            public var prefix: String
            public var count: Int

            public init(prefix: String, count: Int) {
                self.prefix = prefix
                self.count = count
            }
        }

        public var vnodes = 0
        public var sockets = 0
        public var pipes = 0
        public var kqueues = 0
        public var other = 0
        /// The vnodes whose paths were looked up, and the prefixes among them, most frequent
        /// first (ties by prefix).
        public var sampledVnodes = 0
        public var vnodePrefixes: [PathCount] = []

        public init() {}

        public var total: Int { vnodes + sockets + pipes + kqueues + other }

        /// `fdKinds=[vnode=900 socket=40 pipe=180 kqueue=20 other=5] vnodeSampled=64
        /// vnodeTop=[/Users/me:50, /private/var:10]`.
        public var summary: String {
            let top = vnodePrefixes.map { "\($0.prefix):\($0.count)" }.joined(separator: ", ")
            return "fdKinds=[vnode=\(vnodes) socket=\(sockets) pipe=\(pipes) kqueue=\(kqueues)"
                + " other=\(other)] vnodeSampled=\(sampledVnodes) vnodeTop=[\(top)]"
        }

        /// The breakdown of `kinds` (one per descriptor) with `vnodePaths` (the sampled vnodes'
        /// paths) folded into the top prefixes.
        public static func make(kinds: [DescriptorKind], vnodePaths: [String]) -> DescriptorBreakdown {
            var result = DescriptorBreakdown()
            for kind in kinds {
                switch kind {
                case .vnode: result.vnodes += 1
                case .socket: result.sockets += 1
                case .pipe: result.pipes += 1
                case .kqueue: result.kqueues += 1
                case .other: result.other += 1
                }
            }
            var counts: [String: Int] = [:]
            for path in vnodePaths { counts[FileDescriptorLimit.pathPrefix(path), default: 0] += 1 }
            result.sampledVnodes = vnodePaths.count
            result.vnodePrefixes = counts
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(FileDescriptorLimit.breakdownTopPrefixes)
                .map { PathCount(prefix: $0.key, count: $0.value) }
            return result
        }
    }

    /// The first ``breakdownPrefixComponents`` components of an absolute `path`; a shorter path is
    /// returned as is, and a path that is not absolute is `(relative)`.
    public static func pathPrefix(_ path: String) -> String {
        guard path.hasPrefix("/") else { return "(relative)" }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return "/" }
        return "/" + components.prefix(breakdownPrefixComponents).joined(separator: "/")
    }

    /// At most `limit` of `items`, evenly spaced through them and in order, so the sample is not
    /// just the lowest descriptor numbers.
    public static func spacedSample<T>(_ items: [T], limit: Int) -> [T] {
        guard limit > 0 else { return [] }
        guard items.count > limit else { return items }
        return (0..<limit).map { items[$0 * items.count / limit] }
    }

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

    /// The kind of descriptor a `/proc/self/fd` link names: `socket:[…]`, `pipe:[…]`,
    /// `anon_inode:[eventpoll]` (the epoll instance, this platform's `kqueue`), a path for a file
    /// or directory (a deleted file's `… (deleted)` is still one). Anything else, such as
    /// `anon_inode:[eventfd]`, is `other`.
    public static func descriptorKind(ofLinkTarget target: String) -> DescriptorKind {
        if target.hasPrefix("/") { return .vnode }
        if target.hasPrefix("socket:") { return .socket }
        if target.hasPrefix("pipe:") { return .pipe }
        if target.hasPrefix("anon_inode:[eventpoll]") { return .kqueue }
        return .other
    }

    /// The process's open descriptors by kind, with the paths of at most
    /// ``breakdownVnodeSampleLimit`` vnodes folded into ``breakdownPrefixComponents``-component
    /// prefixes (never file names). The type listing costs one call; only the sampled vnodes pay a
    /// path lookup, so a burst of a thousand descriptors costs about a thousand cheap calls and
    /// 64 lookups. `nil` when the platform exposes no listing.
    ///
    /// For a diagnostic line, taken at most once a minute and only above a threshold; not a probe
    /// to call on a hot path.
    public static func descriptorBreakdown() -> DescriptorBreakdown? {
        // libproc (`proc_pidinfo`, `proc_pidfdinfo`) is macOS-only: `canImport(Darwin)` is also true
        // on iOS, whose SDK lacks it, so the iOS app (which links this module) did not compile.
        #if os(macOS)
        let pid = getpid()
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for descriptors opened between the size query and the listing.
        var infos = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 64)
        let written = infos.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard written > 0 else { return nil }
        infos = Array(infos.prefix(Int(written) / stride))
        var kinds: [DescriptorKind] = []
        var vnodeDescriptors: [Int32] = []
        kinds.reserveCapacity(infos.count)
        for info in infos {
            switch Int32(bitPattern: info.proc_fdtype) {
            case PROX_FDTYPE_VNODE:
                kinds.append(.vnode)
                vnodeDescriptors.append(info.proc_fd)
            case PROX_FDTYPE_SOCKET: kinds.append(.socket)
            case PROX_FDTYPE_PIPE: kinds.append(.pipe)
            case PROX_FDTYPE_KQUEUE: kinds.append(.kqueue)
            default: kinds.append(.other)
            }
        }
        var paths: [String] = []
        for descriptor in spacedSample(vnodeDescriptors, limit: breakdownVnodeSampleLimit) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            // A descriptor closed since the listing, or a vnode with no path, is skipped.
            guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size
            else { continue }
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if !path.isEmpty { paths.append(path) }
        }
        return DescriptorBreakdown.make(kinds: kinds, vnodePaths: paths)
        #elseif canImport(Darwin)
        // iOS and the other non-macOS Darwin platforms: no libproc and no `/proc`, so no listing.
        return nil
        #else
        guard let dir = opendir("/proc/self/fd") else { return nil }
        let own = dirfd(dir)
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != "..", Int32(name) != own { names.append(name) }
        }
        closedir(dir)
        var kinds: [DescriptorKind] = []
        var vnodePaths: [String] = []
        for name in names {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink("/proc/self/fd/\(name)", &buffer, Int(PATH_MAX))
            // Closed since the listing.
            guard length > 0 else { continue }
            let target = String(cString: buffer)
            let kind = descriptorKind(ofLinkTarget: target)
            kinds.append(kind)
            if kind == .vnode { vnodePaths.append(target) }
        }
        return DescriptorBreakdown.make(
            kinds: kinds,
            vnodePaths: spacedSample(vnodePaths, limit: breakdownVnodeSampleLimit))
        #endif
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

    public static func descriptorBreakdown() -> DescriptorBreakdown? { nil }

    #endif
}
