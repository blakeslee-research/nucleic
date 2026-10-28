import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Overview

// The persistent, bounded health log of the Claude token-proxy path (A3 of
// docs/INCIDENT_2026-10-23_CANARY_JETSAM.md). The unified log did not keep the proxy's lifecycle
// across the incident; this log does, as versioned JSONL a person or a script can read after the
// fact. It records which side of the path failed (listener, relay or bridge) and when it recovered.
//
// Schema, version 1 (one JSON object per line, keys sorted):
//
//     v            1
//     seq          per-process sequence number; a gap means a record was dropped or rate limited
//     kind         "event" | "summary"
//     ts           UTC wall time, ISO 8601 with milliseconds
//     mono_ms      monotonic milliseconds since this log was created (never goes backwards)
//     boot         the OS boot identity (changes on reboot)
//     instance     a random id for this process run (changes on every launch)
//     pid          the process id
//     source       registry | listener | bridge-probe | host-probe | log
//     stream       the health stream the record belongs to (the unit rate limits and failure
//                  streaks are tracked for): "listener", "lease", "host-probe", "bridge-probe", ...
//     event        what happened: listener-open, listener-close, listener-unhealthy, probe, ...
//     outcome      ok | failure | recovered | info
//     container    the logical container name (optional)
//     generation   the listener generation the record is about (optional)
//     phase        where in the path it happened: connect | request | response | http | body | lifecycle
//     duration_ms  monotonic duration of the thing measured (optional)
//     num          small integer facts (at most 12 keys, each clamped to +-2^53)
//     detail       a short reason code or phrase, redacted and at most 240 bytes
//     rl           rate-limit bookkeeping: suppressed_before, streak, first_failure_ts,
//                  last_failure_ts, last_recovery_ts, down_ms
//     guest_ts     the guest's own wall time for a record a sandbox bridge produced
//     truncated    true when the free-form parts were dropped to fit the record bound
//
// Records are built from typed fields at explicit call sites: nothing here ever parses a log line.
// A caller can hand over only these fields, so a credential, a request or response body, an auth
// header or a URL cannot be named in a record; `detail` additionally runs through a redactor that
// removes URLs, bearer tokens, key=value secrets, well-known token shapes, long opaque strings and
// home directories.
//
// Durability promise:
//   - Lifecycle transitions (listener open/close/unhealthy/reject, a probe's first failure and its
//     recovery) are written to the file by the next turn of the background queue, and fsynced.
//     They survive a crash of this process and, once fsynced, a power loss.
//   - Counters and periodic summaries are batched. They reach the file within
//     `ProxyHealthConfiguration.counterFlushInterval` (5 s) while the writer is healthy, in the same
//     write as any transition that comes first. A process crash can lose at most that interval of
//     counter records; they are written but not fsynced, so a power loss can lose what the OS had
//     not yet flushed.
//   - A failing writer (full disk, permission) never blocks or throws into the caller. Records stay
//     in the bounded queue and are retried with backoff; once the queue is full the newest are
//     dropped (counters first), and the totals reach the file in a `log-stats` summary as soon as
//     it can be written.
//   - A torn final line (a crash mid-write) is closed with a newline the next time the file is
//     opened, and the reader skips it.
//
// Bounds: the queue holds at most `maxQueuedRecords` records and `maxQueuedBytes` bytes; one
// record is at most `maxRecordBytes`; the disk holds at most `maxFiles` files of `maxFileBytes`
// each (rotating `proxy-health.jsonl` -> `.1.jsonl` -> ...); at most `maxKeys` streams are tracked.
//
// Diagnosing with the two probes: the host probe connects to the proxy's own Unix socket on the
// host; the bridge probe goes guest 127.0.0.1:9098 -> bridge -> relay -> listener.
//
//     host-probe  bridge-probe   it means
//     ok          ok             the transport is healthy end to end
//     ok          failure        the listener answers; the relay or the bridge (or the guest) is the fault
//     failure     failure        the listener is the fault
//     failure     ok             the probes disagree about which socket is the listener's
//
// A success proves transport health only: that a request framed by the listener reached the proxy
// and was answered. It never proves provider auth, the token broker, or the upstream.

// MARK: - Event

public enum ProxyHealthSource: String, Sendable, CaseIterable {
    case registry
    case listener
    case bridgeProbe = "bridge-probe"
    case hostProbe = "host-probe"
    case log
}

public enum ProxyHealthOutcome: String, Sendable, CaseIterable {
    case ok, failure, recovered, info
}

/// How promptly a record must reach the disk (see the durability promise above).
public enum ProxyHealthRecordClass: String, Sendable {
    /// A lifecycle transition: written and fsynced by the next turn of the background queue.
    case transition
    /// A counter or summary: batched, written within the counter flush interval.
    case counter
}

/// What a sandbox bridge, which tracks its own streaks, reports of its last failure streak.
public struct ProxyHealthRetained: Sendable, Equatable {
    public var firstFailureTimestamp: String?
    public var lastRecoveryTimestamp: String?

    public init(firstFailureTimestamp: String? = nil, lastRecoveryTimestamp: String? = nil) {
        self.firstFailureTimestamp = firstFailureTimestamp
        self.lastRecoveryTimestamp = lastRecoveryTimestamp
    }
}

public struct ProxyHealthEvent: Sendable, Equatable {
    public var source: ProxyHealthSource
    public var event: String
    /// The unit failure streaks and rate limits are tracked for; the event name when nil.
    public var stream: String?
    public var outcome: ProxyHealthOutcome
    public var container: String?
    public var generation: UInt64?
    public var phase: String?
    public var durationMillis: Int?
    public var numbers: [String: Int64]
    public var detail: String?
    public var recordClass: ProxyHealthRecordClass
    /// A summary neither starts nor ends a failure streak and is never itself rate limited.
    public var isSummary: Bool
    public var guestTimestamp: String?
    public var retained: ProxyHealthRetained?

    public init(
        source: ProxyHealthSource, event: String, stream: String? = nil,
        outcome: ProxyHealthOutcome, container: String? = nil, generation: UInt64? = nil,
        phase: String? = nil, durationMillis: Int? = nil, numbers: [String: Int64] = [:],
        detail: String? = nil, recordClass: ProxyHealthRecordClass = .transition,
        isSummary: Bool = false, guestTimestamp: String? = nil,
        retained: ProxyHealthRetained? = nil
    ) {
        self.source = source
        self.event = event
        self.stream = stream
        self.outcome = outcome
        self.container = container
        self.generation = generation
        self.phase = phase
        self.durationMillis = durationMillis
        self.numbers = numbers
        self.detail = detail
        self.recordClass = recordClass
        self.isSummary = isSummary
        self.guestTimestamp = guestTimestamp
        self.retained = retained
    }
}

// MARK: - Identity, clock, configuration

/// Who is writing: the OS boot, this process run, and its pid.
public struct ProxyHealthIdentity: Sendable, Equatable {
    public var bootID: String
    public var instanceID: String
    public var pid: Int32

    public init(bootID: String, instanceID: String, pid: Int32) {
        self.bootID = bootID
        self.instanceID = instanceID
        self.pid = pid
    }

    public static func current() -> ProxyHealthIdentity {
        ProxyHealthIdentity(
            bootID: readBootID(), instanceID: UUID().uuidString.lowercased(),
            pid: ProcessInfo.processInfo.processIdentifier)
    }

    private static func readBootID() -> String {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else {
            return "unknown"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else {
            return "unknown"
        }
        return String(cString: buffer).lowercased()
        #elseif os(Linux)
        let raw = (try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)) ?? ""
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return id.isEmpty ? "unknown" : id
        #else
        return "unknown"
        #endif
    }
}

/// The wall and monotonic clocks the log reads; tests drive both by hand.
public struct ProxyHealthClock: Sendable {
    public var wall: @Sendable () -> Date
    public var monotonicNanos: @Sendable () -> UInt64

    public init(wall: @escaping @Sendable () -> Date, monotonicNanos: @escaping @Sendable () -> UInt64) {
        self.wall = wall
        self.monotonicNanos = monotonicNanos
    }

    public static let system = ProxyHealthClock(
        wall: { Date() }, monotonicNanos: { DispatchTime.now().uptimeNanoseconds })
}

public struct ProxyHealthConfiguration: Sendable, Equatable {
    public var directory: URL
    public var fileName = "proxy-health"
    public var maxFileBytes = 1 * 1024 * 1024
    public var maxFiles = 4
    public var maxRecordBytes = 2 * 1024
    public var maxQueuedRecords = 256
    public var maxQueuedBytes = 256 * 1024
    /// The longest a counter record waits for a write while the writer is healthy.
    public var counterFlushInterval: TimeInterval = 5
    public var summaryInterval: TimeInterval = 60
    /// Per stream: records admitted per window, then the extra failure-start/recovery allowance.
    public var rateLimitWindow: TimeInterval = 60
    public var rateLimitBurst = 5
    public var rateLimitBypassBurst = 20
    public var maxKeys = 64
    public var maxNumbers = 12
    public var maxDetailBytes = 240
    public var maxNameBytes = 64
    /// The longest wait between retries of a failing writer.
    public var maxWriteBackoff: TimeInterval = 60

    public init(directory: URL) { self.directory = directory }
}

// MARK: - Redaction

/// The text that may reach a record: bounded, single-line, and stripped of anything credential- or
/// location-shaped. Applied to every free-form field.
public enum ProxyHealthRedaction {
    private static let rules: [(NSRegularExpression, String)] = {
        let table: [(String, String)] = [
            (#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>]+"#, "<url>"),
            (#"(?i)\bbearer\s+[^\s,;"']+"#, "bearer <redacted>"),
            (
                #"(?i)\b(authorization|proxy-authorization|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|token|secret|password|passwd|cookie|set-cookie)\b\s*[:=]\s*[^\s,;"']+"#,
                "$1=<redacted>"
            ),
            (#"\b(?:sk|pk|rk|xai|ghp|gho|ghu|ghs|ya29)[-_][A-Za-z0-9._\-]{8,}"#, "<redacted>"),
            (#"\bgithub_pat_[A-Za-z0-9_]{8,}"#, "<redacted>"),
            (#"\beyJ[A-Za-z0-9_\-]{8,}(?:\.[A-Za-z0-9_\-]*)*"#, "<redacted>"),
            (#"[A-Za-z0-9+/=_\-]{40,}"#, "<redacted>"),
            (#"/(?:Users|home)/[^/\s"']+"#, "/<home>"),
        ]
        return table.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    /// `text` redacted, collapsed to one line and cut to `maxBytes` of UTF-8.
    public static func sanitize(_ text: String, maxBytes: Int) -> String {
        var result = text
        for (regex, template) in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        var line = String.UnicodeScalarView()
        var lastWasSpace = false
        for scalar in result.unicodeScalars {
            let isControl = scalar.value < 0x20 || scalar.value == 0x7f
            if isControl || scalar == " " {
                if !lastWasSpace { line.append(" ") }
                lastWasSpace = true
            } else {
                line.append(scalar)
                lastWasSpace = false
            }
        }
        return truncate(String(line).trimmingCharacters(in: .whitespaces), maxBytes: maxBytes)
    }

    /// A name token: lower-case `[a-z0-9._-]`, never empty, at most `maxBytes`.
    public static func token(_ text: String, maxBytes: Int) -> String {
        var out = ""
        for scalar in text.lowercased().unicodeScalars {
            let ok = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "_" || scalar == "-"
            out.unicodeScalars.append(ok ? scalar : "-")
            if out.utf8.count >= maxBytes { break }
        }
        return out.isEmpty ? "unknown" : out
    }

    static func truncate(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = String.UnicodeScalarView()
        var bytes = 0
        for scalar in text.unicodeScalars {
            let width = String(scalar).utf8.count
            if bytes + width > maxBytes { break }
            out.append(scalar)
            bytes += width
        }
        return String(out)
    }
}

// MARK: - Storage

public enum ProxyHealthStorageError: Error, Equatable, Sendable {
    case openFailed(errno: Int32)
    case writeFailed(errno: Int32)
    case syncFailed(errno: Int32)
    case rotateFailed(errno: Int32)
}

/// Where records go. One writer at a time: the log drains from a single queue.
public protocol ProxyHealthStorage: Sendable {
    /// The active file's size, 0 when it does not exist.
    func activeFileSize() throws -> Int
    /// Append `data` to the active file, creating it (and its directory) as needed.
    func append(_ data: Data, sync: Bool) throws
    /// Move the active file aside, keeping at most `maxFiles` files in all.
    func rotate(maxFiles: Int) throws
}

#if !os(Windows)
/// The log directory's JSONL files: `<name>.jsonl`, `<name>.1.jsonl` (newest rotated), ...
public final class ProxyHealthFileStorage: ProxyHealthStorage, @unchecked Sendable {
    private let directory: URL
    private let name: String
    private let lock = NSLock()
    private var descriptor: Int32 = -1

    public init(directory: URL, name: String = "proxy-health") {
        self.directory = directory
        self.name = name
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    public static func fileName(_ name: String, rotation: Int) -> String {
        rotation == 0 ? "\(name).jsonl" : "\(name).\(rotation).jsonl"
    }

    private func path(_ rotation: Int) -> String {
        directory.appendingPathComponent(Self.fileName(name, rotation: rotation)).path
    }

    public func activeFileSize() throws -> Int {
        lock.withLock {
            var info = stat()
            guard stat(path(0), &info) == 0 else { return 0 }
            return Int(info.st_size)
        }
    }

    public func append(_ data: Data, sync: Bool) throws {
        try lock.withLock {
            try openLocked()
            do {
                try writeAll(data)
                if sync, fsync(descriptor) != 0 { throw ProxyHealthStorageError.syncFailed(errno: errno) }
            } catch {
                // A failed write may have left a torn tail; reopening closes it with a newline.
                close(descriptor)
                descriptor = -1
                throw error
            }
        }
    }

    public func rotate(maxFiles: Int) throws {
        try lock.withLock {
            if descriptor >= 0 { close(descriptor) }
            descriptor = -1
            let keep = max(1, maxFiles)
            // Drop the oldest, then shift every file up one: 0 -> 1, 1 -> 2, ...
            if keep >= 2 {
                _ = unlink(path(keep - 1))
                var index = keep - 2
                while index >= 0 {
                    if rename(path(index), path(index + 1)) != 0, errno != ENOENT {
                        throw ProxyHealthStorageError.rotateFailed(errno: errno)
                    }
                    index -= 1
                }
            } else if unlink(path(0)) != 0, errno != ENOENT {
                throw ProxyHealthStorageError.rotateFailed(errno: errno)
            }
        }
    }

    private func openLocked() throws {
        if descriptor >= 0 { return }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(path(0), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ProxyHealthStorageError.openFailed(errno: errno) }
        descriptor = fd
        // Close a torn final record so the next one starts on its own line.
        if let tail = lastByte(), tail != 0x0A {
            do { try writeAll(Data([0x0A])) } catch {
                close(fd)
                descriptor = -1
                throw error
            }
        }
    }

    private func lastByte() -> UInt8? {
        let reader = open(path(0), O_RDONLY | O_CLOEXEC)
        guard reader >= 0 else { return nil }
        defer { close(reader) }
        var info = stat()
        guard fstat(reader, &info) == 0, info.st_size > 0 else { return nil }
        var byte: UInt8 = 0
        guard pread(reader, &byte, 1, info.st_size - 1) == 1 else { return nil }
        return byte
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let written = write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ProxyHealthStorageError.writeFailed(errno: errno)
                }
                offset += written
            }
        }
    }
}
#endif

// MARK: - Scheduling

/// Runs work later on a background queue. Tests replace it with a hand-driven one.
public protocol ProxyHealthScheduling: Sendable {
    func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void)
}

public struct ProxyHealthDispatchScheduler: ProxyHealthScheduling {
    private let queue: DispatchQueue

    public init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    public func schedule(after delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        if delay <= 0 {
            queue.async(execute: work)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}

// MARK: - The log

public final class ProxyHealthLog: @unchecked Sendable {
    public struct Statistics: Sendable, Equatable {
        /// Records accepted into the queue.
        public var enqueued = 0
        /// Lines written to storage.
        public var written = 0
        public var rateLimited = 0
        public var droppedQueueFull = 0
        public var droppedTooLarge = 0
        public var droppedInvalid = 0
        public var writeFailures = 0
        public var rotations = 0
        public var keyOverflows = 0
        public var queuedRecords = 0
        public var queuedBytes = 0
        public var queueHighWaterRecords = 0
        public var trackedKeys = 0

        public var totalDropped: Int { droppedQueueFull + droppedTooLarge + droppedInvalid }
    }

    private struct QueuedLine {
        var data: Data
        var recordClass: ProxyHealthRecordClass
    }

    private struct KeyState {
        var windowStart: UInt64
        var emitted = 0
        var bypassEmitted = 0
        var suppressedPending = 0
        // Since the last summary.
        var ok = 0
        var failure = 0
        var recovered = 0
        var info = 0
        var suppressed = 0
        var durationMax = 0
        var durationSum = 0
        // The failure streak.
        var failing = false
        var streak = 0
        var firstFailureTimestamp: String?
        var firstFailureMono: UInt64 = 0
        var lastFailureTimestamp: String?
        var lastRecoveryTimestamp: String?

        var hasCounts: Bool { ok + failure + recovered + info + suppressed > 0 }
    }

    private let configuration: ProxyHealthConfiguration
    private let identity: ProxyHealthIdentity
    private let clock: ProxyHealthClock
    private let scheduler: ProxyHealthScheduling
    private let storage: ProxyHealthStorage?
    private let startNanos: UInt64

    private let lock = NSLock()
    private var queue: [QueuedLine] = []
    private var queuedBytes = 0
    private var sequence: UInt64 = 0
    private var keys: [String: KeyState] = [:]
    private var stats = Statistics()
    private var draining = false
    private var scheduledDrainDeadline: UInt64?
    private var failureStreak = 0
    private var summaryTimerArmed = false
    private var lastReportedStats: Statistics?

    /// - Parameters:
    ///   - storage: nil disables the log: `record` returns at once and nothing is queued.
    ///   - scheduler: runs drains and the summary timer.
    public init(
        configuration: ProxyHealthConfiguration, identity: ProxyHealthIdentity = .current(),
        clock: ProxyHealthClock = .system, scheduler: ProxyHealthScheduling? = nil,
        storage: ProxyHealthStorage?
    ) {
        self.configuration = configuration
        self.identity = identity
        self.clock = clock
        self.scheduler = scheduler ?? ProxyHealthDispatchScheduler(label: "com.nucleic.proxy-health")
        self.storage = storage
        self.startNanos = clock.monotonicNanos()
    }

    public var isEnabled: Bool { storage != nil }

    public var statistics: Statistics {
        lock.withLock {
            var snapshot = stats
            snapshot.queuedRecords = queue.count
            snapshot.queuedBytes = queuedBytes
            snapshot.trackedKeys = keys.count
            return snapshot
        }
    }

    // MARK: Recording

    /// Accept `event`. Never blocks on storage, never throws, and drops (counting the drop) rather
    /// than wait: token serving must not depend on this log.
    public func record(_ event: ProxyHealthEvent) {
        guard storage != nil else { return }
        let nowNanos = clock.monotonicNanos()
        let wall = clock.wall()
        let prompt = lock.withLock { admitLocked(event, nowNanos: nowNanos, wall: wall) }
        if let prompt { scheduleDrain(prompt: prompt) }
    }

    /// Emit a summary for every stream with activity since the last one, and the log's own
    /// statistics when they changed. The periodic timer calls this; tests call it directly.
    public func tick() {
        guard storage != nil else { return }
        let nowNanos = clock.monotonicNanos()
        let wall = clock.wall()
        let queued: Bool = lock.withLock {
            // The log's own totals first: they are the account of everything else that was lost.
            var any = enqueueStatsLocked(
                reason: "periodic", recordClass: .counter, nowNanos: nowNanos, wall: wall,
                onlyIfChanged: true)
            for key in keys.keys.sorted() {
                guard var state = keys[key] else { continue }
                if state.hasCounts || state.failing {
                    any = enqueueSummaryLocked(key: key, state: state, nowNanos: nowNanos, wall: wall) || any
                }
                if !state.hasCounts && !state.failing {
                    keys.removeValue(forKey: key)
                    continue
                }
                state.ok = 0; state.failure = 0; state.recovered = 0; state.info = 0
                state.suppressed = 0; state.durationMax = 0; state.durationSum = 0
                keys[key] = state
            }
            return any
        }
        if queued { scheduleDrain(prompt: false) }
    }

    /// Start the periodic summary timer (idempotent: at most one timer is ever pending).
    public func startSummaries() {
        guard storage != nil else { return }
        let arm: Bool = lock.withLock {
            let wasArmed = summaryTimerArmed
            summaryTimerArmed = true
            return !wasArmed
        }
        if arm { armSummaryTimer() }
    }

    public func stopSummaries() {
        lock.withLock { summaryTimerArmed = false }
    }

    /// Whether the summary timer is armed.
    public var summariesRunning: Bool { lock.withLock { summaryTimerArmed } }

    private func armSummaryTimer() {
        scheduler.schedule(after: configuration.summaryInterval) { [weak self] in
            guard let self, self.lock.withLock({ self.summaryTimerArmed }) else { return }
            self.tick()
            self.armSummaryTimer()
        }
    }

    /// Write everything queued, now, on the calling thread. For shutdown: bounded by the queue
    /// bounds, and a failing storage ends it after one failed attempt.
    public func flush() {
        guard storage != nil else { return }
        while drain() {}
    }

    // MARK: Admission

    /// Returns whether the caller must schedule a prompt (true) or counter (false) drain, nil when
    /// nothing was enqueued. Holds `lock`.
    private func admitLocked(_ raw: ProxyHealthEvent, nowNanos: UInt64, wall: Date) -> Bool? {
        let event = sanitize(raw)
        let key = keyName(event)
        let timestamp = Self.timestamp(wall)
        var effective = event.outcome

        var state = stateLocked(for: key, nowNanos: nowNanos)
        let duration = max(0, event.durationMillis ?? 0)
        state.durationMax = max(state.durationMax, duration)
        state.durationSum += duration

        var bypass = false
        var recoveryInfo: (streak: Int, first: String?, downMillis: Int)?
        if event.isSummary {
            state.info += 1
        } else {
            switch event.outcome {
            case .failure:
                state.failure += 1
                if !state.failing {
                    state.failing = true
                    state.streak = 0
                    state.firstFailureTimestamp = timestamp
                    state.firstFailureMono = nowNanos
                    bypass = true
                }
                state.streak += 1
                state.lastFailureTimestamp = timestamp
            case .ok, .recovered:
                if state.failing {
                    effective = .recovered
                    state.recovered += 1
                    bypass = true
                    recoveryInfo = (
                        state.streak, state.firstFailureTimestamp,
                        Int((nowNanos &- state.firstFailureMono) / 1_000_000)
                    )
                    state.lastRecoveryTimestamp = timestamp
                    state.failing = false
                    state.streak = 0
                } else if event.outcome == .recovered {
                    state.recovered += 1
                    state.lastRecoveryTimestamp = timestamp
                } else {
                    state.ok += 1
                }
            case .info:
                state.info += 1
            }
        }

        // The window: a fixed span per stream.
        if Double(nowNanos &- state.windowStart) / 1e9 >= configuration.rateLimitWindow {
            state.windowStart = nowNanos
            state.emitted = 0
            state.bypassEmitted = 0
        }
        let admitted: Bool
        if event.isSummary {
            admitted = true
        } else if bypass && state.bypassEmitted < configuration.rateLimitBypassBurst {
            state.bypassEmitted += 1
            admitted = true
        } else if state.emitted < configuration.rateLimitBurst {
            state.emitted += 1
            admitted = true
        } else {
            admitted = false
        }
        let storeKey = storedKey(key)
        guard admitted else {
            state.suppressedPending += 1
            state.suppressed += 1
            stats.rateLimited += 1
            keys[storeKey] = state
            return nil
        }

        var limit: [String: Any] = [:]
        if state.suppressedPending > 0 { limit["suppressed_before"] = state.suppressedPending }
        if let recoveryInfo {
            limit["streak"] = recoveryInfo.streak
            if let first = recoveryInfo.first { limit["first_failure_ts"] = first }
            limit["down_ms"] = recoveryInfo.downMillis
            limit["last_recovery_ts"] = timestamp
        } else if state.failing, effective == .failure {
            limit["streak"] = state.streak
            if let first = state.firstFailureTimestamp { limit["first_failure_ts"] = first }
        }
        if let retained = event.retained {
            if let first = retained.firstFailureTimestamp { limit["first_failure_ts"] = first }
            if let last = retained.lastRecoveryTimestamp { limit["last_recovery_ts"] = last }
        }
        state.suppressedPending = 0
        keys[storeKey] = state

        let cls: ProxyHealthRecordClass =
            (effective == .failure || effective == .recovered) ? .transition : event.recordClass
        guard
            let line = encodeLocked(
                kind: event.isSummary ? "summary" : "event", event: event, outcome: effective,
                limit: limit, nowNanos: nowNanos, timestamp: timestamp)
        else { return nil }
        guard enqueueLocked(line, recordClass: cls) else { return nil }
        return cls == .transition
    }

    private func sanitize(_ event: ProxyHealthEvent) -> ProxyHealthEvent {
        var out = event
        let nameBytes = configuration.maxNameBytes
        out.event = ProxyHealthRedaction.token(event.event, maxBytes: nameBytes)
        out.stream = event.stream.map { ProxyHealthRedaction.token($0, maxBytes: nameBytes) }
        out.container = event.container.map {
            ProxyHealthRedaction.token(
                ProxyHealthRedaction.sanitize($0, maxBytes: nameBytes), maxBytes: nameBytes)
        }
        out.phase = event.phase.map { ProxyHealthRedaction.token($0, maxBytes: nameBytes) }
        out.detail = event.detail.map {
            ProxyHealthRedaction.sanitize($0, maxBytes: configuration.maxDetailBytes)
        }
        out.guestTimestamp = event.guestTimestamp.flatMap(Self.validTimestamp)
        out.durationMillis = event.durationMillis.map { max(0, min($0, Int(Self.numberLimit))) }
        var numbers: [String: Int64] = [:]
        for name in event.numbers.keys.sorted().prefix(configuration.maxNumbers) {
            numbers[ProxyHealthRedaction.token(name, maxBytes: 32)] =
                max(-Self.numberLimit, min(Self.numberLimit, event.numbers[name] ?? 0))
        }
        out.numbers = numbers
        if let retained = event.retained {
            out.retained = ProxyHealthRetained(
                firstFailureTimestamp: retained.firstFailureTimestamp.flatMap(Self.validTimestamp),
                lastRecoveryTimestamp: retained.lastRecoveryTimestamp.flatMap(Self.validTimestamp))
        }
        return out
    }

    private func keyName(_ event: ProxyHealthEvent) -> String {
        "\(event.source.rawValue)/\(event.container ?? "-")/\(event.stream ?? event.event)"
    }

    /// The key a state is stored under: itself, or the shared overflow key once the table is full.
    private func storedKey(_ key: String) -> String {
        keys[key] != nil || keys.count < configuration.maxKeys ? key : "log/-/overflow"
    }

    private func stateLocked(for key: String, nowNanos: UInt64) -> KeyState {
        if let existing = keys[key] { return existing }
        if keys.count >= configuration.maxKeys {
            stats.keyOverflows += 1
            return keys["log/-/overflow"] ?? KeyState(windowStart: nowNanos)
        }
        return KeyState(windowStart: nowNanos)
    }

    // MARK: Encoding

    static let numberLimit: Int64 = 9_007_199_254_740_991

    private func encodeLocked(
        kind: String, event: ProxyHealthEvent, outcome: ProxyHealthOutcome, limit: [String: Any],
        nowNanos: UInt64, timestamp: String
    ) -> Data? {
        sequence &+= 1
        var object: [String: Any] = [
            "v": 1,
            "seq": sequence,
            "kind": kind,
            "ts": timestamp,
            "mono_ms": (nowNanos &- startNanos) / 1_000_000,
            "boot": identity.bootID,
            "instance": identity.instanceID,
            "pid": Int(identity.pid),
            "source": event.source.rawValue,
            "stream": event.stream ?? event.event,
            "event": event.event,
            "outcome": outcome.rawValue,
        ]
        if let container = event.container { object["container"] = container }
        if let generation = event.generation { object["generation"] = generation }
        if let phase = event.phase { object["phase"] = phase }
        if let duration = event.durationMillis { object["duration_ms"] = duration }
        if !event.numbers.isEmpty { object["num"] = event.numbers }
        if let detail = event.detail, !detail.isEmpty { object["detail"] = detail }
        if let guest = event.guestTimestamp { object["guest_ts"] = guest }
        if !limit.isEmpty { object["rl"] = limit }
        if let data = serialize(object), data.count <= configuration.maxRecordBytes { return data }
        // Too big: keep the identity and the reason, lose the free-form parts.
        object.removeValue(forKey: "num")
        object.removeValue(forKey: "detail")
        object["truncated"] = true
        if let data = serialize(object), data.count <= configuration.maxRecordBytes { return data }
        stats.droppedTooLarge += 1
        return nil
    }

    private func serialize(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
            var data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else {
            stats.droppedInvalid += 1
            return nil
        }
        data.append(0x0A)
        return data
    }

    private func enqueueSummaryLocked(
        key: String, state: KeyState, nowNanos: UInt64, wall: Date
    ) -> Bool {
        let parts = key.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let source = ProxyHealthSource(rawValue: String(parts[0])) else {
            return false
        }
        var numbers: [String: Int64] = [
            "ok": Int64(state.ok), "failure": Int64(state.failure),
            "recovered": Int64(state.recovered), "info": Int64(state.info),
            "suppressed": Int64(state.suppressed), "duration_max_ms": Int64(state.durationMax),
            "duration_sum_ms": Int64(state.durationSum),
            "window_ms": Int64(configuration.summaryInterval * 1000),
        ]
        if state.failing { numbers["failing_streak"] = Int64(state.streak) }
        var limit: [String: Any] = [:]
        if state.failing { limit["streak"] = state.streak }
        if let first = state.firstFailureTimestamp { limit["first_failure_ts"] = first }
        if let last = state.lastFailureTimestamp { limit["last_failure_ts"] = last }
        if let recovery = state.lastRecoveryTimestamp { limit["last_recovery_ts"] = recovery }
        let event = ProxyHealthEvent(
            source: source, event: "stream-summary", stream: String(parts[2]),
            outcome: state.failing ? .failure : .info,
            container: parts[1] == "-" ? nil : String(parts[1]), numbers: numbers,
            detail: state.failing ? "failing" : nil, recordClass: .counter, isSummary: true)
        guard
            let line = encodeLocked(
                kind: "summary", event: event, outcome: event.outcome, limit: limit,
                nowNanos: nowNanos, timestamp: Self.timestamp(wall))
        else { return false }
        return enqueueLocked(line, recordClass: .counter)
    }

    /// The log's own totals, so a dropped or suppressed record is still accounted for.
    private func enqueueStatsLocked(
        reason: String, recordClass: ProxyHealthRecordClass, nowNanos: UInt64, wall: Date,
        onlyIfChanged: Bool
    ) -> Bool {
        let totals = [
            stats.rateLimited, stats.droppedQueueFull, stats.droppedTooLarge, stats.droppedInvalid,
            stats.writeFailures, stats.rotations, stats.keyOverflows,
        ]
        let snapshot = Statistics(
            rateLimited: totals[0], droppedQueueFull: totals[1], droppedTooLarge: totals[2],
            droppedInvalid: totals[3], writeFailures: totals[4], rotations: totals[5],
            keyOverflows: totals[6])
        if onlyIfChanged {
            if let last = lastReportedStats {
                if last == snapshot { return false }
            } else if totals[0] + totals[1] + totals[2] + totals[3] + totals[4] + totals[6] == 0 {
                return false
            }
        }
        lastReportedStats = snapshot
        let numbers: [String: Int64] = [
            "rate_limited": Int64(totals[0]), "dropped_queue_full": Int64(totals[1]),
            "dropped_too_large": Int64(totals[2]), "dropped_invalid": Int64(totals[3]),
            "write_failures": Int64(totals[4]), "rotations": Int64(totals[5]),
            "key_overflows": Int64(totals[6]), "queue_high_water": Int64(stats.queueHighWaterRecords),
        ]
        let event = ProxyHealthEvent(
            source: .log, event: "log-stats",
            outcome: stats.totalDropped + stats.writeFailures > 0 ? .failure : .info,
            numbers: numbers, detail: reason, recordClass: recordClass, isSummary: true)
        guard
            let line = encodeLocked(
                kind: "summary", event: event, outcome: event.outcome, limit: [:], nowNanos: nowNanos,
                timestamp: Self.timestamp(wall))
        else { return false }
        return enqueueLocked(line, recordClass: recordClass)
    }

    // MARK: Queue

    /// Add a finished line within the queue bounds. A transition evicts the oldest counter lines to
    /// make room; anything else that does not fit is dropped and counted. Holds `lock`.
    private func enqueueLocked(_ line: Data, recordClass: ProxyHealthRecordClass) -> Bool {
        func fits() -> Bool {
            queue.count < configuration.maxQueuedRecords
                && queuedBytes + line.count <= configuration.maxQueuedBytes
        }
        if !fits(), recordClass == .transition {
            while !fits(), let index = queue.firstIndex(where: { $0.recordClass == .counter }) {
                queuedBytes -= queue[index].data.count
                queue.remove(at: index)
                stats.droppedQueueFull += 1
            }
        }
        guard fits() else {
            stats.droppedQueueFull += 1
            return false
        }
        queue.append(QueuedLine(data: line, recordClass: recordClass))
        queuedBytes += line.count
        stats.enqueued += 1
        stats.queueHighWaterRecords = max(stats.queueHighWaterRecords, queue.count)
        return true
    }

    // MARK: Draining

    private func scheduleDrain(prompt: Bool) {
        let nowNanos = clock.monotonicNanos()
        let plan: TimeInterval? = lock.withLock {
            var delay = prompt ? 0 : configuration.counterFlushInterval
            if failureStreak > 0 {
                let backoff = min(configuration.maxWriteBackoff, pow(2, Double(min(failureStreak, 10))))
                delay = max(delay, backoff)
            }
            // A running drain reschedules itself if lines remain when it finishes.
            if draining { return nil }
            let deadline = nowNanos &+ UInt64(delay * 1e9)
            if let pending = scheduledDrainDeadline, pending <= deadline { return nil }
            scheduledDrainDeadline = deadline
            return delay
        }
        guard let plan else { return }
        scheduler.schedule(after: plan) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.scheduledDrainDeadline = nil }
            self.drain()
        }
    }

    /// Write one batch. Returns true when it wrote one and more lines are waiting.
    @discardableResult
    private func drain() -> Bool {
        guard let storage else { return false }
        var batch: [QueuedLine] = []
        var batchBytes = 0
        let started: Bool = lock.withLock {
            if draining || queue.isEmpty { return false }
            draining = true
            while let first = queue.first,
                batch.isEmpty || batchBytes + first.data.count <= configuration.maxFileBytes
            {
                batch.append(first)
                batchBytes += first.data.count
                queue.removeFirst()
            }
            queuedBytes -= batchBytes
            return true
        }
        guard started else { return false }
        let hasTransition = batch.contains { $0.recordClass == .transition }

        var rotated = false
        var failed = false
        do {
            let size = try storage.activeFileSize()
            if size > 0, size + batchBytes > configuration.maxFileBytes {
                try storage.rotate(maxFiles: configuration.maxFiles)
                rotated = true
            }
            var data = Data(capacity: batchBytes)
            for line in batch { data.append(line.data) }
            try storage.append(data, sync: hasTransition)
        } catch {
            failed = true
        }

        let nowNanos = clock.monotonicNanos()
        let wall = clock.wall()
        let next: (more: Bool, prompt: Bool) = lock.withLock {
            draining = false
            if rotated { stats.rotations += 1 }
            if failed {
                stats.writeFailures += 1
                failureStreak += 1
                // The batch goes back to the head of the queue, within the bounds: whatever no
                // longer fits is dropped.
                for line in batch.reversed() {
                    if queue.count < configuration.maxQueuedRecords,
                        queuedBytes + line.data.count <= configuration.maxQueuedBytes
                    {
                        queue.insert(line, at: 0)
                        queuedBytes += line.data.count
                    } else {
                        stats.droppedQueueFull += 1
                    }
                }
            } else {
                stats.written += batch.count
                if failureStreak > 0 {
                    failureStreak = 0
                    _ = enqueueStatsLocked(
                        reason: "writer-recovered", recordClass: .transition, nowNanos: nowNanos,
                        wall: wall, onlyIfChanged: false)
                }
            }
            return (!queue.isEmpty, queue.contains { $0.recordClass == .transition })
        }
        if next.more { scheduleDrain(prompt: next.prompt) }
        return next.more && !failed
    }

    // MARK: Time

    static func timestamp(_ date: Date) -> String {
        let millis = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        var days = millis / 86_400_000
        var remainder = millis % 86_400_000
        if remainder < 0 {
            remainder += 86_400_000
            days -= 1
        }
        // Days since 1970-01-01 to a civil date (Howard Hinnant's algorithm).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        let hour = remainder / 3_600_000
        let minute = (remainder / 60_000) % 60
        let second = (remainder / 1000) % 60
        let milli = remainder % 1000
        return String(
            format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld.%03lldZ", year, month, day, hour, minute,
            second, milli)
    }

    /// `text` when it has the shape `timestamp(_:)` produces.
    static func validTimestamp(_ text: String) -> String? {
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,3})?Z$"#
        return text.range(of: pattern, options: .regularExpression) != nil ? text : nil
    }
}

extension ProxyHealthLog.Statistics {
    init(
        rateLimited: Int, droppedQueueFull: Int, droppedTooLarge: Int, droppedInvalid: Int,
        writeFailures: Int, rotations: Int, keyOverflows: Int
    ) {
        self.init()
        self.rateLimited = rateLimited
        self.droppedQueueFull = droppedQueueFull
        self.droppedTooLarge = droppedTooLarge
        self.droppedInvalid = droppedInvalid
        self.writeFailures = writeFailures
        self.rotations = rotations
        self.keyOverflows = keyOverflows
    }
}

// MARK: - Reader

/// The result of reading a log back: every complete JSON record, and what was skipped.
public struct ProxyHealthReadResult: Sendable, Equatable {
    /// Complete records, oldest file first.
    public var lines: [String]
    /// A final line without a newline that did not parse: a write cut short.
    public var tornTail: String?
    /// Lines in the middle of a file that did not parse.
    public var corruptLines: Int
}

public enum ProxyHealthLogReader {
    /// Read the active file and its rotations, oldest first.
    public static func read(
        directory: URL, name: String = "proxy-health", maxFiles: Int = 8
    ) -> ProxyHealthReadResult {
        var result = ProxyHealthReadResult(lines: [], tornTail: nil, corruptLines: 0)
        for rotation in stride(from: maxFiles - 1, through: 0, by: -1) {
            let file = rotation == 0 ? "\(name).jsonl" : "\(name).\(rotation).jsonl"
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(file)),
                let text = String(data: data, encoding: .utf8)
            else { continue }
            let endsWithNewline = text.hasSuffix("\n")
            let rows = text.split(separator: "\n", omittingEmptySubsequences: true)
            for (index, row) in rows.enumerated() {
                let parses = (try? JSONSerialization.jsonObject(with: Data(row.utf8))) is [String: Any]
                if parses {
                    result.lines.append(String(row))
                } else if index == rows.count - 1 && !endsWithNewline {
                    result.tornTail = String(row)
                } else {
                    result.corruptLines += 1
                }
            }
        }
        return result
    }
}

// MARK: - The sandbox bridge's lines

/// The structured lines the sandbox bridge (`containers/nucleic-sandbox/control-bridge.js`) writes
/// for its health probe: `nucleic-proxy-health <json>`. The marker and a strict schema are the
/// whole contract, so ingesting one is routing a typed record, not interpreting prose; anything
/// outside the schema is refused.
public enum ProxyHealthBridgeLine {
    public static let marker = "nucleic-proxy-health "
    static let maxLineBytes = 4096
    static let events: Set<String> = [
        "probe-failure", "probe-recovery", "probe-summary", "probe-start", "probe-stop",
    ]
    static let phases: Set<String> = ["connect", "request", "response", "http", "body", "lifecycle"]

    /// The event a bridge line carries, or nil when it is not a valid one.
    public static func parse(_ line: String, container: String) -> ProxyHealthEvent? {
        guard line.hasPrefix(marker), line.utf8.count <= maxLineBytes,
            let object = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(marker.count).utf8))
                as? [String: Any],
            (object["v"] as? Int) == 1,
            let eventName = object["event"] as? String, events.contains(eventName),
            let outcomeName = object["outcome"] as? String,
            let outcome = ProxyHealthOutcome(rawValue: outcomeName)
        else { return nil }
        let isSummary = eventName == "probe-summary"
        var numbers: [String: Int64] = [:]
        if let raw = object["num"] as? [String: Any] {
            for (name, value) in raw {
                guard name.range(of: #"^[a-z][a-z0-9_]{0,31}$"#, options: .regularExpression) != nil,
                    let number = value as? Int
                else { return nil }
                numbers[name] = Int64(number)
            }
        }
        let phase = object["phase"] as? String
        if let phase, !phases.contains(phase) { return nil }
        let code = object["code"] as? String
        if let code, code.range(of: #"^[a-z0-9-]{1,32}$"#, options: .regularExpression) == nil { return nil }
        let retained = ProxyHealthRetained(
            firstFailureTimestamp: object["first_failure_ts"] as? String,
            lastRecoveryTimestamp: object["last_recovery_ts"] as? String)
        let transition = (outcome == .failure || outcome == .recovered) && !isSummary
        return ProxyHealthEvent(
            source: .bridgeProbe, event: eventName,
            stream: isSummary ? "bridge-probe-summary" : "bridge-probe",
            outcome: isSummary ? .info : outcome, container: container,
            generation: (object["generation"] as? Int).map(UInt64.init(clamping:)), phase: phase,
            durationMillis: object["duration_ms"] as? Int, numbers: numbers,
            detail: code.map { "code=\($0)" }, recordClass: transition ? .transition : .counter,
            isSummary: isSummary, guestTimestamp: object["ts"] as? String,
            retained: isSummary ? retained : nil)
    }
}

// MARK: - Host-local probe

public struct ProxyHealthProbeResult: Sendable, Equatable {
    public var ok: Bool
    /// `ok`, or why the probe failed: connect-enoent, connect-refused, read-timeout, reset, eof,
    /// http-503, bad-body, service-mismatch, ...
    public var code: String
    /// Where it failed: connect | request | response | http | body.
    public var phase: String
    public var durationMillis: Int
    /// The `generation` the listener reported.
    public var generation: UInt64?

    public init(ok: Bool, code: String, phase: String, durationMillis: Int, generation: UInt64? = nil) {
        self.ok = ok
        self.code = code
        self.phase = phase
        self.durationMillis = durationMillis
        self.generation = generation
    }
}

/// Reads the proxy's health answer, strictly: status 200 and exactly service/version/generation.
public enum ProxyHealthResponse {
    public static let service = "claude-token-proxy"
    public static let version = 1
    public static let path = "/__proxy/health"

    public static func request() -> Data {
        Data(
            "GET \(path) HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
                .utf8)
    }

    /// nil while the response is incomplete; otherwise its verdict. `eof` says the peer closed.
    public static func evaluate(
        _ raw: Data, eof: Bool
    ) -> (code: String, phase: String, generation: UInt64?)? {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = raw.range(of: separator) else {
            return eof ? ("eof", "response", nil) : nil
        }
        let head = String(decoding: raw[raw.startIndex..<end.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let status = lines.first.flatMap { $0.split(separator: " ").dropFirst().first }.flatMap { Int($0) }
        guard let status else { return ("bad-response", "http", nil) }
        guard status == 200 else { return ("http-\(status)", "http", nil) }
        var length: Int?
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        let body = raw[end.upperBound...]
        if let length, body.count < length { return eof ? ("eof", "body", nil) : nil }
        if length == nil, !eof { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
            Set(object.keys) == ["service", "version", "generation"],
            let generation = object["generation"] as? Int, generation >= 0
        else { return ("bad-body", "body", nil) }
        guard (object["service"] as? String) == service, (object["version"] as? Int) == version else {
            return ("service-mismatch", "body", nil)
        }
        return ("ok", "body", UInt64(generation))
    }
}

#if !os(Windows)
/// One connection to the proxy's own Unix socket on the host, bypassing the relay and the bridge.
public enum ProxyHealthUnixProbe {
    private static let maximumResponseBytes = 8 * 1024

    public static func run(path: String, timeout: TimeInterval) -> ProxyHealthProbeResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = started &+ UInt64(max(0.05, timeout) * 1e9)
        func elapsed() -> Int { Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000) }
        func remaining() -> Int32 {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= deadline ? 0 : Int32(min((deadline - now) / 1_000_000 + 1, 60_000))
        }
        func fail(_ phase: String, _ code: String) -> ProxyHealthProbeResult {
            ProxyHealthProbeResult(ok: false, code: code, phase: phase, durationMillis: elapsed())
        }

        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { return fail("connect", "socket-error") }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= capacity else { return fail("connect", "path-too-long") }
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { dest in
                for (index, byte) in bytes.enumerated() { dest[index] = byte }
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            switch errno {
            case ENOENT: return fail("connect", "connect-enoent")
            case ECONNREFUSED: return fail("connect", "connect-refused")
            case EACCES, EPERM: return fail("connect", "connect-denied")
            case EAGAIN, EINPROGRESS: return fail("connect", "connect-busy")
            default: return fail("connect", "connect-error")
            }
        }

        let request = ProxyHealthResponse.request()
        var sent = 0
        while sent < request.count {
            let wrote = request.withUnsafeBytes { raw -> Int in
                #if canImport(Glibc)
                return send(fd, raw.baseAddress! + sent, request.count - sent, Int32(MSG_NOSIGNAL))
                #else
                return send(fd, raw.baseAddress! + sent, request.count - sent, 0)
                #endif
            }
            if wrote > 0 {
                sent += wrote
            } else if wrote < 0, errno == EINTR {
                continue
            } else if wrote < 0, errno == EAGAIN {
                var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                if poll(&poller, 1, remaining()) <= 0 { return fail("request", "write-timeout") }
            } else {
                return fail("request", errno == EPIPE || errno == ECONNRESET ? "reset" : "write-error")
            }
        }

        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        while true {
            if let verdict = ProxyHealthResponse.evaluate(received, eof: false) {
                return finish(verdict, elapsed())
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, remaining())
            if ready == 0 { return fail("response", "read-timeout") }
            if ready < 0 {
                if errno == EINTR { continue }
                return fail("response", "read-error")
            }
            let count = read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return fail("response", errno == ECONNRESET ? "reset" : "read-error")
            }
            if count == 0 {
                let verdict = ProxyHealthResponse.evaluate(received, eof: true) ?? ("eof", "response", nil)
                return finish(verdict, elapsed())
            }
            received.append(chunk, count: count)
            if received.count > maximumResponseBytes { return fail("response", "response-too-large") }
        }
    }

    private static func finish(
        _ verdict: (code: String, phase: String, generation: UInt64?), _ millis: Int
    ) -> ProxyHealthProbeResult {
        ProxyHealthProbeResult(
            ok: verdict.code == "ok", code: verdict.code, phase: verdict.phase, durationMillis: millis,
            generation: verdict.generation)
    }
}
#endif

/// One host-local probe per container: at most one pending timer, one probe in flight, a jittered
/// interval, a bounded timeout, and cleanup on stop. The probe asks only the listener's health
/// route, so a success is transport health and nothing else.
public final class ProxyHealthHostProbes: @unchecked Sendable {
    public typealias Run = @Sendable (_ socketPath: String, _ timeout: TimeInterval) -> ProxyHealthProbeResult

    private struct Entry {
        var token: UInt64
        var path: String
        var generation: UInt64
        var inFlight = false
        var timerPending = false
    }

    private let log: ProxyHealthLog
    private let interval: TimeInterval
    private let timeout: TimeInterval
    private let jitterFraction: Double
    private let scheduler: ProxyHealthScheduling
    private let run: Run
    private let jitter: @Sendable () -> Double
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var nextToken: UInt64 = 0

    public init(
        log: ProxyHealthLog, interval: TimeInterval = 15, timeout: TimeInterval = 2,
        jitterFraction: Double = 0.2, scheduler: ProxyHealthScheduling? = nil,
        jitter: @escaping @Sendable () -> Double = { Double.random(in: -1...1) },
        run: Run? = nil
    ) {
        self.log = log
        self.interval = interval
        self.timeout = timeout
        self.jitterFraction = jitterFraction
        self.scheduler = scheduler ?? ProxyHealthDispatchScheduler(label: "com.nucleic.proxy-health-probe")
        self.jitter = jitter
        #if !os(Windows)
        self.run = run ?? { ProxyHealthUnixProbe.run(path: $0, timeout: $1) }
        #else
        self.run = run ?? { _, _ in
            ProxyHealthProbeResult(ok: false, code: "unsupported", phase: "connect", durationMillis: 0)
        }
        #endif
    }

    /// Probe `socketPath` for `container` from now on, replacing any earlier probe for it.
    public func start(container: String, socketPath: String, generation: UInt64) {
        guard log.isEnabled else { return }
        let token: UInt64 = lock.withLock {
            nextToken &+= 1
            entries[container] = Entry(
                token: nextToken, path: socketPath, generation: generation, timerPending: true)
            return nextToken
        }
        arm(container: container, token: token)
    }

    /// Stop `container`'s probe. A probe in flight finishes but records nothing and schedules
    /// nothing; with `generation`, a probe started for a later generation is left alone.
    public func stop(container: String, generation: UInt64? = nil) {
        lock.withLock {
            guard let entry = entries[container] else { return }
            if let generation, entry.generation > generation { return }
            entries.removeValue(forKey: container)
        }
    }

    public var activeContainers: [String] { lock.withLock { entries.keys.sorted() } }

    /// Containers with a timer pending: at most one each.
    public var pendingTimers: Int { lock.withLock { entries.values.filter { $0.timerPending }.count } }

    private func arm(container: String, token: UInt64) {
        let spread = max(0, min(1, jitterFraction))
        let delay = max(0.001, interval * (1 + spread * max(-1, min(1, jitter()))))
        scheduler.schedule(after: delay) { [weak self] in self?.fire(container: container, token: token) }
    }

    /// One timer firing. Internal so tests can fire it by hand.
    func fire(container: String, token: UInt64) {
        let target: (path: String, generation: UInt64)? = lock.withLock {
            guard var entry = entries[container], entry.token == token, !entry.inFlight else { return nil }
            entry.inFlight = true
            entry.timerPending = false
            entries[container] = entry
            return (entry.path, entry.generation)
        }
        guard let target else { return }
        let result = run(target.path, timeout)
        let stillWanted: Bool = lock.withLock {
            guard var entry = entries[container], entry.token == token else { return false }
            entry.inFlight = false
            entry.timerPending = true
            entries[container] = entry
            return true
        }
        guard stillWanted else { return }
        var numbers: [String: Int64] = [:]
        if let observed = result.generation { numbers["listener_generation"] = Int64(clamping: observed) }
        log.record(
            ProxyHealthEvent(
                source: .hostProbe, event: "probe", stream: "host-probe",
                outcome: result.ok ? .ok : .failure, container: container, generation: target.generation,
                phase: result.phase, durationMillis: result.durationMillis, numbers: numbers,
                detail: result.ok ? nil : "code=\(result.code)",
                recordClass: result.ok ? .counter : .transition))
        arm(container: container, token: token)
    }
}

// MARK: - The process-wide log

extension ProxyHealthLog {
    /// The app's log, under the logs directory. Disabled (records are discarded at once) under a
    /// test host or when `NUCLEIC_PROXY_HEALTH_LOG=off`; `NUCLEIC_PROXY_HEALTH_LOG_DIR` relocates it.
    public static let shared: ProxyHealthLog = {
        #if os(Windows)
        return ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: NucleicPaths.logsDirectory), storage: nil)
        #else
        let environment = ProcessInfo.processInfo.environment
        let explicit = environment["NUCLEIC_PROXY_HEALTH_LOG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let processName = ProcessInfo.processInfo.processName
        let underTests =
            environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || processName.hasSuffix("xctest") || processName.contains("swiftpm-testing-helper")
        let directory =
            explicit.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? NucleicPaths.logsDirectory.appendingPathComponent("ProxyHealth", isDirectory: true)
        let disabled = environment["NUCLEIC_PROXY_HEALTH_LOG"] == "off" || (underTests && explicit == nil)
        let log = ProxyHealthLog(
            configuration: ProxyHealthConfiguration(directory: directory),
            storage: disabled ? nil : ProxyHealthFileStorage(directory: directory))
        log.startSummaries()
        return log
        #endif
    }()

    /// The host-local probes feeding ``shared``.
    public static let sharedHostProbes = ProxyHealthHostProbes(log: ProxyHealthLog.shared)
}
