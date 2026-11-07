import Foundation
#if canImport(os)
import os
#endif
#if os(macOS)
import Darwin
#endif

public extension Notification.Name {
    /// Posted (on the main queue) when a CPU-runaway report was written. `userInfo["message"]` is
    /// the one-line notice, `userInfo["path"]` the report file. The hang reporter has no notice of
    /// its own to reuse, so the app's status area observes this.
    static let cpuRunawayReportWritten = Notification.Name("nucleic.cpuRunawayReportWritten")
}

/// Watches whole-process CPU and writes a report when it stays above a core budget while the main
/// thread is responsive. See ``CPURunawayPolicy`` for why it is separate from
/// `MainThreadHangReporter`.
///
/// Samples every ``interval`` seconds on a utility queue. Reports land in
/// `Application Support/Nucleic/cpu-reports/` (newest ``maxReportsOnDisk`` kept) and carry
/// per-thread CPU, thread names, backtraces for the hottest threads (arm64 frame-pointer walk
/// done in-process — no `sample`/`spindump` fork, so it works under the very load that triggers
/// it), optional watcher counts and an activity summary.
public final class CPURunawayReporter: @unchecked Sendable {
    public static let shared = CPURunawayReporter()

    public static let maxReportsOnDisk = 10
    /// Threads whose backtraces are captured.
    static let backtraceThreads = 3

    #if canImport(os)
    private let osLog = Logger(subsystem: "com.nucleic", category: "cpu-runaway")
    private func logError(_ m: String) { osLog.error("\(m, privacy: .public)") }
    private func logNotice(_ m: String) { osLog.notice("\(m, privacy: .public)") }
    #else
    private func logError(_ m: String) { FileHandle.standardError.write(Data((m + "\n").utf8)) }
    private func logNotice(_ m: String) { logError(m) }
    #endif
    private let queue = DispatchQueue(label: "nucleic.cpu-runaway", qos: .utility)
    private var timer: DispatchSourceTimer?

    // Touched only on `queue`.
    private var policy = CPURunawayPolicy()
    private var meter = CPUCoresMeter()
    private var previousThreadCPU: [UInt64: TimeInterval] = [:]
    private var interval: TimeInterval = 5
    private var directory: URL?
    private var watcherCounts: (@Sendable () -> String?)?
    private var activitySummary: (@Sendable () -> String?)?
    private var pongAt = Date()
    private var pingInFlight = false
    /// The low tier (see ``CPUSustainedIdleNoticePolicy``): a once-per-run notice for a modest burn
    /// that never breaches the high tier's threshold. Never captures, never writes a file.
    private var idlePolicy = CPUSustainedIdleNoticePolicy()
    private var meshIdle: (@Sendable () -> Bool)?
    /// Replaced by tests with a fake process; the system sampler otherwise.
    private var snapshotProvider: () -> CPUSnapshot? = { CPUSampler.snapshot() }
    /// Receives the low tier's notice line instead of the log (tests).
    private var noticeSink: (@Sendable (String) -> Void)?

    public init() {}

    /// A reporter driven by `tickForTesting` over a fake sampler, with the notice captured.
    init(
        policy: CPURunawayPolicy = CPURunawayPolicy(),
        idlePolicy: CPUSustainedIdleNoticePolicy = CPUSustainedIdleNoticePolicy(),
        interval: TimeInterval = 5, directory: URL? = nil,
        meshIdle: (@Sendable () -> Bool)? = nil,
        snapshotProvider: @escaping () -> CPUSnapshot?,
        noticeSink: (@Sendable (String) -> Void)? = nil
    ) {
        self.policy = policy
        self.idlePolicy = idlePolicy
        self.interval = interval
        self.directory = directory
        self.meshIdle = meshIdle
        self.snapshotProvider = snapshotProvider
        self.noticeSink = noticeSink
    }

    /// Starts sampling; idempotent. `watcherCounts` / `activitySummary` / `meshIdle` are optional,
    /// called off the main thread, and must not block. `meshIdle` feeds the low tier: true when
    /// the mesh has no traffic (nil is read as idle, so the tier then judges CPU alone).
    public func start(
        policy: CPURunawayPolicy = CPURunawayPolicy(), interval: TimeInterval = 5,
        directory: URL? = nil,
        watcherCounts: (@Sendable () -> String?)? = nil,
        activitySummary: (@Sendable () -> String?)? = nil,
        meshIdle: (@Sendable () -> Bool)? = nil
    ) {
        queue.async { [self] in
            guard timer == nil else { return }
            self.policy = policy
            self.interval = interval
            self.directory = directory
            self.watcherCounts = watcherCounts
            self.activitySummary = activitySummary
            self.meshIdle = meshIdle
            pongAt = Date()
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval)
            source.setEventHandler { [weak self] in self?.tick() }
            source.resume()
            timer = source
        }
    }

    private var mainResponsive: Bool {
        // Same ping/pong idea as the hang watchdog, at this reporter's own cadence: unresponsive
        // means a ping has gone unanswered for more than one interval.
        if !pingInFlight {
            pingInFlight = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.queue.async {
                    self.pingInFlight = false
                    self.pongAt = Date()
                }
            }
        }
        return Date().timeIntervalSince(pongAt) <= max(interval * 2, 2)
    }

    /// One sampling pass on `queue`. `wall` and `now` are parameters so a test drives it on a
    /// virtual clock.
    private func tick(
        wall: TimeInterval = ProcessInfo.processInfo.systemUptime, now: Date = Date()
    ) {
        guard let snapshot = snapshotProvider() else { return }
        defer {
            previousThreadCPU = Dictionary(
                snapshot.threads.map { ($0.id, $0.cpuSeconds) }, uniquingKeysWith: { $1 })
        }
        guard let cores = meter.cores(cpuSeconds: snapshot.processCPUSeconds, at: wall) else {
            return
        }
        // Both tiers see every reading: neither's quota or streak may starve the other.
        let highFires = policy.observe(cores: cores, at: wall, mainResponsive: mainResponsive)
        let idleFires = idlePolicy.observe(cores: cores, at: wall, meshIdle: meshIdle?() ?? true)
        guard highFires || idleFires else { return }
        // Per-thread cores over the last interval, then backtraces for the hottest.
        var threads = snapshot.threads.map { t -> CPUThreadSample in
            var t = t
            t.cores = max(0, (t.cpuSeconds - (previousThreadCPU[t.id] ?? t.cpuSeconds)) / interval)
            return t
        }
        if idleFires {
            let line = CPUSustainedIdleNoticeFormat.line(
                cores: cores, sustainedFor: idlePolicy.streak(at: wall) ?? idlePolicy.sustainedSeconds,
                thresholdCores: idlePolicy.thresholdCores, threads: threads)
            if let noticeSink { noticeSink(line) } else { logNotice(line) }
        }
        guard highFires else { return }
        let hot = Set(threads.sorted { $0.cores > $1.cores }.prefix(Self.backtraceThreads).map(\.id))
        let traces = CPUSampler.backtraces(of: hot)
        for i in threads.indices { threads[i].backtrace = traces[threads[i].id] ?? [] }
        let input = CPURunawayReportInput(
            date: now, pid: ProcessInfo.processInfo.processIdentifier, processCores: cores,
            processCPUSeconds: snapshot.processCPUSeconds,
            sustainedFor: policy.streak(at: wall) ?? policy.sustainedSeconds,
            thresholdCores: policy.thresholdCores, threads: threads,
            watcherCounts: watcherCounts?(), activitySummary: activitySummary?())
        write(input)
    }

    /// Runs one sampling pass at the virtual time `wall`, synchronously on the reporter's queue.
    /// Internal so tests drive a fake sampler instead of a timer.
    func tickForTesting(at wall: TimeInterval) {
        queue.sync { tick(wall: wall) }
    }

    private func write(_ input: CPURunawayReportInput) {
        let dir = directory ?? Self.defaultDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: input.date).replacingOccurrences(of: ":", with: "-")
        let file = dir.appendingPathComponent("cpu-\(stamp).txt")
        do {
            try CPURunawayReportFormat.render(input).write(to: file, atomically: true, encoding: .utf8)
        } catch {
            logError("Could not write CPU runaway report: \(error)")
            return
        }
        Self.prune(in: dir)
        let message = CPURunawayReportFormat.notice(input, file: file.lastPathComponent)
        logError(message)
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .cpuRunawayReportWritten, object: nil,
                userInfo: ["message": message, "path": file.path])
        }
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Nucleic", isDirectory: true)
            .appendingPathComponent("cpu-reports", isDirectory: true)
    }

    static func prune(in dir: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let sorted = files.sorted {
            let l = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let r = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return l > r
        }
        for stale in sorted.dropFirst(maxReportsOnDisk) { try? FileManager.default.removeItem(at: stale) }
    }
}

/// One reading of the process: total CPU and each live thread's cumulative CPU.
struct CPUSnapshot: Sendable {
    var processCPUSeconds: TimeInterval
    var threads: [CPUThreadSample]
}

enum CPUSampler {
    #if os(macOS)
    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    static func snapshot() -> CPUSnapshot? {
        var times = task_absolutetime_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_absolutetime_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &times) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_ABSOLUTETIME_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let total = Double(times.total_user &+ times.total_system) * timebase
        var list: thread_act_array_t?
        var n = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return nil }
        defer {
            for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(n) * MemoryLayout<thread_act_t>.size))
        }
        var threads: [CPUThreadSample] = []
        for i in 0..<Int(n) {
            let port = list[i]
            var basic = thread_basic_info()
            var bc = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let bk = withUnsafeMutablePointer(to: &basic) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(bc)) {
                    thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &bc)
                }
            }
            var ident = thread_identifier_info()
            var ic = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
            let ik = withUnsafeMutablePointer(to: &ident) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(ic)) {
                    thread_info(port, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &ic)
                }
            }
            guard bk == KERN_SUCCESS else { continue }
            let cpu = Double(basic.user_time.seconds + basic.system_time.seconds)
                + Double(basic.user_time.microseconds + basic.system_time.microseconds) / 1e6
            threads.append(CPUThreadSample(
                id: ik == KERN_SUCCESS ? ident.thread_id : UInt64(port),
                name: name(of: port), cpuSeconds: cpu))
        }
        return CPUSnapshot(processCPUSeconds: total, threads: threads)
    }

    private static func name(of port: thread_act_t) -> String {
        guard let pt = pthread_from_mach_thread_np(port) else { return "" }
        var buf = [CChar](repeating: 0, count: 64)
        guard pthread_getname_np(pt, &buf, buf.count) == 0 else { return "" }
        return String(cString: buf)
    }

    /// Frame-pointer walks of the given threads, symbolicated with `dladdr`. The target is
    /// suspended only while raw return addresses are copied into a preallocated buffer (no
    /// allocation or locking while a thread that might hold the malloc lock is stopped);
    /// symbolication happens after resume. arm64 only; elsewhere the threads simply get no stack.
    static func backtraces(of ids: Set<UInt64>) -> [UInt64: [String]] {
        #if arch(arm64)
        var list: thread_act_array_t?
        var n = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let list else { return [:] }
        defer {
            for i in 0..<Int(n) { mach_port_deallocate(mach_task_self_, list[i]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(n) * MemoryLayout<thread_act_t>.size))
        }
        let maxFrames = 48
        let me = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, me) }
        var result: [UInt64: [String]] = [:]
        let raw = UnsafeMutablePointer<UInt>.allocate(capacity: maxFrames)
        defer { raw.deallocate() }
        for i in 0..<Int(n) {
            let port = list[i]
            guard port != me else { continue }
            var ident = thread_identifier_info()
            var ic = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
            let ik = withUnsafeMutablePointer(to: &ident) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(ic)) {
                    thread_info(port, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &ic)
                }
            }
            guard ik == KERN_SUCCESS, ids.contains(ident.thread_id) else { continue }
            guard let pt = pthread_from_mach_thread_np(port) else { continue }
            let top = UInt(bitPattern: pthread_get_stackaddr_np(pt))
            let bottom = top &- UInt(pthread_get_stacksize_np(pt))
            var captured = 0
            if thread_suspend(port) == KERN_SUCCESS {
                var state = arm_thread_state64_t()
                var sc = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
                let sk = withUnsafeMutablePointer(to: &state) {
                    $0.withMemoryRebound(to: natural_t.self, capacity: Int(sc)) {
                        thread_get_state(port, ARM_THREAD_STATE64, $0, &sc)
                    }
                }
                if sk == KERN_SUCCESS {
                    raw[0] = UInt(state.__pc); captured = 1
                    var fp = UInt(state.__fp)
                    while captured < maxFrames, fp >= bottom, fp &+ 16 <= top, fp & 0xf == 0 {
                        let frame = UnsafePointer<UInt>(bitPattern: fp)!
                        let ret = frame[1]
                        if ret == 0 { break }
                        raw[captured] = ret; captured += 1
                        let next = frame[0]
                        if next <= fp { break }
                        fp = next
                    }
                }
                thread_resume(port)
            }
            result[ident.thread_id] = (0..<captured).map { symbolicate(raw[$0]) }
        }
        return result
        #else
        return [:]
        #endif
    }

    private static func symbolicate(_ pc: UInt) -> String {
        var info = Dl_info()
        let hex = "0x" + String(pc, radix: 16)
        guard let addr = UnsafeRawPointer(bitPattern: pc), dladdr(addr, &info) != 0 else { return hex }
        let image = info.dli_fname.map { String(cString: $0).split(separator: "/").last.map(String.init) ?? "?" } ?? "?"
        let symbol = info.dli_sname.map { String(cString: $0) } ?? "?"
        let offset = info.dli_saddr.map { pc - UInt(bitPattern: $0) } ?? 0
        return "\(image)  \(symbol) + \(offset)  (\(hex))"
    }
    #else
    /// Linux: `/proc/self/stat` for the process, `/proc/self/task/*/stat` for threads. No stacks.
    static func snapshot() -> CPUSnapshot? {
        guard let text = try? String(contentsOfFile: "/proc/self/stat", encoding: .utf8),
              let proc = ProcStat.parse(text)
        else { return nil }
        var threads: [CPUThreadSample] = []
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
        for tid in tasks {
            guard let t = try? String(contentsOfFile: "/proc/self/task/\(tid)/stat", encoding: .utf8),
                  let parsed = ProcStat.parse(t), let id = UInt64(tid)
            else { continue }
            threads.append(CPUThreadSample(id: id, name: parsed.name, cpuSeconds: parsed.cpuSeconds))
        }
        return CPUSnapshot(processCPUSeconds: proc.cpuSeconds, threads: threads)
    }

    static func backtraces(of ids: Set<UInt64>) -> [UInt64: [String]] { [:] }
    #endif
}
