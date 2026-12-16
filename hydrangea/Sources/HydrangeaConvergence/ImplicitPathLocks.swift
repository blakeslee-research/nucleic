import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What a lock authority answered a non-waiting acquire of one path (B5 phase 4).
public enum ImplicitLockOutcome: Sendable, Equatable {
    /// This device now holds the path (or already did).
    case granted
    /// Another holder has it: a session, or another device's implicit lock.
    case denied
    /// No authority answered. Treated as denied: an edit is never streamed on a lock the
    /// authority did not grant (fail closed, as every other lock path is).
    case unavailable
}

/// The lock engine as phase 4 uses it: the project's lock domain, this device's `user@<device>`
/// holder, no waiting. The node implements it over the same `HydrangeaLockManager` the sessions
/// use (this host is the authority) or the lock wire (another host is); tests over a real engine.
public protocol ImplicitLockPort: Sendable {
    /// Takes every path in `paths` that is free and reports each path's answer. A path held by
    /// someone else is `denied` and queues nothing.
    func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome]
    /// Gives `paths` back, unfenced: the "applied to checkout" gate (`ImplicitPathLocks.tick`)
    /// has already held the call until the lane's followers applied the path's last edit.
    func release(paths: [String]) async
    /// Who holds `path` now, when this port can tell: a device or session name for the parked-edit
    /// list. Nil when it cannot (the lock wire's decision names no holder).
    func holder(of path: String) async -> String?
}

public extension ImplicitLockPort {
    func holder(of path: String) async -> String? { nil }
}

/// What setting one newly parked path's local version aside found.
public struct ParkedAside: Sendable, Equatable {
    /// Where the verified copy is, relative to the aside root (`<directory>/<path>`); nil when
    /// there is none: the edit deleted the path, or the copy failed (`failure`).
    public var location: String?
    /// SHA-256 of the local version when it was parked; nil when the path was gone or unreadable.
    public var localDigest: String?
    /// Why no verified copy was made. The edit stays parked (withholding destroys nothing on this
    /// host) and the failure is surfaced with it.
    public var failure: String?

    public init(location: String? = nil, localDigest: String? = nil, failure: String? = nil) {
        self.location = location
        self.localDigest = localDigest
        self.failure = failure
    }
}

/// What the checkout holds at a path, as a restore compares it with the lane's version.
public enum ParkedLocalVersion: Sendable, Equatable {
    case absent
    /// A file or symlink: the digest of its bytes (a symlink: of its target).
    case present(digest: String, executable: Bool, symlink: Bool)
    /// Anything else (a directory now, an unreadable file): not proof of a revert.
    case unreadable
}

/// One parked edit as `parked.json` keeps it.
public struct ParkedRecord: Codable, Sendable, Equatable {
    public var path: String
    public var since: Date
    public var lastAsked: Date
    public var holder: String?
    /// The lane's entry for the path when it was parked, from the owner's shadow; nil for a file
    /// only the edit created.
    public var laneEntry: LaneEntry?
    public var localDigest: String?
    public var aside: String?
    public var asideFailed: String?
}

/// The parked set on disk (`<durabilityStoreRoot>/convergence/parked/<namespace>/parked.json`),
/// written whole and atomically on every park, grant, discard and unpark, so an owner that is
/// killed with an edit parked still knows it is parked when it comes back (D14).
public struct ParkedEditStore: Sendable {
    public static let fileName = "parked.json"

    private struct File: Codable {
        var version = 1
        var parked: [ParkedRecord]
    }

    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public var url: URL { directory.appendingPathComponent(Self.fileName) }

    /// The records on disk. A missing file is none. A file that cannot be read or decoded is moved
    /// aside (never deleted) and reported, and the set starts empty.
    public func load() -> (records: [ParkedRecord], problem: String?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], nil) }
        do {
            let data = try Data(contentsOf: url)
            return (try JSONDecoder().decode(File.self, from: data).parked, nil)
        } catch {
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let aside = directory.appendingPathComponent("\(Self.fileName).unreadable-\(stamp)")
            try? FileManager.default.moveItem(at: url, to: aside)
            return ([], "parked.json unreadable (\(error)); kept as \(aside.lastPathComponent)")
        }
    }

    /// Replaces the file with `records`: temp file, fsync, rename, fsync of the directory.
    public func save(_ records: [ParkedRecord]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(File(parked: records.sorted { $0.path < $1.path }))
        let temp = directory.appendingPathComponent(
            ".\(Self.fileName).tmp-\(UUID().uuidString.prefix(8))")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: temp)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let fd = open(directory.path, O_RDONLY)
        if fd >= 0 {
            _ = fsync(fd)
            _ = close(fd)
        }
    }
}

/// Phase 4's implicit device-user locks (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.3).
///
/// A watcher change in a project root that is not an apply echo is a *device-user edit*. The
/// root lane streams it only while this device holds the path's lock, in the project's lock
/// domain, as `user@<device>`:
///
/// - **Take.** The first edit to a path asks the authority for it without waiting. Granted: the
///   edit streams, and every further edit refreshes the hold. Denied (or no authority): the edit
///   is *parked* — the capture leaves it out of the lane, the local version is copied aside, and
///   the path reports as parked. It is never applied to another root; the holder's own ops will
///   replace it here, the replica backing the local version up first.
/// - **Age.** A hold with no edit for `idle` (60 s) is released.
/// - **Gate.** A release carries a fence, the lane's `opSeq` when the hold ended; the lock goes
///   back to the authority only once every follower of the lane acked that op, so whoever is
///   granted the path next edits a copy that already has the last edit ("applied to checkout",
///   the lock-level form of the mesh ref lease's observed fence). `gateTimeout` bounds the wait
///   for a follower that never acks; the replica's backup-before-overwrite is what protects
///   anything it edited meanwhile.
/// - **Retry.** A parked path is asked for again each tick; once granted it is handed back to the
///   capture, which then streams the edit that was waiting.
///
/// Everything reads the clock it is given, so the node's virtual clock drives the drills.
public actor ImplicitPathLocks {
    public struct Configuration: Sendable, Equatable {
        /// No edit for this long releases a hold.
        public var idle: TimeInterval = 60
        /// The longest a release waits for followers to apply its fence.
        public var gateTimeout: TimeInterval = 30
        /// Parked paths are asked for at most this often.
        public var retryInterval: TimeInterval = 2

        public init(idle: TimeInterval = 60, gateTimeout: TimeInterval = 30, retryInterval: TimeInterval = 2) {
            self.idle = idle
            self.gateTimeout = gateTimeout
            self.retryInterval = retryInterval
        }
    }

    /// What `authorize` decided for a batch of changed paths.
    public struct Authorization: Sendable, Equatable {
        /// This device holds these: stream them.
        public var allowed: Set<String> = []
        /// Another holder has these (or no authority answered): leave them out of the lane.
        public var parked: Set<String> = []
    }

    /// One parked edit as the operator surface lists it.
    public struct ParkedEditState: Sendable, Equatable {
        public var path: String
        /// When the path was first parked; kept across retries, reset by a grant or a discard.
        public var since: Date
        /// When the lock was last asked for.
        public var lastAsked: Date
        /// The device or session the denied answer named; nil when none was named (no authority
        /// answered, or the port cannot tell).
        public var holder: String?
        /// Where the verified aside copy is, relative to the aside root; nil when there is none.
        public var aside: String?
        /// Why the aside copy could not be made, when it could not: the edit is still withheld,
        /// but this host holds no verified copy of it.
        public var asideFailed: String?

        public init(
            path: String, since: Date, lastAsked: Date, holder: String? = nil,
            aside: String? = nil, asideFailed: String? = nil
        ) {
            self.path = path
            self.since = since
            self.lastAsked = lastAsked
            self.holder = holder
            self.aside = aside
            self.asideFailed = asideFailed
        }
    }

    public struct Status: Sendable, Equatable {
        public var held: Set<String>
        /// Paths with an edit waiting on someone else's lock.
        public var parked: Set<String>
        /// Holds whose idle time ran out, waiting for followers to apply their fence.
        public var releasing: Set<String>
        public var unavailable: Int
    }

    private struct Releasing {
        var fence: UInt64
        var since: Date
    }

    private struct Parking {
        var since: Date
        var lastAsked: Date
        var holder: String?
        /// The lane's entry for the path when it was parked (nil: a file only the edit created).
        var laneEntry: LaneEntry?
        /// SHA-256 of the local version when it was parked.
        var localDigest: String?
        /// The verified aside copy, relative to the aside root.
        var aside: String?
        /// Why there is no verified aside copy.
        var asideFailed: String?
    }

    private let port: any ImplicitLockPort
    private let now: @Sendable () -> Date
    private let park: @Sendable (Set<String>) async -> Void
    private let unpark: @Sendable (Set<String>) async -> Void
    private let aside: @Sendable (Set<String>) async -> [String: ParkedAside]
    private let localVersion: @Sendable (String) async -> ParkedLocalVersion
    private let store: ParkedEditStore?
    private let configuration: Configuration
    private var held: [String: Date] = [:]
    private var parked: [String: Parking] = [:]
    private var lastRetry: Date = .distantPast
    private var releasing: [String: Releasing] = [:]
    private var unavailable = 0
    /// The release now on its way to the authority, per path. A path with a release in flight is
    /// NOT asked for again until that release has been answered: an ask that overtook it would be
    /// granted (the authority still shows the holder holding the path), and the release arriving
    /// after it would free the path under a client that believes it holds it (review N6). The actor
    /// is reentrant across the port's awaits, so this is a state, not a lock.
    private var releasesInFlight: [String: Task<Void, Never>] = [:]
    private(set) var released = 0
    private(set) var gateTimeouts = 0

    private var restoreTask: Task<Void, Never>?
    /// Writes of `parked.json` that failed; the set in memory is still right.
    public private(set) var storeFailures = 0
    /// What the last `restoredParked` could not do (an unreadable store), for the node's log.
    public private(set) var restoreProblem: String?
    /// Parked paths a restore found reverted to the lane's version, and so un-parked.
    public private(set) var restoredReverted: Set<String> = []

    /// `park` is told of newly parked paths once per path per parking (the node logs it). `aside`
    /// sets each one's local version aside (verified) and answers what it found; the parking
    /// stands whether or not it could. `unpark` removes those copies again, once the path is
    /// granted (the edit streams) or discarded. `store` keeps the parked set across a restart
    /// (`restoredParked`), judged against `localVersion` when it is read back.
    public init(
        port: any ImplicitLockPort, now: @escaping @Sendable () -> Date,
        configuration: Configuration = .init(),
        park: @escaping @Sendable (Set<String>) async -> Void = { _ in },
        unpark: @escaping @Sendable (Set<String>) async -> Void = { _ in },
        aside: @escaping @Sendable (Set<String>) async -> [String: ParkedAside] = { _ in [:] },
        localVersion: @escaping @Sendable (String) async -> ParkedLocalVersion = { _ in .unreadable },
        store: ParkedEditStore? = nil
    ) {
        self.port = port
        self.now = now
        self.configuration = configuration
        self.park = park
        self.unpark = unpark
        self.aside = aside
        self.localVersion = localVersion
        self.store = store
    }

    /// The parked set a restart must keep out of the lane's seed: each parked path with the lane's
    /// entry for it when it was parked (nil: a file only the edit created, left out of the seed).
    /// The first call reads `parked.json` back; a path whose checkout now equals the lane's
    /// version (the user reverted it) is un-parked there and not returned. Later calls answer
    /// from memory, which is then the truth.
    public func restoredParked() async -> [String: LaneEntry?] {
        if restoreTask == nil { restoreTask = Task { await self.restore() } }
        await restoreTask?.value
        var result: [String: LaneEntry?] = [:]
        for (path, parking) in parked { result.updateValue(parking.laneEntry, forKey: path) }
        return result
    }

    private func restore() async {
        guard let store else { return }
        let loaded = store.load()
        restoreProblem = loaded.problem
        var reverted = Set<String>()
        for record in loaded.records where parked[record.path] == nil {
            let local = await localVersion(record.path)
            if Self.matches(local, laneEntry: record.laneEntry) {
                reverted.insert(record.path)
                continue
            }
            parked[record.path] = Parking(
                since: record.since, lastAsked: record.lastAsked, holder: record.holder,
                laneEntry: record.laneEntry, localDigest: record.localDigest,
                aside: record.aside, asideFailed: record.asideFailed)
        }
        // The aside copies of a reverted edit are left where they are: the user's revert is not
        // a reason to destroy the only copy of what they had.
        restoredReverted = reverted
        if !reverted.isEmpty || loaded.problem != nil { persist() }
    }

    /// Whether the checkout holds the lane's version of a path (nothing, for a path it lacks).
    private static func matches(_ local: ParkedLocalVersion, laneEntry: LaneEntry?) -> Bool {
        switch local {
        case .absent: return laneEntry == nil
        case .unreadable: return false
        case .present(let digest, let executable, let symlink):
            guard let laneEntry, laneEntry.digest == digest,
                (laneEntry.kind == .symlink) == symlink
            else { return false }
            return symlink || laneEntry.executable == executable
        }
    }

    /// Writes the parked set to `parked.json`. A failed write is counted, never fatal: the set in
    /// memory is still what withholds the edits.
    private func persist() {
        guard let store else { return }
        let records = parked.map { path, parking in
            ParkedRecord(
                path: path, since: parking.since, lastAsked: parking.lastAsked,
                holder: parking.holder, laneEntry: parking.laneEntry,
                localDigest: parking.localDigest, aside: parking.aside,
                asideFailed: parking.asideFailed)
        }
        do { try store.save(records) } catch { storeFailures += 1 }
    }

    /// The paths with an edit waiting on someone else's lock, oldest parking first.
    public func parkedEdits() -> [ParkedEditState] {
        parked.map {
            ParkedEditState(
                path: $0.key, since: $0.value.since, lastAsked: $0.value.lastAsked,
                holder: $0.value.holder, aside: $0.value.aside,
                asideFailed: $0.value.asideFailed)
        }.sorted { $0.since != $1.since ? $0.since < $1.since : $0.path < $1.path }
    }

    /// Whether `path` is parked now.
    public func isParked(_ path: String) -> Bool { parked[path] != nil }

    /// Every path parked now, restored ones included: what a capture must leave out of the lane.
    public func parkedPaths() -> Set<String> { Set(parked.keys) }

    /// Stops withholding `path` and removes its aside copies. The caller has already put the
    /// lane's version back (the node's re-seat), so the next capture finds nothing to stream.
    /// False when the path was not parked.
    @discardableResult
    public func discard(_ path: String) async -> Bool {
        guard parked.removeValue(forKey: path) != nil else { return false }
        persist()
        await unpark([path])
        return true
    }

    /// Asks for every parked path now, instead of at the next retry interval. Returns the paths
    /// granted, as `tick` does.
    @discardableResult
    public func retryNow(
        fence: UInt64, fenceApplied: @Sendable (UInt64) -> Bool
    ) async -> Set<String> {
        lastRetry = .distantPast
        return await tick(fence: fence, fenceApplied: fenceApplied)
    }

    public var status: Status {
        Status(
            held: Set(held.keys), parked: Set(parked.keys), releasing: Set(releasing.keys),
            unavailable: unavailable)
    }

    /// The lane captured these changed paths: which of them may it stream.
    /// `laneEntries` is asked once per call, for the paths this call newly parks, and answers the
    /// lane's entry for each (the owner's shadow still holds it: a withheld edit leaves it as it
    /// was); a path it omits is one the lane lacks, an edit that created the file.
    public func authorize(
        _ changed: Set<String>,
        laneEntries: @Sendable (Set<String>) -> [String: LaneEntry] = { _ in [:] }
    ) async -> Authorization {
        var result = Authorization()
        let at = now()
        var wanted: [String] = []
        for path in changed.sorted() {
            if held[path] != nil {
                // A further edit: the hold continues, and an ending one is called off.
                held[path] = at
                releasing[path] = nil
                result.allowed.insert(path)
            } else {
                wanted.append(path)
            }
        }
        guard !wanted.isEmpty else { return result }
        // N6: a path whose release is still on its way is asked for only after it has been answered.
        // Meanwhile another call may have taken one of these paths: it is held then, not wanted.
        // A LOOP, not one wait (review F5): the actor is reentrant across the wait, so another call
        // may have started a NEW release of one of these paths (a path taken and given back) while
        // this one waited for the first; the ask goes out only once none is in flight.
        while wanted.contains(where: { releasesInFlight[$0] != nil }) {
            await waitForReleases(of: wanted)
            var stillWanted: [String] = []
            for path in wanted {
                if held[path] != nil {
                    held[path] = at
                    releasing[path] = nil
                    result.allowed.insert(path)
                } else {
                    stillWanted.append(path)
                }
            }
            wanted = stillWanted
            guard !wanted.isEmpty else { return result }
        }
        let answers = await port.tryAcquire(paths: wanted)
        var newlyParked = Set<String>()
        var granted = Set<String>()
        for path in wanted {
            switch answers[path] ?? .unavailable {
            case .granted:
                held[path] = at
                if parked.removeValue(forKey: path) != nil { granted.insert(path) }
                result.allowed.insert(path)
            case .denied, .unavailable:
                let denied = answers[path] == .denied
                if !denied { unavailable += 1 }
                let holder = denied ? await port.holder(of: path) : nil
                if var existing = parked[path] {
                    existing.lastAsked = at
                    existing.holder = holder
                    parked[path] = existing
                } else {
                    newlyParked.insert(path)
                    parked[path] = Parking(since: at, lastAsked: at, holder: holder)
                }
                result.parked.insert(path)
            }
        }
        if !newlyParked.isEmpty {
            // Durable before the copy is made: a copy of a large file takes a while, and an owner
            // killed meanwhile must still find the edit parked.
            let entries = laneEntries(newlyParked)
            for path in newlyParked { parked[path]?.laneEntry = entries[path] }
            persist()
            let asides = await aside(newlyParked)
            var gone = Set<String>()
            for path in newlyParked {
                guard var parking = parked[path] else {
                    gone.insert(path)
                    continue
                }
                if let found = asides[path] {
                    parking.aside = found.location
                    parking.localDigest = found.localDigest
                    parking.asideFailed = found.failure
                    parked[path] = parking
                }
            }
            persist()
            // Granted or discarded while the copy was made: nothing waits on it any more.
            if !gone.isEmpty { await unpark(gone) }
            await park(newlyParked)
        }
        if !granted.isEmpty {
            persist()
            await unpark(granted)
        }
        return result
    }

    /// One pass of the clock: holds idle for `idle` start releasing against `fence` (the lane's
    /// current `opSeq`), releases whose fence the followers applied (`fenceApplied`) or whose
    /// gate timed out go back to the authority, and parked paths are asked for again. Returns
    /// the parked paths this device was granted now: the capture should look at them again.
    @discardableResult
    public func tick(
        fence: UInt64, fenceApplied: @Sendable (UInt64) -> Bool
    ) async -> Set<String> {
        let at = now()
        for (path, last) in held
        where releasing[path] == nil && at.timeIntervalSince(last) >= configuration.idle {
            releasing[path] = Releasing(fence: fence, since: at)
        }
        var ready: [String] = []
        for (path, state) in releasing {
            if fenceApplied(state.fence) {
                ready.append(path)
            } else if at.timeIntervalSince(state.since) >= configuration.gateTimeout {
                gateTimeouts += 1
                ready.append(path)
            }
        }
        if !ready.isEmpty {
            ready.sort()
            for path in ready {
                held[path] = nil
                releasing[path] = nil
            }
            released += ready.count
            await releaseTracked(ready)
        }
        guard !parked.isEmpty, at.timeIntervalSince(lastRetry) >= configuration.retryInterval
        else { return [] }
        lastRetry = at
        // A parked path whose release is still on its way waits for the next pass (N6).
        let asked = parked.keys.sorted().filter { releasesInFlight[$0] == nil }
        guard !asked.isEmpty else { return [] }
        let answers = await port.tryAcquire(paths: asked)
        var granted = Set<String>()
        for path in asked {
            // A discard while the port answered took the path out: it is not parked any more.
            guard var state = parked[path] else { continue }
            if answers[path] == .granted {
                held[path] = at
                parked[path] = nil
                granted.insert(path)
            } else {
                state.lastAsked = at
                state.holder = answers[path] == .denied ? await port.holder(of: path) : nil
                parked[path] = state
            }
        }
        if !granted.isEmpty {
            persist()
            await unpark(granted)
        }
        return granted
    }

    /// The lane is gone (the project's root is no longer served): give everything back now.
    public func releaseAll() async {
        let paths = held.keys.sorted()
        held.removeAll()
        releasing.removeAll()
        // The parked set leaves memory but stays in `parked.json`: the edits are still on disk
        // and still not the lane's, so whoever serves the root next must find them parked.
        parked.removeAll()
        guard !paths.isEmpty else { return }
        released += paths.count
        await releaseTracked(paths)
    }

    /// Gives `paths` back through the port, and records them as having a release in flight until it
    /// has been answered. The release runs in its own task: a cancelled caller still gives everything
    /// back, and the same task is what an overlapping `authorize` waits for.
    private func releaseTracked(_ paths: [String]) async {
        let port = self.port
        let task = Task { await port.release(paths: paths) }
        for path in paths { releasesInFlight[path] = task }
        await task.value
        for path in paths where releasesInFlight[path] == task { releasesInFlight[path] = nil }
    }

    /// Returns once no release of any of `paths` is in flight (those started later are not waited
    /// for: they belong to a state this call has not seen).
    private func waitForReleases(of paths: [String]) async {
        var seen: [Task<Void, Never>] = []
        for path in paths {
            if let task = releasesInFlight[path], !seen.contains(task) { seen.append(task) }
        }
        for task in seen {
            await task.value
            // An answered release is no longer in flight, whether or not its own caller has run
            // again yet: `authorize` loops until none is, and must not see a finished one.
            for path in paths where releasesInFlight[path] == task { releasesInFlight[path] = nil }
        }
    }
}
