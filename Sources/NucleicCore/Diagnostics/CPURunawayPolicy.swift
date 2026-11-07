import Foundation

/// When a sustained CPU runaway deserves a report. Pure and clock-free: the caller feeds it
/// `(cores, now, mainResponsive)` and it answers "write a report now", so the threshold,
/// duration, quota and cooldown are all testable on a virtual clock.
///
/// Why this exists beside `MainThreadHangReporter`: that watchdog fires only when the *main*
/// thread stalls, and spends a 3-per-run quota doing it. A background-thread runaway (the
/// 53-fsevents-thread, >1000% CPU incident) leaves the main thread perfectly responsive, and
/// macOS files one CPU report per process at the first breach — usually launch. This policy has
/// its own quota and cooldown so neither reporter can starve the other.
public struct CPURunawayPolicy: Sendable, Equatable {
    /// Cores in use (CPU seconds per wall second) the process must stay above.
    public var thresholdCores: Double
    /// Seconds the process must stay above the threshold, unbroken.
    public var sustainedSeconds: TimeInterval
    /// At most this many reports per app run.
    public var maxReportsPerRun: Int
    /// Minimum seconds between reports, so one sustained runaway produces one report per hour.
    public var cooldownSeconds: TimeInterval

    public init(
        thresholdCores: Double = 4.0, sustainedSeconds: TimeInterval = 60,
        maxReportsPerRun: Int = 3, cooldownSeconds: TimeInterval = 3600
    ) {
        self.thresholdCores = thresholdCores
        self.sustainedSeconds = sustainedSeconds
        self.maxReportsPerRun = maxReportsPerRun
        self.cooldownSeconds = cooldownSeconds
    }

    // Mutable state.
    private var aboveSince: TimeInterval?
    private var lastReportAt: TimeInterval?
    public private(set) var reportsThisRun = 0

    /// Feeds one measurement. Returns true exactly when a report should be written now.
    ///
    /// A dip below the threshold, or an unresponsive main thread (the hang reporter's case, not
    /// this one), restarts the sustained-duration clock. Quota and cooldown suppress the report
    /// but not the streak, so the first tick after the cooldown lapses fires if the runaway is
    /// still going.
    public mutating func observe(cores: Double, at now: TimeInterval, mainResponsive: Bool) -> Bool {
        guard mainResponsive, cores > thresholdCores else {
            aboveSince = nil
            return false
        }
        let since = aboveSince ?? now
        aboveSince = since
        guard now - since >= sustainedSeconds else { return false }
        guard reportsThisRun < maxReportsPerRun else { return false }
        if let last = lastReportAt, now - last < cooldownSeconds { return false }
        reportsThisRun += 1
        lastReportAt = now
        return true
    }

    /// Seconds the current above-threshold streak has lasted, or nil when not in one.
    public func streak(at now: TimeInterval) -> TimeInterval? {
        aboveSince.map { now - $0 }
    }
}

/// Turns successive cumulative CPU-seconds readings into cores-in-use.
public struct CPUCoresMeter: Sendable {
    private var last: (wall: TimeInterval, cpu: TimeInterval)?
    public init() {}

    /// Returns cores since the previous reading, or nil on the first reading or a non-advancing
    /// clock.
    public mutating func cores(cpuSeconds: TimeInterval, at wall: TimeInterval) -> Double? {
        defer { last = (wall, cpuSeconds) }
        guard let last, wall > last.wall else { return nil }
        return max(0, (cpuSeconds - last.cpu) / (wall - last.wall))
    }
}

/// One thread's cumulative CPU and the cores it used since the previous sample.
public struct CPUThreadSample: Sendable, Equatable {
    public var id: UInt64
    public var name: String
    public var cpuSeconds: TimeInterval
    public var cores: Double
    /// Raw return addresses captured while the thread was suspended, innermost first; filled only
    /// for the hottest threads, and only where in-process walking is supported.
    public var backtrace: [String]

    public init(
        id: UInt64, name: String, cpuSeconds: TimeInterval, cores: Double = 0,
        backtrace: [String] = []
    ) {
        self.id = id
        self.name = name
        self.cpuSeconds = cpuSeconds
        self.cores = cores
        self.backtrace = backtrace
    }
}

/// Everything a report records, gathered by the sampler and rendered by ``CPURunawayReportFormat``.
public struct CPURunawayReportInput: Sendable {
    public var date: Date
    public var pid: Int32
    public var processCores: Double
    public var processCPUSeconds: TimeInterval
    public var sustainedFor: TimeInterval
    public var thresholdCores: Double
    public var threads: [CPUThreadSample]
    public var watcherCounts: String?
    public var activitySummary: String?

    public init(
        date: Date, pid: Int32, processCores: Double, processCPUSeconds: TimeInterval,
        sustainedFor: TimeInterval, thresholdCores: Double, threads: [CPUThreadSample],
        watcherCounts: String? = nil, activitySummary: String? = nil
    ) {
        self.date = date
        self.pid = pid
        self.processCores = processCores
        self.processCPUSeconds = processCPUSeconds
        self.sustainedFor = sustainedFor
        self.thresholdCores = thresholdCores
        self.threads = threads
        self.watcherCounts = watcherCounts
        self.activitySummary = activitySummary
    }
}

public enum CPURunawayReportFormat {
    /// The first line of every report, and the user-visible notice text.
    public static func headline(_ input: CPURunawayReportInput) -> String {
        "CPU runaway: \(f(input.processCores, 1)) cores for \(Int(input.sustainedFor))s "
            + "(threshold \(f(input.thresholdCores, 1)))"
    }

    /// One-line user notice naming the file.
    public static func notice(_ input: CPURunawayReportInput, file: String) -> String {
        "\(headline(input)) — report saved to \(file)"
    }

    /// Thread-name groups, e.g. 53 threads named `hydrangea.fsevents` → one row with a count, so a
    /// fan-out reads as a fan-out instead of 53 lines.
    public static func groups(_ threads: [CPUThreadSample]) -> [(name: String, count: Int, cores: Double)] {
        var byName: [String: (Int, Double)] = [:]
        for t in threads {
            let key = t.name.isEmpty ? "(unnamed)" : t.name
            let cur = byName[key] ?? (0, 0)
            byName[key] = (cur.0 + 1, cur.1 + t.cores)
        }
        return byName.map { (name: $0.key, count: $0.value.0, cores: $0.value.1) }
            .sorted { ($0.cores, $1.name) > ($1.cores, $0.name) }
    }

    public static func render(_ input: CPURunawayReportInput, topThreads: Int = 15) -> String {
        var out: [String] = []
        out.append(headline(input))
        out.append("Date: \(ISO8601DateFormatter().string(from: input.date))")
        out.append("PID: \(input.pid)")
        out.append("Process CPU: \(f(input.processCores, 2)) cores now, \(f(input.processCPUSeconds, 1))s cumulative")
        out.append("Threads: \(input.threads.count)")
        out.append("")
        out.append("Thread groups (by name, cores since previous sample):")
        for g in groups(input.threads) {
            out.append("  \(f(g.cores, 2)) cores  ×\(g.count)  \(g.name)")
        }
        out.append("")
        out.append("Hottest threads:")
        let hot = input.threads.sorted { $0.cores > $1.cores }.prefix(topThreads)
        for t in hot {
            out.append("  \(f(t.cores, 2)) cores  \(f(t.cpuSeconds, 1))s total  "
                + "tid=\(t.id)  \(t.name.isEmpty ? "(unnamed)" : t.name)")
            for (i, frame) in t.backtrace.enumerated() { out.append("      \(i)  \(frame)") }
        }
        if let counts = input.watcherCounts {
            out.append("")
            out.append("Watcher counts: \(counts)")
        }
        if let summary = input.activitySummary {
            out.append("")
            out.append("Activity: \(summary)")
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func f(_ v: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", v)
    }
}

/// Linux `/proc` parsing, so the sampler's arithmetic is testable off Darwin and the reporter
/// still works in the Linux build.
public enum ProcStat {
    /// `(comm, cpuSeconds)` from one `/proc/<pid>/stat` (or `/task/<tid>/stat`) line. `comm` may
    /// contain spaces and parentheses, so fields are counted after the *last* `)`.
    public static func parse(_ text: String, clockTicksPerSecond: Double = 100) -> (name: String, cpuSeconds: TimeInterval)? {
        guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")"), open < close
        else { return nil }
        let name = String(text[text.index(after: open)..<close])
        // After `)`: state is field 3, so utime (14) and stime (15) are indices 11 and 12 here.
        let rest = text[text.index(after: close)...].split(separator: " ")
        guard rest.count > 12, let utime = Double(rest[11]), let stime = Double(rest[12]),
              clockTicksPerSecond > 0
        else { return nil }
        return (name, (utime + stime) / clockTicksPerSecond)
    }
}

/// The low tier beside ``CPURunawayPolicy``: a modest, *permanent* burn while the mesh has nothing
/// to do. The high tier needs more than 4 cores for a minute, so a process pinned at ~0.9 core for
/// 17 hours (canary 1032: a 3 s lock-ledger refold plus git probes) never reported. This tier
/// asks for more than 0.5 core, unbroken for 10 minutes, with an idle mesh, and then speaks
/// **once per process run** — a notice, never a capture, so it costs nothing to leave armed.
///
/// Pure and clock-free like its sibling, so the threshold, duration and once-only rule are testable
/// on a virtual clock.
public struct CPUSustainedIdleNoticePolicy: Sendable, Equatable {
    /// Cores in use the process must stay above (exclusive).
    public var thresholdCores: Double
    /// Seconds the process must stay above the threshold, unbroken, with the mesh idle.
    public var sustainedSeconds: TimeInterval

    public init(thresholdCores: Double = 0.5, sustainedSeconds: TimeInterval = 600) {
        self.thresholdCores = thresholdCores
        self.sustainedSeconds = sustainedSeconds
    }

    private var aboveSince: TimeInterval?
    /// True once the notice has fired; it never fires again this run.
    public private(set) var hasFired = false

    /// Feeds one measurement. Returns true exactly once: the first tick at which the process has
    /// stayed above the threshold, with the mesh idle at every tick, for `sustainedSeconds`. A dip
    /// to or below the threshold, or any tick with mesh traffic, restarts the streak.
    public mutating func observe(cores: Double, at now: TimeInterval, meshIdle: Bool) -> Bool {
        guard !hasFired else { return false }
        guard meshIdle, cores > thresholdCores else {
            aboveSince = nil
            return false
        }
        let since = aboveSince ?? now
        aboveSince = since
        guard now - since >= sustainedSeconds else { return false }
        hasFired = true
        return true
    }

    /// Seconds the current streak has lasted, or nil when not in one.
    public func streak(at now: TimeInterval) -> TimeInterval? {
        aboveSince.map { now - $0 }
    }
}

public enum CPUSustainedIdleNoticeFormat {
    /// The one log line: the cores figure (one decimal), the sustained seconds, the threshold and
    /// the busiest thread groups by name — `name×count:cores` — so a fan-out reads as one entry.
    public static func line(
        cores: Double, sustainedFor: TimeInterval, thresholdCores: Double,
        threads: [CPUThreadSample], topGroups: Int = 5
    ) -> String {
        let top = CPURunawayReportFormat.groups(threads).prefix(topGroups)
            .map { "\($0.name)×\($0.count):\(String(format: "%.2f", $0.cores))" }
            .joined(separator: ", ")
        return "CPU sustained: \(String(format: "%.1f", cores)) cores for \(Int(sustainedFor))s "
            + "with idle mesh (threshold \(String(format: "%.1f", thresholdCores))) "
            + "top threads=[\(top)]"
    }
}
