import Foundation
import HydrangeaCore
import HydrangeaNode
#if canImport(os)
import os
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Sample

/// One reading of the process, every field optional because each platform exposes a different
/// subset (and a read can fail).
public struct ProcessFootprintSample: Sendable, Equatable {
    /// Darwin: `task_vm_info.phys_footprint`, the figure jetsam and Activity Monitor count.
    /// Linux: the resident set from `/proc/self/statm`, which has no separate footprint.
    public var footprintBytes: UInt64?
    public var residentBytes: UInt64?
    public var threadCount: Int?
    public var openDescriptors: Int?
    /// Darwin `task_vm_info` split, to attribute the gap between RSS and footprint: `phys_footprint`
    /// (the same figure as `footprintBytes`), anonymous `internal` pages, file-backed `external`
    /// pages, `reusable` pages malloc has not returned, and `compressed` pages. Nil elsewhere
    /// (the line prints 0).
    public var physFootprintBytes: UInt64?
    public var internalBytes: UInt64?
    public var externalBytes: UInt64?
    public var reusableBytes: UInt64?
    public var compressedBytes: UInt64?
    /// `FileDescriptorLimit.DescriptorBreakdown.summary`, taken only when ``openDescriptors`` is
    /// at or above ``SystemProcessFootprintSampler/descriptorBreakdownThreshold``. Nil below it
    /// and where the platform has no listing; the line then carries no breakdown.
    public var descriptorBreakdown: String?

    public init(
        footprintBytes: UInt64? = nil, residentBytes: UInt64? = nil, threadCount: Int? = nil,
        openDescriptors: Int? = nil, physFootprintBytes: UInt64? = nil, internalBytes: UInt64? = nil,
        externalBytes: UInt64? = nil, reusableBytes: UInt64? = nil, compressedBytes: UInt64? = nil,
        descriptorBreakdown: String? = nil
    ) {
        self.descriptorBreakdown = descriptorBreakdown
        self.footprintBytes = footprintBytes
        self.residentBytes = residentBytes
        self.threadCount = threadCount
        self.openDescriptors = openDescriptors
        self.physFootprintBytes = physFootprintBytes
        self.internalBytes = internalBytes
        self.externalBytes = externalBytes
        self.reusableBytes = reusableBytes
        self.compressedBytes = compressedBytes
    }
}

/// The process reads, behind a protocol so a test can script them.
public protocol ProcessFootprintSampling: Sendable {
    func sample() -> ProcessFootprintSample
    /// The memory figures alone, for the 1 s peak sampler: no thread or descriptor walk. Defaults
    /// to the whole `sample()`.
    func memorySample() -> ProcessFootprintSample
}

extension ProcessFootprintSampling {
    public func memorySample() -> ProcessFootprintSample { sample() }
}

// MARK: - High-water marks

/// The largest value of each figure seen since the reporter started. Cumulative: a mark never
/// falls, so a spike between two 60 s samples that left a queue counter behind still shows.
public struct ProcessFootprintHighWater: Sendable, Equatable {
    public var footprintBytes: UInt64 = 0
    public var residentBytes: UInt64 = 0
    public var threadCount = 0
    public var openDescriptors = 0
    public var queuedBytes = 0
    public var laneOutboxBytes = 0
    public var connectionBacklogBytes = 0
    public var transportBufferedBytes = 0
    /// The active tasks (`HydrangeaActiveTasks.summary`) when `footprintBytes` was last raised;
    /// `none` when nothing was registered.
    public var footprintBy = "none"

    public init() {}

    mutating func absorb(
        _ sample: ProcessFootprintSample, _ queues: HydrangeaQueueDiagnostics?,
        activeTasks: @autoclosure () -> String = "none"
    ) {
        if let footprint = sample.footprintBytes, footprint > footprintBytes {
            footprintBy = activeTasks()
        }
        footprintBytes = max(footprintBytes, sample.footprintBytes ?? 0)
        residentBytes = max(residentBytes, sample.residentBytes ?? 0)
        threadCount = max(threadCount, sample.threadCount ?? 0)
        openDescriptors = max(openDescriptors, sample.openDescriptors ?? 0)
        guard let queues else { return }
        queuedBytes = max(queuedBytes, queues.totalQueuedBytes)
        // The outbox's own peak counts too: it was reached between two samples.
        laneOutboxBytes = max(laneOutboxBytes, queues.laneOutboxPendingBytes, queues.laneOutboxPeakBytes)
        connectionBacklogBytes = max(connectionBacklogBytes, queues.connectionBacklogBytes)
        transportBufferedBytes = max(transportBufferedBytes, queues.transportBufferedBytes)
    }
}

// MARK: - Line format

public enum ProcessFootprintLineFormat {
    /// The one line logged per sample. Sizes are bytes, an unreadable figure is `n/a`, and the
    /// queue fields are `queues=unavailable` until the Hydrangea node has started.
    ///
    ///     process footprint: footprintBytes=… rssBytes=… threads=… fds=… | outboxes=… outboxFrames=…
    ///     outboxBytes=… outboxPeakBytes=… conns=… connBacklogBytes=… transportBufferedBytes=…
    ///     shed=… paused=… queuedBytes=… topLanes=[lane>peer:BYTESB/FRAMESf,…] topPeers=[peer:BYTESB,…]
    ///     kinds=[kind=BYTES,…] | footprintSplit physFootprintBytes=… internalBytes=… externalBytes=…
    ///     reusableBytes=… compressedBytes=… highWaterBy=<task> | highWater footprintBytes=… rssBytes=…
    ///     threads=… fds=… queuedBytes=… outboxBytes=… connBacklogBytes=… transportBufferedBytes=…
    ///
    /// The growing `laneResets=[…]` list is the line's last field (1036: it pushed
    /// `strictHeadsMemoMissBy`, `footprintSplit`, `highWater` and `fdBreakdown` past the unified
    /// log's limit, `<…>`), capped to ``laneResetsShown`` entries and `+N more`. When the whole line
    /// would pass ``lineLimit`` it moves to a second line, `process footprint lanes: laneResets=[…]`
    /// (see ``renderLines(sample:queues:highWater:)``).
    public static func render(
        sample: ProcessFootprintSample, queues: HydrangeaQueueDiagnostics?,
        highWater: ProcessFootprintHighWater
    ) -> String {
        renderLines(sample: sample, queues: queues, highWater: highWater)[0]
    }

    /// How many `laneResets` entries the minute line keeps before `+N more`.
    public static let laneResetsShown = 4
    /// The length past which `laneResets` leaves the minute line for a second line.
    public static let lineLimit = 900
    /// The second line's prefix.
    public static let lanesLinePrefix = "process footprint lanes:"

    /// The minute line, and, when `laneResets` does not fit within ``lineLimit``, the second line
    /// that carries it. One or two lines; the first is what ``render(sample:queues:highWater:)``
    /// returns.
    public static func renderLines(
        sample: ProcessFootprintSample, queues: HydrangeaQueueDiagnostics?,
        highWater: ProcessFootprintHighWater
    ) -> [String] {
        func value<T>(_ number: T?) -> String { number.map { "\($0)" } ?? "n/a" }
        let process = "footprintBytes=\(value(sample.footprintBytes)) rssBytes=\(value(sample.residentBytes)) "
            + "threads=\(value(sample.threadCount)) fds=\(value(sample.openDescriptors))"
        // The node's summary puts `laneResets=[…]` mid-line; it is taken out here and appended
        // last, so every other field (the memo miss reasons included) comes before it.
        let (queueFields, laneResets) = splitLaneResets(queues?.summary ?? "queues=unavailable")
        // Between the queues and the high-water marks, so every earlier field and the marks' tail
        // stay byte-identical. The split reads 0 where there is no `task_vm_info`.
        let split = "footprintSplit physFootprintBytes=\(sample.physFootprintBytes ?? 0) "
            + "internalBytes=\(sample.internalBytes ?? 0) externalBytes=\(sample.externalBytes ?? 0) "
            + "reusableBytes=\(sample.reusableBytes ?? 0) compressedBytes=\(sample.compressedBytes ?? 0) "
            + "highWaterBy=\(highWater.footprintBy)"
        let marks = "footprintBytes=\(highWater.footprintBytes) rssBytes=\(highWater.residentBytes) "
            + "threads=\(highWater.threadCount) fds=\(highWater.openDescriptors) "
            + "queuedBytes=\(highWater.queuedBytes) outboxBytes=\(highWater.laneOutboxBytes) "
            + "connBacklogBytes=\(highWater.connectionBacklogBytes) "
            + "transportBufferedBytes=\(highWater.transportBufferedBytes)"
        // Only above the sampler's threshold, so every earlier field keeps its place; before
        // `laneResets`, which is the one field allowed to be cut.
        let breakdown = sample.descriptorBreakdown.map { " | fdBreakdown \($0)" } ?? ""
        let core = "process footprint: \(process) | \(queueFields) | \(split) | highWater \(marks)\(breakdown)"
        guard let laneResets else { return [core] }
        let inline = "\(core) \(laneResets)"
        if inline.count <= lineLimit { return [inline] }
        return [core, "\(lanesLinePrefix) \(laneResets)"]
    }

    /// `summary` without its ` laneResets=[…]` field, and that field capped to
    /// ``laneResetsShown`` entries plus `+N more` (nil when the summary has none). The field is
    /// found by its bracket, so a summary without it comes back untouched.
    static func splitLaneResets(_ summary: String) -> (rest: String, laneResets: String?) {
        let key = " laneResets=["
        guard let keyRange = summary.range(of: key),
            let close = summary[keyRange.upperBound...].firstIndex(of: "]")
        else { return (summary, nil) }
        let list = summary[keyRange.upperBound..<close]
        var rest = summary
        rest.removeSubrange(keyRange.lowerBound...close)
        let entries = list.split(separator: ",", omittingEmptySubsequences: true).map(String.init)
        var shown = Array(entries.prefix(laneResetsShown))
        if entries.count > laneResetsShown { shown.append("+\(entries.count - laneResetsShown) more") }
        return (rest, "laneResets=[\(shown.joined(separator: ","))]")
    }

    /// The line logged when the footprint beats the last logged peak by a threshold. Sizes are
    /// bytes; `active` names the tasks registered at that instant (`HydrangeaActiveTasks`).
    ///
    ///     footprint peak: footprintBytes=… rssBytes=… active=[gc project=…, transcript-fetch session=…]
    ///     prevPeakBytes=… internalBytes=… externalBytes=… reusableBytes=… compressedBytes=…
    public static func renderPeak(
        sample: ProcessFootprintSample, previousPeakBytes: UInt64, activeTasks: String
    ) -> String {
        func value<T>(_ number: T?) -> String { number.map { "\($0)" } ?? "n/a" }
        let active = activeTasks == "none" ? "" : activeTasks
        return "footprint peak: footprintBytes=\(value(sample.footprintBytes)) "
            + "rssBytes=\(value(sample.residentBytes)) active=[\(active)] "
            + "prevPeakBytes=\(previousPeakBytes) internalBytes=\(sample.internalBytes ?? 0) "
            + "externalBytes=\(sample.externalBytes ?? 0) reusableBytes=\(sample.reusableBytes ?? 0) "
            + "compressedBytes=\(sample.compressedBytes ?? 0)"
    }
}

// MARK: - System sampler

/// Reads the real process. Darwin: `task_vm_info` (footprint and resident size), `task_threads`,
/// and the `/dev/fd` listing. Linux: `/proc/self/statm`, `/proc/self/status` and `/proc/self/fd`.
public struct SystemProcessFootprintSampler: ProcessFootprintSampling {
    public init() {}

    public func sample() -> ProcessFootprintSample {
        var result = Self.memory()
        result.threadCount = Self.threadCount()
        result.openDescriptors = FileDescriptorLimit.openDescriptorCount()
        // Once per minute line, and only when the count is worth explaining: canary 1032 saw 1,145
        // descriptors one minute after launch and nothing said what held them.
        if let open = result.openDescriptors, open >= Self.descriptorBreakdownThreshold {
            result.descriptorBreakdown = FileDescriptorLimit.descriptorBreakdown()?.summary
        }
        return result
    }

    /// The open-descriptor count from which a minute line carries a breakdown by kind. The
    /// canary's quiet figure is 80 to 200 and its busy one near 480.
    public static let descriptorBreakdownThreshold = 600

    /// One `task_info` call (Darwin) or one `/proc/self/statm` read: cheap enough for every second.
    public func memorySample() -> ProcessFootprintSample { Self.memory() }

    #if canImport(Darwin)
    private static func memory() -> ProcessFootprintSample {
        guard let info = HydrangeaProcessMemory.current() else { return ProcessFootprintSample() }
        return ProcessFootprintSample(
            footprintBytes: info.physFootprintBytes, residentBytes: info.residentBytes,
            physFootprintBytes: info.physFootprintBytes, internalBytes: info.internalBytes,
            externalBytes: info.externalBytes, reusableBytes: info.reusableBytes,
            compressedBytes: info.compressedBytes)
    }

    private static func threadCount() -> Int? {
        var threads: thread_act_array_t?
        var count = mach_msg_type_number_t(0)
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else {
            return nil
        }
        // The call hands back one send right per thread plus the array itself.
        for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[index]) }
        vm_deallocate(
            mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
            vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size))
        return Int(count)
    }
    #else
    private static func memory() -> ProcessFootprintSample {
        guard let statm = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else {
            return ProcessFootprintSample()
        }
        let fields = statm.split(separator: " ")
        guard fields.count > 1, let pages = UInt64(fields[1]) else { return ProcessFootprintSample() }
        let bytes = pages * UInt64(getpagesize())
        return ProcessFootprintSample(footprintBytes: bytes, residentBytes: bytes)
    }

    private static func threadCount() -> Int? {
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else {
            return nil
        }
        for line in status.split(separator: "\n") where line.hasPrefix("Threads:") {
            return Int(line.dropFirst("Threads:".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
    #endif
}

// MARK: - Reporter

/// Logs one public line a minute with the process footprint and the Hydrangea node's queue
/// totals, so the next growth is visible while it is happening (WS7 of
/// docs/INCIDENT_2026-10-23_CANARY_JETSAM.md: the jetsam at 91–93 GB left no in-app memory
/// telemetry). Always on and lightweight: a handful of syscalls and an actor hop per minute, and
/// nothing it reads is changed. Threshold-triggered captures (vmmap, memgraph) are a separate,
/// opt-in follow-up.
///
/// A second, 1 s sampler reads only the memory figures and logs a `footprint peak:` line, naming
/// the `HydrangeaActiveTasks` in flight, each time the footprint beats the last logged peak by
/// 64 MB: a seconds-long spike falls between two minute samples.
public final class ProcessFootprintReporter: @unchecked Sendable {
    public static let shared = ProcessFootprintReporter()
    public static let defaultInterval: TimeInterval = 60
    /// The peak sampler's cadence, and how far the footprint must beat the last logged peak
    /// (64 MB) for it to log another `footprint peak:` line.
    public static let peakInterval: TimeInterval = 1
    public static let peakThresholdBytes: UInt64 = 64 * 1024 * 1024

    /// The queue totals source: nil result while the node is not running.
    public typealias QueuesProvider = @Sendable () async -> HydrangeaQueueDiagnostics?

    #if canImport(os)
    private let osLog = Logger(subsystem: "com.nucleic", category: "footprint")
    private func logLine(_ line: String) { osLog.notice("\(line, privacy: .public)") }
    #else
    private func logLine(_ line: String) {
        FileHandle.standardError.write(Data("[com.nucleic:footprint] \(line)\n".utf8))
    }
    #endif

    private let sampler: any ProcessFootprintSampling
    private let emit: (@Sendable (String) -> Void)?
    private let activeTasks: HydrangeaActiveTasks
    private let queue = DispatchQueue(label: "nucleic.process-footprint", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var peakTimer: DispatchSourceTimer?

    private let lock = NSLock()
    private var highWater = ProcessFootprintHighWater()
    /// The footprint of the last `footprint peak:` line (0 before the first).
    private var loggedPeakBytes: UInt64 = 0
    /// The queue totals of the last minute sample; nil until one has seen a running node.
    private var latestQueues: HydrangeaQueueDiagnostics?

    /// - Parameters:
    ///   - sampler: the process reads; the system one by default.
    ///   - emit: replaces the log (tests); receives the finished line.
    ///   - activeTasks: the registry whose names attribute a peak; the process-wide one by default.
    public init(
        sampler: any ProcessFootprintSampling = SystemProcessFootprintSampler(),
        emit: (@Sendable (String) -> Void)? = nil,
        activeTasks: HydrangeaActiveTasks = .shared
    ) {
        self.sampler = sampler
        self.emit = emit
        self.activeTasks = activeTasks
    }

    /// Starts the timer on a background queue; idempotent. The first line comes one `interval`
    /// after the start, so launch is not slowed by it.
    public func start(interval: TimeInterval = defaultInterval, queues: @escaping QueuesProvider) {
        // The plugins' lifecycle lines (control sockets, token proxy) name no host: this is the
        // first startup call that can give them the app's subsystem.
        LifecycleLog.subsystem = "com.nucleic"
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now() + interval, repeating: interval)
            source.setEventHandler { [weak self] in
                Task.detached(priority: .utility) { [weak self] in
                    let diagnostics = await queues()
                    self?.report(queues: diagnostics)
                }
            }
            source.resume()
            timer = source

            // The 1 s peak sampler runs on the serial queue itself: it is one syscall. A little
            // leeway lets the system coalesce its wakeup with others instead of waking the
            // process on the dot every second.
            let peak = DispatchSource.makeTimerSource(queue: queue)
            peak.schedule(
                deadline: .now() + Self.peakInterval, repeating: Self.peakInterval,
                leeway: .milliseconds(250))
            peak.setEventHandler { [weak self] in self?.samplePeak() }
            peak.resume()
            peakTimer = peak
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            peakTimer?.cancel()
            peakTimer = nil
        }
    }

    /// The marks reached so far. Read by tests.
    var currentHighWater: ProcessFootprintHighWater { lock.withLock { highWater } }

    /// Whether the mesh is idle as of the last minute sample: nothing queued in the lane outboxes
    /// and no write backlog on any connection. True while no node has reported (nothing mesh-side
    /// can be burning CPU then). The CPU reporter's low tier reads this to tell a quiet process
    /// that burns CPU from one that is busy serving the mesh.
    public var meshIsIdle: Bool {
        lock.withLock {
            guard let latestQueues else { return true }
            return latestQueues.laneOutboxPendingBytes == 0 && latestQueues.connectionBacklogBytes == 0
        }
    }

    /// Takes one sample, folds it into the high-water marks, logs the line, and returns it.
    /// Internal so tests drive it with a fake sampler instead of a timer.
    @discardableResult
    func report(queues: HydrangeaQueueDiagnostics?) -> String {
        let sample = sampler.sample()
        let lines = lock.withLock { () -> [String] in
            highWater.absorb(sample, queues, activeTasks: activeTasks.summary)
            latestQueues = queues
            return ProcessFootprintLineFormat.renderLines(
                sample: sample, queues: queues, highWater: highWater)
        }
        // The minute line, then (only when `laneResets` would not fit it) `process footprint lanes:`.
        for line in lines { if let emit { emit(line) } else { logLine(line) } }
        return lines[0]
    }

    /// Takes one memory-only sample, folds it into the high-water marks (so `highWaterBy` names a
    /// task even when the minute sample misses the spike), and logs a `footprint peak:` line when
    /// the footprint beats the last logged peak by `peakThresholdBytes`. Returns the line, if any.
    /// Internal so tests drive it with a fake sampler instead of a timer.
    @discardableResult
    func samplePeak() -> String? {
        let sample = sampler.memorySample()
        guard let footprint = sample.footprintBytes else { return nil }
        let line = lock.withLock { () -> String? in
            let active = activeTasks.summary
            highWater.absorb(sample, nil, activeTasks: active)
            guard footprint >= loggedPeakBytes + Self.peakThresholdBytes else { return nil }
            let previous = loggedPeakBytes
            loggedPeakBytes = footprint
            return ProcessFootprintLineFormat.renderPeak(
                sample: sample, previousPeakBytes: previous, activeTasks: active)
        }
        guard let line else { return nil }
        if let emit { emit(line) } else { logLine(line) }
        return line
    }
}

// MARK: - App wiring

extension AppStore {
    /// The Hydrangea node's queue totals for the footprint line, or nil while no node is running.
    /// Hops to the main actor only to read the node reference; the aggregation runs on the node.
    public func hydrangeaQueueDiagnostics() async -> HydrangeaQueueDiagnostics? {
        guard let node = hydrangeaNode else { return nil }
        return await node.queueDiagnostics()
    }
}
