import Foundation
#if canImport(os)
import os
#endif
#if os(macOS)
import Darwin
#endif

// MARK: - Policy

/// When a saturated main thread deserves a report. Pure and clock-free, like ``CPURunawayPolicy``:
/// the caller feeds `(utilisation, now)` and it answers "write a report now".
///
/// Why this exists beside `MainThreadHangReporter` and ``CPURunawayReporter``: a main thread that is
/// 90% busy in many short blocks never stalls long enough for the hang watchdog (no single block
/// crosses its threshold), and a process using well under ``CPURunawayPolicy/thresholdCores``
/// cores never trips the runaway reporter. The UI is still visibly sluggish. This policy watches the
/// one thread whose saturation users feel, and carries its own quota and cooldown so none of the
/// three reporters can starve another.
public struct MainThreadSaturationPolicy: Sendable, Equatable {
    /// Fraction of one core (0...1) the main thread must stay at or above.
    public var threshold: Double
    /// Seconds the main thread must stay at or above the threshold, unbroken.
    public var sustainedSeconds: TimeInterval
    /// At most this many reports per app run.
    public var maxReportsPerRun: Int
    /// Minimum seconds between reports, so one sustained episode produces one report per hour.
    public var cooldownSeconds: TimeInterval

    public init(
        threshold: Double = 0.8, sustainedSeconds: TimeInterval = 30,
        maxReportsPerRun: Int = 3, cooldownSeconds: TimeInterval = 3600
    ) {
        self.threshold = threshold
        self.sustainedSeconds = sustainedSeconds
        self.maxReportsPerRun = maxReportsPerRun
        self.cooldownSeconds = cooldownSeconds
    }

    // Mutable state.
    private var aboveSince: TimeInterval?
    private var lastReportAt: TimeInterval?
    public private(set) var reportsThisRun = 0

    /// Feeds one utilisation reading taken at `now`. Returns true exactly when a report should be
    /// written now.
    ///
    /// A dip below the threshold restarts the sustained-duration clock. Quota and cooldown suppress
    /// the report but not the streak, so the first tick after the cooldown lapses fires if the
    /// saturation is still going.
    public mutating func observe(utilisation: Double, at now: TimeInterval) -> Bool {
        guard utilisation >= threshold else {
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

    /// Seconds the current at-or-above-threshold streak has lasted, or nil when not in one.
    public func streak(at now: TimeInterval) -> TimeInterval? {
        aboveSince.map { now - $0 }
    }
}

// MARK: - Tracker

/// One reading of the main thread, as a fraction of one core since the previous reading.
public struct MainThreadUtilisationSample: Sendable, Equatable {
    public var wall: TimeInterval
    public var utilisation: Double
    /// Whole-process cores in use over the same interval, when the process reading was available.
    public var processCores: Double?

    public init(wall: TimeInterval, utilisation: Double, processCores: Double? = nil) {
        self.wall = wall
        self.utilisation = utilisation
        self.processCores = processCores
    }
}

/// What ``MainThreadSaturationTracker`` hands back when the policy fires.
public struct MainThreadSaturationTrigger: Sendable, Equatable {
    public var wall: TimeInterval
    public var sustainedFor: TimeInterval
    /// The retained utilisation series, oldest first, ending at the sample that fired.
    public var series: [MainThreadUtilisationSample]
}

/// Cumulative-CPU readings in, utilisation series and fire decisions out. Everything between the
/// sampler and the report writer, with no clock and no I/O, so the whole decision chain is
/// testable on a virtual clock.
public struct MainThreadSaturationTracker: Sendable {
    /// Readings kept for the report: 10 minutes at the default 5 s cadence.
    public static let maxSeries = 120

    public private(set) var policy: MainThreadSaturationPolicy
    public private(set) var series: [MainThreadUtilisationSample] = []
    private var mainMeter = CPUCoresMeter()
    private var processMeter = CPUCoresMeter()

    public init(policy: MainThreadSaturationPolicy = MainThreadSaturationPolicy()) {
        self.policy = policy
    }

    /// Feeds one pair of cumulative CPU readings taken at `wall`. The first reading only primes the
    /// meters. Returns a trigger exactly when a report should be written now.
    public mutating func record(
        mainCPUSeconds: TimeInterval, processCPUSeconds: TimeInterval?, at wall: TimeInterval
    ) -> MainThreadSaturationTrigger? {
        let processCores = processCPUSeconds.flatMap { processMeter.cores(cpuSeconds: $0, at: wall) }
        guard let cores = mainMeter.cores(cpuSeconds: mainCPUSeconds, at: wall) else { return nil }
        // One thread cannot use more than one core; anything above is clock granularity.
        let utilisation = min(1, cores)
        series.append(MainThreadUtilisationSample(
            wall: wall, utilisation: utilisation, processCores: processCores))
        if series.count > Self.maxSeries { series.removeFirst(series.count - Self.maxSeries) }
        guard policy.observe(utilisation: utilisation, at: wall) else { return nil }
        return MainThreadSaturationTrigger(
            wall: wall, sustainedFor: policy.streak(at: wall) ?? policy.sustainedSeconds,
            series: series)
    }
}

// MARK: - Report

/// Process-level facts gathered only when a report is actually written (they cost a syscall per
/// thread), so the steady-state tick stays two cheap reads.
public struct MainThreadSaturationDetail: Sendable, Equatable {
    public var residentBytes: UInt64?
    public var threadCount: Int?
    /// Busiest threads by cumulative CPU, hottest first.
    public var hottestThreads: [CPUThreadSample]
    /// Frame-pointer backtraces of the main thread taken in a short burst; each is innermost
    /// first. Empty where in-process walking is unsupported (non-arm64, Linux).
    public var stackSamples: [[String]]
    /// Seconds between consecutive ``stackSamples``.
    public var stackSampleInterval: TimeInterval

    public init(
        residentBytes: UInt64? = nil, threadCount: Int? = nil, hottestThreads: [CPUThreadSample] = [],
        stackSamples: [[String]] = [], stackSampleInterval: TimeInterval = 0
    ) {
        self.residentBytes = residentBytes
        self.threadCount = threadCount
        self.hottestThreads = hottestThreads
        self.stackSamples = stackSamples
        self.stackSampleInterval = stackSampleInterval
    }
}

public struct MainThreadSaturationReportInput: Sendable {
    public var date: Date
    public var pid: Int32
    public var trigger: MainThreadSaturationTrigger
    public var threshold: Double
    public var processCPUSeconds: TimeInterval?
    public var detail: MainThreadSaturationDetail

    public init(
        date: Date, pid: Int32, trigger: MainThreadSaturationTrigger, threshold: Double,
        processCPUSeconds: TimeInterval?, detail: MainThreadSaturationDetail
    ) {
        self.date = date
        self.pid = pid
        self.trigger = trigger
        self.threshold = threshold
        self.processCPUSeconds = processCPUSeconds
        self.detail = detail
    }
}

public enum MainThreadSaturationReportFormat {
    /// Mean main-thread utilisation across the samples inside the sustained window.
    public static func windowUtilisation(_ trigger: MainThreadSaturationTrigger) -> Double {
        let from = trigger.wall - trigger.sustainedFor
        let inside = trigger.series.filter { $0.wall >= from }
        guard !inside.isEmpty else { return trigger.series.last?.utilisation ?? 0 }
        return inside.map(\.utilisation).reduce(0, +) / Double(inside.count)
    }

    /// The first line of every report, and the user-visible notice text.
    public static func headline(_ input: MainThreadSaturationReportInput) -> String {
        "Main thread saturated: \(pct(windowUtilisation(input.trigger))) busy for "
            + "\(Int(input.trigger.sustainedFor))s (threshold \(pct(input.threshold)))"
    }

    /// One-line user notice naming the file.
    public static func notice(_ input: MainThreadSaturationReportInput, file: String) -> String {
        "\(headline(input)) — report saved to \(file)"
    }

    public static func render(_ input: MainThreadSaturationReportInput) -> String {
        var out: [String] = []
        out.append(headline(input))
        out.append("Date: \(ISO8601DateFormatter().string(from: input.date))")
        out.append("PID: \(input.pid)")
        var process = "Process:"
        if let cores = input.trigger.series.last?.processCores { process += " \(f(cores, 2)) cores now," }
        if let cpu = input.processCPUSeconds { process += " \(f(cpu, 1))s cumulative," }
        if let rss = input.detail.residentBytes { process += " RSS \(rss / 1_048_576) MB," }
        if let n = input.detail.threadCount { process += " \(n) threads," }
        out.append(process.hasSuffix(",") ? String(process.dropLast()) : process)
        out.append("")
        out.append("Main-thread utilisation (oldest first; seconds before the report):")
        for s in input.trigger.series {
            let ago = Int((input.trigger.wall - s.wall).rounded())
            let proc = s.processCores.map { "  process \(f($0, 2)) cores" } ?? ""
            out.append("  -\(ago)s  \(pct(s.utilisation))\(proc)")
        }
        if !input.detail.hottestThreads.isEmpty {
            out.append("")
            out.append("Busiest threads by cumulative CPU:")
            for t in input.detail.hottestThreads {
                out.append("  \(f(t.cpuSeconds, 1))s  tid=\(t.id)  \(t.name.isEmpty ? "(unnamed)" : t.name)")
            }
        }
        out.append("")
        if input.detail.stackSamples.isEmpty {
            out.append("No in-process stack samples on this platform.")
        } else {
            out.append(contentsOf: MainThreadStackProfile.render(
                input.detail.stackSamples, interval: input.detail.stackSampleInterval))
        }
        out.append("")
        out.append("For a full profile while it is still busy: sample \(input.pid) 5 -file /tmp/nucleic-main.sample")
        return out.joined(separator: "\n") + "\n"
    }

    private static func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private static func f(_ v: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", v) }
}

/// A `sample`-style summary of a burst of main-thread backtraces: where the thread was executing
/// (self) and which frames it was inside (inclusive), by frequency.
public enum MainThreadStackProfile {
    /// `image  symbol + offset  (0xaddr)` → `image  symbol`; an unresolved `0xaddr` is kept as is.
    static func symbol(of frame: String) -> String {
        guard let range = frame.range(of: " + ") else { return frame }
        return String(frame[..<range.lowerBound])
    }

    static func tally(_ items: [String], top: Int) -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in items { counts[item, default: 0] += 1 }
        return counts.map { (name: $0.key, count: $0.value) }
            .sorted { ($0.count, $1.name) > ($1.count, $0.name) }
            .prefix(top).map { $0 }
    }

    public static func render(_ stacks: [[String]], interval: TimeInterval, top: Int = 12) -> [String] {
        let stacks = stacks.filter { !$0.isEmpty }
        guard !stacks.isEmpty else { return [] }
        var out = ["Main-thread stack samples: \(stacks.count), \(Int(interval * 1000)) ms apart"]
        out.append("Where it was executing (innermost frame):")
        for row in tally(stacks.map { symbol(of: $0[0]) }, top: top) {
            out.append("  \(row.count)/\(stacks.count)  \(row.name)")
        }
        out.append("Frames it was inside (any depth):")
        let inclusive = stacks.flatMap { Set($0.map(symbol(of:))) }
        for row in tally(inclusive, top: top * 2) {
            out.append("  \(row.count)/\(stacks.count)  \(row.name)")
        }
        out.append("Deepest sampled stack:")
        for (i, frame) in (stacks.max { $0.count < $1.count } ?? []).enumerated() {
            out.append("    \(i)  \(frame)")
        }
        return out
    }
}

// MARK: - Sampler

/// The three reads the reporter needs, behind a protocol so a test can script them. Called only
/// from the reporter's queue.
public protocol MainThreadSaturationSampling: Sendable {
    /// Captures any thread handle needed by the sampler before its first queued read.
    func captureMainThread()
    /// Cumulative CPU seconds consumed by the main thread, or nil when unreadable.
    func mainThreadCPUSeconds() -> TimeInterval?
    /// Cumulative CPU seconds consumed by the whole process, or nil when unreadable.
    func processCPUSeconds() -> TimeInterval?
    /// Process facts and stack samples, gathered once, at fire time.
    func detail() -> MainThreadSaturationDetail
}

public extension MainThreadSaturationSampling {
    func captureMainThread() {}
}

// MARK: - Reporter

/// Watches the main thread's own CPU and writes a report when it stays saturated. See
/// ``MainThreadSaturationPolicy`` for why it is separate from the hang and runaway reporters.
///
/// Samples every ``interval`` seconds on a utility queue — reading the main thread's CPU time from
/// another thread, so it costs the main thread nothing. Reports share ``CPURunawayReporter``'s
/// directory (`Application Support/Nucleic/cpu-reports/`, newest ``CPURunawayReporter/maxReportsOnDisk``
/// kept across both) and its `.cpuRunawayReportWritten` notice, with their own quota and cooldown.
public final class MainThreadSaturationReporter: @unchecked Sendable {
    public static let shared = MainThreadSaturationReporter()

    #if canImport(os)
    private let osLog = Logger(subsystem: "com.nucleic", category: "main-saturation")
    private func logLine(_ m: String) { osLog.error("\(m, privacy: .public)") }
    #else
    private func logLine(_ m: String) { FileHandle.standardError.write(Data((m + "\n").utf8)) }
    #endif
    private let queue = DispatchQueue(label: "nucleic.main-saturation", qos: .utility)
    private var timer: DispatchSourceTimer?

    // Touched only on `queue` (tests call `tick` directly, single-threaded).
    private var tracker = MainThreadSaturationTracker()
    private let sampler: any MainThreadSaturationSampling
    private let emit: (@Sendable (MainThreadSaturationReportInput) -> Void)?
    private let now: @Sendable () -> Date
    private var directory: URL?

    /// - Parameters:
    ///   - sampler: the CPU reads; the system one by default.
    ///   - emit: replaces the file/log/notification sink (tests). `nil` writes a report file.
    public init(
        sampler: any MainThreadSaturationSampling = SystemMainThreadSampler(),
        emit: (@Sendable (MainThreadSaturationReportInput) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sampler = sampler
        self.emit = emit
        self.now = now
    }

    /// Starts sampling; idempotent.
    public func start(
        policy: MainThreadSaturationPolicy = MainThreadSaturationPolicy(), interval: TimeInterval = 5,
        directory: URL? = nil
    ) {
        sampler.captureMainThread()
        queue.async { [self] in
            guard timer == nil else { return }
            tracker = MainThreadSaturationTracker(policy: policy)
            self.directory = directory
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval)
            source.setEventHandler { [weak self] in
                self?.tick(at: ProcessInfo.processInfo.systemUptime)
            }
            source.resume()
            timer = source
        }
    }

    /// One sample at `wall` (monotonic seconds). Internal so tests drive it on a virtual clock.
    func tick(at wall: TimeInterval) {
        guard let main = sampler.mainThreadCPUSeconds() else { return }
        let process = sampler.processCPUSeconds()
        guard let trigger = tracker.record(mainCPUSeconds: main, processCPUSeconds: process, at: wall)
        else { return }
        let input = MainThreadSaturationReportInput(
            date: now(), pid: ProcessInfo.processInfo.processIdentifier, trigger: trigger,
            threshold: tracker.policy.threshold, processCPUSeconds: process,
            detail: sampler.detail())
        if let emit { emit(input) } else { write(input) }
    }

    private func write(_ input: MainThreadSaturationReportInput) {
        let dir = directory ?? CPURunawayReporter.defaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: input.date).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("main-saturation-\(stamp).txt")
        do {
            try MainThreadSaturationReportFormat.render(input).write(to: file, atomically: true, encoding: .utf8)
        } catch {
            logLine("Could not write main-thread saturation report: \(error)")
            return
        }
        CPURunawayReporter.prune(in: dir)
        let message = MainThreadSaturationReportFormat.notice(input, file: file.lastPathComponent)
        logLine(message)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .cpuRunawayReportWritten, object: nil,
                userInfo: ["message": message, "path": file.path])
        }
    }
}

// MARK: - System sampler

/// Reads the real main thread. Darwin: `thread_info` on the main thread's mach port (valid from any
/// thread, no suspension). Linux: the main thread's task id equals the pid, so its
/// `/proc/<pid>/task/<pid>/stat` is the main thread's own CPU.
public struct SystemMainThreadSampler: MainThreadSaturationSampling {
    /// Frames walked per stack sample burst, and the pause between them.
    static let stackSampleCount = 25
    static let stackSampleInterval: TimeInterval = 0.02
    static let hottestThreadCount = 5

    #if os(macOS)
    // `pthread_mach_thread_np` does not add a port reference, so there is nothing to release.
    private final class MainThreadPort: @unchecked Sendable {
        private let lock = NSLock()
        private var port: mach_port_t?

        func captureOnMainThread() {
            lock.lock()
            defer { lock.unlock() }
            guard port == nil else { return }
            port = pthread_mach_thread_np(pthread_self())
        }

        func get() -> mach_port_t? {
            lock.lock()
            defer { lock.unlock() }
            return port
        }
    }

    private let mainPort = MainThreadPort()

    public init() {}

    public func captureMainThread() {
        if Thread.isMainThread {
            mainPort.captureOnMainThread()
        } else {
            DispatchQueue.main.sync { mainPort.captureOnMainThread() }
        }
    }

    private func capturedMainPort() -> mach_port_t? {
        if let port = mainPort.get() { return port }
        captureMainThread()
        return mainPort.get()
    }

    public func mainThreadCPUSeconds() -> TimeInterval? {
        guard let mainPort = capturedMainPort() else { return nil }
        var basic = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &basic) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(mainPort, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(basic.user_time.seconds + basic.system_time.seconds)
            + Double(basic.user_time.microseconds + basic.system_time.microseconds) / 1e6
    }

    public func processCPUSeconds() -> TimeInterval? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        func seconds(_ t: timeval) -> TimeInterval { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    public func detail() -> MainThreadSaturationDetail {
        var rss: UInt64?
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if kr == KERN_SUCCESS { rss = UInt64(info.resident_size) }
        let threads = CPUSampler.snapshot()?.threads ?? []
        var stacks: [[String]] = []
        if let mainPort = capturedMainPort() {
            var ident = thread_identifier_info()
            var ic = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
            let ik = withUnsafeMutablePointer(to: &ident) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(ic)) {
                    thread_info(mainPort, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &ic)
                }
            }
            if ik == KERN_SUCCESS {
                // A burst rather than one stack: a single backtrace of a busy thread says little, but
                // 25 of them 20 ms apart read like a half-second `sample`.
                for _ in 0..<Self.stackSampleCount {
                    if let stack = CPUSampler.backtraces(of: [ident.thread_id])[ident.thread_id], !stack.isEmpty {
                        stacks.append(stack)
                    }
                    Thread.sleep(forTimeInterval: Self.stackSampleInterval)
                }
            }
        }
        return MainThreadSaturationDetail(
            residentBytes: rss, threadCount: threads.isEmpty ? nil : threads.count,
            hottestThreads: Array(threads.sorted { $0.cpuSeconds > $1.cpuSeconds }.prefix(Self.hottestThreadCount)),
            stackSamples: stacks, stackSampleInterval: Self.stackSampleInterval)
    }
    #else
    public init() {}

    public func mainThreadCPUSeconds() -> TimeInterval? {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard let text = try? String(contentsOfFile: "/proc/self/task/\(pid)/stat", encoding: .utf8)
        else { return nil }
        return ProcStat.parse(text)?.cpuSeconds
    }

    public func processCPUSeconds() -> TimeInterval? {
        guard let text = try? String(contentsOfFile: "/proc/self/stat", encoding: .utf8) else { return nil }
        return ProcStat.parse(text)?.cpuSeconds
    }

    public func detail() -> MainThreadSaturationDetail {
        var rss: UInt64?
        if let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) {
            let fields = statm.split(separator: " ")
            if fields.count > 1, let pages = UInt64(fields[1]) { rss = pages * UInt64(getpagesize()) }
        }
        let threads = CPUSampler.snapshot()?.threads ?? []
        return MainThreadSaturationDetail(
            residentBytes: rss, threadCount: threads.isEmpty ? nil : threads.count,
            hottestThreads: Array(threads.sorted { $0.cpuSeconds > $1.cpuSeconds }.prefix(Self.hottestThreadCount)))
    }
    #endif
}
