import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

// Ownership-safe stale-temp sweep for `HydrangeaShardStore` (incident S4, brief O2).
//
// `HydrangeaDurableFileWriter` publishes every store file as `.tmp-<UUID>` in the destination's
// own directory followed by `rename(2)`. A process killed in between strands the temp — 13–19 MB
// for `heads.json` / `retention-roots.json` — and nothing ever removed it. This file is the
// maintenance that does, under one rule: **a temp is removed only when it is provably nobody's
// work in progress.**
//
// ## Sidecar (`<root>/.shard-maintenance/`, hidden, never inside a project directory)
//
//     lock                  advisory `flock(2)` target shared by writers and the sweep
//     owners/<UUID>.json    one ownership record per in-flight temp, keyed by the temp's UUID
//
// * Every store write holds `flock(LOCK_SH)` on `lock` for its whole duration. A metadata write
//   (heads, retention ledger, writer epochs, manifests) also — the moment the temp exists —
//   records `{pid, processStart, instance, directory, createdAtMs}` in `owners/<UUID>.json`,
//   deleted when the write returns, success or failure. An object-blob write keeps only the
//   shared lock: no record per object, and a temp it strands is swept as legacy after the age gate.
//   The `.tmp-` name and the writer itself are untouched; the sidecar is the store's own.
// * `processStart` is the process's start identity (`/proc/<pid>/stat` starttime + boot id on
//   Linux, `kp_proc.p_starttime` on Darwin), so a recycled PID is not mistaken for the writer
//   and a paused writer is not mistaken for a dead one.
//
// ## What the sweep removes
//
// A regular, single-link `.tmp-<canonical-UUID>` file, older than `minimumAge`, sitting directly
// in a known directory (store root, project directory, `objects/<aa>`, `manifests/<aa>`) and
// either
//
// * **recorded**: its owner record names a process that provably no longer exists (gone, or the
//   PID now belongs to a process with a different start identity); or
// * **legacy**: it has no usable record (written by a build without the sidecar, or a writer that
//   died between creating the temp and recording it) *and* the sweep holds
//   `flock(LOCK_EX)` on `lock`, which proves no sidecar-aware writer is mid-write anywhere. When
//   the lock cannot be taken the legacy temps are reported and retained.
//
// A temp whose owner is alive — however old — and one whose owner liveness cannot be determined
// are retained. Quarantine directories, dotfiles other than recognised temps, canonical
// metadata, symlinks, directories and multiply-linked files are never touched. Traversal is
// descriptor-relative with `O_NOFOLLOW`, so a symlinked project or fan-out directory cannot lead
// the sweep out of the store root. Immediately before each unlink the file's identity (device,
// inode, size, mtime) and its owner record are re-read and must match what the decision was
// taken on; a mismatch retains the file.
//
// Residual race, stated plainly: between that last `fstatat` and `unlinkat` another process could
// still replace the name. For the recorded case the replacement would have to be a fresh,
// sidecar-registered temp (it would be younger than `minimumAge`, so only a clock jump matters);
// for the legacy case the exclusive lock excludes sidecar-aware writers, and a pre-sidecar writer
// can only be caught by the age gate — which is why `minimumAge` defaults to an hour.
//
// The pass is bounded in entries examined, removals, and wall-clock time, and reports what it
// reclaimed and why it kept everything else. It is idempotent: an interrupted pass loses nothing
// and the next one finishes the work.

// MARK: - Policy and report

public struct HydrangeaShardTempSweepPolicy: Sendable, Equatable {
    /// A temp younger than this is never removed. Writers refresh the mtime as they write, so an
    /// hour comfortably exceeds any plausible write while keeping the legacy (age-only) case safe.
    public var minimumAge: TimeInterval
    /// Directory entries read across the whole pass.
    public var maxEntriesExamined: Int
    /// Temps (and orphan owner records) removed in one pass.
    public var maxRemovals: Int
    /// Wall-clock budget, checked between directories and between candidates.
    public var timeBudget: TimeInterval
    /// Remove temps with no owner record, under the exclusive maintenance lock. `false` reports
    /// and retains them.
    public var sweepLegacy: Bool

    public init(
        minimumAge: TimeInterval = 3600,
        maxEntriesExamined: Int = 50_000,
        maxRemovals: Int = 64,
        timeBudget: TimeInterval = 5,
        sweepLegacy: Bool = true
    ) {
        self.minimumAge = minimumAge
        self.maxEntriesExamined = maxEntriesExamined
        self.maxRemovals = maxRemovals
        self.timeBudget = timeBudget
        self.sweepLegacy = sweepLegacy
    }
}

public struct HydrangeaShardTempSweepReport: Sendable, Equatable {
    public enum RetainReason: String, Sendable, Equatable, CaseIterable {
        /// Younger than `minimumAge`.
        case fresh
        /// The recorded owner process is alive (same start identity), however old the temp is.
        case ownerAlive
        /// The recorded owner's liveness could not be determined.
        case ownerUnknown
        /// No owner record and the exclusive maintenance lock is held by a writer or another sweep.
        case legacyNotQuiescent
        /// No owner record and `sweepLegacy` is off.
        case legacyDisabled
        /// Hard-linked: not a file this store created.
        case multiplyLinked
        /// Identity or owner record changed between decision and unlink.
        case changedUnderneath
        /// `unlinkat` failed (permissions, read-only filesystem, …).
        case removalFailed
    }

    public struct Retained: Sendable, Equatable {
        /// Path relative to the store root.
        public let path: String
        public let bytes: UInt64
        public let reason: RetainReason
        /// errno for `.removalFailed`.
        public let errnoValue: Int32?
    }

    public struct Removed: Sendable, Equatable {
        public enum Basis: String, Sendable, Equatable { case recordedOwnerGone, legacyExclusive }
        public let path: String
        public let bytes: UInt64
        public let basis: Basis
    }

    /// Directory entries read.
    public var entriesExamined = 0
    /// Recognised temps found (removed or not).
    public var tempsFound = 0
    public var removed: [Removed] = []
    public var bytesReclaimed: UInt64 = 0
    /// Stale owner records (dead owner, no temp left) removed.
    public var orphanOwnerRecordsRemoved = 0
    /// Retained temps, capped at ``sampleLimit``; the counts below are exact.
    public var retained: [Retained] = []
    public var retainedCounts: [RetainReason: Int] = [:]
    public var retainedBytes: UInt64 = 0
    /// Directories skipped because they were not plain directories (symlink, file) or unreadable.
    public var skippedDirectories: [String] = []
    /// The pass stopped at a bound; running it again continues.
    public var truncated = false
    /// A bound that was reached, or the first fatal condition (root unreadable, …).
    public var stopReason: String?
    /// Projects whose directory lost a file — their cached usage figures are stale.
    public var projectsAffected: [UUID] = []
    /// Platform without the descriptor-relative implementation (Windows).
    public var unsupported = false

    public static let sampleLimit = 64

    public var removedCount: Int { removed.count }
    public var retainedCount: Int { retainedCounts.values.reduce(0, +) }

    mutating func retain(
        _ path: String, bytes: UInt64, _ reason: RetainReason, errnoValue: Int32? = nil
    ) {
        retainedCounts[reason, default: 0] += 1
        retainedBytes += bytes
        if retained.count < Self.sampleLimit {
            retained.append(Retained(path: path, bytes: bytes, reason: reason, errnoValue: errnoValue))
        }
    }
}

// MARK: - Process identity

/// A process's *start identity*: stable for the life of the process, different for a later
/// process that reuses its PID.
public enum HydrangeaProcessIdentity {
    public enum Liveness: Sendable, Equatable { case alive, gone, unknown }

    public static let current: String? = startIdentity(pid: getpid())

    public static func startIdentity(pid: Int32) -> String? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        return "darwin:\(started.tv_sec).\(started.tv_usec)"
        #elseif os(Linux) || os(Android)
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")")
        else { return nil }
        // After "<pid> (<comm>)": state is field 3, starttime is field 22 → index 19 here.
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19 else { return nil }
        return "linux:\(bootID):\(fields[19])"
        #else
        return nil
        #endif
    }

    #if os(Linux) || os(Android)
    private static let bootID: String = {
        let raw = (try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)) ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
    #endif

    /// `.gone` only when the process provably does not exist or is a different process now.
    public static func liveness(pid: Int32, recordedStart: String) -> Liveness {
        guard pid > 0 else { return .gone }
        #if os(Windows)
        return .unknown
        #else
        errno = 0
        if kill(pid, 0) != 0 && errno == ESRCH { return .gone }
        guard let observed = startIdentity(pid: pid) else {
            // Exists (or EPERM) but its start cannot be read: not proof of death.
            return kill(pid, 0) != 0 && errno == ESRCH ? .gone : .unknown
        }
        return observed == recordedStart ? .alive : .gone
        #endif
    }
}

// MARK: - Sidecar record

/// On-disk shape of `<root>/.shard-maintenance/owners/<UUID>.json`.
struct HydrangeaShardTempOwner: Codable, Equatable {
    var v: Int
    /// The temp's file name, `.tmp-<UUID>`.
    var temp: String
    /// Directory the temp lives in, relative to the store root ("" for the root itself).
    var directory: String
    var pid: Int32
    var processStart: String
    /// One per `HydrangeaShardTempWriteScope`; lets the sweep tell a re-registered temp apart.
    var instance: String
    var createdAtMs: UInt64

    static let currentVersion = 1
}

enum HydrangeaShardTempSidecar {
    static let directoryName = ".shard-maintenance"
    static let lockName = "lock"
    static let ownersName = "owners"
    static let recordSuffix = ".json"
    static let maximumRecordBytes = 8192
    static let tempPrefix = ".tmp-"

    /// The UUID of a canonical `.tmp-<UUID>` name, else nil.
    static func tempUUID(_ name: String) -> UUID? {
        guard name.hasPrefix(tempPrefix) else { return nil }
        let suffix = String(name.dropFirst(tempPrefix.count))
        guard let uuid = UUID(uuidString: suffix), uuid.uuidString == suffix else { return nil }
        return uuid
    }
}

// MARK: - Writer side

/// What a store write publishes. Metadata (heads, retention ledger, writer epochs, manifests) is
/// rare and large, so its temp gets an owner record. Object blobs are written constantly and are
/// content-addressed: a blob writer takes only the shared lock, and a temp it strands is swept as
/// *legacy* after the age gate — which a live writer's `LOCK_SH` blocks, since the legacy sweep
/// needs `LOCK_EX`.
enum HydrangeaShardTempWriteKind: Sendable, Equatable {
    case metadata
    case blob
}

#if !os(Windows)

/// Held for the duration of one store write: the shared maintenance lock plus, for a metadata
/// write, the ownership record of the temp the write creates. All of it is best effort — a
/// read-only or unwritable sidecar must not fail a write the writer could otherwise complete; the
/// temp then simply falls into the sweep's *legacy* class (age gate + exclusive lock).
final class HydrangeaShardTempWriteScope: @unchecked Sendable {
    private let root: URL
    private let kind: HydrangeaShardTempWriteKind
    private let instance = UUID().uuidString
    private var lockFD: Int32 = -1
    private var ownersFD: Int32 = -1
    private var recorded: [String] = []

    init(root: URL, kind: HydrangeaShardTempWriteKind = .metadata) {
        self.root = root
        self.kind = kind
        acquire()
    }

    deinit { finish() }

    private func acquire() {
        let rootPath = root.path
        // The root may not exist before the very first write; the writer would create it anyway.
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: nil)
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return }
        defer { close(rootFD) }
        guard let sidecarFD = HydrangeaShardTempFS.openDirectory(
            in: rootFD, HydrangeaShardTempSidecar.directoryName, create: true)
        else { return }
        defer { close(sidecarFD) }
        let lock = openat(
            sidecarFD, HydrangeaShardTempSidecar.lockName,
            O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if lock >= 0 {
            var locked = false
            while true {
                if flock(lock, LOCK_SH) == 0 { locked = true; break }
                if errno != EINTR { break }
            }
            if locked { lockFD = lock } else { close(lock) }
        }
        // A blob write leaves no owner record (no `owners/` directory open, so `register` is a
        // no-op): creating and unlinking one per object would double the metadata operations.
        if kind == .metadata {
            ownersFD = HydrangeaShardTempFS.openDirectory(
                in: sidecarFD, HydrangeaShardTempSidecar.ownersName, create: true) ?? -1
        }
    }

    /// `HydrangeaDurableFileWriter.IO.system` with temp creation reported to the sidecar.
    func instrumented(_ base: HydrangeaDurableFileWriter.IO) -> HydrangeaDurableFileWriter.IO {
        var io = base
        let create = base.createExclusive
        io.createExclusive = { [self] path, mode in
            let result = create(path, mode)
            if result.succeeded { register(tempPath: path) }
            return result
        }
        return io
    }

    private func register(tempPath: String) {
        guard ownersFD >= 0, let start = HydrangeaProcessIdentity.current else { return }
        let url = URL(fileURLWithPath: tempPath)
        let name = url.lastPathComponent
        guard let uuid = HydrangeaShardTempSidecar.tempUUID(name) else { return }
        let rootComponents = root.standardizedFileURL.pathComponents
        let parent = url.deletingLastPathComponent().standardizedFileURL.pathComponents
        let relative = parent.starts(with: rootComponents)
            ? parent.dropFirst(rootComponents.count).joined(separator: "/") : ""
        let record = HydrangeaShardTempOwner(
            v: HydrangeaShardTempOwner.currentVersion, temp: name, directory: relative,
            pid: getpid(), processStart: start, instance: instance,
            createdAtMs: UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
        guard let data = try? JSONEncoder().encode(record) else { return }
        let file = uuid.uuidString + HydrangeaShardTempSidecar.recordSuffix
        let fd = openat(ownersFD, file, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        close(fd)
        if written { recorded.append(file) } else { _ = unlinkat(ownersFD, file, 0) }
    }

    /// Drop this write's ownership records and release the shared lock. Idempotent.
    func finish() {
        if ownersFD >= 0 {
            for file in recorded { _ = unlinkat(ownersFD, file, 0) }
            recorded.removeAll()
            close(ownersFD)
            ownersFD = -1
        }
        if lockFD >= 0 {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
            lockFD = -1
        }
    }
}

#else

final class HydrangeaShardTempWriteScope: @unchecked Sendable {
    init(root: URL, kind: HydrangeaShardTempWriteKind = .metadata) {}
    func instrumented(_ base: HydrangeaDurableFileWriter.IO) -> HydrangeaDurableFileWriter.IO { base }
    func finish() {}
}

#endif

// MARK: - Descriptor-relative helpers

#if !os(Windows)

enum HydrangeaShardTempFS {
    /// `openat(parent, name, O_DIRECTORY|O_NOFOLLOW)`, creating the directory when asked. nil for
    /// a missing, non-directory or symlinked entry.
    static func openDirectory(in parent: Int32, _ name: String, create: Bool = false) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(parent, name, flags)
        if fd < 0, create, errno == ENOENT {
            if mkdirat(parent, name, 0o700) == 0 || errno == EEXIST {
                fd = openat(parent, name, flags)
            }
        }
        return fd >= 0 ? fd : nil
    }

    /// Names in the directory behind `fd` (excluding `.` and `..`), reading at most `limit`.
    static func entries(of fd: Int32, limit: Int) -> (names: [String], capped: Bool)? {
        let duplicate = dup(fd)
        guard duplicate >= 0, let dir = fdopendir(duplicate) else {
            if duplicate >= 0 { close(duplicate) }
            return nil
        }
        defer { closedir(dir) }
        // The duplicate shares `fd`'s offset: a second listing of the same directory must not
        // start where the first one ended.
        rewinddir(dir)
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if names.count >= limit { return (names, true) }
            names.append(name)
        }
        return (names, false)
    }

    struct Identity: Equatable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var mtimeSec: Int64
        var mtimeNsec: Int64
        var isRegular: Bool
        var links: UInt64

        init(_ st: stat) {
            device = UInt64(truncatingIfNeeded: st.st_dev)
            inode = UInt64(truncatingIfNeeded: st.st_ino)
            size = Int64(st.st_size)
            #if canImport(Darwin)
            mtimeSec = Int64(st.st_mtimespec.tv_sec)
            mtimeNsec = Int64(st.st_mtimespec.tv_nsec)
            #else
            mtimeSec = Int64(st.st_mtim.tv_sec)
            mtimeNsec = Int64(st.st_mtim.tv_nsec)
            #endif
            isRegular = (st.st_mode & S_IFMT) == S_IFREG
            links = UInt64(truncatingIfNeeded: st.st_nlink)
        }

        var mtime: Double { Double(mtimeSec) + Double(mtimeNsec) / 1e9 }
    }

    static func identity(in parent: Int32, _ name: String) -> Identity? {
        var st = stat()
        guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return Identity(st)
    }

    /// Small regular file read through `O_NOFOLLOW`, capped at `limit` bytes.
    static func readSmallFile(in parent: Int32, _ name: String, limit: Int) -> Data? {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, Int(st.st_size) <= limit
        else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > limit { return nil }
        }
        return data
    }
}

#endif

// MARK: - The sweep

enum HydrangeaShardTempMaintenance {
    /// Test seams. Production uses the defaults.
    struct Hooks: @unchecked Sendable {
        /// Runs after a deletion decision and before the final revalidation; the path is absolute.
        var beforeRevalidate: @Sendable (String) -> Void = { _ in }
        /// `unlinkat` for a temp: returns 0 or an errno.
        var unlinkTemp: @Sendable (Int32, String) -> Int32 = { fd, name in
            #if os(Windows)
            return ENOSYS
            #else
            return unlinkat(fd, name, 0) == 0 ? 0 : errno
            #endif
        }
        var now: @Sendable () -> Date = { Date() }
    }

    static func sweep(
        root: URL, policy: HydrangeaShardTempSweepPolicy, hooks: Hooks = Hooks()
    ) -> HydrangeaShardTempSweepReport {
        #if os(Windows)
        var report = HydrangeaShardTempSweepReport()
        report.unsupported = true
        report.stopReason = "temp sweep is not implemented on this platform"
        return report
        #else
        var pass = Pass(root: root, policy: policy, hooks: hooks)
        pass.run()
        return pass.report
        #endif
    }

    #if !os(Windows)

    private struct Pass {
        let root: URL
        let policy: HydrangeaShardTempSweepPolicy
        let hooks: Hooks
        var report = HydrangeaShardTempSweepReport()
        let started = ProcessInfo.processInfo.systemUptime
        var ownersFD: Int32 = -1
        var sidecarFD: Int32 = -1
        var lockFD: Int32 = -1
        var lockState: LockState = .notTried
        /// UUIDs of every temp seen, so owner records can be reconciled against them.
        var seenTemps: Set<String> = []
        var affected: Set<UUID> = []
        var stopped = false

        enum LockState { case notTried, held, busy }

        init(root: URL, policy: HydrangeaShardTempSweepPolicy, hooks: Hooks) {
            self.root = root
            self.policy = policy
            self.hooks = hooks
        }

        // MARK: Bounds

        var budgetSpent: Bool {
            ProcessInfo.processInfo.systemUptime - started >= policy.timeBudget
        }

        var removalsSpent: Bool { report.removed.count + report.orphanOwnerRecordsRemoved >= policy.maxRemovals }

        mutating func stop(_ reason: String) {
            guard !stopped else { return }
            stopped = true
            report.truncated = true
            report.stopReason = reason
        }

        /// True when the pass may continue.
        mutating func withinBounds() -> Bool {
            if stopped { return false }
            if budgetSpent { stop("time budget exhausted"); return false }
            if report.entriesExamined >= policy.maxEntriesExamined { stop("entry budget exhausted"); return false }
            if removalsSpent { stop("removal budget exhausted"); return false }
            return true
        }

        // MARK: Driver

        mutating func run() {
            let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0 else {
                if errno != ENOENT { report.stopReason = "store root unreadable (errno \(errno))" }
                return
            }
            defer {
                if lockFD >= 0 { _ = flock(lockFD, LOCK_UN); close(lockFD) }
                if ownersFD >= 0 { close(ownersFD) }
                if sidecarFD >= 0 { close(sidecarFD) }
                close(rootFD)
                report.projectsAffected = affected.sorted { $0.uuidString < $1.uuidString }
            }
            if let sidecar = HydrangeaShardTempFS.openDirectory(
                in: rootFD, HydrangeaShardTempSidecar.directoryName)
            {
                sidecarFD = sidecar
                ownersFD = HydrangeaShardTempFS.openDirectory(
                    in: sidecar, HydrangeaShardTempSidecar.ownersName) ?? -1
            }

            sweepDirectory(fd: rootFD, relative: "", project: nil)
            guard let top = HydrangeaShardTempFS.entries(
                of: rootFD, limit: max(0, policy.maxEntriesExamined - report.entriesExamined))
            else { return }
            report.entriesExamined += top.names.count
            if top.capped { stop("entry budget exhausted") }

            for name in top.names.sorted() {
                guard withinBounds() else { break }
                guard let project = UUID(uuidString: name), project.uuidString == name else { continue }
                guard let projectFD = HydrangeaShardTempFS.openDirectory(in: rootFD, name) else {
                    report.skippedDirectories.append(name)
                    continue
                }
                sweepDirectory(fd: projectFD, relative: name, project: project)
                for kind in ["objects", "manifests"] {
                    guard withinBounds() else { break }
                    guard let kindFD = HydrangeaShardTempFS.openDirectory(in: projectFD, kind) else {
                        continue  // absent is normal; a symlink or file is simply not walked
                    }
                    sweepFanOut(fd: kindFD, relative: "\(name)/\(kind)", project: project)
                    close(kindFD)
                }
                close(projectFD)
            }

            if !stopped { reconcileOrphanOwnerRecords() }
        }

        /// `objects/` or `manifests/`: the `<aa>` fan-out children, never `quarantine`.
        mutating func sweepFanOut(fd: Int32, relative: String, project: UUID) {
            guard let listing = HydrangeaShardTempFS.entries(
                of: fd, limit: max(0, policy.maxEntriesExamined - report.entriesExamined))
            else { return }
            report.entriesExamined += listing.names.count
            if listing.capped { stop("entry budget exhausted") }
            for name in listing.names.sorted() {
                guard withinBounds() else { return }
                guard name.count == 2, name != "quarantine",
                      name.allSatisfy({ $0.isHexDigit })
                else { continue }
                guard let childFD = HydrangeaShardTempFS.openDirectory(in: fd, name) else {
                    report.skippedDirectories.append("\(relative)/\(name)")
                    continue
                }
                sweepDirectory(fd: childFD, relative: "\(relative)/\(name)", project: project)
                close(childFD)
            }
        }

        // MARK: One directory

        private struct Candidate {
            let name: String
            let uuid: UUID
            let identity: HydrangeaShardTempFS.Identity
        }

        /// Inventory the recognised temps directly inside `fd`, then decide each.
        mutating func sweepDirectory(fd: Int32, relative: String, project: UUID?) {
            guard withinBounds() else { return }
            guard let listing = HydrangeaShardTempFS.entries(
                of: fd, limit: max(0, policy.maxEntriesExamined - report.entriesExamined))
            else {
                if !relative.isEmpty { report.skippedDirectories.append(relative) }
                return
            }
            report.entriesExamined += listing.names.count
            if listing.capped { stop("entry budget exhausted") }

            var candidates: [Candidate] = []
            for name in listing.names.sorted() {
                guard let uuid = HydrangeaShardTempSidecar.tempUUID(name),
                      let identity = HydrangeaShardTempFS.identity(in: fd, name)
                else { continue }
                seenTemps.insert(uuid.uuidString)
                // Symlinks, directories, sockets: recognised by name, never ours to remove.
                guard identity.isRegular else { continue }
                candidates.append(Candidate(name: name, uuid: uuid, identity: identity))
            }
            report.tempsFound += candidates.count

            for candidate in candidates {
                guard withinBounds() else { return }
                decide(candidate, dirFD: fd, relative: relative, project: project)
            }
        }

        // MARK: Decision

        private enum Basis {
            case recorded(HydrangeaShardTempOwner)
            case legacy
        }

        private mutating func decide(
            _ candidate: Candidate, dirFD: Int32, relative: String, project: UUID?
        ) {
            let path = relative.isEmpty ? candidate.name : "\(relative)/\(candidate.name)"
            let bytes = UInt64(max(0, candidate.identity.size))
            let now = hooks.now().timeIntervalSince1970

            if candidate.identity.links != 1 {
                report.retain(path, bytes: bytes, .multiplyLinked)
                return
            }
            if now - candidate.identity.mtime < policy.minimumAge {
                report.retain(path, bytes: bytes, .fresh)
                return
            }

            let basis: Basis
            switch loadOwner(candidate.uuid) {
            case .record(let owner):
                guard owner.temp == candidate.name else {
                    // A record that names a different temp is not proof about this one.
                    basis = .legacy
                    break
                }
                switch HydrangeaProcessIdentity.liveness(pid: owner.pid, recordedStart: owner.processStart) {
                case .alive:
                    report.retain(path, bytes: bytes, .ownerAlive)
                    return
                case .unknown:
                    report.retain(path, bytes: bytes, .ownerUnknown)
                    return
                case .gone:
                    basis = .recorded(owner)
                }
            case .absent, .unreadable:
                basis = .legacy
            }

            if case .legacy = basis {
                guard policy.sweepLegacy else {
                    report.retain(path, bytes: bytes, .legacyDisabled)
                    return
                }
                guard acquireExclusiveLock() else {
                    report.retain(path, bytes: bytes, .legacyNotQuiescent)
                    return
                }
            }

            hooks.beforeRevalidate(root.appendingPathComponent(path).path)

            // Revalidate immediately before the unlink.
            guard HydrangeaShardTempFS.identity(in: dirFD, candidate.name) == candidate.identity else {
                report.retain(path, bytes: bytes, .changedUnderneath)
                return
            }
            switch basis {
            case .recorded(let owner):
                guard case .record(let again) = loadOwner(candidate.uuid), again == owner,
                      HydrangeaProcessIdentity.liveness(pid: owner.pid, recordedStart: owner.processStart) == .gone
                else {
                    report.retain(path, bytes: bytes, .changedUnderneath)
                    return
                }
            case .legacy:
                // A record may have appeared since the decision (a sidecar-aware writer that
                // raced the lock cannot exist while we hold it, but never rely on one proof).
                if case .record = loadOwner(candidate.uuid) {
                    report.retain(path, bytes: bytes, .changedUnderneath)
                    return
                }
            }

            let failure = hooks.unlinkTemp(dirFD, candidate.name)
            if failure != 0 && failure != ENOENT {
                report.retain(path, bytes: bytes, .removalFailed, errnoValue: failure)
                return
            }
            if failure == 0 {
                report.bytesReclaimed += bytes
                if case .recorded = basis, ownersFD >= 0 {
                    _ = unlinkat(
                        ownersFD, candidate.uuid.uuidString + HydrangeaShardTempSidecar.recordSuffix, 0)
                }
                let removedBasis: HydrangeaShardTempSweepReport.Removed.Basis = {
                    if case .recorded = basis { return .recordedOwnerGone }
                    return .legacyExclusive
                }()
                report.removed.append(.init(path: path, bytes: bytes, basis: removedBasis))
                if let project { affected.insert(project) }
            }
        }

        // MARK: Owner records

        private enum OwnerLookup {
            case record(HydrangeaShardTempOwner)
            case absent
            case unreadable
        }

        private func loadOwner(_ uuid: UUID) -> OwnerLookup {
            guard ownersFD >= 0 else { return .absent }
            let file = uuid.uuidString + HydrangeaShardTempSidecar.recordSuffix
            guard HydrangeaShardTempFS.identity(in: ownersFD, file) != nil else { return .absent }
            guard let data = HydrangeaShardTempFS.readSmallFile(
                in: ownersFD, file, limit: HydrangeaShardTempSidecar.maximumRecordBytes),
                let owner = try? JSONDecoder().decode(HydrangeaShardTempOwner.self, from: data),
                owner.v == HydrangeaShardTempOwner.currentVersion, owner.pid > 0
            else { return .unreadable }
            return .record(owner)
        }

        /// The exclusive maintenance lock, taken at most once per pass and only when a legacy
        /// temp needs it. Non-blocking: a busy lock means a writer (or another sweep) is active.
        private mutating func acquireExclusiveLock() -> Bool {
            switch lockState {
            case .held: return true
            case .busy: return false
            case .notTried: break
            }
            guard sidecarFD >= 0 || ensureSidecar() else {
                lockState = .busy
                return false
            }
            let fd = openat(
                sidecarFD, HydrangeaShardTempSidecar.lockName,
                O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { lockState = .busy; return false }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = fd
                lockState = .held
                return true
            }
            close(fd)
            lockState = .busy
            return false
        }

        /// A store that never ran a sidecar-aware write has no sidecar; the legacy sweep may
        /// create it, because the lock lives there.
        private mutating func ensureSidecar() -> Bool {
            let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0 else { return false }
            defer { close(rootFD) }
            guard let fd = HydrangeaShardTempFS.openDirectory(
                in: rootFD, HydrangeaShardTempSidecar.directoryName, create: true)
            else { return false }
            sidecarFD = fd
            if ownersFD < 0 {
                ownersFD = HydrangeaShardTempFS.openDirectory(in: fd, HydrangeaShardTempSidecar.ownersName) ?? -1
            }
            return true
        }

        /// Records whose temp no longer exists: left by a writer killed after the rename (or
        /// after unlinking its own failed temp) and before it dropped the record. Removed only
        /// when the owner is provably gone — a live writer's just-created record is untouched —
        /// or when the record is unreadable and older than `minimumAge`.
        private mutating func reconcileOrphanOwnerRecords() {
            guard ownersFD >= 0,
                  let listing = HydrangeaShardTempFS.entries(
                    of: ownersFD, limit: max(0, policy.maxEntriesExamined - report.entriesExamined))
            else { return }
            report.entriesExamined += listing.names.count
            if listing.capped { stop("entry budget exhausted"); return }
            let now = hooks.now().timeIntervalSince1970
            for file in listing.names.sorted() {
                guard withinBounds() else { return }
                guard file.hasSuffix(HydrangeaShardTempSidecar.recordSuffix) else { continue }
                let stem = String(file.dropLast(HydrangeaShardTempSidecar.recordSuffix.count))
                guard let uuid = UUID(uuidString: stem), uuid.uuidString == stem,
                      !seenTemps.contains(stem),
                      let identity = HydrangeaShardTempFS.identity(in: ownersFD, file),
                      identity.isRegular
                else { continue }
                var removable = false
                switch loadOwner(uuid) {
                case .record(let owner):
                    removable = HydrangeaProcessIdentity.liveness(
                        pid: owner.pid, recordedStart: owner.processStart) == .gone
                case .unreadable:
                    removable = now - identity.mtime >= policy.minimumAge
                case .absent:
                    removable = false
                }
                guard removable,
                      HydrangeaShardTempFS.identity(in: ownersFD, file) == identity
                else { continue }
                if unlinkat(ownersFD, file, 0) == 0 { report.orphanOwnerRecordsRemoved += 1 }
            }
        }
    }

    #endif
}
